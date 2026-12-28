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
	"encoding/base64"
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
	"net/http/httptest"
	"net/netip"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/AFK-in-RL/tsubasa/relay"
	"github.com/AFK-in-RL/tsubasa/sizing"
	anytls "github.com/anytls/sing-anytls"
	"github.com/anytls/sing-anytls/padding"
	"github.com/sagernet/gvisor/pkg/buffer"
	"github.com/sagernet/gvisor/pkg/tcpip"
	"github.com/sagernet/gvisor/pkg/tcpip/adapters/gonet"
	"github.com/sagernet/gvisor/pkg/tcpip/header"
	"github.com/sagernet/gvisor/pkg/tcpip/link/channel"
	"github.com/sagernet/gvisor/pkg/tcpip/network/ipv4"
	"github.com/sagernet/gvisor/pkg/tcpip/stack"
	"github.com/sagernet/gvisor/pkg/tcpip/transport/tcp"
	"github.com/sagernet/gvisor/pkg/tcpip/transport/udp"
	"github.com/sagernet/sing/common/logger"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/engine"
	"github.com/shiyang1026/TsubasaX/core/outbound/tsubasa"
	"github.com/shiyang1026/TsubasaX/core/profile"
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

type testAnyTLSHandler struct {
	dialTarget string
	dialRouter func(M.Socksaddr) string
}

func (h testAnyTLSHandler) NewConnectionEx(ctx context.Context, conn net.Conn, _ M.Socksaddr, destination M.Socksaddr, onClose N.CloseHandlerFunc) {
	defer func() {
		if onClose != nil {
			onClose(nil)
		}
		_ = conn.Close()
	}()
	target := h.dialTarget
	if h.dialRouter != nil {
		target = h.dialRouter(destination)
	}
	var d net.Dialer
	up, err := d.DialContext(ctx, "tcp", target)
	if err != nil {
		return
	}
	defer up.Close()
	var wg sync.WaitGroup
	wg.Go(func() {
		_, _ = io.Copy(up, conn)
		if tc, ok := up.(*net.TCPConn); ok {
			_ = tc.CloseWrite()
		}
	})
	_, _ = io.Copy(conn, up)
	wg.Wait()
}

func startTestAnyTLSServer(t *testing.T, dnsName, password, dialTarget string) (string, string, string) {
	t.Helper()
	return startTestAnyTLSServerWithRouter(t, dnsName, password, func(M.Socksaddr) string {
		return dialTarget
	})
}

func startTestAnyTLSServerWithRouter(t *testing.T, dnsName, password string, router func(M.Socksaddr) string) (string, string, string) {
	t.Helper()
	certPEM, keyPEM := generateSelfSignedCert(t, dnsName)
	cert, err := tls.X509KeyPair(certPEM, keyPEM)
	require.NoError(t, err)
	leaf, err := x509.ParseCertificate(cert.Certificate[0])
	require.NoError(t, err)
	spkiDER, err := x509.MarshalPKIXPublicKey(leaf.PublicKey)
	require.NoError(t, err)
	spkiSum := sha256.Sum256(spkiDER)
	pinHex := hex.EncodeToString(spkiSum[:])
	pinB64 := base64.StdEncoding.EncodeToString(spkiSum[:])

	svc, err := anytls.NewService(anytls.ServiceConfig{
		Users:         []anytls.User{{Name: "test-peer", Password: password}},
		PaddingScheme: padding.DefaultPaddingScheme,
		Handler:       testAnyTLSHandler{dialRouter: router},
		Logger:        logger.NOP(),
	})
	require.NoError(t, err)

	ln, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{
		MinVersion:   tls.VersionTLS12,
		Certificates: []tls.Certificate{cert},
	})
	require.NoError(t, err)

	ctx, cancel := context.WithCancel(context.Background())
	var wg sync.WaitGroup
	t.Cleanup(func() {
		cancel()
		_ = ln.Close()
		wg.Wait()
	})
	wg.Go(func() {
		for {
			c, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			wg.Go(func() {
				defer c.Close()
				_ = svc.NewConnection(ctx, c, M.SocksaddrFromNet(c.RemoteAddr()), nil)
			})
		}
	})
	return ln.Addr().String(), pinHex, pinB64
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

	payload := bytes.Repeat([]byte("tsubasax-tsubasa-streams-bbr-"), 2048)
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
	if engine.IsLowMemory() {
		assert.Equal(t, 1, len(snap.Paths), "low-memory mode clamps paths to 1 to avoid multiWire fanout buffers")
	} else {
		assert.GreaterOrEqual(t, len(snap.Paths), 2)
	}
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

	t.Run("auto profile falls back to anytls when udp is blackholed", func(t *testing.T) {
		if engine.IsLowMemory() {
			t.Skip("plaintext password config test skipped under lowmem build")
		}
		echoAddr := startTCPEchoServer(t)

		probeSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			w.WriteHeader(http.StatusNoContent)
		}))
		defer probeSrv.Close()
		probeHostPort := strings.TrimPrefix(probeSrv.URL, "http://")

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

		const password = "anytls-fallback-secret"
		anytlsAddr, pinHex, _ := startTestAnyTLSServerWithRouter(t, "fallback.tsubasa.test", password, func(dest M.Socksaddr) string {
			if dest.String() == probeHostPort {
				return probeHostPort
			}
			return echoAddr
		})

		// Expand an auto tsubasa node via profile.Build to exercise the exact production fallback chain.
		nodeJSON, err := json.Marshal(map[string]any{
			"type":       "tsubasa",
			"tag":        "edge-auto",
			"server":     blackholeUDP.LocalAddr().String(),
			"tcp_server": anytlsAddr,
			"transport":  "auto",
			"password":   password,
			"sni":        "fallback.tsubasa.test",
			"tls_pin":    pinHex,
			"calibrate":  false,
			"window":     "none",
		})
		require.NoError(t, err)

		probeLn, err := net.Listen("tcp", "127.0.0.1:0")
		require.NoError(t, err)
		mixedPort := uint16(probeLn.Addr().(*net.TCPAddr).Port)
		require.NoError(t, probeLn.Close())

		profileJSON, err := profile.Build(profile.Config{
			Platform:     profile.PlatformDesktop,
			InboundMode:  profile.InboundSystemProxy,
			OutboundMode: profile.ModeRule,
			Nodes:        []profile.NodeOutbound{{Tag: "edge-auto", Raw: nodeJSON}},
			Mixed:        profile.MixedConfig{Listen: "127.0.0.1", ListenPort: mixedPort},
			URLTestURL:   probeSrv.URL + "/generate_204",
			LogDisabled:  true,
		})
		require.NoError(t, err)

		inst, err := engine.New(context.Background(), engine.Options{
			ConfigJSON:           profileJSON,
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
		})
		require.NoError(t, err)
		require.NoError(t, inst.Start())
		defer func() { assert.NoError(t, inst.Close()) }()

		ob, ok := inst.Box().Outbound().Outbound("edge-auto")
		require.True(t, ok)

		// Wait until the logical fallback group fails over from blackholed UDP to edge-auto::anytls
		// (sgroup.URLTestOutbounds uses C.TCPTimeout = 15s per blackholed probe).
		require.Eventually(t, func() bool {
			raw, qerr := inst.QueryControlRoute(tsubasa.TelemetryPath + "?tag=edge-auto")
			if qerr != nil {
				return false
			}
			var resp tsubasa.TelemetryResponse
			if uerr := json.Unmarshal(raw, &resp); uerr != nil || len(resp.Outbounds) != 1 {
				return false
			}
			return resp.Outbounds[0].ActiveTransport == "anytls"
		}, 25*time.Second, 200*time.Millisecond)

		conn, err := ob.DialContext(context.Background(), "tcp", M.ParseSocksaddr("echo.anytls.test:80"))
		require.NoError(t, err)
		defer conn.Close()

		want := []byte("hello-over-anytls-fallback")
		_, err = conn.Write(want)
		require.NoError(t, err)
		got := make([]byte, len(want))
		require.NoError(t, conn.SetReadDeadline(time.Now().Add(10*time.Second)))
		_, err = io.ReadFull(conn, got)
		require.NoError(t, err)
		assert.Equal(t, want, got)

		// Verify telemetry reports logical node name with anytls active transport and fallback count.
		rawTele, err := inst.QueryControlRoute(tsubasa.TelemetryPath + "?tag=edge-auto")
		require.NoError(t, err)
		var tele tsubasa.TelemetryResponse
		require.NoError(t, json.Unmarshal(rawTele, &tele))
		require.Len(t, tele.Outbounds, 1)
		assert.Equal(t, "edge-auto", tele.Outbounds[0].Tag)
		assert.Equal(t, "anytls", tele.Outbounds[0].ChannelMode)
		assert.Equal(t, "anytls", tele.Outbounds[0].ActiveTransport)
		assert.Equal(t, "auto", tele.Outbounds[0].Transport)
		assert.False(t, tele.Outbounds[0].Quiesced)
		assert.True(t, tele.Outbounds[0].Secured)
		assert.True(t, tele.Outbounds[0].FallbackActive)
		assert.Equal(t, uint64(1), tele.Outbounds[0].FallbackCount)

		// Verify /tsubasax/groups filters out the internal single-node fallback wrapper group.
		groups, err := inst.GroupsSnapshot()
		require.NoError(t, err)
		for _, g := range groups {
			assert.NotEqual(t, "edge-auto", g.Tag, "internal fallback wrapper must not be exposed as a policy group")
		}
		snap, err := inst.StatusSnapshot()
		require.NoError(t, err)
		assert.Equal(t, "edge-auto", snap.SelectedDefault)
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

func TestInteropLookQUIC(t *testing.T) {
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
				"hello": "browser",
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

	t.Run("look=quic over udp without sni (auto 16-site selection)", func(t *testing.T) {
		psk, pskHex := testPSK(0x89)
		echoAddr := startTCPEchoServer(t)
		exitUDP := startGVisorExitBridge(t, "198.51.100.81", 9008)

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
				"tag": "ts-look-quic-auto",
				"server": %q,
				"psk": %q,
				"transport": "udp",
				"look": "quic",
				"hello": "browser",
				"calibrate": false,
				"window": "none"
			}],
			"route": {"final": "ts-look-quic-auto"}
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

		ob, ok := inst.Box().Outbound().Outbound("ts-look-quic-auto")
		require.True(t, ok)

		conn, err := ob.DialContext(context.Background(), "tcp", M.ParseSocksaddr("echo.test:80"))
		require.NoError(t, err)
		defer conn.Close()

		want := []byte("look-quic-auto-site")
		_, err = conn.Write(want)
		require.NoError(t, err)
		got := make([]byte, len(want))
		require.NoError(t, conn.SetReadDeadline(time.Now().Add(10*time.Second)))
		_, err = io.ReadFull(conn, got)
		require.NoError(t, err)
		assert.Equal(t, want, got)
	})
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

func TestInteropAnyTLSSPKIPinVerification(t *testing.T) {
	echoAddr := startTCPEchoServer(t)
	const password = "anytls-pin-password"
	anytlsAddr, _, pinB64 := startTestAnyTLSServer(t, "pinned.tsubasa.test", password, echoAddr)
	host, portStr, err := net.SplitHostPort(anytlsAddr)
	require.NoError(t, err)

	t.Run("accepts matching spki sha256 pin without insecure", func(t *testing.T) {
		coreCfg := fmt.Sprintf(`{
			"log": {"disabled": true},
			"outbounds": [{
				"type": "anytls",
				"tag": "anytls-pin-ok",
				"server": %q,
				"server_port": %s,
				"password": %q,
				"tls": {
					"enabled": true,
					"server_name": "pinned.tsubasa.test",
					"certificate_public_key_sha256": [%q]
				}
			}],
			"route": {"final": "anytls-pin-ok"}
		}`, host, portStr, password, pinB64)

		inst, nerr := engine.New(context.Background(), engine.Options{
			ConfigJSON:           []byte(coreCfg),
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
		})
		require.NoError(t, nerr)
		require.NoError(t, inst.Start())
		defer func() { assert.NoError(t, inst.Close()) }()

		ob, ok := inst.Box().Outbound().Outbound("anytls-pin-ok")
		require.True(t, ok)

		conn, derr := ob.DialContext(context.Background(), "tcp", M.ParseSocksaddr("echo.pin.test:80"))
		require.NoError(t, derr)
		defer conn.Close()

		want := []byte("pinned-anytls-verified")
		_, werr := conn.Write(want)
		require.NoError(t, werr)
		got := make([]byte, len(want))
		require.NoError(t, conn.SetReadDeadline(time.Now().Add(10*time.Second)))
		_, rerr := io.ReadFull(conn, got)
		require.NoError(t, rerr)
		assert.Equal(t, want, got)
	})

	t.Run("rejects mismatched spki sha256 pin", func(t *testing.T) {
		wrongPinB64 := base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{0xAA}, sha256.Size))
		coreCfg := fmt.Sprintf(`{
			"log": {"disabled": true},
			"outbounds": [{
				"type": "anytls",
				"tag": "anytls-pin-bad",
				"server": %q,
				"server_port": %s,
				"password": %q,
				"tls": {
					"enabled": true,
					"server_name": "pinned.tsubasa.test",
					"certificate_public_key_sha256": [%q]
				}
			}],
			"route": {"final": "anytls-pin-bad"}
		}`, host, portStr, password, wrongPinB64)

		inst, nerr := engine.New(context.Background(), engine.Options{
			ConfigJSON:           []byte(coreCfg),
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
		})
		require.NoError(t, nerr)
		require.NoError(t, inst.Start())
		defer func() { assert.NoError(t, inst.Close()) }()

		ob, ok := inst.Box().Outbound().Outbound("anytls-pin-bad")
		require.True(t, ok)

		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_, err = ob.DialContext(ctx, "tcp", M.ParseSocksaddr("echo.pin.test:80"))
		require.Error(t, err)
	})
}

func TestInteropImmediateAnyTLSFallbackOnFirstDial(t *testing.T) {
	echoAddr := startTCPEchoServer(t)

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

	const password = "immediate-fallback-secret"
	_, pskHex := testPSK(0x61)
	anytlsAddr, pinHex, _ := startTestAnyTLSServerWithRouter(t, "fast.tsubasa.test", password, func(M.Socksaddr) string {
		return echoAddr
	})

	nodeJSON, err := json.Marshal(map[string]any{
		"type":             "tsubasa",
		"tag":              "edge-fast",
		"server":           blackholeUDP.LocalAddr().String(),
		"tcp_server":       anytlsAddr,
		"transport":        "auto",
		"password":         password,
		"psk":              pskHex,
		"sni":              "fast.tsubasa.test",
		"tls_pin":          pinHex,
		"fallback_timeout": "500ms",
		"calibrate":        false,
		"window":           "none",
	})
	require.NoError(t, err)

	probeLn, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(t, err)
	mixedPort := uint16(probeLn.Addr().(*net.TCPAddr).Port)
	require.NoError(t, probeLn.Close())

	profileJSON, err := profile.Build(profile.Config{
		Platform:     profile.PlatformDesktop,
		InboundMode:  profile.InboundSystemProxy,
		OutboundMode: profile.ModeRule,
		Nodes:        []profile.NodeOutbound{{Tag: "edge-fast", Raw: nodeJSON}},
		Mixed:        profile.MixedConfig{Listen: "127.0.0.1", ListenPort: mixedPort},
		LogDisabled:  true,
	})
	require.NoError(t, err)

	inst, err := engine.New(context.Background(), engine.Options{
		ConfigJSON:           profileJSON,
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
	})
	require.NoError(t, err)
	require.NoError(t, inst.Start())
	defer func() { assert.NoError(t, inst.Close()) }()

	ob, ok := inst.Box().Outbound().Outbound("edge-fast")
	require.True(t, ok)

	// Dial immediately without waiting for PostStart URLTest: fallback_timeout=500ms must fail over in-call.
	start := time.Now()
	conn, err := ob.DialContext(context.Background(), "tcp", M.ParseSocksaddr("echo.fast.test:80"))
	require.NoError(t, err)
	defer conn.Close()
	assert.Less(t, time.Since(start), 5*time.Second)

	want := []byte("first-packet-survived")
	_, err = conn.Write(want)
	require.NoError(t, err)
	got := make([]byte, len(want))
	require.NoError(t, conn.SetReadDeadline(time.Now().Add(5*time.Second)))
	_, err = io.ReadFull(conn, got)
	require.NoError(t, err)
	assert.Equal(t, want, got)

	rawTele, err := inst.QueryControlRoute(tsubasa.TelemetryPath + "?tag=edge-fast")
	require.NoError(t, err)
	var tele tsubasa.TelemetryResponse
	require.NoError(t, json.Unmarshal(rawTele, &tele))
	require.Len(t, tele.Outbounds, 1)
	assert.Equal(t, "anytls", tele.Outbounds[0].ActiveTransport)
	assert.True(t, tele.Outbounds[0].FallbackActive)
	assert.GreaterOrEqual(t, tele.Outbounds[0].FallbackCount, uint64(1))
}

func TestInteropHTTP3DowngradePacketConn(t *testing.T) {
	psk, pskHex := testPSK(0x66)
	echoAddr := startTCPEchoServer(t)
	exitUDP := startGVisorExitBridge(t, "198.51.100.66", 9006)

	quicInitial := make([]byte, 1200)
	quicInitial[0] = 0xc0
	quicInitial[4] = 1 // QUIC v1
	quicInitial[5] = 8
	copy(quicInitial[6:14], []byte{1, 2, 3, 4, 5, 6, 7, 8})
	quicInitial[14] = 4
	copy(quicInitial[15:19], []byte{0xa1, 0xa2, 0xa3, 0xa4})

	startRelay := func(streams bool) string {
		srvConn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
		require.NoError(t, err)
		srv := relay.NewServer(srvConn, exitUDP, relay.Config{
			PSK:     psk,
			MaxWire: 1452,
			Policy:  sizing.Auto,
			Streams: streams,
			Dial: func(dialCtx context.Context, network, _ string) (net.Conn, error) {
				var d net.Dialer
				return d.DialContext(dialCtx, network, echoAddr)
			},
		})
		runRelayServer(t, srv, srvConn)
		return srvConn.LocalAddr().String()
	}

	t.Run("synthesizes Version Negotiation when streams are available", func(t *testing.T) {
		srvAddr := startRelay(true)
		coreCfg := fmt.Sprintf(`{
			"log": {"disabled": true},
			"outbounds": [{
				"type": "tsubasa",
				"tag": "ts-h3-on",
				"server": %q,
				"psk": %q,
				"calibrate": false,
				"window": "none"
			}],
			"route": {"final": "ts-h3-on"}
		}`, srvAddr, pskHex)

		inst, err := engine.New(context.Background(), engine.Options{
			ConfigJSON:           []byte(coreCfg),
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
		})
		require.NoError(t, err)
		require.NoError(t, inst.Start())
		defer func() { assert.NoError(t, inst.Close()) }()

		ob, ok := inst.Box().Outbound().Outbound("ts-h3-on")
		require.True(t, ok)

		pc, err := ob.ListenPacket(context.Background(), M.ParseSocksaddr("198.51.100.66:443"))
		require.NoError(t, err)
		defer pc.Close()

		_, err = pc.WriteTo(quicInitial, &net.UDPAddr{IP: net.IPv4(198, 51, 100, 66), Port: 443})
		require.NoError(t, err)

		buf := make([]byte, 256)
		require.NoError(t, pc.SetReadDeadline(time.Now().Add(2*time.Second)))
		n, from, err := pc.ReadFrom(buf)
		require.NoError(t, err)
		assert.Equal(t, "198.51.100.66:443", from.String())
		require.Equal(t, 23, n)
		assert.Equal(t, []byte{0, 0, 0, 0}, buf[1:5])

		rawTele, err := inst.QueryControlRoute(tsubasa.TelemetryPath + "?tag=ts-h3-on")
		require.NoError(t, err)
		var tele tsubasa.TelemetryResponse
		require.NoError(t, json.Unmarshal(rawTele, &tele))
		require.Len(t, tele.Outbounds, 1)
		assert.Equal(t, uint64(1), tele.Outbounds[0].HTTP3DowngradeCount)
	})

	t.Run("does not downgrade when switch disabled or streams unavailable", func(t *testing.T) {
		for _, tc := range []struct {
			name        string
			srvStreams  bool
			switchValue bool
		}{
			{name: "switch disabled", srvStreams: true, switchValue: false},
			{name: "streams unavailable", srvStreams: false, switchValue: true},
		} {
			t.Run(tc.name, func(t *testing.T) {
				srvAddr := startRelay(tc.srvStreams)
				coreCfg := fmt.Sprintf(`{
					"log": {"disabled": true},
					"outbounds": [{
						"type": "tsubasa",
						"tag": "ts-h3-off",
						"server": %q,
						"psk": %q,
						"http3_downgrade": %t,
						"calibrate": false,
						"window": "none"
					}],
					"route": {"final": "ts-h3-off"}
				}`, srvAddr, pskHex, tc.switchValue)

				inst, err := engine.New(context.Background(), engine.Options{
					ConfigJSON:           []byte(coreCfg),
					WorkingDir:           t.TempDir(),
					TempDir:              t.TempDir(),
					ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
				})
				require.NoError(t, err)
				require.NoError(t, inst.Start())
				defer func() { assert.NoError(t, inst.Close()) }()

				ob, ok := inst.Box().Outbound().Outbound("ts-h3-off")
				require.True(t, ok)

				pc, err := ob.ListenPacket(context.Background(), M.ParseSocksaddr("198.51.100.66:443"))
				require.NoError(t, err)
				defer pc.Close()

				_, err = pc.WriteTo(quicInitial, &net.UDPAddr{IP: net.IPv4(198, 51, 100, 66), Port: 443})
				require.NoError(t, err)

				buf := make([]byte, 256)
				require.NoError(t, pc.SetReadDeadline(time.Now().Add(200*time.Millisecond)))
				_, _, rerr := pc.ReadFrom(buf)
				require.Error(t, rerr)

				rawTele, err := inst.QueryControlRoute(tsubasa.TelemetryPath + "?tag=ts-h3-off")
				require.NoError(t, err)
				var tele tsubasa.TelemetryResponse
				require.NoError(t, json.Unmarshal(rawTele, &tele))
				require.Len(t, tele.Outbounds, 1)
				assert.Equal(t, uint64(0), tele.Outbounds[0].HTTP3DowngradeCount)
			})
		}
	})
}
