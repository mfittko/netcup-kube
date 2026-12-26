package main

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/mfittko/netcup-kube/internal/tunnel"
)

// The recipe gets the resolved DRY_RUN. A live and a dry run both leave the domains of Caddy alone.
func TestInstallRunsNoDomainFollowup(t *testing.T) {
	oldDir, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	oldCfg, oldExecutor, oldEnvFile, oldDry, oldWrite := cfg, scriptExecutor, envFile, dryRun, dryRunWriteFiles
	t.Cleanup(func() {
		_ = os.Chdir(oldDir)
		cfg, scriptExecutor, envFile, dryRun, dryRunWriteFiles = oldCfg, oldExecutor, oldEnvFile, oldDry, oldWrite
	})
	for _, mode := range []string{"flag", "environment", "env-file", "quoted-env-file", "flag-over-file", "live"} {
		t.Run(mode, func(t *testing.T) {
			dir := t.TempDir()
			for path, content := range map[string]string{
				"scripts/main.sh":                    "#!/bin/sh\nexit 0\n",
				"scripts/recipes/fixture/install.sh": "#!/bin/sh\nprintf '%s' \"$DRY_RUN\" > \"$FIXTURE_RECIPE\"\n",
				"bin/netcup-kube":                    "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$FIXTURE_DOMAINS\"\n",
				"config/fixture.env":                 "DRY_RUN=" + map[string]string{"env-file": "true", "quoted-env-file": `"true"`, "flag-over-file": `'false'`}[mode] + "\n",
			} {
				full := filepath.Join(dir, path)
				if err := os.MkdirAll(filepath.Dir(full), 0755); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(full, []byte(content), 0700); err != nil {
					t.Fatal(err)
				}
			}
			if err := os.Chdir(dir); err != nil {
				t.Fatal(err)
			}
			for _, tool := range []string{"kubectl", "ssh", "scp"} {
				writeFile(t, filepath.Join(dir, "stubs", tool), fakeKubectl, 0755)
			}
			writeFile(t, filepath.Join(dir, "kubeconfig"), kubeconfigJSON(t, "a", testCAPEM(t), map[string][2]string{"a": {"https://a.example:6443", ""}}), 0600)
			t.Setenv("PATH", filepath.Join(dir, "stubs")+string(os.PathListSeparator)+os.Getenv("PATH"))
			t.Setenv("FAKE_LOG", filepath.Join(dir, "kubectl.log"))
			t.Setenv("HOME", dir)
			t.Setenv("NETCUP_KUBE_CONTEXT", "")
			t.Setenv("KUBECONFIG", filepath.Join(dir, "kubeconfig"))
			t.Setenv("FIXTURE_RECIPE", filepath.Join(dir, "recipe"))
			t.Setenv("FIXTURE_DOMAINS", filepath.Join(dir, "domains"))
			t.Setenv("DRY_RUN", map[bool]string{true: "true", false: "false"}[mode == "environment"])
			envFile, dryRun, dryRunWriteFiles = "", false, false
			args := []string{"fixture", "--host", "proxy.example.com", "--admin-host=admin.example.com"}
			if mode == "flag" || mode == "flag-over-file" {
				args = append(args, "--dry-run")
			}
			if mode == "env-file" || mode == "quoted-env-file" || mode == "flag-over-file" {
				if err := os.Rename(filepath.Join(dir, "config/fixture.env"), filepath.Join(dir, "config/netcup-kube.env")); err != nil {
					t.Fatal(err)
				}
			}
			if err := rootCmd.PersistentPreRunE(installCmd, args); err != nil {
				t.Fatal(err)
			}
			if err := installCmd.RunE(installCmd, args); err != nil {
				t.Fatal(err)
			}
			recipe, err := os.ReadFile(filepath.Join(dir, "recipe"))
			wantDry := mode != "live"
			if err != nil || (string(recipe) == "true") != wantDry {
				t.Fatal("recipe did not receive resolved dry-run configuration")
			}
			if calls := readFile(t, filepath.Join(dir, "domains")); calls != "" {
				t.Fatalf("install started a domain update: %s", calls)
			}
		})
	}
}

func TestTunnelManager(t *testing.T) {
	// Test the tunnel manager creation
	mgr := tunnel.New("testuser", "test.example.com", "6443", "127.0.0.1", "6443")

	if mgr == nil {
		t.Fatal("tunnel.New() returned nil")
	}

	// Check that we can get the control socket path
	socket := mgr.GetControlSocket()
	if socket == "" {
		t.Error("GetControlSocket() returned empty string")
	}

	t.Logf("Control socket: %s", socket)
}
