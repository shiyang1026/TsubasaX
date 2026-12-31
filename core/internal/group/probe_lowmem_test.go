package group

import (
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/outbound"
	"github.com/sagernet/sing-box/common/urltest"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/common/json/badoption"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

type probeTrackingOutbound struct {
	outbound.Adapter
	inFlight   *atomic.Int32
	peakFlight *atomic.Int32
	idleClosed atomic.Int32
}

func (o *probeTrackingOutbound) DialContext(ctx context.Context, network string, dst M.Socksaddr) (net.Conn, error) {
	cur := o.inFlight.Add(1)
	for {
		peak := o.peakFlight.Load()
		if cur <= peak || o.peakFlight.CompareAndSwap(peak, cur) {
			break
		}
	}
	defer o.inFlight.Add(-1)

	time.Sleep(35 * time.Millisecond)
	var d net.Dialer
	return d.DialContext(ctx, network, dst.String())
}

func (o *probeTrackingOutbound) ListenPacket(context.Context, M.Socksaddr) (net.PacketConn, error) {
	return nil, net.ErrClosed
}

func (o *probeTrackingOutbound) SetKeepIdleConnections(bool) {}

func (o *probeTrackingOutbound) CloseIdleConnections() {
	o.idleClosed.Add(1)
}

type stubOutMgr struct {
	items map[string]adapter.Outbound
	order []adapter.Outbound
}

func (m *stubOutMgr) Start(adapter.StartStage, *adapter.Scope) error { return nil }
func (m *stubOutMgr) Outbounds() []adapter.Outbound                  { return m.order }
func (m *stubOutMgr) Outbound(tag string) (adapter.Outbound, bool) {
	ob, ok := m.items[tag]
	return ob, ok
}
func (m *stubOutMgr) Default() adapter.Outbound { return m.order[0] }
func (m *stubOutMgr) Create(context.Context, adapter.Router, log.ContextLogger, string, string, any) error {
	return nil
}

func TestProbeBoundedConcurrencyAndIdleReclaim(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer srv.Close()

	var inFlight, peakFlight atomic.Int32
	const nodeCount = 8
	nodes := make([]*probeTrackingOutbound, nodeCount)
	obs := make([]adapter.Outbound, nodeCount)
	items := make(map[string]adapter.Outbound, nodeCount)
	for i := range nodeCount {
		tag := "node-" + string(rune('a'+i))
		n := &probeTrackingOutbound{
			Adapter:    outbound.NewAdapter("stub", tag, []string{N.NetworkTCP, N.NetworkUDP}, nil),
			inFlight:   &inFlight,
			peakFlight: &peakFlight,
		}
		nodes[i] = n
		obs[i] = n
		items[tag] = n
	}

	mgr := &stubOutMgr{items: items, order: obs}
	ctx := service.ContextWithDefaultRegistry(context.Background())
	history := urltest.NewHistoryStorage()
	ctx = service.ContextWithPtr(ctx, history)
	ctx = service.ContextWith[adapter.OutboundManager](ctx, mgr)

	sched, err := newProbeScheduler(
		ctx,
		mgr,
		log.NewNOPFactory().NewLogger("probe-test"),
		"probe-test",
		obs,
		srv.URL,
		time.Minute,
		5*time.Minute,
		false,
		nil,
		func(tag string) bool { return tag == "node-a" },
	)
	require.NoError(t, err)

	res, probed := sched.urlTestBounded(ctx, lowMemProbeConcurrency, true, true)
	require.Len(t, res, nodeCount)
	require.Len(t, probed, nodeCount)
	assert.LessOrEqual(t, peakFlight.Load(), int32(lowMemProbeConcurrency))
	assert.Equal(t, int32(0), nodes[0].idleClosed.Load(), "selected outbound must keep its session")
	for i := 1; i < nodeCount; i++ {
		assert.Eventually(t, func() bool {
			return nodes[i].idleClosed.Load() >= 1
		}, time.Second, 10*time.Millisecond, "unselected outbound %s must reclaim idle session after probe", nodes[i].Tag())
	}
}

func TestURLTestGroupAppliesLowMemoryProbeAndSelection(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer srv.Close()

	var inFlight, peakFlight atomic.Int32
	const nodeCount = 6
	nodes := make([]*probeTrackingOutbound, nodeCount)
	obs := make([]adapter.Outbound, nodeCount)
	tags := make([]string, nodeCount)
	items := make(map[string]adapter.Outbound, nodeCount)
	for i := range nodeCount {
		tag := "auto-" + string(rune('a'+i))
		n := &probeTrackingOutbound{
			Adapter:    outbound.NewAdapter("stub", tag, []string{N.NetworkTCP, N.NetworkUDP}, nil),
			inFlight:   &inFlight,
			peakFlight: &peakFlight,
		}
		nodes[i] = n
		obs[i] = n
		tags[i] = tag
		items[tag] = n
	}

	mgr := &stubOutMgr{items: items, order: obs}
	ctx := service.ContextWithDefaultRegistry(context.Background())
	history := urltest.NewHistoryStorage()
	ctx = service.ContextWithPtr(ctx, history)
	ctx = service.ContextWith[adapter.OutboundManager](ctx, mgr)

	raw, err := NewURLTest(ctx, nil, log.NewNOPFactory().NewLogger("urltest-test"), "自动选择", option.URLTestOutboundOptions{
		Outbounds: tags,
		URL:       srv.URL,
	})
	require.NoError(t, err)
	ut := raw.(*URLTest)

	scope := adapter.NewScope(ctx, log.NewNOPFactory().NewLogger("scope"))
	require.NoError(t, ut.Start(adapter.StartStateStart, scope))
	res, err := ut.URLTest(ctx)
	require.NoError(t, err)
	require.Len(t, res, nodeCount)
	assert.NotNil(t, ut.Selected(N.NetworkTCP))

	if isLowMemory() {
		assert.LessOrEqual(t, peakFlight.Load(), int32(lowMemProbeConcurrency))
		selectedTag := ut.Selected(N.NetworkTCP).Tag()
		for _, n := range nodes {
			if n.Tag() == selectedTag {
				continue
			}
			assert.Eventually(t, func() bool {
				return n.idleClosed.Load() >= 1
			}, time.Second, 10*time.Millisecond, "unselected outbound %s in urltest must reclaim idle session", n.Tag())
		}
	}
}

func withGroupLowMemOverride(t *testing.T, enabled bool) {
	t.Helper()
	var val int32 = -1
	if enabled {
		val = 1
	}
	prev := lowMemTestOverride.Swap(val)
	t.Cleanup(func() {
		lowMemTestOverride.Store(prev)
	})
}

func TestLowMemoryGlobalProbeConcurrencySuppressesStormAndReclaimsSyntheticFallback(t *testing.T) {
	withGroupLowMemOverride(t, true)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer srv.Close()

	var inFlight, peakFlight atomic.Int32
	mkNode := func(tag string) *probeTrackingOutbound {
		return &probeTrackingOutbound{
			Adapter:    outbound.NewAdapter("stub", tag, []string{N.NetworkTCP, N.NetworkUDP}, nil),
			inFlight:   &inFlight,
			peakFlight: &peakFlight,
		}
	}

	activePrimary := mkNode("active-node::tsubasa")
	activeBackup := mkNode("active-node::anytls")
	idlePrimary := mkNode("idle-node::tsubasa")
	idleBackup := mkNode("idle-node::anytls")

	items := map[string]adapter.Outbound{
		activePrimary.Tag(): activePrimary,
		activeBackup.Tag():  activeBackup,
		idlePrimary.Tag():   idlePrimary,
		idleBackup.Tag():    idleBackup,
	}
	order := []adapter.Outbound{activePrimary, activeBackup, idlePrimary, idleBackup}
	mgr := &stubOutMgr{items: items, order: order}

	ctx := service.ContextWithDefaultRegistry(context.Background())
	history := urltest.NewHistoryStorage()
	ctx = service.ContextWithPtr(ctx, history)
	ctx = service.ContextWith[adapter.OutboundManager](ctx, mgr)

	var reclaimCalls atomic.Int32
	ctx = WithPostStartReclaim(ctx, func() {
		reclaimCalls.Add(1)
	})

	activeFB, err := NewFallback(ctx, nil, log.NewNOPFactory().NewLogger("fb-active"), "active-node", FallbackOutboundOptions{
		Outbounds: []string{activePrimary.Tag(), activeBackup.Tag()},
		URL:       srv.URL,
	})
	require.NoError(t, err)
	idleFB, err := NewFallback(ctx, nil, log.NewNOPFactory().NewLogger("fb-idle"), "idle-node", FallbackOutboundOptions{
		Outbounds: []string{idlePrimary.Tag(), idleBackup.Tag()},
		URL:       srv.URL,
	})
	require.NoError(t, err)

	items[activeFB.Tag()] = activeFB
	items[idleFB.Tag()] = idleFB
	order = append(order, activeFB, idleFB)

	unreferencedAuto, err := NewURLTest(ctx, nil, log.NewNOPFactory().NewLogger("auto"), "自动选择", option.URLTestOutboundOptions{
		Outbounds: []string{activeFB.Tag(), idleFB.Tag()},
		URL:       srv.URL,
	})
	require.NoError(t, err)
	items[unreferencedAuto.Tag()] = unreferencedAuto
	order = append(order, unreferencedAuto)

	selRaw, err := NewSelector(ctx, nil, log.NewNOPFactory().NewLogger("sel"), "默认出口", option.SelectorOutboundOptions{
		Outbounds: []string{activeFB.Tag(), idleFB.Tag(), unreferencedAuto.Tag()},
		Default:   activeFB.Tag(),
	})
	require.NoError(t, err)
	items[selRaw.Tag()] = selRaw
	order = append(order, selRaw)
	mgr.order = order

	scope := adapter.NewScope(ctx, log.NewNOPFactory().NewLogger("scope"))
	for _, ob := range []adapter.Outbound{activeFB, idleFB, unreferencedAuto, selRaw} {
		require.NoError(t, ob.(adapter.Lifecycle).Start(adapter.StartStateStart, scope))
	}
	for _, ob := range []adapter.Outbound{activeFB, idleFB, unreferencedAuto, selRaw} {
		require.NoError(t, ob.(adapter.Lifecycle).Start(adapter.StartStateStarted, scope))
	}
	t.Cleanup(func() {
		_ = scope.Close()
	})

	// Internal synthetic fallback wrappers and unreferenced groups must not launch startup probe storms.
	time.Sleep(120 * time.Millisecond)
	assert.Equal(t, int32(0), peakFlight.Load(), "low-memory PostStart must not probe synthetic fallback or unreferenced groups")
	assert.Equal(t, int32(0), reclaimCalls.Load())

	// Concurrent URLTest across multiple groups must obey process-wide global probe concurrency limit (=1)
	// and reclaim idle sessions on synthetic fallback wrappers outside the active selector chain.
	var wg sync.WaitGroup
	wg.Go(func() {
		_, _ = activeFB.(*Fallback).URLTest(ctx)
	})
	wg.Go(func() {
		_, _ = idleFB.(*Fallback).URLTest(ctx)
	})
	wg.Wait()

	assert.LessOrEqual(t, peakFlight.Load(), int32(lowMemGlobalProbeLimit), "global concurrent probes must stay <= 1 in low-memory mode")
	assert.Equal(t, int32(0), activePrimary.idleClosed.Load(), "active logical node primary must keep its session")
	assert.GreaterOrEqual(t, idlePrimary.idleClosed.Load(), int32(1), "unreferenced synthetic fallback primary must reclaim idle session after probe")
}

type toggleFailProbeOutbound struct {
	*probeTrackingOutbound
	fail atomic.Bool
}

func (o *toggleFailProbeOutbound) DialContext(ctx context.Context, network string, dst M.Socksaddr) (net.Conn, error) {
	if o.fail.Load() {
		return nil, net.ErrClosed
	}
	return o.probeTrackingOutbound.DialContext(ctx, network, dst)
}

func TestLowMemoryRecoveryProbeRespectsActiveSelectorAndReclaimsIdle(t *testing.T) {
	withGroupLowMemOverride(t, true)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer srv.Close()

	var inFlight, peakFlight atomic.Int32
	mkNode := func(tag string) *toggleFailProbeOutbound {
		return &toggleFailProbeOutbound{
			probeTrackingOutbound: &probeTrackingOutbound{
				Adapter:    outbound.NewAdapter("stub", tag, []string{N.NetworkTCP, N.NetworkUDP}, nil),
				inFlight:   &inFlight,
				peakFlight: &peakFlight,
			},
		}
	}

	activePrimary := mkNode("active-rec::tsubasa")
	activeBackup := mkNode("active-rec::anytls")
	idlePrimary := mkNode("idle-rec::tsubasa")
	idleBackup := mkNode("idle-rec::anytls")

	activePrimary.fail.Store(true)
	idlePrimary.fail.Store(false)

	items := map[string]adapter.Outbound{
		activePrimary.Tag(): activePrimary,
		activeBackup.Tag():  activeBackup,
		idlePrimary.Tag():   idlePrimary,
		idleBackup.Tag():    idleBackup,
	}
	order := []adapter.Outbound{activePrimary, activeBackup, idlePrimary, idleBackup}
	mgr := &stubOutMgr{items: items, order: order}

	ctx := service.ContextWithDefaultRegistry(context.Background())
	history := urltest.NewHistoryStorage()
	history.StoreURLTestHistory(activeBackup.Tag(), &adapter.URLTestHistory{Time: time.Now(), Delay: 20})
	history.StoreURLTestHistory(idleBackup.Tag(), &adapter.URLTestHistory{Time: time.Now(), Delay: 20})
	ctx = service.ContextWithPtr(ctx, history)
	ctx = service.ContextWith[adapter.OutboundManager](ctx, mgr)

	activeFB, err := NewFallback(ctx, nil, log.NewNOPFactory().NewLogger("fb-active-rec"), "active-rec", FallbackOutboundOptions{
		Outbounds:   []string{activePrimary.Tag(), activeBackup.Tag()},
		URL:         srv.URL,
		Interval:    badoption.Duration(2 * time.Second),
		IdleTimeout: badoption.Duration(10 * time.Second),
	})
	require.NoError(t, err)
	activeFB.(*Fallback).recoveryInitial = 30 * time.Millisecond

	idleFB, err := NewFallback(ctx, nil, log.NewNOPFactory().NewLogger("fb-idle-rec"), "idle-rec", FallbackOutboundOptions{
		Outbounds:   []string{idlePrimary.Tag(), idleBackup.Tag()},
		URL:         srv.URL,
		Interval:    badoption.Duration(2 * time.Second),
		IdleTimeout: badoption.Duration(10 * time.Second),
	})
	require.NoError(t, err)
	idleFB.(*Fallback).recoveryInitial = 30 * time.Millisecond

	items[activeFB.Tag()] = activeFB
	items[idleFB.Tag()] = idleFB
	order = append(order, activeFB, idleFB)

	selRaw, err := NewSelector(ctx, nil, log.NewNOPFactory().NewLogger("sel-rec"), "默认出口", option.SelectorOutboundOptions{
		Outbounds: []string{activeFB.Tag(), idleFB.Tag()},
		Default:   activeFB.Tag(),
	})
	require.NoError(t, err)
	items[selRaw.Tag()] = selRaw
	order = append(order, selRaw)
	mgr.order = order

	scope := adapter.NewScope(ctx, log.NewNOPFactory().NewLogger("scope-rec"))
	for _, ob := range []adapter.Outbound{activeFB, idleFB, selRaw} {
		require.NoError(t, ob.(adapter.Lifecycle).Start(adapter.StartStateStart, scope))
	}
	for _, ob := range []adapter.Outbound{activeFB, idleFB, selRaw} {
		require.NoError(t, ob.(adapter.Lifecycle).Start(adapter.StartStateStarted, scope))
	}
	t.Cleanup(func() {
		assert.NoError(t, scope.Close())
	})

	// Failed recovery probe on active node must reclaim idle connections on the failed primary;
	// meanwhile unreferenced idleFB must stay completely silent and remain on idleBackup.
	require.Eventually(t, func() bool {
		return activePrimary.idleClosed.Load() >= 1
	}, time.Second, 15*time.Millisecond)
	assert.Equal(t, idleBackup.Tag(), idleFB.(*Fallback).Selected(N.NetworkTCP).Tag(), "unreferenced fallback group must not run recovery probes in low-memory mode")

	// Once activePrimary recovers, activeFB switches back automatically while obeying global probe limit = 1.
	activePrimary.fail.Store(false)
	require.Eventually(t, func() bool {
		return activeFB.(*Fallback).Selected(N.NetworkTCP).Tag() == activePrimary.Tag()
	}, 2*time.Second, 15*time.Millisecond)
	assert.LessOrEqual(t, peakFlight.Load(), int32(lowMemGlobalProbeLimit))
	assert.Equal(t, idleBackup.Tag(), idleFB.(*Fallback).Selected(N.NetworkTCP).Tag())
}
