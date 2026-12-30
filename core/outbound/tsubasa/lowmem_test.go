package tsubasa

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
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
	"github.com/sagernet/sing/common/buf"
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
		assert.Equal(t, uint64(1536<<10), rc.streamWindow)
		assert.Equal(t, uint64(3<<20), rc.connWindow)
		assert.Equal(t, 64<<10, rc.streamSendBuffer)
		assert.Equal(t, time.Duration(-1), rc.buildRelayConfig(make([]byte, 32), "udp", nil).Hop)
	})

	t.Run("non-low-memory desktop defaults to multipath", func(t *testing.T) {
		withLowMemoryOverride(t, false)
		rc, _, err := resolveOptions(Options{
			Server: "198.51.100.10:15300",
			PSK:    pskHex,
		})
		require.NoError(t, err)
		assert.False(t, rc.lowMemory)
		assert.Equal(t, defaultDesktopPaths, rc.paths)
	})

	t.Run("explicit udp_over_stream false respected and paths clamped to single-path in low-memory", func(t *testing.T) {
		udpOff := false
		rc, warnings, err := resolveOptions(Options{
			Server:        "198.51.100.10:15300",
			PSK:           pskHex,
			Paths:         4,
			UDPOverStream: &udpOff,
		})
		require.NoError(t, err)
		require.Len(t, warnings, 1)
		assert.Equal(t, "paths", warnings[0].Field)
		assert.Equal(t, 1, rc.paths)
		assert.False(t, rc.udpOverStream)
		assert.True(t, rc.fec.Enabled)
		assert.False(t, rc.buildRelayConfig(make([]byte, 32), "udp", nil).Measure)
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
		assert.Equal(t, defaultDesktopPaths, rcDesktop.paths)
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
		assert.Equal(t, time.Duration(0), rc.hop)
		assert.Equal(t, time.Duration(-1), rc.buildRelayConfig(make([]byte, 32), "udp", nil).Hop)
		assert.Equal(t, lowMemMaxStreamWindow, rc.streamWindow)
		assert.Equal(t, lowMemMaxConnWindow, rc.connWindow)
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
			ConnWindow: 512 << 10,
		})
		require.NoError(t, err)
		assert.Empty(t, warningsDefault)
		assert.Equal(t, uint64(512<<10), rcDefault.connWindow)
		assert.Equal(t, uint64(512<<10), rcDefault.streamWindow)

		rcMaxStream, warningsMaxStream, err := resolveOptions(Options{
			Server:       "198.51.100.10:15300",
			PSK:          pskHex,
			StreamWindow: 2 << 20,
		})
		require.NoError(t, err)
		assert.Empty(t, warningsMaxStream)
		assert.Equal(t, uint64(2<<20), rcMaxStream.streamWindow)
		assert.Equal(t, uint64(3<<20), rcMaxStream.connWindow)

		rcExplicit, warningsExplicit, err := resolveOptions(Options{
			Server:       "198.51.100.10:15300",
			PSK:          pskHex,
			ConnWindow:   512 << 10,
			StreamWindow: 1 << 20,
		})
		require.NoError(t, err)
		assert.Equal(t, uint64(512<<10), rcExplicit.streamWindow)
		require.Len(t, warningsExplicit, 1)
		assert.Equal(t, "stream_window", warningsExplicit[0].Field)
	})
}

func TestAggregateActivePathLoss(t *testing.T) {
	_, ok, _, inOK := aggregateActivePathLoss(nil)
	assert.False(t, ok)
	assert.False(t, inOK)

	_, ok, _, inOK = aggregateActivePathLoss([]link.PathStat{
		{ID: 0, Active: false, Known: true, Loss: 0.2, Sent: 100},
		{ID: 1, Active: true, Dead: true, Known: true, Loss: 0.9, Sent: 100},
	})
	assert.False(t, ok)
	assert.False(t, inOK)

	// High-volume clean path dominates over low-volume pressed probe path.
	loss, ok, _, inOK := aggregateActivePathLoss([]link.PathStat{
		{ID: 0, Active: true, Known: false, Loss: 0.5, Sent: 1000},
		{ID: 1, Active: true, Known: true, Loss: 0.01, Sent: 9000},
		{ID: 2, Active: true, Known: true, Loss: 0.41, Pressed: true, Sent: 1000},
	})
	require.True(t, ok)
	assert.False(t, inOK)
	assert.InDelta(t, 0.05, loss, 1e-9)

	// Zero-sent active paths fall back to arithmetic mean.
	loss, ok, _, inOK = aggregateActivePathLoss([]link.PathStat{
		{ID: 0, Active: true, Known: true, Loss: 0.04, Sent: 0},
		{ID: 1, Active: true, Known: true, Loss: 0.12, Sent: 0},
	})
	require.True(t, ok)
	assert.False(t, inOK)
	assert.InDelta(t, 0.08, loss, 1e-9)
}

func TestDerivePSKHexContract(t *testing.T) {
	_, err := DerivePSKHex("")
	require.Error(t, err)

	derivedA, err := DerivePSKHex("tsubasax-lowmem-kdf-test")
	require.NoError(t, err)
	assert.Len(t, derivedA, 64)

	derivedB, err := DerivePSKHex("tsubasax-lowmem-kdf-test")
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
	payload := bytes.Repeat([]byte("tsubasax-lowmem-stream-"), 128)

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
	ctx, cancel := context.WithCancel(context.Background())
	orig, err := newPacketOriginator(ctx.Done(), 1380, netip.MustParseAddr("10.9.0.2"), netip.Addr{}, netip.MustParseAddr("1.1.1.1"), true)
	require.NoError(t, err)
	defer func() { _ = orig.Close() }()

	assert.False(t, orig.Initialized())
	require.NoError(t, orig.WritePacket([]byte{0x45, 0x00, 0x00, 0x14}))
	assert.False(t, orig.Initialized(), "inbound write before packet-path activation must not spin up gVisor")

	// Pre-signaled WakeRead causes the next ReadPacket to return ErrNoPacket immediately.
	orig.WakeRead()
	_, err = orig.ReadPacket()
	require.ErrorIs(t, err, relay.ErrNoPacket)

	// In-flight ReadPacket stays parked without polling and wakes promptly on WakeRead.
	errCh := make(chan error, 1)
	go func() {
		_, rErr := orig.ReadPacket()
		errCh <- rErr
	}()
	select {
	case rErr := <-errCh:
		t.Fatalf("uninitialized ReadPacket returned early without WakeRead: %v", rErr)
	case <-time.After(40 * time.Millisecond):
	}
	orig.WakeRead()
	select {
	case rErr := <-errCh:
		require.ErrorIs(t, rErr, relay.ErrNoPacket)
	case <-time.After(300 * time.Millisecond):
		t.Fatal("WakeRead did not unblock ReadPacket promptly")
	}

	pc, err := orig.ListenPacket(M.ParseSocksaddr("198.51.100.1:53"))
	require.NoError(t, err)
	assert.True(t, orig.Initialized())
	require.NoError(t, pc.Close())

	// Session context cancellation unblocks ReadPacket with ErrNoPacket even after activation.
	cancel()
	_, err = orig.ReadPacket()
	require.ErrorIs(t, err, relay.ErrNoPacket)
}

func TestTrackedConnBoundsCopyBufferMTUOnlyForLowMemoryTCP(t *testing.T) {
	lowOb := &Outbound{cfg: resolvedConfig{lowMemory: true}}

	// Both *trackedWriteCloserConn (CloseWrite-capable) and plain *trackedConn bound TCP copy buffers at 16 KiB.
	lowWriteCloser := lowOb.wrapConn(&stubChunkConn{}, nil, nil, lowMemCopyBufferMTU)
	defer func() { _ = lowWriteCloser.Close() }()
	_, isWC := lowWriteCloser.(*trackedWriteCloserConn)
	require.True(t, isWC)

	pipeA, pipeB := net.Pipe()
	defer func() { _ = pipeB.Close() }()
	lowPlain := lowOb.wrapConn(pipeA, nil, nil, lowMemCopyBufferMTU)
	defer func() { _ = lowPlain.Close() }()
	_, isPlain := lowPlain.(*trackedConn)
	require.True(t, isPlain)

	for _, c := range []net.Conn{lowWriteCloser, lowPlain} {
		assert.Equal(t, lowMemCopyBufferMTU, N.CalculateMTU(c, nil))
		assert.Equal(t, lowMemCopyBufferMTU, N.CalculateMTU(nil, c))
		opts := N.NewReadWaitOptions(c, nil)
		opts.IncreaseBuffer = true
		b := opts.NewBuffer()
		assert.Equal(t, lowMemCopyBufferMTU, b.Cap())
		b.Release()
	}

	// Connected UDP wrappers pass copyBufferMTU=0 so sing retains compact UDPBufferSize (8 KiB in low-memory builds).
	udpConn := lowOb.wrapConn(&stubChunkConn{}, nil, nil, 0)
	defer func() { _ = udpConn.Close() }()
	assert.Zero(t, N.CalculateMTU(udpConn, nil))
	assert.Zero(t, N.CalculateMTU(nil, udpConn))
	udpOpts := N.NewReadWaitOptions(udpConn, nil)
	pktBuf := udpOpts.NewPacketBuffer()
	assert.Equal(t, buf.UDPBufferSize, pktBuf.Cap())
	pktBuf.Release()
}

func TestStartUDPClientDialTimeoutUnblocksWaitWithoutCancellingSession(t *testing.T) {
	withLowMemoryOverride(t, true)
	pskBytes, pskHex := makeTestPSK(0x91)
	relayAddr, _, stop := startLocalRelayAndEcho(t, pskBytes)
	defer stop()

	fecOff := false
	calibOff := false
	pmtuOff := false
	rawOb, err := NewOutbound(context.Background(), nil, boxlog.NewNOPFactory().NewLogger("ts-dial-race"), "ts-dial-race", Options{
		Server:    relayAddr,
		PSK:       pskHex,
		FEC:       &fecOff,
		Calibrate: &calibOff,
		PMTU:      &pmtuOff,
	})
	require.NoError(t, err)
	ob := rawOb.(*Outbound)

	// Simulate the startUDPClient timeout race where child startCtx is cancelled while parent sessCtx stays open.
	sessCtx, sessCancel := context.WithCancel(context.Background())
	defer sessCancel()
	orig, err := newPacketOriginator(sessCtx.Done(), ob.cfg.tunMTU, ob.cfg.tunAddr, ob.cfg.tunAddr6, ob.cfg.dnsResolver, true)
	require.NoError(t, err)
	defer func() { _ = orig.Close() }()

	cli, err := ob.buildUDPClient(context.Background(), orig, pskBytes, nil)
	require.NoError(t, err)

	startCtx, cancelStart := context.WithCancel(sessCtx)
	require.NoError(t, cli.Start(startCtx))

	// Cancel only startCtx (sessCtx remains alive) and wake orig before Wait; must not deadlock.
	cancelStart()
	orig.WakeRead()
	waited := make(chan struct{})
	go func() {
		cli.Wait()
		close(waited)
	}()
	select {
	case <-waited:
	case <-time.After(time.Second):
		t.Fatal("relay.Client.Wait deadlocked after child startCtx cancel + orig.WakeRead")
	}

	// Verify startUDPClient itself returns promptly when dialCtx is already cancelled before Start.
	canceledDial, cancelDial := context.WithCancel(context.Background())
	cancelDial()
	doneStart := make(chan error, 1)
	go func() {
		_, sErr := ob.startUDPClient(sessCtx, canceledDial, orig, pskBytes, nil)
		doneStart <- sErr
	}()
	select {
	case sErr := <-doneStart:
		require.Error(t, sErr)
	case <-time.After(time.Second):
		t.Fatal("startUDPClient hung on cancelled dialCtx")
	}
}

func TestPerSessionActivityIsolationAndIdleWatcherWake(t *testing.T) {
	withLowMemoryOverride(t, true)
	pskBytes, pskHex := makeTestPSK(0x92)
	relayAddr, echoAddr, stop := startLocalRelayAndEcho(t, pskBytes)
	defer stop()

	fecOff := false
	calibOff := false
	pmtuOff := false
	rawOb, err := NewOutbound(context.Background(), nil, boxlog.NewNOPFactory().NewLogger("ts-iso"), "ts-iso", Options{
		Server:      relayAddr,
		PSK:         pskHex,
		Transport:   TransportAuto,
		TCPServer:   "127.0.0.1:1",
		FEC:         &fecOff,
		Calibrate:   &calibOff,
		PMTU:        &pmtuOff,
		IdleTimeout: badoption.Duration(120 * time.Millisecond),
	})
	require.NoError(t, err)
	ob := rawOb.(*Outbound)

	scope := adapter.NewScope(context.Background(), boxlog.NewNOPFactory().NewLogger("scope"))
	require.NoError(t, ob.Start(adapter.StartStateInitialize, scope))
	require.NoError(t, ob.Start(adapter.StartStateStart, scope))
	defer func() { _ = ob.Close() }()

	// First session installs its own activityCh and wakes the parked idle watcher.
	c1, err := ob.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr(echoAddr))
	require.NoError(t, err)
	ob.mu.Lock()
	sess1Ch := ob.session.activityCh
	ob.mu.Unlock()
	require.NotNil(t, sess1Ch)
	require.NoError(t, c1.Close())

	// Idle watcher must wake and quiesce session 1 cleanly after idle_timeout.
	require.Eventually(t, func() bool {
		return ob.quiesceCount.Load() >= 1 && ob.activeActivityCh.Load() == nil
	}, 2*time.Second, 15*time.Millisecond)

	// Second session receives a fresh activityCh pointer isolated from session 1.
	c2, err := ob.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr(echoAddr))
	require.NoError(t, err)
	ob.mu.Lock()
	sess2Ch := ob.session.activityCh
	ob.mu.Unlock()
	require.NotNil(t, sess2Ch)
	assert.NotEqual(t, sess1Ch, sess2Ch)
	require.NoError(t, c2.Close())
}

func TestUploadPacerRTTScalingMemoryBackpressureAndInterrupts(t *testing.T) {
	var memBytes atomic.Uint64
	memBytes.Store(26 << 20)

	pacer := newUploadPacer(uploadPacerConfig{
		burstBytes:       32 << 10,
		sampleInterval:   5 * time.Millisecond,
		rttProvider:      func() time.Duration { return 200 * time.Millisecond },
		memProvider:      memBytes.Load,
		memLimitProvider: func() int64 { return 32 << 20 },
	})

	// With unbounded GOMEMLIMIT, phys_footprint throttling is disabled and full RTT-derived rate applies.
	rateUnbounded, cdUnbounded := pacer.rateBytesPerSec(200*time.Millisecond, 90<<20, math.MaxInt64)
	assert.Zero(t, cdUnbounded)
	assert.InDelta(t, float64(8<<20)/0.4, rateUnbounded, 1.0)

	// With 32 MiB GOMEMLIMIT (50 MiB iOS NE), watermarks are 34/38/41 MiB so normal traffic stays fast
	// while two-stage taper brakes before oom-killer (42 MiB).
	rateClean, cdClean := pacer.rateBytesPerSec(200*time.Millisecond, 32<<20, 32<<20)
	assert.Zero(t, cdClean)
	assert.InDelta(t, float64(8<<20)/0.4, rateClean, 1.0)
	rateSoftEdge, cdSoftEdge := pacer.rateBytesPerSec(200*time.Millisecond, 34<<20, 32<<20)
	assert.Zero(t, cdSoftEdge)
	assert.InDelta(t, rateClean, rateSoftEdge, 1.0)
	rateSoftMidTaper, cdSoftMidTaper := pacer.rateBytesPerSec(200*time.Millisecond, 36<<20, 32<<20)
	assert.Zero(t, cdSoftMidTaper)
	assert.InDelta(t, rateClean*0.75, rateSoftMidTaper, 1.0)
	rateMid, cdMid := pacer.rateBytesPerSec(200*time.Millisecond, 38<<20, 32<<20)
	assert.Equal(t, uploadPacerMidReclaimCooldown, cdMid)
	assert.InDelta(t, rateClean*0.50, rateMid, 1.0)
	rateMidHighTaper, cdMidHighTaper := pacer.rateBytesPerSec(200*time.Millisecond, 39<<20+512<<10, 32<<20)
	assert.Equal(t, uploadPacerMidReclaimCooldown, cdMidHighTaper)
	assert.InDelta(t, rateClean*0.325, rateMidHighTaper, 1.0)
	rateHigh, cdHigh := pacer.rateBytesPerSec(200*time.Millisecond, 41<<20, 32<<20)
	assert.Equal(t, uploadPacerHighReclaimCooldown, cdHigh)
	assert.InDelta(t, rateClean*0.15, rateHigh, 1.0)

	// Equal mid and high watermarks must select high scale cleanly without dividing by zero.
	equalMidHigh := newUploadPacer(uploadPacerConfig{
		nominalBudgetBytes: 8 << 20,
		softMemBytes:       34 << 20,
		midMemBytes:        38 << 20,
		highMemBytes:       38 << 20,
	})
	rateEqualHigh, cdEqualHigh := equalMidHigh.rateBytesPerSec(200*time.Millisecond, 38<<20, 32<<20)
	assert.Equal(t, uploadPacerHighReclaimCooldown, cdEqualHigh)
	assert.InDelta(t, rateClean*uploadPacerHighScale, rateEqualHigh, 1.0)

	// Extreme RTT values are clamped cleanly.
	rMin, _ := pacer.rateBytesPerSec(uploadPacerMinRTT, 32<<20, 32<<20)
	rTooLow, _ := pacer.rateBytesPerSec(1*time.Millisecond, 32<<20, 32<<20)
	assert.Equal(t, rMin, rTooLow)
	rMax, _ := pacer.rateBytesPerSec(uploadPacerMaxRTT, 32<<20, 32<<20)
	rTooHigh, _ := pacer.rateBytesPerSec(10*time.Second, 32<<20, 32<<20)
	assert.Equal(t, rMax, rTooHigh)

	closedCh := make(chan struct{})
	sessDone := make(chan struct{})
	dlNotify := make(chan struct{}, 1)

	// Small burst acquires immediately without blocking.
	require.NoError(t, pacer.acquire(32<<10, nil, dlNotify, closedCh, sessDone))

	// Epoch time (time.Unix(0, 0)) is a valid past deadline and must fail even when tokens are full.
	epochDeadline := func() time.Time { return time.Unix(0, 0) }
	require.ErrorIs(t, pacer.acquire(1024, epochDeadline, dlNotify, closedCh, sessDone), os.ErrDeadlineExceeded)

	// Mid/high pressure triggers async reclaim with distinct 5s/3s cooldowns and non-reentrant guard.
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
		memLimitProvider:   func() int64 { return 32 << 20 },
		reclaimFn: func() {
			gatedCalls.Add(1)
			reclaimStarted <- struct{}{}
			<-reclaimGate
		},
	})
	memBytes.Store(38 << 20)
	require.NoError(t, gatedPacer.acquire(16<<10, nil, dlNotify, closedCh, sessDone))
	<-reclaimStarted
	// Concurrent re-entry while reclaim is in flight must be suppressed even past cooldown.
	advanceClock(10 * time.Second)
	require.NoError(t, gatedPacer.acquire(16<<10, nil, dlNotify, closedCh, sessDone))
	assert.Equal(t, int32(1), gatedCalls.Load())
	close(reclaimGate)
	require.Eventually(t, func() bool { return !gatedPacer.reclaiming.Load() }, time.Second, 5*time.Millisecond)

	// Within mid 5s cooldown, no second reclaim fires; crossing high (3s cooldown) allows earlier reclaim.
	memBytes.Store(38 << 20)
	gatedPacer.mu.Lock()
	gatedPacer.lastReclaim = nowFn()
	gatedPacer.mu.Unlock()
	advanceClock(3*time.Second + 100*time.Millisecond)
	require.NoError(t, gatedPacer.acquire(16<<10, nil, dlNotify, closedCh, sessDone))
	assert.Equal(t, int32(1), gatedCalls.Load())

	memBytes.Store(41 << 20)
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
	mu                sync.Mutex
	chunks            []int
	shortOnCall       int
	calls             int
	closes            int
	lastReadDeadline  time.Time
	readDeadlineCalls int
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

func (s *stubChunkConn) Read([]byte) (int, error) { return 0, io.EOF }

func (s *stubChunkConn) Close() error {
	s.mu.Lock()
	s.closes++
	s.mu.Unlock()
	return nil
}

func (s *stubChunkConn) CloseWrite() error           { return nil }
func (s *stubChunkConn) LocalAddr() net.Addr         { return datagramAddr("127.0.0.1:1000") }
func (s *stubChunkConn) RemoteAddr() net.Addr        { return datagramAddr("198.51.100.1:443") }
func (s *stubChunkConn) SetDeadline(time.Time) error { return nil }
func (s *stubChunkConn) SetReadDeadline(t time.Time) error {
	s.mu.Lock()
	s.lastReadDeadline = t
	s.readDeadlineCalls++
	s.mu.Unlock()
	return nil
}
func (s *stubChunkConn) SetWriteDeadline(time.Time) error {
	return nil
}

type stubPacketConn struct {
	mu                sync.Mutex
	closes            int
	lastReadDeadline  time.Time
	readDeadlineCalls int
}

func (p *stubPacketConn) ReadFrom([]byte) (int, net.Addr, error) { return 0, nil, io.EOF }
func (p *stubPacketConn) WriteTo(b []byte, _ net.Addr) (int, error) {
	return len(b), nil
}
func (p *stubPacketConn) Close() error {
	p.mu.Lock()
	p.closes++
	p.mu.Unlock()
	return nil
}
func (p *stubPacketConn) LocalAddr() net.Addr {
	return &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 5353}
}
func (p *stubPacketConn) SetDeadline(time.Time) error { return nil }
func (p *stubPacketConn) SetReadDeadline(t time.Time) error {
	p.mu.Lock()
	p.lastReadDeadline = t
	p.readDeadlineCalls++
	p.mu.Unlock()
	return nil
}
func (p *stubPacketConn) SetWriteDeadline(time.Time) error { return nil }

type stubDatagramFlow struct {
	mu                sync.Mutex
	closes            atomic.Int32
	closedCh          chan struct{}
	closeOnce         sync.Once
	pending           [][]byte
	lastReadDeadline  time.Time
	readDeadlineCalls int
}

func newStubDatagramFlow(pending ...[]byte) *stubDatagramFlow {
	return &stubDatagramFlow{
		closedCh: make(chan struct{}),
		pending:  pending,
	}
}

func (f *stubDatagramFlow) SendDatagram([]byte) error { return nil }

func (f *stubDatagramFlow) ReadDatagram() ([]byte, error) {
	f.mu.Lock()
	if len(f.pending) > 0 {
		pkt := f.pending[0]
		f.pending = f.pending[1:]
		f.mu.Unlock()
		return pkt, nil
	}
	f.mu.Unlock()
	<-f.closedCh
	return nil, net.ErrClosed
}

func (f *stubDatagramFlow) SetReadDeadline(t time.Time) error {
	f.mu.Lock()
	f.lastReadDeadline = t
	f.readDeadlineCalls++
	f.mu.Unlock()
	return nil
}

func (f *stubDatagramFlow) Close() error {
	f.closes.Add(1)
	f.closeOnce.Do(func() { close(f.closedCh) })
	return nil
}

type captureBoxLogger struct {
	boxlog.ContextLogger
	mu       sync.Mutex
	messages []string
}

func (l *captureBoxLogger) Info(args ...any) {
	l.mu.Lock()
	l.messages = append(l.messages, "INFO "+fmt.Sprint(args...))
	l.mu.Unlock()
}

func (l *captureBoxLogger) Warn(args ...any) {
	l.mu.Lock()
	l.messages = append(l.messages, "WARN "+fmt.Sprint(args...))
	l.mu.Unlock()
}

func TestClosedWrappersReleaseReferencesAndBridgeBoxLogger(t *testing.T) {
	ob := &Outbound{}
	raw := &stubChunkConn{}
	wrapped := ob.wrapConn(raw, nil, nil, 0)
	wc, ok := wrapped.(*trackedWriteCloserConn)
	require.True(t, ok)

	require.NoError(t, wrapped.SetReadDeadline(time.Now().Add(time.Minute)))
	require.NoError(t, wrapped.Close())
	require.NoError(t, wrapped.Close())
	assert.Equal(t, 1, raw.closes)
	assert.True(t, raw.lastReadDeadline.IsZero(), "Close must clear upstream read deadline timer")
	assert.Nil(t, wc.conn.Load(), "Close must release underlying net.Conn pointer")
	assert.Equal(t, int64(0), ob.activeConns.Load())
	assert.Equal(t, "127.0.0.1:1000", wrapped.LocalAddr().String())
	assert.Equal(t, "198.51.100.1:443", wrapped.RemoteAddr().String())
	_, err := wrapped.Read(make([]byte, 8))
	require.ErrorIs(t, err, net.ErrClosed)
	_, err = wrapped.Write([]byte("x"))
	require.ErrorIs(t, err, net.ErrClosed)
	require.ErrorIs(t, wc.CloseWrite(), net.ErrClosed)
	require.ErrorIs(t, wrapped.SetDeadline(time.Now()), net.ErrClosed)
	require.ErrorIs(t, wrapped.SetReadDeadline(time.Now()), net.ErrClosed)
	require.ErrorIs(t, wrapped.SetWriteDeadline(time.Now()), net.ErrClosed)

	rawPC := &stubPacketConn{}
	wrappedPC := ob.wrapPacketConn(rawPC)
	tpc, ok := wrappedPC.(*trackedPacketConn)
	require.True(t, ok)
	require.NoError(t, wrappedPC.SetReadDeadline(time.Now().Add(time.Minute)))
	require.NoError(t, wrappedPC.Close())
	require.NoError(t, wrappedPC.Close())
	assert.Equal(t, 1, rawPC.closes)
	assert.True(t, rawPC.lastReadDeadline.IsZero())
	assert.Nil(t, tpc.pc.Load())
	assert.Equal(t, int64(0), ob.activeConns.Load())
	assert.Equal(t, "127.0.0.1:5353", wrappedPC.LocalAddr().String())
	_, _, err = wrappedPC.ReadFrom(make([]byte, 8))
	require.ErrorIs(t, err, net.ErrClosed)
	_, err = wrappedPC.WriteTo([]byte("x"), &net.UDPAddr{IP: net.IPv4(198, 51, 100, 1), Port: 53})
	require.ErrorIs(t, err, net.ErrClosed)
	require.ErrorIs(t, wrappedPC.SetDeadline(time.Now()), net.ErrClosed)
	require.ErrorIs(t, wrappedPC.SetReadDeadline(time.Now()), net.ErrClosed)
	require.ErrorIs(t, wrappedPC.SetWriteDeadline(time.Now()), net.ErrClosed)

	flow := newStubDatagramFlow()
	dc := newDatagramConn(flow, "198.51.100.1:53")
	require.NoError(t, dc.SetReadDeadline(time.Now().Add(time.Minute)))
	require.NoError(t, dc.Close())
	require.NoError(t, dc.Close())
	assert.Equal(t, int32(1), flow.closes.Load())
	assert.True(t, flow.lastReadDeadline.IsZero(), "datagramConn.Close must clear upstream deadline timer")
	assert.Nil(t, dc.flow.Load())
	_, err = dc.Write([]byte("dns"))
	require.ErrorIs(t, err, net.ErrClosed)

	// Verify datagramPacketConn.Close waits for active pumpFlow goroutines, clears their
	// 2-minute deadline timers, and leaves recvCh completely drained without post-close writes.
	dpc := newDatagramPacketConn(&relay.Client{}, 4, lowMemMaxDatagramFlows, lowMemDatagramFlowTimeout)
	pumpedFlow := newStubDatagramFlow([]byte("pkt-1"), []byte("pkt-2"), []byte("pkt-3"))
	pumpedEntry := &datagramFlowEntry{flow: pumpedFlow}
	dpc.mu.Lock()
	dpc.flows["198.51.100.1:53"] = pumpedEntry
	dpc.pumpWG.Add(1)
	dpc.mu.Unlock()
	go dpc.pumpFlow("198.51.100.1:53", &net.UDPAddr{IP: net.IPv4(198, 51, 100, 1), Port: 53}, pumpedEntry)
	require.Eventually(t, func() bool {
		pumpedFlow.mu.Lock()
		defer pumpedFlow.mu.Unlock()
		return pumpedFlow.readDeadlineCalls > 0
	}, time.Second, 2*time.Millisecond)

	var closeWG sync.WaitGroup
	for range 3 {
		closeWG.Go(func() {
			assert.NoError(t, dpc.Close())
		})
	}
	closeWG.Wait()

	assert.Nil(t, dpc.opener)
	assert.Empty(t, dpc.recvCh)
	pumpedFlow.mu.Lock()
	assert.True(t, pumpedFlow.lastReadDeadline.IsZero(), "pumpFlow teardown must clear deadline timer")
	pumpedFlow.mu.Unlock()
	_, err = dpc.WriteTo([]byte("x"), &net.UDPAddr{IP: net.IPv4(198, 51, 100, 1), Port: 53})
	require.ErrorIs(t, err, net.ErrClosed)

	// Verify formatBoxLogMessage redacts sensitive keys and embedded URI credentials.
	formatted := formatBoxLogMessage("dial failed for https://user:topsecret@example.com/sub?token=abc", []any{
		"psk", "deadbeef",
		"password", "hunter2",
		"err", "connect tsubasa://secretpass@198.51.100.1:8443?pin=1234",
		"btlbw_mbps", 95.6789,
	})
	assert.NotContains(t, formatted, "topsecret")
	assert.NotContains(t, formatted, "deadbeef")
	assert.NotContains(t, formatted, "hunter2")
	assert.NotContains(t, formatted, "secretpass")
	assert.Contains(t, formatted, "psk=[REDACTED]")
	assert.Contains(t, formatted, "password=[REDACTED]")
	assert.Contains(t, formatted, "btlbw_mbps=95.68")

	// Verify session lifecycle logs are forwarded to boxLogger for iOS OSLog/ring-buffer visibility.
	withLowMemoryOverride(t, true)
	pskBytes, pskHex := makeTestPSK(0x88)
	relayAddr, echoAddr, stop := startLocalRelayAndEcho(t, pskBytes)
	defer stop()

	capture := &captureBoxLogger{ContextLogger: boxlog.NewNOPFactory().NewLogger("cap")}
	fecOff := false
	calibOff := false
	pmtuOff := false
	rawOb, err := NewOutbound(context.Background(), nil, capture, "ts-log-bridge", Options{
		Server:      relayAddr,
		PSK:         pskHex,
		FEC:         &fecOff,
		Calibrate:   &calibOff,
		PMTU:        &pmtuOff,
		IdleTimeout: badoption.Duration(20 * time.Second),
	})
	require.NoError(t, err)
	logOb := rawOb.(*Outbound)
	scope := adapter.NewScope(context.Background(), boxlog.NewNOPFactory().NewLogger("scope"))
	require.NoError(t, logOb.Start(adapter.StartStateInitialize, scope))
	require.NoError(t, logOb.Start(adapter.StartStateStart, scope))
	conn, err := logOb.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr(echoAddr))
	require.NoError(t, err)
	require.NoError(t, conn.Close())
	require.NoError(t, logOb.Close())

	capture.mu.Lock()
	joined := bytes.Join(func() [][]byte {
		out := make([][]byte, 0, len(capture.messages))
		for _, m := range capture.messages {
			out = append(out, []byte(m))
		}
		return out
	}(), []byte("\n"))
	capture.mu.Unlock()
	assert.Contains(t, string(joined), "session_started")
	assert.Contains(t, string(joined), "session_stopped")
}

func TestTrackedConnChunkingDynamicDeadlineAndShortWriteGuard(t *testing.T) {
	ob := &Outbound{}
	fastPacer := newUploadPacer(uploadPacerConfig{
		nominalBudgetBytes: 8 << 20,
		burstBytes:         256 << 10,
		memLimitProvider:   func() int64 { return math.MaxInt64 },
	})
	raw := &stubChunkConn{}
	conn := ob.wrapConn(raw, nil, fastPacer, 0)
	defer func() { _ = conn.Close() }()

	n, err := conn.Write(make([]byte, 80<<10))
	require.NoError(t, err)
	assert.Equal(t, 80<<10, n)
	assert.Equal(t, []int{32 << 10, 32 << 10, 16 << 10}, raw.chunks)

	// Zero-byte nil-error underlying write must terminate with io.ErrShortWrite.
	shortRaw := &stubChunkConn{shortOnCall: 1}
	shortConn := ob.wrapConn(shortRaw, nil, fastPacer, 0)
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
	slowConn := ob.wrapConn(&stubChunkConn{}, nil, slowPacer, 0)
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

func TestLowMemoryAcquireSessionReclaimsOrphanedSessionAfterCallerTimeout(t *testing.T) {
	withLowMemoryOverride(t, true)

	pskBytes, pskHex := makeTestPSK(0x66)
	relayAddr, _, stop := startLocalRelayAndEcho(t, pskBytes)
	defer stop()

	fecOff := false
	calibOff := false
	pmtuOff := false
	rawOb, err := NewOutbound(context.Background(), nil, boxlog.NewNOPFactory().NewLogger("ts-orphan"), "ts-orphan", Options{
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

	// Caller times out immediately while background connectSession still completes against local server.
	expiredCtx, cancel := context.WithDeadline(context.Background(), time.Now().Add(-time.Millisecond))
	defer cancel()
	_, _, dialErr := ob.acquireSession(expiredCtx)
	require.ErrorIs(t, dialErr, context.DeadlineExceeded)

	// Once the background handshake finishes with zero waiting dialers, the orphaned session must be torn down immediately.
	require.Eventually(t, func() bool {
		ob.mu.Lock()
		defer ob.mu.Unlock()
		return ob.starting == nil && ob.session == nil
	}, 5*time.Second, 20*time.Millisecond, "orphaned session after caller timeout must not linger in low-memory mode")

	// Cross-round isolation: a delayed waiter from round 1 waking after round 2 starts must not
	// decrement round 2's waiter count or tear down round 2's healthy session.
	round1Done := make(chan struct{})
	round1 := &pendingStart{
		done:    round1Done,
		cancel:  func() {},
		waiters: 1,
		err:     errors.New("round-1-failed"),
	}
	ob.mu.Lock()
	ob.starting = round1
	ob.mu.Unlock()

	round1ErrCh := make(chan error, 1)
	go func() {
		_, _, r1Err := ob.acquireSession(context.Background())
		round1ErrCh <- r1Err
	}()
	require.Eventually(t, func() bool {
		ob.mu.Lock()
		defer ob.mu.Unlock()
		return round1.waiters == 2
	}, time.Second, 5*time.Millisecond)

	// Finish round 1 and immediately start a real round 2 acquireSession concurrently with round 1's waiter waking.
	ob.mu.Lock()
	ob.starting = nil
	close(round1Done)
	ob.mu.Unlock()

	round2Ctx, round2Cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer round2Cancel()
	sess2, release2, err2 := ob.acquireSession(round2Ctx)
	require.NoError(t, err2)
	require.NotNil(t, sess2)
	release2()

	require.ErrorContains(t, <-round1ErrCh, "round-1-failed")
	ob.mu.Lock()
	assert.Same(t, sess2, ob.session, "round-1 waiter wakeup must never corrupt round-2 session")
	ob.mu.Unlock()
}

func TestLowMemoryMeshEndpointBoundsAndExitIdleKeeper(t *testing.T) {
	withLowMemoryOverride(t, true)

	rawEP, err := NewMeshEndpoint(context.Background(), nil, boxlog.NewNOPFactory().NewLogger("mesh-lowmem"), MeshEndpointType, MeshEndpointOptions{
		StateDir:         t.TempDir(),
		Paths:            4,
		ConnWindow:       8 << 20,
		StreamWindow:     4 << 20,
		StreamSendBuffer: 512 << 10,
	})
	require.NoError(t, err)
	ep := rawEP.(*MeshEndpoint)
	assert.Equal(t, lowMemMaxPaths, ep.paths)
	assert.Equal(t, uint64(lowMemMeshMaxConnWindow), ep.connWindow)
	assert.Equal(t, uint64(lowMemMeshMaxStreamWindow), ep.streamWindow)
	assert.Equal(t, lowMemMeshMaxStreamSendBuffer, ep.streamSendBuffer)
	assert.False(t, ep.enableDHT, "mesh low-memory mode must default enable_dht to false")

	rawExit, err := NewMeshExitOutbound(context.Background(), nil, boxlog.NewNOPFactory().NewLogger("mesh-exit-lowmem"), "mesh-exit", MeshExitOptions{
		Endpoint: MeshEndpointType,
		ExitNode: "tokyo",
	})
	require.NoError(t, err)
	exitOb := rawExit.(*MeshExitOutbound)
	assert.NotNil(t, exitOb.pacer, "low-memory mesh exit must wire uploadPacer")

	// Verify tracked wrapper enforces 16 KiB copyMTU and releases activeConns on Close.
	rawConn := &stubChunkConn{}
	wrapped := exitOb.wrapConn(rawConn, nil, exitOb.pacer, lowMemCopyBufferMTU)
	mtuReader, ok := wrapped.(N.ReaderWithMTU)
	require.True(t, ok)
	assert.Equal(t, lowMemCopyBufferMTU, mtuReader.ReaderMTU())
	assert.Equal(t, int64(1), exitOb.activeConns.Load())

	var canceled atomic.Bool
	exitOb.mu.Lock()
	exitOb.exit = &relay.NodeExit{}
	exitOb.exitCancel = func() { canceled.Store(true) }
	exitOb.mu.Unlock()

	// Closing idle while a connection is active must keep the exit session alive.
	exitOb.SetKeepIdleConnections(false)
	assert.False(t, canceled.Load())

	// Once the last connection closes while unreferenced, the exit session is reclaimed immediately.
	require.NoError(t, wrapped.Close())
	assert.Equal(t, int64(0), exitOb.activeConns.Load())
	assert.True(t, canceled.Load())
}
