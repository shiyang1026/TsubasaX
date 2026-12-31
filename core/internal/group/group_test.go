package group_test

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/outbound"
	"github.com/sagernet/sing-box/common/urltest"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing/common/json/badoption"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/internal/group"
)

type fakeOutbound struct {
	outbound.Adapter
	failDial atomic.Bool
	usePipe  atomic.Bool
	dialed   atomic.Int64
	dialFn   func(ctx context.Context, network string, dst M.Socksaddr) (net.Conn, error)
}

func newFakeOutbound(tag string, dialFn func(context.Context, string, M.Socksaddr) (net.Conn, error)) *fakeOutbound {
	return &fakeOutbound{
		Adapter: outbound.NewAdapter("stub", tag, []string{N.NetworkTCP, N.NetworkUDP}, nil),
		dialFn:  dialFn,
	}
}

func (f *fakeOutbound) DialContext(ctx context.Context, network string, destination M.Socksaddr) (net.Conn, error) {
	f.dialed.Add(1)
	if f.failDial.Load() {
		return nil, errors.New("dial failed")
	}
	if !f.usePipe.Load() && f.dialFn != nil {
		return f.dialFn(ctx, network, destination)
	}
	c1, c2 := net.Pipe()
	_ = c2.Close()
	return c1, nil
}

func (f *fakeOutbound) ListenPacket(context.Context, M.Socksaddr) (net.PacketConn, error) {
	return nil, errors.New("unsupported")
}

type fakeOutboundManager struct {
	items map[string]adapter.Outbound
	order []adapter.Outbound
}

func newFakeOutboundManager(obs ...adapter.Outbound) *fakeOutboundManager {
	m := &fakeOutboundManager{
		items: make(map[string]adapter.Outbound, len(obs)),
		order: obs,
	}
	for _, ob := range obs {
		m.items[ob.Tag()] = ob
	}
	return m
}

func (m *fakeOutboundManager) Start(adapter.StartStage, *adapter.Scope) error { return nil }
func (m *fakeOutboundManager) Outbounds() []adapter.Outbound                  { return m.order }
func (m *fakeOutboundManager) Outbound(tag string) (adapter.Outbound, bool) {
	ob, ok := m.items[tag]
	return ob, ok
}
func (m *fakeOutboundManager) Default() adapter.Outbound { return m.order[0] }
func (m *fakeOutboundManager) Create(context.Context, adapter.Router, log.ContextLogger, string, string, any) error {
	return nil
}

func newTestGroupContext(t *testing.T, mgr adapter.OutboundManager) (context.Context, *urltest.HistoryStorage) {
	t.Helper()
	ctx := service.ContextWithDefaultRegistry(context.Background())
	history := urltest.NewHistoryStorage()
	ctx = service.ContextWithPtr(ctx, history)
	ctx = service.ContextWith[adapter.OutboundManager](ctx, mgr)
	return ctx, history
}

func TestFallbackSelectsFirstHealthyNodeAndFailsOver(t *testing.T) {
	probeSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer probeSrv.Close()

	realDial := func(ctx context.Context, network string, dst M.Socksaddr) (net.Conn, error) {
		var d net.Dialer
		return d.DialContext(ctx, network, dst.String())
	}

	n1 := newFakeOutbound("node-1", realDial)
	n2 := newFakeOutbound("node-2", realDial)
	n3 := newFakeOutbound("node-3", realDial)
	mgr := newFakeOutboundManager(n1, n2, n3)
	ctx, history := newTestGroupContext(t, mgr)
	logger := log.NewNOPFactory().NewLogger("fallback-test")

	raw, err := group.NewFallback(ctx, nil, logger, "fb", group.FallbackOutboundOptions{
		Outbounds: []string{"node-1", "node-2", "node-3"},
		URL:       probeSrv.URL,
	})
	require.NoError(t, err)
	fb := raw.(*group.Fallback)

	scope := adapter.NewScope(ctx, logger)
	require.NoError(t, fb.Start(adapter.StartStateStart, scope))
	require.NoError(t, fb.Start(adapter.StartStateStarted, scope))
	defer func() { assert.NoError(t, scope.Close()) }()

	// Wait briefly for PostStart probe or trigger forced check with node-1 down.
	n1.failDial.Store(true)
	require.Eventually(t, func() bool {
		delays, testErr := fb.URLTest(context.Background())
		return testErr == nil && len(delays) > 0
	}, 3*time.Second, 20*time.Millisecond)
	assert.Equal(t, "node-2", fb.Selected(N.NetworkTCP).Tag())

	// If node-2 fails during dial, Fallback retries node-3 in the same DialContext call,
	// invalidates node-2, promotes node-3, and increments FallbackCount.
	n2.failDial.Store(true)
	conn, dialErr := fb.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr(probeSrv.Listener.Addr().String()))
	require.NoError(t, dialErr)
	_ = conn.Close()
	assert.Nil(t, history.LoadURLTestHistory("node-2"))
	assert.Equal(t, "node-3", fb.Selected(N.NetworkTCP).Tag())
	assert.Equal(t, uint64(2), fb.FallbackCount())

	// Once node-1 recovers and InterfaceUpdated runs, priority order restores node-1 without incrementing FallbackCount.
	n1.failDial.Store(false)
	fb.InterfaceUpdated(context.Background())
	require.Eventually(t, func() bool {
		return fb.Selected(N.NetworkTCP).Tag() == "node-1"
	}, 3*time.Second, 20*time.Millisecond)
	assert.Equal(t, uint64(2), fb.FallbackCount())
}

type fakePacketOutbound struct {
	*fakeOutbound
	failListen atomic.Bool
	listenFn   func(ctx context.Context, dst M.Socksaddr) (net.PacketConn, error)
	listened   atomic.Int64
}

func (f *fakePacketOutbound) ListenPacket(ctx context.Context, dst M.Socksaddr) (net.PacketConn, error) {
	f.listened.Add(1)
	if f.failListen.Load() {
		return nil, errors.New("listen packet failed")
	}
	if f.listenFn != nil {
		return f.listenFn(ctx, dst)
	}
	return net.ListenPacket("udp", "127.0.0.1:0")
}

func TestFallbackInCallRetryTimeoutAndCounter(t *testing.T) {
	t.Run("DialContext falls back on fallback_timeout before URLTest completes", func(t *testing.T) {
		n1 := newFakeOutbound("primary", func(ctx context.Context, _ string, _ M.Socksaddr) (net.Conn, error) {
			<-ctx.Done()
			return nil, ctx.Err()
		})
		n2 := newFakeOutbound("backup", nil)
		n2.usePipe.Store(true)

		mgr := newFakeOutboundManager(n1, n2)
		ctx, _ := newTestGroupContext(t, mgr)
		logger := log.NewNOPFactory().NewLogger("fallback-timeout")

		raw, err := group.NewFallback(ctx, nil, logger, "fb-timeout", group.FallbackOutboundOptions{
			Outbounds:       []string{"primary", "backup"},
			FallbackTimeout: 80 * 1e6, // 80ms
		})
		require.NoError(t, err)
		fb := raw.(*group.Fallback)

		scope := adapter.NewScope(ctx, logger)
		require.NoError(t, fb.Start(adapter.StartStateStart, scope))

		start := time.Now()
		conn, err := fb.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr("127.0.0.1:443"))
		require.NoError(t, err)
		_ = conn.Close()
		assert.Less(t, time.Since(start), 2*time.Second)
		assert.Equal(t, int64(1), n1.dialed.Load())
		assert.Equal(t, int64(1), n2.dialed.Load())
		assert.Equal(t, "backup", fb.Selected(N.NetworkTCP).Tag())
		assert.Equal(t, "backup", fb.Selected(N.NetworkUDP).Tag())
		assert.Equal(t, uint64(1), fb.FallbackCount())

		// Subsequent dial goes straight to promoted backup without stalling on dead primary.
		conn2, err := fb.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr("127.0.0.1:443"))
		require.NoError(t, err)
		_ = conn2.Close()
		assert.Equal(t, int64(1), n1.dialed.Load())
		assert.Equal(t, int64(2), n2.dialed.Load())
	})

	t.Run("ListenPacket retries next member on error and timeout", func(t *testing.T) {
		p1 := &fakePacketOutbound{
			fakeOutbound: newFakeOutbound("udp-primary", nil),
			listenFn: func(ctx context.Context, _ M.Socksaddr) (net.PacketConn, error) {
				<-ctx.Done()
				return nil, ctx.Err()
			},
		}
		p2 := &fakePacketOutbound{fakeOutbound: newFakeOutbound("udp-backup", nil)}

		mgr := newFakeOutboundManager(p1, p2)
		ctx, _ := newTestGroupContext(t, mgr)
		logger := log.NewNOPFactory().NewLogger("fallback-udp")

		raw, err := group.NewFallback(ctx, nil, logger, "fb-udp", group.FallbackOutboundOptions{
			Outbounds:       []string{"udp-primary", "udp-backup"},
			FallbackTimeout: 60 * 1e6, // 60ms
		})
		require.NoError(t, err)
		fb := raw.(*group.Fallback)

		scope := adapter.NewScope(ctx, logger)
		require.NoError(t, fb.Start(adapter.StartStateStart, scope))

		pc, err := fb.ListenPacket(context.Background(), M.ParseSocksaddr("1.1.1.1:53"))
		require.NoError(t, err)
		_ = pc.Close()
		assert.Equal(t, int64(1), p1.listened.Load())
		assert.Equal(t, int64(1), p2.listened.Load())
		assert.Equal(t, "udp-backup", fb.Selected(N.NetworkUDP).Tag())
		assert.Equal(t, uint64(1), fb.FallbackCount())
	})

	t.Run("parent context cancel stops fallback without deleting history", func(t *testing.T) {
		n1 := newFakeOutbound("primary", func(ctx context.Context, _ string, _ M.Socksaddr) (net.Conn, error) {
			<-ctx.Done()
			return nil, ctx.Err()
		})
		n2 := newFakeOutbound("backup", nil)
		n2.usePipe.Store(true)

		mgr := newFakeOutboundManager(n1, n2)
		ctx, history := newTestGroupContext(t, mgr)
		history.StoreURLTestHistory("primary", &adapter.URLTestHistory{Time: time.Now(), Delay: 10})
		logger := log.NewNOPFactory().NewLogger("fallback-cancel")

		raw, err := group.NewFallback(ctx, nil, logger, "fb-cancel", group.FallbackOutboundOptions{
			Outbounds:       []string{"primary", "backup"},
			FallbackTimeout: 5 * 1e9,
		})
		require.NoError(t, err)
		fb := raw.(*group.Fallback)
		scope := adapter.NewScope(ctx, logger)
		require.NoError(t, fb.Start(adapter.StartStateStart, scope))

		dialCtx, cancel := context.WithTimeout(context.Background(), 40*time.Millisecond)
		defer cancel()
		_, err = fb.DialContext(dialCtx, N.NetworkTCP, M.ParseSocksaddr("127.0.0.1:443"))
		require.ErrorIs(t, err, context.DeadlineExceeded)
		assert.Equal(t, int64(0), n2.dialed.Load())
		assert.NotNil(t, history.LoadURLTestHistory("primary"))
		assert.Equal(t, uint64(0), fb.FallbackCount())
	})

	t.Run("rejects negative fallback_timeout", func(t *testing.T) {
		ctx, _ := newTestGroupContext(t, newFakeOutboundManager())
		logger := log.NewNOPFactory().NewLogger("fallback-neg")
		_, err := group.NewFallback(ctx, nil, logger, "bad-timeout", group.FallbackOutboundOptions{
			Outbounds:       []string{"a"},
			FallbackTimeout: -1,
		})
		require.Error(t, err)
	})

	t.Run("recovers back to higher-priority member in-call when backup times out without incrementing FallbackCount", func(t *testing.T) {
		primaryBlock := atomic.Bool{}
		backupBlock := atomic.Bool{}

		primary := newFakeOutbound("primary", func(ctx context.Context, _ string, _ M.Socksaddr) (net.Conn, error) {
			if primaryBlock.Load() {
				<-ctx.Done()
				return nil, ctx.Err()
			}
			c1, c2 := net.Pipe()
			_ = c2.Close()
			return c1, nil
		})
		backup := newFakeOutbound("backup", func(ctx context.Context, _ string, _ M.Socksaddr) (net.Conn, error) {
			if backupBlock.Load() {
				<-ctx.Done()
				return nil, ctx.Err()
			}
			c1, c2 := net.Pipe()
			_ = c2.Close()
			return c1, nil
		})

		mgr := newFakeOutboundManager(primary, backup)
		ctx, _ := newTestGroupContext(t, mgr)
		logger := log.NewNOPFactory().NewLogger("fallback-recover")

		raw, err := group.NewFallback(ctx, nil, logger, "fb-recover", group.FallbackOutboundOptions{
			Outbounds:       []string{"primary", "backup"},
			FallbackTimeout: 60 * 1e6, // 60ms
		})
		require.NoError(t, err)
		fb := raw.(*group.Fallback)
		scope := adapter.NewScope(ctx, logger)
		require.NoError(t, fb.Start(adapter.StartStateStart, scope))

		// Step 1: primary hangs -> fails over to backup; FallbackCount becomes 1.
		primaryBlock.Store(true)
		conn, err := fb.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr("127.0.0.1:443"))
		require.NoError(t, err)
		_ = conn.Close()
		assert.Equal(t, "backup", fb.Selected(N.NetworkTCP).Tag())
		assert.Equal(t, uint64(1), fb.FallbackCount())

		// Step 2: primary recovers while backup hangs before next periodic probe ->
		// backup times out via fallback_timeout and same DialContext recovers to primary without incrementing FallbackCount.
		primaryBlock.Store(false)
		backupBlock.Store(true)
		start := time.Now()
		conn2, err := fb.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr("127.0.0.1:443"))
		require.NoError(t, err)
		_ = conn2.Close()
		assert.Less(t, time.Since(start), 2*time.Second)
		assert.Equal(t, "primary", fb.Selected(N.NetworkTCP).Tag())
		assert.Equal(t, "primary", fb.Selected(N.NetworkUDP).Tag())
		assert.Equal(t, uint64(1), fb.FallbackCount())
	})

	t.Run("three-member fallback tries lower priority before wrapping back to recovered primary", func(t *testing.T) {
		a := newFakeOutbound("node-a", nil)
		b := newFakeOutbound("node-b", nil)
		c := newFakeOutbound("node-c", nil)
		a.usePipe.Store(true)
		b.usePipe.Store(true)
		c.usePipe.Store(true)

		mgr := newFakeOutboundManager(a, b, c)
		ctx, history := newTestGroupContext(t, mgr)
		// Initially only node-b is marked healthy so selected is node-b.
		history.StoreURLTestHistory("node-b", &adapter.URLTestHistory{Time: time.Now(), Delay: 20})

		logger := log.NewNOPFactory().NewLogger("fallback-3way")
		raw, err := group.NewFallback(ctx, nil, logger, "fb-3way", group.FallbackOutboundOptions{
			Outbounds: []string{"node-a", "node-b", "node-c"},
		})
		require.NoError(t, err)
		fb := raw.(*group.Fallback)
		scope := adapter.NewScope(ctx, logger)
		require.NoError(t, fb.Start(adapter.StartStateStart, scope))
		assert.Equal(t, "node-b", fb.Selected(N.NetworkTCP).Tag())

		// Both node-b and node-c fail while node-a has recovered -> tries b, then c, then succeeds on a.
		b.failDial.Store(true)
		c.failDial.Store(true)
		conn, err := fb.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr("127.0.0.1:443"))
		require.NoError(t, err)
		_ = conn.Close()
		assert.Equal(t, int64(1), b.dialed.Load())
		assert.Equal(t, int64(1), c.dialed.Load())
		assert.Equal(t, int64(1), a.dialed.Load())
		assert.Equal(t, "node-a", fb.Selected(N.NetworkTCP).Tag())
		assert.Equal(t, uint64(0), fb.FallbackCount())
	})
}

func TestLoadBalanceRoundRobinAndConsistentHashing(t *testing.T) {
	probeSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer probeSrv.Close()

	realDial := func(ctx context.Context, network string, dst M.Socksaddr) (net.Conn, error) {
		var d net.Dialer
		return d.DialContext(ctx, network, dst.String())
	}

	t.Run("round-robin excludes unhealthy nodes and distributes sequentially", func(t *testing.T) {
		n1 := newFakeOutbound("n1", realDial)
		n2 := newFakeOutbound("n2", realDial)
		n3 := newFakeOutbound("n3", realDial)
		n2.failDial.Store(true)

		mgr := newFakeOutboundManager(n1, n2, n3)
		ctx, _ := newTestGroupContext(t, mgr)
		logger := log.NewNOPFactory().NewLogger("lb-rr")

		raw, err := group.NewLoadBalance(ctx, nil, logger, "lb", group.LoadBalanceOutboundOptions{
			Outbounds: []string{"n1", "n2", "n3"},
			URL:       probeSrv.URL,
			Strategy:  group.StrategyRoundRobin,
		})
		require.NoError(t, err)
		lb := raw.(*group.LoadBalance)

		scope := adapter.NewScope(ctx, logger)
		require.NoError(t, lb.Start(adapter.StartStateStart, scope))
		require.NoError(t, lb.Start(adapter.StartStateStarted, scope))
		defer func() { assert.NoError(t, scope.Close()) }()

		require.Eventually(t, func() bool {
			delays, testErr := lb.URLTest(context.Background())
			return testErr == nil && len(delays) == 2
		}, 3*time.Second, 20*time.Millisecond)

		n1.dialed.Store(0)
		n2.dialed.Store(0)
		n3.dialed.Store(0)
		n1.usePipe.Store(true)
		n3.usePipe.Store(true)

		for range 4 {
			conn, dialErr := lb.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr("127.0.0.1:443"))
			require.NoError(t, dialErr)
			_ = conn.Close()
		}
		assert.Equal(t, int64(2), n1.dialed.Load())
		assert.Equal(t, int64(0), n2.dialed.Load())
		assert.Equal(t, int64(2), n3.dialed.Load())
	})

	t.Run("consistent-hashing maps identical destination to same healthy node", func(t *testing.T) {
		n1 := newFakeOutbound("n1", nil)
		n2 := newFakeOutbound("n2", nil)
		n3 := newFakeOutbound("n3", nil)
		mgr := newFakeOutboundManager(n1, n2, n3)
		ctx, history := newTestGroupContext(t, mgr)
		now := time.Now()
		for _, tag := range []string{"n1", "n2", "n3"} {
			history.StoreURLTestHistory(tag, &adapter.URLTestHistory{Time: now, Delay: 20})
		}

		logger := log.NewNOPFactory().NewLogger("lb-hash")
		raw, err := group.NewLoadBalance(ctx, nil, logger, "lb-hash", group.LoadBalanceOutboundOptions{
			Outbounds: []string{"n1", "n2", "n3"},
			Strategy:  group.StrategyConsistentHashing,
		})
		require.NoError(t, err)
		lb := raw.(*group.LoadBalance)

		scope := adapter.NewScope(ctx, logger)
		require.NoError(t, lb.Start(adapter.StartStateStart, scope))

		dst := M.ParseSocksaddr("api.example.com:443")
		for range 5 {
			conn, dialErr := lb.DialContext(context.Background(), N.NetworkTCP, dst)
			require.NoError(t, dialErr)
			_ = conn.Close()
		}
		totalDials := n1.dialed.Load() + n2.dialed.Load() + n3.dialed.Load()
		assert.Equal(t, int64(5), totalDials)
		var activeNodes int
		for _, n := range []*fakeOutbound{n1, n2, n3} {
			if n.dialed.Load() > 0 {
				activeNodes++
				assert.Equal(t, int64(5), n.dialed.Load())
			}
		}
		assert.Equal(t, 1, activeNodes)
	})

	t.Run("rejects invalid strategy and duplicate tags", func(t *testing.T) {
		ctx, _ := newTestGroupContext(t, newFakeOutboundManager())
		logger := log.NewNOPFactory().NewLogger("lb-err")

		_, err := group.NewLoadBalance(ctx, nil, logger, "bad", group.LoadBalanceOutboundOptions{
			Outbounds: []string{"a"},
			Strategy:  "random-invalid",
		})
		require.Error(t, err)

		_, err = group.NewFallback(ctx, nil, logger, "dup", group.FallbackOutboundOptions{
			Outbounds: []string{"a", "a"},
		})
		require.Error(t, err)
	})
}

type sessionAwareFakeOutbound struct {
	*fakeOutbound
	activeSession atomic.Bool
}

func (s *sessionAwareFakeOutbound) HasActiveSession() bool {
	return s.activeSession.Load()
}

func TestFallbackCircuitBreakerAndErrorClassification(t *testing.T) {
	t.Run("target dial error does not count toward circuit breaker or dial backup", func(t *testing.T) {
		primary := newFakeOutbound("edge::tsubasa", func(context.Context, string, M.Socksaddr) (net.Conn, error) {
			return nil, group.WrapTargetDialError(syscall.ECONNREFUSED)
		})
		backup := newFakeOutbound("edge::anytls", nil)
		backup.usePipe.Store(true)

		mgr := newFakeOutboundManager(primary, backup)
		ctx, history := newTestGroupContext(t, mgr)
		history.StoreURLTestHistory(primary.Tag(), &adapter.URLTestHistory{Time: time.Now(), Delay: 15})
		logger := log.NewNOPFactory().NewLogger("fb-target-err")

		raw, err := group.NewFallback(ctx, nil, logger, "edge", group.FallbackOutboundOptions{
			Outbounds:       []string{primary.Tag(), backup.Tag()},
			FallbackTimeout: badoption.Duration(80 * time.Millisecond),
		})
		require.NoError(t, err)
		fb := raw.(*group.Fallback)
		scope := adapter.NewScope(ctx, logger)
		require.NoError(t, fb.Start(adapter.StartStateStart, scope))

		for range 5 {
			_, dialErr := fb.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr("198.51.100.10:9999"))
			require.Error(t, dialErr)
			assert.True(t, group.IsTargetDialError(dialErr))
			assert.ErrorIs(t, dialErr, syscall.ECONNREFUSED)
		}

		assert.Equal(t, int64(5), primary.dialed.Load())
		assert.Equal(t, int64(0), backup.dialed.Load())
		assert.Equal(t, primary.Tag(), fb.Selected(N.NetworkTCP).Tag())
		assert.NotNil(t, history.LoadURLTestHistory(primary.Tag()))
		assert.Equal(t, uint64(0), fb.FallbackCount())
	})

	t.Run("transient timeouts fall back per-flow and reset on primary success", func(t *testing.T) {
		var primaryHang atomic.Bool
		primary := newFakeOutbound("edge::tsubasa", func(ctx context.Context, _ string, _ M.Socksaddr) (net.Conn, error) {
			if primaryHang.Load() {
				<-ctx.Done()
				return nil, ctx.Err()
			}
			c1, c2 := net.Pipe()
			_ = c2.Close()
			return c1, nil
		})
		backup := newFakeOutbound("edge::anytls", nil)
		backup.usePipe.Store(true)

		mgr := newFakeOutboundManager(primary, backup)
		ctx, history := newTestGroupContext(t, mgr)
		history.StoreURLTestHistory(primary.Tag(), &adapter.URLTestHistory{Time: time.Now(), Delay: 20})
		logger := log.NewNOPFactory().NewLogger("fb-transient")

		raw, err := group.NewFallback(ctx, nil, logger, "edge", group.FallbackOutboundOptions{
			Outbounds:       []string{primary.Tag(), backup.Tag()},
			FallbackTimeout: badoption.Duration(40 * time.Millisecond),
		})
		require.NoError(t, err)
		fb := raw.(*group.Fallback)
		scope := adapter.NewScope(ctx, logger)
		require.NoError(t, fb.Start(adapter.StartStateStart, scope))

		// Two timeouts stay below default internal threshold (3): served by backup without global demotion.
		primaryHang.Store(true)
		for range 2 {
			conn, derr := fb.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr("127.0.0.1:443"))
			require.NoError(t, derr)
			_ = conn.Close()
			assert.Equal(t, primary.Tag(), fb.Selected(N.NetworkTCP).Tag())
			assert.NotNil(t, history.LoadURLTestHistory(primary.Tag()))
			assert.Equal(t, uint64(0), fb.FallbackCount())
		}
		assert.Equal(t, int64(2), backup.dialed.Load())

		// A successful primary dial resets consecutive failure streak.
		primaryHang.Store(false)
		conn, err := fb.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr("127.0.0.1:443"))
		require.NoError(t, err)
		_ = conn.Close()
		assert.Equal(t, int64(2), backup.dialed.Load())

		// Two more timeouts still do not trigger global downgrade.
		primaryHang.Store(true)
		for range 2 {
			c, derr := fb.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr("127.0.0.1:443"))
			require.NoError(t, derr)
			_ = c.Close()
			assert.Equal(t, primary.Tag(), fb.Selected(N.NetworkTCP).Tag())
			assert.Equal(t, uint64(0), fb.FallbackCount())
		}

		// Third consecutive timeout within window trips global downgrade to backup.
		c, err := fb.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr("127.0.0.1:443"))
		require.NoError(t, err)
		_ = c.Close()
		assert.Equal(t, backup.Tag(), fb.Selected(N.NetworkTCP).Tag())
		assert.Equal(t, backup.Tag(), fb.Selected(N.NetworkUDP).Tag())
		assert.Nil(t, history.LoadURLTestHistory(primary.Tag()))
		assert.Equal(t, uint64(1), fb.FallbackCount())

		// Subsequent dial routes directly to backup without probing demoted primary.
		prevPrimaryDials := primary.dialed.Load()
		c2, err := fb.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr("127.0.0.1:443"))
		require.NoError(t, err)
		_ = c2.Close()
		assert.Equal(t, prevPrimaryDials, primary.dialed.Load())
	})

	t.Run("cold-start blackholed internal primary fails over immediately while active session is protected", func(t *testing.T) {
		for _, tc := range []struct {
			name            string
			hasActiveSess   bool
			wantSelectedTag string
			wantFBCount     uint64
		}{
			{
				name:            "cold-start blackhole fails over on first attempt",
				hasActiveSess:   false,
				wantSelectedTag: "node::anytls",
				wantFBCount:     1,
			},
			{
				name:            "active session suppresses global downgrade on single timeout",
				hasActiveSess:   true,
				wantSelectedTag: "node::tsubasa",
				wantFBCount:     0,
			},
		} {
			t.Run(tc.name, func(t *testing.T) {
				primary := &sessionAwareFakeOutbound{
					fakeOutbound: newFakeOutbound("node::tsubasa", func(ctx context.Context, _ string, _ M.Socksaddr) (net.Conn, error) {
						<-ctx.Done()
						return nil, ctx.Err()
					}),
				}
				primary.activeSession.Store(tc.hasActiveSess)
				backup := newFakeOutbound("node::anytls", nil)
				backup.usePipe.Store(true)

				mgr := newFakeOutboundManager(primary, backup)
				ctx, _ := newTestGroupContext(t, mgr)
				logger := log.NewNOPFactory().NewLogger("fb-session-state")

				raw, err := group.NewFallback(ctx, nil, logger, "node", group.FallbackOutboundOptions{
					Outbounds:       []string{primary.Tag(), backup.Tag()},
					FallbackTimeout: badoption.Duration(40 * time.Millisecond),
				})
				require.NoError(t, err)
				fb := raw.(*group.Fallback)
				scope := adapter.NewScope(ctx, logger)
				require.NoError(t, fb.Start(adapter.StartStateStart, scope))

				c, err := fb.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr("127.0.0.1:443"))
				require.NoError(t, err)
				_ = c.Close()

				assert.Equal(t, tc.wantSelectedTag, fb.Selected(N.NetworkTCP).Tag())
				assert.Equal(t, tc.wantFBCount, fb.FallbackCount())
			})
		}
	})

	t.Run("ListenPacket applies target error bypass and consecutive failure threshold", func(t *testing.T) {
		var returnTargetErr atomic.Bool
		p1 := &fakePacketOutbound{
			fakeOutbound: newFakeOutbound("udp::tsubasa", nil),
			listenFn: func(ctx context.Context, _ M.Socksaddr) (net.PacketConn, error) {
				if returnTargetErr.Load() {
					return nil, group.WrapTargetDialError(syscall.EHOSTUNREACH)
				}
				<-ctx.Done()
				return nil, ctx.Err()
			},
		}
		p2 := &fakePacketOutbound{fakeOutbound: newFakeOutbound("udp::anytls", nil)}

		mgr := newFakeOutboundManager(p1, p2)
		ctx, history := newTestGroupContext(t, mgr)
		history.StoreURLTestHistory(p1.Tag(), &adapter.URLTestHistory{Time: time.Now(), Delay: 12})
		logger := log.NewNOPFactory().NewLogger("fb-udp-cb")

		raw, err := group.NewFallback(ctx, nil, logger, "udp", group.FallbackOutboundOptions{
			Outbounds:       []string{p1.Tag(), p2.Tag()},
			FallbackTimeout: badoption.Duration(40 * time.Millisecond),
		})
		require.NoError(t, err)
		fb := raw.(*group.Fallback)
		scope := adapter.NewScope(ctx, logger)
		require.NoError(t, fb.Start(adapter.StartStateStart, scope))

		// Target error returns directly without hitting backup or incrementing failure counter.
		returnTargetErr.Store(true)
		_, err = fb.ListenPacket(context.Background(), M.ParseSocksaddr("1.1.1.1:53"))
		require.ErrorIs(t, err, syscall.EHOSTUNREACH)
		assert.Equal(t, int64(0), p2.listened.Load())
		assert.Equal(t, uint64(0), fb.FallbackCount())

		// First two tunnel timeouts fall back per-flow only.
		returnTargetErr.Store(false)
		for range 2 {
			pc, lerr := fb.ListenPacket(context.Background(), M.ParseSocksaddr("1.1.1.1:53"))
			require.NoError(t, lerr)
			_ = pc.Close()
			assert.Equal(t, p1.Tag(), fb.Selected(N.NetworkUDP).Tag())
			assert.Equal(t, uint64(0), fb.FallbackCount())
		}

		// Third consecutive timeout promotes backup.
		pc, err := fb.ListenPacket(context.Background(), M.ParseSocksaddr("1.1.1.1:53"))
		require.NoError(t, err)
		_ = pc.Close()
		assert.Equal(t, p2.Tag(), fb.Selected(N.NetworkUDP).Tag())
		assert.Equal(t, uint64(1), fb.FallbackCount())
	})
}
