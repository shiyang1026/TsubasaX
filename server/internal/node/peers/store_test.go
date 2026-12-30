package peers_test

import (
	"fmt"
	"path/filepath"
	"sync"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
)

func TestStoreCRUDAutoAllocationAndRevocation(t *testing.T) {
	dir := t.TempDir()
	store := &peers.Store{
		Path:           filepath.Join(dir, "peers.toml"),
		LockPath:       filepath.Join(dir, "peers.lock"),
		ServerTunCIDR:  "10.9.0.1/24",
		ServerTunCIDR6: "fd09::1/64",
	}

	p1, err := store.Add(peers.AddOptions{Name: "default"})
	require.NoError(t, err)
	assert.Equal(t, []string{"10.9.0.2", "fd09::2"}, p1.IPs)
	assert.GreaterOrEqual(t, len(p1.Password), 40)

	p2, err := store.Add(peers.AddOptions{Name: "laptop"})
	require.NoError(t, err)
	assert.Equal(t, []string{"10.9.0.3", "fd09::3"}, p2.IPs)

	// Duplicate name rejected.
	_, err = store.Add(peers.AddOptions{Name: "laptop"})
	require.ErrorIs(t, err, peers.ErrPeerExists)

	// Overlapping IP with server gateway rejected.
	_, err = store.Add(peers.AddOptions{Name: "bad-gw", IPs: []string{"10.9.0.1"}})
	require.Error(t, err)

	// Overlapping IP with existing peer rejected.
	_, err = store.Add(peers.AddOptions{Name: "bad-dup", IPs: []string{"10.9.0.2"}})
	require.Error(t, err)

	// Revoke & restore.
	require.NoError(t, store.Revoke("laptop", "lost device"))
	got, err := store.Get("laptop")
	require.NoError(t, err)
	assert.True(t, got.Revoked())
	assert.Equal(t, "lost device", got.Refuse)

	require.NoError(t, store.Restore("laptop"))
	got, err = store.Get("laptop")
	require.NoError(t, err)
	assert.False(t, got.Revoked())

	// Rotate password.
	oldPass := got.Password
	rotated, err := store.Rotate("laptop", "")
	require.NoError(t, err)
	assert.NotEqual(t, oldPass, rotated.Password)

	// Remove second peer succeeds; removing last remaining peer is rejected.
	require.NoError(t, store.Remove("laptop"))
	err = store.Remove("default")
	require.ErrorIs(t, err, peers.ErrLastPeerRemove)
}

func TestStoreEnforcesMaxPeersLimit(t *testing.T) {
	dir := t.TempDir()
	store := &peers.Store{
		Path:          filepath.Join(dir, "peers.toml"),
		LockPath:      filepath.Join(dir, "peers.lock"),
		ServerTunCIDR: "10.9.0.1/24",
	}

	for i := range peers.MaxPeers {
		_, err := store.Add(peers.AddOptions{Name: fmt.Sprintf("u-%02d", i)})
		require.NoError(t, err)
	}
	_, err := store.Add(peers.AddOptions{Name: "overflow"})
	require.ErrorIs(t, err, peers.ErrMaxPeers)
}

func TestStoreConcurrentWritesStayConsistent(t *testing.T) {
	dir := t.TempDir()
	store := &peers.Store{
		Path:          filepath.Join(dir, "peers.toml"),
		LockPath:      filepath.Join(dir, "peers.lock"),
		ServerTunCIDR: "10.9.0.1/24",
	}

	const workers = 16
	var wg sync.WaitGroup
	errs := make(chan error, workers)
	for i := range workers {
		wg.Go(func() {
			_, err := store.Add(peers.AddOptions{Name: fmt.Sprintf("peer-%02d", i)})
			if err != nil {
				errs <- err
			}
		})
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		require.NoError(t, err)
	}

	list, err := store.List()
	require.NoError(t, err)
	assert.Len(t, list, workers)
}

func TestParseRejectsMalformedPeersTOML(t *testing.T) {
	cases := []struct {
		name string
		body string
	}{
		{name: "empty", body: "# only comment\n"},
		{name: "key outside section", body: `password = "abc"`},
		{name: "invalid section name with dot", body: "[a.b]\npassword = \"x\"\nips = [\"10.9.0.2\"]\n"},
		{name: "unknown key", body: "[alice]\npassword = \"x\"\nips = [\"10.9.0.2\"]\nfoo = \"bar\"\n"},
		{name: "unmasked cidr", body: "[alice]\npassword = \"x\"\nips = [\"10.9.0.2/24\"]\n"},
		{name: "missing password", body: "[alice]\nips = [\"10.9.0.2\"]\n"},
		{name: "missing ips", body: "[alice]\npassword = \"x\"\n"},
		{name: "duplicate section", body: "[alice]\npassword = \"x\"\nips = [\"10.9.0.2\"]\n[alice]\npassword = \"y\"\nips = [\"10.9.0.3\"]\n"},
		{name: "overlapping cidrs", body: "[a]\npassword = \"x\"\nips = [\"10.9.1.0/24\"]\n[b]\npassword = \"y\"\nips = [\"10.9.1.5\"]\n"},
		{name: "duplicate password across peers", body: "[a]\npassword = \"same-secret\"\nips = [\"10.9.0.2\"]\n[b]\npassword = \"same-secret\"\nips = [\"10.9.0.3\"]\n"},
		{name: "refuse with control newline", body: "[a]\npassword = \"x\"\nips = [\"10.9.0.2\"]\nrefuse = \"bad\\nline\"\n"},
		{name: "unterminated quoted password", body: "[a]\npassword = \"unterminated\nips = [\"10.9.0.2\"]\n"},
		{name: "trailing garbage after quoted scalar", body: "[a]\npassword = \"abc\" extra\nips = [\"10.9.0.2\"]\n"},
		{name: "missing comma between array elements", body: "[a]\npassword = \"x\"\nips = [\"10.9.0.2\" \"fd09::2\"]\n"},
		{name: "empty middle array element", body: "[a]\npassword = \"x\"\nips = [\"10.9.0.2\", , \"fd09::2\"]\n"},
		{name: "leading comma in array", body: "[a]\npassword = \"x\"\nips = [, \"10.9.0.2\"]\n"},
		{name: "double trailing comma in array", body: "[a]\npassword = \"x\"\nips = [\"10.9.0.2\",,]\n"},
		{name: "nested bracket in array", body: "[a]\npassword = \"x\"\nips = [[\"10.9.0.2\"]]\n"},
		{name: "unterminated quoted array element", body: "[a]\npassword = \"x\"\nips = [\"10.9.0.2]\n"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := peers.Parse([]byte(tc.body))
			require.Error(t, err)
		})
	}
}

func TestParseValidPeersTOMLEdgeCases(t *testing.T) {
	body := `
# leading comment
[alice] # section comment
password = "pass#with\"quote\\end" # inline comment
ips = ["10.9.0.2", "fd09::2",] # trailing comma allowed
refuse = "reason #1 \"quoted\" \\done" # comment after escaped backslash

[bob]
password = bare-secret-token
ips = [10.9.0.3, fd09::3]
refuse = "trailing-slash\\" # comment right after escaped backslash
`
	got, err := peers.Parse([]byte(body))
	require.NoError(t, err)
	require.Len(t, got, 2)

	assert.Equal(t, "alice", got[0].Name)
	assert.Equal(t, `pass#with"quote\end`, got[0].Password)
	assert.Equal(t, []string{"10.9.0.2", "fd09::2"}, got[0].IPs)
	assert.Equal(t, `reason #1 "quoted" \done`, got[0].Refuse)

	assert.Equal(t, "bob", got[1].Name)
	assert.Equal(t, "bare-secret-token", got[1].Password)
	assert.Equal(t, []string{"10.9.0.3", "fd09::3"}, got[1].IPs)
	assert.Equal(t, `trailing-slash\`, got[1].Refuse)
}

func FuzzParsePeersTOML(f *testing.F) {
	f.Add([]byte("[default]\npassword = \"secret\"\nips = [\"10.9.0.2\"]\n"))
	f.Add([]byte("[a]\npassword = \"p\"\nips = [\"10.9.0.2\", \"fd09::2\"]\nrefuse = \"lost\"\n"))
	f.Add([]byte("[to-rome]\npassword = \"relay-pw\"\nto = \"rome\"\n"))
	f.Add([]byte("[streams]\npassword = \"stream-pw\"\nips = \"none\"\n"))
	f.Add([]byte("[streams-list]\npassword = \"stream-pw2\"\nips = [\"none\"]\n"))
	f.Add([]byte("broken = ["))
	f.Fuzz(func(t *testing.T, raw []byte) {
		parsed, err := peers.Parse(raw)
		if err != nil {
			return
		}
		rendered, err := peers.Render(parsed)
		if err != nil {
			t.Fatalf("Render failed for parsed peers: %v", err)
		}
		reparsed, err := peers.Parse(rendered)
		if err != nil {
			t.Fatalf("re-parse failed: %v", err)
		}
		if len(reparsed) != len(parsed) {
			t.Fatalf("peer count mismatch after round-trip: %d vs %d", len(reparsed), len(parsed))
		}
	})
}

func TestParseRenderAndStoreMeshRelayAndStreamsOnly(t *testing.T) {
	body := `
[relay-rome]
password = "relay-password-1"
to = "rome"

[stream-scalar]
password = "stream-password-1"
ips = "none"

[stream-list]
password = "stream-password-2"
ips = ["none"]

[normal]
password = "normal-password-1"
ips = ["10.9.0.2"]
`
	parsed, err := peers.Parse([]byte(body))
	require.NoError(t, err)
	require.Len(t, parsed, 4)

	assert.Equal(t, "rome", parsed[0].To)
	assert.Empty(t, parsed[0].IPs)
	assert.False(t, parsed[0].StreamsOnly)

	assert.True(t, parsed[1].StreamsOnly)
	assert.Empty(t, parsed[1].IPs)
	assert.Empty(t, parsed[1].To)

	assert.True(t, parsed[2].StreamsOnly)
	assert.Empty(t, parsed[2].IPs)
	assert.Empty(t, parsed[2].To)

	assert.Equal(t, []string{"10.9.0.2"}, parsed[3].IPs)
	assert.False(t, parsed[3].StreamsOnly)

	rendered, err := peers.Render(parsed)
	require.NoError(t, err)
	renderedStr := string(rendered)
	assert.Contains(t, renderedStr, "[relay-rome]\npassword = \"relay-password-1\"\nto = \"rome\"\n")
	assert.Contains(t, renderedStr, "[stream-scalar]\npassword = \"stream-password-1\"\nips = \"none\"\n")
	assert.Contains(t, renderedStr, "[stream-list]\npassword = \"stream-password-2\"\nips = \"none\"\n")

	reparsed, err := peers.Parse(rendered)
	require.NoError(t, err)
	assert.Equal(t, parsed, reparsed)

	invalidCases := []struct {
		name string
		body string
	}{
		{name: "to and ips together", body: "[a]\npassword = \"x\"\nto = \"rome\"\nips = [\"10.9.0.2\"]\n"},
		{name: "to and ips none together", body: "[a]\npassword = \"x\"\nto = \"rome\"\nips = \"none\"\n"},
		{name: "to invalid mesh node name", body: "[a]\npassword = \"x\"\nto = \"Rome_01\"\n"},
		{name: "to empty string", body: "[a]\npassword = \"x\"\nto = \"\"\n"},
		{name: "none mixed with ip", body: "[a]\npassword = \"x\"\nips = [\"none\", \"10.9.0.2\"]\n"},
		{name: "invalid scalar ips", body: "[a]\npassword = \"x\"\nips = \"not-an-ip\"\n"},
		{name: "empty scalar ips", body: "[a]\npassword = \"x\"\nips = \"\"\n"},
	}
	for _, tc := range invalidCases {
		t.Run(tc.name, func(t *testing.T) {
			_, perr := peers.Parse([]byte(tc.body))
			require.Error(t, perr)
		})
	}

	dir := t.TempDir()
	store := &peers.Store{
		Path:          filepath.Join(dir, "peers.toml"),
		LockPath:      filepath.Join(dir, "peers.lock"),
		ServerTunCIDR: "10.9.0.1/24",
	}

	relayPeer, err := store.Add(peers.AddOptions{Name: "to-rome", To: "rome"})
	require.NoError(t, err)
	assert.Equal(t, "rome", relayPeer.To)
	assert.Empty(t, relayPeer.IPs)
	assert.False(t, relayPeer.StreamsOnly)

	streamPeer, err := store.Add(peers.AddOptions{Name: "stream-a", StreamsOnly: true})
	require.NoError(t, err)
	assert.True(t, streamPeer.StreamsOnly)
	assert.Empty(t, streamPeer.IPs)

	streamByIPs, err := store.Add(peers.AddOptions{Name: "stream-b", IPs: []string{"none"}})
	require.NoError(t, err)
	assert.True(t, streamByIPs.StreamsOnly)
	assert.Empty(t, streamByIPs.IPs)

	normalPeer, err := store.Add(peers.AddOptions{Name: "normal"})
	require.NoError(t, err)
	assert.Equal(t, []string{"10.9.0.2"}, normalPeer.IPs)

	_, err = store.Add(peers.AddOptions{Name: "bad-to-ips", To: "rome", IPs: []string{"10.9.0.9"}})
	require.Error(t, err)
	_, err = store.Add(peers.AddOptions{Name: "bad-to-streams", To: "rome", StreamsOnly: true})
	require.Error(t, err)
	_, err = store.Add(peers.AddOptions{Name: "bad-streams-ips", StreamsOnly: true, IPs: []string{"10.9.0.9"}})
	require.Error(t, err)
	_, err = store.Add(peers.AddOptions{Name: "bad-to-name", To: "Invalid_Name"})
	require.Error(t, err)
}
