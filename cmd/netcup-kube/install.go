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

func manualRemoteDNSAddDomainsCommand(configFile, domain string) string {
	return fmt.Sprintf("CONFIRM=true bin/netcup-kube remote --config %q run --no-tty -- dns --type edge-http --add-domains \"%s\"", configFile, domain)
}

var installCmd = &cobra.Command{
	Use:   "install <recipe> [recipe-options]",
	Short: "Install optional components and tools onto the k3s cluster",
	Long: `Install optional components (recipes) onto the k3s cluster.

This command installs recipes (add-ons) such as Argo CD, PostgreSQL, Redis,
Sealed Secrets, Prometheus, and more. Each recipe is installed via its
dedicated install script.

--env-file <file> selects one deployment by its KUBECONFIG and NETCUP_KUBE_CONTEXT.
The target is fixed at the start. Copy the kubeconfig and start the SSH tunnel first.

Available recipes:
  argo-cd                  Install Argo CD (GitOps continuous delivery tool)
  postgres                 Install PostgreSQL (Bitnami Helm chart)
  redis                    Install Redis (Bitnami Helm chart)
  sealed-secrets           Install Sealed Secrets (encrypt secrets for Git)
  redisinsight             Install RedisInsight (Redis GUI)
  kube-prometheus-stack    Install Grafana + Prometheus + Alertmanager
  dashboard                Install Kubernetes Dashboard (official web UI)
  llm-proxy                Install llm-proxy (Helm chart; Secret-backed config)
  metoro                   Install Metoro eBPF monitoring + OTLP collector
  openclaw                 Install OpenClaw with kernel-level network monitoring
  gha-runners              Install self-hosted GitHub Actions runners (ARC scale set)
  cloudroom                Install a self-hosted Cloudroom Core with Claude Code (Tailscale access)
  stalwart                 Install a Stalwart mail, calendar and contacts server (--node and --host required)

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
		if selected != "" {
			for _, arg := range recipeArgs {
				if flag, _, _ := strings.Cut(arg, "="); flag == "--host" || flag == "--admin-host" {
					return fmt.Errorf("%s changes the edge proxy of the default server and is refused with --env-file; "+
						"run the recipe on the selected server: netcup-kube remote --config %q install %s %s <fqdn>", flag, selected, recipe, flag)
				}
			}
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

		// Parse --host flag for automatic domain management
		hostArg, adminHostArg := parseRecipeHostArgs(recipeArgs)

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

		var bound *target.Target
		if isHelpRequest {
			// "--help" can also be an option value, so the recipe must not find any cluster. The edge
			// step of lib.sh does nothing with this KUBECONFIG.
			recipeCmd.Env = append(target.WithoutTarget(recipeCmd.Env, selected == ""), "KUBECONFIG="+os.DevNull, "NETCUP_KUBE_CONFIG_SOURCE=")
			err = recipeCmd.Run()
		} else {
			var resolver target.Resolver
			if resolver, err = newTargetResolver(); err != nil {
				return err
			}
			bound, err = resolver.Run(target.Selection{EnvFile: selected}, recipeCmd)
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

		// If recipe succeeded and --host/--admin-host were specified, auto-add domain(s) to Caddy
		domainsToAdd := uniqueNonEmptyStrings([]string{hostArg, adminHostArg})
		// Recipes print their usage and exit 0 for the bare word "help" at any option position.
		if !isHelpRequest && !slices.Contains(recipeArgs, "help") && len(domainsToAdd) > 0 && cfg.Env["DRY_RUN"] != "true" {
			// Only do this when running locally (not on the server)
			if _, err := os.Stat("/etc/caddy/Caddyfile"); err != nil {
				remoteBin := filepath.Join(projectRoot, "bin", "netcup-kube")
				if _, err := os.Stat(remoteBin); err == nil {
					// Create temp env file with CONFIRM=true
					tmpEnv, err := os.CreateTemp("", "netcup-kube-install.env.*")
					if err != nil {
						fmt.Fprintf(os.Stderr, "Warning: failed to create temp env file: %v\n", err)
						return nil
					}
					tmpEnvPath := tmpEnv.Name()
					defer func() {
						if removeErr := os.Remove(tmpEnvPath); removeErr != nil {
							fmt.Fprintf(os.Stderr, "Warning: failed to remove temp env file: %v\n", removeErr)
						}
					}()

					if _, err := tmpEnv.WriteString("CONFIRM=true\n"); err != nil {
						fmt.Fprintf(os.Stderr, "Warning: failed to write temp env file: %v\n", err)
						_ = tmpEnv.Close()
						return nil
					}
					if closeErr := tmpEnv.Close(); closeErr != nil {
						fmt.Fprintf(os.Stderr, "Warning: failed to close temp env file: %v (continuing)\n", closeErr)
					}

					edgeConfig := filepath.Join(projectRoot, "config", "netcup-kube.env")
					if bound.ConfigSource != nil {
						edgeConfig = *bound.ConfigSource
					}
					fmt.Printf("\nThe edge step uses %s\n", edgeConfig)

					for _, domain := range domainsToAdd {
						fmt.Printf("\nAdding %s to Caddy edge-http domains...\n", domain)

						// Run the domain add command
						dnsCmd := exec.Command(remoteBin, buildRemoteDNSAddDomainsArgs(edgeConfig, tmpEnvPath, domain)...)
						dnsCmd.Stdout = os.Stdout
						dnsCmd.Stderr = os.Stderr

						if err := dnsCmd.Run(); err == nil {
							fmt.Println("✓ Domain added successfully!")
						} else {
							fmt.Printf("⚠ Failed to add domain automatically. Run manually:\n")
							fmt.Printf("  %s\n", manualRemoteDNSAddDomainsCommand(edgeConfig, domain))
						}
					}
				}
			}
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

func buildRemoteDNSAddDomainsArgs(configFile, envFile, domain string) []string {
	return []string{"remote", "--config", configFile, "run", "--no-tty", "--env-file", envFile, "--", "dns", "--type", "edge-http", "--add-domains", domain}
}

func parseRecipeHostArgs(recipeArgs []string) (host string, adminHost string) {
	for i, arg := range recipeArgs {
		switch {
		case strings.HasPrefix(arg, "--host="):
			host = strings.TrimPrefix(arg, "--host=")
		case arg == "--host" && i+1 < len(recipeArgs) && !strings.HasPrefix(recipeArgs[i+1], "--"):
			host = recipeArgs[i+1]
		case strings.HasPrefix(arg, "--admin-host="):
			adminHost = strings.TrimPrefix(arg, "--admin-host=")
		case arg == "--admin-host" && i+1 < len(recipeArgs) && !strings.HasPrefix(recipeArgs[i+1], "--"):
			adminHost = recipeArgs[i+1]
		}
	}

	return host, adminHost
}

func uniqueNonEmptyStrings(values []string) []string {
	seen := make(map[string]struct{}, len(values))
	unique := make([]string, 0, len(values))
	for _, value := range values {
		trimmed := strings.TrimSpace(value)
		if trimmed == "" {
			continue
		}
		if _, ok := seen[trimmed]; ok {
			continue
		}
		seen[trimmed] = struct{}{}
		unique = append(unique, trimmed)
	}
	return unique
}
