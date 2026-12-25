package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/mfittko/netcup-kube/internal/tunnel"
)

func TestInstallDomainFollowup(t *testing.T) {
	if _, err := os.Stat("/etc/caddy/Caddyfile"); err == nil {
		t.Skip("automatic remote domains only run on a local installation")
	}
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
				// The default file: an explicit --env-file refuses --host.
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
			domains, err := os.ReadFile(filepath.Join(dir, "domains"))
			if wantDry {
				if !os.IsNotExist(err) {
					t.Fatal("dry-run invoked automatic domain mutation")
				}
			} else if err != nil || strings.Count(string(domains), "--add-domains") != 2 || !strings.Contains(string(domains), "proxy.example.com") || !strings.Contains(string(domains), "admin.example.com") {
				t.Fatal("live domain updates were lost")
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

func TestBuildRemoteDNSAddDomainsArgs(t *testing.T) {
	testCases := []struct {
		name     string
		envFile  string
		domain   string
		expected []string
	}{
		{
			name:    "includes-arg-separator",
			envFile: "/tmp/envfile.env",
			domain:  "example.com",
			expected: []string{
				"remote",
				"--config",
				"/work/config/netcup-kube.env",
				"run",
				"--no-tty",
				"--env-file",
				"/tmp/envfile.env",
				"--",
				"dns",
				"--type",
				"edge-http",
				"--add-domains",
				"example.com",
			},
		},
	}

	for _, tc := range testCases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			args := buildRemoteDNSAddDomainsArgs("/work/config/netcup-kube.env", tc.envFile, tc.domain)
			if len(args) != len(tc.expected) {
				t.Fatalf("expected %d args, got %d: %#v", len(tc.expected), len(args), args)
			}
			for i := range tc.expected {
				if args[i] != tc.expected[i] {
					t.Fatalf("arg[%d]: expected %q, got %q", i, tc.expected[i], args[i])
				}
			}
		})
	}
}

func TestManualRemoteDNSAddDomainsCommand_UsesSeparator(t *testing.T) {
	host := "llm-proxy.example.com"
	cmd := manualRemoteDNSAddDomainsCommand("/work/b.env", host)

	if !strings.Contains(cmd, ` remote --config "/work/b.env" run --no-tty -- dns `) {
		t.Fatalf("expected manual command to include '--' separator: %q", cmd)
	}
}

func TestParseRecipeHostArgs(t *testing.T) {
	testCases := []struct {
		name     string
		args     []string
		expHost  string
		expAdmin string
	}{
		{
			name:     "no-hosts",
			args:     []string{"--namespace", "platform"},
			expHost:  "",
			expAdmin: "",
		},
		{
			name:     "host-equals",
			args:     []string{"--host=llm-proxy.example.com"},
			expHost:  "llm-proxy.example.com",
			expAdmin: "",
		},
		{
			name:     "host-space-separated",
			args:     []string{"--host", "llm-proxy.example.com"},
			expHost:  "llm-proxy.example.com",
			expAdmin: "",
		},
		{
			name:     "admin-host-equals",
			args:     []string{"--admin-host=llm-proxy-admin.example.com"},
			expHost:  "",
			expAdmin: "llm-proxy-admin.example.com",
		},
		{
			name:     "admin-host-space-separated",
			args:     []string{"--admin-host", "llm-proxy-admin.example.com"},
			expHost:  "",
			expAdmin: "llm-proxy-admin.example.com",
		},
		{
			name:     "both-hosts",
			args:     []string{"--host", "llm-proxy.example.com", "--admin-host", "llm-proxy-admin.example.com"},
			expHost:  "llm-proxy.example.com",
			expAdmin: "llm-proxy-admin.example.com",
		},
		{
			name:     "missing-host-value-does-not-consume-next-flag",
			args:     []string{"--host", "--admin-host", "llm-proxy-admin.example.com"},
			expHost:  "",
			expAdmin: "llm-proxy-admin.example.com",
		},
	}

	for _, tc := range testCases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			host, adminHost := parseRecipeHostArgs(tc.args)
			if host != tc.expHost {
				t.Fatalf("host: expected %q, got %q", tc.expHost, host)
			}
			if adminHost != tc.expAdmin {
				t.Fatalf("adminHost: expected %q, got %q", tc.expAdmin, adminHost)
			}
		})
	}
}

func TestUniqueNonEmptyStrings(t *testing.T) {
	got := uniqueNonEmptyStrings([]string{"", "a.example.com", " ", "a.example.com", "b.example.com"})
	expected := []string{"a.example.com", "b.example.com"}
	if len(got) != len(expected) {
		t.Fatalf("expected %d items, got %d: %#v", len(expected), len(got), got)
	}
	for i := range expected {
		if got[i] != expected[i] {
			t.Fatalf("item[%d]: expected %q, got %q", i, expected[i], got[i])
		}
	}
}
