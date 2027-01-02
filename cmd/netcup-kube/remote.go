package main

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"

	"github.com/mfittko/netcup-kube/internal/config"
	"github.com/mfittko/netcup-kube/internal/remote"
	"github.com/mfittko/netcup-kube/internal/target"
	"github.com/spf13/cobra"
)

var (
	remoteHost       string
	remoteUser       string
	remotePubKey     string
	remoteRepo       string
	remoteConfigPath string
)

var remoteCmd = &cobra.Command{
	Use:          "remote",
	Short:        "Execute commands on remote hosts",
	Long:         `Remote execution engine for netcup-kube, providing safer, more reliable remote operations.`,
	SilenceUsage: true,
}

var remoteProvisionCmd = &cobra.Command{
	Use:   "provision",
	Short: "Prepare the target host (sudo user + repo clone/update)",
	Long: `Provision prepares a fresh Netcup Debian 13 host from root credentials.

This command:
- Sets up SSH key access via root@<host>
- Installs sudo + git on the server (apt)
- Creates a sudo-enabled user and configures authorized_keys
- Clones the netcup-kube repo

Examples:
  netcup-kube remote provision
  netcup-kube remote --host root.example.com --user ops provision
  ROOT_PASS=xxx netcup-kube remote --host 203.0.113.10 provision`,
	RunE: func(cmd *cobra.Command, args []string) error {
		cfg, err := loadRemoteConfig(cmd)
		if err != nil {
			return err
		}
		return remote.Provision(cfg)
	},
}

var remoteGitCmd = &cobra.Command{
	Use:   "git",
	Short: "Remote git control for the repo (checkout/pull branch/ref)",
	Long: `Manage git state of the remote repository.

Examples:
  netcup-kube remote git --branch main --pull
  netcup-kube remote git --ref v1.0.0
  netcup-kube remote git --branch develop`,
	RunE: func(cmd *cobra.Command, args []string) error {
		cfg, err := loadRemoteConfig(cmd)
		if err != nil {
			return err
		}

		client := remote.NewSSHClient(cfg.Host, cfg.User)

		// Ensure user access and repo exists
		if err := client.TestConnection(); err != nil {
			return fmt.Errorf("SSH connection failed. Run 'netcup-kube remote provision' first")
		}

		opts := remote.GitOptions{
			Branch:    gitBranch,
			Ref:       gitRef,
			Pull:      gitPull,
			PullIsSet: cmd.Flags().Changed("pull") || cmd.Flags().Changed("no-pull"),
		}

		// Default to pull for standalone git command
		if !opts.PullIsSet {
			opts.Pull = true
			opts.PullIsSet = true
		}

		return remote.RemoteGitSync(client, cfg.GetRemoteRepoDir(), opts)
	},
}

var remoteBuildCmd = &cobra.Command{
	Use:   "build",
	Short: "Build the Go CLI for the remote host (cross-compile locally and upload)",
	Long: `Build netcup-kube for the remote host architecture and upload.

This command:
- Detects the remote host architecture (amd64/arm64)
- Builds the Go CLI locally with cross-compilation
- Uploads the binary to the remote host

Examples:
  netcup-kube remote build
  netcup-kube remote build --branch main --pull`,
	RunE: func(cmd *cobra.Command, args []string) error {
		cfg, err := loadRemoteConfig(cmd)
		if err != nil {
			return err
		}

		client := remote.NewSSHClient(cfg.Host, cfg.User)

		// Ensure user access and repo exists
		if err := client.TestConnection(); err != nil {
			return fmt.Errorf("SSH connection failed. Run 'netcup-kube remote provision' first")
		}

		// Determine project root (try current directory first)
		projectRoot, err := findProjectRoot()
		if err != nil {
			return fmt.Errorf("could not find project root: %w", err)
		}

		opts := remote.GitOptions{
			Branch:    gitBranch,
			Ref:       gitRef,
			Pull:      gitPull,
			PullIsSet: cmd.Flags().Changed("pull") || cmd.Flags().Changed("no-pull"),
		}

		return remote.RemoteBuildAndUpload(client, cfg, projectRoot, opts)
	},
}

var (
	gitBranch  string
	gitRef     string
	gitPull    bool
	runNoTTY   bool
	runEnvFile string
	runBranch  string
	runRef     string
	runPull    bool
)

var remoteSmokeCmd = &cobra.Command{
	Use:   "smoke",
	Short: "Run a safe DRY_RUN smoke test on the remote management node",
	Long: `Run smoke tests in DRY_RUN mode on the remote host.

This command:
- Builds and uploads the netcup-kube binary
- Runs a series of non-interactive smoke tests
- Validates that the CLI works correctly on the remote host

Examples:
  netcup-kube remote smoke
  netcup-kube remote smoke --branch main --pull`,
	RunE: func(cmd *cobra.Command, args []string) error {
		cfg, err := loadRemoteConfig(cmd)
		if err != nil {
			return err
		}

		// Determine project root
		projectRoot, err := findProjectRoot()
		if err != nil {
			return fmt.Errorf("could not find project root: %w", err)
		}

		opts := remote.GitOptions{
			Branch:    gitBranch,
			Ref:       gitRef,
			Pull:      gitPull,
			PullIsSet: cmd.Flags().Changed("pull") || cmd.Flags().Changed("no-pull"),
		}

		return remote.Smoke(cfg, opts, projectRoot)
	},
}

var remoteRunCmd = &cobra.Command{
	Use:   "run [netcup-kube args...]",
	Short: "Run a netcup-kube command on the target host (forces TTY by default)",
	Long: `Execute a netcup-kube command on the remote host.

This command:
- Optionally syncs the remote repo to a specific branch/ref
- Uploads an env file if specified
- Runs the netcup-kube command with sudo
- Forces a TTY by default for interactive prompts

Examples:
  netcup-kube remote run bootstrap
  netcup-kube remote run pair
  netcup-kube remote --config ./config/netcup-kube.env run --env-file ./config/netcup-kube.env bootstrap
  netcup-kube remote run --branch main --pull bootstrap
  netcup-kube remote --host test.example.com run --no-tty --env-file ./env/test.env bootstrap
  netcup-kube remote run -- dns --help`,
	RunE: func(cmd *cobra.Command, args []string) error {
		cfg, err := loadRemoteConfig(cmd)
		if err != nil {
			return err
		}

		pullIsSet := cmd.Flags().Changed("pull") || cmd.Flags().Changed("no-pull")
		if runBranch != "" && !pullIsSet {
			runPull = true
		}

		opts := remote.RunOptions{
			ForceTTY: !runNoTTY,
			EnvFile:  runEnvFile,
			Git: remote.GitOptions{
				Branch:    runBranch,
				Ref:       runRef,
				Pull:      runPull,
				PullIsSet: pullIsSet,
			},
			Args: args,
		}

		// If no args (or user asked for run help), show help for this subcommand.
		if len(opts.Args) == 0 || opts.Args[0] == "-h" || opts.Args[0] == "--help" || opts.Args[0] == "help" {
			return cmd.Help()
		}

		return remote.Run(cfg, opts)
	},
}

var remoteInstallCmd = &cobra.Command{
	Use:                "install <recipe> [recipe-options]",
	Short:              "Run the installer for a recipe on the remote management node",
	DisableFlagParsing: true, // Allow recipe flags to pass through
	Long: `Execute a recipe installer on the remote host.

This command:
- Optionally syncs the remote repo to a specific branch/ref
- Uploads an env file if specified
- Runs the netcup-kube install command on the remote host
- Forces a TTY by default for interactive prompts

Note: Remote flags (--config, --host, --user, --env-file, --branch, --pull, --no-tty) must come BEFORE the recipe name.
      --config or --host selects the server. --env-file only uploads a file and needs one of them.
      --pubkey and --repo are not accepted.
      Recipe flags (--namespace, --storage, etc.) come AFTER the recipe name.

Examples:
  netcup-kube remote install argo-cd --host cd.example.com
  netcup-kube remote install --config ./deploy/b.env argo-cd --host cd.example.com
  netcup-kube remote install --config ./config/netcup-kube.env --env-file ./env/postgres.env postgres --namespace platform --storage 50Gi
  netcup-kube remote install --branch main --pull postgres --uninstall
  netcup-kube remote install --no-tty postgres`,
	RunE: func(cmd *cobra.Command, args []string) error {
		// Manual flag parsing since DisableFlagParsing is enabled
		var (
			recipeArgs  []string
			installArgs = []string{"install"}
			i           = 0
		)

		// Parse remote flags
		for i < len(args) {
			arg := args[i]
			if arg == "-h" || arg == "--help" || arg == "help" {
				return cmd.Help()
			}
			// Remote flags that take values
			name, val, hasVal := strings.Cut(arg, "=")
			switch name {
			case "--env-file", "--branch", "--ref", "--host", "--user", "--config":
				if !hasVal {
					i++
					if i >= len(args) {
						return fmt.Errorf("flag %s requires a value", name)
					}
					val = args[i]
				}
				// An empty server selector must not fall back to the default server.
				if val == "" {
					return fmt.Errorf("flag %s requires a value", name)
				}
				// Prevent interpreting another flag as the value
				if val[0] == '-' {
					return fmt.Errorf("flag %s requires a value, but got another flag %q", name, val)
				}
				if err := cmd.Flags().Set(strings.TrimPrefix(name, "--"), val); err != nil {
					return err
				}
				i++
				continue
			}
			// Boolean flags
			if arg == "--pull" {
				runPull = true
				i++
				continue
			}
			if arg == "--no-pull" {
				runPull = false
				i++
				continue
			}
			if arg == "--no-tty" {
				runNoTTY = true
				i++
				continue
			}
			// Flags of the remote install command
			if arg == "--dry-run" || arg == "--dry-run-write-files" {
				installArgs = append(installArgs, arg)
				i++
				continue
			}
			// Any other flag would end this loop and hide a later --config or --host.
			if strings.HasPrefix(arg, "-") {
				return fmt.Errorf("flag %s is not accepted between 'remote' and the recipe name", name)
			}
			// Everything else is recipe name + args
			recipeArgs = args[i:]
			break
		}

		if len(recipeArgs) == 0 {
			return cmd.Help()
		}
		for _, arg := range recipeArgs {
			name, _, _ := strings.Cut(arg, "=")
			if (name == "--env-file" || name == "--config") && remoteConfigPath == "" && remoteHost == "" {
				return fmt.Errorf("%s after the recipe name does not select the server of 'remote'; add --config <file> or --host <host> before it", name)
			}
		}

		cfg, err := loadRemoteConfig(cmd)
		if err != nil {
			return err
		}

		pullIsSet := runPull || runBranch != ""
		if runBranch != "" && !runPull {
			runPull = true
		}

		installArgs = append(installArgs, recipeArgs...)

		opts := remote.RunOptions{
			ForceTTY: !runNoTTY,
			EnvFile:  runEnvFile,
			Git: remote.GitOptions{
				Branch:    runBranch,
				Ref:       runRef,
				Pull:      runPull,
				PullIsSet: pullIsSet,
			},
			Args: installArgs,
		}

		return remote.Run(cfg, opts)
	},
}

var errEnvFileServer = errors.New("--env-file does not select the server of 'remote'; add --config <file> or --host <host>")

func loadRemoteConfig(cmd *cobra.Command) (*remote.Config, error) {
	// An empty server selector must not fall back to the default server.
	for _, flag := range [][2]string{{"config", remoteConfigPath}, {"host", remoteHost}} {
		if cmd.Flags().Changed(flag[0]) && flag[1] == "" {
			return nil, fmt.Errorf("flag --%s requires a value", flag[0])
		}
	}
	if cmd.Flags().Changed("env-file") && remoteConfigPath == "" && remoteHost == "" {
		return nil, errEnvFileServer
	}
	if remoteConfigPath != "" {
		// LoadConfigFromEnv below would fill an unassigned ${VAR} from the environment, which may name
		// another deployment. A missing file keeps its handling there.
		lookup := func(name string) (string, bool) { return os.Getenv(name), !target.Isolated(name) }
		if _, err := config.ParseEnvFile(remoteConfigPath, lookup); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return nil, fmt.Errorf("failed to load config: %w", err)
		}
	}
	cfg := buildRemoteConfig(cmd)
	if err := cfg.LoadConfigFromEnv(cfg.ConfigPath); err != nil {
		return nil, fmt.Errorf("failed to load config: %w", err)
	}
	if cfg.Host == "" {
		return nil, fmt.Errorf("no host provided and no MGMT_HOST/MGMT_IP found in config")
	}
	return cfg, nil
}

func buildRemoteConfig(cmd *cobra.Command) *remote.Config {
	cfg := remote.NewConfig()

	if remoteHost != "" {
		cfg.Host = remoteHost
	}

	// Only treat --user as explicit when the flag was actually provided.
	if cmd != nil && cmd.Flags().Changed("user") && remoteUser != "" {
		cfg.User = remoteUser
		cfg.UserExplicit = true
	}
	if remotePubKey != "" {
		cfg.PubKeyPath = remotePubKey
	}
	if remoteRepo != "" {
		cfg.RepoURL = remoteRepo
	}

	// Use default config path if not specified
	if remoteConfigPath == "" {
		remoteConfigPath = filepath.Join("config", "netcup-kube.env")
	}
	cfg.ConfigPath = remoteConfigPath

	return cfg
}

func init() {
	// Add remote command flags
	remoteCmd.PersistentFlags().StringVar(&remoteHost, "host", "", "Remote host or IP address")
	remoteCmd.PersistentFlags().StringVar(&remoteUser, "user", "cubeadmin", "Remote sudo user")
	remoteCmd.PersistentFlags().StringVar(&remotePubKey, "pubkey", "", "Path to SSH public key")
	remoteCmd.PersistentFlags().StringVar(&remoteRepo, "repo", "https://github.com/mfittko/netcup-kube.git", "Repository URL")
	remoteCmd.PersistentFlags().StringVar(&remoteConfigPath, "config", "", "Path to config file (default: config/netcup-kube.env)")

	// Add git flags to commands that need them
	for _, cmd := range []*cobra.Command{remoteGitCmd, remoteBuildCmd, remoteSmokeCmd} {
		cmd.Flags().StringVar(&gitBranch, "branch", "", "Git branch name")
		cmd.Flags().StringVar(&gitRef, "ref", "", "Git ref (commit/tag)")
		cmd.Flags().BoolVar(&gitPull, "pull", false, "Pull latest changes")
		cmd.Flags().Bool("no-pull", false, "Do not pull changes")
	}

	// Add subcommands
	remoteCmd.AddCommand(remoteProvisionCmd)
	remoteCmd.AddCommand(remoteGitCmd)
	remoteCmd.AddCommand(remoteBuildCmd)
	remoteCmd.AddCommand(remoteSmokeCmd)
	remoteCmd.AddCommand(remoteRunCmd)
	remoteCmd.AddCommand(remoteInstallCmd)

	// remote run flags (netcup-kube args should go after `--` if they start with `-`)
	remoteRunCmd.Flags().BoolVar(&runNoTTY, "no-tty", false, "Disable forced TTY (default: forces a TTY for prompts)")
	remoteRunCmd.Flags().StringVar(&runEnvFile, "env-file", "", "Upload and source an env file before running netcup-kube")
	remoteRunCmd.Flags().StringVar(&runBranch, "branch", "", "Git branch name")
	remoteRunCmd.Flags().StringVar(&runRef, "ref", "", "Git ref (commit/tag)")
	remoteRunCmd.Flags().BoolVar(&runPull, "pull", false, "Pull latest changes (ff-only)")
	remoteRunCmd.Flags().Bool("no-pull", false, "Do not pull changes")

	// remote install flags
	remoteInstallCmd.Flags().BoolVar(&runNoTTY, "no-tty", false, "Disable forced TTY (default: forces a TTY for prompts)")
	remoteInstallCmd.Flags().StringVar(&runEnvFile, "env-file", "", "Upload and source an env file before running installer")
	remoteInstallCmd.Flags().StringVar(&runBranch, "branch", "", "Git branch name")
	remoteInstallCmd.Flags().StringVar(&runRef, "ref", "", "Git ref (commit/tag)")
	remoteInstallCmd.Flags().BoolVar(&runPull, "pull", false, "Pull latest changes (ff-only)")
	remoteInstallCmd.Flags().Bool("no-pull", false, "Do not pull changes")
}
