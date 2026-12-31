package main

import (
	"bufio"
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/mfittko/netcup-kube/internal/executor"
	"github.com/mfittko/netcup-kube/internal/target"
	"github.com/spf13/cobra"
)

const (
	// replicasAnnotation holds the number of replicas that "app start" restores.
	replicasAnnotation = "netcup-kube/replicas"
	// loginShell also works in an image without bash.
	loginShell = "if command -v bash > /dev/null 2>&1; then exec bash -l; fi; exec sh -l"
	// appCallTimeout bounds each child process except the interactive shell.
	appCallTimeout = 30 * time.Second
)

var (
	appNamespace = onceFlag{name: "namespace"}
	ttyPath      = "/dev/tty" // Tests replace it.
)

var appCmd = &cobra.Command{
	Use:   "app",
	Short: "Stop, start, inspect, check and enter an installed recipe",
	Long: `Stop, start, inspect, check and enter an installed recipe, or copy one of its passwords.

Recipes: cloudroom, g-way (alias: llm-proxy), market-signals. The file app.conf in the recipe folder
declares the workloads. The selection flags follow the rules of 'netcup-kube target'.
stop and start need a confirmation on a terminal, or CONFIRM=true without one.

Examples:
  netcup-kube app status g-way --env-file deploy/b.env
  netcup-kube app check g-way --env-file deploy/b.env --output json
  netcup-kube app stop cloudroom --dry-run
  netcup-kube app secret market-signals login`,
	// Replaces the root hook: like the target commands, app reads only its own selection inputs.
	PersistentPreRunE: func(*cobra.Command, []string) error { return nil },
	// Cobra checks Args only for a command with a run function. Without both, a mistyped subcommand exits 0.
	Args: cobra.NoArgs,
	RunE: func(cmd *cobra.Command, _ []string) error { return cmd.Help() },
}

func init() {
	pf := appCmd.PersistentFlags()
	pf.Var(&targetEnvFile, "env-file", "Deployment env file that selects the target")
	pf.Var(&targetKubeconfig, "kubeconfig", "Kubeconfig file (one file, no path list)")
	pf.Var(&targetContext, "context", "Kubeconfig context")
	pf.Var(&appNamespace, "namespace", "Namespace of another copy (default: the namespace of the recipe)")
	status := &cobra.Command{Use: "status <recipe>", Short: "Print the ready and the wanted number of replicas", Args: cobra.ExactArgs(1), RunE: appStatus}
	check := &cobra.Command{Use: "check <recipe>", Short: "Print the problems of the pods, the events and the public addresses", Args: cobra.ExactArgs(1), RunE: appCheck}
	for _, reading := range []*cobra.Command{status, check} {
		reading.Flags().VarP(&targetOutput, "output", "o", "Output format: text or json (default text)")
	}
	appCmd.AddCommand(
		status,
		check,
		&cobra.Command{Use: "stop <recipe>", Short: "Save the number of replicas and scale to 0", Args: cobra.ExactArgs(1), RunE: appScale},
		&cobra.Command{Use: "start <recipe>", Short: "Scale to the saved number of replicas, or to 1", Args: cobra.ExactArgs(1), RunE: appScale},
		&cobra.Command{Use: "shell <recipe>", Short: "Open an interactive login shell", Args: cobra.ExactArgs(1), RunE: appShell},
		&cobra.Command{Use: "secret <recipe> <name>", Short: "Copy a password to the clipboard (macOS)", Args: cobra.ExactArgs(2), RunE: appSecret},
	)
	rootCmd.AddCommand(appCmd)
}

// appConf is the content of scripts/recipes/<recipe>/app.conf.
type appConf struct {
	Namespace string
	Workloads []string // Deployments
	Shell     struct{ Workload, Container string }
	Secrets   map[string]struct{ Secret, Key string }
	Version   string            // optional: the key in recipes.conf that holds the pinned version
	Checks    map[string]string // optional: for the name of an Ingress, the path that must answer

	recipe string // the name that the documentation uses
	pinned string // set by loadPinnedApps; empty without Version
}

func (c *appConf) complete() bool {
	for _, s := range c.Secrets {
		if s.Secret == "" || s.Key == "" {
			return false
		}
	}
	for ingress, path := range c.Checks {
		if ingress == "" || !strings.HasPrefix(path, "/") {
			return false
		}
	}
	return c.Namespace != "" && !slices.Contains(c.Workloads, "") && slices.Contains(c.Workloads, c.Shell.Workload) &&
		c.Shell.Container != "" && len(c.Secrets) > 0
}

func loadAppConf(recipe string) (*appConf, error) {
	root, err := findProjectRoot()
	if err != nil {
		return nil, err
	}
	folder, name := recipe, recipe
	if recipe == "g-way" || recipe == "llm-proxy" {
		folder, name = "llm-proxy", "g-way" // As in install, the folder keeps the old name.
	}
	dir := filepath.Join(root, "scripts", "recipes", folder)
	if _, err := os.Stat(filepath.Join(dir, "install.sh")); err != nil || filepath.Base(folder) != folder {
		return nil, fmt.Errorf("unknown recipe: %s", recipe)
	}
	path := filepath.Join(dir, "app.conf")
	data, err := os.ReadFile(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, fmt.Errorf("recipe %s has no app.conf, so the app commands do not support it", recipe)
	}
	if err != nil {
		return nil, err
	}
	conf := &appConf{recipe: name}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(conf); err != nil {
		return nil, fmt.Errorf("%s is malformed: %w", path, err)
	}
	if _, err := dec.Token(); err != io.EOF || !conf.complete() {
		return nil, fmt.Errorf("%s is malformed: it must hold one JSON object with namespace, workloads, shell (one of the workloads and its container) and secrets (secret and key of each name); checks is optional and maps the name of an Ingress to a path that starts with /", path)
	}
	return conf, nil
}

// appRun is one command that is bound to one target and one namespace.
type appRun struct {
	ctx       context.Context // ends on an interrupt signal
	target    *target.Target
	env       []string
	namespace string // empty for a command that reads all namespaces
}

func (c *appConf) run(do func(appRun) error) error {
	return runBound(cmp.Or(appNamespace.value, c.Namespace), do)
}

// runBound binds the selected target, calls do and removes the private files of the target.
func runBound(namespace string, do func(appRun) error) error {
	ctx, stop := signal.NotifyContext(context.Background(), target.InterruptSignals()...)
	defer stop()
	// Without this, a write to a closed stdout or stderr ends the process before the cleanup.
	signal.Notify(make(chan os.Signal, 1), syscall.SIGPIPE)
	resolver, err := newTargetResolver()
	if err != nil {
		return refusal{error: err, code: "target-invalid", object: "target"}
	}
	t, env, cleanup, err := resolver.Bind(target.Selection{
		EnvFile: targetEnvFile.value, Kubeconfig: targetKubeconfig.value, Context: targetContext.value}, os.Environ())
	if closed := (target.TunnelClosedError{}); errors.As(err, &closed) {
		return refusal{err, "tunnel-closed", "target", closed.Start, t}
	}
	if err != nil {
		return refusal{error: err, code: "target-invalid", object: "target", target: t}
	}
	defer cleanup()
	return do(appRun{ctx, t, env, namespace})
}

func (a appRun) command(ctx context.Context, args ...string) *exec.Cmd {
	if a.namespace != "" {
		args = append([]string{"-n", a.namespace}, args...)
	}
	cmd := exec.CommandContext(ctx, "kubectl", args...)
	cmd.Env, cmd.Stderr = a.env, os.Stderr
	// kubectl exec restores the terminal on SIGTERM.
	cmd.Cancel = func() error { return cmd.Process.Signal(syscall.SIGTERM) }
	cmd.WaitDelay = 5 * time.Second
	return cmd
}

// kubectl runs one bounded call. Its error never holds the output.
func (a appRun) kubectl(args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(a.ctx, appCallTimeout)
	defer cancel()
	out, err := a.command(ctx, args...).Output()
	if err != nil && ctx.Err() != nil {
		err = ctx.Err()
	}
	return out, err
}

type deployment struct {
	Metadata struct {
		Namespace, Name string
		Annotations     map[string]string
		ResourceVersion string
	}
	Spec struct {
		Replicas int
		Template struct {
			Spec struct {
				Containers []struct{ Name, Image string }
			}
		}
	}
	Status struct{ ReadyReplicas int }
}

// deployments reads all declared workloads, in the order of names.
func (a appRun) deployments(names []string) ([]deployment, error) {
	all := make([]deployment, len(names))
	for i, name := range names {
		out, err := a.kubectl("get", "deployment/"+name, "-o", "json")
		if err == nil {
			err = json.Unmarshal(out, &all[i])
		}
		if err != nil {
			return nil, fmt.Errorf("deployment %s could not be read: %w", name, err)
		}
	}
	return all, nil
}

func appStatus(cmd *cobra.Command, args []string) error {
	return report(cmd, func(r *result) (string, error) {
		conf, err := loadAppConf(args[0])
		if err != nil {
			return "", refusal{error: err, code: "recipe-invalid", object: "recipe"}
		}
		var text strings.Builder
		err = conf.run(func(a appRun) error {
			r.Target = a.target
			all, err := a.deployments(conf.Workloads)
			if err != nil {
				return err
			}
			var workloads []workloadState
			_, _ = fmt.Fprintf(&text, "namespace: %s\n", printable(a.namespace))
			for i, d := range all {
				w := r.workload(a.namespace, conf.Workloads[i], d)
				_, _ = fmt.Fprintf(&text, "deployment %s: %d ready, %d wanted\n", w.Name, w.Ready, w.Wanted)
				workloads = append(workloads, w)
			}
			r.Data = struct {
				Recipe    string          `json:"recipe"`
				Namespace string          `json:"namespace"`
				Workloads []workloadState `json:"workloads"`
			}{conf.recipe, a.namespace, workloads}
			return nil
		})
		return text.String(), err
	})
}

// appScale is "stop" and "start". It reads and checks all workloads before the first change.
func appScale(cmd *cobra.Command, args []string) error {
	conf, err := loadAppConf(args[0])
	if err != nil {
		return err
	}
	start := cmd.Name() == "start"
	return conf.run(func(a appRun) error {
		all, err := a.deployments(conf.Workloads)
		if err != nil {
			return err
		}
		out := bufio.NewWriter(cmd.OutOrStdout()) // Flush returns the first write error.
		_, _ = fmt.Fprintf(out, "target: context %s, server %s, namespace %s\n",
			printable(a.target.Context), printable(a.target.Server), printable(a.namespace))
		type change struct{ name, patch string }
		var changes []change
		for i, d := range all {
			name, replicas := conf.Workloads[i], 0
			if (d.Spec.Replicas > 0) == start {
				_, _ = fmt.Fprintf(out, "deployment %s: %d replicas, unchanged\n", name, d.Spec.Replicas)
				continue
			}
			// With the version that was read, the API server refuses the patch after a concurrent change.
			metadata := map[string]any{"resourceVersion": d.Metadata.ResourceVersion}
			if saved, ok := d.Metadata.Annotations[replicasAnnotation]; !start {
				metadata["annotations"] = map[string]string{replicasAnnotation: strconv.Itoa(d.Spec.Replicas)}
			} else if replicas = 1; ok {
				if replicas, err = strconv.Atoi(saved); err != nil || replicas < 1 {
					return fmt.Errorf("the annotation %s of deployment %s is %q, but it must be a positive whole number; correct or remove it",
						replicasAnnotation, name, saved)
				}
			}
			patch, err := json.Marshal(map[string]any{"metadata": metadata, "spec": map[string]int{"replicas": replicas}})
			if err != nil {
				return err
			}
			_, _ = fmt.Fprintf(out, "deployment %s: from %d to %d replicas\n", name, d.Spec.Replicas, replicas)
			changes = append(changes, change{name, string(patch)})
		}
		if err := out.Flush(); err != nil {
			return fmt.Errorf("the preview could not be written: %w", err)
		}
		if len(changes) == 0 || dryRun || os.Getenv("DRY_RUN") == "true" {
			return nil
		}
		if err := confirm(a.ctx, cmd.Name()+" "+args[0]); err != nil {
			return err
		}
		for _, c := range changes {
			if _, err := a.kubectl("patch", "deployment/"+c.name, "--type=merge", "-p", c.patch); err != nil {
				return fmt.Errorf("deployment %s was not scaled (%w); run the same command again to finish", c.name, err)
			}
		}
		return nil
	})
}

// confirm needs "yes" on a terminal, or CONFIRM=true without one, as recipe_confirm_or_die does.
func confirm(ctx context.Context, action string) error {
	tty, err := os.OpenFile(ttyPath, os.O_RDWR, 0)
	if err != nil {
		if os.Getenv("CONFIRM") != "true" {
			return fmt.Errorf("a run without a terminal requires CONFIRM=true; refusing: %s", action)
		}
		return nil
	}
	defer func() { _ = tty.Close() }()
	return ask(ctx, tty, action)
}

func ask(ctx context.Context, tty io.ReadWriter, action string) error {
	_, _ = fmt.Fprintf(tty, "%s (type 'yes' to continue) [no]: ", action)
	reply := make(chan string, 1)
	go func() {
		line, _ := bufio.NewReader(tty).ReadString('\n')
		reply <- strings.TrimSpace(line)
	}()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case answer := <-reply:
		if answer != "yes" {
			return errors.New("aborted")
		}
		return nil
	}
}

func appShell(_ *cobra.Command, args []string) error {
	conf, err := loadAppConf(args[0])
	if err != nil {
		return err
	}
	return conf.run(func(a appRun) error {
		shell := a.command(a.ctx, "exec", "-it", "deployment/"+conf.Shell.Workload, "-c", conf.Shell.Container, "--", "sh", "-c", loginShell)
		shell.Stdin, shell.Stdout = os.Stdin, os.Stdout
		err := shell.Run()
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			return executor.ExitCodeError{Code: exitErr.ExitCode()}
		}
		return err
	})
}

func appSecret(cmd *cobra.Command, args []string) error {
	conf, err := loadAppConf(args[0])
	if err != nil {
		return err
	}
	ref, ok := conf.Secrets[args[1]]
	if !ok {
		return fmt.Errorf("recipe %s declares no password %q; declared: %s", args[0], args[1],
			strings.Join(slices.Sorted(maps.Keys(conf.Secrets)), ", "))
	}
	pbcopy, err := exec.LookPath("pbcopy")
	if err != nil {
		return errors.New("app secret needs pbcopy, which is part of macOS")
	}
	return conf.run(func(a appRun) error {
		out, err := a.kubectl("get", "secret/"+ref.Secret, "-o", "json")
		if err != nil {
			return fmt.Errorf("secret %s could not be read: %w", ref.Secret, err)
		}
		var secret struct{ Data map[string][]byte }
		if json.Unmarshal(out, &secret) != nil { // The error could quote a part of the value.
			return fmt.Errorf("secret %s could not be parsed", ref.Secret)
		}
		value := secret.Data[ref.Key]
		if len(value) == 0 {
			return fmt.Errorf("secret %s has no value for the key %s", ref.Secret, ref.Key)
		}
		ctx, cancel := context.WithTimeout(a.ctx, appCallTimeout)
		defer cancel()
		clipboard := exec.CommandContext(ctx, pbcopy) // Its output is discarded, because it could repeat the value.
		clipboard.Stdin = bytes.NewReader(value)
		if err := clipboard.Run(); err != nil {
			return fmt.Errorf("pbcopy failed: %w", err)
		}
		_, err = fmt.Fprintf(cmd.OutOrStdout(), "copied %s of %s to the clipboard\n", args[1], args[0])
		return err
	})
}
