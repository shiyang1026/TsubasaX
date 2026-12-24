package sshops

import (
	"bytes"
	"context"
	"crypto/subtle"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/agent"
	"golang.org/x/crypto/ssh/knownhosts"

	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
)

const (
	DefaultDialTimeout = 15 * time.Second
	DefaultCmdTimeout  = 45 * time.Second
	maxOutputBytes     = 4 << 20 // 4 MiB per stdout/stderr stream
)

// cappedBuffer is a goroutine-safe bounded writer preventing data races on
// timeout cancellation and bounding memory usage against runaway remote output.
type cappedBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
	max int
}

func newCappedBuffer(limit int) *cappedBuffer {
	return &cappedBuffer{max: limit}
}

func (b *cappedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	origLen := len(p)
	remaining := b.max - b.buf.Len()
	if remaining <= 0 {
		return origLen, nil
	}
	if len(p) > remaining {
		p = p[:remaining]
	}
	_, _ = b.buf.Write(p)
	return origLen, nil
}

func (b *cappedBuffer) BytesCopy() []byte {
	b.mu.Lock()
	defer b.mu.Unlock()
	return bytes.Clone(b.buf.Bytes())
}

type SSHDialer struct {
	DialTimeout        time.Duration
	DefaultKeyPath     string
	DefaultKnownHosts  string
	ExtraKnownHosts    []string
	FallbackToSSHAgent bool
}

func NewSSHDialer() *SSHDialer {
	return &SSHDialer{
		DialTimeout:        DefaultDialTimeout,
		FallbackToSSHAgent: true,
	}
}

type sshSessionClient struct {
	client    *ssh.Client
	agentConn net.Conn
}

func (s *sshSessionClient) Close() error {
	var errs []error
	if s.client != nil {
		if err := s.client.Close(); err != nil && !errors.Is(err, net.ErrClosed) {
			errs = append(errs, err)
		}
	}
	if s.agentConn != nil {
		if err := s.agentConn.Close(); err != nil && !errors.Is(err, net.ErrClosed) {
			errs = append(errs, err)
		}
	}
	return errors.Join(errs...)
}

func (s *sshSessionClient) Run(ctx context.Context, command string, stdin []byte) (ExecResult, error) {
	if ctx == nil {
		return ExecResult{}, errors.New("context must not be nil")
	}
	sess, err := s.client.NewSession()
	if err != nil {
		return ExecResult{}, fmt.Errorf("create ssh session: %w", err)
	}
	defer func() { _ = sess.Close() }()

	stdoutBuf := newCappedBuffer(maxOutputBytes)
	stderrBuf := newCappedBuffer(maxOutputBytes)
	sess.Stdout = stdoutBuf
	sess.Stderr = stderrBuf

	if len(stdin) > 0 {
		sess.Stdin = bytes.NewReader(stdin)
	}

	done := make(chan error, 1)
	go func() {
		done <- sess.Run(command)
	}()

	var runErr error
	select {
	case runErr = <-done:
	case <-ctx.Done():
		_ = sess.Signal(ssh.SIGTERM)
		_ = sess.Close()
		timer := time.NewTimer(2 * time.Second)
		select {
		case drainErr := <-done:
			_ = drainErr
		case <-timer.C:
		}
		timer.Stop()
		return ExecResult{
			Stdout: stdoutBuf.BytesCopy(),
			Stderr: stderrBuf.BytesCopy(),
		}, ctx.Err()
	}

	res := ExecResult{
		Stdout: stdoutBuf.BytesCopy(),
		Stderr: stderrBuf.BytesCopy(),
	}
	if runErr != nil {
		if exitErr, ok := errors.AsType[*ssh.ExitError](runErr); ok {
			res.ExitCode = exitErr.ExitStatus()
		}
		return res, runErr
	}
	return res, nil
}

func (d *SSHDialer) Dial(ctx context.Context, node model.Node) (RemoteSession, error) {
	if !node.SSH.Configured() {
		return nil, fmt.Errorf("%w: node %q has no ssh configuration", model.ErrInvalidInput, node.ID)
	}
	if err := model.ValidateSSHConfig(node.SSH); err != nil {
		return nil, err
	}

	hostKeyCallback, err := d.buildHostKeyCallback(node.SSH)
	if err != nil {
		return nil, err
	}

	authMethods, agentConn, err := d.buildAuthMethods(ctx, node.SSH)
	if err != nil {
		return nil, err
	}

	timeout := d.DialTimeout
	if timeout <= 0 {
		timeout = DefaultDialTimeout
	}
	dialCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	addr := net.JoinHostPort(node.SSH.Host, strconv.Itoa(int(node.SSH.EffectivePort())))
	var netDialer net.Dialer
	rawConn, err := netDialer.DialContext(dialCtx, "tcp", addr)
	if err != nil {
		if agentConn != nil {
			_ = agentConn.Close()
		}
		return nil, fmt.Errorf("dial ssh %s: %w", addr, err)
	}

	if deadline, ok := dialCtx.Deadline(); ok {
		_ = rawConn.SetDeadline(deadline)
	}

	clientCfg := &ssh.ClientConfig{
		User:            node.SSH.EffectiveUser(),
		Auth:            authMethods,
		HostKeyCallback: hostKeyCallback,
		Timeout:         timeout,
	}

	cConn, chans, reqs, err := ssh.NewClientConn(rawConn, addr, clientCfg)
	if err != nil {
		_ = rawConn.Close()
		if agentConn != nil {
			_ = agentConn.Close()
		}
		return nil, fmt.Errorf("ssh handshake %s: %w", addr, err)
	}
	_ = rawConn.SetDeadline(time.Time{})

	return &sshSessionClient{
		client:    ssh.NewClient(cConn, chans, reqs),
		agentConn: agentConn,
	}, nil
}

func (d *SSHDialer) buildHostKeyCallback(cfg model.SSHConfig) (ssh.HostKeyCallback, error) {
	if fp := strings.TrimSpace(cfg.HostKeySHA256); fp != "" {
		return func(_ string, _ net.Addr, key ssh.PublicKey) error {
			got := ssh.FingerprintSHA256(key)
			if subtle.ConstantTimeCompare([]byte(got), []byte(fp)) != 1 {
				return fmt.Errorf("ssh host key mismatch: got %s, want %s", got, fp)
			}
			return nil
		}, nil
	}

	var files []string
	khPath := strings.TrimSpace(cfg.KnownHostsPath)
	if khPath == "" {
		khPath = strings.TrimSpace(d.DefaultKnownHosts)
	}
	if khPath == "" {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			khPath = filepath.Join(home, ".ssh", "known_hosts")
		}
	}
	if khPath != "" {
		files = append(files, expandHome(khPath))
	}
	for _, extra := range d.ExtraKnownHosts {
		if trimmed := strings.TrimSpace(extra); trimmed != "" {
			files = append(files, expandHome(trimmed))
		}
	}
	if len(files) == 0 {
		return nil, fmt.Errorf("%w: ssh host verification requires host_key_sha256 or known_hosts file", model.ErrInvalidInput)
	}

	cb, err := knownhosts.New(files...)
	if err != nil {
		return nil, fmt.Errorf("load ssh known_hosts: %w", err)
	}
	return cb, nil
}

func (d *SSHDialer) buildAuthMethods(ctx context.Context, cfg model.SSHConfig) ([]ssh.AuthMethod, net.Conn, error) {
	var methods []ssh.AuthMethod
	var agentConn net.Conn

	keyPath := strings.TrimSpace(cfg.KeyPath)
	if keyPath == "" {
		keyPath = strings.TrimSpace(d.DefaultKeyPath)
	}
	if keyPath != "" {
		signer, err := loadPrivateKey(expandHome(keyPath), cfg.PassphraseEnv)
		if err != nil {
			return nil, nil, err
		}
		methods = append(methods, ssh.PublicKeys(signer))
		return methods, nil, nil
	}

	if d.FallbackToSSHAgent {
		if sock := strings.TrimSpace(os.Getenv("SSH_AUTH_SOCK")); sock != "" {
			var dialer net.Dialer
			if conn, err := dialer.DialContext(ctx, "unix", sock); err == nil {
				agentConn = conn
				ag := agent.NewClient(conn)
				methods = append(methods, ssh.PublicKeysCallback(ag.Signers))
			}
		}
	}

	if len(methods) == 0 {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			for _, candidate := range []string{"id_ed25519", "id_ecdsa", "id_rsa"} {
				p := filepath.Join(home, ".ssh", candidate)
				if _, statErr := os.Stat(p); statErr == nil {
					signer, err := loadPrivateKey(p, cfg.PassphraseEnv)
					if err == nil {
						methods = append(methods, ssh.PublicKeys(signer))
						break
					}
				}
			}
		}
	}

	if len(methods) == 0 {
		return nil, nil, fmt.Errorf("%w: no ssh authentication method available (configure key_path or SSH_AUTH_SOCK)", model.ErrInvalidInput)
	}
	return methods, agentConn, nil
}

func loadPrivateKey(path, passphraseEnv string) (ssh.Signer, error) {
	cleanPath := filepath.Clean(path)
	raw, err := os.ReadFile(cleanPath)
	if err != nil {
		return nil, fmt.Errorf("read ssh private key %s: %w", cleanPath, err)
	}
	if passphraseEnv != "" {
		pass := os.Getenv(passphraseEnv)
		if pass == "" {
			return nil, fmt.Errorf("ssh key passphrase env %s is empty", passphraseEnv)
		}
		signer, parseErr := ssh.ParsePrivateKeyWithPassphrase(raw, []byte(pass))
		if parseErr != nil {
			return nil, fmt.Errorf("parse encrypted ssh private key %s: %w", cleanPath, parseErr)
		}
		return signer, nil
	}
	signer, err := ssh.ParsePrivateKey(raw)
	if err != nil {
		return nil, fmt.Errorf("parse ssh private key %s: %w", cleanPath, err)
	}
	return signer, nil
}

func expandHome(path string) string {
	if !strings.HasPrefix(path, "~/") && path != "~" {
		return path
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return path
	}
	if path == "~" {
		return home
	}
	return filepath.Join(home, path[2:])
}

// DrainAndClose ensures response bodies or pipes are safely closed.
func DrainAndClose(r io.ReadCloser) {
	if r == nil {
		return
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(r, 4096))
	_ = r.Close()
}
