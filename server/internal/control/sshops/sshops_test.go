package sshops

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"encoding/pem"
	"errors"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"

	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	nodeconfig "github.com/shiyang1026/TsubasaX/server/internal/node/config"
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
	mu               sync.Mutex
	files            map[string][]byte
	failReadPath     string
	failDoctor       bool
	supportHotReload bool
	failReloadExit1  bool
	supportProbe     bool
	supportUsage     bool
	usageResponse    []byte
	installResponse  []byte
	installStdin     []byte
	commands         []string
	stdinWrites      [][]byte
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
	case strings.Contains(command, "'install'"):
		f.installStdin = bytes.Clone(stdin)
		return ExecResult{Stdout: bytes.Clone(f.installResponse)}, nil
	case strings.Contains(command, "'usage'"):
		if f.supportUsage {
			return ExecResult{Stdout: bytes.Clone(f.usageResponse)}, nil
		}
		return ExecResult{ExitCode: 2, Stderr: []byte(`unknown command "usage"`)}, errors.New("exit 2")
	case strings.Contains(command, "'reload'"):
		if f.failReloadExit1 {
			return ExecResult{ExitCode: 1, Stderr: []byte("reload tsubasax-node.service: failed")}, errors.New("exit 1")
		}
		if f.supportHotReload {
			return ExecResult{Stdout: []byte(`{"method":"control_socket","control_socket":"/run/tsubasax-node/control.sock"}`)}, nil
		}
		return ExecResult{ExitCode: 2, Stderr: []byte(`unknown command "reload"`)}, errors.New("exit 2")
	case strings.Contains(command, "'probe'"):
		if f.supportProbe {
			return ExecResult{Stdout: []byte(`{"status":{"deploy_mode":"systemd","service_state":"active","nft_table_active":true,"public_host":"203.0.113.10","udp_port":15300,"udp_port_end":15315,"hop_range":"off","tls_mode":"self-signed","peer_count":2},"doctor":{"healthy":true,"checks":[{"name":"systemd_service","ok":true,"detail":"active"}]}}`)}, nil
		}
		return ExecResult{ExitCode: 2, Stderr: []byte(`unknown command "probe"`)}, errors.New("exit 2")
	case strings.Contains(command, "'status'"):
		return ExecResult{Stdout: []byte(`{"deploy_mode":"systemd","service_state":"active","nft_table_active":true,"public_host":"203.0.113.10","udp_port":443,"hop_range":"off","tls_mode":"self-signed","peer_count":1}`)}, nil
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

func TestSyncPeersAtomicPrefersControlSocketHotReloadWithoutRestart(t *testing.T) {
	newPeers, err := peers.Render([]peers.Peer{
		{Name: "alice", Password: "hot-reload-secret-password", IPs: []string{"10.9.0.2"}},
	})
	require.NoError(t, err)

	fs := &fakeSession{
		files:            map[string][]byte{},
		supportHotReload: true,
	}
	op := NewOperator(fakeDialer{sess: fs})
	op.ReloadVerifyDelay = 5 * time.Second // Must be skipped when hot reload succeeds.

	node := model.Node{
		ID:         "hot-1",
		DeployMode: "systemd",
		SSH:        model.SSHConfig{Host: "203.0.113.15"},
	}

	start := time.Now()
	_, _, err = op.SyncPeersAtomic(context.Background(), node, newPeers, true)
	require.NoError(t, err)
	require.Less(t, time.Since(start), 2*time.Second)

	joined := strings.Join(fs.commands, "\n")
	require.Contains(t, joined, "'/usr/local/bin/tsubasax-node' 'reload'")
	require.NotContains(t, joined, "'systemctl' 'restart'")
	require.NotContains(t, joined, "'systemctl' 'is-active'")
	require.Contains(t, joined, "'/usr/local/bin/tsubasax-node' 'doctor'")
}

func TestProbeNodeUsesSingleProbeCommandAndFallsBackForLegacyNodes(t *testing.T) {
	node := model.Node{
		ID:         "probe-1",
		DeployMode: "systemd",
		SSH:        model.SSHConfig{Host: "203.0.113.16"},
	}

	// Modern node: single `probe --json` roundtrip.
	modernFS := &fakeSession{supportProbe: true}
	modernOp := NewOperator(fakeDialer{sess: modernFS})
	res, err := modernOp.ProbeNode(context.Background(), node)
	require.NoError(t, err)
	require.NotNil(t, res.Status)
	require.NotNil(t, res.Doctor)
	require.Equal(t, 2, res.Status.PeerCount)
	require.Equal(t, uint16(15315), res.Status.UDPPortEnd)
	require.True(t, res.Doctor.Healthy)
	require.Len(t, modernFS.commands, 1)

	// Legacy node without `probe`: transparently falls back to `status` + `doctor`.
	legacyFS := &fakeSession{supportProbe: false}
	legacyOp := NewOperator(fakeDialer{sess: legacyFS})
	res, err = legacyOp.ProbeNode(context.Background(), node)
	require.NoError(t, err)
	require.NotNil(t, res.Status)
	require.NotNil(t, res.Doctor)
	require.Equal(t, 1, res.Status.PeerCount)
	require.True(t, res.Doctor.Healthy)
	require.Len(t, legacyFS.commands, 3) // probe (unsupported) -> status -> doctor
}

func TestSyncPeersAtomicSystemdReloadFailureDoesNotDoubleRestartAndDockerHotReload(t *testing.T) {
	newPeers, err := peers.Render([]peers.Peer{
		{Name: "alice", Password: "secret-password-1234", IPs: []string{"10.9.0.2"}},
	})
	require.NoError(t, err)

	// Systemd node where `tsubasax-node reload` fails with exit 1 must not trigger a second systemctl restart.
	failFS := &fakeSession{
		files:           map[string][]byte{},
		failReloadExit1: true,
	}
	op := NewOperator(fakeDialer{sess: failFS})
	op.ReloadVerifyDelay = 0
	_, _, err = op.SyncPeersAtomic(context.Background(), model.Node{
		ID:         "sys-fail",
		DeployMode: "systemd",
		SSH:        model.SSHConfig{Host: "203.0.113.17"},
	}, newPeers, true)
	require.Error(t, err)
	require.NotContains(t, strings.Join(failFS.commands, "\n"), "'systemctl' 'restart'")

	// Docker node supporting `reload --json` hot-reloads via docker exec without `docker restart`.
	dockFS := &fakeSession{
		files:            map[string][]byte{},
		supportHotReload: true,
	}
	dockOp := NewOperator(fakeDialer{sess: dockFS})
	dockOp.ReloadVerifyDelay = 5 * time.Second
	_, _, err = dockOp.SyncPeersAtomic(context.Background(), model.Node{
		ID:         "dock-hot",
		DeployMode: "docker",
		SSH:        model.SSHConfig{Host: "203.0.113.18", DockerContainer: "tsubasax-node-jp"},
	}, newPeers, true)
	require.NoError(t, err)
	joined := strings.Join(dockFS.commands, "\n")
	require.Contains(t, joined, "'docker' 'exec' 'tsubasax-node-jp' '/usr/local/bin/tsubasax-node' 'reload'")
	require.NotContains(t, joined, "'docker' 'restart'")
}

func TestEnsureNodeInstalledPushesV312FieldsChecksAntiDowngradeAndReconcilesDrift(t *testing.T) {
	node := model.Node{
		ID:             "jp-adv",
		Name:           "JP-Adv",
		PublicHost:     "203.0.113.40",
		UDPPort:        443,
		TCPPort:        0,
		TLSMode:        nodeconfig.TLSModeNone,
		Obfs:           false,
		Transport:      "faketcp-auto",
		Look:           "quic",
		LookSite:       "www.cloudflare.com:443",
		CarryListen:    ":16000-16002",
		CarryPassword:  "carry-super-secret",
		ClientToClient: true,
		NoTailRepair:   true,
		Also:           []string{"2001:db8::1"},
		SSH:            model.SSHConfig{Host: "203.0.113.40"},
	}

	appliedCfg := nodeconfig.DefaultNodeConfig()
	appliedCfg.NodeName = node.Name
	appliedCfg.PublicHost = node.PublicHost
	appliedCfg.UDPPort = 443
	appliedCfg.TCPPort = 0
	appliedCfg.TLSMode = nodeconfig.TLSModeNone
	appliedCfg.Obfs = false
	appliedCfg.WireTransport = nodeconfig.WireTransportAuto
	appliedCfg.Look = nodeconfig.LookQUIC
	appliedCfg.LookSite = node.LookSite
	appliedCfg.CarryListen = node.CarryListen
	appliedCfg.CarryPassword = node.CarryPassword
	appliedCfg.ClientToClient = true
	appliedCfg.NoTailRepair = true
	appliedCfg.Also = []string{"2001:db8::1"}

	installOut, err := json.Marshal(map[string]any{"config": appliedCfg})
	require.NoError(t, err)

	t.Run("fresh install passes all v312 flags and streams carry_password via stdin only", func(t *testing.T) {
		fs := &fakeSession{
			files:           map[string][]byte{},
			installResponse: installOut,
		}
		op := NewOperator(fakeDialer{sess: fs})
		cfg, installed, err := op.EnsureNodeInstalled(context.Background(), node)
		require.NoError(t, err)
		require.True(t, installed)
		require.Equal(t, nodeconfig.WireTransportAuto, cfg.WireTransport)

		joined := strings.Join(fs.commands, "\n")
		require.Contains(t, joined, "'--transport' 'auto'")
		require.Contains(t, joined, "'--look' 'quic'")
		require.Contains(t, joined, "'--look-site' 'www.cloudflare.com:443'")
		require.Contains(t, joined, "'--carry-listen' ':16000-16002'")
		require.Contains(t, joined, "'--carry-password-stdin'")
		require.Contains(t, joined, "'--client-to-client=true'")
		require.Contains(t, joined, "'--tail-repair=false'")
		require.Contains(t, joined, "'--also' '2001:db8::1'")
		require.NotContains(t, joined, "'--preserve-peers'")
		require.NotContains(t, joined, "carry-super-secret", "carry_password must never appear in remote command argv")
		require.Equal(t, "carry-super-secret\n", string(fs.installStdin))
	})

	t.Run("matching remote node.json is a no-op", func(t *testing.T) {
		nodeJSON, err := json.Marshal(appliedCfg)
		require.NoError(t, err)
		fs := &fakeSession{
			files: map[string][]byte{"/etc/tsubasax-node/node.json": nodeJSON},
		}
		op := NewOperator(fakeDialer{sess: fs})
		_, installed, err := op.EnsureNodeInstalled(context.Background(), node)
		require.NoError(t, err)
		require.False(t, installed)
		require.NotContains(t, strings.Join(fs.commands, "\n"), "'install'")
	})

	t.Run("drifted remote node.json triggers reinstall with --preserve-peers", func(t *testing.T) {
		drifted := appliedCfg
		drifted.WireTransport = nodeconfig.WireTransportUDP
		drifted.LookSite = ""
		nodeJSON, err := json.Marshal(drifted)
		require.NoError(t, err)
		fs := &fakeSession{
			files:           map[string][]byte{"/etc/tsubasax-node/node.json": nodeJSON},
			installResponse: installOut,
		}
		op := NewOperator(fakeDialer{sess: fs})
		_, installed, err := op.EnsureNodeInstalled(context.Background(), node)
		require.NoError(t, err)
		require.True(t, installed)
		require.Contains(t, strings.Join(fs.commands, "\n"), "'--preserve-peers'")
	})

	t.Run("anti-downgrade guard fails when remote install drops requested fields", func(t *testing.T) {
		downgraded := appliedCfg
		downgraded.WireTransport = nodeconfig.WireTransportUDP
		downgraded.Look = ""
		badOut, err := json.Marshal(map[string]any{"config": downgraded})
		require.NoError(t, err)
		fs := &fakeSession{
			files:           map[string][]byte{},
			installResponse: badOut,
		}
		op := NewOperator(fakeDialer{sess: fs})
		_, _, err = op.EnsureNodeInstalled(context.Background(), node)
		require.Error(t, err)
		require.Contains(t, err.Error(), "anti-downgrade")
		require.Contains(t, err.Error(), "transport")
		require.Contains(t, err.Error(), "look")
	})

	t.Run("NodeConfigDiff detects cleared sni, tls_mode, tun_cidr, and tun_cidr6 drift", func(t *testing.T) {
		cleared := appliedCfg
		cleared.SNI = "stale.example.com"
		cleared.TLSMode = nodeconfig.TLSModeSelfSigned
		cleared.TunCIDR = "10.99.0.1/24"
		cleared.TunCIDR6 = "fd09::1/64"

		diff := NodeConfigDiff(node, cleared)
		joined := strings.Join(diff, ",")
		require.Contains(t, joined, "sni(")
		require.Contains(t, joined, "tls_mode(")
		require.Contains(t, joined, "tun_cidr(")
		require.Contains(t, joined, "tun_cidr6(")
	})
}

func TestFetchUserUsageOverSSHAndLegacyFallback(t *testing.T) {
	node := model.Node{
		ID:         "n-usage",
		DeployMode: "systemd",
		SSH:        model.SSHConfig{Host: "203.0.113.55"},
	}

	fs := &fakeSession{
		supportUsage:  true,
		usageResponse: []byte(`[{"name":"alice","sessions":1,"flows":3,"bytes_from_client":2048,"bytes_to_client":8192,"since":"2026-12-26T05:00:00Z"}]`),
	}
	op := NewOperator(fakeDialer{sess: fs})
	got, err := op.FetchUserUsage(context.Background(), node)
	require.NoError(t, err)
	require.Len(t, got, 1)
	require.Equal(t, "alice", got[0].Name)
	require.Equal(t, uint64(2048), got[0].BytesFromClient)
	require.Equal(t, uint64(8192), got[0].BytesToClient)

	legacyOp := NewOperator(fakeDialer{sess: &fakeSession{supportUsage: false}})
	_, err = legacyOp.FetchUserUsage(context.Background(), node)
	require.ErrorIs(t, err, ErrUsageUnsupported)
}

func TestNodeConfigDiffDetectsLegacyTLSDefaultObfsPrefixDrift(t *testing.T) {
	node := model.Node{
		ID:         "n-obfs",
		Name:       "Obfs-Auto",
		Enabled:    true,
		PublicHost: "203.0.113.60",
		UDPPort:    443,
		TCPPort:    0,
		TLSMode:    nodeconfig.TLSModeNone,
		Obfs:       true,
		ObfsPrefix: "",
	}
	remote := nodeconfig.DefaultNodeConfig()
	remote.PublicHost = node.PublicHost
	remote.UDPPort = 443
	remote.TCPPort = 0
	remote.TLSMode = nodeconfig.TLSModeNone
	remote.Obfs = true
	remote.ObfsPrefix = "tls"

	diff := NodeConfigDiff(node, remote)
	require.Contains(t, diff, `obfs_prefix(want="",got="tls")`)

	remote.ObfsPrefix = ""
	require.Empty(t, NodeConfigDiff(node, remote))
}
