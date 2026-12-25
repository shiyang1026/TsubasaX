package engine

import (
	"context"
	"encoding/json"
	"net"
	"net/http"
	"sync/atomic"
	"time"

	"github.com/sagernet/sing-box/adapter"
	tun "github.com/sagernet/sing-tun"
	"github.com/sagernet/sing/common/bufio"
	N "github.com/sagernet/sing/common/network"
	"golang.org/x/sys/cpu"

	"github.com/shiyang1026/TsubasaX/core/internal/controlapi"
)

const (
	TrafficHistoryRoutePath = "/tsubasax/traffic-history"
	trafficHistoryWindow    = 60
	// 64 power-of-2 slots separate the 60 completed read buckets from the live
	// in-progress second and turn slot indexing into a single bitmask operation.
	trafficRingSlots = 64
	trafficRingMask  = trafficRingSlots - 1

	// Pack [28-bit relative second tag | 36-bit byte counter] into one atomic.Uint64
	// so slot rollover and accumulation happen in a single lock-free CAS without torn reads.
	trafficBytesBits = 36
	trafficBytesMask = (uint64(1) << trafficBytesBits) - 1
	trafficSecMask   = (uint64(1) << (64 - trafficBytesBits)) - 1
	trafficSecHalf   = trafficSecMask >> 1
)

type TrafficHistorySnapshot struct {
	IntervalSeconds int     `json:"interval_seconds"`
	EndUnix         int64   `json:"end_unix"`
	Up              []int64 `json:"up"`
	Down            []int64 `json:"down"`
}

var _ adapter.ConnectionTracker = (*trafficHistoryRing)(nil)

type trafficHistoryRing struct {
	// Read-only / start-once metadata grouped together and padded away from hot atomic arrays.
	startSec        atomic.Int64
	monoSecFunc     func() int64
	wallUnixFunc    func() int64
	uploadCounter   []N.CountFunc
	downloadCounter []N.CountFunc
	flowTracker     tun.FlowTracker

	_    cpu.CacheLinePad
	up   [trafficRingSlots]atomic.Uint64
	_    cpu.CacheLinePad
	down [trafficRingSlots]atomic.Uint64
}

func newTrafficHistoryRing() *trafficHistoryRing {
	return newTrafficHistoryRingWithClocks(nil, nil)
}

func newTrafficHistoryRingWithClocks(monoSecFunc func() int64, wallUnixFunc func() int64) *trafficHistoryRing {
	r := &trafficHistoryRing{
		monoSecFunc:  monoSecFunc,
		wallUnixFunc: wallUnixFunc,
	}
	r.startSec.Store(r.currentMonoSec())
	r.uploadCounter = []N.CountFunc{r.recordUpload}
	r.downloadCounter = []N.CountFunc{r.recordDownload}
	r.flowTracker = &trafficHistoryFlowTracker{ring: r}
	return r
}

func (r *trafficHistoryRing) resetStart() {
	r.startSec.Store(r.currentMonoSec())
}

func (r *trafficHistoryRing) currentMonoSec() int64 {
	if r.monoSecFunc == nil {
		return sleepAwareMonotonicSeconds()
	}
	return r.monoSecFunc()
}

func (r *trafficHistoryRing) currentWallUnix() int64 {
	if r.wallUnixFunc == nil {
		return time.Now().Unix()
	}
	return r.wallUnixFunc()
}

func (r *trafficHistoryRing) recordUpload(n int64) {
	r.addTo(&r.up, n)
}

func (r *trafficHistoryRing) recordDownload(n int64) {
	r.addTo(&r.down, n)
}

func (r *trafficHistoryRing) addTo(buckets *[trafficRingSlots]atomic.Uint64, n int64) {
	if n <= 0 {
		return
	}
	elapsed := r.currentMonoSec() - r.startSec.Load()
	if elapsed < 0 {
		return
	}
	uElapsed := uint64(elapsed)
	addPackedBucket(&buckets[uElapsed&trafficRingMask], uElapsed+1, uint64(n))
}

func addPackedBucket(cell *atomic.Uint64, sec uint64, delta uint64) {
	if delta == 0 {
		return
	}
	delta = min(delta, trafficBytesMask)
	secKey := sec & trafficSecMask
	for {
		old := cell.Load()
		oldSec := old >> trafficBytesBits
		var next uint64
		if old != 0 && oldSec == secKey {
			sum := min((old&trafficBytesMask)+delta, trafficBytesMask)
			next = (secKey << trafficBytesBits) | sum
		} else if old != 0 && ((secKey-oldSec)&trafficSecMask) > trafficSecHalf {
			// Ignore late writes from a preempted goroutine that would regress a newer slot.
			return
		} else {
			next = (secKey << trafficBytesBits) | delta
		}
		if cell.CompareAndSwap(old, next) {
			return
		}
	}
}

// Snapshot returns up to 60 completed 1-second buckets ending at now-1s,
// excluding the currently accumulating second to avoid partial-second rate jitter.
func (r *trafficHistoryRing) Snapshot() TrafficHistorySnapshot {
	nowSec := r.currentMonoSec()
	startSec := r.startSec.Load()
	endUnix := r.currentWallUnix() - 1
	completed := nowSec - startSec
	if completed <= 0 {
		return TrafficHistorySnapshot{
			IntervalSeconds: 1,
			EndUnix:         endUnix,
			Up:              []int64{},
			Down:            []int64{},
		}
	}

	count := int(min(completed, trafficHistoryWindow))
	up := make([]int64, count)
	down := make([]int64, count)
	firstElapsed := completed - int64(count)

	for i := range count {
		rel := firstElapsed + int64(i)
		if rel < 0 {
			continue
		}
		uRel := uint64(rel)
		secKey := (uRel + 1) & trafficSecMask
		slot := uRel & trafficRingMask

		if v := r.up[slot].Load(); v != 0 && (v>>trafficBytesBits) == secKey {
			up[i] = int64(v & trafficBytesMask)
		}
		if v := r.down[slot].Load(); v != 0 && (v>>trafficBytesBits) == secKey {
			down[i] = int64(v & trafficBytesMask)
		}
	}

	return TrafficHistorySnapshot{
		IntervalSeconds: 1,
		EndUnix:         endUnix,
		Up:              up,
		Down:            down,
	}
}

func (r *trafficHistoryRing) RoutedConnection(
	_ context.Context,
	conn net.Conn,
	_ adapter.InboundContext,
	_ adapter.Rule,
	_ adapter.Outbound,
) net.Conn {
	return bufio.NewCounterConn(conn, r.uploadCounter, r.downloadCounter)
}

func (r *trafficHistoryRing) RoutedPacketConnection(
	_ context.Context,
	conn N.PacketConn,
	_ adapter.InboundContext,
	_ adapter.Rule,
	_ adapter.Outbound,
) N.PacketConn {
	return bufio.NewCounterPacketConn(conn, r.uploadCounter, r.downloadCounter)
}

func (r *trafficHistoryRing) RoutedFlow(
	_ context.Context,
	_ adapter.InboundContext,
	_ adapter.Rule,
	_ adapter.Outbound,
) tun.FlowTracker {
	return r.flowTracker
}

type trafficHistoryFlowTracker struct {
	ring *trafficHistoryRing
}

func (t *trafficHistoryFlowTracker) AttachFlow(_ tun.FlowHandle) {}

func (t *trafficHistoryFlowTracker) CountForward(n int) {
	t.ring.recordUpload(int64(n))
}

func (t *trafficHistoryFlowTracker) CountReverse(n int) {
	t.ring.recordDownload(int64(n))
}

func (t *trafficHistoryFlowTracker) FlowEstablished() {}

func (t *trafficHistoryFlowTracker) CloseFlow(_ tun.FlowCloseReason) {}

func trafficHistoryRouteProvider(ring *trafficHistoryRing) controlapi.RouteProvider {
	return func(adapter.OutboundManager) map[string]http.Handler {
		return map[string]http.Handler{
			TrafficHistoryRoutePath: trafficHistoryHandler(ring),
		}
	}
}

func trafficHistoryHandler(ring *trafficHistoryRing) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			w.Header().Set("Allow", http.MethodGet)
			w.Header().Set("Content-Type", "application/json; charset=utf-8")
			w.WriteHeader(http.StatusMethodNotAllowed)
			_ = json.NewEncoder(w).Encode(map[string]string{"message": "method not allowed"})
			return
		}
		var snap TrafficHistorySnapshot
		if ring != nil {
			snap = ring.Snapshot()
		} else {
			snap = TrafficHistorySnapshot{
				IntervalSeconds: 1,
				Up:              []int64{},
				Down:            []int64{},
			}
		}
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_ = json.NewEncoder(w).Encode(snap)
	})
}
