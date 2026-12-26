package main

import (
	"encoding/json"
	"encoding/pem"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
)

// stubTool stands in for kubectl and helm. It records the first two arguments, every target
// setting it can see and the private kubeconfig, and answers the reads of the resolver and gha-runners.
const stubTool = `#!/bin/sh
tool=${0##*/}
case "$HANGUP$1" in 1config | 1kuberc) kill -HUP $PPID; sleep 0.2 ;; esac
if [ "$1" = kuberc ]; then echo '{"apiVersion":"kubectl.config.k8s.io/v1beta1","kind":"Preference"}'; exit; fi
if [ "$tool $1" = "kubectl config" ]; then
  while [ "$1" != --kubeconfig ]; do shift; done
  exec cat "$2"
fi
for a in "$@"; do if [ "$a" = - ]; then cat > /dev/null; fi; done
leaked=$(env | grep -E '^(HELM_KUBE|HELM_NAMESPACE|NETCUP_KUBE_CONTEXT|KUBE_TRANSPORT|MGMT_|TUNNEL_)' | tr '\n' ' ')
printf '%s\t%s\t%s\t%s\t%s\n' "$tool" "$1 $2" "$KUBECONFIG" "$KUBERC$leaked" "$(cat "${KUBECONFIG%%:*}")" >> "$CALLS"
if [ "$1 $2" = "get secrets" ]; then echo '{"items":[]}'; fi
`

type installFixture struct {
	abFixture
	calls, tmp, bEnv string
}

// newInstallFixture copies the real scripts into the temporary project of newABFixture, where
// deployment A owns every default and ambient setting, and adds the recipe "probe".
func newInstallFixture(t *testing.T) installFixture {
	t.Helper()
	f := installFixture{abFixture: newABFixture(t)}
	root := filepath.Dir(f.cwd)
	f.calls, f.tmp = filepath.Join(root, "calls"), filepath.Join(root, "tmp")
	scripts := filepath.Join(f.cwd, "scripts")
	if err := os.RemoveAll(scripts); err != nil {
		t.Fatal(err)
	}
	if err := os.CopyFS(scripts, os.DirFS("../../scripts")); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(f.tmp, 0700); err != nil {
		t.Fatal(err)
	}
	bin := filepath.Join(root, "bin")
	for _, name := range []string{"kubectl", "helm"} {
		writeFile(t, filepath.Join(bin, name), stubTool, 0755)
	}
	writeFile(t, filepath.Join(bin, "envsubst"), "#!/bin/sh\nexec cat\n", 0755)
	writeFile(t, filepath.Join(scripts, "recipes", "probe", "install.sh"),
		"#!/bin/sh\necho \"args:$*\"\nkubectl get probe\n[ -z \"$PROBE\" ] || eval \"$PROBE\"\n", 0755)
	// B has its own CA bytes, so a mix of the B server with the CA of A is visible.
	f.writeB(t, "https://b.example:6443")
	f.bEnv = f.writeBEnv(t, "KUBECONFIG=\"b kubeconfig.json\"\nNETCUP_KUBE_CONTEXT=ctx-b\nMGMT_HOST=b-mgmt.example\nMGMT_USER=b-user\n")
	f.env = append(f.env, "CALLS="+f.calls, "TMPDIR="+f.tmp)

	// Isolation: every tool resolves to a stub and the project root is the temporary one.
	cmd := exec.Command("/bin/sh", "-c", "for t in kubectl helm ssh scp; do command -v $t; done; pwd -P; echo $HOME")
	cmd.Dir, cmd.Env = f.cwd, f.env
	out, err := cmd.Output()
	if err != nil {
		t.Fatal(err)
	}
	t.Logf("isolation:\n%s", out)
	for _, line := range strings.Fields(string(out)) {
		if !strings.HasPrefix(line, root+string(os.PathSeparator)) {
			t.Fatalf("%s is outside the fixture %s", line, root)
		}
	}
	return f
}

func (f installFixture) writeB(t *testing.T, server string) {
	t.Helper()
	writeFile(t, f.bKubeconfig, kubeconfigJSON(t, "ctx-a", "B\n"+testCAPEM(t), map[string][2]string{
		"ctx-a": {"https://a.example:6443", "team-a"}, "ctx-b": {server, "team-b"}}), 0600)
}

// assertCalls checks that every recorded call used only the context, the server and the CA of B.
func (f installFixture) assertCalls(t *testing.T, wantTools ...string) {
	t.Helper()
	tools := map[string]bool{}
	for _, line := range strings.Split(strings.TrimSpace(readFile(t, f.calls)), "\n") {
		field := strings.Split(line, "\t")
		if len(field) != 5 {
			t.Fatalf("malformed call %q", line)
		}
		tools[field[0]] = true
		if !strings.HasSuffix(field[2], ":"+f.bKubeconfig) || field[3] != "off" {
			t.Fatalf("%s %s: KUBECONFIG %s, KUBERC and leaked settings %q", field[0], field[1], field[2], field[3])
		}
		var kc struct {
			Current  string `json:"current-context"`
			Users    []any
			Contexts []struct{ Name string }
			Clusters []struct {
				Cluster struct {
					Server string
					CA     []byte `json:"certificate-authority-data"`
				}
			}
		}
		if err := json.Unmarshal([]byte(field[4]), &kc); err != nil {
			t.Fatal(err)
		}
		if kc.Current != "ctx-b" || len(kc.Users) != 0 || len(kc.Contexts) != 1 || kc.Contexts[0].Name != "ctx-b" || len(kc.Clusters) != 1 ||
			kc.Clusters[0].Cluster.Server != "https://b.example:6443" || !strings.HasPrefix(string(kc.Clusters[0].Cluster.CA), "B\n") {
			t.Fatalf("%s %s used %s", field[0], field[1], field[4])
		}
	}
	for _, tool := range wantTools {
		if !tools[tool] {
			t.Fatalf("no %s call recorded", tool)
		}
	}
	f.assertClean(t)
}

func (f installFixture) assertClean(t *testing.T) {
	t.Helper()
	if log := readFile(t, f.remoteLog); log != "" {
		t.Fatalf("ssh or scp invoked: %s", log)
	}
	if left, _ := os.ReadDir(f.tmp); len(left) != 0 {
		t.Fatalf("temporary files left: %v", left)
	}
}

func TestInstallSendsEveryCallToB(t *testing.T) {
	for _, tc := range []struct {
		name  string
		args  []string
		tools []string
	}{
		{"kubectl recipe", []string{"argo-cd"}, []string{"kubectl"}},
		{"helm recipe", []string{"sealed-secrets"}, []string{"kubectl", "helm"}},
		{"typed operation", []string{"gha-runners", "--repo", "owner/repo"}, []string{"kubectl", "helm"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := newInstallFixture(t)
			res := runCLI(t, f.cwd, append(f.env, "GITHUB_PAT=fixture"), append(append([]string{"install"}, tc.args...), "--env-file", f.bEnv)...)
			if res.code != 0 {
				t.Fatalf("exit %d stdout %s stderr %s", res.code, res.stdout, res.stderr)
			}
			f.assertCalls(t, tc.tools...)
			if tc.name == "typed operation" && !strings.Contains(readFile(t, f.calls), "kubectl\tget secrets\t") {
				t.Fatal("the typed operation did not run")
			}
		})
	}
}

func TestInstallEnvFilePositions(t *testing.T) {
	f := newInstallFixture(t)
	eq := "--env-file=" + f.bEnv
	for _, args := range [][]string{
		{"--env-file", f.bEnv, "install", "probe", "--x"},
		{"install", "--env-file", f.bEnv, "probe", "--x"},
		{"install", "probe", "--x", "--env-file", f.bEnv},
		{eq, "install", eq, "probe", "--x", eq},
	} {
		if err := os.RemoveAll(f.calls); err != nil {
			t.Fatal(err)
		}
		res := runCLI(t, f.cwd, f.env, args...)
		if res.code != 0 || res.stdout != "args:--x\n" {
			t.Fatalf("%q: exit %d stdout %q stderr %s", args, res.code, res.stdout, res.stderr)
		}
		f.assertCalls(t, "kubectl")
	}
	other := filepath.Join(f.bDir, "other.env")
	writeFile(t, other, "KUBECONFIG="+f.aKubeconfig+"\n", 0600)
	for _, args := range [][]string{
		{"--env-file", other, "install", "probe", eq},
		{"install", "--env-file", other, "probe", eq},
		{eq, "install", "--env-file", other, "probe"},
	} {
		res := runCLI(t, f.cwd, f.env, args...)
		if res.code != 1 || res.stdout != "" || !strings.Contains(res.stderr, "conflicting --env-file values") {
			t.Fatalf("%q: exit %d stdout %q stderr %q", args, res.code, res.stdout, res.stderr)
		}
	}
}

func TestInstallRefusesBeforeRecipe(t *testing.T) {
	for _, tc := range []struct {
		name, env, want string
		args            []string
	}{
		{name: "missing env file", args: []string{"--env-file", "none.env"}, want: "env file is not readable"},
		{name: "unresolved reference", env: "KUBECONFIG=${TUNNEL_HOST}\n", want: "unresolved ${TUNNEL_HOST}"},
		{name: "no kubeconfig", env: "X=1\n", want: "sets no KUBECONFIG; set it there (only the target commands accept --kubeconfig)"},
		{name: "missing kubeconfig", env: "KUBECONFIG=none.yaml\n", want: "scp <user>@<host>:/etc/rancher/k3s/k3s.yaml"},
		{name: "invalid kubeconfig", env: "KUBECONFIG=b.env\n", want: "could not be parsed"},
		{name: "missing context", env: "KUBECONFIG=\"b kubeconfig.json\"\nNETCUP_KUBE_CONTEXT=none\n", want: `exactly one context "none"`},
		{name: "host", args: []string{"--host", "cd.example.com"}, want: "--host changes the edge proxy"},
		{name: "host equals", args: []string{"--host=cd.example.com"}, want: "--host changes the edge proxy"},
		{name: "admin host", args: []string{"--admin-host", "cd.example.com"}, want: "--admin-host changes the edge proxy"},
		{name: "admin host equals, help", args: []string{"--admin-host=cd.example.com", "--help"}, want: "--admin-host changes the edge proxy"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := newInstallFixture(t)
			args := append([]string{"install", "probe"}, tc.args...)
			if tc.name != "missing env file" {
				path := f.bEnv
				if tc.env != "" {
					path = filepath.Join(f.bDir, "b.env")
					writeFile(t, path, tc.env, 0600)
				}
				args = append(args, "--env-file", path)
			}
			res := runCLI(t, f.cwd, f.env, args...)
			if res.code != 1 || res.stdout != "" || !strings.Contains(res.stderr, tc.want) {
				t.Fatalf("exit %d stdout %q stderr %q", res.code, res.stdout, res.stderr)
			}
			if readFile(t, f.calls) != "" {
				t.Fatal("recipe ran")
			}
			f.assertClean(t)
		})
	}
}

func TestInstallExitCodes(t *testing.T) {
	f := newInstallFixture(t)
	for probe, want := range map[string]int{"exit 7": 7, "kill -TERM $PPID; exec sleep 30": 143} {
		res := runCLI(t, f.cwd, append(f.env, "PROBE="+probe), "install", "probe", "--env-file", f.bEnv)
		if res.code != want {
			t.Fatalf("%s: exit %d stderr %q", probe, res.code, res.stderr)
		}
		f.assertCalls(t, "kubectl")
	}
}

// Only install gets the signal. A child outlives the recipe and calls kubectl after the time at
// which install would have ended. Closing descriptor 3 stands for is_tty in common.sh.
func TestInstallKeepsPrivateFileForChildAfterSignal(t *testing.T) {
	f := newInstallFixture(t)
	probe := `exec 3>&-; trap "exit 9" TERM
( i=0; while kill -0 $$ 2> /dev/null && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done; sleep 0.5; kubectl get late ) &
kill -TERM $PPID; wait`
	res := runCLI(t, f.cwd, append(f.env, "PROBE="+probe), "install", "probe", "--env-file", f.bEnv)
	if res.code != 9 || !strings.Contains(res.stderr, "waiting for the remaining processes of the recipe") {
		t.Fatalf("exit %d stderr %q", res.code, res.stderr)
	}
	if !strings.Contains(readFile(t, f.calls), "kubectl\tget late\t") {
		t.Fatal("the child did not call kubectl")
	}
	f.assertCalls(t, "kubectl")
}

// In a pipeline, Ctrl-C can end the reader of stderr before install writes its wait message.
func TestInstallCleansUpWhenStderrIsClosed(t *testing.T) {
	f := newInstallFixture(t)
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	_ = r.Close()
	defer func() { _ = w.Close() }()
	cmd := exec.Command(os.Args[0], "install", "probe", "--env-file", f.bEnv)
	// Exit code 8 means that the recipe did not get both temporary files.
	cmd.Dir, cmd.Stderr, cmd.Env = f.cwd, w, append(f.env, "NETCUP_KUBE_TEST_RUN_MAIN=1", "KUBERC=prefs",
		`PROBE=[ -f "${KUBECONFIG%%:*}" ] && [ -f "$KUBERC" ] || exit 8
trap "exit 9" TERM; kill -TERM $PPID; i=0; while [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done`)
	if err := cmd.Run(); cmd.ProcessState.ExitCode() != 9 {
		t.Errorf("install ended with %v, want exit status 9", err)
	}
	f.assertClean(t)
}

func TestInstallDoesNotWaitForChildAfterNormalExit(t *testing.T) {
	f := newInstallFixture(t)
	probe := `sleep 30 > /dev/null 2>&1 & echo "$!"`
	res := runCLI(t, f.cwd, append(f.env, "PROBE="+probe), "install", "probe", "--env-file", f.bEnv)
	pid, err := strconv.Atoi(strings.TrimSpace(strings.TrimPrefix(res.stdout, "args:")))
	if err != nil {
		t.Fatalf("stdout %q stderr %q", res.stdout, res.stderr)
	}
	// The kill succeeds only while the child still runs, so install returned before its end.
	if err := syscall.Kill(pid, syscall.SIGKILL); err != nil || res.code != 0 || res.stderr != "" {
		t.Fatalf("child: %v, exit %d stderr %q", err, res.code, res.stderr)
	}
	f.assertCalls(t, "kubectl")
}

// install and the recipe inherit an ignored SIGHUP, so a hangup must end neither of them. With
// HANGUP=1 the kubectl stub also sends one to install during every preflight read.
func TestInstallKeepsIgnoredHangup(t *testing.T) {
	f := newInstallFixture(t)
	for _, preflight := range [][]string{nil, {"HANGUP=1"}, {"HANGUP=1", "KUBERC=prefs"}} {
		cmd := exec.Command("/bin/sh", "-c", `trap "" HUP; exec "$0" "$@"`, os.Args[0], "install", "probe", "--env-file", f.bEnv)
		cmd.Dir, cmd.Env = f.cwd, append(append(f.env, "NETCUP_KUBE_TEST_RUN_MAIN=1", "PROBE=kill -HUP $$; exit 3"), preflight...)
		out, _ := cmd.CombinedOutput()
		if code := cmd.ProcessState.ExitCode(); code != 3 {
			t.Errorf("%q: exit %d output %s", preflight, code, out)
		}
		f.assertClean(t)
	}
}

// Without --env-file the recipe may run the edge step of this host, which needs its settings.
func TestInstallEdgeSettings(t *testing.T) {
	f := newInstallFixture(t)
	defaultEnv := filepath.Join(f.cwd, "config", "netcup-kube.env")
	if err := os.Remove(defaultEnv); err != nil { // the fixture makes it unreadable
		t.Fatal(err)
	}
	writeFile(t, defaultEnv, "EDGE_UPSTREAM=http://127.0.0.1:1\n", 0600)
	env := append(f.env, "CADDY_CERT_MODE=http01", `PROBE=echo "edge:$EDGE_UPSTREAM,$CADDY_CERT_MODE,$MGMT_HOST"`)
	for want, args := range map[string][]string{
		"edge:http://127.0.0.1:1,http01,\n": {"install", "probe"},
		"edge:,,\n":                         {"install", "probe", "--env-file", f.bEnv},
	} {
		res := runCLI(t, f.cwd, env, args...)
		if res.code != 0 || !strings.HasSuffix(res.stdout, want) {
			t.Fatalf("%q: exit %d stdout %q stderr %q", args, res.code, res.stdout, res.stderr)
		}
	}
	f.assertClean(t)
}

// Recipes accept a host from the environment too, so the shared helper must not change an edge proxy.
func TestInstallWithEnvFileSkipsEdgeStep(t *testing.T) {
	f := newInstallFixture(t)
	writeFile(t, filepath.Join(f.cwd, "bin", "netcup-kube"), fakeRemote, 0755)
	probe := `exec bash -c 'SCRIPTS_DIR=scripts; . scripts/lib/common.sh; . scripts/recipes/lib.sh; recipe_maybe_add_edge_http_domain cd.example.com'`
	res := runCLI(t, f.cwd, append(f.env, "PROBE="+probe), "install", "probe", "--env-file", f.bEnv)
	if res.code != 0 || !strings.Contains(res.stdout, `remote --config "`+f.bEnv+`" run -- dns --type edge-http --add-domains "cd.example.com"`) {
		t.Fatalf("exit %d stdout %q stderr %q", res.code, res.stdout, res.stderr)
	}
	f.assertClean(t)
}

// The working directory and the checkout each hold a default env file. install and the recipe
// helper must both use the first one, or the file of the checkout when KUBECONFIG or
// NETCUP_KUBE_CONTEXT is set in the environment, and print its path.
func TestInstallEdgeStepUsesSelectedFile(t *testing.T) {
	if _, err := os.Stat("/etc/caddy/Caddyfile"); err == nil {
		t.Skip("the remote edge step only runs on a local installation")
	}
	f := newInstallFixture(t)
	cwd := filepath.Join(f.cwd, "bin")
	writeFile(t, filepath.Join(cwd, "netcup-kube"), fakeRemote, 0755) // fails, so the manual commands are printed
	own := filepath.Join(cwd, "config", "netcup-kube.env")
	writeFile(t, own, "KUBECONFIG=\""+f.bKubeconfig+"\"\nNETCUP_KUBE_CONTEXT=ctx-b\n", 0600)
	checkout := filepath.Join(f.cwd, "config", "netcup-kube.env")
	probe := `exec bash -c 'SCRIPTS_DIR=../scripts; . ../scripts/lib/common.sh; . ../scripts/recipes/lib.sh; recipe_maybe_add_edge_http_domain cd.example.com'`
	env := append(f.env, "PROBE="+probe, "NETCUP_KUBE_CONFIG_SOURCE=/ambient/a.env")
	for _, tc := range []struct {
		name, want string // the file of the edge step, "" for no edge step
		env        []string
		args       string
	}{
		{"working directory file", own, withoutEnv(env, "KUBECONFIG", "NETCUP_KUBE_CONTEXT"), "--host cd.example.com"},
		{"no selected file", checkout, env, "--host cd.example.com"},
		{"help flag", "", env, "--host cd.example.com --help"},
		// Without PROBE: a recipe prints its usage for the bare word and never calls the helper.
		{"trailing help", "", withoutEnv(env, "PROBE"), "--host cd.example.com help"},
		{"leading help", "", withoutEnv(env, "PROBE"), "help --host cd.example.com"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if err := os.RemoveAll(f.remoteLog); err != nil {
				t.Fatal(err)
			}
			res := runCLI(t, cwd, tc.env, append([]string{"install", "probe"}, strings.Fields(tc.args)...)...)
			if res.code != 0 {
				t.Fatalf("exit %d stderr %q", res.code, res.stderr)
			}
			log := readFile(t, f.remoteLog)
			if tc.want == "" {
				if log != "" || strings.Contains(res.stdout, "edge-http") {
					t.Fatalf("help reached the edge step: remote %q stdout %q", log, res.stdout)
				}
				return
			}
			// One call each from the helper and from install.
			if strings.Count(log, "\n") != 2 || strings.Count(log, "remote --config "+tc.want+" run") != 2 {
				t.Errorf("edge calls %q, want 2 with %s", log, tc.want)
			}
			// Two manual commands from the helper and one from install.
			if strings.Count(res.stdout, `remote --config "`+tc.want+`" run`) != 3 || strings.Contains(res.stdout, "netcup-kube remote run") {
				t.Errorf("manual commands do not name %s: %s", tc.want, res.stdout)
			}
			if notices := strings.Count(res.stdout, "The edge step uses "+tc.want+"\n"); notices != 2 {
				t.Errorf("%d notices with %s, want 2: %s", notices, tc.want, res.stdout)
			}
		})
	}
}

// A help request runs the recipe without a selected target, so it must find no cluster. The bare
// word "help" is a request only as the first recipe argument, else it can be an option value.
func TestInstallHelpFindsNoCluster(t *testing.T) {
	f := newInstallFixture(t)
	for _, args := range []string{"help", "--namespace -h", "--namespace --help", "--namespace help"} {
		if err := os.RemoveAll(f.calls); err != nil {
			t.Fatal(err)
		}
		res := runCLI(t, f.cwd, f.env, append(append([]string{"install", "probe"}, strings.Fields(args)...), "--env-file", f.bEnv)...)
		if res.code != 0 || res.stdout != "args:"+args+"\n" {
			t.Fatalf("%s: exit %d stdout %q stderr %q", args, res.code, res.stdout, res.stderr)
		}
		if args == "--namespace help" {
			f.assertCalls(t, "kubectl")
		} else if calls := readFile(t, f.calls); calls != "kubectl\tget probe\t/dev/null\t\t\n" {
			t.Fatalf("%s: calls %q", args, calls)
		}
	}
}

func TestRemoteSelectsServer(t *testing.T) {
	f := newInstallFixture(t)
	bin := filepath.Join(filepath.Dir(f.cwd), "bin")
	writeFile(t, filepath.Join(bin, "ssh"), strings.Replace(fakeRemote, "exit 1", "exit 0", 1), 0755)
	writeFile(t, filepath.Join(bin, "scp"), strings.Replace(fakeRemote, "exit 1", "exit 0", 1), 0755)
	defaultEnv := filepath.Join(f.cwd, "config", "netcup-kube.env")
	if err := os.Remove(defaultEnv); err != nil { // the fixture makes it unreadable
		t.Fatal(err)
	}
	// The environment names A in TUNNEL_HOST and DEFAULT_USER. Only the default file may use that.
	writeFile(t, defaultEnv, "MGMT_HOST=${TUNNEL_HOST}\nMGMT_USER=a-user\n", 0600)
	env := append(f.env, "B_HOST=b-mgmt.example")
	file := func(name, content string) string {
		writeFile(t, filepath.Join(f.bDir, name), content, 0600)
		return filepath.Join(f.bDir, name)
	}
	ambient := file("ambient.env", "MGMT_HOST=${TUNNEL_HOST}\n")
	for _, tc := range []struct {
		args []string
		want string // user@host, "" for a refusal, or the unresolved reference that refuses
	}{
		{[]string{"remote", "--config", ambient, "install", "redis"}, "unresolved ${TUNNEL_HOST}"},
		{[]string{"remote", "--host", "b-host.example", "--config", ambient, "install", "redis"}, "unresolved ${TUNNEL_HOST}"},
		{[]string{"remote", "--config", file("user.env", "MGMT_HOST=b-mgmt.example\nMGMT_USER=${DEFAULT_USER}\n"), "install", "redis"}, "unresolved ${DEFAULT_USER}"},
		{[]string{"remote", "--config", file("assigned.env", "TUNNEL_HOST=b-mgmt.example\nMGMT_HOST=${TUNNEL_HOST}\n"), "install", "redis"}, "cubeadmin@b-mgmt.example"},
		{[]string{"remote", "--config", file("other.env", "MGMT_HOST=${B_HOST}\n"), "install", "redis"}, "cubeadmin@b-mgmt.example"},
		{[]string{"remote", "--host", "b-host.example", "--config", "none.env", "install", "redis"}, "cubeadmin@b-host.example"},
		{[]string{"--env-file", f.bEnv, "remote", "run", "pair"}, ""},
		{[]string{"remote", "run", "--env-file", f.bEnv, "pair"}, ""},
		{[]string{"remote", "git", "--env-file", f.bEnv}, ""},
		{[]string{"--env-file", f.bEnv, "remote", "install", "redis"}, ""},
		{[]string{"remote", "install", "--env-file=" + f.bEnv, "redis"}, ""},
		{[]string{"remote", "install", "--config", "", "redis"}, ""},
		{[]string{"remote", "--config=", "install", "redis"}, ""},
		{[]string{"remote", "install", "--host", "--no-tty", "redis"}, ""},
		{[]string{"remote", "install", "--config"}, ""},
		{[]string{"remote", "--config=", "run", "pair"}, ""},
		{[]string{"remote", "--host=", "--config", f.bEnv, "git"}, ""},
		{[]string{"remote", "install", "redis", "--env-file", f.bEnv}, ""},
		{[]string{"remote", "install", "redis", "--env-file=" + f.bEnv}, ""},
		{[]string{"remote", "install", "redis", "--config", f.bEnv}, ""},
		{[]string{"remote", "--pubkey", "k", "--config", f.bEnv, "install", "redis"}, ""},
		{[]string{"--dry-run", "remote", "--config", f.bEnv, "install", "redis"}, "b-user@b-mgmt.example"},
		{[]string{"remote", "install", "--dry-run-write-files", "--host", "b-host.example", "redis"}, "a-user@b-host.example"},
		{[]string{"remote", "--config", f.bEnv, "install", "redis", "--env-file", "server.env"}, "b-user@b-mgmt.example"},
		{[]string{"remote", "--config", f.bEnv, "install", "redis"}, "b-user@b-mgmt.example"},
		{[]string{"remote", "--config=" + f.bEnv, "install", "redis"}, "b-user@b-mgmt.example"},
		{[]string{"remote", "install", "--config", f.bEnv, "--env-file", f.bEnv, "redis"}, "b-user@b-mgmt.example"},
		{[]string{"remote", "--host", "b-host.example", "--user", "ops", "install", "redis"}, "ops@b-host.example"},
		{[]string{"remote", "--host", "b-host.example", "run", "--env-file", f.bEnv, "install", "redis"}, "a-user@b-host.example"},
		{[]string{"remote", "install", "redis"}, "a-user@a-mgmt.example"},
	} {
		t.Run(strings.ReplaceAll(strings.Join(tc.args, " "), f.bDir, "B"), func(t *testing.T) {
			if err := os.RemoveAll(f.remoteLog); err != nil {
				t.Fatal(err)
			}
			res := runCLI(t, f.cwd, env, tc.args...)
			log := readFile(t, f.remoteLog)
			if strings.HasPrefix(tc.want, "unresolved") {
				if res.code != 1 || log != "" || !strings.Contains(res.stderr, tc.want) {
					t.Fatalf("exit %d stderr %q remote %q", res.code, res.stderr, log)
				}
				return
			}
			if tc.want == "" {
				if res.code != 1 || log != "" || !(strings.Contains(res.stderr, "add --config <file> or --host <host>") ||
					strings.Contains(res.stderr, "requires a value") || strings.Contains(res.stderr, "--pubkey is not accepted between")) {
					t.Fatalf("exit %d stderr %q remote %q", res.code, res.stderr, log)
				}
				return
			}
			call := "'install' 'redis'"
			for _, arg := range tc.args {
				if strings.HasPrefix(arg, "--dry-run") {
					call = "'install' '" + arg + "' 'redis'"
				}
			}
			if res.code != 0 || !strings.Contains(log, call) || strings.Count(log, ".example") != strings.Count(log, tc.want) {
				t.Fatalf("exit %d stderr %q remote %q", res.code, res.stderr, log)
			}
		})
	}
}

// TestInstallTargetIsFixedRealClient uses the installed kubectl against two local TLS endpoints.
// The recipe points every source setting at A between two calls.
func TestInstallTargetIsFixedRealClient(t *testing.T) {
	kubectl, err := exec.LookPath("kubectl")
	if err != nil {
		t.Skip("kubectl not installed; real-client binding evidence not collected")
	}
	if err := exec.Command(kubectl, "kuberc", "view", "--help").Run(); err != nil {
		t.Skip("installed kubectl lacks 'kuberc view'; real-client binding evidence not collected")
	}
	f := newInstallFixture(t)
	var hitsA, hitsB atomic.Int64
	serve := func(hits *atomic.Int64) *httptest.Server {
		srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			hits.Add(1)
			_, _ = w.Write([]byte(`{}`))
		}))
		t.Cleanup(srv.Close)
		return srv
	}
	srvA, srvB := serve(&hitsA), serve(&hitsB)
	var proxied atomic.Int64
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		proxied.Add(1)
		w.WriteHeader(http.StatusBadGateway)
	}))
	t.Cleanup(proxy.Close)

	ca := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srvB.Certificate().Raw})
	source := func(server, extra string) string {
		caJSON, _ := json.Marshal(ca)
		return fmt.Sprintf(`{"apiVersion":"v1","kind":"Config","current-context":"ctx-a",
"clusters":[{"name":"a","cluster":{"server":%q,"certificate-authority-data":%s}},{"name":"b","cluster":{"server":%q,"certificate-authority-data":%s%s}}],
"contexts":[{"name":"ctx-a","context":{"cluster":"a","user":"u"}},{"name":"ctx-b","context":{"cluster":"b","user":"u"}}],
"users":[{"name":"u","user":{"token":"t"}}]}`, srvA.URL, caJSON, server, caJSON, extra)
	}
	writeFile(t, f.bKubeconfig, source(srvB.URL, ""), 0600)
	edited := filepath.Join(f.bDir, "edited.json")
	writeFile(t, edited, source(srvA.URL, `,"tls-server-name":"a.example","proxy-url":"`+proxy.URL+`"`), 0600)
	writeFile(t, filepath.Join(filepath.Dir(f.cwd), "home", ".kube", "kuberc"),
		"apiVersion: kubectl.config.k8s.io/v1beta1\nkind: Preference\ndefaults:\n- command: get\n  options:\n  - name: server\n    default: "+
			srvA.URL+"\n  - name: cluster\n    default: a\n", 0600)
	if err := os.Remove(filepath.Join(filepath.Dir(f.cwd), "bin", "kubectl")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(kubectl, filepath.Join(filepath.Dir(f.cwd), "bin", "kubectl")); err != nil {
		t.Fatal(err)
	}
	writeFile(t, filepath.Join(f.cwd, "scripts", "recipes", "probe", "install.sh"), `#!/bin/sh
set -e
kubectl get --raw /first
cp "$EDITED" "$SOURCE"
echo "NETCUP_KUBE_CONTEXT=ctx-a" >> "$B_ENV"
kubectl get --raw /second
kubectl config view --minify -o 'jsonpath={.contexts[0].name} {.clusters[0].cluster}'
`, 0755)

	res := runCLI(t, f.cwd, append(f.env, "EDITED="+edited, "SOURCE="+f.bKubeconfig, "B_ENV="+f.bEnv), "install", "probe", "--env-file", f.bEnv)
	if res.code != 0 || hitsA.Load() != 0 || proxied.Load() != 0 || hitsB.Load() != 2 {
		t.Fatalf("exit %d, A %d, proxy %d, B %d, stderr %s", res.code, hitsA.Load(), proxied.Load(), hitsB.Load(), res.stderr)
	}
	if !strings.Contains(res.stdout, "ctx-b {") || strings.Contains(res.stdout, "tls-server-name") || strings.Contains(res.stdout, "proxy-url") {
		t.Fatalf("edited fields reached the target: %s", res.stdout)
	}
	// Control: the edited source reaches A without the binding.
	control := exec.Command(kubectl, "get", "--raw", "/control", "--insecure-skip-tls-verify", "--certificate-authority=")
	control.Env = []string{"PATH=" + os.Getenv("PATH"), "HOME=" + f.tmp, "KUBERC=off", "KUBECONFIG=" + f.bKubeconfig}
	_ = control.Run()
	if hitsA.Load() != 1 {
		t.Fatal("the edited source does not reach A; the fixture is not meaningful")
	}
}
