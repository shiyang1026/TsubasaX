package syncer

import (
	"bytes"
	"context"
	"errors"
	"sync"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	"github.com/shiyang1026/TsubasaX/server/internal/control/sshops"
	nodeconfig "github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
)

type mockOperator struct {
	mu           sync.Mutex
	nodePeers    map[string][]byte
	failSyncNode string
	restored     map[string]int
}

func (m *mockOperator) FetchSnapshot(_ context.Context, node model.Node) (sshops.NodeSnapshot, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	raw, ok := m.nodePeers[node.ID]
	if !ok {
		return sshops.NodeSnapshot{}, nil
	}
	parsed, _ := peers.Parse(raw)
	return sshops.NodeSnapshot{
		HasPeers: true,
		PeersRaw: bytes.Clone(raw),
		Peers:    parsed,
	}, nil
}

func (m *mockOperator) SyncPeersAtomic(_ context.Context, node model.Node, desiredPeers []byte, _ bool) ([]byte, bool, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	prev, had := m.nodePeers[node.ID]
	if node.ID == m.failSyncNode {
		return bytes.Clone(prev), had, errors.New("simulated node reload failure")
	}
	m.nodePeers[node.ID] = bytes.Clone(desiredPeers)
	return bytes.Clone(prev), had, nil
}

func (m *mockOperator) RestorePeers(_ context.Context, node model.Node, snapshot []byte, existed bool, _ bool) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if existed {
		m.nodePeers[node.ID] = bytes.Clone(snapshot)
	} else {
		delete(m.nodePeers, node.ID)
	}
	m.restored[node.ID]++
	return nil
}

func (m *mockOperator) EnsureNodeInstalled(_ context.Context, node model.Node) (nodeconfig.NodeConfig, bool, error) {
	cfg := nodeconfig.DefaultNodeConfig()
	cfg.TunCIDR = node.EffectiveTunCIDR()
	return cfg, false, nil
}

func TestSyncFleetRollsBackSucceededNodesOnPartialFailure(t *testing.T) {
	origPeers, err := peers.Render([]peers.Peer{
		{Name: "alice", Password: "old-password", IPs: []string{"10.9.0.2"}},
	})
	require.NoError(t, err)

	op := &mockOperator{
		nodePeers: map[string][]byte{
			"node-a": bytes.Clone(origPeers),
			"node-b": bytes.Clone(origPeers),
			"node-c": bytes.Clone(origPeers),
		},
		failSyncNode: "node-b",
		restored:     make(map[string]int),
	}

	nodes := []model.Node{
		{ID: "node-a", Name: "A", Enabled: true, PublicHost: "a.example.com", UDPPort: 443, TunCIDR: "10.9.0.1/24", SSH: model.SSHConfig{Host: "198.51.100.1"}},
		{ID: "node-b", Name: "B", Enabled: true, PublicHost: "b.example.com", UDPPort: 443, TunCIDR: "10.9.0.1/24", SSH: model.SSHConfig{Host: "198.51.100.2"}},
		{ID: "node-c", Name: "C", Enabled: true, PublicHost: "c.example.com", UDPPort: 443, TunCIDR: "10.9.0.1/24", SSH: model.SSHConfig{Host: "198.51.100.3"}},
	}
	users := []model.User{
		{Name: "alice", Password: "new-rotated-password", Enabled: true},
	}

	syn := New(op, nil)
	rec, err := syn.SyncFleet(context.Background(), nodes, users, SyncOptions{
		Action:            "rotate",
		Concurrency:       2,
		RollbackOnFailure: true,
	})
	require.Error(t, err)
	require.Equal(t, model.SyncRolledBack, rec.Status)

	// node-a and node-c succeeded first, then must be rolled back to origPeers.
	require.Equal(t, 1, op.restored["node-a"])
	require.Equal(t, 0, op.restored["node-b"])
	require.Equal(t, 1, op.restored["node-c"])
	require.Equal(t, origPeers, op.nodePeers["node-a"])
	require.Equal(t, origPeers, op.nodePeers["node-b"])
	require.Equal(t, origPeers, op.nodePeers["node-c"])
}

func TestBuildNodePeersPreservesExistingIPsAndEnforcesRefuse(t *testing.T) {
	node := model.Node{
		ID:      "n1",
		Name:    "Node-1",
		Tags:    []string{"asia"},
		Enabled: true,
		TunCIDR: "10.9.0.1/24",
	}
	existing := []peers.Peer{
		{Name: "alice", Password: "old", IPs: []string{"10.9.0.15"}},
	}
	users := []model.User{
		{Name: "alice", Password: "pw-alice", Enabled: true},
		{Name: "bob", Password: "pw-bob", Enabled: false, RefuseReason: "suspended"},
		{Name: "eu-only", Password: "pw-eu", Enabled: true, NodeTags: []string{"eu"}},
	}

	list, raw, hash, err := BuildNodePeers(node, users, existing, "10.9.0.1/24", "")
	require.NoError(t, err)
	require.NotEmpty(t, hash)
	require.Len(t, list, 2)
	require.Equal(t, "alice", list[0].Name)
	require.Equal(t, []string{"10.9.0.15"}, list[0].IPs)
	require.Empty(t, list[0].Refuse)
	require.Equal(t, "bob", list[1].Name)
	require.Equal(t, "suspended", list[1].Refuse)

	parsed, err := peers.Parse(raw)
	require.NoError(t, err)
	require.Equal(t, list, parsed)
}

func TestBuildNodePeersNewUserDoesNotStealExistingUserIP(t *testing.T) {
	node := model.Node{
		ID:      "n1",
		Name:    "Node-1",
		Enabled: true,
		TunCIDR: "10.9.0.1/24",
	}
	// Existing user "charlie" already owns 10.9.0.2; adding lexicographically earlier "alice" must NOT steal 10.9.0.2.
	existing := []peers.Peer{
		{Name: "charlie", Password: "pw-charlie", IPs: []string{"10.9.0.2"}},
	}
	users := []model.User{
		{Name: "alice", Password: "pw-alice", Enabled: true},
		{Name: "charlie", Password: "pw-charlie", Enabled: true},
	}

	list, _, _, err := BuildNodePeers(node, users, existing, "10.9.0.1/24", "")
	require.NoError(t, err)
	require.Len(t, list, 2)
	require.Equal(t, "alice", list[0].Name)
	require.Equal(t, []string{"10.9.0.3"}, list[0].IPs)
	require.Equal(t, "charlie", list[1].Name)
	require.Equal(t, []string{"10.9.0.2"}, list[1].IPs)
}

func TestSyncFleetWithCommitRollsBackAllNodesWhenCommitFails(t *testing.T) {
	origPeers, err := peers.Render([]peers.Peer{
		{Name: "alice", Password: "old-password", IPs: []string{"10.9.0.2"}},
	})
	require.NoError(t, err)

	op := &mockOperator{
		nodePeers: map[string][]byte{
			"node-a": bytes.Clone(origPeers),
			"node-b": bytes.Clone(origPeers),
		},
		restored: make(map[string]int),
	}
	nodes := []model.Node{
		{ID: "node-a", Name: "A", Enabled: true, PublicHost: "a.example.com", UDPPort: 443, TunCIDR: "10.9.0.1/24", SSH: model.SSHConfig{Host: "198.51.100.1"}},
		{ID: "node-b", Name: "B", Enabled: true, PublicHost: "b.example.com", UDPPort: 443, TunCIDR: "10.9.0.1/24", SSH: model.SSHConfig{Host: "198.51.100.2"}},
	}
	users := []model.User{
		{Name: "alice", Password: "new-password", Enabled: true},
	}

	syn := New(op, nil)
	rec, err := syn.SyncFleetWithCommit(context.Background(), nodes, users, SyncOptions{
		Action:            "rotate",
		RollbackOnFailure: true,
	}, func(_ model.SyncRecord) error {
		return model.ErrConflict
	})
	require.ErrorIs(t, err, model.ErrConflict)
	require.Equal(t, model.SyncRolledBack, rec.Status)
	require.Equal(t, 1, op.restored["node-a"])
	require.Equal(t, 1, op.restored["node-b"])
	require.Equal(t, origPeers, op.nodePeers["node-a"])
	require.Equal(t, origPeers, op.nodePeers["node-b"])
}

func TestBuildNodePeersRejectsCarryPasswordCollision(t *testing.T) {
	node := model.Node{
		ID:            "n1",
		Name:          "Node-1",
		Enabled:       true,
		TunCIDR:       "10.9.0.1/24",
		CarryListen:   ":16000",
		CarryPassword: "shared-secret",
	}
	users := []model.User{
		{Name: "alice", Password: "shared-secret", Enabled: true},
	}
	_, _, _, err := BuildNodePeers(node, users, nil, "10.9.0.1/24", "")
	require.ErrorIs(t, err, model.ErrConflict)
}

func TestBuildNodePeersMeshRelayAndStreamsOnlySkipTUNIP(t *testing.T) {
	node := model.Node{
		ID:      "entry-1",
		Name:    "Entry-1",
		Enabled: true,
		TunCIDR: "10.9.0.1/24",
	}
	users := []model.User{
		{Name: "alice-relay", Password: "pw-relay", To: "rome", Enabled: true},
		{Name: "bob-streams", Password: "pw-streams", StreamsOnly: true, Enabled: true},
		{Name: "charlie-local", Password: "pw-local", Enabled: true},
	}

	list, raw, hash, err := BuildNodePeers(node, users, nil, "10.9.0.1/24", "")
	require.NoError(t, err)
	require.NotEmpty(t, hash)
	require.Len(t, list, 3)

	require.Equal(t, "alice-relay", list[0].Name)
	require.Equal(t, "rome", list[0].To)
	require.Empty(t, list[0].IPs)
	require.False(t, list[0].StreamsOnly)

	require.Equal(t, "bob-streams", list[1].Name)
	require.True(t, list[1].StreamsOnly)
	require.Empty(t, list[1].IPs)
	require.Empty(t, list[1].To)

	require.Equal(t, "charlie-local", list[2].Name)
	require.Equal(t, []string{"10.9.0.2"}, list[2].IPs)

	rawStr := string(raw)
	require.Contains(t, rawStr, "to = \"rome\"\n")
	require.Contains(t, rawStr, "ips = \"none\"\n")

	parsed, err := peers.Parse(raw)
	require.NoError(t, err)
	require.Equal(t, list, parsed)
}
