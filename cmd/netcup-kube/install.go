package main

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"syscall"

	"github.com/mfittko/netcup-kube/internal/executor"
	"github.com/mfittko/netcup-kube/internal/target"
	"github.com/spf13/cobra"
)

const serverKubeconfigPath = "/etc/rancher/k3s/k3s.yaml"

var installCmd = &cobra.Command{
	Use:   "install <recipe> [recipe-options]",
	Short: "Install optional components and tools onto the k3s cluster",
	Long: `Install optional components (recipes) onto the k3s cluster.

This command installs recipes (add-ons) such as Argo CD, PostgreSQL, Redis,
Sealed Secrets, Prometheus, and more. Each recipe is installed via its
dedicated install script.

--env-file <file> selects one deployment by its KUBECONFIG and NETCUP_KUBE_CONTEXT.
The target is fixed at the start. Copy the kubeconfig and start the SSH tunnel first.

--dry-run shows a preview and changes nothing in the cluster. A recipe without a preview refuses it.

A recipe never changes Caddy. For a host, it prints the 'dns' command that you can run next.

Available recipes:
  argo-cd                  Install Argo CD (GitOps continuous delivery tool)
  postgres                 Install PostgreSQL (Bitnami Helm chart)
  redis                    Install Redis (Bitnami Helm chart)
  sealed-secrets           Install Sealed Secrets (encrypt secrets for Git)
  redisinsight             Install RedisInsight (Redis GUI)
  kube-prometheus-stack    Install Grafana + Prometheus + Alertmanager
  g-way                    Install g-way (Helm chart; Secret-backed config; alias: llm-proxy)
  market-signals           Install or update a copy of Market Signals (Tailscale access)
  metoro                   Install Metoro eBPF monitoring + OTLP collector
  openclaw                 Install OpenClaw with kernel-level network monitoring
  gha-runners              Install self-hosted GitHub Actions runners (ARC scale set)
  cloudroom                Install a self-hosted Cloudroom Core with Claude Code (Tailscale access)
  claude-pod               Install a pod with Claude Code Remote Control servers for one Claude login
  stalwart                 Install a Stalwart mail, calendar and contacts server (--node, --backup-node and --host required)
  watch                    Install cluster-watch (Prometheus metrics: which workload talks to which target)
  cluster-backup           Copy the K3s snapshots and the server token to a second node, encrypted (--node, --backup-node and --recipient-cert required)

Examples:
  netcup-kube install argo-cd --help
  netcup-kube install argo-cd --host cd.example.com
  netcup-kube install redis --namespace platform --storage 20Gi`,
	DisableFlagParsing: true,
	RunE: func(cmd *cobra.Command, args []string) error {
		// Global flags may come before or after the recipe name
		_, _, _, remaining := parseGlobalFlagsFromArgs(args)
		selected, err := selectedEnvFile(args)
		if err != nil {
			return err
		}
		args = remaining

		// Need at least the recipe name
		if len(args) < 1 {
			return cmd.Help()
		}

		// Check for help flag on the install command itself (not the recipe)
		if args[0] == "-h" || args[0] == "--help" || args[0] == "help" {
			return cmd.Help()
		}

		recipe, recipeArgs := args[0], args[1:]
		if recipe == "g-way" {
			recipe = "llm-proxy" // g-way continues llm-proxy; the folder keeps the old name.
		}

		// Find project root
		projectRoot, err := findProjectRoot()
		if err != nil {
			return fmt.Errorf("could not find project root: %w", err)
		}

		// Check if recipe exists
		recipesDir := filepath.Join(projectRoot, "scripts", "recipes")
		recipeScript := filepath.Join(recipesDir, recipe, "install.sh")

		if _, err := os.Stat(recipeScript); err != nil {
			if os.IsNotExist(err) {
				return fmt.Errorf("unknown recipe: %s\nRun 'netcup-kube install --help' to see available recipes", recipe)
			}
			return fmt.Errorf("cannot access recipe script: %w", err)
		}

		// Ensure script is executable
		if err := os.Chmod(recipeScript, 0755); err != nil {
			return fmt.Errorf("failed to make recipe script executable: %w", err)
		}

		// Check if this is a help request - if so, skip the target selection. After the first
		// argument, the bare word "help" can be an option value.
		isHelpRequest := slices.Contains(recipeArgs, "-h") || slices.Contains(recipeArgs, "--help") ||
			len(recipeArgs) > 0 && recipeArgs[0] == "help"

		// Run the recipe
		recipeCmd := exec.Command(recipeScript, recipeArgs...)
		executable, err := os.Executable()
		if err != nil {
			return fmt.Errorf("could not locate running executable: %w", err)
		}
		recipeCmd.Env = append(cfg.ToEnvSlice(), "NETCUP_KUBE_BIN="+executable, "NETCUP_KUBE_ENV_FILE="+selected)
		recipeCmd.Stdin = os.Stdin
		recipeCmd.Stdout = os.Stdout
		recipeCmd.Stderr = os.Stderr

		if isHelpRequest {
			// "--help" can also be an option value, so the recipe must not find any cluster.
			recipeCmd.Env = append(target.WithoutTarget(recipeCmd.Env), "KUBECONFIG="+os.DevNull, "NETCUP_KUBE_CONFIG_SOURCE=")
			err = recipeCmd.Run()
		} else {
			var resolver target.Resolver
			if resolver, err = newTargetResolver(); err != nil {
				return err
			}
			err = resolver.Run(target.Selection{EnvFile: selected}, recipeCmd)
		}
		if err != nil {
			var exitErr *exec.ExitError
			if !errors.As(err, &exitErr) {
				return fmt.Errorf("recipe %s did not run: %w", recipe, err)
			}
			code := exitErr.ExitCode()
			if ws, ok := exitErr.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
				code = 128 + int(ws.Signal())
			}
			return executor.ExitCodeError{Code: code}
		}

		return nil
	},
}

// selectedEnvFile returns the one --env-file value in args, or "" when there is none.
func selectedEnvFile(args []string) (string, error) {
	f := onceFlag{name: "env-file"}
	for i, arg := range args {
		value, found := strings.CutPrefix(arg, "--env-file=")
		if arg == "--env-file" && i+1 < len(args) {
			value, found = args[i+1], true
		}
		if found {
			if err := f.Set(value); err != nil {
				return "", err
			}
		}
	}
	return f.value, nil
}
