package engine

import (
	"context"
	"encoding/json"
	"io"
	"math"
	"net"
	"net/http"
	"net/http/httptest"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/common/trafficcontrol"
	"github.com/sagernet/sing/common/buf"
	"github.com/sagernet/sing/common/bufio"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/stretchr/testify/require"
)

func TestTrafficHistoryRingBucketingWindowSleepAndNTPJump(t *testing.T) {
	var monoSec atomic.Int64
	var wallUnix atomic.Int64
	monoSec.Store(1000)
	wallUnix.Store(1_700_000_000)
	ring := newTrafficHistoryRingWithClocks(monoSec.Load, wallUnix.Load)

	// Before the first second completes, snapshot has zero completed samples.
	ring.recordUpload(100)
	ring.recordDownload(500)
	snap := ring.Snapshot()
	require.Equal(t, 1, snap.IntervalSeconds)
	require.Empty(t, snap.Up)
	require.Empty(t, snap.Down)

	// Advance 1 second: second 0 is completed; writes into second 1 stay excluded until second 2.
	monoSec.Store(1001)
	wallUnix.Store(1_700_000_001)
	ring.recordUpload(250)
	ring.recordDownload(900)
	snap = ring.Snapshot()
	require.Equal(t, int64(1_700_000_000), snap.EndUnix)
	require.Equal(t, []int64{100}, snap.Up)
	require.Equal(t, []int64{500}, snap.Down)

	// Simulate NTP wall-clock jumping backwards by 120 seconds while monotonic clock keeps advancing.
	monoSec.Store(1002)
	wallUnix.Store(1_699_999_882)
	ring.recordUpload(333)
	ring.recordDownload(777)

	monoSec.Store(1004)
	wallUnix.Store(1_699_999_884)
	snap = ring.Snapshot()
	require.Equal(t, int64(1_699_999_883), snap.EndUnix)
	require.Equal(t, []int64{100, 250, 333, 0}, snap.Up)
	require.Equal(t, []int64{500, 900, 777, 0}, snap.Down)

	// Fill > 64 seconds to verify ring wraparound and isolation between live second and 60th read bucket.
	for offset := int64(4); offset < 90; offset++ {
		monoSec.Store(1000 + offset)
		ring.recordUpload(offset * 10)
		ring.recordDownload(offset * 100)
	}
	// Live write into second 90 must not clobber second 30 (60s earlier) because ring has 64 slots.
	monoSec.Store(1090)
	wallUnix.Store(1_700_000_090)
	ring.recordUpload(999_999)
	ring.recordDownload(888_888)

	snap = ring.Snapshot()
	require.Len(t, snap.Up, 60)
	require.Len(t, snap.Down, 60)
	require.Equal(t, int64(1_700_000_089), snap.EndUnix)
	require.Equal(t, int64(30*10), snap.Up[0])
	require.Equal(t, int64(30*100), snap.Down[0])
	require.Equal(t, int64(89*10), snap.Up[59])
	require.Equal(t, int64(89*100), snap.Down[59])

	// Simulate 30 minutes of iOS sleep (sleep-aware monotonic clock advances across sleep).
	monoSec.Store(1090 + 1800)
	wallUnix.Store(1_700_000_090 + 1800)
	snap = ring.Snapshot()
	require.Len(t, snap.Up, 60)
	for i := range 60 {
		require.Zero(t, snap.Up[i])
		require.Zero(t, snap.Down[i])
	}
}

func TestTrafficHistoryRingConcurrentRaceAndRollover(t *testing.T) {
	var monoSec atomic.Int64
	monoSec.Store(5000)
	ring := newTrafficHistoryRingWithClocks(monoSec.Load, func() int64 { return 1_700_100_000 + monoSec.Load() - 5000 })

	const workers = 8
	const perWorkerPerSec = 500
	const totalSecs = 5

	for s := range int64(totalSecs) {
		monoSec.Store(5000 + s)
		var wg sync.WaitGroup
		wg.Add(workers)
		for range workers {
			go func() {
				defer wg.Done()
				for range perWorkerPerSec {
					ring.recordUpload(10)
					ring.recordDownload(25)
				}
			}()
		}
		_ = ring.Snapshot()
		wg.Wait()
	}

	monoSec.Store(5000 + totalSecs)
	snap := ring.Snapshot()
	require.Len(t, snap.Up, totalSecs)
	require.Len(t, snap.Down, totalSecs)
	for i := range totalSecs {
		require.Equal(t, int64(workers*perWorkerPerSec*10), snap.Up[i])
		require.Equal(t, int64(workers*perWorkerPerSec*25), snap.Down[i])
	}
}

func TestTrafficHistoryRingWraparoundAndSaturationBounds(t *testing.T) {
	var cell atomic.Uint64

	// Zero-byte write must leave empty slot untouched.
	addPackedBucket(&cell, trafficSecMask+1, 0)
	require.Zero(t, cell.Load())

	// Saturation clamp on huge single delta (including > math.MaxUint64 - trafficBytesMask) and cumulative sum.
	addPackedBucket(&cell, 5, math.MaxUint64)
	require.Equal(t, uint64(5), cell.Load()>>trafficBytesBits)
	require.Equal(t, trafficBytesMask, cell.Load()&trafficBytesMask)

	addPackedBucket(&cell, 5, 1024)
	require.Equal(t, trafficBytesMask, cell.Load()&trafficBytesMask)

	// 28-bit secKey wraparound across trafficSecMask -> 0 -> 1, distinguishing written secKey==0 from empty.
	var wrapCell atomic.Uint64
	addPackedBucket(&wrapCell, trafficSecMask, 100)
	require.Equal(t, trafficSecMask, wrapCell.Load()>>trafficBytesBits)
	require.Equal(t, uint64(100), wrapCell.Load()&trafficBytesMask)

	addPackedBucket(&wrapCell, trafficSecMask+1, 250) // secKey == 0
	require.NotZero(t, wrapCell.Load())
	require.Equal(t, uint64(0), wrapCell.Load()>>trafficBytesBits)
	require.Equal(t, uint64(250), wrapCell.Load()&trafficBytesMask)

	// Late preempted write for trafficSecMask after rollover to 0 must be ignored.
	addPackedBucket(&wrapCell, trafficSecMask, 999)
	require.Equal(t, uint64(0), wrapCell.Load()>>trafficBytesBits)
	require.Equal(t, uint64(250), wrapCell.Load()&trafficBytesMask)

	// Advance to secKey == 1 cleanly overwrites secKey == 0.
	addPackedBucket(&wrapCell, trafficSecMask+2, 400)
	require.Equal(t, uint64(1), wrapCell.Load()>>trafficBytesBits)
	require.Equal(t, uint64(400), wrapCell.Load()&trafficBytesMask)
}

func TestTrafficHistoryRingZeroCopyUnwrapWithTrafficControlManager(t *testing.T) {
	var monoSec atomic.Int64
	monoSec.Store(8000)
	ring := newTrafficHistoryRingWithClocks(monoSec.Load, func() int64 { return 1_700_200_000 })
	tm := trafficcontrol.NewManager()

	// Verify bufio.Copy unwraps nested trafficcontrol.Manager + trafficHistoryRing CounterConn cleanly.
	inClient, inServer := net.Pipe()
	outClient, outServer := net.Pipe()
	defer inClient.Close()
	defer inServer.Close()
	defer outClient.Close()
	defer outServer.Close()

	meta := adapter.InboundContext{
		OutboundChain: []adapter.Outbound{&stubOutbound{tag: "direct", otype: "direct"}},
	}
	wrapped := tm.RoutedConnection(context.Background(), inServer, meta, nil, meta.OutboundChain[0])
	wrapped = ring.RoutedConnection(context.Background(), wrapped, meta, nil, meta.OutboundChain[0])

	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		_, _ = bufio.Copy(outClient, wrapped)
		_ = outClient.Close()
	}()
	go func() {
		defer wg.Done()
		_, _ = bufio.Copy(wrapped, outClient)
		_ = wrapped.Close()
	}()

	reqPayload := []byte("upload-stream-bytes")
	respPayload := []byte("download-stream-payload-ok")

	go func() {
		_, _ = inClient.Write(reqPayload)
	}()
	gotReq := make([]byte, len(reqPayload))
	_, err := io.ReadFull(outServer, gotReq)
	require.NoError(t, err)
	require.Equal(t, reqPayload, gotReq)

	go func() {
		_, _ = outServer.Write(respPayload)
		_ = outServer.Close()
	}()
	gotResp := make([]byte, len(respPayload))
	_, err = io.ReadFull(inClient, gotResp)
	require.NoError(t, err)
	require.Equal(t, respPayload, gotResp)
	_ = inClient.Close()
	wg.Wait()

	// Verify packet tracker and TUN FlowTracker as well.
	pkt := &stubPacketConn{}
	trackedPkt := ring.RoutedPacketConnection(context.Background(), pkt, meta, nil, meta.OutboundChain[0])
	rb := buf.NewSize(32)
	_, err = trackedPkt.ReadPacket(rb)
	require.NoError(t, err)
	rb.Release()
	require.NoError(t, trackedPkt.WritePacket(buf.As([]byte("packet-down")), M.Socksaddr{}))

	ft := ring.RoutedFlow(context.Background(), meta, nil, meta.OutboundChain[0])
	ft.CountForward(100)
	ft.CountReverse(200)

	monoSec.Store(8001)
	snap := ring.Snapshot()
	require.Equal(t, []int64{int64(len(reqPayload) + 4 + 100)}, snap.Up)
	require.Equal(t, []int64{int64(len(respPayload) + 11 + 200)}, snap.Down)

	tmUp, tmDown := tm.Total()
	require.Equal(t, int64(len(reqPayload)), tmUp)
	require.Equal(t, int64(len(respPayload)), tmDown)
}

type stubOutbound struct {
	adapter.Outbound
	tag   string
	otype string
}

func (s *stubOutbound) Type() string           { return s.otype }
func (s *stubOutbound) Tag() string            { return s.tag }
func (s *stubOutbound) Network() []string      { return []string{"tcp", "udp"} }
func (s *stubOutbound) Dependencies() []string { return nil }

type stubPacketConn struct{}

func (s *stubPacketConn) ReadPacket(buffer *buf.Buffer) (M.Socksaddr, error) {
	_, _ = buffer.Write([]byte("ping"))
	return M.Socksaddr{}, nil
}

func (s *stubPacketConn) WritePacket(_ *buf.Buffer, _ M.Socksaddr) error { return nil }
func (s *stubPacketConn) Close() error                                   { return nil }
func (s *stubPacketConn) LocalAddr() net.Addr                            { return nil }
func (s *stubPacketConn) SetDeadline(_ time.Time) error                  { return nil }
func (s *stubPacketConn) SetReadDeadline(_ time.Time) error              { return nil }
func (s *stubPacketConn) SetWriteDeadline(_ time.Time) error             { return nil }

func TestTrafficHistoryControlAPIRoute(t *testing.T) {
	monoSec := atomic.Int64{}
	wallUnix := atomic.Int64{}
	monoSec.Store(500)
	wallUnix.Store(1_700_000_500)

	ring := newTrafficHistoryRingWithClocks(monoSec.Load, wallUnix.Load)
	ring.recordUpload(1024)
	ring.recordDownload(4096)
	monoSec.Store(502)
	wallUnix.Store(1_700_000_502)

	handler := trafficHistoryHandler(ring)

	t.Run("GET returns snapshot JSON", func(t *testing.T) {
		rec := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodGet, TrafficHistoryRoutePath, nil)
		handler.ServeHTTP(rec, req)
		require.Equal(t, http.StatusOK, rec.Code)

		var got TrafficHistorySnapshot
		require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &got))
		require.Equal(t, 1, got.IntervalSeconds)
		require.Equal(t, int64(1_700_000_501), got.EndUnix)
		require.Equal(t, []int64{1024, 0}, got.Up)
		require.Equal(t, []int64{4096, 0}, got.Down)
	})

	t.Run("POST rejected with 405", func(t *testing.T) {
		rec := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodPost, TrafficHistoryRoutePath, nil)
		handler.ServeHTTP(rec, req)
		require.Equal(t, http.StatusMethodNotAllowed, rec.Code)
		require.Equal(t, http.MethodGet, rec.Header().Get("Allow"))
	})

	t.Run("nil ring returns empty snapshot", func(t *testing.T) {
		rec := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodGet, TrafficHistoryRoutePath, nil)
		trafficHistoryHandler(nil).ServeHTTP(rec, req)
		require.Equal(t, http.StatusOK, rec.Code)

		var got TrafficHistorySnapshot
		require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &got))
		require.Equal(t, 1, got.IntervalSeconds)
		require.Empty(t, got.Up)
		require.Empty(t, got.Down)
	})
}

func TestTrafficHistoryRouteWiredIntoEngineGateway(t *testing.T) {
	const secret = "test-traffic-history-token"
	cfg := `{
		"log": {"level": "error"},
		"outbounds": [{"type": "direct", "tag": "direct"}],
		"experimental": {
			"clash_api": {
				"external_controller": "127.0.0.1:0",
				"secret": "` + secret + `"
			}
		}
	}`
	inst, err := New(context.Background(), Options{ConfigJSON: []byte(cfg)})
	require.NoError(t, err)
	require.NoError(t, inst.Start())
	defer func() { _ = inst.Close() }()

	addr := inst.ControlAPIAddr()
	require.NotEmpty(t, addr)

	// Unauthenticated request must fail with 401.
	resp, err := http.Get("http://" + addr + TrafficHistoryRoutePath)
	require.NoError(t, err)
	_ = resp.Body.Close()
	require.Equal(t, http.StatusUnauthorized, resp.StatusCode)

	// Authenticated request must return valid TrafficHistorySnapshot JSON.
	req, err := http.NewRequestWithContext(context.Background(), http.MethodGet, "http://"+addr+TrafficHistoryRoutePath, nil)
	require.NoError(t, err)
	req.Header.Set("Authorization", "Bearer "+secret)
	authResp, err := http.DefaultClient.Do(req)
	require.NoError(t, err)
	defer func() { _ = authResp.Body.Close() }()
	require.Equal(t, http.StatusOK, authResp.StatusCode)

	var snap TrafficHistorySnapshot
	require.NoError(t, json.NewDecoder(authResp.Body).Decode(&snap))
	require.Equal(t, 1, snap.IntervalSeconds)
	require.NotNil(t, snap.Up)
	require.NotNil(t, snap.Down)
}

func BenchmarkTrafficHistoryRingRecord(b *testing.B) {
	ring := newTrafficHistoryRing()
	b.ReportAllocs()
	b.RunParallel(func(pb *testing.PB) {
		for pb.Next() {
			ring.recordDownload(1400)
			ring.recordUpload(256)
		}
	})
}
