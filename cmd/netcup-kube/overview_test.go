package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// secretMarker stands in for every value that no output may hold.
const secretMarker = "MARKER-VALUE"

// overviewCalls is the complete list of cluster calls of one overview.
const overviewCalls = "ctx-b get nodes -A -o json\nctx-b get pods -A -o json\nctx-b get deployments -A -o json\nctx-b get cronjobs -A -o json\n"

func deploymentItem(namespace, name string, wanted, ready int, container, image string) string {
	return fmt.Sprintf(`{"metadata":{"namespace":%q,"name":%q},"spec":{"replicas":%d,"template":{"spec":{"containers":[`+
		`{"name":"sidecar","image":"x.example/sidecar:1"},{"name":%q,"image":%q,"env":[{"name":"A","value":%q}]}]}}},"status":{"readyReplicas":%d}}`,
		namespace, name, wanted, container, image, secretMarker, ready)
}

func (f appFixture) list(t *testing.T, kind string, items ...string) {
	t.Helper()
	writeFile(t, filepath.Join(f.state, kind), `{"kind":"List","items":[`+strings.Join(items, ",")+`]}`, 0600)
}

const (
	healthyNode = `{"metadata":{"name":"node-1"},"status":{"allocatable":{"memory":"8Gi"},"conditions":[{"type":"MemoryPressure","status":"False"},{"type":"Ready","status":"True"}]}}`
	healthyPod  = `{"metadata":{"namespace":"kube-system","name":"dns-1"},"spec":{"nodeName":"node-1","containers":[{"resources":{"requests":{"memory":"1Gi"}}}]},` +
		`"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}`
)

// newOverviewFixture is a healthy cluster without a recipe.
func newOverviewFixture(t *testing.T) appFixture {
	t.Helper()
	f := newAppFixture(t)
	f.list(t, "nodes", healthyNode)
	f.list(t, "pods", healthyPod)
	f.list(t, "deployments")
	f.list(t, "cronjobs")
	return f
}

func (f appFixture) overview(t *testing.T, env []string, args ...string) (cliResult, string) {
	t.Helper()
	var stdout bytes.Buffer
	res, calls := f.runTo(t, &stdout, env, append([]string{"overview", "--env-file", f.bEnv}, args...)...)
	res.stdout = stdout.String()
	for _, text := range []string{res.stdout, res.stderr, calls} {
		if strings.Contains(text, secretMarker) || strings.Contains(text, "SECRET") {
			t.Fatalf("a private value was printed: %s", text)
		}
	}
	return res, calls
}

// decodeResult checks the contract of the JSON result strictly and returns it with the raw data.
func decodeResult(t *testing.T, res cliResult) (result, string) {
	t.Helper()
	var fields map[string]json.RawMessage
	if err := json.Unmarshal([]byte(res.stdout), &fields); err != nil {
		t.Fatalf("exit %d stderr %s stdout %s: %v", res.code, res.stderr, res.stdout, err)
	}
	for _, name := range []string{"schemaVersion", "command", "target", "ok", "findings", "data"} {
		if _, ok := fields[name]; !ok {
			t.Fatalf("no field %s in %s", name, res.stdout)
		}
	}
	var data json.RawMessage
	r := result{Data: &data}
	dec := json.NewDecoder(strings.NewReader(res.stdout))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&r); err != nil {
		t.Fatal(err)
	}
	if _, err := dec.Token(); err != io.EOF {
		t.Fatalf("more than one JSON value: %s", res.stdout)
	}
	ok := true
	for _, f := range r.Findings {
		if f.Severity != "error" && f.Severity != "warning" || f.Code == "" || f.Object == "" || f.Message == "" {
			t.Fatalf("incomplete finding %+v", f)
		}
		// kubectl describe prints the environment values of a pod, a Deployment and a CronJob.
		if strings.Contains(f.Next, "describe") && f.Code != "node-not-ready" {
			t.Fatalf("next can print environment values: %+v", f)
		}
		ok = ok && f.Severity != "error"
	}
	if r.SchemaVersion != 1 || r.OK != ok || string(fields["findings"]) == "null" {
		t.Fatalf("result %s", res.stdout)
	}
	return r, string(fields["data"])
}

func TestOverviewReportsTheCluster(t *testing.T) {
	const image = "ghcr.io/mfittko/cloudroom:claude@sha256:"
	f := newOverviewFixture(t)
	f.list(t, "nodes", healthyNode,
		`{"metadata":{"name":"node-2"},"status":{"allocatable":{"memory":"2000000Ki"},"conditions":[{"type":"Ready","status":"Unknown"}]}}`)
	f.list(t, "deployments",
		deploymentItem("cloudroom", "cloudroom", 1, 1, "cloudroom", image+"old"),
		deploymentItem("copy", "cloudroom", 0, 0, "cloudroom", image+"older"),
		deploymentItem("other", "unrelated", 2, 0, "c", "x.example/c:1"),
		deploymentItem("platform", "llm-proxy", 2, 1, "llm-proxy", "ghcr.io/mfittko/g-way:0.0.1"))
	leak := `"message":"` + secretMarker + `"`
	f.list(t, "pods", healthyPod,
		// 256Mi and 128Mi run, the restartable init container adds 64Mi, and the init container needs less.
		`{"metadata":{"namespace":"a","name":"crash"},"spec":{"nodeName":"node-1","containers":[{"env":[{"name":"A","value":"`+secretMarker+`"}],"resources":{"requests":{"memory":"256Mi"}}},`+
			`{"resources":{"requests":{"memory":"128Mi"}}}],"initContainers":[{"restartPolicy":"Always","resources":{"requests":{"memory":"64Mi"}}},{"resources":{"requests":{"memory":"100Mi"}}}]},`+
			`"status":{"phase":"Running",`+leak+`,"conditions":[{"type":"Ready","status":"False",`+leak+`}],"containerStatuses":[{"ready":true,"state":{"running":{}}},`+
			`{"ready":false,"state":{"waiting":{"reason":"CrashLoopBackOff",`+leak+`}},"lastState":{"terminated":{"reason":"Error",`+leak+`}}}]}}`,
		// The init container needs more than the container.
		`{"metadata":{"namespace":"a","name":"init"},"spec":{"nodeName":"node-1","containers":[{"resources":{"requests":{"memory":"1Mi"}}}],"initContainers":[{"resources":{"requests":{"memory":"2Mi"}}}]},`+
			`"status":{"phase":"Pending","initContainerStatuses":[{"ready":false,"state":{"waiting":{"reason":"ImagePullBackOff"}}}],"containerStatuses":[{"ready":false,"state":{"waiting":{"reason":"PodInitializing"}}}]}}`,
		`{"metadata":{"namespace":"a","name":"job-1","ownerReferences":[{"kind":"Job"}]},"spec":{"nodeName":"node-1","containers":[{"resources":{"requests":{"memory":"4Gi"}}}]},`+
			`"status":{"phase":"Failed","containerStatuses":[{"ready":false,"state":{"terminated":{"reason":"OOMKilled",`+leak+`}}}]}}`,
		`{"metadata":{"namespace":"a","name":"done"},"spec":{"nodeName":"node-1","containers":[{"resources":{"requests":{"memory":"4Gi"}}}]},"status":{"phase":"Succeeded","conditions":[{"type":"Ready","status":"False"}]}}`,
		// The first container completed, and the second one failed.
		`{"metadata":{"namespace":"a","name":"partly-done"},"status":{"phase":"Running","containerStatuses":[{"ready":false,"state":{"terminated":{"reason":"Completed"}}},`+
			`{"ready":false,"state":{"terminated":{"reason":"OOMKilled",`+leak+`}}}]}}`,
		`{"metadata":{"namespace":"a","name":"waits"},"spec":{"containers":[{"resources":{"requests":{"memory":"4Gi"}}}]},"status":{"phase":"Pending"}}`)
	cronJob := func(name, status string) string {
		return `{"metadata":{"namespace":"b","name":"` + name + `"},"status":{` + status + `}}`
	}
	f.list(t, "cronjobs",
		cronJob("active", `"active":[{"name":"x"}],"lastScheduleTime":"2026-01-02T00:00:00Z"`),
		cronJob("failed", `"lastScheduleTime":"2026-01-02T00:00:00Z","lastSuccessfulTime":"2026-01-01T00:00:09Z"`),
		cronJob("good", `"lastScheduleTime":"2026-01-02T00:00:00Z","lastSuccessfulTime":"2026-01-02T00:00:09Z"`),
		cronJob("never-good", `"lastScheduleTime":"2026-01-02T00:00:00Z"`),
		cronJob("new", ``))
	pins := map[string]string{}
	for _, line := range strings.Split(readFile(t, filepath.Join(f.cwd, "scripts", "recipes", "recipes.conf")), "\n") {
		if key, value, ok := strings.Cut(line, "="); ok {
			pins[key] = value
		}
	}
	cloudroom, gway := pins["IMAGE_CLOUDROOM"], pins["CHART_VERSION_LLM_PROXY"]

	res, calls := f.overview(t, nil, "--output", "json")
	r, data := decodeResult(t, res)
	if res.code != 0 || res.stderr != "" || calls != overviewCalls || r.Command != "overview" {
		t.Fatalf("exit %d stderr %s command %s calls\n%s", res.code, res.stderr, r.Command, calls)
	}
	wantData := `{"nodes":[{"name":"node-1","ready":true,"memoryRequestedBytes":1545601024,"memoryAllocatableBytes":8589934592},` +
		`{"name":"node-2","ready":false,"memoryRequestedBytes":0,"memoryAllocatableBytes":2048000000}],` +
		`"recipes":[{"recipe":"cloudroom","namespace":"cloudroom","workloads":[{"name":"cloudroom","ready":1,"wanted":1}],"version":"` + image + `old","pinnedVersion":"` + cloudroom + `"},` +
		`{"recipe":"cloudroom","namespace":"copy","workloads":[{"name":"cloudroom","ready":0,"wanted":0}],"version":"` + image + `older","pinnedVersion":"` + cloudroom + `"},` +
		`{"recipe":"g-way","namespace":"platform","workloads":[{"name":"llm-proxy","ready":1,"wanted":2}],"version":"0.0.1","pinnedVersion":"` + gway + `"}],` +
		`"podsNotReady":[{"namespace":"a","name":"crash","reason":"CrashLoopBackOff"},{"namespace":"a","name":"init","reason":"ImagePullBackOff"},` +
		`{"namespace":"a","name":"job-1","reason":"OOMKilled"},{"namespace":"a","name":"partly-done","reason":"OOMKilled"},{"namespace":"a","name":"waits","reason":"Pending"}],` +
		`"cronJobs":[{"namespace":"b","name":"active","lastSchedule":"2026-01-02T00:00:00Z","lastSuccess":null},` +
		`{"namespace":"b","name":"failed","lastSchedule":"2026-01-02T00:00:00Z","lastSuccess":"2026-01-01T00:00:09Z"},` +
		`{"namespace":"b","name":"good","lastSchedule":"2026-01-02T00:00:00Z","lastSuccess":"2026-01-02T00:00:09Z"},` +
		`{"namespace":"b","name":"never-good","lastSchedule":"2026-01-02T00:00:00Z","lastSuccess":null},` +
		`{"namespace":"b","name":"new","lastSchedule":null,"lastSuccess":null}]}`
	if data != wantData {
		t.Fatalf("data\n%s\nwant\n%s", data, wantData)
	}
	var got string
	kubectl := "kubectl --kubeconfig '" + f.bKubeconfig + "' --context 'ctx-b' "
	for _, f := range r.Findings {
		got += f.Severity + " " + f.Code + " " + f.Object + ": " + strings.TrimPrefix(f.Next, kubectl) + "\n"
	}
	want := `error node-not-ready node/node-2: describe node 'node-2'
warning version-differs deployment/cloudroom/cloudroom: -n 'cloudroom' get deployment 'cloudroom' -o wide
warning version-differs deployment/copy/cloudroom: -n 'copy' get deployment 'cloudroom' -o wide
error replicas-not-ready deployment/platform/llm-proxy: -n 'platform' get pods -o wide
warning version-differs deployment/platform/llm-proxy: -n 'platform' get deployment 'llm-proxy' -o wide
error workload-missing deployment/platform/llm-proxy-admin: -n 'platform' get deployments
error pod-not-ready pod/a/crash: -n 'a' events --for 'pod/crash'
error pod-not-ready pod/a/init: -n 'a' events --for 'pod/init'
warning pod-not-ready pod/a/job-1: -n 'a' events --for 'pod/job-1'
error pod-not-ready pod/a/partly-done: -n 'a' events --for 'pod/partly-done'
error pod-not-ready pod/a/waits: -n 'a' events --for 'pod/waits'
error cronjob-failed cronjob/b/failed: -n 'b' get jobs
error cronjob-failed cronjob/b/never-good: -n 'b' get jobs
`
	if got != want {
		t.Fatalf("findings\n%s\nwant\n%s", got, want)
	}

	res, calls = f.overview(t, nil)
	wantText := `target: context ctx-b, server https://b.example:6443
nodes:
  node-1: ready, memory 1.4Gi requested of 8.0Gi
  node-2: not ready, memory 0.0Gi requested of 1.9Gi
recipes:
  cloudroom in cloudroom: cloudroom 1/1, version ` + image + `old, pinned ` + cloudroom + `
  cloudroom in copy: cloudroom 0/0, version ` + image + `older, pinned ` + cloudroom + `
  g-way in platform: llm-proxy 1/2, version 0.0.1, pinned ` + gway + `
pods not ready:
  a/crash: CrashLoopBackOff
  a/init: ImagePullBackOff
  a/job-1: OOMKilled
  a/partly-done: OOMKilled
  a/waits: Pending
cron jobs:
  b/active: last run 2026-01-02T00:00:00Z, last success never
  b/failed: last run 2026-01-02T00:00:00Z, last success 2026-01-01T00:00:09Z
  b/good: last run 2026-01-02T00:00:00Z, last success 2026-01-02T00:00:09Z
  b/never-good: last run 2026-01-02T00:00:00Z, last success never
  b/new: last run never, last success never
findings:
`
	for _, f := range r.Findings {
		wantText += "  " + f.Severity + " " + f.Code + " " + f.Object + ": " + f.Message + "\n    next: " + f.Next + "\n"
	}
	if res.code != 0 || res.stderr != "" || calls != overviewCalls || res.stdout != wantText {
		t.Fatalf("exit %d stderr %s calls\n%s\ntext\n%s\nwant\n%s", res.code, res.stderr, calls, res.stdout, wantText)
	}
}

func TestOverviewOfAHealthyCluster(t *testing.T) {
	f := newOverviewFixture(t)
	res, _ := f.overview(t, nil, "-o", "json")
	r, data := decodeResult(t, res)
	if res.code != 0 || !r.OK || len(r.Findings) != 0 || !strings.HasSuffix(data, `"recipes":[],"podsNotReady":[],"cronJobs":[]}`) {
		t.Fatalf("exit %d result %s", res.code, res.stdout)
	}
	// The target is the object that "target inspect" prints.
	var stdout bytes.Buffer
	inspect, _ := f.runTo(t, &stdout, nil, "target", "inspect", "--env-file", f.bEnv, "--output", "json")
	var fields map[string]json.RawMessage
	if err := json.Unmarshal([]byte(res.stdout), &fields); err != nil || inspect.code != 0 || string(fields["target"])+"\n" != stdout.String() {
		t.Fatalf("target %s, inspect %s (%v)", fields["target"], stdout.String(), err)
	}
	res, _ = f.overview(t, nil)
	if res.code != 0 || !strings.HasSuffix(res.stdout, "recipes:\n  none\npods not ready:\n  none\ncron jobs:\n  none\nfindings:\n  none\n") {
		t.Fatalf("exit %d text %s", res.code, res.stdout)
	}
}

func TestOverviewComparesVersions(t *testing.T) {
	f := newOverviewFixture(t)
	recipes := filepath.Join(f.cwd, "scripts", "recipes")
	writeFile(t, filepath.Join(recipes, "recipes.conf"), "PIN_IMAGE=x.example/w:1@sha256:aa\nPIN_TAG=1.2\n", 0600)
	for _, name := range []string{"cloudroom", "llm-proxy", "market-signals"} {
		if err := os.Remove(filepath.Join(recipes, name, "app.conf")); err != nil {
			t.Fatal(err)
		}
	}
	for _, tc := range []struct{ name, field, container, image, version, pinned string }{
		{"equal image", `"version":"PIN_IMAGE",`, "c", "x.example/w:1@sha256:aa", `"x.example/w:1@sha256:aa"`, `"x.example/w:1@sha256:aa"`},
		{"other digest", `"version":"PIN_IMAGE",`, "c", "x.example/w:1@sha256:bb", `"x.example/w:1@sha256:bb"`, `"x.example/w:1@sha256:aa"`},
		{"equal tag", `"version":"PIN_TAG",`, "c", "x.example:5000/w:1.2", `"1.2"`, `"1.2"`},
		{"equal tag with digest", `"version":"PIN_TAG",`, "c", "x.example/w:1.2@sha256:aa", `"1.2"`, `"1.2"`},
		{"different tag", `"version":"PIN_TAG",`, "c", "x.example/w:1.3", `"1.3"`, `"1.2"`},
		{"image without tag", `"version":"PIN_TAG",`, "c", "x.example:5000/w", `"x.example:5000/w"`, `"1.2"`},
		{"container missing", `"version":"PIN_TAG",`, "d", "x.example/w:1.2", `null`, `"1.2"`},
		{"no version field", ``, "c", "x.example/w:1.3", `null`, `null`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			writeFile(t, filepath.Join(recipes, "probe", "app.conf"), `{`+tc.field+`"namespace":"n","workloads":["w"],"shell":{"workload":"w","container":"c"},"secrets":{"s":{"secret":"s","key":"k"}}}`, 0600)
			f.list(t, "deployments", deploymentItem("n", "w", 1, 1, tc.container, tc.image))
			res, _ := f.overview(t, nil, "--output", "json")
			r, data := decodeResult(t, res)
			want := 0
			if tc.version != tc.pinned {
				want = 1
			}
			if !strings.Contains(data, `"version":`+tc.version+`,"pinnedVersion":`+tc.pinned+`}`) || len(r.Findings) != want || !r.OK {
				t.Fatalf("result %s", res.stdout)
			}
			if want == 1 && r.Findings[0].Code != "version-differs" {
				t.Fatalf("finding %+v", r.Findings[0])
			}
		})
	}
}

// The clock of the child process is fixed at 2026-01-02T00:10:00Z.
func TestOverviewFindsPodsThatStayNotReady(t *testing.T) {
	const (
		limit     = "2026-01-02T00:05:00Z"
		belowIt   = "2026-01-02T00:05:01Z"
		longAgo   = "2026-01-01T00:00:00Z"
		scheduled = `{"type":"PodScheduled","status":"True","lastTransitionTime":"` + longAgo + `"}`
	)
	since := func(changed string) string {
		return `"conditions":[` + scheduled + `,{"type":"Ready","status":"False","lastTransitionTime":"` + changed + `"}]`
	}
	waits := func(reason string) string { return `{"ready":false,"state":{"waiting":{"reason":"` + reason + `"}}}` }
	containers := func(statuses ...string) string { return `,"containerStatuses":[` + strings.Join(statuses, ",") + `]` }
	const job = `,"ownerReferences":[{"kind":"Job"}]`
	f := newOverviewFixture(t)
	for _, tc := range []struct{ name, created, owner, status, reason, severity string }{
		{"just below the limit", longAgo, "", since(belowIt), "Pending", ""},
		{"at the limit", longAgo, "", since(limit), "Pending", "error"},
		{"no condition, just below the limit", belowIt, "", `"conditions":[` + scheduled + `]`, "Pending", ""},
		{"no condition, at the limit", limit, "", `"conditions":[` + scheduled + `]`, "Pending", "error"},
		{"new pod that starts", belowIt, "", since(belowIt) + containers(waits("ContainerCreating")), "ContainerCreating", ""},
		{"CrashLoopBackOff", belowIt, "", since(belowIt) + containers(waits("CrashLoopBackOff")), "CrashLoopBackOff", "error"},
		{"ImagePullBackOff", belowIt, "", since(belowIt) + containers(waits("ImagePullBackOff")), "ImagePullBackOff", "error"},
		{"ErrImagePull", belowIt, "", since(belowIt) + containers(waits("ErrImagePull")), "ErrImagePull", "error"},
		{"CreateContainerConfigError", belowIt, "", since(belowIt) + containers(waits("CreateContainerConfigError")), "CreateContainerConfigError", "error"},
		{"hidden by another container", belowIt, "", since(belowIt) + containers(waits("ContainerCreating"), waits("CrashLoopBackOff")), "ContainerCreating", "error"},
		{"init container", belowIt, "", since(belowIt) + `,"initContainerStatuses":[` + waits("CrashLoopBackOff") + `]` + containers(waits("PodInitializing")), "CrashLoopBackOff", "error"},
		{"pod of a Job, just below the limit", longAgo, job, since(belowIt), "Pending", ""},
		{"pod of a Job, at the limit", longAgo, job, since(limit), "Pending", "warning"},
		{"pod of a Job that crashes", belowIt, job, since(belowIt) + containers(waits("CrashLoopBackOff")), "CrashLoopBackOff", "warning"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f.list(t, "pods", `{"metadata":{"namespace":"a","name":"p","creationTimestamp":"`+tc.created+`"`+tc.owner+`},"status":{"phase":"Pending",`+tc.status+`}}`)
			res, _ := f.overview(t, nil, "--output", "json")
			r, data := decodeResult(t, res)
			if res.code != 0 || !strings.Contains(data, `"podsNotReady":[{"namespace":"a","name":"p","reason":"`+tc.reason+`"}]`) || r.OK != (tc.severity != "error") {
				t.Fatalf("exit %d result %s", res.code, res.stdout)
			}
			if tc.severity == "" {
				if len(r.Findings) != 0 {
					t.Fatalf("findings %+v", r.Findings)
				}
			} else if len(r.Findings) != 1 || r.Findings[0].Code != "pod-not-ready" || r.Findings[0].Severity != tc.severity {
				t.Fatalf("findings %+v, want one with severity %s", r.Findings, tc.severity)
			}
		})
	}
}

func TestOverviewWeighsAMissingWorkloadByNamespace(t *testing.T) {
	f := newOverviewFixture(t)
	for namespace, severity := range map[string]string{"platform": "error", "copy": "warning"} {
		t.Run(namespace, func(t *testing.T) {
			f.list(t, "deployments", deploymentItem(namespace, "llm-proxy", 1, 1, "llm-proxy", "ghcr.io/mfittko/g-way:0.0.1"))
			res, _ := f.overview(t, nil, "--output", "json")
			r, _ := decodeResult(t, res)
			var got []string
			for _, f := range r.Findings {
				if f.Code == "workload-missing" {
					got = append(got, f.Severity+" "+f.Object)
				}
			}
			if want := severity + " deployment/" + namespace + "/llm-proxy-admin"; len(got) != 1 || got[0] != want || r.OK != (severity == "warning") {
				t.Fatalf("got %q, want %q, result %s", got, want, res.stdout)
			}
		})
	}
}

func TestReadingCommandsRefuse(t *testing.T) {
	const valid = `{"namespace":"n","workloads":["w"],"shell":{"workload":"w","container":"c"},"secrets":{"s":{"secret":"s","key":"k"}}}`
	probe := func(content string) func(*testing.T, appFixture) {
		return func(t *testing.T, f appFixture) {
			writeFile(t, filepath.Join(f.cwd, "scripts", "recipes", "probe", "app.conf"), content, 0600)
		}
	}
	remove := func(kind string) func(*testing.T, appFixture) {
		return func(t *testing.T, f appFixture) {
			if err := os.Remove(filepath.Join(f.state, kind)); err != nil {
				t.Fatal(err)
			}
		}
	}
	replace := func(kind, content string) func(*testing.T, appFixture) {
		return func(t *testing.T, f appFixture) { writeFile(t, filepath.Join(f.state, kind), content, 0600) }
	}
	overview, status, check := []string{"overview"}, []string{"app", "status", "cloudroom"}, []string{"app", "check", "cloudroom"}
	for _, tc := range []struct {
		name          string
		args          []string
		setup         func(*testing.T, appFixture)
		env           string
		code, message string
		target        bool
		calls         int
		noEnvFile     bool // select with --kubeconfig and --context
	}{
		{name: "malformed app.conf", args: overview, setup: probe("{"), code: "recipe-invalid", message: "malformed"},
		{name: "unknown field", args: overview, setup: probe(strings.Replace(valid, "{", `{"extra":1,`, 1)), code: "recipe-invalid", message: "malformed"},
		{name: "unset version", args: overview, setup: probe(strings.Replace(valid, "{", `{"version":"NONE",`, 1)), code: "recipe-invalid", message: "recipes.conf does not set NONE"},
		{name: "no recipes.conf", args: overview, code: "recipe-invalid", message: "recipes.conf",
			setup: func(t *testing.T, f appFixture) {
				if err := os.Remove(filepath.Join(f.cwd, "scripts", "recipes", "recipes.conf")); err != nil {
					t.Fatal(err)
				}
			}},
		{name: "unknown recipe", args: []string{"app", "status", "none"}, code: "recipe-invalid", message: "unknown recipe: none"},
		{name: "recipe without app.conf", args: []string{"app", "status", "probe"}, code: "recipe-invalid", message: "has no app.conf"},
		{name: "unreadable selection", args: overview, setup: func(t *testing.T, f appFixture) { f.writeBEnv(t, "X=1\n") }, code: "target-invalid", message: "sets no KUBECONFIG"},
		{name: "ssh transport", args: status, code: "target-invalid", message: "KUBE_TRANSPORT=ssh is not supported", target: true,
			setup: func(t *testing.T, f appFixture) {
				f.writeBEnv(t, "KUBECONFIG=\"b kubeconfig.json\"\nNETCUP_KUBE_CONTEXT=ctx-b\nKUBE_TRANSPORT=ssh\nMGMT_HOST=b-mgmt.example\n")
			}},
		{name: "closed tunnel", args: overview, setup: func(t *testing.T, f appFixture) { f.writeB(t, "https://127.0.0.1:1") }, code: "tunnel-closed", message: "is not reachable", target: true},
		{name: "closed tunnel", args: status, setup: func(t *testing.T, f appFixture) { f.writeB(t, "https://127.0.0.1:1") }, code: "tunnel-closed", message: "is not reachable", target: true},
		{name: "closed tunnel", args: check, setup: func(t *testing.T, f appFixture) { f.writeB(t, "https://127.0.0.1:1") }, code: "tunnel-closed", message: "is not reachable", target: true},
		{name: "unknown recipe", args: []string{"app", "check", "none"}, code: "recipe-invalid", message: "unknown recipe: none"},
		{name: "unreadable selection", args: check, setup: func(t *testing.T, f appFixture) { f.writeBEnv(t, "X=1\n") }, code: "target-invalid", message: "sets no KUBECONFIG"},
		{name: "interrupt", args: check, env: "INTERRUPT=1", code: "read-failed", message: "context canceled", target: true, calls: 1},
		{name: "closed tunnel without an env file", args: overview, setup: func(t *testing.T, f appFixture) { f.writeB(t, "https://127.0.0.1:1") }, code: "tunnel-closed", message: "netcup-kube ssh tunnel start --env-file <deployment.env>", target: true, noEnvFile: true},
		{name: "nodes fail", args: overview, setup: remove("nodes"), code: "read-failed", message: "nodes could not be read", target: true, calls: 1},
		{name: "pods fail", args: overview, setup: remove("pods"), code: "read-failed", message: "pods could not be read", target: true, calls: 2},
		{name: "deployments fail", args: overview, setup: remove("deployments"), code: "read-failed", message: "deployments could not be read", target: true, calls: 3},
		{name: "cronjobs fail", args: overview, setup: remove("cronjobs"), code: "read-failed", message: "cronjobs could not be read", target: true, calls: 4},
		{name: "no list", args: overview, setup: replace("nodes", "{}"), code: "read-failed", message: "no valid answer", target: true, calls: 1},
		{name: "no JSON", args: overview, setup: replace("nodes", secretMarker), code: "read-failed", message: "no valid answer", target: true, calls: 1},
		{name: "invalid memory", args: overview, setup: replace("nodes", `{"items":[{"status":{"allocatable":{"memory":"`+secretMarker+`"}}}]}`), code: "read-failed", message: "no valid answer", target: true, calls: 1},
		{name: "interrupt", args: overview, env: "INTERRUPT=1", code: "read-failed", message: "context canceled", target: true, calls: 1},
		{name: "missing workload", args: status, code: "read-failed", message: "deployment cloudroom could not be read", target: true, calls: 1},
	} {
		t.Run(tc.args[0]+" "+tc.name, func(t *testing.T) {
			f := newOverviewFixture(t)
			if tc.setup != nil {
				tc.setup(t, f)
			}
			var stdout bytes.Buffer
			selection := []string{"--env-file", f.bEnv}
			if tc.noEnvFile {
				selection = []string{"--kubeconfig", f.bKubeconfig, "--context", "ctx-b"}
			}
			args := append(append([]string{}, tc.args...), selection...)
			res, calls := f.runTo(t, &stdout, []string{tc.env}, append(args, "--output", "json")...)
			res.stdout = stdout.String()
			r, data := decodeResult(t, res)
			if res.code != 1 || data != "null" || len(r.Findings) != 1 || r.Findings[0].Code != tc.code || r.OK ||
				!strings.Contains(r.Findings[0].Message, tc.message) || (r.Target != nil) != tc.target || strings.Count(calls, "\n") != tc.calls {
				t.Fatalf("exit %d stderr %s stdout %s calls %s", res.code, res.stderr, res.stdout, calls)
			}
			next := ""
			switch tc.code {
			case "tunnel-closed":
				if !tc.noEnvFile {
					next = "netcup-kube ssh tunnel start --env-file '" + f.bEnv + "'"
				}
			case "read-failed":
				next = "kubectl --kubeconfig '" + f.bKubeconfig + "' --context 'ctx-b' get deployments -A"
			}
			if r.Findings[0].Next != next || strings.Contains(res.stdout, `"next"`) != (next != "") {
				t.Fatalf("next %q, want %q", r.Findings[0].Next, next)
			}
			// As text, a refusal is only a message on standard error.
			stdout.Reset()
			text, _ := f.runTo(t, &stdout, []string{tc.env}, args...)
			if text.code != 1 || stdout.Len() != 0 || !strings.Contains(text.stderr, tc.message) {
				t.Fatalf("text: exit %d stderr %s stdout %s", text.code, text.stderr, stdout.String())
			}
			if strings.Contains(res.stdout+res.stderr+text.stderr, secretMarker) {
				t.Fatalf("a private value was printed: %s %s", res.stdout, text.stderr)
			}
		})
	}
}

func TestReadingCommandsRefuseTheCommandLine(t *testing.T) {
	f := newOverviewFixture(t)
	for _, args := range [][]string{
		{"overview", "--output", "yaml"}, {"overview", "--output", "json", "--unknown"}, {"overview", "--output", "json", "extra"},
		{"app", "status", "cloudroom", "--output", "yaml"}, {"app", "status", "--output", "json"},
		{"app", "check", "cloudroom", "--output", "yaml"}, {"app", "check", "--output", "json"},
	} {
		var stdout bytes.Buffer
		res, calls := f.runTo(t, &stdout, nil, append(args, "--env-file", f.bEnv)...)
		if res.code != 1 || stdout.Len() != 0 || res.stderr == "" || calls != "" {
			t.Fatalf("%q: exit %d stdout %s stderr %s calls %s", args, res.code, stdout.String(), res.stderr, calls)
		}
	}
}

func TestOverviewFailsWhenTheOutputIsLost(t *testing.T) {
	f := newOverviewFixture(t)
	for _, format := range []string{"text", "json"} {
		r, w, err := os.Pipe()
		if err != nil {
			t.Fatal(err)
		}
		_ = r.Close()
		res, _ := f.runTo(t, w, nil, "overview", "--env-file", f.bEnv, "--output", format) // runTo checks that no private file stays.
		_ = w.Close()
		if res.code != 1 || !strings.Contains(res.stderr, "broken pipe") {
			t.Fatalf("%s: exit %d stderr %s", format, res.code, res.stderr)
		}
	}
}

func TestAppStatusAsJSON(t *testing.T) {
	f := newAppFixture(t)
	f.deploy(t, "llm-proxy", "", 2, 1)
	f.deploy(t, "llm-proxy-admin", "", 0, 0)
	for _, recipe := range []string{"g-way", "llm-proxy"} {
		res, calls := f.app(t, nil, "status", recipe, "--env-file", f.bEnv, "--output", "json")
		r, data := decodeResult(t, res)
		if want := `{"recipe":"g-way","namespace":"platform","workloads":[{"name":"llm-proxy","ready":1,"wanted":2},{"name":"llm-proxy-admin","ready":0,"wanted":0}]}`; data != want {
			t.Fatalf("data\n%s\nwant\n%s", data, want)
		}
		if res.code != 0 || calls != getProxy+getAdmin || r.Command != "app status" || r.Target == nil || r.OK ||
			len(r.Findings) != 1 || r.Findings[0].Code != "replicas-not-ready" || r.Findings[0].Object != "deployment/platform/llm-proxy" {
			t.Fatalf("exit %d stdout %s calls\n%s", res.code, res.stdout, calls)
		}
	}
}

func TestMemoryQuantity(t *testing.T) {
	for text, want := range map[string]float64{
		"0": 0, "128974848": 128974848, "129e6": 129e6, "1E3": 1000, "129M": 129e6, "123Mi": 123 << 20, "1.5Gi": 1.5 * (1 << 30),
		"2Ki": 2048, "1Ti": 1 << 40, "1Pi": 1 << 50, "1Ei": 1 << 60, "2k": 2000, "1G": 1e9, "1T": 1e12, "1P": 1e15, "1E": 1e18, "500m": 0.5,
	} {
		var m memory
		if err := m.UnmarshalText([]byte(text)); err != nil || float64(m) != want {
			t.Errorf("%s: got %v (%v), want %v", text, float64(m), err, want)
		}
	}
	for _, text := range []string{"", "Mi", "x", "1Xi", "-1", "NaN", "Inf", "9000Ei"} {
		var m memory
		if err := m.UnmarshalText([]byte(text)); err == nil {
			t.Errorf("%q was accepted as %v", text, float64(m))
		}
	}
}
