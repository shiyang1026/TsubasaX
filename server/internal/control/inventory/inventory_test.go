package inventory

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	"github.com/shiyang1026/TsubasaX/server/internal/control/sshops"
)

type fakeRemoteSession struct {
	nodeID     string
	peersData  map[string][]byte
	failNodeID string
	restores   map[string]int
}

type fakeDialer struct {
	peersData  map[string][]byte
	failNodeID string
	restores   map[string]int
}

func (d *fakeDialer) Dial(_ context.Context, node model.Node) (sshops.RemoteSession, error) {
	return &fakeRemoteSession{
		nodeID:     node.ID,
		peersData:  d.peersData,
		failNodeID: d.failNodeID,
		restores:   d.restores,
	}, nil
}

var sharedTestMu sync.Mutex

func (s *fakeRemoteSession) Close() error { return nil }

func (s *fakeRemoteSession) Run(_ context.Context, command string, stdin []byte) (sshops.ExecResult, error) {
	sharedTestMu.Lock()
	defer sharedTestMu.Unlock()

	switch {
	case strings.Contains(command, `if [ ! -e "$target" ]; then`):
		if strings.Contains(command, "'/etc/tsubasax-node/peers.toml'") {
			if data, ok := s.peersData[s.nodeID]; ok {
				return sshops.ExecResult{Stdout: bytes.Clone(data)}, nil
			}
		}
		return sshops.ExecResult{ExitCode: 44}, errors.New("exit 44")
	case strings.Contains(command, "mktemp"):
		s.peersData[s.nodeID] = bytes.Clone(stdin)
		return sshops.ExecResult{}, nil
	case strings.Contains(command, "systemctl") && strings.Contains(command, "restart"):
		return sshops.ExecResult{}, nil
	case strings.Contains(command, "systemctl") && strings.Contains(command, "is-active"):
		if s.nodeID == s.failNodeID {
			return sshops.ExecResult{Stdout: []byte("failed\n"), ExitCode: 3}, errors.New("failed")
		}
		return sshops.ExecResult{Stdout: []byte("active\n")}, nil
	case strings.Contains(command, "doctor"):
		return sshops.ExecResult{Stdout: []byte(`{"healthy":true,"checks":[]}`)}, nil
	default:
		return sshops.ExecResult{}, nil
	}
}

func TestInventoryApplyRotateRollbackAndSubRender(t *testing.T) {
	t.Setenv("TEST_ALICE_PW", "env-alice-secret-password")

	dir := t.TempDir()
	invPath := filepath.Join(dir, "nodes.yaml")
	yamlBody := `version: 1
defaults:
  ssh_user: root
  concurrency: 2
  rollback_on_failure: true
nodes:
  - id: jp-1
    name: Japan-1
    tags: [asia]
    public_host: jp1.example.com
    udp_port: 443
    tcp_port: 443
    tls_mode: acme
    sni: jp1.example.com
    ssh:
      host: 203.0.113.10
  - id: jp-2
    name: Japan-2
    tags: [asia]
    public_host: jp2.example.com
    udp_port: 443
    tcp_port: 443
    tls_mode: acme
    sni: jp2.example.com
    ssh:
      host: 203.0.113.11
users:
  - name: alice
    password_env: TEST_ALICE_PW
    node_tags: [asia]
`
	require.NoError(t, os.WriteFile(invPath, []byte(yamlBody), 0o600))

	inv, err := Load(invPath, "")
	require.NoError(t, err)
	require.Len(t, inv.Nodes, 2)
	require.Len(t, inv.Users, 1)
	require.Equal(t, "env-alice-secret-password", inv.Users[0].Password)

	fd := &fakeDialer{
		peersData: make(map[string][]byte),
		restores:  make(map[string]int),
	}
	op := sshops.NewOperator(fd)
	op.ReloadVerifyDelay = 0
	runner := NewRunner(op, nil)

	// 1. Initial apply succeeds on both nodes.
	rec, err := runner.Apply(context.Background(), inv, ApplyOptions{})
	require.NoError(t, err)
	require.Equal(t, model.SyncSucceeded, rec.Status)
	require.Contains(t, string(fd.peersData["jp-1"]), "env-alice-secret-password")
	require.Contains(t, string(fd.peersData["jp-2"]), "env-alice-secret-password")

	// 2. Rotate fails on jp-2 -> jp-1 must roll back AND local state must NOT commit new password.
	fd.failNodeID = "jp-2"
	rec, err = runner.Rotate(context.Background(), inv, RotateOptions{
		UserName:    "alice",
		NewPassword: "rotated-new-password-xyz",
	})
	require.Error(t, err)
	require.Equal(t, model.SyncRolledBack, rec.Status)
	require.Contains(t, string(fd.peersData["jp-1"]), "env-alice-secret-password")
	require.NotContains(t, string(fd.peersData["jp-1"]), "rotated-new-password-xyz")
	require.Equal(t, "env-alice-secret-password", inv.Users[0].Password)

	// 3. Recover jp-2 -> rotate succeeds and persists sidecar state so reload uses rotated password.
	fd.failNodeID = ""
	rec, err = runner.Rotate(context.Background(), inv, RotateOptions{
		UserName:    "alice",
		NewPassword: "rotated-new-password-xyz",
	})
	require.NoError(t, err)
	require.Equal(t, model.SyncSucceeded, rec.Status)

	reloaded, err := Load(invPath, "")
	require.NoError(t, err)
	require.Equal(t, "rotated-new-password-xyz", reloaded.Users[0].Password)

	rendered, err := runner.RenderSubscription(reloaded, "alice", "", false)
	require.NoError(t, err)
	require.Len(t, rendered.Links, 2)
	require.Contains(t, string(rendered.Body), "tsubasa://rotated-new-password-xyz@jp1.example.com:443")
}
