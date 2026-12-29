package gharunners

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"os"
	"regexp"
	"slices"
	"strings"
	"unicode"

	"github.com/mfittko/netcup-kube/internal/recipes"
)

const repoAnnotation = "gha-runners.netcup-kube/repo"

type Options struct {
	Repo, Name, Namespace, ControllerNamespace string
	ContainerMode                              string
	Token, TokenFile                           string
	TokenFileGiven, DryRun, Confirmed          bool
}

var repoPattern = regexp.MustCompile(`^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$`)
var dnsLabel = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]*[a-z0-9])?$`)
var yamlTyped = regexp.MustCompile(`^([0-9]+|0x[0-9a-f]+|0o[0-7]+|0b[01]+|[0-9]+e-?[0-9]+|[0-9]{4}-[0-9]{1,2}-[0-9]{1,2}|y|yes|n|no|true|false|on|off|null)$`)

func (o Options) validate() error {
	if !repoPattern.MatchString(o.Repo) {
		return errors.New("invalid runner repository")
	}
	for _, part := range strings.Split(o.Repo, "/") {
		if part == "." || part == ".." {
			return errors.New("invalid runner repository")
		}
	}
	if len(o.Name) > 45 || !dnsLabel.MatchString(o.Name) || yamlTyped.MatchString(o.Name) {
		return errors.New("invalid runner name")
	}
	for _, ns := range []string{o.Namespace, o.ControllerNamespace} {
		if len(ns) > 63 || !dnsLabel.MatchString(ns) {
			return errors.New("invalid runner namespace")
		}
	}
	return nil
}

type releaseRef struct {
	name, driver string // Empty driver uses the active Helm backend.
}

// releaseOwned checks storage directly because Helm list omits unknown-status releases.
func releaseOwned(ctx context.Context, o Options, run recipes.Command, install bool) (bool, []releaseRef, error) {
	for _, variable := range os.Environ() {
		key, value, _ := strings.Cut(variable, "=")
		if strings.HasPrefix(key, "HELM_KUBE") && value != "" {
			return false, nil, errors.New("Helm-specific Kubernetes overrides are unsupported; use KUBECONFIG; refusing mutation")
		}
	}
	active := "secret"
	switch os.Getenv("HELM_DRIVER") {
	case "", "secret", "secrets":
	case "configmap", "configmaps":
		active = "configmap"
	default:
		return false, nil, errors.New("unsupported HELM_DRIVER; refusing mutation")
	}
	kind := active + "s"
	if install {
		kind = "secrets,configmaps"
	}
	raw, _, err := run(ctx, "kubectl", []string{"get", kind, "--namespace", o.Namespace, "--selector", "owner=helm", "-o", "json"}, nil)
	var releases struct {
		Items []struct {
			Kind     string
			Metadata struct {
				Name, Namespace string
				Labels          map[string]string
			}
		}
	}
	if err != nil || json.Unmarshal(raw, &releases) != nil || releases.Items == nil {
		return false, nil, errors.New("could not list runner release; refusing mutation")
	}
	names := make(map[releaseRef]bool)
	for _, release := range releases.Items {
		m := release.Metadata
		name := m.Labels["name"]
		if m.Name == "" || m.Namespace != o.Namespace || name == "" || m.Labels["owner"] != "helm" {
			return false, nil, errors.New("invalid runner release identity; refusing mutation")
		}
		ref := releaseRef{name: name}
		if install {
			if release.Kind != "Secret" && release.Kind != "ConfigMap" {
				return false, nil, errors.New("invalid runner release kind; refusing mutation")
			}
			if driver := strings.ToLower(release.Kind); driver != active {
				ref.driver = driver
			}
		}
		names[ref] = true
	}
	current := releaseRef{name: o.Name}
	owned := names[current]
	delete(names, current)
	others := slices.SortedFunc(maps.Keys(names), func(a, b releaseRef) int {
		if a.name == b.name {
			return strings.Compare(a.driver, b.driver)
		}
		return strings.Compare(a.name, b.name)
	})
	if !owned {
		return false, others, nil
	}
	values, err := releaseValues(ctx, o, run, current)
	if err != nil || values["githubConfigUrl"] != "https://github.com/"+o.Repo || values["runnerScaleSetName"] != o.Name || values["githubConfigSecret"] != "gha-"+o.Name+"-github" {
		return false, nil, errors.New("runner release ownership mismatch or unreadable values; refusing mutation; pass a distinct --name")
	}
	return true, others, nil
}

func releaseValues(ctx context.Context, o Options, run recipes.Command, ref releaseRef) (map[string]any, error) {
	command, prefix := "helm", ""
	args := []string{"get", "values", ref.name, "--namespace", o.Namespace, "-o", "json"}
	if ref.driver != "" {
		command, prefix = "env", "HELM_DRIVER="+ref.driver
		args = append([]string{prefix, "helm"}, args...)
		prefix += " "
	}
	raw, _, err := run(ctx, command, args, nil)
	// A map keeps Helm's case-sensitive keys; struct decoding would also match case variants.
	var values map[string]any
	if err != nil || json.Unmarshal(raw, &values) != nil {
		return nil, fmt.Errorf("cannot read release %s; refusing install; make %shelm get values %s -n %s work, then rerun", ref.name, prefix, ref.name, o.Namespace)
	}
	return values, nil
}

func checkRepositoryIsolation(ctx context.Context, o Options, run recipes.Command, others []releaseRef) error {
	container := o.ContainerMode != "runner"
	var conflicts []string
	var nameCollision error
	for _, ref := range others {
		values, err := releaseValues(ctx, o, run, ref)
		if err != nil {
			return err
		}
		url, present := values["githubConfigUrl"]
		if !present {
			continue
		}
		if ref.name == o.Name {
			nameCollision = fmt.Errorf("runner release already exists with HELM_DRIVER=%s; use that driver or pass a distinct --name", ref.driver)
		}
		mode, _ := values["containerMode"].(map[string]any)
		_, hasType := mode["type"]
		container = container || hasType
		if url == "https://github.com/"+o.Repo {
			continue
		}
		label := "--name " + ref.name
		raw, _ := url.(string)
		if repo, ok := strings.CutPrefix(raw, "https://github.com/"); ok && repoPattern.MatchString(repo) {
			label += " (" + repo + ")"
		}
		conflicts = append(conflicts, label)
	}
	if container && len(conflicts) > 0 {
		return fmt.Errorf("container mode requires a single repository in %s; other scale sets: %s; uninstall the other scale sets, use --container-mode runner for every scale set or use another cluster", o.Namespace, strings.Join(conflicts, ", "))
	}
	return nameCollision
}

func readObject(ctx context.Context, o Options, run recipes.Command, kind, name string) (bool, string, error) {
	raw, _, err := run(ctx, "kubectl", []string{"get", strings.ToLower(kind), name, "--namespace", o.Namespace, "--ignore-not-found=true", "-o", "json"}, nil)
	fail := fmt.Errorf("Cannot read %s %s/%s; refusing mutation", kind, o.Namespace, name)
	if err != nil {
		return false, "", fail
	}
	if len(bytes.TrimSpace(raw)) == 0 {
		return false, "", nil
	}
	var object struct {
		Kind     string
		Metadata struct {
			Name, Namespace string
			Annotations     map[string]string
		}
	}
	if json.Unmarshal(raw, &object) != nil || object.Kind != kind || object.Metadata.Name != name || object.Metadata.Namespace != o.Namespace {
		return false, "", fail
	}
	return true, object.Metadata.Annotations[repoAnnotation], nil
}

func mutate(ctx context.Context, o Options, run recipes.Command, out io.Writer, command string, args []string, payload []byte) error {
	if o.DryRun {
		_, err := fmt.Fprintln(out, "[DRY_RUN]", command, strings.Join(args, " "))
		return err
	}
	if _, _, err := run(ctx, command, args, payload); err != nil {
		return errors.New("could not " + args[0] + " runner resource; earlier steps may have completed")
	}
	return nil
}

// PrepareCredentials owns every guard before namespace or credential writes.
// Subprocess output and credentials never become returned errors or previews.
func PrepareCredentials(ctx context.Context, o Options, run recipes.Command, out io.Writer) error {
	if err := o.validate(); err != nil {
		return err
	}
	owned, others, err := releaseOwned(ctx, o, run, true)
	if err != nil {
		return err
	}
	if err := checkRepositoryIsolation(ctx, o, run, others); err != nil {
		return err
	}
	token := o.Token
	if o.TokenFileGiven {
		if o.TokenFile == "" {
			return errors.New("--token-file requires a path")
		}
		raw, err := os.ReadFile(o.TokenFile)
		if err != nil {
			return errors.New("Token file not readable")
		}
		token = string(raw)
	}
	token = strings.Map(func(r rune) rune {
		if unicode.IsSpace(r) {
			return -1
		}
		return r
	}, token)
	if token == "" && o.TokenFileGiven {
		return errors.New("Token file is empty")
	}
	secretName := "gha-" + o.Name + "-github"
	present, annotation, err := readObject(ctx, o, run, "Secret", secretName)
	if err != nil {
		return err
	}
	if token == "" && (!present || (!owned && annotation != o.Repo)) {
		return errors.New("No GitHub token with proven Secret ownership: pass --token-file or GITHUB_PAT")
	}
	for _, ns := range []string{o.ControllerNamespace, o.Namespace} {
		payload, _ := json.Marshal(map[string]any{"apiVersion": "v1", "kind": "Namespace", "metadata": map[string]string{"name": ns}})
		if err := mutate(ctx, o, run, out, "kubectl", []string{"apply", "-f", "-"}, payload); err != nil {
			return err
		}
	}
	if token != "" {
		// create/replace never store last-applied-configuration (which would copy the token);
		// a full replace also drops one left by an earlier client-side apply.
		write := "create"
		if present {
			write = "replace"
		}
		payload, _ := json.Marshal(map[string]any{"apiVersion": "v1", "kind": "Secret", "type": "Opaque", "metadata": map[string]any{"name": secretName, "namespace": o.Namespace, "annotations": map[string]string{repoAnnotation: o.Repo}}, "stringData": map[string]string{"github_token": token}})
		if err := mutate(ctx, o, run, out, "kubectl", []string{write, "-f", "-"}, payload); err != nil {
			return err
		}
	}
	return nil
}

// Uninstall retains ARC credentials until Helm succeeds and the exact set is absent.
func Uninstall(ctx context.Context, o Options, run recipes.Command, out io.Writer) error {
	if err := o.validate(); err != nil {
		return err
	}
	if !o.Confirmed {
		return errors.New("runner uninstall requires confirmation")
	}
	owned, _, err := releaseOwned(ctx, o, run, false)
	if err != nil {
		return err
	}
	secretName := "gha-" + o.Name + "-github"
	if !owned {
		_, annotation, err := readObject(ctx, o, run, "Secret", secretName)
		if err != nil {
			return err
		}
		if annotation != "" && annotation != o.Repo {
			return errors.New("orphan runner Secret belongs to another repository; refusing mutation")
		}
	}
	if owned {
		if err := mutate(ctx, o, run, out, "helm", []string{"uninstall", o.Name, "--namespace", o.Namespace, "--wait", "--timeout", "5m"}, nil); err != nil {
			return errors.New("runner Helm uninstall failed or timed out; Secret retained; Helm release may already be removed")
		}
	}
	if !o.DryRun || !owned {
		present, _, err := readObject(ctx, o, run, "AutoscalingRunnerSet", o.Name)
		if err != nil {
			return fmt.Errorf("%w; Secret retained; Helm release may already be removed", err)
		}
		if present {
			return fmt.Errorf("AutoscalingRunnerSet %s/%s still exists; Secret retained; retry --uninstall later", o.Namespace, o.Name)
		}
	}
	for _, target := range []struct{ kind, name string }{{"daemonset", "gha-" + o.Name + "-prepull"}, {"configmap", "gha-" + o.Name + "-hook"}, {"secret", secretName}} {
		if err := mutate(ctx, o, run, out, "kubectl", []string{"delete", "--ignore-not-found=true", target.kind, target.name, "--namespace", o.Namespace}, nil); err != nil {
			return fmt.Errorf("%w; Helm release may already be removed; retry cleanup", err)
		}
	}
	return nil
}
