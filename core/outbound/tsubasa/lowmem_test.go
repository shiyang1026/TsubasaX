package tsubasa

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/hex"
	"io"
	"math"
	"net"
	"net/netip"
	"os"
	"runtime"
	"runtime/debug"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/AFK-in-RL/tsubasa/link"
	"github.com/AFK-in-RL/tsubasa/relay"
	"github.com/AFK-in-RL/tsubasa/sizing"
	"github.com/sagernet/sing-box/adapter"
	boxlog "github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing/common/json/badoption"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func withLowMemoryOverride(t *testing.T, enabled bool) {
	t.Helper()
	var val int32 = -1
	if enabled {
		val = 1
	}
	prev := lowMemoryTestOverride.Swap(val)
	t.Cleanup(func() {
		lowMemoryTestOverride.Store(prev)
	})
}

func makeTestPSK(seed byte) ([]byte, string) {
	raw := make([]byte, 32)
	for i := range raw {
		raw[i] = seed + byte(i)
	}
	return raw, hex.EncodeToString(raw)
}

func TestLowMemoryRejectsPlaintextPasswordsAndAcceptsPreDerivedPSK(t *testing.T) {
	withLowMemoryOverride(t, true)

	_, pskHex := makeTestPSK(0x11)
	rawVia, _ := makeTestPSK(0x22)
	viaB64 := base64.RawURLEncoding.EncodeToString(rawVia)

	rejectCases := []struct {
		name string
		opts Options
	}{
		{
			name: "plaintext password only",
			opts: Options{Server: "198.51.100.10:15300", Password: "secret"},
		},
		{
			name: "plaintext password alongside psk",
			opts: Options{Server: "198.51.100.10:15300", Password: "secret", PSK: pskHex},
		},
		{
			name: "plaintext via_password with valid psk",
			opts: Options{Server: "198.51.100.10:15300", PSK: pskHex, ViaPassword: "hop-secret"},
		},
		{
			name: "plaintext via_password alongside via_psk",
			opts: Options{Server: "198.51.100.10:15300", PSK: pskHex, ViaPSK: viaB64, ViaPassword: "hop-secret"},
		},
	}

	for _, tc := range rejectCases {
		t.Run(tc.name, func(t *testing.T) {
			_, _, err := resolveOptions(tc.opts)
			require.ErrorIs(t, err, ErrPlaintextPasswordDisallowed)
		})
	}

	// Runtime fallback guard must also refuse plaintext derivation in low-memory mode.
	_, err := deriveOrUsePSK(nil, "secret")
	require.ErrorIs(t, err, ErrPlaintextPasswordDisallowed)

	rc, warnings, err := resolveOptions(Options{
		Server: "198.51.100.10:15300",
		PSK:    pskHex,
		ViaPSK: viaB64,
	})
	require.NoError(t, err)
	assert.Empty(t, warnings)
	assert.Len(t, rc.rawPSK, 32)
	assert.Len(t, rc.rawViaPSK, 32)

	resolvedPSK, err := deriveOrUsePSK(rc.rawPSK, "")
	require.NoError(t, err)
	assert.Equal(t, rc.rawPSK, resolvedPSK)
}

func TestLowMemoryDefaultsAndClampingBounds(t *testing.T) {
	withLowMemoryOverride(t, true)
	_, pskHex := makeTestPSK(0x33)

	t.Run("defaults", func(t *testing.T) {
		rc, warnings, err := resolveOptions(Options{
			Server: "198.51.100.10:15300",
			PSK:    pskHex,
		})
		require.NoError(t, err)
		assert.Empty(t, warnings)
		assert.True(t, rc.lowMemory)
		assert.Equal(t, defaultPaths, rc.paths)
		assert.True(t, rc.udpOverStream)
		assert.False(t, rc.fec.Enabled)
		assert.False(t, rc.fec.HARQ)
		assert.False(t, rc.measure)
		assert.False(t, rc.buildRelayConfig(make([]byte, 32), "udp", nil).Measure)
		assert.Equal(t, lowMemDefaultFECMaxGen, rc.fec.MaxGen)
		assert.Equal(t, lowMemReorderDepth, rc.reorderDepth)
		assert.Equal(t, lowMemDefaultIdleTimeout, rc.idleTimeout)
		assert.Equal(t, lowMemDefaultKeepalive, rc.keepalive)
		assert.Equal(t, time.Duration(0), rc.hop)
		assert.Equal(t, uint64(2<<20), rc.streamWindow)
		assert.Equal(t, uint64(5<<20), rc.connWindow)
		assert.Equal(t, 64<<10, rc.streamSendBuffer)
	})

	t.Run("explicit udp_over_stream false and paths within cap respected", func(t *testing.T) {
		udpOff := false
		rc, warnings, err := resolveOptions(Options{
			Server:        "198.51.100.10:15300",
			PSK:           pskHex,
			Paths:         4,
			UDPOverStream: &udpOff,
		})
		require.NoError(t, err)
		assert.Empty(t, warnings)
		assert.Equal(t, 4, rc.paths)
		assert.False(t, rc.udpOverStream)
		assert.True(t, rc.fec.Enabled)
		assert.True(t, rc.buildRelayConfig(make([]byte, 32), "udp", nil).Measure)
	})

	t.Run("measure enabled explicitly or via cc and fec defaults on desktop", func(t *testing.T) {
		measureOn := true
		rcMeasure, _, err := resolveOptions(Options{
			Server:  "198.51.100.10:15300",
			PSK:     pskHex,
			Measure: &measureOn,
		})
		require.NoError(t, err)
		assert.True(t, rcMeasure.measure)
		assert.True(t, rcMeasure.buildRelayConfig(make([]byte, 32), "udp", nil).Measure)

		rcCC, _, err := resolveOptions(Options{
			Server: "198.51.100.10:15300",
			PSK:    pskHex,
			CC:     true,
		})
		require.NoError(t, err)
		assert.False(t, rcCC.measure)
		assert.True(t, rcCC.buildRelayConfig(make([]byte, 32), "udp", nil).Measure)

		withLowMemoryOverride(t, false)
		rcDesktop, _, err := resolveOptions(Options{
			Server: "198.51.100.10:15300",
			PSK:    pskHex,
		})
		require.NoError(t, err)
		assert.True(t, rcDesktop.fec.Enabled)
		assert.False(t, rcDesktop.measure)
		assert.False(t, rcDesktop.buildRelayConfig(make([]byte, 32), "udp", nil).Measure)
	})

	t.Run("clamps excessive options with structured warnings", func(t *testing.T) {
		fecTrue := true
		harqTrue := true
		rc, warnings, err := resolveOptions(Options{
			Server:           "198.51.100.10:15300",
			PSK:              pskHex,
			Paths:            6,
			FEC:              &fecTrue,
			HARQ:             &harqTrue,
			FECMaxGen:        64,
			FECMinRedundancy: 20,
			FECMaxRedundancy: 32,
			IdleTimeout:      badoption.Duration(5 * time.Minute),
			Keepalive:        badoption.Duration(5 * time.Second),
			Hop:              badoption.Duration(1 * time.Minute),
			StreamWindow:     8 << 20,
			ConnWindow:       32 << 20,
			StreamSendBuffer: 8 << 20,
		})
		require.NoError(t, err)
		assert.Equal(t, lowMemMaxPaths, rc.paths)
		assert.True(t, rc.fec.Enabled)
		assert.False(t, rc.fec.HARQ)
		assert.Equal(t, lowMemMaxFECMaxGen, rc.fec.MaxGen)
		assert.Equal(t, lowMemMaxFECMaxGen, rc.fec.MinRedundancy)
		assert.Equal(t, lowMemMaxFECMaxGen, rc.fec.MaxRedundancy)
		assert.Equal(t, lowMemMaxIdleTimeout, rc.idleTimeout)
		assert.Equal(t, lowMemMinKeepalive, rc.keepalive)
		assert.Equal(t, lowMemMinHop, rc.hop)
		assert.Equal(t, uint64(4<<20), rc.streamWindow)
		assert.Equal(t, uint64(8<<20), rc.connWindow)
		assert.Equal(t, 128<<10, rc.streamSendBuffer)

		clampedFields := make(map[string]bool, len(warnings))
		for _, w := range warnings {
			clampedFields[w.Field] = true
		}
		for _, expected := range []string{
			"paths", "harq", "fec_max_gen", "fec_min_redundancy", "fec_max_redundancy",
			"idle_timeout", "keepalive", "hop", "stream_window", "conn_window", "stream_send_buffer",
		} {
			assert.True(t, clampedFields[expected], "expected clamp warning for %s", expected)
		}
	})

	t.Run("clamps stream_window to explicit smaller conn_window", func(t *testing.T) {
		rcDefault, warningsDefault, err := resolveOptions(Options{
			Server:     "198.51.100.10:15300",
			PSK:        pskHex,
			ConnWindow: 1 << 20,
		})
		require.NoError(t, err)
		assert.Empty(t, warningsDefault)
		assert.Equal(t, uint64(1<<20), rcDefault.connWindow)
		assert.Equal(t, uint64(1<<20), rcDefault.streamWindow)

		rcExplicit, warningsExplicit, err := resolveOptions(Options{
			Server:       "198.51.100.10:15300",
			PSK:          pskHex,
			ConnWindow:   1 << 20,
			StreamWindow: 2 << 20,
		})
		require.NoError(t, err)
		assert.Equal(t, uint64(1<<20), rcExplicit.streamWindow)
		require.Len(t, warningsExplicit, 1)
		assert.Equal(t, "stream_window", warningsExplicit[0].Field)
	})
}

func TestPrimaryActivePathSelection(t *testing.T) {
	_, ok := primaryActivePath(nil)
	assert.False(t, ok)

	_, ok = primaryActivePath([]link.PathStat{{ID: 0, Active: false, Known: true, Loss: 0.2}})
	assert.False(t, ok)

	p, ok := primaryActivePath([]link.PathStat{
		{ID: 0, Active: true, Known: false, Loss: 0.0},
		{ID: 1, Active: true, Known: true, Loss: 0.03, InKnown: true, LossIn: 0.01, Pressed: true},
		{ID: 2, Active: true, Known: true, Loss: 0.12, Pressed: false},
	})
	require.True(t, ok)
	assert.Equal(t, uint8(2), p.ID)
	assert.InDelta(t, 0.12, p.Loss, 1e-9)
}

func TestDerivePSKHexContract(t *testing.T) {
	_, err := DerivePSKHex("")
	require.Error(t, err)

	derivedA, err := DerivePSKHex("oro-lowmem-kdf-test")
	require.NoError(t, err)
	assert.Len(t, derivedA, 64)

	derivedB, err := DerivePSKHex("oro-lowmem-kdf-test")
	require.NoError(t, err)
	assert.Equal(t, derivedA, derivedB)

	raw, err := decodePSKString(derivedA)
	require.NoError(t, err)
	assert.Len(t, raw, 32)
}

func startLocalRelayAndEcho(tb testing.TB, psk []byte) (relayAddr string, echoAddr string, stop func()) {
	tb.Helper()

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(tb, err)

	var (
		echoWG sync.WaitGroup
		mu     sync.Mutex
		conns  = make(map[net.Conn]struct{})
	)
	echoWG.Go(func() {
		for {
			conn, accErr := ln.Accept()
			if accErr != nil {
				return
			}
			mu.Lock()
			conns[conn] = struct{}{}
			mu.Unlock()
			echoWG.Go(func() {
				defer func() {
					mu.Lock()
					delete(conns, conn)
					mu.Unlock()
					_ = conn.Close()
				}()
				_, _ = io.Copy(conn, conn)
			})
		}
	})

	udpConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	require.NoError(tb, err)

	dummyUpstreamConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	require.NoError(tb, err)
	dummyUpstream := dummyUpstreamConn.LocalAddr().(*net.UDPAddr)

	srvCtx, srvCancel := context.WithCancel(context.Background())
	srv := relay.NewServer(udpConn, dummyUpstream, relay.Config{
		PSK:     psk,
		Win:     sizing.Window{Lo: 0, Hi: 0},
		MaxWire: 1452,
		Policy:  sizing.Auto,
		Streams: true,
		Dial: func(ctx context.Context, network, addr string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, network, addr)
		},
	})
	var srvWG sync.WaitGroup
	srvWG.Go(func() {
		_ = srv.Run(srvCtx)
	})

	cleanup := func() {
		srvCancel()
		_ = udpConn.Close()
		srvWG.Wait()
		_ = dummyUpstreamConn.Close()
		_ = ln.Close()
		mu.Lock()
		for c := range conns {
			_ = c.Close()
		}
		mu.Unlock()
		echoWG.Wait()
	}
	return udpConn.LocalAddr().String(), ln.Addr().String(), cleanup
}

func TestLazyOriginatorAndHighConcurrencyStreamReclaim(t *testing.T) {
	withLowMemoryOverride(t, true)

	pskBytes, pskHex := makeTestPSK(0x55)
	relayAddr, echoAddr, stop := startLocalRelayAndEcho(t, pskBytes)
	defer stop()

	fecOff := false
	calibOff := false
	pmtuOff := false
	rawOb, err := NewOutbound(context.Background(), nil, boxlog.NewNOPFactory().NewLogger("ts-test"), "ts-lowmem", Options{
		Server:      relayAddr,
		PSK:         pskHex,
		FEC:         &fecOff,
		Calibrate:   &calibOff,
		PMTU:        &pmtuOff,
		IdleTimeout: badoption.Duration(20 * time.Second),
	})
	require.NoError(t, err)
	ob := rawOb.(*Outbound)

	scope := adapter.NewScope(context.Background(), boxlog.NewNOPFactory().NewLogger("scope"))
	require.NoError(t, ob.Start(adapter.StartStateInitialize, scope))
	require.NoError(t, ob.Start(adapter.StartStateStart, scope))
	defer func() { _ = ob.Close() }()

	dst := M.ParseSocksaddr(echoAddr)
	const parallelStreams = 24
	payload := bytes.Repeat([]byte("oro-lowmem-stream-"), 128)

	var wg sync.WaitGroup
	errCh := make(chan error, parallelStreams)
	for range parallelStreams {
		wg.Go(func() {
			ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
			defer cancel()
			conn, dialErr := ob.DialContext(ctx, N.NetworkTCP, dst)
			if dialErr != nil {
				errCh <- dialErr
				return
			}
			defer func() { _ = conn.Close() }()
			if _, wErr := conn.Write(payload); wErr != nil {
				errCh <- wErr
				return
			}
			got := make([]byte, len(payload))
			if _, rErr := io.ReadFull(conn, got); rErr != nil {
				errCh <- rErr
				return
			}
			if !bytes.Equal(payload, got) {
				errCh <- io.ErrUnexpectedEOF
			}
		})
	}
	wg.Wait()
	close(errCh)
	for streamErr := range errCh {
		require.NoError(t, streamErr)
	}

	// Verify Streams BBR path never initialized the fallback gVisor packet originator.
	ob.mu.Lock()
	sess := ob.session
	ob.mu.Unlock()
	require.NotNil(t, sess)
	assert.False(t, sess.originator.Initialized(), "streams-only session must keep packetOriginator lazy")

	// Closing idle connections must tear down the idle session immediately.
	ob.CloseIdleConnections()
	snap := ob.Telemetry()
	assert.True(t, snap.Quiesced)
	assert.Equal(t, int64(0), snap.ActiveConnections)
	assert.GreaterOrEqual(t, snap.QuiesceCount, uint64(1))
}

func TestInterfaceUpdatedResetsActiveSessionAndRemainsIdleWhenQuiesced(t *testing.T) {
	withLowMemoryOverride(t, true)

	pskBytes, pskHex := makeTestPSK(0x66)
	relayAddr, echoAddr, stop := startLocalRelayAndEcho(t, pskBytes)
	defer stop()

	fecOff := false
	calibOff := false
	pmtuOff := false
	rawOb, err := NewOutbound(context.Background(), nil, boxlog.NewNOPFactory().NewLogger("ts-iface"), "ts-iface", Options{
		Server:      relayAddr,
		PSK:         pskHex,
		FEC:         &fecOff,
		Calibrate:   &calibOff,
		PMTU:        &pmtuOff,
		IdleTimeout: badoption.Duration(30 * time.Second),
	})
	require.NoError(t, err)
	ob := rawOb.(*Outbound)

	scope := adapter.NewScope(context.Background(), boxlog.NewNOPFactory().NewLogger("scope"))
	require.NoError(t, ob.Start(adapter.StartStateInitialize, scope))
	require.NoError(t, ob.Start(adapter.StartStateStart, scope))
	defer func() { _ = ob.Close() }()

	// Calling InterfaceUpdated while idle must remain quiesced without waking sockets.
	ob.InterfaceUpdated(context.Background())
	assert.True(t, ob.Telemetry().Quiesced)

	dst := M.ParseSocksaddr(echoAddr)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	conn1, err := ob.DialContext(ctx, N.NetworkTCP, dst)
	require.NoError(t, err)
	require.NoError(t, conn1.Close())
	assert.False(t, ob.Telemetry().Quiesced)

	// Interface change tears down the stale session immediately so subsequent traffic re-dials on the new path.
	ob.InterfaceUpdated(context.Background())
	assert.True(t, ob.Telemetry().Quiesced)

	conn2, err := ob.DialContext(ctx, N.NetworkTCP, dst)
	require.NoError(t, err)
	defer func() { _ = conn2.Close() }()
	_, err = conn2.Write([]byte("ping"))
	require.NoError(t, err)
	buf := make([]byte, 4)
	_, err = io.ReadFull(conn2, buf)
	require.NoError(t, err)
	assert.Equal(t, "ping", string(buf))
}

func TestLazyOriginatorActivatesOnDemandWithLowMemBounds(t *testing.T) {
	orig, err := newPacketOriginator(1380, netip.MustParseAddr("10.9.0.2"), netip.Addr{}, netip.MustParseAddr("1.1.1.1"), true)
	require.NoError(t, err)
	defer func() { _ = orig.Close() }()

	assert.False(t, orig.Initialized())
	require.NoError(t, orig.WritePacket([]byte{0x45, 0x00, 0x00, 0x14}))
	assert.False(t, orig.Initialized(), "inbound write before packet-path activation must not spin up gVisor")

	pc, err := orig.ListenPacket(M.ParseSocksaddr("198.51.100.1:53"))
	require.NoError(t, err)
	assert.True(t, orig.Initialized())
	require.NoError(t, pc.Close())
}

func TestUploadPacerRTTScalingMemoryBackpressureAndInterrupts(t *testing.T) {
	var memBytes atomic.Uint64
	memBytes.Store(20 << 20)

	pacer := newUploadPacer(uploadPacerConfig{
		nominalBudgetBytes: 8 << 20,
		burstBytes:         32 << 10,
		sampleInterval:     5 * time.Millisecond,
		rttProvider:        func() time.Duration { return 200 * time.Millisecond },
		memProvider:        memBytes.Load,
		memLimitProvider:   func() int64 { return 26 << 20 },
	})

	// With unbounded GOMEMLIMIT, phys_footprint throttling is disabled and full RTT-derived rate applies.
	rateUnbounded, cdUnbounded := pacer.rateBytesPerSec(200*time.Millisecond, 90<<20, math.MaxInt64)
	assert.Zero(t, cdUnbounded)
	assert.InDelta(t, float64(8<<20)/0.4, rateUnbounded, 1.0)

	// With 26 MiB GOMEMLIMIT (50 MiB iOS NE), watermarks are 36/40/44 MiB so post-download
	// footprint (<=36 MiB) stays at full speed and scales smoothly under real pressure.
	rateClean, cdClean := pacer.rateBytesPerSec(200*time.Millisecond, 20<<20, 26<<20)
	assert.Zero(t, cdClean)
	assert.InDelta(t, float64(8<<20)/0.4, rateClean, 1.0)
	ratePostDownload, cdPostDownload := pacer.rateBytesPerSec(200*time.Millisecond, 36<<20, 26<<20)
	assert.Zero(t, cdPostDownload)
	assert.InDelta(t, rateClean, ratePostDownload, 1.0)
	rateTaper, cdTaper := pacer.rateBytesPerSec(200*time.Millisecond, 38<<20, 26<<20)
	assert.Zero(t, cdTaper)
	assert.InDelta(t, rateClean*(1.0-(1.0-uploadPacerMidScale)*0.5), rateTaper, 1.0)
	rateMid, cdMid := pacer.rateBytesPerSec(200*time.Millisecond, 40<<20, 26<<20)
	assert.Equal(t, uploadPacerMidReclaimCooldown, cdMid)
	assert.InDelta(t, rateClean*uploadPacerMidScale, rateMid, 1.0)
	rateHigh, cdHigh := pacer.rateBytesPerSec(200*time.Millisecond, 44<<20, 26<<20)
	assert.Equal(t, uploadPacerHighReclaimCooldown, cdHigh)
	assert.InDelta(t, rateClean*uploadPacerHighScale, rateHigh, 1.0)

	// Extreme RTT values are clamped cleanly.
	rMin, _ := pacer.rateBytesPerSec(uploadPacerMinRTT, 20<<20, 26<<20)
	rTooLow, _ := pacer.rateBytesPerSec(1*time.Millisecond, 20<<20, 26<<20)
	assert.Equal(t, rMin, rTooLow)
	rMax, _ := pacer.rateBytesPerSec(uploadPacerMaxRTT, 20<<20, 26<<20)
	rTooHigh, _ := pacer.rateBytesPerSec(10*time.Second, 20<<20, 26<<20)
	assert.Equal(t, rMax, rTooHigh)

	closedCh := make(chan struct{})
	sessDone := make(chan struct{})
	dlNotify := make(chan struct{}, 1)

	// Small burst acquires immediately without blocking.
	require.NoError(t, pacer.acquire(32<<10, nil, dlNotify, closedCh, sessDone))

	// Epoch time (time.Unix(0, 0)) is a valid past deadline and must fail even when tokens are full.
	epochDeadline := func() time.Time { return time.Unix(0, 0) }
	require.ErrorIs(t, pacer.acquire(1024, epochDeadline, dlNotify, closedCh, sessDone), os.ErrDeadlineExceeded)

	// Mid/high pressure triggers async reclaim with distinct 5s/1s cooldowns and non-reentrant guard.
	var clockMu sync.Mutex
	fakeNow := time.Unix(1_700_000_000, 0)
	nowFn := func() time.Time {
		clockMu.Lock()
		defer clockMu.Unlock()
		return fakeNow
	}
	advanceClock := func(d time.Duration) {
		clockMu.Lock()
		fakeNow = fakeNow.Add(d)
		clockMu.Unlock()
	}
	reclaimGate := make(chan struct{})
	reclaimStarted := make(chan struct{}, 4)
	var gatedCalls atomic.Int32
	gatedPacer := newUploadPacer(uploadPacerConfig{
		nominalBudgetBytes: 8 << 20,
		burstBytes:         256 << 10,
		sampleInterval:     time.Millisecond,
		now:                nowFn,
		rttProvider:        func() time.Duration { return 200 * time.Millisecond },
		memProvider:        memBytes.Load,
		memLimitProvider:   func() int64 { return 26 << 20 },
		reclaimFn: func() {
			gatedCalls.Add(1)
			reclaimStarted <- struct{}{}
			<-reclaimGate
		},
	})
	memBytes.Store(40 << 20)
	require.NoError(t, gatedPacer.acquire(16<<10, nil, dlNotify, closedCh, sessDone))
	<-reclaimStarted
	// Concurrent re-entry while reclaim is in flight must be suppressed even past cooldown.
	advanceClock(10 * time.Second)
	require.NoError(t, gatedPacer.acquire(16<<10, nil, dlNotify, closedCh, sessDone))
	assert.Equal(t, int32(1), gatedCalls.Load())
	close(reclaimGate)
	require.Eventually(t, func() bool { return !gatedPacer.reclaiming.Load() }, time.Second, 5*time.Millisecond)

	// Within mid 5s cooldown, no second reclaim fires; crossing high (1s cooldown) allows earlier reclaim.
	memBytes.Store(40 << 20)
	gatedPacer.mu.Lock()
	gatedPacer.lastReclaim = nowFn()
	gatedPacer.mu.Unlock()
	advanceClock(2 * time.Second)
	require.NoError(t, gatedPacer.acquire(16<<10, nil, dlNotify, closedCh, sessDone))
	assert.Equal(t, int32(1), gatedCalls.Load())

	memBytes.Store(44 << 20)
	advanceClock(100 * time.Millisecond)
	require.NoError(t, gatedPacer.acquire(16<<10, nil, dlNotify, closedCh, sessDone))
	require.Eventually(t, func() bool { return gatedCalls.Load() == 2 }, time.Second, 5*time.Millisecond)

	// RTT falling back to 0 (e.g. TCP fallback) resets cached RTT instead of retaining stale high RTT.
	var rttAtomic atomic.Int64
	rttAtomic.Store(int64(800 * time.Millisecond))
	rttResetPacer := newUploadPacer(uploadPacerConfig{
		sampleInterval: time.Millisecond,
		rttProvider:    func() time.Duration { return time.Duration(rttAtomic.Load()) },
	})
	rttResetPacer.mu.Lock()
	r1, _, _ := rttResetPacer.sampleLocked(time.Now())
	rttResetPacer.mu.Unlock()
	assert.Equal(t, 800*time.Millisecond, r1)
	rttAtomic.Store(0)
	time.Sleep(5 * time.Millisecond)
	rttResetPacer.mu.Lock()
	r2, _, _ := rttResetPacer.sampleLocked(time.Now())
	rttResetPacer.mu.Unlock()
	assert.Equal(t, uploadPacerFallbackRTT, r2)

	// Expired write deadline aborts waiting immediately instead of blocking.
	slowPacer := newUploadPacer(uploadPacerConfig{
		nominalBudgetBytes: 128 << 10,
		burstBytes:         1,
		sampleInterval:     time.Millisecond,
		rttProvider:        func() time.Duration { return time.Second },
		memLimitProvider:   func() int64 { return math.MaxInt64 },
	})
	pastDeadline := func() time.Time { return time.Now().Add(-time.Millisecond) }
	err := slowPacer.acquire(32<<10, pastDeadline, dlNotify, closedCh, sessDone)
	require.ErrorIs(t, err, os.ErrDeadlineExceeded)

	// Closing the connection unblocks a paced wait promptly.
	go func() {
		time.Sleep(15 * time.Millisecond)
		close(closedCh)
	}()
	err = slowPacer.acquire(32<<10, nil, dlNotify, closedCh, sessDone)
	require.ErrorIs(t, err, net.ErrClosed)
}

type stubChunkConn struct {
	net.Conn
	mu          sync.Mutex
	chunks      []int
	shortOnCall int
	calls       int
}

func (s *stubChunkConn) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.calls++
	if s.shortOnCall > 0 && s.calls == s.shortOnCall {
		return 0, nil
	}
	s.chunks = append(s.chunks, len(p))
	return len(p), nil
}

func (s *stubChunkConn) Close() error                     { return nil }
func (s *stubChunkConn) SetDeadline(time.Time) error      { return nil }
func (s *stubChunkConn) SetWriteDeadline(time.Time) error { return nil }

func TestTrackedConnChunkingDynamicDeadlineAndShortWriteGuard(t *testing.T) {
	ob := &Outbound{}
	fastPacer := newUploadPacer(uploadPacerConfig{
		nominalBudgetBytes: 8 << 20,
		burstBytes:         256 << 10,
		memLimitProvider:   func() int64 { return math.MaxInt64 },
	})
	raw := &stubChunkConn{}
	conn := ob.wrapConn(raw, nil, fastPacer)
	defer func() { _ = conn.Close() }()

	n, err := conn.Write(make([]byte, 80<<10))
	require.NoError(t, err)
	assert.Equal(t, 80<<10, n)
	assert.Equal(t, []int{32 << 10, 32 << 10, 16 << 10}, raw.chunks)

	// Zero-byte nil-error underlying write must terminate with io.ErrShortWrite.
	shortRaw := &stubChunkConn{shortOnCall: 1}
	shortConn := ob.wrapConn(shortRaw, nil, fastPacer)
	defer func() { _ = shortConn.Close() }()
	n, err = shortConn.Write(make([]byte, 1024))
	assert.Equal(t, 0, n)
	require.ErrorIs(t, err, io.ErrShortWrite)

	// Dynamically shortening SetWriteDeadline wakes an in-flight paced write immediately.
	slowPacer := newUploadPacer(uploadPacerConfig{
		nominalBudgetBytes: 64 << 10,
		burstBytes:         1,
		rttProvider:        func() time.Duration { return time.Second },
		memLimitProvider:   func() int64 { return math.MaxInt64 },
	})
	slowConn := ob.wrapConn(&stubChunkConn{}, nil, slowPacer)
	defer func() { _ = slowConn.Close() }()
	errCh := make(chan error, 1)
	go func() {
		_, wErr := slowConn.Write(make([]byte, 32<<10))
		errCh <- wErr
	}()
	time.Sleep(15 * time.Millisecond)
	require.NoError(t, slowConn.SetWriteDeadline(time.Now().Add(-time.Millisecond)))
	select {
	case wErr := <-errCh:
		require.ErrorIs(t, wErr, os.ErrDeadlineExceeded)
	case <-time.After(300 * time.Millisecond):
		t.Fatal("SetWriteDeadline did not wake blocked paced write promptly")
	}
}

func BenchmarkTsubasaStreamsThroughputLowMem(b *testing.B) {
	profiles := []struct {
		name      string
		lowMem    bool
		memLimit  int64
		gcPercent int
		maxProcs  int
	}{
		{name: "lowmem_32MiB_gc30_p2", lowMem: true, memLimit: 32 << 20, gcPercent: 30, maxProcs: 2},
		{name: "lowmem_40MiB_gc50_p2", lowMem: true, memLimit: 40 << 20, gcPercent: 50, maxProcs: 2},
		{name: "default_unbounded", lowMem: false, memLimit: -1, gcPercent: 100, maxProcs: 0},
	}

	for _, prof := range profiles {
		b.Run(prof.name, func(b *testing.B) {
			var mode int32 = -1
			if prof.lowMem {
				mode = 1
			}
			prevOverride := lowMemoryTestOverride.Swap(mode)
			prevLimit := debug.SetMemoryLimit(-1)
			if prof.memLimit > 0 {
				debug.SetMemoryLimit(prof.memLimit)
			}
			prevGC := debug.SetGCPercent(prof.gcPercent)
			prevProcs := runtime.GOMAXPROCS(0)
			if prof.maxProcs > 0 {
				runtime.GOMAXPROCS(prof.maxProcs)
			}
			b.Cleanup(func() {
				lowMemoryTestOverride.Store(prevOverride)
				debug.SetMemoryLimit(prevLimit)
				debug.SetGCPercent(prevGC)
				runtime.GOMAXPROCS(prevProcs)
			})

			pskBytes, pskHex := makeTestPSK(0x77)
			relayAddr, echoAddr, stop := startLocalRelayAndEcho(b, pskBytes)
			defer stop()

			fecOff := false
			calibOff := false
			pmtuOff := false
			rawOb, err := NewOutbound(context.Background(), nil, boxlog.NewNOPFactory().NewLogger("ts-bench"), "ts-bench", Options{
				Server:      relayAddr,
				PSK:         pskHex,
				FEC:         &fecOff,
				Calibrate:   &calibOff,
				PMTU:        &pmtuOff,
				IdleTimeout: badoption.Duration(30 * time.Second),
			})
			require.NoError(b, err)
			ob := rawOb.(*Outbound)

			scope := adapter.NewScope(context.Background(), boxlog.NewNOPFactory().NewLogger("bench-scope"))
			require.NoError(b, ob.Start(adapter.StartStateInitialize, scope))
			require.NoError(b, ob.Start(adapter.StartStateStart, scope))
			defer func() { _ = ob.Close() }()

			dst := M.ParseSocksaddr(echoAddr)
			conn, err := ob.DialContext(context.Background(), N.NetworkTCP, dst)
			require.NoError(b, err)
			defer func() { _ = conn.Close() }()

			const chunkSize = 256 << 10 // 256 KiB per iteration
			txBuf := bytes.Repeat([]byte{0xA5}, chunkSize)
			rxBuf := make([]byte, chunkSize)

			doneWarm := make(chan error, 1)
			go func() {
				_, rErr := io.ReadFull(conn, rxBuf)
				doneWarm <- rErr
			}()
			_, err = conn.Write(txBuf)
			require.NoError(b, err)
			require.NoError(b, <-doneWarm)

			var beforeMS, afterMS runtime.MemStats
			runtime.ReadMemStats(&beforeMS)

			var peakInuse, peakLive uint64
			b.SetBytes(int64(chunkSize * 2))
			b.ResetTimer()
			start := time.Now()
			for b.Loop() {
				errCh := make(chan error, 1)
				go func() {
					_, rErr := io.ReadFull(conn, rxBuf)
					errCh <- rErr
				}()
				if _, wErr := conn.Write(txBuf); wErr != nil {
					b.Fatal(wErr)
				}
				if rErr := <-errCh; rErr != nil {
					b.Fatal(rErr)
				}
				var ms runtime.MemStats
				runtime.ReadMemStats(&ms)
				if ms.HeapInuse > peakInuse {
					peakInuse = ms.HeapInuse
				}
				if ms.HeapSys >= ms.HeapReleased {
					live := ms.HeapSys - ms.HeapReleased
					if live > peakLive {
						peakLive = live
					}
				}
			}
			elapsed := time.Since(start)
			b.StopTimer()
			runtime.ReadMemStats(&afterMS)

			totalBytes := float64(b.N) * float64(chunkSize*2)
			mbps := (totalBytes * 8) / (elapsed.Seconds() * 1e6)
			gcCycles := afterMS.NumGC - beforeMS.NumGC
			b.ReportMetric(mbps, "Mbps")
			b.ReportMetric(float64(peakInuse)/(1024*1024), "peak_heap_inuse_MiB")
			b.ReportMetric(float64(peakLive)/(1024*1024), "peak_heap_live_MiB")
			b.ReportMetric(float64(gcCycles), "gc_cycles")
			b.ReportMetric(afterMS.GCCPUFraction*100, "gc_cpu_pct")
		})
	}
}
