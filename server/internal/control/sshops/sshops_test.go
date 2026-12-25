package sshops

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/binary"
	"encoding/pem"
	"errors"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"

	"github.com/stretchr/testify/require"
	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"

	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
)

func TestShellQuotePreventsInjection(t *testing.T) {
	q := ShellQuote("foo'; rm -rf / #")
	require.Equal(t, `'foo'\''; rm -rf / #'`, q)
	cmd := BuildCommand(true, "cat", "/etc/tsubasax-node/peers.toml")
	require.Equal(t, `sudo -n 'cat' '/etc/tsubasax-node/peers.toml'`, cmd)
}

func startTestSSHServer(t *testing.T, authorizedPub ssh.PublicKey) (addr string, hostPub ssh.PublicKey, stop func()) {
	t.Helper()

	_, hostPriv, err := ed25519.GenerateKey(rand.Reader)
	require.NoError(t, err)
	hostSigner, err := ssh.NewSignerFromKey(hostPriv)
	require.NoError(t, err)

	cfg := &ssh.ServerConfig{
		PublicKeyCallback: func(_ ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
			if bytes.Equal(key.Marshal(), authorizedPub.Marshal()) {
				return &ssh.Permissions{}, nil
			}
			return nil, errors.New("unauthorized key")
		},
	}
	cfg.AddHostKey(hostSigner)

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(t, err)

	var wg sync.WaitGroup
	wg.Go(func() {
		for {
			conn, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			wg.Go(func() {
				defer func() { _ = conn.Close() }()
				sConn, chans, reqs, herr := ssh.NewServerConn(conn, cfg)
				if herr != nil {
					return
				}
				defer func() { _ = sConn.Close() }()
				go ssh.DiscardRequests(reqs)
				for newChan := range chans {
					if newChan.ChannelType() != "session" {
						_ = newChan.Reject(ssh.UnknownChannelType, "unsupported")
						continue
					}
					ch, requests, aerr := newChan.Accept()
					if aerr != nil {
						return
					}
					go handleTestSSHSession(ch, requests)
				}
			})
		}
	})

	return ln.Addr().String(), hostSigner.PublicKey(), func() {
		_ = ln.Close()
		wg.Wait()
	}
}

func handleTestSSHSession(ch ssh.Channel, reqs <-chan *ssh.Request) {
	defer func() { _ = ch.Close() }()
	for req := range reqs {
		if req.Type != "exec" {
			if req.WantReply {
				_ = req.Reply(false, nil)
			}
			continue
		}
		if req.WantReply {
			_ = req.Reply(true, nil)
		}
		var payload struct {
			Command string
		}
		_ = ssh.Unmarshal(req.Payload, &payload)
		_, _ = ch.Write([]byte("echo:" + payload.Command))
		var exitStatus [4]byte
		binary.BigEndian.PutUint32(exitStatus[:], 0)
		_, _ = ch.SendRequest("exit-status", false, exitStatus[:])
		return
	}
}

func writeTestClientKey(t *testing.T) (keyPath string, pub ssh.PublicKey) {
	t.Helper()
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	require.NoError(t, err)
	pemBlock, err := ssh.MarshalPrivateKey(priv, "test-key")
	require.NoError(t, err)
	keyPath = filepath.Join(t.TempDir(), "id_ed25519")
	require.NoError(t, os.WriteFile(keyPath, pem.EncodeToMemory(pemBlock), 0o600))
	signer, err := ssh.NewSignerFromKey(priv)
	require.NoError(t, err)
	return keyPath, signer.PublicKey()
}

func TestSSHDialerStrictHostKeyVerification(t *testing.T) {
	keyPath, clientPub := writeTestClientKey(t)
	addr, hostPub, stop := startTestSSHServer(t, clientPub)
	defer stop()

	host, portStr, err := net.SplitHostPort(addr)
	require.NoError(t, err)
	port, err := strconv.Atoi(portStr)
	require.NoError(t, err)

	dialer := NewSSHDialer()
	dialer.FallbackToSSHAgent = false

	// 1. Pinned host_key_sha256 succeeds.
	node := model.Node{
		ID: "n1",
		SSH: model.SSHConfig{
			Host:          host,
			Port:          uint16(port),
			User:          "root",
			KeyPath:       keyPath,
			HostKeySHA256: ssh.FingerprintSHA256(hostPub),
		},
	}
	sess, err := dialer.Dial(context.Background(), node)
	require.NoError(t, err)
	res, err := sess.Run(context.Background(), "uname -a", nil)
	require.NoError(t, err)
	require.Equal(t, "echo:uname -a", string(res.Stdout))
	require.NoError(t, sess.Close())

	// 2. Mismatched host_key_sha256 is strictly rejected.
	nodeBadPin := node
	nodeBadPin.SSH.HostKeySHA256 = "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
	_, err = dialer.Dial(context.Background(), nodeBadPin)
	require.Error(t, err)
	require.Contains(t, err.Error(), "host key mismatch")

	// 3. Valid known_hosts entry succeeds; empty/unknown known_hosts fails.
	khPath := filepath.Join(t.TempDir(), "known_hosts")
	line := knownhosts.Line([]string{knownhosts.Normalize(addr)}, hostPub)
	require.NoError(t, os.WriteFile(khPath, []byte(line+"\n"), 0o600))

	nodeKH := node
	nodeKH.SSH.HostKeySHA256 = ""
	nodeKH.SSH.KnownHostsPath = khPath
	sess, err = dialer.Dial(context.Background(), nodeKH)
	require.NoError(t, err)
	require.NoError(t, sess.Close())

	emptyKH := filepath.Join(t.TempDir(), "known_hosts_other")
	otherLine := knownhosts.Line([]string{"[198.51.100.1]:22"}, hostPub)
	require.NoError(t, os.WriteFile(emptyKH, []byte(otherLine+"\n"), 0o600))
	nodeKH.SSH.KnownHostsPath = emptyKH
	_, err = dialer.Dial(context.Background(), nodeKH)
	require.Error(t, err)
}

type fakeSession struct {
	mu           sync.Mutex
	files        map[string][]byte
	failReadPath string
	failDoctor   bool
	commands     []string
	stdinWrites  [][]byte
}

func (f *fakeSession) Close() error { return nil }

func (f *fakeSession) Run(_ context.Context, command string, stdin []byte) (ExecResult, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.commands = append(f.commands, command)

	switch {
	case strings.Contains(command, `if [ ! -e "$target" ]; then`):
		var target string
		switch {
		case strings.Contains(command, "'/etc/tsubasax-node/peers.toml'"):
			target = "/etc/tsubasax-node/peers.toml"
		case strings.Contains(command, "'/etc/tsubasax-node/node.json'"):
			target = "/etc/tsubasax-node/node.json"
		}
		if target != "" && target == f.failReadPath {
			return ExecResult{ExitCode: 1, Stderr: []byte("sudo: a password is required")}, errors.New("exit 1")
		}
		if data, ok := f.files[target]; ok {
			return ExecResult{Stdout: bytes.Clone(data)}, nil
		}
		return ExecResult{ExitCode: remoteNotFoundExitCode}, errors.New("exit 44")
	case strings.Contains(command, "mktemp"):
		f.stdinWrites = append(f.stdinWrites, bytes.Clone(stdin))
		f.files["/etc/tsubasax-node/peers.toml"] = bytes.Clone(stdin)
		return ExecResult{}, nil
	case strings.Contains(command, "systemctl") && strings.Contains(command, "restart"):
		return ExecResult{}, nil
	case strings.Contains(command, "systemctl") && strings.Contains(command, "is-active"):
		return ExecResult{Stdout: []byte("active\n")}, nil
	case strings.Contains(command, "'docker' 'restart'"):
		return ExecResult{}, nil
	case strings.Contains(command, "'docker' 'inspect'"):
		return ExecResult{Stdout: []byte("true\n")}, nil
	case strings.Contains(command, "doctor"):
		if f.failDoctor {
			return ExecResult{Stdout: []byte(`{"healthy":false,"checks":[{"name":"systemd_service","ok":false,"detail":"failed"}]}`), ExitCode: 1}, errors.New("exit 1")
		}
		return ExecResult{Stdout: []byte(`{"healthy":true,"checks":[]}`)}, nil
	default:
		return ExecResult{}, nil
	}
}

type fakeDialer struct {
	sess *fakeSession
}

func (d fakeDialer) Dial(_ context.Context, _ model.Node) (RemoteSession, error) {
	return d.sess, nil
}

func TestSyncPeersAtomicRollsBackOnDoctorFailure(t *testing.T) {
	origPeers, err := peers.Render([]peers.Peer{
		{Name: "alice", Password: "old-secret-password", IPs: []string{"10.9.0.2"}},
	})
	require.NoError(t, err)
	newPeers, err := peers.Render([]peers.Peer{
		{Name: "alice", Password: "new-secret-password", IPs: []string{"10.9.0.2"}},
	})
	require.NoError(t, err)

	fs := &fakeSession{
		files:      map[string][]byte{"/etc/tsubasax-node/peers.toml": bytes.Clone(origPeers)},
		failDoctor: true,
	}
	op := NewOperator(fakeDialer{sess: fs})
	op.ReloadVerifyDelay = 0

	node := model.Node{
		ID:         "n1",
		DeployMode: "systemd",
		SSH:        model.SSHConfig{Host: "203.0.113.10"},
	}

	_, hadPrev, err := op.SyncPeersAtomic(context.Background(), node, newPeers, true)
	require.Error(t, err)
	require.True(t, hadPrev)
	require.Contains(t, err.Error(), "rolled back")

	// Remote peers.toml must be restored to original snapshot, and password must never appear in commands.
	require.Equal(t, origPeers, fs.files["/etc/tsubasax-node/peers.toml"])
	for _, cmd := range fs.commands {
		require.NotContains(t, cmd, "new-secret-password")
		require.NotContains(t, cmd, "old-secret-password")
	}
}

func TestSyncPeersAtomicAbortsOnSnapshotReadErrorWithoutOverwriting(t *testing.T) {
	origPeers, err := peers.Render([]peers.Peer{
		{Name: "alice", Password: "old-secret-password", IPs: []string{"10.9.0.2"}},
	})
	require.NoError(t, err)
	newPeers, err := peers.Render([]peers.Peer{
		{Name: "alice", Password: "new-secret-password", IPs: []string{"10.9.0.2"}},
	})
	require.NoError(t, err)

	fs := &fakeSession{
		files:        map[string][]byte{"/etc/tsubasax-node/peers.toml": bytes.Clone(origPeers)},
		failReadPath: "/etc/tsubasax-node/peers.toml",
	}
	op := NewOperator(fakeDialer{sess: fs})
	op.ReloadVerifyDelay = 0

	node := model.Node{
		ID:         "n1",
		DeployMode: "systemd",
		SSH:        model.SSHConfig{Host: "203.0.113.10"},
	}

	_, _, err = op.SyncPeersAtomic(context.Background(), node, newPeers, true)
	require.Error(t, err)
	require.Empty(t, fs.stdinWrites)
	require.Equal(t, origPeers, fs.files["/etc/tsubasax-node/peers.toml"])
}

func TestSyncPeersAtomicDockerModeUsesDockerInspectAndExec(t *testing.T) {
	newPeers, err := peers.Render([]peers.Peer{
		{Name: "alice", Password: "docker-secret-password", IPs: []string{"10.9.0.2"}},
	})
	require.NoError(t, err)

	fs := &fakeSession{
		files: map[string][]byte{},
	}
	op := NewOperator(fakeDialer{sess: fs})
	op.ReloadVerifyDelay = 0

	node := model.Node{
		ID:         "dock-1",
		DeployMode: "docker",
		SSH:        model.SSHConfig{Host: "203.0.113.12", DockerContainer: "tsubasax-node-eu"},
	}

	_, _, err = op.SyncPeersAtomic(context.Background(), node, newPeers, true)
	require.NoError(t, err)
	joined := strings.Join(fs.commands, "\n")
	require.Contains(t, joined, "'docker' 'restart' 'tsubasax-node-eu'")
	require.Contains(t, joined, "'docker' 'inspect' '-f' '{{.State.Running}}' 'tsubasax-node-eu'")
	require.Contains(t, joined, "'docker' 'exec' 'tsubasax-node-eu' '/usr/local/bin/tsubasax-node' 'doctor'")
}
