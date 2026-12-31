package tsubasa

import (
	"context"
	"errors"
	"net/netip"
	"sync"
	"testing"
	"time"

	"github.com/AFK-in-RL/tsubasa/mesh"
	"github.com/AFK-in-RL/tsubasa/relay"
	"github.com/miekg/dns"
	"github.com/sagernet/sing-box/adapter"
	C "github.com/sagernet/sing-box/constant"
	boxlog "github.com/sagernet/sing-box/log"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/profile"
)

type stubDNSTransport struct {
	tag   string
	kind  string
	store adapter.FakeIPStore
}

func (s *stubDNSTransport) Start(adapter.StartStage, *adapter.Scope) error { return nil }
func (s *stubDNSTransport) Close() error                                   { return nil }
func (s *stubDNSTransport) Type() string                                   { return s.kind }
func (s *stubDNSTransport) Tag() string                                    { return s.tag }
func (s *stubDNSTransport) Dependencies() []string                         { return nil }
func (s *stubDNSTransport) Reset()                                         {}
func (s *stubDNSTransport) Store() adapter.FakeIPStore                     { return s.store }
func (s *stubDNSTransport) Exchange(context.Context, *dns.Msg) (*dns.Msg, error) {
	return nil, errors.New("unused")
}
func (s *stubDNSTransport) ExchangeAsync(context.Context, *dns.Msg, func(*dns.Msg, error)) {}

type stubFakeIPStore struct {
	blocked map[netip.Addr]bool
}

func (s *stubFakeIPStore) Start() error                            { return nil }
func (s *stubFakeIPStore) Close() error                            { return nil }
func (s *stubFakeIPStore) Contains(addr netip.Addr) bool           { return s.blocked[addr.Unmap()] }
func (s *stubFakeIPStore) Create(string, bool) (netip.Addr, error) { return netip.Addr{}, nil }
func (s *stubFakeIPStore) Lookup(netip.Addr) (string, bool)        { return "", false }
func (s *stubFakeIPStore) Reset() error                            { return nil }

type stubDNSTransportManager struct {
	transports []adapter.DNSTransport
	byTag      map[string]adapter.DNSTransport
	fakeIP     adapter.FakeIPTransport
}

func newStubDNSTransportManager(fakeIP adapter.FakeIPTransport, transports ...adapter.DNSTransport) *stubDNSTransportManager {
	byTag := make(map[string]adapter.DNSTransport, len(transports))
	for _, tr := range transports {
		byTag[tr.Tag()] = tr
	}
	return &stubDNSTransportManager{
		transports: transports,
		byTag:      byTag,
		fakeIP:     fakeIP,
	}
}

func (m *stubDNSTransportManager) Start(adapter.StartStage, *adapter.Scope) error { return nil }
func (m *stubDNSTransportManager) Close() error                                   { return nil }
func (m *stubDNSTransportManager) Transports() []adapter.DNSTransport {
	return m.transports
}
func (m *stubDNSTransportManager) Transport(tag string) (adapter.DNSTransport, bool) {
	tr, ok := m.byTag[tag]
	return tr, ok
}
func (m *stubDNSTransportManager) Default() adapter.DNSTransport {
	if len(m.transports) == 0 {
		return nil
	}
	return m.transports[0]
}
func (m *stubDNSTransportManager) FakeIP() adapter.FakeIPTransport { return m.fakeIP }
func (m *stubDNSTransportManager) Create(context.Context, boxlog.ContextLogger, string, string, any) error {
	return nil
}

type stubDNSRouter struct {
	mu      sync.Mutex
	calls   []string
	options []adapter.DNSQueryOptions
	lookup  func(ctx context.Context, domain string, options adapter.DNSQueryOptions) ([]netip.Addr, error)
}

func (r *stubDNSRouter) Start(adapter.StartStage, *adapter.Scope) error { return nil }
func (r *stubDNSRouter) Close() error                                   { return nil }
func (r *stubDNSRouter) Exchange(context.Context, *dns.Msg, adapter.DNSQueryOptions) (*dns.Msg, error) {
	return nil, errors.New("unused")
}
func (r *stubDNSRouter) ExchangeAsync(context.Context, *dns.Msg, adapter.DNSQueryOptions, func(*dns.Msg, error)) {
}
func (r *stubDNSRouter) Lookup(ctx context.Context, domain string, options adapter.DNSQueryOptions) ([]netip.Addr, error) {
	r.mu.Lock()
	tag := ""
	if options.Transport != nil {
		tag = options.Transport.Tag()
	}
	r.calls = append(r.calls, tag)
	r.options = append(r.options, options)
	r.mu.Unlock()
	return r.lookup(ctx, domain, options)
}
func (r *stubDNSRouter) ClearCache()                                    {}
func (r *stubDNSRouter) LookupReverseMapping(netip.Addr) (string, bool) { return "", false }
func (r *stubDNSRouter) LookupECHPublicName(string) string              { return "" }
func (r *stubDNSRouter) ResetNetwork()                                  {}

func TestResolveFinderHostPriorityFilteringAndFallbacks(t *testing.T) {
	customFakeIP := netip.MustParseAddr("100.64.0.9")
	fakeTr := &stubDNSTransport{
		tag:   profile.DNSServerFakeIP,
		kind:  C.DNSTypeFakeIP,
		store: &stubFakeIPStore{blocked: map[netip.Addr]bool{customFakeIP: true}},
	}
	localTr := &stubDNSTransport{tag: profile.DNSServerLocal, kind: C.DNSTypeLocal}
	meshTr := &stubDNSTransport{tag: "dns-mesh", kind: MeshDNSType}
	directTr := &stubDNSTransport{tag: profile.DNSServerDirect, kind: C.DNSTypeUDP}
	remoteTr := &stubDNSTransport{tag: profile.DNSServerRemote, kind: C.DNSTypeHTTPS}
	extraTr := &stubDNSTransport{tag: "dns-bootstrap", kind: C.DNSTypeUDP}

	t.Run("prefers dns-remote over dns-direct, excludes fakeip/local/mesh, and filters fakeip/unusable/duplicates", func(t *testing.T) {
		router := &stubDNSRouter{
			lookup: func(_ context.Context, _ string, opts adapter.DNSQueryOptions) ([]netip.Addr, error) {
				switch opts.Transport.Tag() {
				case profile.DNSServerRemote:
					return []netip.Addr{
						netip.MustParseAddr("198.18.0.2"),
						netip.MustParseAddr("fc00::5"),
						customFakeIP,
						netip.MustParseAddr("0.0.0.0"),
						netip.MustParseAddr("fe80::1"),
						netip.MustParseAddr("224.0.0.251"),
						netip.MustParseAddr("67.215.246.10"),
						netip.MustParseAddr("::ffff:67.215.246.10"),
						netip.MustParseAddr("2001:db8::10"),
					}, nil
				default:
					return nil, errors.New("should not be reached")
				}
			},
		}
		ep := &MeshEndpoint{
			dnsRouter:     router,
			dnsTransports: newStubDNSTransportManager(fakeTr, fakeTr, localTr, meshTr, directTr, extraTr, remoteTr),
		}

		candidates := ep.finderDNSTransports()
		gotTags := make([]string, 0, len(candidates))
		for _, c := range candidates {
			gotTags = append(gotTags, c.Tag())
		}
		assert.Equal(t, []string{profile.DNSServerRemote, profile.DNSServerDirect, "dns-bootstrap"}, gotTags)

		addrs, err := ep.resolveFinderHost(t.Context(), "router.bittorrent.com")
		require.NoError(t, err)
		assert.Equal(t, []netip.Addr{
			netip.MustParseAddr("67.215.246.10"),
			netip.MustParseAddr("2001:db8::10"),
		}, addrs)
		require.Len(t, router.calls, 1)
		assert.Equal(t, profile.DNSServerRemote, router.calls[0])
		assert.True(t, router.options[0].DisableReverseMapping)
	})

	t.Run("bounds remote timeout so stalled proxy leaves budget for dns-direct fallback", func(t *testing.T) {
		router := &stubDNSRouter{
			lookup: func(ctx context.Context, _ string, opts adapter.DNSQueryOptions) ([]netip.Addr, error) {
				switch opts.Transport.Tag() {
				case profile.DNSServerRemote:
					<-ctx.Done()
					return nil, ctx.Err()
				case profile.DNSServerDirect:
					return []netip.Addr{netip.MustParseAddr("87.98.162.88")}, nil
				default:
					return nil, errors.New("unexpected transport")
				}
			},
		}
		ep := &MeshEndpoint{
			dnsRouter:     router,
			dnsTransports: newStubDNSTransportManager(fakeTr, remoteTr, directTr),
		}

		// Use a 1200ms outer deadline: remote gets min(1200/2, 2500) = 600ms, leaving ~600ms for direct.
		ctx, cancel := context.WithTimeout(t.Context(), 1200*time.Millisecond)
		defer cancel()
		start := time.Now()
		addrs, err := ep.resolveFinderHost(ctx, "dht.libtorrent.org")
		elapsed := time.Since(start)

		require.NoError(t, err)
		assert.Equal(t, []netip.Addr{netip.MustParseAddr("87.98.162.88")}, addrs)
		assert.Equal(t, []string{profile.DNSServerRemote, profile.DNSServerDirect}, router.calls)
		assert.Less(t, elapsed, 1100*time.Millisecond)
	})

	t.Run("enforces 500ms floor when remaining >= 500ms and caps at 2500ms for 5s budget", func(t *testing.T) {
		ctx5s, cancel5s := context.WithTimeout(t.Context(), 5*time.Second)
		defer cancel5s()
		att5s, cancelAtt5s := finderAttemptContext(ctx5s, true)
		defer cancelAtt5s()
		dl5s, ok := att5s.Deadline()
		require.True(t, ok)
		rem5s := time.Until(dl5s)
		assert.Greater(t, rem5s, 2000*time.Millisecond)
		assert.LessOrEqual(t, rem5s, 2500*time.Millisecond)

		ctx700ms, cancel700ms := context.WithTimeout(t.Context(), 700*time.Millisecond)
		defer cancel700ms()
		att700ms, cancelAtt700ms := finderAttemptContext(ctx700ms, true)
		defer cancelAtt700ms()
		dl700ms, ok := att700ms.Deadline()
		require.True(t, ok)
		rem700ms := time.Until(dl700ms)
		assert.Greater(t, rem700ms, 400*time.Millisecond)
		assert.LessOrEqual(t, rem700ms, 550*time.Millisecond)
	})

	t.Run("falls back to system resolver when sing-box transports fail and still filters fakeip", func(t *testing.T) {
		router := &stubDNSRouter{
			lookup: func(_ context.Context, _ string, _ adapter.DNSQueryOptions) ([]netip.Addr, error) {
				return nil, errors.New("upstream unreachable")
			},
		}
		ep := &MeshEndpoint{
			dnsRouter:     router,
			dnsTransports: newStubDNSTransportManager(fakeTr, remoteTr),
			systemResolver: func(_ context.Context, _, _ string) ([]netip.Addr, error) {
				return []netip.Addr{
					netip.MustParseAddr("198.18.0.77"),
					customFakeIP,
				}, nil
			},
		}
		addrs, err := ep.resolveFinderHost(t.Context(), "router.utorrent.com")
		require.Error(t, err)
		assert.Empty(t, addrs)

		ep.systemResolver = func(_ context.Context, _, _ string) ([]netip.Addr, error) {
			return []netip.Addr{
				netip.MustParseAddr("198.18.0.77"),
				netip.MustParseAddr("82.221.103.244"),
			}, nil
		}
		addrs, err = ep.resolveFinderHost(t.Context(), "router.utorrent.com")
		require.NoError(t, err)
		assert.Equal(t, []netip.Addr{netip.MustParseAddr("82.221.103.244")}, addrs)
	})

	t.Run("handles IP literals directly and rejects fakeip/unusable literals", func(t *testing.T) {
		ep := &MeshEndpoint{
			dnsTransports: newStubDNSTransportManager(fakeTr),
		}
		addrs, err := ep.resolveFinderHost(t.Context(), "87.98.162.88")
		require.NoError(t, err)
		assert.Equal(t, []netip.Addr{netip.MustParseAddr("87.98.162.88")}, addrs)

		for _, blocked := range []string{"198.18.0.1", "fc00::1", customFakeIP.String(), "0.0.0.0", "fe80::1"} {
			got, err := ep.resolveFinderHost(t.Context(), blocked)
			require.Error(t, err, "literal %q must be rejected", blocked)
			assert.Empty(t, got)
		}
	})
}

func TestNormalizeDefaultMeshHostName(t *testing.T) {
	tests := []struct {
		host string
		want string
	}{
		{host: "", want: profile.DefaultMeshNodeName},
		{host: "   ", want: profile.DefaultMeshNodeName},
		{host: "localhost", want: profile.DefaultMeshNodeName},
		{host: "LOCALHOST", want: profile.DefaultMeshNodeName},
		{host: "localhost.localdomain", want: profile.DefaultMeshNodeName},
		{host: "  localhost.lan  ", want: profile.DefaultMeshNodeName},
		{host: "My-MacBook.local", want: "my-macbook"},
		{host: "node-01", want: "node-01"},
	}
	for _, tc := range tests {
		t.Run(tc.host, func(t *testing.T) {
			assert.Equal(t, tc.want, normalizeDefaultMeshHostName(tc.host))
		})
	}
}

func TestSummarizeMeshStateDiagnostics(t *testing.T) {
	selfID := mesh.ID{1}
	peerA := mesh.ID{2}
	peerB := mesh.ID{3}
	peerRevoked := mesh.ID{4}

	t.Run("founder own node without public anchor", func(t *testing.T) {
		st := relay.MeshState{
			Self: selfID,
			In:   true,
			Nodes: []mesh.Node{
				{
					ID:   selfID,
					In:   netip.MustParseAddr("10.0.0.1"),
					Cert: mesh.Cert{Name: "mac", Can: mesh.Own},
				},
			},
		}
		anchor, manage, pending := summarizeMeshStateDiagnostics(st)
		assert.False(t, anchor)
		assert.True(t, manage)
		assert.Equal(t, 0, pending)
	})

	t.Run("detects public anchor, non-admit node, not-in-network, revoked anchor, and pending peers", func(t *testing.T) {
		st := relay.MeshState{
			Self: selfID,
			In:   true,
			Nodes: []mesh.Node{
				{
					ID:   selfID,
					In:   netip.MustParseAddr("10.0.0.1"),
					Cert: mesh.Cert{Name: "vps", Can: mesh.Serves},
				},
				{
					ID:   peerA,
					In:   netip.Addr{},
					Cert: mesh.Cert{Name: "", Can: mesh.Own},
				},
				{
					ID:   peerB,
					In:   netip.MustParseAddr("10.0.0.2"),
					Cert: mesh.Cert{Name: "edge", Can: mesh.Serves, At: []netip.AddrPort{netip.MustParseAddrPort("203.0.113.10:443")}},
				},
				{
					ID:   peerRevoked,
					In:   netip.Addr{},
					Cert: mesh.Cert{Name: "", Can: mesh.Revoked, At: []netip.AddrPort{netip.MustParseAddrPort("198.51.100.1:443")}},
				},
			},
		}
		anchor, manage, pending := summarizeMeshStateDiagnostics(st)
		assert.True(t, anchor)
		assert.False(t, manage)
		assert.Equal(t, 1, pending)

		// Revoked anchor alone must not count as public anchor, and !st.In disables can_manage even with Admit.
		st2 := relay.MeshState{
			Self: selfID,
			In:   false,
			Nodes: []mesh.Node{
				{
					ID:   selfID,
					In:   netip.MustParseAddr("10.0.0.1"),
					Cert: mesh.Cert{Name: "mac", Can: mesh.Own},
				},
				{
					ID:   peerRevoked,
					Cert: mesh.Cert{Name: "old-vps", Can: mesh.Revoked, At: []netip.AddrPort{netip.MustParseAddrPort("198.51.100.1:443")}},
				},
			},
		}
		anchor2, manage2, pending2 := summarizeMeshStateDiagnostics(st2)
		assert.False(t, anchor2)
		assert.False(t, manage2)
		assert.Equal(t, 0, pending2)
	})
}

func TestBuildMeshStateStatusViewAnnotatesRevokedFlag(t *testing.T) {
	selfID := mesh.ID{1}
	peerActive := mesh.ID{2}
	peerRevoked := mesh.ID{3}

	st := relay.MeshState{
		Self: selfID,
		In:   true,
		Nodes: []mesh.Node{
			{
				ID:   selfID,
				In:   netip.MustParseAddr("10.0.0.1"),
				Cert: mesh.Cert{Name: "mac", Can: mesh.Own},
			},
			{
				ID:   peerActive,
				In:   netip.MustParseAddr("10.0.0.2"),
				Cert: mesh.Cert{Name: "iphone", Can: mesh.Own},
			},
			{
				ID:   peerRevoked,
				In:   netip.Addr{},
				Cert: mesh.Cert{Name: "localhost", Can: mesh.Revoked},
			},
		},
	}

	view := buildMeshStateStatusView("primary", false, st, nil)
	assert.Equal(t, "mac", view["self_name"])
	assert.Equal(t, 0, view["pending_peer_count"])

	rawNodes, ok := view["nodes"].([]map[string]any)
	require.True(t, ok)
	require.Len(t, rawNodes, 3)

	byID := make(map[string]map[string]any, len(rawNodes))
	for _, n := range rawNodes {
		id, _ := n["id"].(string)
		byID[id] = n
	}

	assert.Equal(t, false, byID[selfID.String()]["revoked"])
	assert.Equal(t, false, byID[peerActive.String()]["revoked"])
	assert.Equal(t, true, byID[peerRevoked.String()]["revoked"])
	assert.Equal(t, "out", byID[peerRevoked.String()]["can"])

	revokedSelfState := relay.MeshState{
		Self: selfID,
		In:   true,
		Nodes: []mesh.Node{
			{
				ID:   selfID,
				In:   netip.Addr{},
				Cert: mesh.Cert{Name: "mac", Can: mesh.Revoked},
			},
			{
				ID:   peerActive,
				In:   netip.MustParseAddr("10.0.0.2"),
				Cert: mesh.Cert{Name: "iphone", Can: mesh.Own},
			},
		},
	}
	revokedSelfView := buildMeshStateStatusView("primary", false, revokedSelfState, nil)
	assert.Equal(t, false, revokedSelfView["can_manage"])
	assert.Equal(t, 0, revokedSelfView["pending_peer_count"])
	revokedSelfNodes, ok := revokedSelfView["nodes"].([]map[string]any)
	require.True(t, ok)
	require.Len(t, revokedSelfNodes, 2)
	for _, n := range revokedSelfNodes {
		if n["id"] == selfID.String() {
			assert.Equal(t, true, n["revoked"])
			assert.Equal(t, "out", n["can"])
		}
	}
}
