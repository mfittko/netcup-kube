package target

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// recipe copies the private file and its mode next to the output, then runs the extra step.
const recipe = `private="${KUBECONFIG%%:*}"
cat "$private" > "$OUT/private"
ls -l "$private" | cut -c1-10 > "$OUT/mode"
env > "$OUT/env"
`

// runBound runs script against envFile (default: b.env, which selects context b) with an isolated
// TMPDIR and returns the output directory.
func runBound(t *testing.T, change func(*env, *kc), envFile, script string) (string, error) {
	t.Helper()
	ca := newCA(t)
	e := newEnv(t, "KUBECONFIG=/ambient/a.yaml")
	k := twoContexts(ca)
	if change != nil {
		change(e, &k)
	}
	source := k.write(t, filepath.Join(e.dir, "kube.json"))
	write(t, filepath.Join(e.dir, "b.env"), "KUBECONFIG=kube.json\nNETCUP_KUBE_CONTEXT=b\n")
	tmp := filepath.Join(e.dir, "tmp")
	if err := os.Mkdir(tmp, 0700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("TMPDIR", tmp)
	if envFile == "" {
		envFile = "b.env"
	}
	cmd := exec.Command("/bin/sh", "-c", script)
	cmd.Env = append(e.r.Environ, "OUT="+e.dir, "KEEP=1", "HELM_KUBECONTEXT=a", "HELM_NAMESPACE=a", "MGMT_HOST=a", "NETCUP_KUBE_CONTEXT=a")
	err := e.r.Run(Selection{EnvFile: envFile}, cmd)
	if left, _ := os.ReadDir(filepath.Join(e.dir, "tmp")); len(left) != 0 {
		t.Fatalf("temporary files left: %v", left)
	}
	if err == nil {
		env := "\n" + read(t, filepath.Join(e.dir, "env"))
		for _, name := range []string{"HELM_KUBECONTEXT", "HELM_NAMESPACE", "MGMT_HOST", "NETCUP_KUBE_CONTEXT"} {
			if strings.Contains(env, "\n"+name+"=") {
				t.Fatalf("%s reached the recipe", name)
			}
		}
		if !strings.Contains(env, ":"+source+"\n") || !strings.Contains(env, "\nKUBERC=off\n") || !strings.Contains(env, "\nKEEP=1\n") {
			t.Fatalf("recipe environment:%s", env)
		}
	}
	return e.dir, err
}

func read(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func TestRunPrivateFile(t *testing.T) {
	var ca string
	dir, err := runBound(t, func(e *env, k *kc) {
		b := k.clusters["b"]
		ca = string(b.CAData)
		write(t, filepath.Join(e.dir, "b.pem"), ca)
		b.CAData, b.CAFile, b.ServerName, b.ProxyURL = nil, "b.pem", "b.internal", "http://proxy.example:3128"
		k.clusters["b"] = b
	}, "", recipe)
	if err != nil {
		t.Fatal(err)
	}
	if mode := read(t, filepath.Join(dir, "mode")); mode != "-rw-------\n" {
		t.Fatalf("mode %q", mode)
	}
	private := read(t, filepath.Join(dir, "private"))
	if strings.Contains(private, "SECRET") || strings.Contains(private, "users") {
		t.Fatalf("private file holds sign-in data: %s", private)
	}
	caJSON, _ := json.Marshal([]byte(ca))
	want := fmt.Sprintf(`{"apiVersion":"v1","clusters":[{"cluster":{"server":"https://b.example:6443","certificate-authority-data":%s,`+
		`"tls-server-name":"b.internal","proxy-url":"http://proxy.example:3128"},"name":"b"}],`+
		`"contexts":[{"context":{"cluster":"b","namespace":"team-b","user":"ub"},"name":"b"}],"current-context":"b","kind":"Config"}`, caJSON)
	if private != want {
		t.Fatalf("private file\n%s\nwant\n%s", private, want)
	}
}

func TestRunKeepsExitAndSignals(t *testing.T) {
	var exitErr *exec.ExitError
	if _, err := runBound(t, nil, "", recipe+"exit 7"); !errors.As(err, &exitErr) || exitErr.ExitCode() != 7 {
		t.Fatalf("got %v", err)
	}
	// The recipe signals only its parent; Run must forward the signal, wait and clean up.
	for _, sig := range []string{"INT", "TERM", "HUP"} {
		dir, err := runBound(t, nil, "", recipe+"trap 'echo "+sig+` > "$OUT/got"; exit 9' `+sig+"\nkill -"+sig+" $PPID\n"+
			"i=0; while [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done")
		if !errors.As(err, &exitErr) || exitErr.ExitCode() != 9 || read(t, filepath.Join(dir, "got")) != sig+"\n" {
			t.Fatalf("%s: got %v", sig, err)
		}
	}
}

func TestRunRefusesBeforeStart(t *testing.T) {
	setB := func(set func(*cluster)) func(*env, *kc) {
		return func(_ *env, k *kc) {
			b := k.clusters["b"]
			set(&b)
			k.clusters["b"] = b
		}
	}
	for _, tc := range []struct {
		name   string
		change func(*env, *kc)
		envSel string
		want   string
	}{
		{name: "missing env file", envSel: "none.env", want: "env file is not readable"},
		{name: "closed tunnel", change: setB(func(c *cluster) { c.Server = "https://127.0.0.1:1" }), want: "netcup-kube ssh tunnel start --env-file"},
		{name: "proxy credentials", change: setB(func(c *cluster) { c.ProxyURL = "http://u:SECRET@proxy.example" }), want: "proxy-url"},
		{name: "ssh transport", envSel: "ssh.env", want: `ssh.env') and set KUBE_TRANSPORT=direct`},
		{name: "unreadable preferences", want: "kuberc", change: func(e *env, _ *kc) {
			e.r.Environ = append(e.r.Environ, "KUBERC=prefs", "FAKE_KUBERC_FAIL=1")
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir, err := runBound(t, func(e *env, k *kc) {
				write(t, filepath.Join(e.dir, "ssh.env"), "KUBECONFIG=kube.json\nKUBE_TRANSPORT=ssh\nMGMT_HOST=b.example\n")
				if tc.change != nil {
					tc.change(e, k)
				}
			}, tc.envSel, recipe)
			if err == nil || !strings.Contains(err.Error(), tc.want) || strings.Contains(err.Error(), "SECRET") {
				t.Fatalf("got %v", err)
			}
			if _, err := os.Stat(filepath.Join(dir, "private")); !os.IsNotExist(err) {
				t.Fatal("recipe ran")
			}
		})
	}
}

func TestShellQuoteKeepsOneWord(t *testing.T) {
	for _, value := range []string{"", "plain", "two words", `it's`, "$(echo x) `echo y` $HOME", "a\nb", `\"*;&|`, "-n"} {
		out, err := exec.Command("/bin/sh", "-c", "printf '<%s>' "+ShellQuote(value)).Output()
		if err != nil || string(out) != "<"+value+">" {
			t.Errorf("%q became %q (%v)", value, out, err)
		}
	}
}

// kubectl skips KUBECONFIG entries that it cannot find, so a split path must refuse.
func TestRunRefusesPathSeparatorInTMPDIR(t *testing.T) {
	e := newEnv(t)
	twoContexts(newCA(t)).write(t, filepath.Join(e.dir, "kube.json"))
	tmp := filepath.Join(e.dir, "a:b")
	if err := os.Mkdir(tmp, 0700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("TMPDIR", tmp)
	err := e.r.Run(Selection{Kubeconfig: "kube.json"}, exec.Command("/bin/sh", "-c", "exit 0"))
	if err == nil || !strings.Contains(err.Error(), "TMPDIR") {
		t.Fatalf("got %v", err)
	}
	if left, _ := os.ReadDir(tmp); len(left) != 0 {
		t.Fatalf("temporary files left: %v", left)
	}
}
