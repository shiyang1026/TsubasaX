package group

import (
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/outbound"
	"github.com/sagernet/sing-box/common/urltest"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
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
