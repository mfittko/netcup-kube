package gharunners

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/mfittko/netcup-kube/internal/recipes"
)

const sentinel = "TOKEN-SENTINEL"
const ownedValues = `{ "githubConfigSecret": "gha-app-github", "runnerScaleSetName": "app", "githubConfigUrl": "https://github.com/o/app" }`
const listed = `{"items":[{"kind":"Secret","metadata":{"name":"sh.helm.release.v1.app.v1","namespace":"arc-runners","labels":{"name":"app","owner":"helm","status":"unknown"}}}]}`
const noReleases = `{"items":[]}`

// TestMain isolates the tests from the invoking shell's Helm settings; cases that need one set it with t.Setenv.
func TestMain(m *testing.M) {
	for _, variable := range os.Environ() {
		if key, _, _ := strings.Cut(variable, "="); key == "HELM_DRIVER" || strings.HasPrefix(key, "HELM_KUBE") {
			os.Unsetenv(key)
		}
	}
	os.Exit(m.Run())
}

type step struct {
	command, args, stdout string
	err                   error
	payload               func([]byte)
}

func fake(t *testing.T, steps ...step) recipes.Command {
	t.Helper()
	i := 0
	t.Cleanup(func() {
		if i != len(steps) {
			t.Errorf("ran %d of %d commands", i, len(steps))
		}
	})
	return func(_ context.Context, command string, args []string, stdin []byte) ([]byte, []byte, error) {
		t.Helper()
		if i >= len(steps) {
			t.Fatalf("unexpected command %s %v", command, args)
		}
		s := steps[i]
		i++
		if command != s.command || !reflect.DeepEqual(args, strings.Fields(s.args)) {
			t.Fatalf("command %d: got %s %v, want %s %s", i, command, args, s.command, s.args)
		}
		if strings.Contains(command+strings.Join(args, " "), sentinel) {
			t.Fatal("credential in argv")
		}
		if s.payload != nil {
			s.payload(stdin)
		} else if len(stdin) > 0 {
			t.Fatal("unexpected stdin")
		}
		return []byte(s.stdout), []byte(sentinel), s.err
	}
}
func opts() Options {
	return Options{Repo: "o/app", Name: "app", Namespace: "arc-runners", ControllerNamespace: "arc-systems", Confirmed: true, ContainerMode: "runner"}
}
func list(raw string) step {
	return step{command: "kubectl", args: "get secrets,configmaps --namespace arc-runners --selector owner=helm -o json", stdout: raw}
}
func activeList(raw string) step {
	return step{command: "kubectl", args: "get secrets --namespace arc-runners --selector owner=helm -o json", stdout: raw}
}
func values(raw string) step {
	return otherValues("app", raw)
}
func object(kind, name, annotation string) string {
	if annotation == "" {
		return `{"apiVersion":"v1","kind":"` + kind + `","metadata":{"name":"` + name + `","namespace":"arc-runners"}}`
	}
	return `{"apiVersion":"v1","kind":"` + kind + `","metadata":{"name":"` + name + `","namespace":"arc-runners","annotations":{"gha-runners.netcup-kube/repo":"` + annotation + `"}}}`
}
func secret(raw string) step {
	return step{command: "kubectl", args: "get secret gha-app-github --namespace arc-runners --ignore-not-found=true -o json", stdout: raw}
}
func runnerSet(raw string) step {
	return step{command: "kubectl", args: "get autoscalingrunnerset app --namespace arc-runners --ignore-not-found=true -o json", stdout: raw}
}
func uninstall() step {
	return step{command: "helm", args: "uninstall app --namespace arc-runners --wait --timeout 5m"}
}
func cleanup() []step {
	return []step{{command: "kubectl", args: "delete --ignore-not-found=true daemonset gha-app-prepull --namespace arc-runners"}, {command: "kubectl", args: "delete --ignore-not-found=true configmap gha-app-hook --namespace arc-runners"}, {command: "kubectl", args: "delete --ignore-not-found=true secret gha-app-github --namespace arc-runners"}}
}
func checkError(t *testing.T, err error, want string) {
	t.Helper()
	if want == "" && err != nil || want != "" && (err == nil || !strings.Contains(err.Error(), want)) {
		t.Fatalf("error %v, want %q", err, want)
	}
	if err != nil && strings.Contains(err.Error(), sentinel) {
		t.Fatal("credential in error")
	}
}

func otherValues(name, raw string) step {
	return step{command: "helm", args: "get values " + name + " --namespace arc-runners -o json", stdout: raw}
}

func TestRepositoryIsolation(t *testing.T) {
	const other = `{"githubConfigUrl":"https://github.com/o/other"}`
	const container = `{"githubConfigUrl":"https://github.com/o/other","containerMode":{"type":"kubernetes"}}`
	const conflict = "container mode requires a single repository in arc-runners"
	const recovery = "make helm get values other -n arc-runners work, then rerun"
	failed := otherValues("other", sentinel)
	failed.err = errors.New(sentinel)
	for _, tc := range []struct {
		name, mode, current string
		peer                step
		want                string
	}{
		{"new-container", "kubernetes", "", otherValues("other", other), conflict},
		{"existing-container", "runner", "", otherValues("other", container), conflict},
		{"missing-mode", "", "", otherValues("other", other), conflict},
		{"both-runner", "runner", "", otherValues("other", other), ""},
		{"enable-container", "kubernetes", ownedValues, otherValues("other", other), conflict},
		{"remove-last-container", "runner", strings.Replace(ownedValues, "{", `{"containerMode":{"type":"kubernetes"},`, 1), otherValues("other", other), ""},
		{"same-repo-runner", "runner", "", otherValues("other", ownedValues), ""},
		{"same-repo-container", "kubernetes", "", otherValues("other", strings.ReplaceAll(container, "o/other", "o/app")), ""},
		{"unrelated-chart", "kubernetes", "", otherValues("other", `{"containerMode":{"type":"kubernetes"}}`), ""},
		{"read-failure", "runner", "", failed, recovery},
		{"malformed", "runner", "", otherValues("other", "{"+sentinel), recovery},
	} {
		for _, dry := range []bool{false, true} {
			t.Run(tc.name+map[bool]string{false: "/live", true: "/dry"}[dry], func(t *testing.T) {
				o := opts()
				o.ContainerMode, o.DryRun, o.Token = tc.mode, dry, sentinel
				steps := []step{list(releaseList("other"))}
				if tc.current != "" {
					steps = []step{list(releaseList("other", "app")), values(tc.current)}
				}
				steps = append(steps, tc.peer)
				if tc.want == "" {
					steps = append(steps, secret(object("Secret", "gha-app-github", "o/app")))
					o.Token = ""
					if !dry {
						steps = append(steps, namespaceStep(t, "arc-systems"), namespaceStep(t, "arc-runners"))
					}
				}
				var out bytes.Buffer
				err := PrepareCredentials(context.Background(), o, fake(t, steps...), &out)
				checkError(t, err, tc.want)
				if err != nil && out.Len() != 0 {
					t.Fatal("preview on refusal")
				}
				if tc.want == conflict {
					checkError(t, err, "--name other (o/other)")
					checkError(t, err, "uninstall the other scale sets, use --container-mode runner for every scale set or use another cluster")
				}
			})
		}
	}
}

func releaseList(names ...string) string {
	var records []string
	for i, name := range names {
		records = append(records, fmt.Sprintf(`{"kind":"Secret","metadata":{"name":"sh.helm.release.v1.%s.v%d","namespace":"arc-runners","labels":{"name":"%s","owner":"helm"}}}`, name, i+1, name))
	}
	return `{"items":[` + strings.Join(records, ",") + `]}`
}

func TestIsolationReportsOnlyOtherRepositories(t *testing.T) {
	o := opts()
	o.TokenFileGiven = true
	steps := []step{
		list(releaseList("z", "a", "sibling", "a")),
		otherValues("a", `{"githubConfigUrl":"https://github.com/o/other"}`),
		otherValues("sibling", `{"githubConfigUrl":"https://github.com/o/app","containerMode":{"type":"custom"}}`),
		otherValues("z", `{"githubConfigUrl":"https://github.com/o/z?TOKEN-SENTINEL"}`),
	}
	var out bytes.Buffer
	err := PrepareCredentials(context.Background(), o, fake(t, steps...), &out)
	checkError(t, err, "other scale sets: --name a (o/other), --name z;")
	if out.Len() != 0 || strings.Contains(err.Error(), "https://") {
		t.Fatal("preview or raw URL on refusal")
	}
}

func TestUninstallSkipsIsolation(t *testing.T) {
	steps := []step{activeList(releaseList("other", "app")), values(ownedValues), uninstall(), runnerSet("")}
	run := fake(t, append(steps, cleanup()...)...)
	cluster := func(ctx context.Context, command string, args []string, stdin []byte) ([]byte, []byte, error) {
		if command == "helm" && strings.Join(args, " ") == otherValues("other", "").args {
			return []byte(`{"githubConfigUrl":"https://github.com/o/other","containerMode":{"type":"kubernetes"}}`), nil, nil
		}
		return run(ctx, command, args, stdin)
	}
	checkError(t, Uninstall(context.Background(), opts(), cluster, &bytes.Buffer{}), "")
}

func TestReleaseOwnership(t *testing.T) {
	for _, tc := range []struct {
		name, raw string
		isList    bool
		fail      bool
	}{
		{"spaced-reordered", ownedValues, false, false},
		{"other-repo", strings.ReplaceAll(ownedValues, "o/app", "other/app"), false, true},
		{"other-set", strings.ReplaceAll(ownedValues, `"app"`, `"other"`), false, true},
		{"other-secret", strings.ReplaceAll(ownedValues, "gha-app-github", "other"), false, true},
		{"missing", `{}`, false, true}, {"null", `null`, false, true}, {"type", `{"runnerScaleSetName":5}`, false, true}, {"malformed", `{`, false, true},
		// Helm reads only the exact keys; a case variant must neither prove nor mask ownership.
		{"case-variant-shadow", `{"githubConfigUrl":"https://github.com/alice/app","githubConfigURL":"https://github.com/o/app","githubConfigSecret":"gha-app-github","runnerScaleSetName":"app"}`, false, true},
		{"case-variant-only", `{"GithubConfigUrl":"https://github.com/o/app","GithubConfigSecret":"gha-app-github","RunnerScaleSetName":"app"}`, false, true},
		{"missing-name-label", strings.ReplaceAll(listed, `"name":"app",`, ""), true, true},
		{"wrong-list-namespace", strings.ReplaceAll(listed, "arc-runners", "other"), true, true},
		{"wrong-list-owner", strings.ReplaceAll(listed, `"owner":"helm"`, `"owner":"other"`), true, true},
		{"missing-list-name", strings.ReplaceAll(listed, "sh.helm.release.v1.app.v1", ""), true, true},
		{"missing-items", `{}`, true, true}, {"null-items", `{"items":null}`, true, true},
		{"null-list", `null`, true, true}, {"malformed-list", `{`, true, true}, {"empty-list-output", ``, true, true},
	} {
		for _, remove := range []bool{false, true} {
			t.Run(tc.name+map[bool]string{false: "/install", true: "/uninstall"}[remove], func(t *testing.T) {
				o := opts()
				o.DryRun = true
				o.Token = sentinel
				steps := []step{list(listed)}
				if tc.isList {
					steps[0] = list(tc.raw)
				} else {
					steps = append(steps, values(tc.raw))
				}
				if !tc.fail && !remove {
					steps = append(steps, secret(""))
				}
				var out bytes.Buffer
				var err error
				if remove {
					steps[0].args = activeList("").args
					err = Uninstall(context.Background(), o, fake(t, steps...), &out)
				} else {
					err = PrepareCredentials(context.Background(), o, fake(t, steps...), &out)
				}
				if tc.fail {
					checkError(t, err, "refusing")
					if out.Len() != 0 {
						t.Fatal("preview on refusal")
					}
				} else {
					checkError(t, err, "")
				}
			})
		}
	}
	for _, getValues := range []bool{false, true} {
		t.Run(map[bool]string{false: "list-failure", true: "values-failure"}[getValues], func(t *testing.T) {
			steps := []step{list(listed)}
			if getValues {
				steps = append(steps, values(""))
			}
			steps[len(steps)-1].err = context.DeadlineExceeded
			checkError(t, PrepareCredentials(context.Background(), opts(), fake(t, steps...), &bytes.Buffer{}), "refusing")
			steps[0].args = activeList("").args
			checkError(t, Uninstall(context.Background(), opts(), fake(t, steps...), &bytes.Buffer{}), "refusing")
		})
	}
}

func TestUnknownReleaseOwnership(t *testing.T) {
	for _, operation := range []string{"credentials", "reuse", "uninstall"} {
		for _, dry := range []bool{false, true} {
			t.Run(operation+map[bool]string{false: "/live", true: "/dry"}[dry], func(t *testing.T) {
				t.Setenv("HELM_DRIVER", "")
				o := opts()
				o.DryRun = dry
				if operation == "credentials" {
					o.Token = sentinel
				}
				writes, valuesReads := 0, 0
				run := func(_ context.Context, command string, args []string, _ []byte) ([]byte, []byte, error) {
					switch command + " " + strings.Join(args, " ") {
					case "helm list --namespace arc-runners --filter ^app$ --deployed --failed --pending --uninstalled --superseded --uninstalling -o json":
						// Helm's status filter hides valid unknown-status release records.
						return []byte(`[]`), nil, nil
					case "kubectl " + list("").args, "kubectl " + activeList("").args:
						return []byte(listed), nil, nil
					case values("").command + " " + values("").args:
						valuesReads++
						return []byte(strings.ReplaceAll(ownedValues, "o/app", "other/app")), nil, nil
					case secret("").command + " " + secret("").args, runnerSet("").command + " " + runnerSet("").args:
						return nil, nil, nil
					default:
						writes++
						return nil, nil, nil
					}
				}
				var out bytes.Buffer
				var err error
				if operation == "uninstall" {
					err = Uninstall(context.Background(), o, run, &out)
				} else {
					err = PrepareCredentials(context.Background(), o, run, &out)
				}
				checkError(t, err, "ownership mismatch")
				if writes != 0 || valuesReads != 1 || out.Len() != 0 {
					t.Fatalf("unsafe release handling: writes=%d values reads=%d preview=%q", writes, valuesReads, out.String())
				}
			})
		}
	}
}

func TestInstallStorageIdentity(t *testing.T) {
	invalid := list(strings.Replace(listed, "Secret", "", 1))
	checkError(t, PrepareCredentials(context.Background(), opts(), fake(t, invalid), &bytes.Buffer{}), "invalid runner release kind")

	inventory := list(strings.Replace(listed, "Secret", "ConfigMap", 1))
	for _, tc := range []struct{ name, raw, want string }{
		{"unrelated", "{}", ""},
		{"runner", `{"githubConfigUrl":"https://github.com/o/app"}`, "already exists with HELM_DRIVER=configmap"},
		{"other repository", `{"githubConfigUrl":"https://github.com/o/other","containerMode":{"type":"kubernetes"}}`,
			"--name app (o/other); uninstall the other scale sets, use --container-mode runner for every scale set or use another cluster"},
		{"unreadable", "{", "make HELM_DRIVER=configmap helm get values app -n arc-runners work, then rerun"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			o := opts()
			o.ContainerMode, o.DryRun = "kubernetes", true
			peer := values(tc.raw)
			peer.command, peer.args = "env", "HELM_DRIVER=configmap helm "+peer.args
			steps := []step{inventory, peer}
			if tc.want == "" {
				steps = append(steps, secret(object("Secret", "gha-app-github", "o/app")))
			}
			var out bytes.Buffer
			checkError(t, PrepareCredentials(context.Background(), o, fake(t, steps...), &out), tc.want)
			if (tc.want == "") != (out.Len() > 0) {
				t.Fatalf("unexpected preview %q", out.String())
			}
		})
	}
}

func TestIsolationSamePeerNameInBothStores(t *testing.T) {
	inventory := list(strings.Replace(releaseList("other", "other"), "Secret", "ConfigMap", 1))
	peer := otherValues("other", `{"githubConfigUrl":"https://github.com/o/other"}`)
	inactive := step{command: "env", args: "HELM_DRIVER=configmap helm " + peer.args, err: context.DeadlineExceeded}
	err := PrepareCredentials(context.Background(), opts(), fake(t, inventory, peer, inactive), &bytes.Buffer{})
	checkError(t, err, "make HELM_DRIVER=configmap helm get values other -n arc-runners work, then rerun")
}

func TestIsolationAcrossDrivers(t *testing.T) {
	for _, driver := range []struct{ active, peer, kind string }{
		{"secret", "configmap", "ConfigMap"},
		{"configmap", "secret", "Secret"},
		{"", "configmap", "ConfigMap"},
	} {
		for _, mode := range []string{"runner", "kubernetes"} {
			for _, dry := range []bool{false, true} {
				t.Run(fmt.Sprintf("%s/%s/dry=%t", driver.active, mode, dry), func(t *testing.T) {
					t.Setenv("HELM_DRIVER", driver.active)
					o := opts()
					o.DryRun, o.Token = dry, sentinel
					inventory := list(strings.ReplaceAll(releaseList("other"), `"kind":"Secret"`, `"kind":"`+driver.kind+`"`))
					peer := otherValues("other", `{"githubConfigUrl":"https://github.com/o/other"}`)
					peer.command, peer.args = "env", "HELM_DRIVER="+driver.peer+" helm "+peer.args
					want := "container mode requires a single repository"
					steps := []step{inventory, peer}
					if mode == "kubernetes" {
						steps[1].stdout = `{"githubConfigUrl":"https://github.com/o/other","containerMode":{"type":"kubernetes"}}`
					} else {
						want, o.Token = "", ""
						steps = append(steps, secret(object("Secret", "gha-app-github", "o/app")))
						if !dry {
							steps = append(steps, namespaceStep(t, "arc-systems"), namespaceStep(t, "arc-runners"))
						}
					}
					var out bytes.Buffer
					checkError(t, PrepareCredentials(context.Background(), o, fake(t, steps...), &out), want)
					if want != "" && out.Len() != 0 {
						t.Fatal("preview on refusal")
					}
				})
			}
		}
	}
}

func TestReleaseStorage(t *testing.T) {
	for _, driver := range []string{"", "secret", "secrets", "configmap", "configmaps"} {
		for _, present := range []bool{false, true} {
			t.Run(driver+map[bool]string{false: "/fresh-namespace", true: "/history"}[present], func(t *testing.T) {
				t.Setenv("HELM_DRIVER", driver)
				o := opts()
				s := activeList(noReleases)
				if !present {
					o.Namespace = "fresh"
					s.args = strings.ReplaceAll(s.args, "arc-runners", "fresh")
				} else {
					s.stdout = strings.ReplaceAll(listed, `}]}`, `},{"metadata":{"name":"sh.helm.release.v1.app.v2","namespace":"arc-runners","labels":{"name":"app","owner":"helm"}}}]}`)
				}
				if strings.HasPrefix(driver, "configmap") {
					s.args = strings.ReplaceAll(s.args, "get secrets", "get configmaps")
				}
				steps := []step{s}
				if present {
					steps = append(steps, values(ownedValues))
				}
				owned, _, err := releaseOwned(context.Background(), o, fake(t, steps...), false)
				checkError(t, err, "")
				if owned != present {
					t.Fatalf("ownership %v, want %v", owned, present)
				}
			})
		}
	}
	for _, driver := range []string{"sql", "memory", "custom"} {
		t.Run(driver, func(t *testing.T) {
			t.Setenv("HELM_DRIVER", driver)
			checkError(t, PrepareCredentials(context.Background(), opts(), fake(t), &bytes.Buffer{}), "unsupported HELM_DRIVER")
			checkError(t, Uninstall(context.Background(), opts(), fake(t), &bytes.Buffer{}), "unsupported HELM_DRIVER")
		})
	}
	for _, failure := range []error{context.DeadlineExceeded, errors.New("Forbidden " + sentinel), errors.New("Proxy NotFound " + sentinel)} {
		t.Run(failure.Error(), func(t *testing.T) {
			s := list(noReleases)
			s.err = failure
			checkError(t, PrepareCredentials(context.Background(), opts(), fake(t, s), &bytes.Buffer{}), "refusing")
			s.args = activeList("").args
			checkError(t, Uninstall(context.Background(), opts(), fake(t, s), &bytes.Buffer{}), "refusing")
		})
	}
}

func TestHelmTargetOverrides(t *testing.T) {
	for _, key := range []string{"HELM_KUBECONTEXT", "HELM_KUBEAPISERVER", "HELM_KUBETOKEN", "HELM_KUBECAFILE", "HELM_KUBEINSECURE_SKIP_TLS_VERIFY", "HELM_KUBETLS_SERVER_NAME", "HELM_KUBEASUSER", "HELM_KUBEASGROUPS"} {
		t.Run(key, func(t *testing.T) {
			t.Setenv(key, sentinel)
			checkError(t, PrepareCredentials(context.Background(), opts(), fake(t), &bytes.Buffer{}), "use KUBECONFIG")
			checkError(t, Uninstall(context.Background(), opts(), fake(t), &bytes.Buffer{}), "use KUBECONFIG")
		})
	}
}

func TestCredentialReuse(t *testing.T) {
	for _, present := range []bool{false, true} {
		for _, ann := range []string{"", "o/app", "other/app"} {
			t.Run(map[bool]string{false: "orphan/", true: "owned/"}[present]+ann, func(t *testing.T) {
				o := opts()
				o.DryRun = true
				steps := []step{list(noReleases)}
				if present {
					steps = []step{list(listed), values(ownedValues)}
				}
				steps = append(steps, secret(object("Secret", "gha-app-github", ann)))
				want := ""
				if !present && ann != "o/app" {
					want = "GitHub token"
				}
				checkError(t, PrepareCredentials(context.Background(), o, fake(t, steps...), &bytes.Buffer{}), want)
			})
		}
	}
	for _, tc := range []struct {
		name, raw string
		err       error
	}{
		{"missing", "", nil}, {"transport", "", errors.New("Forbidden " + sentinel)}, {"proxy-notfound", "", errors.New("Proxy NotFound")},
		{"malformed", "{", nil}, {"wrong-name", object("Secret", "other", "o/app"), nil}, {"wrong-namespace", strings.ReplaceAll(object("Secret", "gha-app-github", "o/app"), "arc-runners", "other"), nil},
		{"wrong-kind", object("ConfigMap", "gha-app-github", "o/app"), nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := secret(tc.raw)
			s.err = tc.err
			err := PrepareCredentials(context.Background(), opts(), fake(t, list(noReleases), s), &bytes.Buffer{})
			if err == nil {
				t.Fatal("accepted unsafe reuse")
			}
			if strings.Contains(err.Error(), sentinel) {
				t.Fatal("credential in error")
			}
		})
	}
	t.Run("owned-missing-secret", func(t *testing.T) {
		checkError(t, PrepareCredentials(context.Background(), opts(), fake(t, list(listed), values(ownedValues), secret("")), &bytes.Buffer{}), "No GitHub token")
	})
	t.Run("live-reuse-only-ensures-namespaces", func(t *testing.T) {
		checkError(t, PrepareCredentials(context.Background(), opts(), fake(t, list(listed), values(ownedValues), secret(object("Secret", "gha-app-github", "other/app")), namespaceStep(t, "arc-systems"), namespaceStep(t, "arc-runners")), &bytes.Buffer{}), "")
	})
}

func TestCredentials(t *testing.T) {
	tokenFile := filepath.Join(t.TempDir(), "token")
	if err := os.WriteFile(tokenFile, []byte("  "+sentinel+"\n\t"), 0600); err != nil {
		t.Fatal(err)
	}
	emptyFile := filepath.Join(t.TempDir(), "empty")
	if err := os.WriteFile(emptyFile, []byte(" \n"), 0600); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name, path string
		given, dry bool
		want       string
	}{
		{"env", "", false, false, ""}, {"file-wins", tokenFile, true, false, ""}, {"dry-file", tokenFile, true, true, ""},
		{"owned-explicit", "", false, false, ""}, {"replace-existing", "", false, false, ""},
		{"missing-path", "", true, false, "requires a path"}, {"unreadable", tokenFile + "missing", true, false, "not readable"}, {"empty", emptyFile, true, false, "empty"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			o := opts()
			o.Token = " \n" + sentinel + "\t"
			o.TokenFile = tc.path
			o.TokenFileGiven = tc.given
			o.DryRun = tc.dry
			if tc.name == "file-wins" {
				o.Token = "wrong-env-token"
			}
			steps := []step{list(noReleases)}
			if tc.name == "owned-explicit" {
				steps = []step{list(listed), values(ownedValues)}
			}
			// Client-side apply would copy the token into last-applied-configuration; create/replace never do.
			existing, write := "", "create -f -"
			if tc.name == "replace-existing" {
				existing = strings.Replace(object("Secret", "gha-app-github", "o/app"), `"annotations":{`, `"annotations":{"kubectl.kubernetes.io/last-applied-configuration":"{\"stringData\":{\"github_token\":\"old\"}}",`, 1)
				write = "replace -f -"
			}
			if tc.want == "" {
				steps = append(steps, secret(existing))
			}
			if tc.want == "" && !tc.dry {
				steps = append(steps, namespaceStep(t, "arc-systems"), namespaceStep(t, "arc-runners"), step{command: "kubectl", args: write, payload: func(raw []byte) {
					var doc struct {
						Metadata struct {
							Name, Namespace string
							Annotations     map[string]string
						}
						StringData map[string]string
					}
					if json.Unmarshal(raw, &doc) != nil || doc.Metadata.Name != "gha-app-github" || doc.Metadata.Namespace != "arc-runners" || len(doc.Metadata.Annotations) != 1 || doc.Metadata.Annotations["gha-runners.netcup-kube/repo"] != "o/app" || doc.StringData["github_token"] != sentinel {
						t.Fatal("bad credential payload")
					}
				}})
			}
			var out bytes.Buffer
			checkError(t, PrepareCredentials(context.Background(), o, fake(t, steps...), &out), tc.want)
			if strings.Contains(out.String(), sentinel) {
				t.Fatal("credential in preview")
			}
		})
	}
	for _, failure := range []int{0, 1, 2} {
		t.Run("write-failure-"+string(rune('0'+failure)), func(t *testing.T) {
			o := opts()
			o.Token = sentinel
			writes := []step{namespaceStep(t, "arc-systems"), namespaceStep(t, "arc-runners"), {command: "kubectl", args: "create -f -", payload: func([]byte) {}}}
			writes[failure].err = errors.New(sentinel)
			checkError(t, PrepareCredentials(context.Background(), o, fake(t, append([]step{list(noReleases), secret("")}, writes[:failure+1]...)...), &bytes.Buffer{}), "could not")
		})
	}
}
func namespaceStep(t *testing.T, name string) step {
	return step{command: "kubectl", args: "apply -f -", payload: func(raw []byte) {
		var doc struct {
			Kind     string
			Metadata struct{ Name string }
		}
		if json.Unmarshal(raw, &doc) != nil || doc.Kind != "Namespace" || doc.Metadata.Name != name {
			t.Fatal("wrong namespace payload")
		}
	}}
}

func TestUninstallOrphanOwnership(t *testing.T) {
	for _, tc := range []struct {
		name, raw string
		err       error
		want      string
	}{
		{"missing", "", nil, ""}, {"unannotated", object("Secret", "gha-app-github", ""), nil, ""}, {"matching", object("Secret", "gha-app-github", "o/app"), nil, ""},
		{"other-repo", object("Secret", "gha-app-github", "other/app"), nil, "refusing"}, {"transport", "", errors.New("Forbidden " + sentinel), "Cannot read Secret"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := secret(tc.raw)
			s.err = tc.err
			steps := []step{activeList(noReleases), s}
			if tc.want == "" {
				steps = append(steps, runnerSet(""))
				steps = append(steps, cleanup()...)
			}
			checkError(t, Uninstall(context.Background(), opts(), fake(t, steps...), &bytes.Buffer{}), tc.want)
		})
	}
}

func TestUninstallRetainsCredentials(t *testing.T) {
	for _, tc := range []struct {
		name, raw string
		err       error
		helmFail  bool
		want      string
	}{
		{"helm-failed", "", errors.New(sentinel), true, "Secret retained"}, {"helm-timeout", "", context.DeadlineExceeded, true, "Secret retained"},
		{"remaining", object("AutoscalingRunnerSet", "app", ""), nil, false, "still exists"},
		{"transport", "", errors.New("Forbidden " + sentinel), false, "Helm release may already be removed"},
		{"proxy-notfound", "", errors.New("Proxy NotFound"), false, "Helm release may already be removed"},
		{"malformed", "{", nil, false, "Helm release may already be removed"},
		{"wrong-name", object("AutoscalingRunnerSet", "other", ""), nil, false, "Helm release may already be removed"},
		{"wrong-namespace", strings.ReplaceAll(object("AutoscalingRunnerSet", "app", ""), "arc-runners", "other"), nil, false, "Helm release may already be removed"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			steps := []step{activeList(listed), values(ownedValues), uninstall()}
			if !tc.helmFail {
				steps = append(steps, runnerSet(tc.raw))
			}
			steps[len(steps)-1].err = tc.err
			checkError(t, Uninstall(context.Background(), opts(), fake(t, steps...), &bytes.Buffer{}), tc.want)
		})
	}
}

func TestUninstallOrder(t *testing.T) {
	for _, fail := range []int{-1, 0, 1, 2} {
		t.Run(string(rune('1'+fail)), func(t *testing.T) {
			steps := []step{activeList(listed), values(ownedValues), uninstall(), runnerSet("")}
			deletes := cleanup()
			want := ""
			if fail >= 0 {
				deletes = deletes[:fail+1]
				deletes[fail].err = errors.New(sentinel)
				want = "could not delete"
			}
			checkError(t, Uninstall(context.Background(), opts(), fake(t, append(steps, deletes...)...), &bytes.Buffer{}), want)
		})
	}
}

func TestUninstallDryRun(t *testing.T) {
	for _, tc := range []struct {
		name, raw string
		present   bool
		err       error
		want      string
	}{
		{"installed-skips-set-read", "", true, nil, ""}, {"absent", "", false, nil, ""},
		{"absent-remaining", object("AutoscalingRunnerSet", "app", ""), false, nil, "still exists"},
		{"absent-transport", "", false, errors.New(sentinel), "Cannot read AutoscalingRunnerSet"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			o := opts()
			o.DryRun = true
			steps := []step{activeList(listed), values(ownedValues)}
			if !tc.present {
				s := runnerSet(tc.raw)
				s.err = tc.err
				steps = []step{activeList(noReleases), secret(""), s}
			}
			var out bytes.Buffer
			checkError(t, Uninstall(context.Background(), o, fake(t, steps...), &out), tc.want)
			want := ""
			if tc.want == "" {
				if tc.present {
					want = "[DRY_RUN] helm uninstall app --namespace arc-runners --wait --timeout 5m\n"
				}
				want += "[DRY_RUN] kubectl delete --ignore-not-found=true daemonset gha-app-prepull --namespace arc-runners\n[DRY_RUN] kubectl delete --ignore-not-found=true configmap gha-app-hook --namespace arc-runners\n[DRY_RUN] kubectl delete --ignore-not-found=true secret gha-app-github --namespace arc-runners\n"
			}
			if out.String() != want {
				t.Fatalf("preview %q, want %q", out.String(), want)
			}
		})
	}
}

func TestRunnerTargets(t *testing.T) {
	for _, tc := range []struct {
		name   string
		change func(*Options)
	}{
		{"repo", func(o *Options) { o.Repo = "../app" }}, {"repo-slashes", func(o *Options) { o.Repo = "o/app/other" }},
		{"name", func(o *Options) { o.Name = "-bad" }}, {"long-name", func(o *Options) { o.Name = strings.Repeat("a", 46) }},
		{"yaml-name", func(o *Options) { o.Name = "123" }}, {"namespace", func(o *Options) { o.Namespace = "--bad" }},
		{"controller-namespace", func(o *Options) { o.ControllerNamespace = "" }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			o := opts()
			tc.change(&o)
			checkError(t, PrepareCredentials(context.Background(), o, fake(t), &bytes.Buffer{}), "invalid")
			checkError(t, Uninstall(context.Background(), o, fake(t), &bytes.Buffer{}), "invalid")
		})
	}
	o := opts()
	o.Confirmed = false
	checkError(t, Uninstall(context.Background(), o, fake(t), &bytes.Buffer{}), "confirmation")
}
