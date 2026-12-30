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
func WithoutTarget(environ []string) []string {
	kept := make([]string, 0, len(environ))
	for _, kv := range environ {
		key, _, _ := strings.Cut(kv, "=")
		if !Isolated(key) {
			kept = append(kept, kv)
		}
	}
	return kept
}

// Bind resolves sel once and returns the target and environ with every target setting replaced. It
// refuses KUBE_TRANSPORT=ssh and a closed tunnel. The environment holds the ConfigSource of the
// target, empty without an env file, as NETCUP_KUBE_CONFIG_SOURCE.
//
// KUBECONFIG becomes a private file followed by the source kubeconfig. kubectl and helm take a
// context or cluster entry from the first file that holds it, so the private file fixes the
// context, the server and the CA until cleanup removes it. The sign-in data stays in the source file.
// The caller must trap InterruptSignals before the call, so that an interrupt cannot skip cleanup.
//
// An error after the target is resolved also returns the target. A closed tunnel is a TunnelClosedError.
func (r Resolver) Bind(sel Selection, environ []string) (t *Target, env []string, cleanup func(), err error) {
	if t, err = r.Resolve(sel, false); err != nil {
		return nil, nil, nil, err
	}
	if t.Transport == "ssh" {
		return t, nil, nil, fmt.Errorf("KUBE_TRANSPORT=ssh is not supported until exact tunnel verification exists; "+
			"start the tunnel yourself (%s) and set KUBE_TRANSPORT=direct", t.tunnelStart())
	}
	if err := t.reachable(); err != nil {
		return t, nil, nil, err
	}

	private, err := t.writePrivate()
	if err != nil {
		return t, nil, nil, err
	}

	r.Environ = WithoutTarget(environ)
	ctx, stop := signal.NotifyContext(context.Background(), InterruptSignals()...)
	env, removePreferences, err := r.kubectlEnv(ctx, envMap(r.Environ))
	stop()
	if err != nil {
		_ = os.Remove(private)
		return t, nil, nil, err
	}
	source := ""
	if t.ConfigSource != nil {
		source = *t.ConfigSource
	}
	env = append(env, "KUBECONFIG="+private+string(os.PathListSeparator)+t.Kubeconfig, "NETCUP_KUBE_CONFIG_SOURCE="+source)
	return t, env, func() { removePreferences(); _ = os.Remove(private) }, nil
}

// Run binds cmd to the target of sel and runs it. cmd.Env must hold the complete environment of cmd.
// Interrupt signals are forwarded to cmd. The private file is removed after cmd ends and, when a
// signal was forwarded, after every descendant of cmd ends.
func (r Resolver) Run(sel Selection, cmd *exec.Cmd) error {
	sigs := make(chan os.Signal, 8)
	signal.Notify(sigs, InterruptSignals()...)
	defer signal.Stop(sigs)

	_, env, cleanup, err := r.Bind(sel, cmd.Env)
	if err != nil {
		return err
	}
	defer cleanup()
	cmd.Env = env

	select {
	case s := <-sigs:
		return fmt.Errorf("interrupted by signal: %s", s)
	default:
	}
	// Every descendant of cmd inherits the write end, so EOF means that none is left. It becomes
	// descriptor 4, because is_tty in common.sh closes descriptor 3.
	alive, inherited, err := os.Pipe()
	if err != nil {
		return err
	}
	defer func() { _ = alive.Close() }()
	cmd.ExtraFiles = []*os.File{nil, inherited}
	err = cmd.Start()
	_ = inherited.Close()
	if err != nil {
		return err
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
			return err
		}
	}
}

// TunnelClosedError means that the API server on a loopback address does not answer.
type TunnelClosedError struct {
	error
	Start string // the command that starts the tunnel, empty when no env file selected the target
}

// ShellQuote returns s as one word of a POSIX shell command.
func ShellQuote(s string) string { return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'" }

// tunnelStart is the command that starts the tunnel of the selected deployment. Without an env file
// it holds a placeholder, because the bare command can start the tunnel of another deployment.
func (t *Target) tunnelStart() string {
	if t.ConfigSource == nil {
		return "netcup-kube ssh tunnel start --env-file <deployment.env>"
	}
	return "netcup-kube ssh tunnel start --env-file " + ShellQuote(*t.ConfigSource)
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
		closed := TunnelClosedError{error: fmt.Errorf("API server %s of context %q is not reachable (%w); start the SSH tunnel: %s",
			t.Server, t.Context, err, t.tunnelStart())}
		if t.ConfigSource != nil {
			closed.Start = t.tunnelStart()
		}
		return closed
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
