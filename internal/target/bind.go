package target

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

// WithoutTarget returns environ without the variables that may select or redirect a target.
// keepEdge keeps EDGE_* and CADDY_*, which the edge step of a recipe on the server reads.
func WithoutTarget(environ []string, keepEdge bool) []string {
	kept := make([]string, 0, len(environ))
	for _, kv := range environ {
		key, _, _ := strings.Cut(kv, "=")
		edge := strings.HasPrefix(key, "EDGE_") || strings.HasPrefix(key, "CADDY_")
		if !Isolated(key) || keepEdge && edge {
			kept = append(kept, kv)
		}
	}
	return kept
}

// Run resolves sel once and runs cmd against that target. cmd.Env must hold the complete
// environment of cmd; Run replaces every target setting in it. The returned Target is nil only when
// sel does not resolve. cmd gets its ConfigSource, empty without an env file, as
// NETCUP_KUBE_CONFIG_SOURCE.
//
// KUBECONFIG becomes a private file followed by the source kubeconfig. kubectl and helm take a
// context or cluster entry from the first file that holds it, so the private file fixes the
// context, the server and the CA for the whole run. The sign-in data stays in the source file.
// Interrupt signals are forwarded to cmd. The private file is removed after cmd ends and, when a
// signal was forwarded, after every descendant of cmd ends.
func (r Resolver) Run(sel Selection, cmd *exec.Cmd) (*Target, error) {
	sigs := make(chan os.Signal, 8)
	for _, s := range interruptSignals {
		if !signal.Ignored(s) { // keep nohup working
			signal.Notify(sigs, s)
		}
	}
	defer signal.Stop(sigs)

	t, err := r.Resolve(sel, false)
	if err != nil {
		return nil, err
	}
	if t.Transport == "ssh" {
		return t, fmt.Errorf("KUBE_TRANSPORT=ssh is not supported until exact tunnel verification exists; "+
			"start the tunnel yourself (%s) and set KUBE_TRANSPORT=direct", t.tunnelStart())
	}
	if err := t.reachable(); err != nil {
		return t, err
	}

	private, err := t.writePrivate()
	if err != nil {
		return t, err
	}
	defer func() { _ = os.Remove(private) }()

	r.Environ = WithoutTarget(cmd.Env, sel.EnvFile == "")
	ctx, stop := signal.NotifyContext(context.Background(), interruptSignals...)
	env, cleanup, err := r.kubectlEnv(ctx, envMap(r.Environ))
	stop() // before Start, so that cmd inherits an ignored SIGHUP
	if err != nil {
		return t, err
	}
	defer cleanup()
	source := ""
	if t.ConfigSource != nil {
		source = *t.ConfigSource
	}
	cmd.Env = append(env, "KUBECONFIG="+private+string(os.PathListSeparator)+t.Kubeconfig, "NETCUP_KUBE_CONFIG_SOURCE="+source)

	select {
	case s := <-sigs:
		return t, fmt.Errorf("interrupted by signal: %s", s)
	default:
	}
	// Every descendant of cmd inherits the write end, so EOF means that none is left. It becomes
	// descriptor 4, because is_tty in common.sh closes descriptor 3.
	alive, inherited, err := os.Pipe()
	if err != nil {
		return t, err
	}
	defer func() { _ = alive.Close() }()
	cmd.ExtraFiles = []*os.File{nil, inherited}
	err = cmd.Start()
	_ = inherited.Close()
	if err != nil {
		return t, err
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	for signaled := false; ; {
		select {
		case s := <-sigs:
			signaled = true
			_ = cmd.Process.Signal(s)
		case err := <-done:
			// After a signal, a descendant may still start kubectl and must find the private file.
			if signaled || len(sigs) > 0 {
				// Without this, a write to a closed stderr ends the process before the cleanup.
				signal.Notify(make(chan os.Signal, 1), syscall.SIGPIPE)
				fmt.Fprintln(os.Stderr, "install is waiting for the remaining processes of the recipe")
				_, _ = io.Copy(io.Discard, alive)
			}
			return t, err
		}
	}
}

// tunnelStart is the command that starts the tunnel of the selected deployment.
func (t *Target) tunnelStart() string {
	if t.ConfigSource == nil {
		return "netcup-kube ssh tunnel start"
	}
	return fmt.Sprintf("netcup-kube ssh tunnel start --env-file %q", *t.ConfigSource)
}

// reachable dials an API server on a loopback address, where a closed SSH tunnel is the usual
// failure, and names the command that starts the tunnel.
func (t *Target) reachable() error {
	u, err := url.Parse(t.Server)
	if err != nil {
		return err
	}
	host := u.Hostname()
	if t.cluster.ProxyURL != "" || (host != "localhost" && !net.ParseIP(host).IsLoopback()) {
		return nil
	}
	conn, err := net.DialTimeout("tcp", net.JoinHostPort(host, firstNonEmpty(u.Port(), "443")), 3*time.Second)
	if err != nil {
		return fmt.Errorf("API server %s of context %q is not reachable (%w); start the SSH tunnel: %s", t.Server, t.Context, err, t.tunnelStart())
	}
	return conn.Close()
}

// writePrivate writes the selected context and cluster, without any user entry, to a new file
// with mode 0600 and returns its path.
func (t *Target) writePrivate() (string, error) {
	if u, err := url.Parse(t.cluster.ProxyURL); err != nil || u.User != nil {
		return "", fmt.Errorf("cluster %q: proxy-url must be a valid URL without userinfo", t.Cluster)
	}
	content, err := json.Marshal(map[string]any{
		"apiVersion": "v1", "kind": "Config", "current-context": t.Context,
		"contexts": []any{map[string]any{"name": t.Context, "context": map[string]string{
			"cluster": t.Cluster, "user": t.User, "namespace": t.Namespace}}},
		"clusters": []any{map[string]any{"name": t.Cluster, "cluster": t.cluster}},
	})
	if err != nil {
		return "", err
	}
	f, err := os.CreateTemp("", "netcup-kube-target-*.json")
	if err != nil {
		return "", err
	}
	// kubectl skips a KUBECONFIG entry that it cannot find, and would then use the source context.
	if !filepath.IsAbs(f.Name()) || strings.ContainsRune(f.Name()+t.Kubeconfig, os.PathListSeparator) {
		err = fmt.Errorf("TMPDIR must be absolute, and TMPDIR and the kubeconfig path must not contain %q", os.PathListSeparator)
	} else {
		_, err = f.Write(content)
	}
	if err = errors.Join(err, f.Close()); err != nil {
		_ = os.Remove(f.Name())
		return "", err
	}
	return f.Name(), nil
}
