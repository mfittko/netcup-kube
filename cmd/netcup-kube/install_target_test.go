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
	"slices"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
)

// stubTool stands in for kubectl and helm. It records the first two arguments, every target
// setting it can see and the private kubeconfig, and answers the reads of the resolver, of gha-runners
// and of the current context.
const stubTool = `#!/bin/sh
tool=${0##*/}
case "$HANGUP$1" in 1config | 1kuberc) kill -HUP $PPID; sleep 0.2 ;; esac
if [ "$1" = kuberc ]; then echo '{"apiVersion":"kubectl.config.k8s.io/v1beta1","kind":"Preference"}'; exit; fi
if [ "$tool $1 $2" = "kubectl config view" ]; then
  while [ "$1" != --kubeconfig ]; do shift; done
  exec cat "$2"
fi
for a in "$@"; do if [ "$a" = - ]; then cat > /dev/null; fi; done
leaked=$(env | grep -E '^(HELM_KUBE|HELM_NAMESPACE|NETCUP_KUBE_CONTEXT|KUBE_TRANSPORT|MGMT_|TUNNEL_)' | tr '\n' ' ')
printf '%s\t%s\t%s\t%s\t%s\n' "$tool" "$1 $2" "$KUBECONFIG" "$KUBERC$leaked" "$(cat "${KUBECONFIG%%:*}")" >> "$CALLS"
if [ "$1 $2" = "get secrets" ]; then echo '{"items":[]}'; fi
if [ "$1 $2" = "config current-context" ]; then echo ctx-b; fi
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
		{"helm recipe", []string{"metoro"}, []string{"kubectl", "helm"}},
		{"typed operation", []string{"gha-runners", "--repo", "owner/repo"}, []string{"kubectl", "helm"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := newInstallFixture(t)
			res := runCLI(t, f.cwd, append(f.env, "GITHUB_PAT=fixture", "METORO_BEARER_TOKEN=fixture"), append(append([]string{"install"}, tc.args...), "--env-file", f.bEnv)...)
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
		{name: "no kubeconfig", env: "X=1\n", want: "sets no KUBECONFIG; set it there (only the target, app and overview commands accept --kubeconfig)"},
		{name: "missing kubeconfig", env: "KUBECONFIG=none.yaml\n", want: "scp <user>@<host>:/etc/rancher/k3s/k3s.yaml"},
		{name: "invalid kubeconfig", env: "KUBECONFIG=b.env\n", want: "could not be parsed"},
		{name: "missing context", env: "KUBECONFIG=\"b kubeconfig.json\"\nNETCUP_KUBE_CONTEXT=none\n", want: `exactly one context "none"`},
		{name: "missing kubeconfig with host", args: []string{"--host", "cd.example.com"}, env: "KUBECONFIG=none.yaml\n", want: "scp <user>@<host>:/etc/rancher/k3s/k3s.yaml"},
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

// No recipe reads the settings of the edge proxy, so they are removed with and without --env-file.
func TestInstallIsolatesEdgeSettings(t *testing.T) {
	f := newInstallFixture(t)
	defaultEnv := filepath.Join(f.cwd, "config", "netcup-kube.env")
	if err := os.Remove(defaultEnv); err != nil { // the fixture makes it unreadable
		t.Fatal(err)
	}
	writeFile(t, defaultEnv, "EDGE_UPSTREAM=http://127.0.0.1:1\n", 0600)
	env := append(f.env, "CADDY_CERT_MODE=http01", `PROBE=echo "edge:$EDGE_UPSTREAM,$CADDY_CERT_MODE,$MGMT_HOST"`)
	for _, args := range [][]string{{"install", "probe"}, {"install", "probe", "--env-file", f.bEnv}} {
		res := runCLI(t, f.cwd, env, args...)
		if res.code != 0 || !strings.HasSuffix(res.stdout, "edge:,,\n") {
			t.Fatalf("%q: exit %d stdout %q stderr %q", args, res.code, res.stdout, res.stderr)
		}
	}
	f.assertClean(t)
}

// helperProbe calls the shared helper for FIXTURE_HOST, as a recipe does.
const helperProbe = `exec bash -c 'SCRIPTS_DIR=$FIXTURE_SCRIPTS; . "$SCRIPTS_DIR/lib/common.sh"; RECIPE_HAS_DRY_RUN=true . "$SCRIPTS_DIR/recipes/lib.sh"; recipe_maybe_add_edge_http_domain "$FIXTURE_HOST"'`

// newEdgeFixture records every start of ssh, scp, sudo, main.sh and the binary of the checkout. It
// returns the path that replaces /etc/caddy/Caddyfile in lib.sh; the file does not exist yet.
func newEdgeFixture(t *testing.T) (installFixture, string) {
	t.Helper()
	f := newInstallFixture(t)
	root := filepath.Dir(f.cwd)
	scripts := filepath.Join(f.cwd, "scripts")
	for _, path := range []string{filepath.Join(root, "bin", "sudo"), filepath.Join(scripts, "main.sh"), filepath.Join(f.cwd, "bin", "netcup-kube")} {
		writeFile(t, path, fakeRemote, 0755)
	}
	lib, caddyfile := filepath.Join(scripts, "recipes", "lib.sh"), filepath.Join(root, "Caddyfile")
	content := readFile(t, lib)
	if !strings.Contains(content, "/etc/caddy/Caddyfile") {
		t.Fatal("lib.sh does not name the Caddyfile")
	}
	writeFile(t, lib, strings.ReplaceAll(content, "/etc/caddy/Caddyfile", caddyfile), 0755)
	f.env = append(f.env, "FIXTURE_SCRIPTS="+scripts, "FIXTURE_HOST=cd.example.com")
	return f, caddyfile
}

// edgeCommands returns the printed lines that hold an edge command.
func edgeCommands(stdout string) []string {
	var commands []string
	for _, line := range strings.Split(stdout, "\n") {
		if strings.Contains(line, "--add-domains") {
			commands = append(commands, strings.TrimSpace(line))
		}
	}
	return commands
}

func TestEdgeStepOnlyPrints(t *testing.T) {
	f, caddyfile := newEdgeFixture(t)
	cwd := filepath.Join(f.cwd, "bin")
	own := filepath.Join(cwd, "config", "netcup-kube.env")
	writeFile(t, own, "KUBECONFIG=\""+f.bKubeconfig+"\"\nNETCUP_KUBE_CONTEXT=ctx-b\n", 0600)
	executable, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	quote := func(s string) string { return strings.ReplaceAll(s, " ", `\ `) }
	remote := func(bin, file string) string {
		return quote(bin) + " remote --config " + file + " run -- dns --type edge-http --add-domains cd.example.com"
	}
	local := "sudo " + quote(executable) + " dns --type edge-http --add-domains cd.example.com"
	env := append(f.env, "PROBE="+helperProbe, "NETCUP_KUBE_CONFIG_SOURCE=/ambient/a.env")
	defaults := withoutEnv(env, "KUBECONFIG", "NETCUP_KUBE_CONTEXT")
	hosts := []string{"--host", "cd.example.com", "--admin-host=admin.example.com"}
	for _, tc := range []struct {
		name     string
		onServer bool
		env      []string
		args     []string // of install, nil to start the helper directly
		config   string   // in the printed update commands
		want     string
	}{
		{"selected file", false, env, []string{"--env-file", f.bEnv}, quote(f.bEnv), remote(executable, quote(f.bEnv))},
		{"selected file on the server", true, env, []string{"--env-file", f.bEnv}, quote(f.bEnv), remote(executable, quote(f.bEnv))},
		{"selected file, dry run", false, append(env, "DRY_RUN=true"), []string{"--env-file", f.bEnv}, quote(f.bEnv), remote(executable, quote(f.bEnv))},
		{"default file", false, defaults, []string{}, quote(own), remote(executable, quote(own))},
		{"default file on the server", true, defaults, []string{}, quote(own), local},
		{"no file", false, env, []string{}, "<deployment.env>", remote(executable, "<deployment.env>")},
		{"no file on the server", true, env, []string{}, "<deployment.env>", local},
		{"direct", false, f.env, nil, "<deployment.env>", remote(filepath.Join(f.cwd, "scripts")+"/../bin/netcup-kube", "<deployment.env>")},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if err := os.RemoveAll(caddyfile); err != nil {
				t.Fatal(err)
			}
			if tc.onServer {
				writeFile(t, caddyfile, "by hand", 0600)
			}
			var stdout string
			if tc.args == nil {
				cmd := exec.Command("/bin/sh", "-c", helperProbe)
				cmd.Dir, cmd.Env = cwd, tc.env
				out, err := cmd.CombinedOutput()
				if err != nil {
					t.Fatalf("%v: %s", err, out)
				}
				stdout = string(out)
			} else {
				res := runCLI(t, cwd, tc.env, append(append([]string{"install", "probe"}, hosts...), tc.args...)...)
				if res.code != 0 || !strings.HasPrefix(res.stdout, "args:"+strings.Join(hosts, " ")+"\n") {
					t.Fatalf("exit %d stdout %q stderr %q", res.code, res.stdout, res.stderr)
				}
				stdout = res.stdout
			}
			if got := edgeCommands(stdout); len(got) != 1 || got[0] != tc.want {
				t.Errorf("commands %q, want %q", got, tc.want)
			}
			update := "Update the checkout on the server first ('remote --config " + tc.config + " git --branch main --pull', then 'remote --config " + tc.config + " build')"
			texts := []string{"changes only the host list", "wildcard certificate"}
			if tc.want != local {
				texts = append(texts, update, "An older checkout\n    rewrites the whole Caddyfile")
			} else if strings.Contains(stdout, "Update the checkout") || strings.Contains(stdout, "older checkout") {
				t.Errorf("update note for the local command: %s", stdout)
			}
			for _, text := range texts {
				if !strings.Contains(stdout, text) {
					t.Errorf("stdout lacks %q: %s", text, stdout)
				}
			}
			if hint := strings.Contains(stdout, "--no-tty --env-file <file with CONFIRM=true>"); hint != (tc.want != local) {
				t.Errorf("hint for a run without a TTY = %v: %s", hint, stdout)
			}
			if tc.onServer && readFile(t, caddyfile) != "by hand" {
				t.Error("the Caddyfile changed")
			}
			f.assertClean(t)
		})
	}
}

// The printed command reaches only the selected server with the exact host, and its failure does not
// change the result of the recipe that printed it.
func TestPrintedEdgeCommandRuns(t *testing.T) {
	f, _ := newEdgeFixture(t)
	const host = "cd.example.com;ssh $(evil) 'x'"
	res := runCLI(t, f.cwd, append(f.env, "PROBE="+helperProbe, "FIXTURE_HOST="+host), "install", "probe", "--env-file", f.bEnv)
	commands := edgeCommands(res.stdout)
	if res.code != 0 || len(commands) != 1 {
		t.Fatalf("exit %d commands %q stderr %q", res.code, commands, res.stderr)
	}
	f.assertClean(t)
	// The default file names A. The fixture makes it unreadable, and `remote` reads it before --config.
	defaultEnv := filepath.Join(f.cwd, "config", "netcup-kube.env")
	if err := os.Remove(defaultEnv); err != nil {
		t.Fatal(err)
	}
	writeFile(t, defaultEnv, "MGMT_HOST=a-mgmt.example\nMGMT_USER=a-user\n", 0600)
	bin := filepath.Join(filepath.Dir(f.cwd), "bin")
	payload := filepath.Join(f.bDir, "confirm.env")
	writeFile(t, payload, "CONFIRM=true\n", 0600)
	writeFile(t, filepath.Join(bin, "scp"), strings.Replace(fakeRemote, "exit 1", "exit 0", 1), 0755)
	for _, dnsExit := range []string{"0", "5"} {
		writeFile(t, filepath.Join(bin, "ssh"), strings.Replace(fakeRemote, "exit 1", `case "$*" in *"'dns'"*) exit `+dnsExit+` ;; esac`, 1), 0755)
		for _, extra := range []string{"", " --no-tty --env-file '" + payload + "'"} {
			if err := os.RemoveAll(f.remoteLog); err != nil {
				t.Fatal(err)
			}
			cmd := exec.Command("bash", "-c", strings.Replace(commands[0], " run -- ", " run"+extra+" -- ", 1))
			cmd.Dir, cmd.Env = f.cwd, append(f.env, "NETCUP_KUBE_TEST_RUN_MAIN=1")
			out, err := cmd.CombinedOutput()
			if (err == nil) != (dnsExit == "0") {
				t.Fatalf("dns exit %s: command ended with %v: %s", dnsExit, err, out)
			}
			log := readFile(t, f.remoteLog)
			if !strings.Contains(log, `'dns' '--type' 'edge-http' '--add-domains' 'cd.example.com;ssh $(evil) `) ||
				strings.Count(log, "-mgmt.example") != strings.Count(log, "b-user@b-mgmt.example") {
				t.Fatalf("remote calls %q", log)
			}
			if uploaded := strings.Contains(log, payload); uploaded != (extra != "") {
				t.Fatalf("payload uploaded = %v: %q", uploaded, log)
			}
		}
	}
}

// The dns command keeps its confirmation. The fixture only removes the check for root.
func TestDNSRefusesWithoutConfirmation(t *testing.T) {
	f := newInstallFixture(t)
	common := filepath.Join(f.cwd, "scripts", "lib", "common.sh")
	writeFile(t, common, readFile(t, common)+"\nrequire_root() { :; }\n", 0755)
	cmd := exec.Command(os.Args[0], "--env-file", f.bEnv, "dns", "--type", "edge-http", "--domains", "cd.example.com")
	cmd.Dir, cmd.Env = f.cwd, append(f.env, "NETCUP_KUBE_TEST_RUN_MAIN=1", "CONFIRM=")
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true} // no terminal
	out, err := cmd.CombinedOutput()
	if err == nil || !strings.Contains(string(out), "Non-interactive run requires CONFIRM=true. Refusing: This will overwrite /etc/caddy/Caddyfile and restart Caddy") {
		t.Fatalf("%v: %s", err, out)
	}
	f.assertClean(t)
}

// secretStub answers the reads of the Grafana password and of the application Secret by llm-proxy.
const secretStub = `case "$*" in *admin-password*) echo dA==; exit ;; esac
if [ "$1 $2" = "get secret" ]; then echo '{"apiVersion":"v1","kind":"Secret","metadata":{"name":"llm-proxy-secrets","namespace":"platform"},"data":{"MANAGEMENT_TOKEN":"dA==","ENCRYPTION_KEY":"aw=="}}'; fi
`

// forwardStub stands in for the port-forward to Grafana and records its process id. It lives until it
// is killed, except with FORWARD=fail. With FORWARD=silent it never reports a port.
const forwardStub = `if [ "$1" = port-forward ]; then
  echo $$ >> "$CALLS.pid"
  if [ "$*" != "port-forward --address 127.0.0.1 -n monitoring svc/kube-prometheus-stack-grafana :80" ]; then echo "unexpected: $*" >&2; exit 2; fi
  case "$FORWARD" in
    fail) echo "error: fixture has no Grafana pod" >&2; exit 1 ;;
    silent) echo "fixture waits for the pod" >&2 ;;
    *) echo "Forwarding from 127.0.0.1:41234 -> 3000" ;;
  esac
  exec /bin/sleep 30
fi
`

// curlStub records the URL and reports success for every host, so no caller retries. With
// FORWARD=ends, the port-forward ends during the health request.
const curlStub = `#!/bin/sh
case "$no_proxy $*" in "127.0.0.1 "*) ;; *http://127.0.0.1:*) echo "with no_proxy=$no_proxy:" >> "$CALLS.curl" ;; esac
for a in "$@"; do case "$a" in http*) echo "$a" >> "$CALLS.curl" ;; esac; done
if [ "$FORWARD" = ends ]; then
  pid=$(tail -n 1 "$CALLS.pid"); kill "$pid"; i=0
  while kill -0 "$pid" 2> /dev/null && [ $i -lt 100 ]; do /bin/sleep 0.01; i=$((i+1)); done
fi
echo 200
`

func TestRecipesLeaveEdgeAlone(t *testing.T) {
	f, _ := newEdgeFixture(t)
	bin := filepath.Join(filepath.Dir(f.cwd), "bin")
	writeFile(t, filepath.Join(bin, "kubectl"), stubTool+secretStub+forwardStub, 0755)
	writeFile(t, filepath.Join(bin, "helm"), stubTool+"[ \"$1\" != list ] || echo '[]'\n", 0755)
	writeFile(t, filepath.Join(bin, "curl"), curlStub, 0755)
	writeFile(t, filepath.Join(bin, "sleep"), "#!/bin/sh\n[ \"$FORWARD\" = silent ] || exec /bin/sleep 0.01\n", 0755)
	const health, imports = "http://127.0.0.1:41234/api/health\n", "http://127.0.0.1:41234/api/dashboards/import\n"
	const warning = "WARNING: Dashboard import encountered errors"
	for _, tc := range []struct {
		recipe, args string
		env          []string
		hosts        []string // of the printed commands
		code         int
		curl         string   // the requests; a new host is absent because Caddy does not serve it yet
		text         []string // of the output
	}{
		{"argo-cd", "--host cd.example.com", nil, []string{"cd.example.com"}, 0, "", nil},
		{"kube-prometheus-stack", "--host grafana.example.com", nil, []string{"grafana.example.com"}, 0, health + strings.Repeat(imports, 3),
			[]string{"Dashboard import complete!", " --context ctx-b port-forward -n monitoring svc/kube-prometheus-stack-grafana 3000:80"}},
		{"kube-prometheus-stack", "--host grafana.example.com", []string{"FORWARD=fail"}, []string{"grafana.example.com"}, 0, "",
			[]string{"kubectl port-forward ended: error: fixture has no Grafana pod", warning}},
		{"kube-prometheus-stack", "--host grafana.example.com", []string{"FORWARD=silent"}, []string{"grafana.example.com"}, 0, "",
			[]string{"kubectl port-forward reported no local port in time: fixture waits for the pod", warning}},
		{"kube-prometheus-stack", "--host grafana.example.com", []string{"FORWARD=ends"}, []string{"grafana.example.com"}, 0, health,
			[]string{"kubectl port-forward ended: Forwarding from", warning}},
		{"gway", "--db-driver sqlite --host llm.example.com --admin-host admin.example.com", nil, []string{`llm.example.com\,admin.example.com`}, 0, "", nil},
		{"gway", "--db-driver sqlite --admin-host=admin.example.com", []string{"DRY_RUN=true"}, []string{"admin.example.com"}, 0, "", nil},
		{"gway", "--db-driver sqlite", nil, nil, 0, "", nil},
		{"probe", "--host cd.example.com", []string{"PROBE=exit 7"}, nil, 7, "", nil},
	} {
		for _, direct := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s %s %v direct=%v", tc.recipe, tc.args, tc.env, direct), func(t *testing.T) {
				for _, suffix := range []string{".curl", ".pid"} {
					if err := os.RemoveAll(f.calls + suffix); err != nil {
						t.Fatal(err)
					}
				}
				args := strings.Fields(tc.args)
				var code int
				var stdout, stderr string
				if direct {
					cmd := exec.Command(filepath.Join(f.cwd, "scripts", "recipes", tc.recipe, "install.sh"), args...)
					cmd.Dir, cmd.Env = f.cwd, append(append(f.env, "KUBECONFIG="+f.bKubeconfig, "NETCUP_KUBE_BIN="+os.Args[0], "NETCUP_KUBE_TEST_RUN_MAIN=1"), tc.env...)
					out, _ := cmd.CombinedOutput()
					code, stdout = cmd.ProcessState.ExitCode(), string(out)
				} else {
					res := runCLI(t, f.cwd, append(f.env, tc.env...), append(append([]string{"install", tc.recipe}, args...), "--env-file", f.bEnv)...)
					code, stdout, stderr = res.code, res.stdout, res.stderr
				}
				commands := edgeCommands(stdout)
				if code != tc.code || len(commands) != len(tc.hosts) {
					t.Fatalf("exit %d commands %q stdout %s stderr %s", code, commands, stdout, stderr)
				}
				for i, host := range tc.hosts {
					if !strings.HasSuffix(commands[i], " --add-domains "+host) {
						t.Errorf("command %q does not name %s", commands[i], host)
					}
				}
				if got := readFile(t, f.calls+".curl"); got != tc.curl {
					t.Errorf("curl contacted %q, want %q", got, tc.curl)
				}
				for _, text := range tc.text {
					if !strings.Contains(stdout+stderr, text) {
						t.Errorf("output lacks %q: stdout %s stderr %s", text, stdout, stderr)
					}
				}
				pids := strings.Fields(readFile(t, f.calls+".pid"))
				if (len(pids) == 1) != (tc.recipe == "kube-prometheus-stack") {
					t.Errorf("port-forward processes %q", pids)
				}
				for _, field := range pids {
					pid, err := strconv.Atoi(field)
					if err != nil {
						t.Fatal(err)
					}
					if err := syscall.Kill(pid, 0); err != syscall.ESRCH {
						_ = syscall.Kill(pid, syscall.SIGKILL)
						t.Errorf("port-forward process %d remains: %v", pid, err)
					}
				}
				f.assertClean(t)
			})
		}
	}
	// A direct script without a kubeconfig refuses and does not fetch one.
	cmd := exec.Command(filepath.Join(f.cwd, "scripts", "recipes", "gway", "install.sh"), "--host", "llm.example.com")
	cmd.Dir, cmd.Env = f.cwd, append(f.env, "KUBECONFIG="+filepath.Join(f.bDir, "none.yaml"))
	out, err := cmd.CombinedOutput()
	if err == nil || !strings.Contains(string(out), "none.yaml not found") || len(edgeCommands(string(out))) != 0 {
		t.Fatalf("%v: %s", err, out)
	}
	f.assertClean(t)
}

func TestLLMProxyHelmArguments(t *testing.T) {
	f, _ := newEdgeFixture(t)
	bin := filepath.Join(filepath.Dir(f.cwd), "bin")
	// The last assignment wins, so an update of the real pin does not change this test.
	conf := filepath.Join(f.cwd, "scripts", "recipes", "recipes.conf")
	writeFile(t, conf, readFile(t, conf)+"\nCHART_VERSION_LLM_PROXY=1.2.3\n", 0644)
	writeFile(t, filepath.Join(bin, "kubectl"), stubTool+secretStub, 0755)
	writeFile(t, filepath.Join(bin, "helm"), "#!/bin/sh\nprintf '%s\\n' \"$@\" >> \"$CALLS.helm\"\n", 0755)
	recipe := filepath.Join(f.cwd, "scripts", "recipes", "gway")
	run := func(t *testing.T, env []string, args ...string) (string, error) {
		t.Helper()
		for _, path := range []string{f.calls, f.calls + ".helm"} {
			if err := os.RemoveAll(path); err != nil {
				t.Fatal(err)
			}
		}
		cmd := exec.Command(filepath.Join(recipe, "install.sh"), append([]string{"--db-driver", "sqlite"}, args...)...)
		cmd.Dir, cmd.Env = f.cwd, append(append(f.env, "KUBECONFIG="+f.bKubeconfig, "NETCUP_KUBE_BIN="+os.Args[0], "NETCUP_KUBE_TEST_RUN_MAIN=1"), env...)
		out, err := cmd.CombinedOutput()
		return string(out), err
	}
	base := []string{"upgrade", "--install", "llm-proxy", "oci://ghcr.io/mfittko/charts/llm-proxy", "--namespace", "platform",
		"--values", filepath.Join(recipe, "values.yaml"), "--wait", "--timeout", "5m",
		"--set", "image.pullPolicy=Always", "--set", "podSecurityContext.runAsUser=100", "--set", "podSecurityContext.runAsGroup=101",
		"--set", "secrets.create=false",
		"--set", "secrets.managementToken.existingSecret.name=llm-proxy-secrets", "--set", "secrets.managementToken.existingSecret.key=MANAGEMENT_TOKEN",
		"--set", "secrets.encryptionKey.required=true",
		"--set", "secrets.encryptionKey.existingSecret.name=llm-proxy-secrets", "--set", "secrets.encryptionKey.existingSecret.key=ENCRYPTION_KEY",
		"--set-string", "env.REQUIRE_ENCRYPTION_KEY=true", "--set-string", "env.LLM_PROXY_EVENT_BUS=in-memory", "--set", "admin.enabled=true"}
	entry := func(key, host string, paths ...string) []string {
		args := []string{"--set-string", key + ".host=" + host}
		for i, path := range paths {
			args = append(args, "--set-string", fmt.Sprintf("%s.paths[%d].path=%s", key, i, path), "--set-string", fmt.Sprintf("%s.paths[%d].pathType=Prefix", key, i))
		}
		return args
	}
	one := slices.Concat([]string{"--set", "ingress.enabled=true"}, entry("ingress.hosts[0]", "a.example.com", "/v1", "/health"),
		[]string{"--set", "admin.ingress.enabled=true"}, entry("admin.ingress.hosts[0]", "c.example.com", "/"))
	list := slices.Concat([]string{"--set", "ingress.enabled=true"}, entry("ingress.hosts[0]", "a.example.com", "/v1", "/health"), entry("ingress.hosts[1]", "b.example.com", "/v1", "/health"),
		[]string{"--set", "admin.ingress.enabled=true"}, entry("admin.ingress.hosts[0]", "c.example.com", "/"), entry("admin.ingress.hosts[1]", "d.example.com", "/"))
	const all = "a.example.com,b.example.com,c.example.com,d.example.com"
	for _, tc := range []struct {
		name      string
		env, args []string
		ingress   []string
		domains   string // of the one printed Caddy command, "" for no command
	}{
		{"lists", nil, []string{"--host", "a.example.com,b.example.com", "--admin-host=c.example.com,d.example.com"}, list, all},
		{"lists from the environment", []string{"LLM_PROXY_HOST=a.example.com,b.example.com", "LLM_PROXY_ADMIN_HOST=c.example.com,d.example.com"}, nil, list, all},
		{"one name", nil, []string{"--host", "a.example.com", "--admin-host", "c.example.com"}, one, "a.example.com,c.example.com"},
		{"empty", nil, []string{"--host", "", "--admin-host="}, nil, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			out, err := run(t, tc.env, tc.args...)
			if err != nil {
				t.Fatalf("%v: %s", err, out)
			}
			if got, want := readFile(t, f.calls+".helm"), strings.Join(slices.Concat(base, []string{"--version", "1.2.3", "--set", "image.tag=1.2.3"}, tc.ingress), "\n")+"\n"; got != want {
				t.Errorf("helm arguments:\n%s\nwant:\n%s", got, want)
			}
			commands := edgeCommands(out)
			if tc.domains == "" && len(commands) == 0 {
				return
			}
			if len(commands) != 1 {
				t.Fatalf("commands %q", commands)
			}
			if note := "If Caddy does not serve " + tc.domains + " yet, run:"; !strings.Contains(out, note) {
				t.Errorf("output lacks %q: %s", note, out)
			}
			// A shell splits the printed command into these arguments.
			command := strings.Replace(commands[0], "<deployment.env>", "b.env", 1)
			argv, err := exec.Command("bash", "-c", "printf '%s\\n' "+command).Output()
			want := strings.Join([]string{os.Args[0], "remote", "--config", "b.env", "run", "--", "dns", "--type", "edge-http", "--add-domains", tc.domains}, "\n") + "\n"
			if err != nil || string(argv) != want {
				t.Errorf("%v: command %q gives %q, want %q", err, command, argv, want)
			}
		})
	}
	for _, value := range []string{"a.example.com,", ",a.example.com", "a.example.com,,b.example.com", ",", "a.example.com:443", "a.example.com, b.example.com", " ",
		"*.example.com", "A.example.com", "a..example.com", "-a.example.com", "a.example.com\nb.example.com", "a.example.com\n"} {
		for _, dryRun := range []string{"false", "true"} {
			for _, tc := range []struct {
				option    string
				env, args []string
			}{{"--host", nil, []string{"--host", value}}, {"--admin-host", []string{"LLM_PROXY_ADMIN_HOST=" + value}, nil}} {
				t.Run(fmt.Sprintf("refuses %s %q, dry run %s", tc.option, value, dryRun), func(t *testing.T) {
					out, err := run(t, append(tc.env, "DRY_RUN="+dryRun), tc.args...)
					if err == nil || !strings.Contains(out, tc.option+" must be a comma-separated list of lowercase DNS names") {
						t.Errorf("%v: %s", err, out)
					}
					if calls := readFile(t, f.calls) + readFile(t, f.calls+".helm"); calls != "" {
						t.Errorf("the recipe called %q", calls)
					}
				})
			}
		}
	}

	chart := filepath.Join(f.bDir, "chart")
	if err := os.MkdirAll(chart, 0755); err != nil {
		t.Fatal(err)
	}
	writeFile(t, filepath.Join(chart, "Chart.yaml"), "name: llm-proxy\n", 0644)
	oldVersion := []string{"LLM_PROXY_CHART_VERSION=0.1.4"}
	for _, tc := range []struct {
		name         string
		env, args    []string
		version, tag string // version is "" for a local chart
		repo         string // "" for the address in values.yaml
	}{
		{"pin", nil, nil, "1.2.3", "1.2.3", ""},
		{"option", nil, []string{"--chart-version", "0.1.4"}, "0.1.4", "0.1.4", ""},
		{"environment", oldVersion, nil, "0.1.4", "0.1.4", ""},
		{"option before environment", oldVersion, []string{"--chart-version=0.1.5"}, "0.1.5", "0.1.5", ""},
		{"image tag", nil, []string{"--image-tag", "dev"}, "1.2.3", "dev", ""},
		{"option and image tag", nil, []string{"--image-tag=dev", "--chart-version", "0.1.4"}, "0.1.4", "dev", ""},
		{"way back", nil, []string{"--chart-version", "0.1.4", "--image-repo", "ghcr.io/mfittko/g-way", "--image-tag", "0.1.4"}, "0.1.4", "0.1.4", "ghcr.io/mfittko/g-way"},
		{"empty option", oldVersion, []string{"--chart-version="}, "1.2.3", "1.2.3", ""},
		{"empty environment", []string{"LLM_PROXY_CHART_VERSION="}, nil, "1.2.3", "1.2.3", ""},
		{"empty image tag", oldVersion, []string{"--image-tag="}, "0.1.4", "0.1.4", ""},
		{"local chart", nil, []string{"--chart-dir", chart}, "", "1.2.3", ""},
		{"local chart and option", nil, []string{"--chart-dir", chart, "--chart-version", "0.1.4"}, "", "0.1.4", ""},
	} {
		t.Run("version from "+tc.name, func(t *testing.T) {
			out, err := run(t, tc.env, tc.args...)
			if err != nil {
				t.Fatalf("%v: %s", err, out)
			}
			want, logs := slices.Clone(base), []string{"Image tag: " + tc.tag + "\n"}
			if tc.version == "" {
				want[3] = chart
			} else {
				want, logs = append(want, "--version", tc.version), append(logs, "Chart version: "+tc.version+"\n")
			}
			if tc.repo != "" {
				want = append(want, "--set", "image.repository="+tc.repo)
			}
			want = append(want, "--set", "image.tag="+tc.tag)
			if got := readFile(t, f.calls+".helm"); got != strings.Join(want, "\n")+"\n" {
				t.Errorf("helm arguments:\n%s\nwant:\n%s", got, strings.Join(want, "\n"))
			}
			for _, log := range logs {
				if !strings.Contains(out, log) {
					t.Errorf("output lacks %q: %s", log, out)
				}
			}
		})
	}
	for _, value := range []string{"^0.2.0", "~0.2", ">=0.1.0", "0.1.4 - 0.2.0", "0.2.x", "*", "0.2", "0.2.0.1", "v0.2.0", "0.2.0-rc.1", "latest", " ", "0.2.0 ", "0.2.0\n", "0.2.0,replicaCount=0"} {
		for _, tc := range []struct {
			name      string
			env, args []string
		}{
			{"option", nil, []string{"--chart-version", value}},
			{"environment, dry run", []string{"LLM_PROXY_CHART_VERSION=" + value, "DRY_RUN=true"}, nil},
			{"option with a local chart", nil, []string{"--chart-dir", chart, "--chart-version=" + value}},
		} {
			t.Run(fmt.Sprintf("refuses version %q from %s", value, tc.name), func(t *testing.T) {
				out, err := run(t, tc.env, tc.args...)
				if err == nil || !strings.Contains(out, "--chart-version must be one version of the form X.Y.Z") {
					t.Errorf("%v: %s", err, out)
				}
				if calls := readFile(t, f.calls) + readFile(t, f.calls+".helm"); calls != "" {
					t.Errorf("the recipe called %q", calls)
				}
			})
		}
	}
}

// monitoringStub stands in for kubectl and helm. It records all arguments in one line, and the values
// that helm reads from stdin. FAIL names the start of the call that fails.
const monitoringStub = `#!/bin/sh
printf '%s %s\n' "${0##*/}" "$*" >> "$CALLS"
case "${0##*/} $*" in "${FAIL:-none}"*) echo "fixture failure" >&2; exit 1 ;; esac
case "${0##*/} $*" in
  "helm list "*) printf '%s\n' "$RELEASE" ;;
  "helm show crds "*) echo "kind: CustomResourceDefinition" ;;
  "helm upgrade "*) cat > "$CALLS.values" ;;
  "kubectl create namespace "*) echo "kind: Namespace" ;;
  "kubectl get secret "*" -o name --ignore-not-found") printf '%s' "$SECRET" ;;
  "kubectl apply --server-side "* | "kubectl wait "*) grep -qx "kind: CustomResourceDefinition" || exit 1 ;;
  "kubectl port-forward "*) exit 1 ;;
esac
`

func TestKubePrometheusStackUpdate(t *testing.T) {
	f, _ := newEdgeFixture(t)
	bin := filepath.Join(filepath.Dir(f.cwd), "bin")
	for _, name := range []string{"kubectl", "helm"} {
		writeFile(t, filepath.Join(bin, name), monitoringStub, 0755)
	}
	recipe := filepath.Join(f.cwd, "scripts", "recipes", "kube-prometheus-stack")
	conf := filepath.Join(f.cwd, "scripts", "recipes", "recipes.conf")
	// The last assignment wins, so an update of the real pin does not change this test.
	writeFile(t, conf, readFile(t, conf)+"\nCHART_VERSION_KUBE_PROMETHEUS_STACK=96.13.1\n", 0644)
	release := func(version, status string) string {
		return "- app_version: v0.1.0\n  chart: kube-prometheus-stack-" + version + "\n  name: kube-prometheus-stack\n  namespace: monitoring\n  revision: \"2\"\n  status: " + status + "\n  updated: 2026-01-01 00:00:00 +0000 UTC"
	}
	const (
		list   = "kubectl config current-context\nhelm list -n monitoring --filter ^kube-prometheus-stack$ --deployed --failed --pending --uninstalling -o yaml\n"
		secret = "kubectl get secret kube-prometheus-stack-grafana -n monitoring -o name --ignore-not-found\n"
		crds   = "helm show crds prometheus-community/kube-prometheus-stack --version 96.13.1\n"
		apply  = "kubectl apply --server-side --force-conflicts -f -\n"
		wait   = "kubectl wait --for=condition=Established --timeout=1m -f -\n"
		dash   = "--password=-Aa1\\&$x: #{}"
	)
	upgrade := "helm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack --namespace monitoring --version 96.13.1 --values " +
		filepath.Join(recipe, "values.yaml") + " --values - --wait --timeout 10m\n"
	const unreadable = "Could not read a usable state of the Helm release"
	const control = "--password must not contain control characters."
	const existing = "To keep the existing password, rerun without --password. To change it, first change the password in Grafana, then update the Secret kube-prometheus-stack-grafana."
	deployed := release("80.6.0", "deployed")
	for _, tc := range []struct {
		name, release, secret, fail string
		args                        []string
		want                        string // of the output of a refusal, "" for a completed run
		calls                       string // all calls of a refusal before any change; "" when changes are allowed
		values                      string // that helm reads from stdin
	}{
		{name: "no release", release: "[]"},
		{name: "equal version", release: release("96.13.1", "deployed")},
		{name: "older version", release: deployed, secret: "secret/kube-prometheus-stack-grafana"},
		{name: "failed release", release: release("80.6.0", "failed")},
		{name: "newer version", release: release("100.0.0", "deployed"), want: "The installed chart 100.0.0 is newer than the chart 96.13.1", calls: list},
		{name: "newer failed release", release: release("96.13.2", "failed"), want: "The installed chart 96.13.2 is newer", calls: list},
		{name: "pending upgrade", release: release("80.6.0", "pending-upgrade"), want: "helm rollback kube-prometheus-stack <revision> --namespace monitoring", calls: list},
		{name: "pending install", release: release("96.13.1", "pending-install"), want: "run the recipe with --uninstall instead", calls: list},
		{name: "uninstalling", release: release("80.6.0", "uninstalling"), want: unreadable, calls: list},
		{name: "no status", release: strings.Replace(deployed, "status:", "state:", 1), want: unreadable, calls: list},
		{name: "failed read", release: "[]", fail: "helm list", want: unreadable, calls: list},
		{name: "empty output", want: unreadable, calls: list},
		{name: "no version", release: release("", "deployed"), want: unreadable, calls: list},
		{name: "malformed version", release: release("80.6", "deployed"), want: unreadable, calls: list},
		{name: "two releases", release: deployed + "\n" + deployed, want: unreadable, calls: list},

		{name: "CRDs not loaded", release: deployed, fail: "helm show crds", want: "Could not load the CRDs"},
		{name: "CRDs not applied", release: deployed, fail: "kubectl apply --server-side", want: "Could not apply the CRDs"},
		{name: "CRDs not ready", release: deployed, fail: "kubectl wait", want: "The CRDs are not ready"},

		{name: "password", release: "[]", args: []string{"--password", "s3cret"}, values: "grafana: {adminPassword: 's3cret'}"},
		{name: "password of digits", release: "[]", args: []string{"--password", "0123456"}, values: "grafana: {adminPassword: '0123456'}"},
		{name: "password with a comma, an equals sign and quotes", release: "[]", args: []string{"--password", `a,b=c'd"e`}, values: `grafana: {adminPassword: 'a,b=c''d"e'}`},
		{name: "password with other special characters", release: "[]", args: []string{dash}, values: `grafana: {adminPassword: '-Aa1\&$x: #{}'}`},
		{name: "password with a newline", release: "[]", args: []string{"--password", "s3cret\nx"}, want: control},
		{name: "password with a carriage return", release: "[]", args: []string{"--password", "s3cret\rx"}, want: control},
		{name: "password with a Secret", release: deployed, secret: "secret/kube-prometheus-stack-grafana", args: []string{"--password", "s3cret"}, want: existing, calls: list + secret},
		{name: "password with an unreadable Secret", release: "[]", fail: "kubectl get secret", args: []string{"--password", "s3cret"}, want: "Could not read the cluster state. Nothing was changed.", calls: list + secret},
	} {
		// /bin/bash of macOS is version 3.2, which quotes differently.
		for _, shell := range []string{"bash", "/bin/bash"} {
			t.Run(tc.name+" "+shell, func(t *testing.T) {
				for _, path := range []string{f.calls, f.calls + ".values"} {
					if err := os.RemoveAll(path); err != nil {
						t.Fatal(err)
					}
				}
				cmd := exec.Command(shell, append([]string{filepath.Join(recipe, "install.sh")}, tc.args...)...)
				cmd.Dir, cmd.Env = f.cwd, append(f.env, "KUBECONFIG="+f.bKubeconfig, "RELEASE="+tc.release, "SECRET="+tc.secret, "FAIL="+tc.fail)
				output, err := cmd.CombinedOutput()
				out, calls := string(output), readFile(t, f.calls)
				if (err == nil) != (tc.want == "") || !strings.Contains(out, tc.want) {
					t.Fatalf("%v, want %q: %s", err, tc.want, out)
				}
				for _, arg := range tc.args {
					if value := strings.TrimPrefix(arg, "--password="); value != "--password" && strings.Contains(calls+out, value) {
						t.Errorf("the password is in the arguments or in the output: %s%s", calls, out)
					}
				}
				if tc.want != "" {
					if strings.Contains(calls, "helm upgrade") {
						t.Errorf("the chart was touched: %s", calls)
					}
					if before := tc.calls != "" || tc.want == control; before && calls != tc.calls {
						t.Errorf("calls %q, want %q", calls, tc.calls)
					}
					return
				}
				if !strings.HasPrefix(calls, list) || !strings.Contains(calls, crds+apply+wait+upgrade) || strings.Count(calls, "helm upgrade") != 1 {
					t.Errorf("calls:\n%s", calls)
				}
				if got := readFile(t, f.calls+".values"); got != tc.values+"\n" {
					t.Errorf("values on stdin %q, want %q", got, tc.values)
				}
				f.assertClean(t)
			})
		}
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
		{[]string{"remote", "--config", ambient, "install", "argo-cd"}, "unresolved ${TUNNEL_HOST}"},
		{[]string{"remote", "--host", "b-host.example", "--config", ambient, "install", "argo-cd"}, "unresolved ${TUNNEL_HOST}"},
		{[]string{"remote", "--config", file("user.env", "MGMT_HOST=b-mgmt.example\nMGMT_USER=${DEFAULT_USER}\n"), "install", "argo-cd"}, "unresolved ${DEFAULT_USER}"},
		{[]string{"remote", "--config", file("assigned.env", "TUNNEL_HOST=b-mgmt.example\nMGMT_HOST=${TUNNEL_HOST}\n"), "install", "argo-cd"}, "cubeadmin@b-mgmt.example"},
		{[]string{"remote", "--config", file("other.env", "MGMT_HOST=${B_HOST}\n"), "install", "argo-cd"}, "cubeadmin@b-mgmt.example"},
		{[]string{"remote", "--host", "b-host.example", "--config", "none.env", "install", "argo-cd"}, "cubeadmin@b-host.example"},
		{[]string{"--env-file", f.bEnv, "remote", "run", "pair"}, ""},
		{[]string{"remote", "run", "--env-file", f.bEnv, "pair"}, ""},
		{[]string{"remote", "git", "--env-file", f.bEnv}, ""},
		{[]string{"--env-file", f.bEnv, "remote", "install", "argo-cd"}, ""},
		{[]string{"remote", "install", "--env-file=" + f.bEnv, "argo-cd"}, ""},
		{[]string{"remote", "install", "--config", "", "argo-cd"}, ""},
		{[]string{"remote", "--config=", "install", "argo-cd"}, ""},
		{[]string{"remote", "install", "--host", "--no-tty", "argo-cd"}, ""},
		{[]string{"remote", "install", "--config"}, ""},
		{[]string{"remote", "--config=", "run", "pair"}, ""},
		{[]string{"remote", "--host=", "--config", f.bEnv, "git"}, ""},
		{[]string{"remote", "install", "argo-cd", "--env-file", f.bEnv}, ""},
		{[]string{"remote", "install", "argo-cd", "--env-file=" + f.bEnv}, ""},
		{[]string{"remote", "install", "argo-cd", "--config", f.bEnv}, ""},
		{[]string{"remote", "--pubkey", "k", "--config", f.bEnv, "install", "argo-cd"}, ""},
		{[]string{"--dry-run", "remote", "--config", f.bEnv, "install", "argo-cd"}, "b-user@b-mgmt.example"},
		{[]string{"remote", "install", "--dry-run-write-files", "--host", "b-host.example", "argo-cd"}, "a-user@b-host.example"},
		{[]string{"remote", "--config", f.bEnv, "install", "argo-cd", "--env-file", "server.env"}, "b-user@b-mgmt.example"},
		{[]string{"remote", "--config", f.bEnv, "install", "argo-cd"}, "b-user@b-mgmt.example"},
		{[]string{"remote", "--config=" + f.bEnv, "install", "argo-cd"}, "b-user@b-mgmt.example"},
		{[]string{"remote", "install", "--config", f.bEnv, "--env-file", f.bEnv, "argo-cd"}, "b-user@b-mgmt.example"},
		{[]string{"remote", "--host", "b-host.example", "--user", "ops", "install", "argo-cd"}, "ops@b-host.example"},
		{[]string{"remote", "--host", "b-host.example", "run", "--env-file", f.bEnv, "install", "argo-cd"}, "a-user@b-host.example"},
		{[]string{"remote", "install", "argo-cd"}, "a-user@a-mgmt.example"},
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
			call := "'install' 'argo-cd'"
			for _, arg := range tc.args {
				if strings.HasPrefix(arg, "--dry-run") {
					call = "'install' '" + arg + "' 'argo-cd'"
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
