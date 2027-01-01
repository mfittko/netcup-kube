package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"syscall"
	"testing"
)

// appStub stands in for kubectl. It records the context and the arguments of each cluster call. A
// patch becomes the new state of the Deployment, so a later get returns what the patch wrote.
const appStub = `#!/bin/sh
if [ "$1" = config ]; then
  while [ "$1" != --kubeconfig ]; do shift; done
  exec cat "$2"
fi
{ sed 's/.*"current-context":"\([^"]*\)".*/\1/' "${KUBECONFIG%%:*}" | tr -d '\n'; printf ' %s' "$@"; echo; } >> "$CALLS"
[ "$1" = -n ] || set -- -n "" "$@" # "get nodes -A" reads the file "nodes"
state="$STATE/${4##*/}"
case "$3" in
get) [ -z "$INTERRUPT" ] || { kill -TERM $PPID; exec sleep 30; }; [ -f "$state" ] || { echo "Error from server (NotFound): $4" >&2; exit 1; }; cat "$state" ;;
patch) [ "$CONFLICT" != "${4##*/}" ] || { echo 'Error from server (Conflict)' >&2; exit 1; }; printf '%s' "$7" > "$state" ;;
exec) exit 7 ;;
*) exit 64 ;;
esac
`

// The CLI child process of a test uses the file TEST_TTY as its terminal.
func init() {
	if path := os.Getenv("TEST_TTY"); path != "" {
		ttyPath = path
	}
}

type appFixture struct {
	installFixture
	state string
}

func newAppFixture(t *testing.T) appFixture {
	t.Helper()
	f := appFixture{installFixture: newInstallFixture(t), state: t.TempDir()}
	bin := filepath.Join(filepath.Dir(f.cwd), "bin")
	writeFile(t, filepath.Join(bin, "kubectl"), appStub, 0755)
	writeFile(t, filepath.Join(bin, "pbcopy"), "#!/bin/sh\necho \"args:$*\" > \"$CLIP\"\ntee -a \"$CLIP\"\ncat \"$CLIP\" >&2\nexit \"${PBCOPY_EXIT:-0}\"\n", 0755)
	f.env = append(f.env, "STATE="+f.state, "CLIP="+filepath.Join(f.state, "clip"))
	return f
}

func (f appFixture) deploy(t *testing.T, name, annotations string, wanted, ready int) {
	t.Helper()
	writeFile(t, filepath.Join(f.state, name), fmt.Sprintf(
		`{"metadata":{"resourceVersion":"41","annotations":{%s}},"spec":{"replicas":%d},"status":{"readyReplicas":%d}}`, annotations, wanted, ready), 0600)
}

// app runs "netcup-kube app" without a controlling terminal and returns the cluster calls of this run.
func (f appFixture) app(t *testing.T, env []string, args ...string) (cliResult, string) {
	t.Helper()
	var stdout bytes.Buffer
	res, calls := f.appTo(t, &stdout, env, args...)
	res.stdout = stdout.String()
	return res, calls
}

func (f appFixture) appTo(t *testing.T, stdout io.Writer, env []string, args ...string) (cliResult, string) {
	t.Helper()
	return f.runTo(t, stdout, env, append([]string{"app"}, args...)...)
}

func (f appFixture) runTo(t *testing.T, stdout io.Writer, env []string, args ...string) (cliResult, string) {
	t.Helper()
	if err := os.RemoveAll(f.calls); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(os.Args[0], args...)
	cmd.Dir, cmd.Env = f.cwd, append(append(f.env, "NETCUP_KUBE_TEST_RUN_MAIN=1"), env...)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	var stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = stdout, &stderr
	var exitErr *exec.ExitError
	if err := cmd.Run(); err != nil && !errors.As(err, &exitErr) {
		t.Fatal(err)
	}
	f.assertClean(t)
	return cliResult{"", stderr.String(), cmd.ProcessState.ExitCode()}, readFile(t, f.calls)
}

const (
	getProxy   = "ctx-b -n platform get deployment/llm-proxy -o json\n"
	getAdmin   = "ctx-b -n platform get deployment/llm-proxy-admin -o json\n"
	patchProxy = "ctx-b -n platform patch deployment/llm-proxy --type=merge -p "
	patchAdmin = "ctx-b -n platform patch deployment/llm-proxy-admin --type=merge -p "
)

func TestAppStopAndStartRestoreReplicas(t *testing.T) {
	f := newAppFixture(t)
	f.deploy(t, "llm-proxy", "", 2, 2)
	f.deploy(t, "llm-proxy-admin", "", 1, 1)
	for _, step := range []struct{ verb, patches, stdout string }{
		{"stop", patchProxy + `{"metadata":{"annotations":{"netcup-kube/replicas":"2"},"resourceVersion":"41"},"spec":{"replicas":0}}` + "\n" +
			patchAdmin + `{"metadata":{"annotations":{"netcup-kube/replicas":"1"},"resourceVersion":"41"},"spec":{"replicas":0}}` + "\n",
			"deployment llm-proxy: from 2 to 0 replicas\n"},
		{"stop", "", "deployment llm-proxy: 0 replicas, unchanged\n"},
		{"start", patchProxy + `{"metadata":{"resourceVersion":"41"},"spec":{"replicas":2}}` + "\n" +
			patchAdmin + `{"metadata":{"resourceVersion":"41"},"spec":{"replicas":1}}` + "\n",
			"deployment llm-proxy: from 0 to 2 replicas\n"},
		{"start", "", "deployment llm-proxy: 2 replicas, unchanged\n"},
	} {
		res, calls := f.app(t, []string{"CONFIRM=true"}, step.verb, "gway", "--env-file", f.bEnv)
		if res.code != 0 || calls != getProxy+getAdmin+step.patches {
			t.Fatalf("%s: exit %d stderr %s calls\n%s", step.verb, res.code, res.stderr, calls)
		}
		if !strings.HasPrefix(res.stdout, "target: context ctx-b, server https://b.example:6443, namespace platform\n"+step.stdout) {
			t.Fatalf("%s: stdout %s", step.verb, res.stdout)
		}
	}
}

func TestAppStartWithoutSavedNumberUsesOne(t *testing.T) {
	f := newAppFixture(t)
	f.deploy(t, "cloudroom", "", 0, 0)
	res, calls := f.app(t, []string{"CONFIRM=true"}, "start", "cloudroom", "--env-file", f.bEnv, "--namespace", "copy")
	want := "ctx-b -n copy get deployment/cloudroom -o json\n" +
		"ctx-b -n copy patch deployment/cloudroom --type=merge -p " + `{"metadata":{"resourceVersion":"41"},"spec":{"replicas":1}}` + "\n"
	if res.code != 0 || calls != want {
		t.Fatalf("exit %d stderr %s calls\n%s", res.code, res.stderr, calls)
	}
}

func TestAppScaleRefusesBeforeFirstChange(t *testing.T) {
	for _, tc := range []struct {
		name, verb, want string
		env, args        []string
		code             int
		setup            func(appFixture)
		calls            string
	}{
		{name: "missing workload", verb: "stop", env: []string{"CONFIRM=true"}, code: 1, want: "deployment llm-proxy-admin could not be read",
			setup: func(f appFixture) { _ = os.Remove(filepath.Join(f.state, "llm-proxy-admin")) }},
		{name: "missing workload", verb: "start", env: []string{"CONFIRM=true"}, code: 1, want: "deployment llm-proxy-admin could not be read",
			setup: func(f appFixture) { _ = os.Remove(filepath.Join(f.state, "llm-proxy-admin")) }},
		{name: "invalid saved number", verb: "start", env: []string{"CONFIRM=true"}, code: 1, want: `netcup-kube/replicas of deployment llm-proxy-admin is "0"`,
			setup: func(f appFixture) { f.deploy(t, "llm-proxy-admin", `"netcup-kube/replicas":"0"`, 0, 0) }},
		{name: "unreadable answer", verb: "stop", env: []string{"CONFIRM=true"}, code: 1, want: "deployment llm-proxy-admin could not be read",
			setup: func(f appFixture) { writeFile(t, filepath.Join(f.state, "llm-proxy-admin"), "{", 0600) }},
		{name: "no confirmation", verb: "stop", code: 1, want: "requires CONFIRM=true; refusing: stop gway"},
		{name: "no confirmation", verb: "start", code: 1, want: "requires CONFIRM=true; refusing: start gway"},
		{name: "dry run", verb: "stop", env: []string{"CONFIRM=true"}, args: []string{"--dry-run"}},
		{name: "dry run", verb: "start", env: []string{"CONFIRM=true"}, args: []string{"--dry-run"}},
		{name: "DRY_RUN variable", verb: "stop", env: []string{"CONFIRM=true", "DRY_RUN=true"}},
	} {
		t.Run(tc.verb+" "+tc.name, func(t *testing.T) {
			f := newAppFixture(t)
			wanted := map[string]int{"stop": 2, "start": 0}[tc.verb]
			f.deploy(t, "llm-proxy", "", wanted, wanted)
			f.deploy(t, "llm-proxy-admin", "", wanted, wanted)
			if tc.setup != nil {
				tc.setup(f)
			}
			res, calls := f.app(t, tc.env, append([]string{tc.verb, "gway", "--env-file", f.bEnv}, tc.args...)...)
			if res.code != tc.code || !strings.Contains(res.stderr, tc.want) || calls != getProxy+getAdmin {
				t.Fatalf("exit %d stderr %s calls\n%s", res.code, res.stderr, calls)
			}
		})
	}
}

func TestAppStopEndsAfterConflictOrInterrupt(t *testing.T) {
	f := newAppFixture(t)
	f.deploy(t, "llm-proxy", "", 2, 2)
	f.deploy(t, "llm-proxy-admin", "", 1, 1)
	for _, tc := range []struct {
		env, want string
		patches   int
	}{
		{"CONFLICT=llm-proxy", "deployment llm-proxy was not scaled", 1},
		{"INTERRUPT=1", "deployment llm-proxy could not be read: context canceled", 0}, // app checks that no private file stays
	} {
		res, calls := f.app(t, []string{"CONFIRM=true", tc.env}, "stop", "gway", "--env-file", f.bEnv)
		if res.code != 1 || !strings.Contains(res.stderr, tc.want) || strings.Count(calls, " patch ") != tc.patches {
			t.Fatalf("%s: exit %d stderr %s calls\n%s", tc.env, res.code, res.stderr, calls)
		}
	}
}

func TestAppStopRerunFinishesAfterConflict(t *testing.T) {
	f := newAppFixture(t)
	f.deploy(t, "llm-proxy", "", 2, 2)
	f.deploy(t, "llm-proxy-admin", "", 1, 1)
	stoppedProxy := `{"metadata":{"annotations":{"netcup-kube/replicas":"2"},"resourceVersion":"41"},"spec":{"replicas":0}}`
	stoppedAdmin := strings.Replace(stoppedProxy, `"2"`, `"1"`, 1)
	for _, step := range []struct {
		env, patches, stderr string
		code                 int
	}{
		{"CONFLICT=llm-proxy-admin", patchProxy + stoppedProxy + "\n" + patchAdmin + stoppedAdmin + "\n", "deployment llm-proxy-admin was not scaled", 1},
		{"CONFLICT=", patchAdmin + stoppedAdmin + "\n", "", 0},
	} {
		res, calls := f.app(t, []string{"CONFIRM=true", step.env}, "stop", "gway", "--env-file", f.bEnv)
		if res.code != step.code || !strings.Contains(res.stderr, step.stderr) || calls != getProxy+getAdmin+step.patches {
			t.Fatalf("%s: exit %d stderr %s calls\n%s", step.env, res.code, res.stderr, calls)
		}
		if got := readFile(t, filepath.Join(f.state, "llm-proxy")); got != stoppedProxy {
			t.Fatalf("%s: llm-proxy is %s", step.env, got)
		}
	}
}

func TestAppScaleEndsWhenThePreviewIsLost(t *testing.T) {
	f := newAppFixture(t)
	for verb, replicas := range map[string]int{"stop": 1, "start": 0} {
		f.deploy(t, "cloudroom", "", replicas, replicas)
		r, w, err := os.Pipe()
		if err != nil {
			t.Fatal(err)
		}
		_ = r.Close()
		// appTo checks that no private file stays.
		res, calls := f.appTo(t, w, []string{"CONFIRM=true"}, verb, "cloudroom", "--env-file", f.bEnv)
		_ = w.Close()
		if res.code != 1 || !strings.Contains(res.stderr, "broken pipe") || calls != "ctx-b -n cloudroom get deployment/cloudroom -o json\n" {
			t.Fatalf("%s: exit %d stderr %s calls\n%s", verb, res.code, res.stderr, calls)
		}
	}
}

func TestAppStopOnTerminalNeedsYes(t *testing.T) {
	const prompt = "stop cloudroom (type 'yes' to continue) [no]: "
	f := newAppFixture(t)
	tty := filepath.Join(f.state, "tty")
	for _, tc := range []struct {
		reply         string
		code, patches int
	}{{"no", 1, 0}, {"yes", 0, 1}} {
		f.deploy(t, "cloudroom", "", 1, 1)
		// The prompt overwrites the spaces, so the next read returns the reply.
		writeFile(t, tty, strings.Repeat(" ", len(prompt))+tc.reply+"\n", 0600)
		// CONFIRM=true does not replace the reply on a terminal.
		res, calls := f.app(t, []string{"CONFIRM=true", "TEST_TTY=" + tty}, "stop", "cloudroom", "--env-file", f.bEnv)
		if res.code != tc.code || strings.Count(calls, " patch ") != tc.patches || readFile(t, tty) != prompt+tc.reply+"\n" {
			t.Fatalf("%s: exit %d stderr %s terminal %q calls\n%s", tc.reply, res.code, res.stderr, readFile(t, tty), calls)
		}
	}
}

func TestAskNeedsYes(t *testing.T) {
	type tty struct {
		io.Reader
		io.Writer
	}
	for reply, ok := range map[string]bool{"yes\n": true, "y\n": false, "\n": false, "": false} {
		var prompt bytes.Buffer
		err := ask(context.Background(), tty{strings.NewReader(reply), &prompt}, "stop gway")
		if (err == nil) != ok || prompt.String() != "stop gway (type 'yes' to continue) [no]: " {
			t.Fatalf("%q: got %v after the prompt %q", reply, err, prompt.String())
		}
	}
	// An interrupt ends the prompt although no reply arrives.
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	silent, w := io.Pipe()
	defer func() { _ = w.Close() }()
	if err := ask(ctx, tty{silent, io.Discard}, "stop gway"); !errors.Is(err, context.Canceled) {
		t.Fatalf("got %v", err)
	}
}

func TestAppStatusAndShell(t *testing.T) {
	f := newAppFixture(t)
	f.deploy(t, "llm-proxy", "", 2, 1)
	f.deploy(t, "llm-proxy-admin", "", 0, 0)
	res, calls := f.app(t, nil, "status", "gway", "--env-file", f.bEnv)
	if res.code != 0 || calls != getProxy+getAdmin ||
		res.stdout != "namespace: platform\ndeployment llm-proxy: 1 ready, 2 wanted\ndeployment llm-proxy-admin: 0 ready, 0 wanted\n" {
		t.Fatalf("exit %d stdout %s stderr %s calls\n%s", res.code, res.stdout, res.stderr, calls)
	}
	res, calls = f.app(t, nil, "shell", "market-signals", "--env-file", f.bEnv)
	// 7 is the exit code of the remote shell in the stub.
	if res.code != 7 || calls != "ctx-b -n market-signals exec -it deployment/market-signals -c api -- sh -c "+loginShell+"\n" {
		t.Fatalf("exit %d stderr %s calls\n%s", res.code, res.stderr, calls)
	}
}

func TestLoginShellFallsBackToSh(t *testing.T) {
	sh, err := exec.LookPath("sh")
	if err != nil {
		t.Fatal(err)
	}
	for _, shells := range [][]string{{"sh"}, {"sh", "bash"}} {
		dir := t.TempDir()
		for _, name := range shells {
			writeFile(t, filepath.Join(dir, name), "#!"+sh+"\necho \"${0##*/} $*\"\n", 0755)
		}
		cmd := exec.Command(sh, "-c", loginShell)
		cmd.Env = []string{"PATH=" + dir}
		out, err := cmd.CombinedOutput()
		if want := shells[len(shells)-1] + " -l\n"; err != nil || string(out) != want {
			t.Fatalf("got %q (%v), want %q", out, err, want)
		}
	}
}

func TestAppSecretNeverPrintsTheValue(t *testing.T) {
	const marker = "MARKER-VALUE"
	encoded := base64.StdEncoding.EncodeToString([]byte(marker))
	f := newAppFixture(t)
	secret, clip := filepath.Join(f.state, "llm-proxy-secrets"), filepath.Join(f.state, "clip")
	getSecret := "ctx-b -n platform get secret/llm-proxy-secrets -o json\n"
	for _, tc := range []struct {
		name, secret, key, calls, want string
		env                            []string
		code                           int
	}{
		{name: "copied", key: "management-token", calls: getSecret},
		{name: "pbcopy fails", key: "management-token", calls: getSecret, env: []string{"PBCOPY_EXIT=3"}, code: 1, want: "pbcopy failed: exit status 3"},
		{name: "no key", secret: `{"data":{"OTHER":"` + encoded + `"}}`, key: "management-token", calls: getSecret, code: 1, want: "has no value for the key MANAGEMENT_TOKEN"},
		{name: "malformed answer", secret: `{"data":{"MANAGEMENT_TOKEN":"` + marker + `"}}`, key: "management-token", calls: getSecret, code: 1, want: "could not be parsed"},
		{name: "undeclared name", key: "ENCRYPTION_KEY", code: 1, want: `declares no password "ENCRYPTION_KEY"; declared: management-token`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if tc.secret == "" {
				tc.secret = `{"data":{"MANAGEMENT_TOKEN":"` + encoded + `"}}`
			}
			writeFile(t, secret, tc.secret, 0600)
			_ = os.Remove(clip)
			res, calls := f.app(t, tc.env, "secret", "gway", tc.key, "--env-file", f.bEnv)
			if res.code != tc.code || calls != tc.calls || !strings.Contains(res.stderr, tc.want) {
				t.Fatalf("exit %d stderr %s calls\n%s", res.code, res.stderr, calls)
			}
			for _, leak := range []string{marker, encoded} {
				if strings.Contains(res.stdout+res.stderr+calls, leak) {
					t.Fatalf("the value was printed: stdout %s stderr %s calls %s", res.stdout, res.stderr, calls)
				}
			}
			if tc.name == "copied" && readFile(t, clip) != "args:\n"+marker {
				t.Fatalf("clipboard %q", readFile(t, clip))
			}
		})
	}
	t.Run("without pbcopy", func(t *testing.T) {
		bin := filepath.Join(filepath.Dir(f.cwd), "bin")
		if err := os.Remove(filepath.Join(bin, "pbcopy")); err != nil {
			t.Fatal(err)
		}
		res, calls := f.app(t, []string{"PATH=" + bin}, "secret", "gway", "management-token", "--env-file", f.bEnv)
		if res.code != 1 || calls != "" || !strings.Contains(res.stderr, "needs pbcopy") {
			t.Fatalf("exit %d stderr %s calls\n%s", res.code, res.stderr, calls)
		}
	})
}

func TestAppRefusesRecipeBeforeClusterCall(t *testing.T) {
	const valid = `{"namespace":"n","workloads":["w"],"shell":{"workload":"w","container":"c"},"secrets":{"s":{"secret":"s","key":"k"}}}`
	f := newAppFixture(t)
	conf := filepath.Join(f.cwd, "scripts", "recipes", "probe", "app.conf")
	for _, tc := range []struct{ recipe, conf, want string }{
		{"none", "", "unknown recipe: none"},
		{"g-way", "", "unknown recipe: g-way"},
		{"llm-proxy", "", "unknown recipe: llm-proxy"},
		{"../recipes/cloudroom", "", "unknown recipe: ../recipes/cloudroom"},
		{"probe", "", "recipe probe has no app.conf"},
		{"probe", "NAMESPACE=n", "malformed"},
		{"probe", valid + "{}", "malformed"},
		{"probe", strings.Replace(valid, `"namespace"`, `"extra":1,"namespace"`, 1), "malformed"},
		{"probe", strings.Replace(valid, `"namespace":"n",`, "", 1), "malformed"},
		{"probe", strings.Replace(valid, `["w"]`, `["w",""]`, 1), "malformed"},
		{"probe", strings.Replace(valid, `"workload":"w"`, `"workload":"x"`, 1), "malformed"},
		{"probe", strings.Replace(valid, `,"container":"c"`, "", 1), "malformed"},
		{"probe", strings.Replace(valid, `,"key":"k"`, "", 1), "malformed"},
		{"probe", strings.Replace(valid, `{"s":{"secret":"s","key":"k"}}`, "{}", 1), "malformed"},
		{"probe", strings.Replace(valid, "{", `{"checks":{"i":"health"},`, 1), "malformed"},
		{"probe", strings.Replace(valid, "{", `{"checks":{"i":""},`, 1), "malformed"},
		{"probe", strings.Replace(valid, "{", `{"checks":{"":"/"},`, 1), "malformed"},
	} {
		if tc.conf != "" {
			writeFile(t, conf, tc.conf, 0600)
		}
		for _, args := range [][]string{{"status", tc.recipe}, {"check", tc.recipe}, {"stop", tc.recipe}, {"start", tc.recipe}, {"shell", tc.recipe}, {"secret", tc.recipe, "s"}} {
			res, calls := f.app(t, []string{"CONFIRM=true"}, append(args, "--env-file", f.bEnv)...)
			if res.code != 1 || calls != "" || !strings.Contains(res.stderr, tc.want) {
				t.Fatalf("%q with %s: exit %d stderr %s calls %s", args, tc.conf, res.code, res.stderr, calls)
			}
		}
	}
	// The same file without a defect is accepted, so each refusal above has its own cause.
	writeFile(t, conf, valid, 0600)
	f.deploy(t, "w", "", 1, 1)
	if res, _ := f.app(t, nil, "status", "probe", "--env-file", f.bEnv); res.code != 0 {
		t.Fatalf("valid file: exit %d stderr %s", res.code, res.stderr)
	}
}

func TestAppRefusesUnknownSubcommand(t *testing.T) {
	f := newAppFixture(t)
	res, calls := f.app(t, []string{"CONFIRM=true"}, "stpo", "gway", "--env-file", f.bEnv)
	if res.code != 1 || calls != "" || !strings.Contains(res.stderr, `unknown command "stpo"`) {
		t.Fatalf("exit %d stderr %s calls %s", res.code, res.stderr, calls)
	}
	res, calls = f.app(t, nil)
	if res.code != 0 || calls != "" || !strings.Contains(res.stdout, "Available Commands:") {
		t.Fatalf("without arguments: exit %d stdout %s stderr %s calls %s", res.code, res.stdout, res.stderr, calls)
	}
}

func TestAppTargetSelection(t *testing.T) {
	f := newAppFixture(t)
	f.deploy(t, "cloudroom", "", 1, 1)
	res, calls := f.app(t, nil, "status", "cloudroom", "--kubeconfig", f.bKubeconfig, "--context", "ctx-b")
	if want := "ctx-b -n cloudroom get deployment/cloudroom -o json\n"; res.code != 0 || calls != want {
		t.Fatalf("exit %d stderr %s calls %s", res.code, res.stderr, calls)
	}
	f.writeB(t, "https://127.0.0.1:1")
	res, calls = f.app(t, nil, "status", "cloudroom", "--env-file", f.bEnv)
	if res.code != 1 || calls != "" || !strings.Contains(res.stderr, "start the SSH tunnel") {
		t.Fatalf("closed tunnel: exit %d stderr %s calls %s", res.code, res.stderr, calls)
	}
	f.writeBEnv(t, "KUBECONFIG=\"b kubeconfig.json\"\nKUBE_TRANSPORT=ssh\nMGMT_HOST=b-mgmt.example\n")
	res, calls = f.app(t, nil, "status", "cloudroom", "--env-file", f.bEnv)
	if res.code != 1 || calls != "" || !strings.Contains(res.stderr, "KUBE_TRANSPORT=ssh is not supported") {
		t.Fatalf("ssh transport: exit %d stderr %s calls %s", res.code, res.stderr, calls)
	}
}

// TestAppConfMatchesRecipe compares each data file with the install script, the manifests and the README of its recipe.
func TestAppConfMatchesRecipe(t *testing.T) {
	oldDir, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chdir(oldDir) })
	if err := os.Chdir("../.."); err != nil {
		t.Fatal(err)
	}
	defaults := readFile(t, "scripts/recipes/recipes.conf")
	for recipe, want := range map[string]struct{ namespace, password, version string }{
		"cloudroom":      {"NAMESPACE_CLOUDROOM", "token", "IMAGE_CLOUDROOM"},
		"gway":           {"NAMESPACE_PLATFORM", "management-token", "CHART_VERSION_LLM_PROXY"},
		"market-signals": {"NAMESPACE_MARKET_SIGNALS", "login", "MARKET_SIGNALS_VERSION"},
	} {
		t.Run(recipe, func(t *testing.T) {
			namespace := want.namespace
			conf, err := loadAppConf(recipe)
			if err != nil {
				t.Fatal(err)
			}
			if _, ok := conf.Secrets[want.password]; !ok || len(conf.Secrets) != 1 {
				t.Errorf("app.conf declares the passwords %v, want only %q", conf.Secrets, want.password)
			}
			dir := filepath.Join("scripts", "recipes", recipe)
			install, files := readFile(t, filepath.Join(dir, "install.sh")), ""
			paths, _ := filepath.Glob(filepath.Join(dir, "*.*"))
			for _, path := range paths {
				files += readFile(t, path)
			}
			contains := func(text, want string) {
				t.Helper()
				if !strings.Contains(text, want) {
					t.Errorf("the recipe files do not contain %q", want)
				}
			}
			contains(defaults, "\n"+namespace+"="+conf.Namespace+"\n")
			contains(install, `NAMESPACE="${`+namespace+`}"`)
			if conf.Version != want.version {
				t.Errorf("app.conf names the version %q, want %q", conf.Version, want.version)
			}
			contains(defaults, "\n"+conf.Version+"=")
			contains(install, "${"+conf.Version+"}")
			contains(files, "/"+conf.Shell.Workload+" -c "+conf.Shell.Container+" ")
			if recipe == "cloudroom" {
				// The example commands in the README and install.sh satisfy the check above, so read the manifest itself.
				contains(readFile(t, filepath.Join(dir, "manifests.yaml")), "\n        - name: "+conf.Shell.Container+"\n          image: ")
			}
			if recipe == "gway" {
				// The Deployments come from the external chart, which names them after the release.
				contains(install, "\nRELEASE=\""+conf.Workloads[0]+"\"\n")
				contains(install, `--set "admin.enabled=true"`)
				if !slices.Equal(conf.Workloads, []string{"llm-proxy", conf.Workloads[0] + "-admin"}) {
					t.Errorf("workloads %q", conf.Workloads)
				}
				secret := conf.Secrets["management-token"]
				contains(install, `SECRET_NAME="${RELEASE}`+strings.TrimPrefix(secret.Secret, conf.Workloads[0])+`"`)
				contains(install, "secrets.managementToken.existingSecret.key="+secret.Key+`"`)
				// The chart names each Ingress after its Deployment.
				if len(conf.Checks) != 2 {
					t.Errorf("checks %q", conf.Checks)
				}
				contains(install, `add_ingress_hosts ingress "${HOSTNAME_MAIN}" /v1 `+conf.Checks[conf.Workloads[0]]+"\n")
				contains(install, `add_ingress_hosts admin.ingress "${HOSTNAME_ADMIN}" `+conf.Checks[conf.Workloads[1]]+"\n")
				return
			}
			if len(conf.Checks) != 0 {
				t.Errorf("the recipe has no Ingress, app.conf has the checks %q", conf.Checks)
			}
			var names []string
			for _, m := range regexp.MustCompile(`(?:deployment/|kind: Deployment\nmetadata:\n  name: )([a-z-]+)`).FindAllStringSubmatch(files, -1) {
				names = append(names, m[1])
			}
			slices.Sort(names)
			if names = slices.Compact(names); !slices.Equal(names, conf.Workloads) {
				t.Errorf("the recipe has the Deployments %q, app.conf has %q", names, conf.Workloads)
			}
			for _, s := range conf.Secrets {
				contains(install, "write_secret create "+s.Secret+" "+s.Key+" ")
			}
		})
	}
}
