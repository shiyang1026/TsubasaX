package group

import (
	"context"
	"errors"
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/outbound"
	"github.com/sagernet/sing-box/option"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

type prewarmMockOutbound struct {
	outbound.Adapter
	prewarmFn        func(ctx context.Context) error
	dialFn           func(ctx context.Context, network string, destination M.Socksaddr) (net.Conn, error)
	calls            atomic.Int32
	closedIdleCount  atomic.Int32
	keepIdleFalseCnt atomic.Int32
}

func newPrewarmMockOutbound(tag string, prewarmFn func(ctx context.Context) error) *prewarmMockOutbound {
	return &prewarmMockOutbound{
		Adapter:   outbound.NewAdapter("mock", tag, []string{N.NetworkTCP, N.NetworkUDP}, nil),
		prewarmFn: prewarmFn,
	}
}

func (m *prewarmMockOutbound) Prewarm(ctx context.Context) error {
	m.calls.Add(1)
	if m.prewarmFn != nil {
		return m.prewarmFn(ctx)
	}
	return nil
}

var _ adapter.IdleConnectionKeeper = (*prewarmMockOutbound)(nil)

func (m *prewarmMockOutbound) SetKeepIdleConnections(keep bool) {
	if !keep {
		m.keepIdleFalseCnt.Add(1)
	}
}

func (m *prewarmMockOutbound) CloseIdleConnections() {
	m.closedIdleCount.Add(1)
}

func (m *prewarmMockOutbound) DialContext(ctx context.Context, network string, destination M.Socksaddr) (net.Conn, error) {
	if m.dialFn != nil {
		return m.dialFn(ctx, network, destination)
	}
	c1, c2 := net.Pipe()
	_ = c2.Close()
	return c1, nil
}

func (m *prewarmMockOutbound) ListenPacket(_ context.Context, _ M.Socksaddr) (net.PacketConn, error) {
	return nil, errors.New("not implemented")
}

type mockOutboundManager struct {
	adapter.OutboundManager
	items map[string]adapter.Outbound
	order []adapter.Outbound
}

func (m *mockOutboundManager) Outbound(tag string) (adapter.Outbound, bool) {
	ob, ok := m.items[tag]
	return ob, ok
}

func (m *mockOutboundManager) Outbounds() []adapter.Outbound {
	if len(m.order) > 0 {
		return m.order
	}
	out := make([]adapter.Outbound, 0, len(m.items))
	for _, ob := range m.items {
		out = append(out, ob)
	}
	return out
}

func (m *mockOutboundManager) Default() adapter.Outbound {
	if len(m.order) > 0 {
		return m.order[0]
	}
	return nil
}

func newStartedTestSelector(t *testing.T, opts option.SelectorOutboundOptions, members map[string]adapter.Outbound) *Selector {
	t.Helper()
	ctx := service.ContextWithDefaultRegistry(context.Background())
	ctx = service.ContextWith[adapter.OutboundManager](ctx, &mockOutboundManager{items: members})
	raw, err := NewSelector(ctx, nil, nil, "proxy", opts)
	require.NoError(t, err)
	sel := raw.(*Selector)
	scope := adapter.NewScope(ctx, nil)
	require.NoError(t, sel.Start(adapter.StartStateStart, scope))
	return sel
}

type trackableCloser struct {
	closed atomic.Bool
}

func (c *trackableCloser) Close() error {
	c.closed.Store(true)
	return nil
}

func TestSelectorMakeBeforeBreakPrewarmSuccessFailureAndForce(t *testing.T) {
	nodeA := newPrewarmMockOutbound("node-a", nil)
	nodeB := newPrewarmMockOutbound("node-b", nil)
	nodeDead := newPrewarmMockOutbound("node-dead", func(context.Context) error {
		return errors.New("handshake timeout to tsubasa://secret@198.51.100.9:443")
	})

	sel := newStartedTestSelector(t, option.SelectorOutboundOptions{
		Outbounds: []string{"node-a", "node-b", "node-dead"},
		Default:   "node-a",
	}, map[string]adapter.Outbound{
		"node-a":    nodeA,
		"node-b":    nodeB,
		"node-dead": nodeDead,
	})

	inFlight := &trackableCloser{}
	detach := sel.AttachConnection(inFlight)
	defer detach()

	// 1. Prewarm failure with force=false keeps previous node untouched and redacts secrets.
	beforeCommitted, beforeFailed, beforeForced := SelectorSwitchMetrics()
	resFail, err := sel.SelectOutboundWithPrewarm(context.Background(), "node-dead", true, false)
	require.NoError(t, err)
	assert.False(t, resFail.Switched)
	assert.False(t, resFail.Prewarmed)
	assert.False(t, resFail.Forced)
	assert.Equal(t, "node-a", resFail.Previous)
	assert.Equal(t, "node-dead", resFail.Target)
	assert.NotContains(t, resFail.Reason, "secret")
	assert.Equal(t, "node-a", sel.Selected(N.NetworkTCP).Tag())
	assert.False(t, inFlight.closed.Load(), "failed switch must not close existing connections")

	afterCommitted, afterFailed, afterForced := SelectorSwitchMetrics()
	assert.Equal(t, beforeCommitted, afterCommitted)
	assert.Equal(t, beforeFailed+1, afterFailed)
	assert.Equal(t, beforeForced, afterForced)

	// 2. Prewarm success commits atomically while letting existing connections drain (Make-Before-Break).
	resOK, err := sel.SelectOutboundWithPrewarm(context.Background(), "node-b", true, false)
	require.NoError(t, err)
	assert.True(t, resOK.Switched)
	assert.True(t, resOK.Prewarmed)
	assert.False(t, resOK.Forced)
	assert.Equal(t, "node-a", resOK.Previous)
	assert.Equal(t, "node-b", resOK.Target)
	assert.Equal(t, "node-b", sel.Selected(N.NetworkTCP).Tag())
	assert.Equal(t, int32(1), nodeB.calls.Load())
	assert.False(t, inFlight.closed.Load(), "make-before-break must preserve in-flight connections by default")

	// 3. Prewarm failure with force=true commits switch and records forced metric.
	resForce, err := sel.SelectOutboundWithPrewarm(context.Background(), "node-dead", true, true)
	require.NoError(t, err)
	assert.True(t, resForce.Switched)
	assert.False(t, resForce.Prewarmed)
	assert.True(t, resForce.Forced)
	assert.Equal(t, "node-b", resForce.Previous)
	assert.Equal(t, "node-dead", resForce.Target)
	assert.Equal(t, "node-dead", sel.Selected(N.NetworkTCP).Tag())

	finalCommitted, _, finalForced := SelectorSwitchMetrics()
	assert.Equal(t, beforeCommitted+2, finalCommitted)
	assert.Equal(t, beforeForced+1, finalForced)

	// 4. Unknown target returns error.
	_, err = sel.SelectOutboundWithPrewarm(context.Background(), "missing", true, false)
	require.Error(t, err)
}

func TestSelectorInterruptExistingConnectionsWhenConfigured(t *testing.T) {
	nodeA := newPrewarmMockOutbound("node-a", nil)
	nodeB := newPrewarmMockOutbound("node-b", nil)
	sel := newStartedTestSelector(t, option.SelectorOutboundOptions{
		Outbounds:                 []string{"node-a", "node-b"},
		Default:                   "node-a",
		InterruptExistConnections: true,
	}, map[string]adapter.Outbound{
		"node-a": nodeA,
		"node-b": nodeB,
	})

	inFlight := &trackableCloser{}
	detach := sel.AttachConnection(inFlight)
	defer detach()

	res, err := sel.SelectOutboundWithPrewarm(context.Background(), "node-b", true, false)
	require.NoError(t, err)
	assert.True(t, res.Switched)
	assert.True(t, inFlight.closed.Load(), "explicit interrupt_exist_connections=true must close existing connections")
}

func TestSelectorRaceStartupSelectsFastestCandidateConcurrently(t *testing.T) {
	var slowCanceled atomic.Bool
	slow := newPrewarmMockOutbound("slow", func(ctx context.Context) error {
		select {
		case <-ctx.Done():
			slowCanceled.Store(true)
			return ctx.Err()
		case <-time.After(3 * time.Second):
			return nil
		}
	})
	dead := newPrewarmMockOutbound("dead", func(context.Context) error {
		return errors.New("unreachable")
	})
	fast := newPrewarmMockOutbound("fast", func(context.Context) error {
		time.Sleep(25 * time.Millisecond)
		return nil
	})

	sel := newStartedTestSelector(t, option.SelectorOutboundOptions{
		Outbounds: []string{"slow", "dead", "fast"},
	}, map[string]adapter.Outbound{
		"slow": slow,
		"dead": dead,
		"fast": fast,
	})

	var wg sync.WaitGroup
	wg.Add(1)
	var winner string
	var raceErr error
	go func() {
		defer wg.Done()
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		winner, raceErr = sel.RaceStartup(ctx)
	}()
	wg.Wait()

	require.NoError(t, raceErr)
	assert.Equal(t, "fast", winner)
	assert.Equal(t, "fast", sel.Selected(N.NetworkTCP).Tag())
	assert.True(t, slowCanceled.Load(), "losing startup race probes must be canceled promptly")
	assert.Equal(t, int32(0), fast.closedIdleCount.Load(), "winner must not have idle connections closed")
	assert.GreaterOrEqual(t, slow.closedIdleCount.Load(), int32(1), "losing candidates must reclaim idle connections")
	assert.GreaterOrEqual(t, dead.closedIdleCount.Load(), int32(1), "losing candidates must reclaim idle connections")
}

type mockCacheFile struct {
	adapter.CacheFile
	mu       sync.Mutex
	selected map[string]string
}

func (c *mockCacheFile) LoadSelected(group string) string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.selected[group]
}

func (c *mockCacheFile) StoreSelected(group, selected string) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.selected == nil {
		c.selected = make(map[string]string)
	}
	c.selected[group] = selected
	return nil
}

func TestSelectorRaceStartupDoesNotOverwriteConcurrentManualSwitch(t *testing.T) {
	for range 20 {
		cache := &mockCacheFile{selected: make(map[string]string)}
		releaseWinner := make(chan struct{})
		raceWinner := newPrewarmMockOutbound("race-winner", func(ctx context.Context) error {
			select {
			case <-releaseWinner:
				return nil
			case <-ctx.Done():
				return ctx.Err()
			}
		})
		manualTarget := newPrewarmMockOutbound("manual-target", nil)
		otherTarget := newPrewarmMockOutbound("other-target", nil)

		ctx := service.ContextWithDefaultRegistry(context.Background())
		ctx = service.ContextWith[adapter.OutboundManager](ctx, &mockOutboundManager{
			items: map[string]adapter.Outbound{
				"race-winner":   raceWinner,
				"manual-target": manualTarget,
				"other-target":  otherTarget,
			},
		})
		ctx = service.ContextWith[adapter.CacheFile](ctx, cache)

		raw, err := NewSelector(ctx, nil, nil, "proxy", option.SelectorOutboundOptions{
			Outbounds: []string{"race-winner", "manual-target", "other-target"},
		})
		require.NoError(t, err)
		sel := raw.(*Selector)
		require.NoError(t, sel.Start(adapter.StartStateStart, adapter.NewScope(ctx, nil)))

		var wg sync.WaitGroup
		wg.Go(func() {
			rctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			defer cancel()
			_, _ = sel.RaceStartup(rctx)
		})
		wg.Go(func() {
			close(releaseWinner)
			_, _ = sel.SelectOutboundWithPrewarm(context.Background(), "manual-target", true, false)
		})
		wg.Wait()

		// Manual switch must never be overwritten by RaceStartup, and cacheFile must match in-memory selection.
		assert.Equal(t, "manual-target", sel.Selected(N.NetworkTCP).Tag())
		assert.Equal(t, "manual-target", cache.LoadSelected("proxy"))

		// Concurrent manual switches must keep in-memory selection and cacheFile consistent.
		var switchWG sync.WaitGroup
		for i := range 8 {
			target := "manual-target"
			if i%2 == 1 {
				target = "other-target"
			}
			switchWG.Go(func() {
				_, _ = sel.SelectOutboundWithPrewarm(context.Background(), target, false, true)
			})
		}
		switchWG.Wait()
		assert.Equal(t, sel.Selected(N.NetworkTCP).Tag(), cache.LoadSelected("proxy"))
	}
}

func TestSelectorLowMemoryMBBDrainReclaimsOldWithoutKillingNew(t *testing.T) {
	withGroupLowMemOverride(t, true)

	nodeA := newPrewarmMockOutbound("node-a", nil)
	nodeB := newPrewarmMockOutbound("node-b", nil)

	ctx := service.ContextWithDefaultRegistry(t.Context())
	ctx = service.ContextWith[adapter.OutboundManager](ctx, &mockOutboundManager{
		items: map[string]adapter.Outbound{"node-a": nodeA, "node-b": nodeB},
	})

	raw, err := NewSelector(ctx, nil, nil, "proxy", option.SelectorOutboundOptions{
		Outbounds: []string{"node-a", "node-b"},
		Default:   "node-a",
	})
	require.NoError(t, err)
	sel := raw.(*Selector)
	sel.lowMemDrainTimeout = 60 * time.Millisecond

	scope := adapter.NewScope(ctx, nil)
	require.NoError(t, sel.Start(adapter.StartStateStart, scope))
	require.NoError(t, sel.Start(adapter.StartStateStarted, scope))
	t.Cleanup(func() {
		_ = scope.Close()
	})

	oldConn := &trackableCloser{}
	detachOld := sel.AttachConnection(oldConn)
	defer detachOld()

	res, err := sel.SelectOutboundWithPrewarm(context.Background(), "node-b", true, false)
	require.NoError(t, err)
	assert.True(t, res.Switched)

	newConn := &trackableCloser{}
	detachNew := sel.AttachConnection(newConn)
	defer detachNew()

	// Immediately after commit, old connection is still alive for brief MBB drain.
	assert.False(t, oldConn.closed.Load())
	assert.False(t, newConn.closed.Load())

	// After drain timeout, old connection and old idle session are reclaimed while new connection stays alive.
	require.Eventually(t, func() bool {
		return oldConn.closed.Load() && nodeA.closedIdleCount.Load() >= 1
	}, time.Second, 10*time.Millisecond)
	assert.False(t, newConn.closed.Load(), "low-memory drain must never close connections belonging to the new target")
}

func TestSelectorLowMemoryQuickSwitchBackAndSharedSelectorPreserveActiveSession(t *testing.T) {
	withGroupLowMemOverride(t, true)

	t.Run("quick A->B->A switch does not tear down A prewarmed session when first drain fires", func(t *testing.T) {
		nodeA := newPrewarmMockOutbound("node-a", nil)
		nodeB := newPrewarmMockOutbound("node-b", nil)
		mgr := &mockOutboundManager{
			items: map[string]adapter.Outbound{"node-a": nodeA, "node-b": nodeB},
		}
		ctx := service.ContextWithDefaultRegistry(t.Context())
		ctx = service.ContextWith[adapter.OutboundManager](ctx, mgr)

		raw, err := NewSelector(ctx, nil, nil, "proxy", option.SelectorOutboundOptions{
			Outbounds: []string{"node-a", "node-b"},
			Default:   "node-a",
		})
		require.NoError(t, err)
		sel := raw.(*Selector)
		sel.lowMemDrainTimeout = 80 * time.Millisecond
		mgr.items["proxy"] = sel

		scope := adapter.NewScope(ctx, nil)
		require.NoError(t, sel.Start(adapter.StartStateStart, scope))
		require.NoError(t, sel.Start(adapter.StartStateStarted, scope))
		t.Cleanup(func() { _ = scope.Close() })

		// Switch A -> B, then immediately switch back B -> A before drain timer fires.
		_, err = sel.SelectOutboundWithPrewarm(t.Context(), "node-b", true, false)
		require.NoError(t, err)
		_, err = sel.SelectOutboundWithPrewarm(t.Context(), "node-a", true, false)
		require.NoError(t, err)

		activeConnOnA := &trackableCloser{}
		detach := sel.AttachConnection(activeConnOnA)
		defer detach()

		// Wait past both drain timers: nodeB should be reclaimed, while active nodeA must not be closed.
		time.Sleep(180 * time.Millisecond)
		assert.Equal(t, int32(0), nodeA.closedIdleCount.Load(), "drain timer from A->B must not tear down re-selected nodeA")
		assert.False(t, activeConnOnA.closed.Load(), "new connection after switching back to nodeA must survive")
		assert.GreaterOrEqual(t, nodeB.closedIdleCount.Load(), int32(1), "deselected nodeB must still reclaim idle session")
	})

	t.Run("node still selected by another selector keeps idle session alive across drain", func(t *testing.T) {
		nodeA := newPrewarmMockOutbound("node-a", nil)
		nodeB := newPrewarmMockOutbound("node-b", nil)
		mgr := &mockOutboundManager{
			items: map[string]adapter.Outbound{"node-a": nodeA, "node-b": nodeB},
		}
		ctx := service.ContextWithDefaultRegistry(t.Context())
		ctx = service.ContextWith[adapter.OutboundManager](ctx, mgr)

		rawDefault, err := NewSelector(ctx, nil, nil, "default-sel", option.SelectorOutboundOptions{
			Outbounds: []string{"node-a", "node-b"},
			Default:   "node-a",
		})
		require.NoError(t, err)
		selDefault := rawDefault.(*Selector)
		selDefault.lowMemDrainTimeout = 60 * time.Millisecond

		rawAI, err := NewSelector(ctx, nil, nil, "ai-sel", option.SelectorOutboundOptions{
			Outbounds: []string{"node-a", "node-b"},
			Default:   "node-a",
		})
		require.NoError(t, err)
		selAI := rawAI.(*Selector)

		mgr.items["default-sel"] = selDefault
		mgr.items["ai-sel"] = selAI

		scope := adapter.NewScope(ctx, nil)
		require.NoError(t, selDefault.Start(adapter.StartStateStart, scope))
		require.NoError(t, selAI.Start(adapter.StartStateStart, scope))
		require.NoError(t, selDefault.Start(adapter.StartStateStarted, scope))
		require.NoError(t, selAI.Start(adapter.StartStateStarted, scope))
		t.Cleanup(func() { _ = scope.Close() })

		// default-sel switches A -> B while ai-sel still selects A.
		_, err = selDefault.SelectOutboundWithPrewarm(t.Context(), "node-b", true, false)
		require.NoError(t, err)

		time.Sleep(150 * time.Millisecond)
		assert.Equal(t, int32(0), nodeA.keepIdleFalseCnt.Load(), "shared nodeA referenced by ai-sel must keep idle keepalive enabled")
		assert.Equal(t, int32(0), nodeA.closedIdleCount.Load(), "shared nodeA referenced by ai-sel must not be torn down by drain")
	})
}
