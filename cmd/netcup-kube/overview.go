package main

import (
	"cmp"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"math"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/mfittko/netcup-kube/internal/config"
	"github.com/mfittko/netcup-kube/internal/executor"
	"github.com/mfittko/netcup-kube/internal/output"
	"github.com/mfittko/netcup-kube/internal/target"
	"github.com/spf13/cobra"
)

// now is the clock. Only the test binary replaces it.
var now = time.Now

var overviewCmd = &cobra.Command{
	Use:   "overview",
	Short: "Show the state of the cluster: nodes, recipes, pods that are not ready and CronJobs",
	Long: `Show the state of the cluster and the next command for each problem. The command only reads.

It lists the nodes, the installed recipes that have an app.conf, the pods that are not ready and
the CronJobs. The selection flags follow the rules of 'netcup-kube target'. The exit code is 0
when the state was read, also with findings.

Examples:
  netcup-kube overview --env-file deploy/b.env
  netcup-kube overview --env-file deploy/b.env --output json`,
	// Replaces the root hook: like the target commands, overview reads only its own selection inputs.
	PersistentPreRunE: func(*cobra.Command, []string) error { return nil },
	Args:              cobra.NoArgs,
	RunE:              overview,
}

func init() {
	flags := overviewCmd.Flags()
	flags.Var(&targetEnvFile, "env-file", "Deployment env file that selects the target")
	flags.Var(&targetKubeconfig, "kubeconfig", "Kubeconfig file (one file, no path list)")
	flags.Var(&targetContext, "context", "Kubeconfig context")
	flags.VarP(&targetOutput, "output", "o", "Output format: text or json (default text)")
	rootCmd.AddCommand(overviewCmd)
}

// result is the JSON output of a reading command. Contract: docs/cli-contract.md.
type result struct {
	SchemaVersion int            `json:"schemaVersion"`
	Command       string         `json:"command"`
	Target        *target.Target `json:"target"`
	OK            bool           `json:"ok"`
	Findings      []finding      `json:"findings"`
	Data          any            `json:"data"`
}

type finding struct {
	Severity string `json:"severity"`
	Code     string `json:"code"`
	Object   string `json:"object"`
	Message  string `json:"message"`
	Next     string `json:"next,omitempty"`
}

// refusal is an error with its own code in the result. Any other error of a reading command is "read-failed".
type refusal struct {
	error
	code, object, next string
	target             *target.Target
}

// report runs read and prints its text, or its result as JSON.
func report(cmd *cobra.Command, read func(*result) (text string, err error)) error {
	format, err := output.ParseFormat(cmp.Or(targetOutput.value, "text"))
	if err != nil {
		return err
	}
	r := &result{SchemaVersion: 1, Command: strings.TrimPrefix(cmd.CommandPath(), "netcup-kube "), OK: true, Findings: []finding{}}
	text, readErr := read(r)
	if format == output.FormatText {
		if readErr == nil {
			_, readErr = io.WriteString(cmd.OutOrStdout(), text)
		}
		return readErr
	}
	if readErr != nil {
		var refused refusal
		if !errors.As(readErr, &refused) {
			refused = refusal{readErr, "read-failed", "cluster", r.kubectl("", "get deployments -A"), r.Target}
		}
		r.Target, r.OK, r.Data = refused.target, false, nil
		r.Findings = []finding{{"error", refused.code, refused.object, readErr.Error(), refused.next}}
	}
	if err := json.NewEncoder(cmd.OutOrStdout()).Encode(r); err != nil {
		return err
	}
	if readErr != nil {
		return executor.ExitCodeError{Code: 1}
	}
	return nil
}

// kubectl returns a command for the target of r. The caller quotes the values in args.
func (r *result) kubectl(namespace, args string) string {
	command := "kubectl --kubeconfig " + target.ShellQuote(r.Target.Kubeconfig) + " --context " + target.ShellQuote(r.Target.Context)
	if namespace != "" {
		command += " -n " + target.ShellQuote(namespace)
	}
	return command + " " + args
}

func (r *result) add(severity, code, kind, namespace, name, message string) {
	next := "get deployments"
	switch code { // Only a node is described: for the other kinds, kubectl describe prints environment values.
	case "node-not-ready":
		next = "describe node " + target.ShellQuote(name)
	case "pod-not-ready":
		next = "events --for " + target.ShellQuote("pod/"+name)
	case "replicas-not-ready":
		next = "get pods -o wide"
	case "version-differs":
		next = "get deployment " + target.ShellQuote(name) + " -o wide"
	case "cronjob-failed":
		next = "get jobs"
	}
	r.addNext(severity, code, kind, namespace, name, message, next)
}

// addNext adds a finding whose next command is kubectl with the arguments next. The caller quotes the values in next.
func (r *result) addNext(severity, code, kind, namespace, name, message, next string) {
	r.OK = r.OK && severity != "error"
	r.Findings = append(r.Findings, finding{severity, code, path.Join(kind, namespace, name), message, r.kubectl(namespace, next)})
}

type workloadState struct {
	Name   string `json:"name"`
	Ready  int    `json:"ready"`
	Wanted int    `json:"wanted"`
}

func (r *result) workload(namespace, name string, d deployment) workloadState {
	w := workloadState{name, d.Status.ReadyReplicas, d.Spec.Replicas}
	if w.Ready < w.Wanted {
		r.add("error", "replicas-not-ready", "deployment", namespace, name, fmt.Sprintf("%d of %d replicas are ready", w.Ready, w.Wanted))
	}
	return w
}

type overviewData struct {
	Nodes        []nodeState    `json:"nodes"`
	Recipes      []recipeState  `json:"recipes"`
	PodsNotReady []podState     `json:"podsNotReady"`
	CronJobs     []cronJobState `json:"cronJobs"`
}

type nodeState struct {
	Name        string `json:"name"`
	Ready       bool   `json:"ready"`
	Requested   int64  `json:"memoryRequestedBytes"`
	Allocatable int64  `json:"memoryAllocatableBytes"`
}

type recipeState struct {
	Recipe    string          `json:"recipe"`
	Namespace string          `json:"namespace"`
	Workloads []workloadState `json:"workloads"`
	Version   *string         `json:"version"`
	Pinned    *string         `json:"pinnedVersion"`
}

type podState struct {
	Namespace string `json:"namespace"`
	Name      string `json:"name"`
	Reason    string `json:"reason"`
}

type cronJobState struct {
	Namespace    string     `json:"namespace"`
	Name         string     `json:"name"`
	LastSchedule *time.Time `json:"lastSchedule"`
	LastSuccess  *time.Time `json:"lastSuccess"`
}

// The types below hold only the fields that overview and app check need. No type reads a message, because it can hold log lines.

type owner struct{ Kind, Name string }

type objectMeta struct {
	Namespace, Name   string
	CreationTimestamp time.Time
	OwnerReferences   []owner
}

type condition struct {
	Type, Status       string
	LastTransitionTime time.Time
}

type conditions []condition

func (c conditions) ready() bool {
	return slices.ContainsFunc(c, func(c condition) bool { return c.Type == "Ready" && c.Status == "True" })
}

type node struct {
	Metadata objectMeta
	Status   struct {
		Allocatable struct{ Memory memory }
		Conditions  conditions
	}
}

type podContainer struct {
	RestartPolicy string
	Resources     struct{ Requests struct{ Memory memory } }
}

type containerStatus struct {
	Name         string
	Ready        bool
	RestartCount int
	State        struct{ Waiting, Terminated struct{ Reason string } }
	LastState    struct{ Terminated *containerExit }
}

type pod struct {
	Metadata objectMeta
	Spec     struct {
		NodeName                   string
		Containers, InitContainers []podContainer
	}
	Status struct {
		Phase                                    string
		Conditions                               conditions
		InitContainerStatuses, ContainerStatuses []containerStatus
	}
}

func (p pod) requestedMemory() memory {
	var sum, largestInit memory
	for _, c := range p.Spec.Containers {
		sum += c.Resources.Requests.Memory
	}
	for _, c := range p.Spec.InitContainers {
		if c.RestartPolicy == "Always" {
			sum += c.Resources.Requests.Memory
		}
		largestInit = max(largestInit, c.Resources.Requests.Memory)
	}
	return max(sum, largestInit)
}

// reason is the reason of the first container that is not ready, did not complete and has one, or the phase.
func (p pod) reason() string {
	for _, c := range slices.Concat(p.Status.InitContainerStatuses, p.Status.ContainerStatuses) {
		if reason := cmp.Or(c.State.Waiting.Reason, c.State.Terminated.Reason); !c.Ready && reason != "" && reason != "Completed" {
			return reason
		}
	}
	return p.Status.Phase
}

func (p pod) notReady() bool { return p.Status.Phase != "Succeeded" && !p.Status.Conditions.ready() }

// stuck reports whether a pod that is not ready gives a finding: a container waits with a reason of a failure, or 5 minutes passed.
func (p pod) stuck() bool {
	for _, c := range slices.Concat(p.Status.InitContainerStatuses, p.Status.ContainerStatuses) {
		switch c.State.Waiting.Reason {
		case "CrashLoopBackOff", "ImagePullBackOff", "ErrImagePull", "CreateContainerConfigError":
			return true
		}
	}
	since := p.Metadata.CreationTimestamp
	for _, c := range p.Status.Conditions {
		if c.Type == "Ready" {
			since = c.LastTransitionTime
		}
	}
	return now().Sub(since) >= 5*time.Minute
}

type cronJob struct {
	Metadata objectMeta
	Status   struct {
		Active                               []struct{}
		LastScheduleTime, LastSuccessfulTime *time.Time
	}
}

// memory is a Kubernetes quantity in bytes.
type memory float64

func (m memory) bytes() int64 { return int64(math.Ceil(float64(m))) }

func (m *memory) UnmarshalText(text []byte) error {
	number, factor := string(text), 1.0
	for _, unit := range []struct {
		suffix string
		factor float64
	}{
		{"Ki", 1 << 10}, {"Mi", 1 << 20}, {"Gi", 1 << 30}, {"Ti", 1 << 40}, {"Pi", 1 << 50}, {"Ei", 1 << 60},
		{"n", 1e-9}, {"u", 1e-6}, {"m", 1e-3}, {"k", 1e3}, {"M", 1e6}, {"G", 1e9}, {"T", 1e12}, {"P", 1e15}, {"E", 1e18},
	} {
		if rest, ok := strings.CutSuffix(number, unit.suffix); ok {
			number, factor = rest, unit.factor
			break
		}
	}
	value, err := strconv.ParseFloat(number, 64)
	if value *= factor; err != nil || !(value >= 0 && value < math.MaxInt64) { // The negation also refuses NaN.
		return errors.New("invalid quantity")
	}
	*m = memory(value)
	return nil
}

// version returns the image of the container when the pinned value is an image, and the image tag otherwise.
func (d deployment) version(container, pinned string) string {
	for _, c := range d.Spec.Template.Spec.Containers {
		if c.Name != container {
			continue
		}
		name, _, _ := strings.Cut(c.Image, "@")
		if tag := strings.LastIndex(name, ":"); !strings.Contains(pinned, "/") && tag > strings.LastIndex(name, "/") {
			return name[tag+1:]
		}
		return c.Image
	}
	return ""
}

// loadPinnedApps loads each recipe that has an app.conf, with its pinned version.
func loadPinnedApps() ([]*appConf, error) {
	root, err := findProjectRoot()
	if err != nil {
		return nil, err
	}
	recipes := filepath.Join(root, "scripts", "recipes")
	paths, err := fs.Glob(os.DirFS(recipes), "*/app.conf")
	if err != nil {
		return nil, err
	}
	pins, err := config.ParseEnvFile(filepath.Join(recipes, "recipes.conf"), func(string) (string, bool) { return "", false })
	if err != nil {
		return nil, fmt.Errorf("recipes.conf could not be read: %w", err)
	}
	var apps []*appConf
	for _, p := range paths {
		conf, err := loadAppConf(path.Dir(p))
		if err != nil {
			return nil, err
		}
		if conf.Version != "" && pins[conf.Version] == "" {
			return nil, fmt.Errorf("%s is malformed: recipes.conf does not set %s", filepath.Join(recipes, p), conf.Version)
		}
		conf.pinned = pins[conf.Version]
		apps = append(apps, conf)
	}
	return apps, nil
}

// list reads all objects of one kind in the namespace of a, or in all namespaces when a has none.
func list[T any](a appRun, kind string) ([]T, error) {
	args := []string{"get", kind, "-o", "json"}
	if a.namespace == "" {
		args = slices.Insert(args, 2, "-A")
	}
	out, err := a.kubectl(args...)
	var answer struct{ Items []T }
	if err == nil && (json.Unmarshal(out, &answer) != nil || answer.Items == nil) {
		err = errors.New("kubectl gave no valid answer") // The JSON error could quote a part of a value.
	}
	if err != nil {
		return nil, fmt.Errorf("%s could not be read: %w", kind, err)
	}
	return answer.Items, nil
}

func overview(cmd *cobra.Command, _ []string) error {
	return report(cmd, func(r *result) (string, error) {
		apps, err := loadPinnedApps()
		if err != nil {
			return "", refusal{error: err, code: "recipe-invalid", object: "recipe"}
		}
		data := overviewData{[]nodeState{}, []recipeState{}, []podState{}, []cronJobState{}}
		err = runBound("", func(a appRun) error {
			r.Target = a.target
			nodes, err := list[node](a, "nodes")
			if err != nil {
				return err
			}
			pods, err := list[pod](a, "pods")
			if err != nil {
				return err
			}
			deployments, err := list[deployment](a, "deployments")
			if err != nil {
				return err
			}
			cronJobs, err := list[cronJob](a, "cronjobs")
			if err != nil {
				return err
			}
			data.addNodes(r, nodes, pods)
			data.addRecipes(r, apps, deployments)
			data.addPods(r, pods)
			data.addCronJobs(r, cronJobs)
			return nil
		})
		r.Data = data
		if err != nil {
			return "", err
		}
		return data.text(r), nil
	})
}

func (data *overviewData) addNodes(r *result, nodes []node, pods []pod) {
	requested := map[string]memory{}
	for _, p := range pods {
		if p.Status.Phase != "Succeeded" && p.Status.Phase != "Failed" {
			requested[p.Spec.NodeName] += p.requestedMemory()
		}
	}
	for _, n := range nodes {
		name, ready := n.Metadata.Name, n.Status.Conditions.ready()
		data.Nodes = append(data.Nodes, nodeState{name, ready, requested[name].bytes(), n.Status.Allocatable.Memory.bytes()})
		if !ready {
			r.add("error", "node-not-ready", "node", "", name, "the node is not ready")
		}
	}
}

// addRecipes adds one entry for each namespace that has the first declared workload of a recipe.
func (data *overviewData) addRecipes(r *result, apps []*appConf, deployments []deployment) {
	for _, app := range apps {
		for _, first := range deployments {
			if first.Metadata.Name != app.Workloads[0] {
				continue
			}
			state := recipeState{Recipe: app.recipe, Namespace: first.Metadata.Namespace, Workloads: []workloadState{}}
			if app.pinned != "" {
				state.Pinned = &app.pinned
			}
			for _, name := range app.Workloads {
				i := slices.IndexFunc(deployments, func(d deployment) bool {
					return d.Metadata.Namespace == state.Namespace && d.Metadata.Name == name
				})
				if i < 0 {
					severity := "error"
					if state.Namespace != app.Namespace {
						severity = "warning"
					}
					r.add(severity, "workload-missing", "deployment", state.Namespace, name, "the recipe "+app.recipe+" declares this deployment, but it does not exist")
					continue
				}
				state.Workloads = append(state.Workloads, r.workload(state.Namespace, name, deployments[i]))
				if name != app.Shell.Workload || app.pinned == "" {
					continue
				}
				live := deployments[i].version(app.Shell.Container, app.pinned)
				if live != "" {
					state.Version = &live
				}
				if live != app.pinned {
					r.add("warning", "version-differs", "deployment", state.Namespace, name,
						"the live version is "+cmp.Or(live, "unknown")+", the pinned version is "+app.pinned)
				}
			}
			data.Recipes = append(data.Recipes, state)
		}
	}
}

func (data *overviewData) addPods(r *result, pods []pod) {
	for _, p := range pods {
		if p.notReady() {
			data.PodsNotReady = append(data.PodsNotReady, podState{p.Metadata.Namespace, p.Metadata.Name, p.reason()})
			r.stuckPod(p)
		}
	}
}

// stuckPod adds the finding for a pod that is not ready, if the pod is stuck.
func (r *result) stuckPod(p pod) {
	if !p.stuck() {
		return
	}
	severity := "error"
	if slices.ContainsFunc(p.Metadata.OwnerReferences, func(o owner) bool { return o.Kind == "Job" }) {
		severity = "warning"
	}
	r.add(severity, "pod-not-ready", "pod", p.Metadata.Namespace, p.Metadata.Name, "the pod is not ready: "+p.reason())
}

func (data *overviewData) addCronJobs(r *result, cronJobs []cronJob) {
	for _, c := range cronJobs {
		run, success := c.Status.LastScheduleTime, c.Status.LastSuccessfulTime
		data.CronJobs = append(data.CronJobs, cronJobState{c.Metadata.Namespace, c.Metadata.Name, run, success})
		if len(c.Status.Active) == 0 && run != nil && (success == nil || run.After(*success)) {
			r.add("error", "cronjob-failed", "cronjob", c.Metadata.Namespace, c.Metadata.Name, "the last run did not succeed")
		}
	}
}

// textReport is the text output of a reading command.
type textReport struct{ strings.Builder }

func (b *textReport) line(format string, args ...any) {
	b.WriteString(printable(fmt.Sprintf(format, args...)) + "\n")
}

func (b *textReport) section(title string, entries int) {
	b.line("%s:", title)
	if entries == 0 {
		b.line("  none")
	}
}

func (b *textReport) findings(r *result) {
	b.section("findings", len(r.Findings))
	for _, f := range r.Findings {
		b.line("  %s %s %s: %s", f.Severity, f.Code, f.Object, f.Message)
		b.line("    next: %s", f.Next)
	}
}

func (data *overviewData) text(r *result) string {
	var b textReport
	line, section := b.line, b.section
	const gi = 1 << 30
	line("target: context %s, server %s", r.Target.Context, r.Target.Server)
	section("nodes", len(data.Nodes))
	for _, n := range data.Nodes {
		ready := "ready"
		if !n.Ready {
			ready = "not ready"
		}
		line("  %s: %s, memory %.1fGi requested of %.1fGi", n.Name, ready, float64(n.Requested)/gi, float64(n.Allocatable)/gi)
	}
	section("recipes", len(data.Recipes))
	for _, recipe := range data.Recipes {
		var parts []string
		for _, w := range recipe.Workloads {
			parts = append(parts, fmt.Sprintf("%s %d/%d", w.Name, w.Ready, w.Wanted))
		}
		if recipe.Pinned != nil {
			live := "unknown"
			if recipe.Version != nil {
				live = *recipe.Version
			}
			parts = append(parts, "version "+live, "pinned "+*recipe.Pinned)
		}
		line("  %s in %s: %s", recipe.Recipe, recipe.Namespace, strings.Join(parts, ", "))
	}
	section("pods not ready", len(data.PodsNotReady))
	for _, p := range data.PodsNotReady {
		line("  %s/%s: %s", p.Namespace, p.Name, p.Reason)
	}
	section("cron jobs", len(data.CronJobs))
	when := func(t *time.Time) string {
		if t == nil {
			return "never"
		}
		return t.Format(time.RFC3339)
	}
	for _, c := range data.CronJobs {
		line("  %s/%s: last run %s, last success %s", c.Namespace, c.Name, when(c.LastSchedule), when(c.LastSuccess))
	}
	b.findings(r)
	return b.String()
}
