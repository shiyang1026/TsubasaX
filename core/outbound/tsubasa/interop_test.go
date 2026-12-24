package tsubasa_test

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"math/big"
	mrand "math/rand/v2"
	"net"
	"net/http"
	"net/netip"
	"os"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/AFK-in-RL/tsubasa/relay"
	"github.com/AFK-in-RL/tsubasa/sizing"
	"github.com/AFK-in-RL/tsubasa/streamconn"
	"github.com/sagernet/gvisor/pkg/buffer"
	"github.com/sagernet/gvisor/pkg/tcpip"
	"github.com/sagernet/gvisor/pkg/tcpip/adapters/gonet"
	"github.com/sagernet/gvisor/pkg/tcpip/header"
	"github.com/sagernet/gvisor/pkg/tcpip/link/channel"
	"github.com/sagernet/gvisor/pkg/tcpip/network/ipv4"
	"github.com/sagernet/gvisor/pkg/tcpip/stack"
	"github.com/sagernet/gvisor/pkg/tcpip/transport/tcp"
	"github.com/sagernet/gvisor/pkg/tcpip/transport/udp"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/engine"
	"github.com/shiyang1026/TsubasaX/core/outbound/tsubasa"
)

func testPSK(seed byte) ([]byte, string) {
	b := make([]byte, 32)
	for i := range b {
		b[i] = seed + byte(i)
	}
	return b, hex.EncodeToString(b)
}

func startTCPEchoServer(t *testing.T) string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(t, err)

	var (
		wg     sync.WaitGroup
		mu     sync.Mutex
		conns  = make(map[net.Conn]struct{})
		closed bool
	)

	t.Cleanup(func() {
		mu.Lock()
		closed = true
		active := make([]net.Conn, 0, len(conns))
		for c := range conns {
			active = append(active, c)
		}
		mu.Unlock()
		_ = ln.Close()
		for _, c := range active {
			_ = c.Close()
		}
		wg.Wait()
	})

	wg.Go(func() {
		for {
			conn, accErr := ln.Accept()
			if accErr != nil {
				return
			}
			mu.Lock()
			if closed {
				mu.Unlock()
				_ = conn.Close()
				return
			}
			conns[conn] = struct{}{}
			mu.Unlock()

			wg.Go(func() {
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
	return ln.Addr().String()
}

func startUDPEchoServer(t *testing.T) string {
	t.Helper()
	pc, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	require.NoError(t, err)

	var wg sync.WaitGroup
	t.Cleanup(func() {
		_ = pc.Close()
		wg.Wait()
	})

	wg.Go(func() {
		buf := make([]byte, 65535)
		for {
			n, from, rerr := pc.ReadFromUDP(buf)
			if rerr != nil {
				return
			}
			_, _ = pc.WriteToUDP(buf[:n], from)
		}
	})
	return pc.LocalAddr().String()
}

func runRelayServer(t *testing.T, srv *relay.Server, closer io.Closer) context.CancelFunc {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		_ = srv.Run(ctx)
	}()
	t.Cleanup(func() {
		cancel()
		if closer != nil {
			_ = closer.Close()
		}
		<-done
	})
	return cancel
}

func runStreamServer(t *testing.T, srv *relay.StreamServer, closer io.Closer) context.CancelFunc {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		_ = srv.Run(ctx)
	}()
	t.Cleanup(func() {
		cancel()
		if closer != nil {
			_ = closer.Close()
		}
		<-done
	})
	return cancel
}

// gvisorExitBridge emulates the gateway TUN exit side of tsubasa-tun in userspace
// (no root or OS TUN required), terminating inner IPv4 TCP/UDP echo traffic on exitIP:echoPort.
type gvisorExitBridge struct {
	udpConn *net.UDPConn
	stack   *stack.Stack
	ep      *channel.Endpoint
	tcpLn   *gonet.TCPListener
	udpEcho *gonet.UDPConn

	mu       sync.Mutex
	lastPeer *net.UDPAddr

	epMu     sync.RWMutex
	epClosed bool
}

func startGVisorExitBridge(t *testing.T, exitIP string, echoPort uint16) *net.UDPAddr {
	t.Helper()

	udpConn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	require.NoError(t, err)

	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	})
	ep := channel.New(512, 1500, "")
	require.Nil(t, s.CreateNIC(1, ep))

	ip := netip.MustParseAddr(exitIP).As4()
	require.Nil(t, s.AddProtocolAddress(1, tcpip.ProtocolAddress{
		Protocol:          ipv4.ProtocolNumber,
		AddressWithPrefix: tcpip.AddrFromSlice(ip[:]).WithPrefix(),
	}, stack.AddressProperties{}))
	s.SetRouteTable([]tcpip.Route{
		{Destination: header.IPv4EmptySubnet, NIC: 1},
	})

	tcpLn, err := gonet.ListenTCP(s, tcpip.FullAddress{
		NIC:  1,
		Addr: tcpip.AddrFromSlice(ip[:]),
		Port: echoPort,
	}, ipv4.ProtocolNumber)
	require.NoError(t, err)

	udpEcho, err := gonet.DialUDP(s, &tcpip.FullAddress{
		NIC:  1,
		Addr: tcpip.AddrFromSlice(ip[:]),
		Port: echoPort,
	}, nil, ipv4.ProtocolNumber)
	require.NoError(t, err)

	ctx, cancel := context.WithCancel(context.Background())
	bridge := &gvisorExitBridge{
		udpConn: udpConn,
		stack:   s,
		ep:      ep,
		tcpLn:   tcpLn,
		udpEcho: udpEcho,
	}

	var (
		wg       sync.WaitGroup
		connsMu  sync.Mutex
		tcpConns = make(map[net.Conn]struct{})
		stopping bool
	)

	t.Cleanup(func() {
		cancel()
		connsMu.Lock()
		stopping = true
		active := make([]net.Conn, 0, len(tcpConns))
		for c := range tcpConns {
			active = append(active, c)
		}
		connsMu.Unlock()

		_ = tcpLn.Close()
		for _, c := range active {
			_ = c.Close()
		}
		_ = udpEcho.Close()
		_ = udpConn.Close()

		bridge.epMu.Lock()
		bridge.epClosed = true
		bridge.epMu.Unlock()
		ep.Close()

		wg.Wait()
		s.Destroy()
	})

	// Relay -> gVisor
	wg.Go(func() {
		buf := make([]byte, 65535)
		for {
			n, peer, readErr := udpConn.ReadFromUDP(buf)
			if readErr != nil {
				return
			}
			bridge.mu.Lock()
			bridge.lastPeer = peer
			bridge.mu.Unlock()

			bridge.epMu.RLock()
			if bridge.epClosed {
				bridge.epMu.RUnlock()
				return
			}
			pkb := stack.NewPacketBuffer(stack.PacketBufferOptions{
				Payload: buffer.MakeWithData(buf[:n]),
			})
			ep.InjectInbound(header.IPv4ProtocolNumber, pkb)
			pkb.DecRef()
			bridge.epMu.RUnlock()
		}
	})

	// gVisor -> Relay
	wg.Go(func() {
		for {
			pkb := ep.ReadContext(ctx)
			if pkb == nil {
				return
			}
			view := pkb.ToBuffer()
			pkt := view.Flatten()
			view.Release()
			pkb.DecRef()

			bridge.mu.Lock()
			peer := bridge.lastPeer
			bridge.mu.Unlock()
			if peer != nil {
				_, _ = udpConn.WriteToUDP(pkt, peer)
			}
		}
	})

	// TCP echo inside exit stack
	wg.Go(func() {
		for {
			c, accErr := tcpLn.Accept()
			if accErr != nil {
				return
			}
			connsMu.Lock()
			if stopping {
				connsMu.Unlock()
				_ = c.Close()
				return
			}
			tcpConns[c] = struct{}{}
			connsMu.Unlock()

			wg.Go(func() {
				defer func() {
					connsMu.Lock()
					delete(tcpConns, c)
					connsMu.Unlock()
					_ = c.Close()
				}()
				_, _ = io.Copy(c, c)
			})
		}
	})

	// UDP echo inside exit stack
	wg.Go(func() {
		buf := make([]byte, 65535)
		for {
			n, from, readErr := udpEcho.ReadFrom(buf)
			if readErr != nil {
				return
			}
			_, _ = udpEcho.WriteTo(buf[:n], from)
		}
	})

	return udpConn.LocalAddr().(*net.UDPAddr)
}

// faultTap sits on loopback UDP between client and server to inject controlled
// packet loss, reordering, or full UDP blackholing.
type faultTap struct {
	listen      *net.UDPConn
	target      *net.UDPAddr
	lossPct     int
	reorderPct  int
	blackhole   atomic.Bool
	droppedPkts atomic.Uint64
}

func startFaultTap(t *testing.T, target *net.UDPAddr, lossPct, reorderPct int) *faultTap {
	t.Helper()
	ln, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	require.NoError(t, err)

	tap := &faultTap{
		listen:     ln,
		target:     target,
		lossPct:    lossPct,
		reorderPct: reorderPct,
	}

	ctx, cancel := context.WithCancel(context.Background())

	type clientFlow struct {
		upstream *net.UDPConn
		client   *net.UDPAddr
	}
	var (
		mu     sync.Mutex
		flows  = make(map[string]*clientFlow)
		closed bool
		wg     sync.WaitGroup
		rng    = mrand.New(mrand.NewPCG(42, 99))
		rngMu  sync.Mutex
	)

	t.Cleanup(func() {
		cancel()
		mu.Lock()
		closed = true
		active := make([]*net.UDPConn, 0, len(flows))
		for _, f := range flows {
			active = append(active, f.upstream)
		}
		mu.Unlock()
		_ = ln.Close()
		for _, up := range active {
			_ = up.Close()
		}
		wg.Wait()
	})

	shouldDrop := func() bool {
		if tap.blackhole.Load() {
			return true
		}
		if tap.lossPct <= 0 {
			return false
		}
		rngMu.Lock()
		v := rng.IntN(100)
		rngMu.Unlock()
		return v < tap.lossPct
	}
	shouldDelay := func() bool {
		if tap.reorderPct <= 0 {
			return false
		}
		rngMu.Lock()
		v := rng.IntN(100)
		rngMu.Unlock()
		return v < tap.reorderPct
	}

	spawnDelayed := func(fn func()) {
		mu.Lock()
		if closed {
			mu.Unlock()
			return
		}
		wg.Add(1)
		mu.Unlock()
		go func() {
			defer wg.Done()
			timer := time.NewTimer(15 * time.Millisecond)
			defer timer.Stop()
			select {
			case <-ctx.Done():
				return
			case <-timer.C:
				fn()
			}
		}()
	}

	wg.Go(func() {
		buf := make([]byte, 65535)
		for {
			n, from, readErr := ln.ReadFromUDP(buf)
			if readErr != nil {
				return
			}
			if shouldDrop() {
				tap.droppedPkts.Add(1)
				continue
			}

			key := from.String()
			mu.Lock()
			if closed {
				mu.Unlock()
				return
			}
			flow, ok := flows[key]
			if !ok {
				up, dialErr := net.DialUDP("udp", nil, target)
				if dialErr != nil {
					mu.Unlock()
					continue
				}
				flow = &clientFlow{upstream: up, client: from}
				flows[key] = flow
				wg.Add(1)
				go func(f *clientFlow) {
					defer wg.Done()
					defer f.upstream.Close()
					rbuf := make([]byte, 65535)
					for {
						rn, rerr := f.upstream.Read(rbuf)
						if rerr != nil {
							return
						}
						if ctx.Err() != nil {
							return
						}
						if shouldDrop() {
							tap.droppedPkts.Add(1)
							continue
						}
						pkt := append([]byte(nil), rbuf[:rn]...)
						if shouldDelay() {
							spawnDelayed(func() {
								_, _ = ln.WriteToUDP(pkt, f.client)
							})
						} else {
							_, _ = ln.WriteToUDP(pkt, f.client)
						}
					}
				}(flow)
			}
			mu.Unlock()

			pkt := append([]byte(nil), buf[:n]...)
			if shouldDelay() {
				up := flow.upstream
				spawnDelayed(func() {
					_, _ = up.Write(pkt)
				})
			} else {
				_, _ = flow.upstream.Write(pkt)
			}
		}
	})

	return tap
}

func (f *faultTap) Addr() string {
	return f.listen.LocalAddr().String()
}

func generateSelfSignedCert(t *testing.T, dnsName string) ([]byte, []byte) {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	require.NoError(t, err)

	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: dnsName},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		DNSNames:     []string{dnsName},
		IPAddresses:  []net.IP{net.IPv4(127, 0, 0, 1)},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &priv.PublicKey, priv)
	require.NoError(t, err)
	keyDER, err := x509.MarshalECPrivateKey(priv)
	require.NoError(t, err)

	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})
	return certPEM, keyPEM
}

func socks5Dial(t *testing.T, proxyAddr, targetHost string, targetPort uint16) net.Conn {
	t.Helper()
	conn, err := net.DialTimeout("tcp", proxyAddr, 5*time.Second)
	require.NoError(t, err)
	require.NoError(t, conn.SetDeadline(time.Now().Add(15*time.Second)))

	// Greeting: SOCKS5, 1 method, no-auth
	_, err = conn.Write([]byte{0x05, 0x01, 0x00})
	require.NoError(t, err)
	reply := make([]byte, 2)
	_, err = io.ReadFull(conn, reply)
	require.NoError(t, err)
	require.Equal(t, []byte{0x05, 0x00}, reply)

	// CONNECT request using domain address
	req := make([]byte, 0, 7+len(targetHost))
	req = append(req, 0x05, 0x01, 0x00, 0x03, byte(len(targetHost)))
	req = append(req, targetHost...)
	req = binary.BigEndian.AppendUint16(req, targetPort)
	_, err = conn.Write(req)
	require.NoError(t, err)

	hdr := make([]byte, 4)
	_, err = io.ReadFull(conn, hdr)
	require.NoError(t, err)
	require.Equal(t, byte(0x00), hdr[1], "SOCKS5 CONNECT failed with status %d", hdr[1])
	switch hdr[3] {
	case 0x01:
		_, err = io.ReadFull(conn, make([]byte, 6))
	case 0x03:
		lbuf := make([]byte, 1)
		_, err = io.ReadFull(conn, lbuf)
		require.NoError(t, err)
		_, err = io.ReadFull(conn, make([]byte, int(lbuf[0])+2))
	case 0x04:
		_, err = io.ReadFull(conn, make([]byte, 18))
	}
	require.NoError(t, err)
	require.NoError(t, conn.SetDeadline(time.Time{}))
	return conn
}

func fetchTelemetry(t *testing.T, baseURL, secret, query string) (int, tsubasa.TelemetryResponse) {
	t.Helper()
	req, err := http.NewRequestWithContext(context.Background(), http.MethodGet, baseURL+tsubasa.TelemetryPath+query, nil)
	require.NoError(t, err)
	if secret != "" {
		req.Header.Set("Authorization", "Bearer "+secret)
	}
	resp, err := http.DefaultClient.Do(req)
	require.NoError(t, err)
	defer resp.Body.Close()

	var out tsubasa.TelemetryResponse
	if resp.StatusCode == http.StatusOK {
		require.NoError(t, json.NewDecoder(resp.Body).Decode(&out))
	}
	return resp.StatusCode, out
}

func TestInteropTCPStreamsBBRThroughMixedInboundAndTelemetry(t *testing.T) {
	psk, pskHex := testPSK(0x11)
	echoAddr := startTCPEchoServer(t)
	exitUDP := startGVisorExitBridge(t, "198.51.100.10", 9000)

	srvConn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	require.NoError(t, err)

	srvCfg := relay.Config{
		PSK:        psk,
		MaxWire:    1452,
		Policy:     sizing.Auto,
		FEC:        relay.FECConfig{Enabled: true, MaxGen: 8, HARQ: true},
		Measure:    true,
		Obfs:       true,
		ObfsPrefix: "tls",
		Streams:    true,
		Dial: func(dialCtx context.Context, network, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(dialCtx, network, echoAddr)
		},
	}
	srv := relay.NewServer(srvConn, exitUDP, srvCfg)
	runRelayServer(t, srv, srvConn)

	// Reserve a free TCP port for mixed inbound so SOCKS5 client knows where to connect.
	probeLn, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(t, err)
	mixedPort := probeLn.Addr().(*net.TCPAddr).Port
	require.NoError(t, probeLn.Close())

	caps := engine.BuildCapabilities()
	clashSection := ""
	if caps.ClashAPI {
		clashSection = `,
			"experimental": {
				"clash_api": {
					"external_controller": "127.0.0.1:0",
					"secret": "telemetry-secret"
				}
			}`
	}

	coreCfg := fmt.Sprintf(`{
		"log": {"disabled": true},
		"inbounds": [
			{"type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": %d}
		],
		"outbounds": [
			{
				"type": "tsubasa",
				"tag": "ts-main",
				"server": %q,
				"psk": %q,
				"obfs": true,
				"obfs_prefix": "tls",
				"fec": true,
				"harq": true,
				"calibrate": false,
				"window": "none"
			}
		],
		"route": {"final": "ts-main"}%s
	}`, mixedPort, srvConn.LocalAddr().String(), pskHex, clashSection)

	inst, err := engine.New(context.Background(), engine.Options{
		ConfigJSON:           []byte(coreCfg),
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
	})
	require.NoError(t, err)
	require.NoError(t, inst.Start())
	defer func() { assert.NoError(t, inst.Close()) }()

	// Perform end-to-end TCP transfer through mixed SOCKS5 inbound -> outbound/tsubasa -> upstream Streams BBR -> echo.
	conn := socks5Dial(t, fmt.Sprintf("127.0.0.1:%d", mixedPort), "echo.interop.test", 80)
	defer conn.Close()

	payload := bytes.Repeat([]byte("oro-proxy-tsubasa-streams-bbr-"), 2048)
	errCh := make(chan error, 1)
	go func() {
		_, werr := conn.Write(payload)
		errCh <- werr
	}()

	got := make([]byte, len(payload))
	require.NoError(t, conn.SetReadDeadline(time.Now().Add(15*time.Second)))
	_, err = io.ReadFull(conn, got)
	require.NoError(t, err)
	require.NoError(t, <-errCh)
	assert.Equal(t, payload, got)

	if caps.ClashAPI {
		baseURL := "http://" + inst.ControlAPIAddr()

		code, _ := fetchTelemetry(t, baseURL, "", "")
		assert.Equal(t, http.StatusUnauthorized, code)

		code, _ = fetchTelemetry(t, baseURL, "wrong-secret", "")
		assert.Equal(t, http.StatusUnauthorized, code)

		code, snap := fetchTelemetry(t, baseURL, "telemetry-secret", "?tag=ts-main")
		require.Equal(t, http.StatusOK, code)
		require.Len(t, snap.Outbounds, 1)

		ob := snap.Outbounds[0]
		assert.Equal(t, "ts-main", ob.Tag)
		assert.Equal(t, "udp_streams_bbr", ob.ChannelMode)
		assert.Equal(t, "udp", ob.ActiveTransport)
		assert.False(t, ob.Quiesced)
		assert.True(t, ob.StreamsAvailable)
		assert.True(t, ob.Secured)
		assert.True(t, ob.FECEnabled)
		if engine.IsLowMemory() {
			assert.False(t, ob.HARQEnabled)
		} else {
			assert.True(t, ob.HARQEnabled)
		}
		assert.Greater(t, ob.BytesUp, uint64(0))
		assert.Greater(t, ob.BytesDown, uint64(0))

		code, _ = fetchTelemetry(t, baseURL, "telemetry-secret", "?tag=nonexistent")
		assert.Equal(t, http.StatusNotFound, code)
	}
}

func TestInteropUDPMultipathFECHARQUnderPacketLoss(t *testing.T) {
	psk, pskHex := testPSK(0x22)
	exitUDP := startGVisorExitBridge(t, "198.51.100.20", 9001)

	srvConn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	require.NoError(t, err)

	srvCfg := relay.Config{
		PSK:     psk,
		MaxWire: 1452,
		Policy:  sizing.Auto,
		FEC:     relay.FECConfig{Enabled: true, MaxGen: 8, MinRedundancy: 4, HARQ: true},
		Measure: true,
		Reorder: true,
	}
	srv := relay.NewServer(srvConn, exitUDP, srvCfg)
	runRelayServer(t, srv, srvConn)

	// Inject 15% packet loss and 10% reordering on UDP wire.
	tap := startFaultTap(t, srvConn.LocalAddr().(*net.UDPAddr), 15, 10)

	coreCfg := fmt.Sprintf(`{
		"log": {"disabled": true},
		"outbounds": [
			{
				"type": "tsubasa",
				"tag": "ts-fec",
				"server": %q,
				"psk": %q,
				"fec": true,
				"fec_max_gen": 8,
				"fec_min_redundancy": 4,
				"harq": true,
				"paths": 2,
				"measure": true,
				"calibrate": false,
				"window": "none"
			}
		],
		"route": {"final": "ts-fec"}
	}`, tap.Addr(), pskHex)

	inst, err := engine.New(context.Background(), engine.Options{
		ConfigJSON:           []byte(coreCfg),
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
	})
	require.NoError(t, err)
	require.NoError(t, inst.Start())
	defer func() { assert.NoError(t, inst.Close()) }()

	ob, ok := inst.Box().Outbound().Outbound("ts-fec")
	require.True(t, ok)

	dest := M.ParseSocksaddr("198.51.100.20:9001")
	pc, err := ob.ListenPacket(context.Background(), dest)
	require.NoError(t, err)
	defer pc.Close()

	const totalPackets = 60
	received := make(map[string]struct{}, totalPackets)
	doneCh := make(chan struct{})
	go func() {
		defer close(doneCh)
		buf := make([]byte, 2048)
		for len(received) < totalPackets {
			_ = pc.SetReadDeadline(time.Now().Add(4 * time.Second))
			n, _, readErr := pc.ReadFrom(buf)
			if readErr != nil {
				return
			}
			received[string(buf[:n])] = struct{}{}
		}
	}()

	for i := range totalPackets {
		msg := fmt.Sprintf("fec-packet-%03d-%s", i, bytes.Repeat([]byte("x"), 200))
		_, writeErr := pc.WriteTo([]byte(msg), dest)
		require.NoError(t, writeErr)
		time.Sleep(8 * time.Millisecond)
	}
	<-doneCh

	assert.GreaterOrEqual(t, len(received), totalPackets*85/100, "FEC+HARQ should recover nearly all lost packets")
	assert.Greater(t, tap.droppedPkts.Load(), uint64(0), "fault tap must have dropped packets")

	tsOb := ob.(*tsubasa.Outbound)
	snap := tsOb.Telemetry()
	assert.Equal(t, "udp_packet", snap.ChannelMode)
	assert.Greater(t, snap.FECDelivered, uint64(0))
	assert.Greater(t, snap.FECRecovered, uint64(0), "FEC must report recovered datagrams under 15% loss")
	assert.Greater(t, snap.FECRepairRate, 0.0)
	assert.GreaterOrEqual(t, len(snap.Paths), 2)
}

func TestInteropPortRangeHopAndAutoFallbackToTCPTLS(t *testing.T) {
	t.Run("port range exploration with hop", func(t *testing.T) {
		psk, pskHex := testPSK(0x33)
		echoAddr := startTCPEchoServer(t)
		exitUDP := startGVisorExitBridge(t, "198.51.100.30", 9002)

		// Find 3 contiguous free loopback UDP ports.
		var portSet *relay.PortSet
		var primaryAddr string
		for base := 24000; base < 26000; base += 10 {
			spec := fmt.Sprintf("127.0.0.1:%d-%d", base, base+2)
			ps, listenErr := relay.ListenPorts(spec, false)
			if listenErr == nil {
				portSet = ps.(*relay.PortSet)
				primaryAddr = fmt.Sprintf("127.0.0.1:%d", base)
				break
			}
		}
		require.NotNil(t, portSet, "failed to bind contiguous UDP port range")

		srvCfg := relay.Config{
			PSK:     psk,
			MaxWire: 1452,
			Policy:  sizing.Auto,
			FEC:     relay.FECConfig{Enabled: true, MaxGen: 8, HARQ: true},
			Streams: true,
			Dial: func(dialCtx context.Context, network, _ string) (net.Conn, error) {
				var d net.Dialer
				return d.DialContext(dialCtx, network, echoAddr)
			},
		}
		srv := relay.NewServer(portSet, exitUDP, srvCfg)
		runRelayServer(t, srv, portSet)

		coreCfg := fmt.Sprintf(`{
			"log": {"disabled": true},
			"outbounds": [{
				"type": "tsubasa",
				"tag": "ts-ports",
				"server": %q,
				"psk": %q,
				"paths": 2,
				"hop": "400ms",
				"calibrate": false,
				"window": "none"
			}],
			"route": {"final": "ts-ports"}
		}`, primaryAddr, pskHex)

		inst, err := engine.New(context.Background(), engine.Options{
			ConfigJSON:           []byte(coreCfg),
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
		})
		require.NoError(t, err)
		require.NoError(t, inst.Start())
		defer func() { assert.NoError(t, inst.Close()) }()

		ob, ok := inst.Box().Outbound().Outbound("ts-ports")
		require.True(t, ok)

		conn, err := ob.DialContext(context.Background(), "tcp", M.ParseSocksaddr("echo.test:80"))
		require.NoError(t, err)
		defer conn.Close()

		for _, msg := range [][]byte{[]byte("port-range-before-hop"), []byte("port-range-after-hop")} {
			_, err = conn.Write(msg)
			require.NoError(t, err)
			buf := make([]byte, len(msg))
			require.NoError(t, conn.SetReadDeadline(time.Now().Add(10*time.Second)))
			_, err = io.ReadFull(conn, buf)
			require.NoError(t, err)
			assert.Equal(t, msg, buf)
			time.Sleep(550 * time.Millisecond)
		}
	})

	t.Run("auto transport falls back to tcp/tls when udp is blackholed", func(t *testing.T) {
		psk, pskHex := testPSK(0x44)
		exitUDP := startGVisorExitBridge(t, "198.51.100.40", 9003)

		// Blackhole UDP socket that silently drops everything.
		blackholeUDP, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
		require.NoError(t, err)
		var bhWG sync.WaitGroup
		t.Cleanup(func() {
			_ = blackholeUDP.Close()
			bhWG.Wait()
		})
		bhWG.Go(func() {
			buf := make([]byte, 4096)
			for {
				if _, _, rerr := blackholeUDP.ReadFromUDP(buf); rerr != nil {
					return
				}
			}
		})

		certPEM, keyPEM := generateSelfSignedCert(t, "fallback.tsubasa.test")
		tlsConf, err := streamconn.ServerTLSConfig(certPEM, keyPEM)
		require.NoError(t, err)

		tcpLn, err := tls.Listen("tcp", "127.0.0.1:0", tlsConf)
		require.NoError(t, err)

		streamSrv := relay.NewStreamServer(tcpLn, exitUDP, relay.Config{
			PSK:     psk,
			MaxWire: 1452,
			Policy:  sizing.Auto,
		})
		runStreamServer(t, streamSrv, tcpLn)

		coreCfg := fmt.Sprintf(`{
			"log": {"disabled": true},
			"outbounds": [{
				"type": "tsubasa",
				"tag": "ts-fallback",
				"server": %q,
				"tcp_server": %q,
				"transport": "auto",
				"fallback_timeout": "800ms",
				"sni": "fallback.tsubasa.test",
				"tls_insecure": true,
				"psk": %q,
				"calibrate": false,
				"window": "none"
			}],
			"route": {"final": "ts-fallback"}
		}`, blackholeUDP.LocalAddr().String(), tcpLn.Addr().String(), pskHex)

		inst, err := engine.New(context.Background(), engine.Options{
			ConfigJSON:           []byte(coreCfg),
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
		})
		require.NoError(t, err)
		require.NoError(t, inst.Start())
		defer func() { assert.NoError(t, inst.Close()) }()

		ob, ok := inst.Box().Outbound().Outbound("ts-fallback")
		require.True(t, ok)

		// Dial TCP through gVisor originator -> TLS StreamClient -> StreamServer -> gVisor exit echo.
		conn, err := ob.DialContext(context.Background(), "tcp", M.ParseSocksaddr("198.51.100.40:9003"))
		require.NoError(t, err)
		defer conn.Close()

		want := []byte("hello-over-tls-fallback")
		_, err = conn.Write(want)
		require.NoError(t, err)
		got := make([]byte, len(want))
		require.NoError(t, conn.SetReadDeadline(time.Now().Add(10*time.Second)))
		_, err = io.ReadFull(conn, got)
		require.NoError(t, err)
		assert.Equal(t, want, got)

		snap := ob.(*tsubasa.Outbound).Telemetry()
		assert.Equal(t, "tcp_tls", snap.ChannelMode)
		assert.Equal(t, "tcp_tls", snap.ActiveTransport)
		assert.GreaterOrEqual(t, snap.FallbackCount, uint64(1))
	})
}

func TestInteropFailoverIdleQuiesceAndWake(t *testing.T) {
	t.Run("disconnect failover to backup server", func(t *testing.T) {
		psk, pskHex := testPSK(0x55)
		echoAddr := startTCPEchoServer(t)
		exitUDP := startGVisorExitBridge(t, "198.51.100.50", 9004)

		startSrv := func() (*net.UDPConn, string, context.CancelFunc) {
			conn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
			require.NoError(t, err)
			srv := relay.NewServer(conn, exitUDP, relay.Config{
				PSK:     psk,
				MaxWire: 1452,
				Policy:  sizing.Auto,
				Streams: true,
				Dial: func(dialCtx context.Context, network, _ string) (net.Conn, error) {
					var d net.Dialer
					return d.DialContext(dialCtx, network, echoAddr)
				},
			})
			cancel := runRelayServer(t, srv, conn)
			return conn, conn.LocalAddr().String(), cancel
		}

		conn1, _, cancel1 := startSrv()
		primaryTap := startFaultTap(t, conn1.LocalAddr().(*net.UDPAddr), 0, 0)

		_, addr2, _ := startSrv()

		coreCfg := fmt.Sprintf(`{
			"log": {"disabled": true},
			"outbounds": [{
				"type": "tsubasa",
				"tag": "ts-fo",
				"server": %q,
				"servers": [%q],
				"psk": %q,
				"failover": "1s",
				"calibrate": false,
				"window": "none"
			}],
			"route": {"final": "ts-fo"}
		}`, primaryTap.Addr(), addr2, pskHex)

		inst, err := engine.New(context.Background(), engine.Options{
			ConfigJSON:           []byte(coreCfg),
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
		})
		require.NoError(t, err)
		require.NoError(t, inst.Start())
		defer func() { assert.NoError(t, inst.Close()) }()

		ob, ok := inst.Box().Outbound().Outbound("ts-fo")
		require.True(t, ok)

		// Verify initial traffic through primary.
		c1, err := ob.DialContext(context.Background(), "tcp", M.ParseSocksaddr("echo.test:80"))
		require.NoError(t, err)
		_, err = c1.Write([]byte("first"))
		require.NoError(t, err)
		b1 := make([]byte, 5)
		require.NoError(t, c1.SetReadDeadline(time.Now().Add(5*time.Second)))
		_, err = io.ReadFull(c1, b1)
		require.NoError(t, err)
		assert.Equal(t, []byte("first"), b1)
		_ = c1.Close()

		// Blackhole primary path and stop primary server to inject network partition.
		primaryTap.blackhole.Store(true)
		cancel1()

		// Trigger outbound traffic so failoverLoop detects silence and rotates to backup.
		require.Eventually(t, func() bool {
			c, derr := ob.DialContext(context.Background(), "tcp", M.ParseSocksaddr("echo.test:80"))
			if derr != nil {
				return false
			}
			defer c.Close()
			_ = c.SetDeadline(time.Now().Add(800 * time.Millisecond))
			if _, werr := c.Write([]byte("second")); werr != nil {
				return false
			}
			buf := make([]byte, 6)
			if _, rerr := io.ReadFull(c, buf); rerr != nil {
				return false
			}
			return string(buf) == "second" && ob.(*tsubasa.Outbound).Telemetry().ActiveServer == addr2
		}, 12*time.Second, 300*time.Millisecond)
	})

	t.Run("idle quiesce and transparent wake on next connection", func(t *testing.T) {
		psk, pskHex := testPSK(0x66)
		echoAddr := startTCPEchoServer(t)
		exitUDP := startGVisorExitBridge(t, "198.51.100.60", 9005)

		srvConn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
		require.NoError(t, err)

		srv := relay.NewServer(srvConn, exitUDP, relay.Config{
			PSK:     psk,
			MaxWire: 1452,
			Policy:  sizing.Auto,
			Streams: true,
			Dial: func(dialCtx context.Context, network, _ string) (net.Conn, error) {
				var d net.Dialer
				return d.DialContext(dialCtx, network, echoAddr)
			},
		})
		runRelayServer(t, srv, srvConn)

		coreCfg := fmt.Sprintf(`{
			"log": {"disabled": true},
			"outbounds": [{
				"type": "tsubasa",
				"tag": "ts-idle",
				"server": %q,
				"psk": %q,
				"idle_timeout": "350ms",
				"calibrate": false,
				"window": "none"
			}],
			"route": {"final": "ts-idle"}
		}`, srvConn.LocalAddr().String(), pskHex)

		inst, err := engine.New(context.Background(), engine.Options{
			ConfigJSON:           []byte(coreCfg),
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
		})
		require.NoError(t, err)
		require.NoError(t, inst.Start())
		defer func() { assert.NoError(t, inst.Close()) }()

		ob, ok := inst.Box().Outbound().Outbound("ts-idle")
		require.True(t, ok)
		tsOb := ob.(*tsubasa.Outbound)

		// Lazy start: must start quiesced until first connection.
		assert.True(t, tsOb.Telemetry().Quiesced)
		assert.Equal(t, "idle", tsOb.Telemetry().ChannelMode)

		roundTrip := func(msg string) {
			c, derr := ob.DialContext(context.Background(), "tcp", M.ParseSocksaddr("echo.test:80"))
			require.NoError(t, derr)
			_, werr := c.Write([]byte(msg))
			require.NoError(t, werr)
			buf := make([]byte, len(msg))
			require.NoError(t, c.SetReadDeadline(time.Now().Add(5*time.Second)))
			_, rerr := io.ReadFull(c, buf)
			require.NoError(t, rerr)
			assert.Equal(t, msg, string(buf))
			require.NoError(t, c.Close())
		}

		roundTrip("wake-1")
		assert.False(t, tsOb.Telemetry().Quiesced)

		// Wait for automatic idle quiesce once active connections reach zero.
		require.Eventually(t, func() bool {
			snap := tsOb.Telemetry()
			return snap.Quiesced && snap.ChannelMode == "idle" && snap.QuiesceCount >= 1
		}, 5*time.Second, 50*time.Millisecond)

		// Next request must transparently wake session.
		roundTrip("wake-2")
		assert.False(t, tsOb.Telemetry().Quiesced)

		// Explicit CloseIdleConnections must quiesce immediately.
		tsOb.CloseIdleConnections()
		assert.True(t, tsOb.Telemetry().Quiesced)
		assert.GreaterOrEqual(t, tsOb.Telemetry().QuiesceCount, uint64(2))
	})
}

func TestInteropLookTLSAndQUIC(t *testing.T) {
	t.Run("look=tls over tcp stream", func(t *testing.T) {
		psk, pskHex := testPSK(0x77)
		exitUDP := startGVisorExitBridge(t, "198.51.100.70", 9006)

		tcpLn, err := net.Listen("tcp", "127.0.0.1:0")
		require.NoError(t, err)

		srv := relay.NewStreamServer(tcpLn, exitUDP, relay.Config{
			PSK:     psk,
			MaxWire: 1452,
			Policy:  sizing.Auto,
			Look:    "tls",
		})
		runStreamServer(t, srv, tcpLn)

		coreCfg := fmt.Sprintf(`{
			"log": {"disabled": true},
			"outbounds": [{
				"type": "tsubasa",
				"tag": "ts-look-tls",
				"server": %q,
				"psk": %q,
				"transport": "tcp",
				"look": "tls",
				"sni": "www.example.com",
				"calibrate": false,
				"window": "none"
			}],
			"route": {"final": "ts-look-tls"}
		}`, tcpLn.Addr().String(), pskHex)

		inst, err := engine.New(context.Background(), engine.Options{
			ConfigJSON:           []byte(coreCfg),
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
		})
		require.NoError(t, err)
		require.NoError(t, inst.Start())
		defer func() { assert.NoError(t, inst.Close()) }()

		ob, ok := inst.Box().Outbound().Outbound("ts-look-tls")
		require.True(t, ok)

		conn, err := ob.DialContext(context.Background(), "tcp", M.ParseSocksaddr("198.51.100.70:9006"))
		require.NoError(t, err)
		defer conn.Close()

		want := []byte("look-tls-mimicry")
		_, err = conn.Write(want)
		require.NoError(t, err)
		got := make([]byte, len(want))
		require.NoError(t, conn.SetReadDeadline(time.Now().Add(10*time.Second)))
		_, err = io.ReadFull(conn, got)
		require.NoError(t, err)
		assert.Equal(t, want, got)
	})

	t.Run("look=quic over udp", func(t *testing.T) {
		psk, pskHex := testPSK(0x88)
		echoAddr := startTCPEchoServer(t)
		exitUDP := startGVisorExitBridge(t, "198.51.100.80", 9007)

		srvConn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
		require.NoError(t, err)

		srv := relay.NewServer(srvConn, exitUDP, relay.Config{
			PSK:     psk,
			MaxWire: 1452,
			Policy:  sizing.Auto,
			Look:    "quic",
			Streams: true,
			Dial: func(dialCtx context.Context, network, _ string) (net.Conn, error) {
				var d net.Dialer
				return d.DialContext(dialCtx, network, echoAddr)
			},
		})
		runRelayServer(t, srv, srvConn)

		coreCfg := fmt.Sprintf(`{
			"log": {"disabled": true},
			"outbounds": [{
				"type": "tsubasa",
				"tag": "ts-look-quic",
				"server": %q,
				"psk": %q,
				"transport": "udp",
				"look": "quic",
				"sni": "www.example.com",
				"calibrate": false,
				"window": "none"
			}],
			"route": {"final": "ts-look-quic"}
		}`, srvConn.LocalAddr().String(), pskHex)

		inst, err := engine.New(context.Background(), engine.Options{
			ConfigJSON:           []byte(coreCfg),
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
		})
		require.NoError(t, err)
		require.NoError(t, inst.Start())
		defer func() { assert.NoError(t, inst.Close()) }()

		ob, ok := inst.Box().Outbound().Outbound("ts-look-quic")
		require.True(t, ok)

		conn, err := ob.DialContext(context.Background(), "tcp", M.ParseSocksaddr("echo.test:80"))
		require.NoError(t, err)
		defer conn.Close()

		want := []byte("look-quic-mimicry")
		_, err = conn.Write(want)
		require.NoError(t, err)
		got := make([]byte, len(want))
		require.NoError(t, conn.SetReadDeadline(time.Now().Add(10*time.Second)))
		_, err = io.ReadFull(conn, got)
		require.NoError(t, err)
		assert.Equal(t, want, got)
	})
}

func TestInteropRuntimeFallbackAfterUDPBlackhole(t *testing.T) {
	psk, pskHex := testPSK(0x91)
	echoAddr := startTCPEchoServer(t)
	exitUDP := startGVisorExitBridge(t, "198.51.100.90", 9008)

	udpSrvConn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	require.NoError(t, err)
	udpSrv := relay.NewServer(udpSrvConn, exitUDP, relay.Config{
		PSK:     psk,
		MaxWire: 1452,
		Policy:  sizing.Auto,
		Streams: true,
		Dial: func(dialCtx context.Context, network, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(dialCtx, network, echoAddr)
		},
	})
	runRelayServer(t, udpSrv, udpSrvConn)
	tap := startFaultTap(t, udpSrvConn.LocalAddr().(*net.UDPAddr), 0, 0)

	certPEM, keyPEM := generateSelfSignedCert(t, "runtime.tsubasa.test")
	tlsConf, err := streamconn.ServerTLSConfig(certPEM, keyPEM)
	require.NoError(t, err)
	tcpLn, err := tls.Listen("tcp", "127.0.0.1:0", tlsConf)
	require.NoError(t, err)
	streamSrv := relay.NewStreamServer(tcpLn, exitUDP, relay.Config{
		PSK:     psk,
		MaxWire: 1452,
		Policy:  sizing.Auto,
	})
	runStreamServer(t, streamSrv, tcpLn)

	coreCfg := fmt.Sprintf(`{
		"log": {"disabled": true},
		"outbounds": [{
			"type": "tsubasa",
			"tag": "ts-runtime-fb",
			"server": %q,
			"tcp_server": %q,
			"transport": "auto",
			"fallback_timeout": "1s",
			"sni": "runtime.tsubasa.test",
			"tls_insecure": true,
			"psk": %q,
			"calibrate": false,
			"window": "none"
		}],
		"route": {"final": "ts-runtime-fb"}
	}`, tap.Addr(), tcpLn.Addr().String(), pskHex)

	inst, err := engine.New(context.Background(), engine.Options{
		ConfigJSON:           []byte(coreCfg),
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
	})
	require.NoError(t, err)
	require.NoError(t, inst.Start())
	defer func() { assert.NoError(t, inst.Close()) }()

	ob, ok := inst.Box().Outbound().Outbound("ts-runtime-fb")
	require.True(t, ok)
	tsOb := ob.(*tsubasa.Outbound)

	c1, err := ob.DialContext(context.Background(), "tcp", M.ParseSocksaddr("echo.test:80"))
	require.NoError(t, err)
	defer c1.Close()

	_, err = c1.Write([]byte("before-blackhole"))
	require.NoError(t, err)
	b1 := make([]byte, len("before-blackhole"))
	require.NoError(t, c1.SetReadDeadline(time.Now().Add(5*time.Second)))
	_, err = io.ReadFull(c1, b1)
	require.NoError(t, err)
	assert.Equal(t, "before-blackhole", string(b1))
	assert.Equal(t, "udp_streams_bbr", tsOb.Telemetry().ChannelMode)

	// Blackhole UDP mid-session and keep sending on the active stream so runtime monitor detects stall.
	tap.blackhole.Store(true)
	_, _ = c1.Write([]byte("stalled-payload"))

	require.Eventually(t, func() bool {
		_, _ = c1.Write([]byte("probe"))
		snap := tsOb.Telemetry()
		return snap.ChannelMode == "tcp_tls" && snap.FallbackCount >= 1
	}, 10*time.Second, 200*time.Millisecond)

	// New connections must now traverse the TLS fallback channel cleanly.
	c2, err := ob.DialContext(context.Background(), "tcp", M.ParseSocksaddr("198.51.100.90:9008"))
	require.NoError(t, err)
	defer c2.Close()

	want := []byte("after-runtime-fallback")
	_, err = c2.Write(want)
	require.NoError(t, err)
	got := make([]byte, len(want))
	require.NoError(t, c2.SetReadDeadline(time.Now().Add(10*time.Second)))
	_, err = io.ReadFull(c2, got)
	require.NoError(t, err)
	assert.Equal(t, want, got)
}

func TestInteropUDPOverStream(t *testing.T) {
	psk, pskHex := testPSK(0x92)
	udpEchoAddr := startUDPEchoServer(t)
	exitUDP := startGVisorExitBridge(t, "198.51.100.92", 9009)

	srvConn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	require.NoError(t, err)
	srv := relay.NewServer(srvConn, exitUDP, relay.Config{
		PSK:     psk,
		MaxWire: 1452,
		Policy:  sizing.Auto,
		Streams: true,
		Dial: func(dialCtx context.Context, network, _ string) (net.Conn, error) {
			var d net.Dialer
			if network == "udp" {
				return d.DialContext(dialCtx, "udp", udpEchoAddr)
			}
			return nil, fmt.Errorf("unexpected network %s", network)
		},
	})
	runRelayServer(t, srv, srvConn)

	coreCfg := fmt.Sprintf(`{
		"log": {"disabled": true},
		"outbounds": [{
			"type": "tsubasa",
			"tag": "ts-uos",
			"server": %q,
			"psk": %q,
			"udp_over_stream": true,
			"calibrate": false,
			"window": "none"
		}],
		"route": {"final": "ts-uos"}
	}`, srvConn.LocalAddr().String(), pskHex)

	inst, err := engine.New(context.Background(), engine.Options{
		ConfigJSON:           []byte(coreCfg),
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
	})
	require.NoError(t, err)
	require.NoError(t, inst.Start())
	defer func() { assert.NoError(t, inst.Close()) }()

	ob, ok := inst.Box().Outbound().Outbound("ts-uos")
	require.True(t, ok)

	dest := M.ParseSocksaddr("198.51.100.92:9009")

	// DialContext("udp") over stream datagram flow.
	dc, err := ob.DialContext(context.Background(), "udp", dest)
	require.NoError(t, err)
	defer dc.Close()
	_, err = dc.Write([]byte("uos-dial-echo"))
	require.NoError(t, err)
	buf := make([]byte, 64)
	require.NoError(t, dc.SetReadDeadline(time.Now().Add(5*time.Second)))
	n, err := dc.Read(buf)
	require.NoError(t, err)
	assert.Equal(t, "uos-dial-echo", string(buf[:n]))

	// ListenPacket over stream datagramPacketConn + deadline semantics.
	pc, err := ob.ListenPacket(context.Background(), dest)
	require.NoError(t, err)
	defer pc.Close()
	assert.NotNil(t, pc.LocalAddr())

	// Datagrams in tsubasa/internal/stream expire after datagramMaxAge (50ms) under heavy -race scheduling jitter.
	var from net.Addr
	for attempt := range 5 {
		_, err = pc.WriteTo([]byte("uos-packet-echo"), dest)
		require.NoError(t, err)
		require.NoError(t, pc.SetReadDeadline(time.Now().Add(time.Second)))
		n, from, err = pc.ReadFrom(buf)
		if err == nil {
			break
		}
		if !errors.Is(err, os.ErrDeadlineExceeded) || attempt == 4 {
			require.NoError(t, err)
		}
	}
	assert.Equal(t, "uos-packet-echo", string(buf[:n]))
	assert.NotNil(t, from)

	require.NoError(t, pc.SetReadDeadline(time.Now().Add(80*time.Millisecond)))
	_, _, err = pc.ReadFrom(buf)
	require.ErrorIs(t, err, os.ErrDeadlineExceeded)
}

func TestInteropViaRelayChain(t *testing.T) {
	hopPSK, hopPSKHex := testPSK(0xA1)
	endPSK, endPSKHex := testPSK(0xA2)
	echoAddr := startTCPEchoServer(t)
	exitUDP := startGVisorExitBridge(t, "198.51.100.95", 9010)

	carrierConn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	require.NoError(t, err)

	hopCfg := relay.Config{
		PSK:     hopPSK,
		MaxWire: 1452,
		Policy:  sizing.Auto,
		FEC:     relay.FECConfig{Enabled: true, MaxGen: 8, HARQ: true},
		Reorder: true,
	}
	carrier, wire := relay.NewCarrier(carrierConn, hopCfg)
	runRelayServer(t, carrier, carrierConn)

	innerWire, _ := relay.CarriedSizes(1452)
	endSrv := relay.NewServer(wire, exitUDP, relay.Config{
		PSK:     endPSK,
		MaxWire: innerWire,
		Policy:  sizing.Auto,
		Streams: true,
		Dial: func(dialCtx context.Context, network, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(dialCtx, network, echoAddr)
		},
	})
	runRelayServer(t, endSrv, wire)

	coreCfg := fmt.Sprintf(`{
		"log": {"disabled": true},
		"outbounds": [{
			"type": "tsubasa",
			"tag": "ts-via-chain",
			"server": %q,
			"psk": %q,
			"via_psk": %q,
			"fec": true,
			"harq": true,
			"calibrate": false,
			"window": "none"
		}],
		"route": {"final": "ts-via-chain"}
	}`, carrierConn.LocalAddr().String(), endPSKHex, hopPSKHex)

	inst, err := engine.New(context.Background(), engine.Options{
		ConfigJSON:           []byte(coreCfg),
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
	})
	require.NoError(t, err)
	require.NoError(t, inst.Start())
	defer func() { assert.NoError(t, inst.Close()) }()

	ob, ok := inst.Box().Outbound().Outbound("ts-via-chain")
	require.True(t, ok)

	conn, err := ob.DialContext(context.Background(), "tcp", M.ParseSocksaddr("echo.via.test:80"))
	require.NoError(t, err)
	defer conn.Close()

	want := []byte("carried-session-through-via-relay-chain")
	_, err = conn.Write(want)
	require.NoError(t, err)
	got := make([]byte, len(want))
	require.NoError(t, conn.SetReadDeadline(time.Now().Add(10*time.Second)))
	_, err = io.ReadFull(conn, got)
	require.NoError(t, err)
	assert.Equal(t, want, got)
}

func TestInteropTLSPinVerification(t *testing.T) {
	psk, pskHex := testPSK(0xB1)
	exitUDP := startGVisorExitBridge(t, "198.51.100.96", 9011)

	certPEM, keyPEM := generateSelfSignedCert(t, "pinned.tsubasa.test")
	block, _ := pem.Decode(certPEM)
	require.NotNil(t, block)
	certPin := sha256.Sum256(block.Bytes)
	certPinHex := hex.EncodeToString(certPin[:])

	tlsConf, err := streamconn.ServerTLSConfig(certPEM, keyPEM)
	require.NoError(t, err)
	tcpLn, err := tls.Listen("tcp", "127.0.0.1:0", tlsConf)
	require.NoError(t, err)

	streamSrv := relay.NewStreamServer(tcpLn, exitUDP, relay.Config{
		PSK:     psk,
		MaxWire: 1452,
		Policy:  sizing.Auto,
	})
	runStreamServer(t, streamSrv, tcpLn)

	t.Run("accepts matching leaf sha256 pin without tls_insecure", func(t *testing.T) {
		coreCfg := fmt.Sprintf(`{
			"log": {"disabled": true},
			"outbounds": [{
				"type": "tsubasa",
				"tag": "ts-pin-ok",
				"server": %q,
				"transport": "tcp",
				"sni": "pinned.tsubasa.test",
				"tls_pin": %q,
				"psk": %q,
				"calibrate": false,
				"window": "none"
			}],
			"route": {"final": "ts-pin-ok"}
		}`, tcpLn.Addr().String(), certPinHex, pskHex)

		inst, nerr := engine.New(context.Background(), engine.Options{
			ConfigJSON:           []byte(coreCfg),
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
		})
		require.NoError(t, nerr)
		require.NoError(t, inst.Start())
		defer func() { assert.NoError(t, inst.Close()) }()

		ob, ok := inst.Box().Outbound().Outbound("ts-pin-ok")
		require.True(t, ok)

		conn, derr := ob.DialContext(context.Background(), "tcp", M.ParseSocksaddr("198.51.100.96:9011"))
		require.NoError(t, derr)
		defer conn.Close()

		want := []byte("pinned-tls-verified")
		_, werr := conn.Write(want)
		require.NoError(t, werr)
		got := make([]byte, len(want))
		require.NoError(t, conn.SetReadDeadline(time.Now().Add(10*time.Second)))
		_, rerr := io.ReadFull(conn, got)
		require.NoError(t, rerr)
		assert.Equal(t, want, got)
	})

	t.Run("rejects mismatched leaf sha256 pin", func(t *testing.T) {
		wrongPin := bytes.Repeat([]byte{0xAA}, sha256.Size)
		coreCfg := fmt.Sprintf(`{
			"log": {"disabled": true},
			"outbounds": [{
				"type": "tsubasa",
				"tag": "ts-pin-bad",
				"server": %q,
				"transport": "tcp",
				"sni": "pinned.tsubasa.test",
				"tls_pin": %q,
				"psk": %q,
				"calibrate": false,
				"window": "none"
			}],
			"route": {"final": "ts-pin-bad"}
		}`, tcpLn.Addr().String(), hex.EncodeToString(wrongPin), pskHex)

		inst, nerr := engine.New(context.Background(), engine.Options{
			ConfigJSON:           []byte(coreCfg),
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
		})
		require.NoError(t, nerr)
		require.NoError(t, inst.Start())
		defer func() { assert.NoError(t, inst.Close()) }()

		ob, ok := inst.Box().Outbound().Outbound("ts-pin-bad")
		require.True(t, ok)

		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_, err = ob.DialContext(ctx, "tcp", M.ParseSocksaddr("198.51.100.96:9011"))
		require.Error(t, err)
		assert.Contains(t, err.Error(), "pin mismatch")
	})

	t.Run("rejects expired pinned certificate", func(t *testing.T) {
		expKey, kerr := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		require.NoError(t, kerr)
		expTmpl := &x509.Certificate{
			SerialNumber: big.NewInt(99),
			Subject:      pkix.Name{CommonName: "expired.tsubasa.test"},
			NotBefore:    time.Now().Add(-48 * time.Hour),
			NotAfter:     time.Now().Add(-24 * time.Hour),
			KeyUsage:     x509.KeyUsageDigitalSignature,
			ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
			DNSNames:     []string{"expired.tsubasa.test"},
		}
		expDER, cerr := x509.CreateCertificate(rand.Reader, expTmpl, expTmpl, &expKey.PublicKey, expKey)
		require.NoError(t, cerr)
		expKeyDER, merr := x509.MarshalECPrivateKey(expKey)
		require.NoError(t, merr)
		expCertPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: expDER})
		expKeyPEM := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: expKeyDER})
		expPin := sha256.Sum256(expDER)

		expTLS, terr := streamconn.ServerTLSConfig(expCertPEM, expKeyPEM)
		require.NoError(t, terr)
		expLn, lerr := tls.Listen("tcp", "127.0.0.1:0", expTLS)
		require.NoError(t, lerr)
		expSrv := relay.NewStreamServer(expLn, exitUDP, relay.Config{
			PSK:     psk,
			MaxWire: 1452,
			Policy:  sizing.Auto,
		})
		runStreamServer(t, expSrv, expLn)

		coreCfg := fmt.Sprintf(`{
			"log": {"disabled": true},
			"outbounds": [{
				"type": "tsubasa",
				"tag": "ts-pin-expired",
				"server": %q,
				"transport": "tcp",
				"sni": "expired.tsubasa.test",
				"tls_pin": %q,
				"psk": %q,
				"calibrate": false,
				"window": "none"
			}],
			"route": {"final": "ts-pin-expired"}
		}`, expLn.Addr().String(), hex.EncodeToString(expPin[:]), pskHex)

		inst, ierr := engine.New(context.Background(), engine.Options{
			ConfigJSON:           []byte(coreCfg),
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
		})
		require.NoError(t, ierr)
		require.NoError(t, inst.Start())
		defer func() { assert.NoError(t, inst.Close()) }()

		ob, ok := inst.Box().Outbound().Outbound("ts-pin-expired")
		require.True(t, ok)

		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_, err = ob.DialContext(ctx, "tcp", M.ParseSocksaddr("198.51.100.96:9011"))
		require.Error(t, err)
		assert.Contains(t, err.Error(), "not valid at current time")
	})
}
