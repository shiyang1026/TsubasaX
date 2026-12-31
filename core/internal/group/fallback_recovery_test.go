package group

import (
	"context"
	"errors"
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
	"github.com/sagernet/sing/common/json/badoption"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"
	"github.com/sagernet/sing/service/pause"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

type recoveryStubOutbound struct {
	outbound.Adapter
	dialed atomic.Int64
	dialFn func(ctx context.Context, network string, dst M.Socksaddr) (net.Conn, error)
}

func newRecoveryStubOutbound(tag string, dialFn func(context.Context, string, M.Socksaddr) (net.Conn, error)) *recoveryStubOutbound {
	return &recoveryStubOutbound{
		Adapter: outbound.NewAdapter("stub", tag, []string{N.NetworkTCP, N.NetworkUDP}, nil),
		dialFn:  dialFn,
	}
}

func (o *recoveryStubOutbound) DialContext(ctx context.Context, network string, dst M.Socksaddr) (net.Conn, error) {
	o.dialed.Add(1)
	if o.dialFn != nil {
		return o.dialFn(ctx, network, dst)
	}
	c1, c2 := net.Pipe()
	_ = c2.Close()
	return c1, nil
}

func (o *recoveryStubOutbound) ListenPacket(context.Context, M.Socksaddr) (net.PacketConn, error) {
	return nil, errors.New("unsupported")
}

func newInternalTestContext(obs ...adapter.Outbound) (context.Context, *urltest.HistoryStorage) {
	items := make(map[string]adapter.Outbound, len(obs))
	for _, ob := range obs {
		items[ob.Tag()] = ob
	}
	mgr := &stubOutMgr{items: items, order: obs}
	ctx := service.ContextWithDefaultRegistry(context.Background())
	history := urltest.NewHistoryStorage()
	ctx = service.ContextWithPtr(ctx, history)
	ctx = service.ContextWith[adapter.OutboundManager](ctx, mgr)
	return ctx, history
}

func TestFallbackSlidingWindowExpiration(t *testing.T) {
	primary := newRecoveryStubOutbound("edge::tsubasa", func(context.Context, string, M.Socksaddr) (net.Conn, error) {
		return nil, errors.New("transient tunnel failure")
	})
	backup := newRecoveryStubOutbound("edge::anytls", nil)

	ctx, history := newInternalTestContext(primary, backup)
	history.StoreURLTestHistory(primary.Tag(), &adapter.URLTestHistory{Time: time.Now(), Delay: 10})
	logger := log.NewNOPFactory().NewLogger("fb-window")

	raw, err := NewFallback(ctx, nil, logger, "edge", FallbackOutboundOptions{
		Outbounds: []string{primary.Tag(), backup.Tag()},
	})
	require.NoError(t, err)
	fb := raw.(*Fallback)
	fb.failureWindow = 80 * time.Millisecond

	scope := adapter.NewScope(ctx, logger)
	require.NoError(t, fb.Start(adapter.StartStateStart, scope))

	for range 2 {
		c, derr := fb.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr("127.0.0.1:443"))
		require.NoError(t, derr)
		_ = c.Close()
	}
	assert.Equal(t, primary.Tag(), fb.Selected(N.NetworkTCP).Tag())
	assert.Equal(t, uint64(0), fb.FallbackCount())

	time.Sleep(110 * time.Millisecond)

	for range 2 {
		c, derr := fb.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr("127.0.0.1:443"))
		require.NoError(t, derr)
		_ = c.Close()
	}
	assert.Equal(t, primary.Tag(), fb.Selected(N.NetworkTCP).Tag())
	assert.Equal(t, uint64(0), fb.FallbackCount())
}

func TestFallbackFastRecoveryExponentialBackoff(t *testing.T) {
	probeSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer probeSrv.Close()

	var (
		probeTimesMu sync.Mutex
		probeTimes   []time.Time
		primaryDown  atomic.Bool
	)
	realDial := func(ctx context.Context, network string, dst M.Socksaddr) (net.Conn, error) {
		var d net.Dialer
		return d.DialContext(ctx, network, dst.String())
	}

	primary := newRecoveryStubOutbound("fast::tsubasa", func(ctx context.Context, network string, dst M.Socksaddr) (net.Conn, error) {
		probeTimesMu.Lock()
		probeTimes = append(probeTimes, time.Now())
		probeTimesMu.Unlock()
		if primaryDown.Load() {
			return nil, errors.New("udp tunnel unreachable")
		}
		return realDial(ctx, network, dst)
	})
	backup := newRecoveryStubOutbound("fast::anytls", realDial)

	ctx, history := newInternalTestContext(primary, backup)
	history.StoreURLTestHistory(backup.Tag(), &adapter.URLTestHistory{Time: time.Now(), Delay: 20})
	logger := log.NewNOPFactory().NewLogger("fb-recovery-backoff")

	raw, err := NewFallback(ctx, nil, logger, "fast", FallbackOutboundOptions{
		Outbounds:   []string{primary.Tag(), backup.Tag()},
		URL:         probeSrv.URL,
		Interval:    badoption.Duration(240 * time.Millisecond),
		IdleTimeout: badoption.Duration(5 * time.Second),
	})
	require.NoError(t, err)
	fb := raw.(*Fallback)
	fb.recoveryInitial = 40 * time.Millisecond

	primaryDown.Store(true)
	scope := adapter.NewScope(ctx, logger)
	require.NoError(t, fb.Start(adapter.StartStateStart, scope))
	require.Equal(t, backup.Tag(), fb.Selected(N.NetworkTCP).Tag())

	probeTimesMu.Lock()
	probeTimes = nil
	probeTimesMu.Unlock()

	require.NoError(t, fb.Start(adapter.StartStateStarted, scope))
	defer func() { assert.NoError(t, scope.Close()) }()

	require.Eventually(t, func() bool {
		probeTimesMu.Lock()
		defer probeTimesMu.Unlock()
		return len(probeTimes) >= 4
	}, 2*time.Second, 15*time.Millisecond)

	probeTimesMu.Lock()
	captured := append([]time.Time(nil), probeTimes...)
	probeTimesMu.Unlock()
	require.GreaterOrEqual(t, len(captured), 3)
	last := len(captured) - 1
	gapLatest := captured[last].Sub(captured[last-1])
	gapPrev := captured[last-1].Sub(captured[last-2])
	assert.Greater(t, gapLatest, gapPrev, "expected exponential backoff growth (prev=%v, latest=%v)", gapPrev, gapLatest)

	fbCountBeforeRecover := fb.FallbackCount()
	primaryDown.Store(false)
	require.Eventually(t, func() bool {
		return fb.Selected(N.NetworkTCP).Tag() == primary.Tag() &&
			fb.Selected(N.NetworkUDP).Tag() == primary.Tag()
	}, 2*time.Second, 15*time.Millisecond)
	assert.Equal(t, fbCountBeforeRecover, fb.FallbackCount())

	// Degrade a second time and confirm backoff reset to initial ~40ms rather than staying at the 240ms cap.
	primaryDown.Store(true)
	history.DeleteURLTestHistory(primary.Tag())
	fb.PerformUpdateCheck()
	require.Equal(t, backup.Tag(), fb.Selected(N.NetworkTCP).Tag())

	primaryDown.Store(false)
	recoverStart := time.Now()
	require.Eventually(t, func() bool {
		return fb.Selected(N.NetworkTCP).Tag() == primary.Tag()
	}, 180*time.Millisecond, 10*time.Millisecond, "recovery backoff must reset to initial duration after previous recovery")
	assert.Less(t, time.Since(recoverStart), 180*time.Millisecond)
}

func TestFallbackRecoveryRespectsPauseAndConcurrentAccess(t *testing.T) {
	probeSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer probeSrv.Close()

	var primaryDown atomic.Bool
	realDial := func(ctx context.Context, network string, dst M.Socksaddr) (net.Conn, error) {
		var d net.Dialer
		return d.DialContext(ctx, network, dst.String())
	}

	primary := newRecoveryStubOutbound("paused::tsubasa", func(ctx context.Context, network string, dst M.Socksaddr) (net.Conn, error) {
		if primaryDown.Load() {
			return nil, errors.New("tunnel down")
		}
		return realDial(ctx, network, dst)
	})
	backup := newRecoveryStubOutbound("paused::anytls", realDial)

	ctx, history := newInternalTestContext(primary, backup)
	ctx = pause.WithDefaultManager(ctx)
	pauseMgr := service.FromContext[pause.Manager](ctx)
	require.NotNil(t, pauseMgr)

	history.StoreURLTestHistory(backup.Tag(), &adapter.URLTestHistory{Time: time.Now(), Delay: 15})
	logger := log.NewNOPFactory().NewLogger("fb-pause")

	raw, err := NewFallback(ctx, nil, logger, "paused", FallbackOutboundOptions{
		Outbounds:       []string{primary.Tag(), backup.Tag()},
		URL:             probeSrv.URL,
		Interval:        badoption.Duration(5 * time.Second),
		IdleTimeout:     badoption.Duration(30 * time.Second),
		FallbackTimeout: badoption.Duration(30 * time.Millisecond),
	})
	require.NoError(t, err)
	fb := raw.(*Fallback)
	fb.recoveryInitial = 35 * time.Millisecond

	pauseMgr.DevicePause()
	primaryDown.Store(false)
	scope := adapter.NewScope(ctx, logger)
	require.NoError(t, fb.Start(adapter.StartStateStart, scope))
	require.Equal(t, backup.Tag(), fb.Selected(N.NetworkTCP).Tag())
	require.NoError(t, fb.Start(adapter.StartStateStarted, scope))
	defer func() { assert.NoError(t, scope.Close()) }()

	time.Sleep(50 * time.Millisecond)
	history.DeleteURLTestHistory(primary.Tag())
	fb.PerformUpdateCheck()
	require.Equal(t, backup.Tag(), fb.Selected(N.NetworkTCP).Tag())
	dialsWhilePausedStart := primary.dialed.Load()
	time.Sleep(150 * time.Millisecond)
	assert.Equal(t, dialsWhilePausedStart, primary.dialed.Load(), "device pause must suppress recovery probes")

	pauseMgr.DeviceWake()
	require.Eventually(t, func() bool {
		return fb.Selected(N.NetworkTCP).Tag() == primary.Tag()
	}, 2*time.Second, 15*time.Millisecond)

	// Concurrent stress under -race: dial, pause/wake, InterfaceUpdated, and failure toggles.
	var wg sync.WaitGroup
	stopCh := make(chan struct{})
	for i := range 6 {
		workerID := i
		wg.Go(func() {
			dst := M.ParseSocksaddr(probeSrv.Listener.Addr().String())
			for {
				select {
				case <-stopCh:
					return
				default:
				}
				switch workerID % 3 {
				case 0:
					c, derr := fb.DialContext(context.Background(), N.NetworkTCP, dst)
					if derr == nil {
						_ = c.Close()
					}
				case 1:
					primaryDown.Store(!primaryDown.Load())
					time.Sleep(5 * time.Millisecond)
				case 2:
					pauseMgr.NetworkPause()
					time.Sleep(5 * time.Millisecond)
					pauseMgr.NetworkWake()
					fb.InterfaceUpdated(context.Background())
					time.Sleep(10 * time.Millisecond)
				}
			}
		})
	}
	time.Sleep(180 * time.Millisecond)
	close(stopCh)
	wg.Wait()
}
