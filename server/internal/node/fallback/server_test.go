package fallback_test

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	anytls "github.com/anytls/sing-anytls"
	"github.com/sagernet/sing/common/buf"
	"github.com/sagernet/sing/common/logger"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/sagernet/sing/common/uot"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/server/internal/node/fallback"
	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
	"github.com/shiyang1026/TsubasaX/server/internal/node/tlsutil"
)

func startTCPEcho(t *testing.T) string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(t, err)
	var wg sync.WaitGroup
	t.Cleanup(func() {
		_ = ln.Close()
		wg.Wait()
	})
	wg.Go(func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			wg.Go(func() {
				defer c.Close()
				_, _ = io.Copy(c, c)
			})
		}
	})
	return ln.Addr().String()
}

func startUDPEcho(t *testing.T) string {
	t.Helper()
	pc, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	require.NoError(t, err)
	var wg sync.WaitGroup
	t.Cleanup(func() {
		_ = pc.Close()
		wg.Wait()
	})
	wg.Go(func() {
		buf := make([]byte, 4096)
		for {
			n, from, err := pc.ReadFromUDP(buf)
			if err != nil {
				return
			}
			_, _ = pc.WriteToUDP(buf[:n], from)
		}
	})
	return pc.LocalAddr().String()
}

func newAnyTLSClient(t *testing.T, serverAddr, password, expectedSPKIPin string) *anytls.Client {
	t.Helper()
	cli, err := anytls.NewClient(context.Background(), anytls.ClientConfig{
		Password: password,
		DialOut: func(ctx context.Context) (net.Conn, error) {
			d := &tls.Dialer{
				Config: &tls.Config{
					ServerName:         "node.tsubasax.local",
					MinVersion:         tls.VersionTLS12,
					InsecureSkipVerify: true, // Verified via SPKI pin below.
					VerifyConnection: func(cs tls.ConnectionState) error {
						if expectedSPKIPin == "" {
							return nil
						}
						pin, perr := tlsutil.CertSPKISHA256Pin(cs.PeerCertificates[0])
						if perr != nil {
							return perr
						}
						if pin != expectedSPKIPin {
							return assert.AnError
						}
						return nil
					},
				},
			}
			return d.DialContext(ctx, "tcp", serverAddr)
		},
		Logger: logger.NOP(),
	})
	require.NoError(t, err)
	t.Cleanup(func() { _ = cli.Close() })
	return cli
}

func assertAnyTLSAuthRejected(t *testing.T, serverAddr, password, expectedSPKIPin string) {
	t.Helper()
	d := &tls.Dialer{
		Config: &tls.Config{
			ServerName:         "node.tsubasax.local",
			MinVersion:         tls.VersionTLS12,
			InsecureSkipVerify: true, // Verified via SPKI pin below.
			VerifyConnection: func(cs tls.ConnectionState) error {
				if expectedSPKIPin == "" {
					return nil
				}
				pin, perr := tlsutil.CertSPKISHA256Pin(cs.PeerCertificates[0])
				if perr != nil {
					return perr
				}
				if pin != expectedSPKIPin {
					return assert.AnError
				}
				return nil
			},
		},
	}
	conn, err := d.DialContext(context.Background(), "tcp", serverAddr)
	require.NoError(t, err)
	defer conn.Close()

	sum := sha256.Sum256([]byte(password))
	var frame [34]byte
	copy(frame[:32], sum[:])
	_, err = conn.Write(frame[:])
	require.NoError(t, err)

	require.NoError(t, conn.SetReadDeadline(time.Now().Add(2*time.Second)))
	var reply [16]byte
	_, err = conn.Read(reply[:])
	require.Error(t, err, "revoked peer authentication must be rejected")
}

func TestFallbackServerTCPUDPReloadAndIsolation(t *testing.T) {
	dir := t.TempDir()
	certPath := filepath.Join(dir, "fullchain.pem")
	keyPath := filepath.Join(dir, "privkey.pem")
	peersPath := filepath.Join(dir, "peers.toml")

	certPEM, keyPEM, certInfo, err := tlsutil.GenerateSelfSigned("node.tsubasax.local", "127.0.0.1", 24*time.Hour)
	require.NoError(t, err)
	_, err = tlsutil.WriteCertPairAtomic(certPath, keyPath, certPEM, keyPEM)
	require.NoError(t, err)

	store := &peers.Store{
		Path:          peersPath,
		LockPath:      filepath.Join(dir, "peers.lock"),
		ServerTunCIDR: "10.9.0.1/24",
	}
	_, err = store.Add(peers.AddOptions{Name: "alice", Password: "alice-password"})
	require.NoError(t, err)
	_, err = store.Add(peers.AddOptions{Name: "revoked-user", Password: "revoked-password"})
	require.NoError(t, err)
	require.NoError(t, store.Revoke("revoked-user", "disabled"))

	tcpEchoAddr := startTCPEcho(t)
	udpEchoAddr := startUDPEcho(t)

	blockedPrefixes, err := fallback.ParseBlockedPrefixes("10.9.0.1/24", "fd09::1/64")
	require.NoError(t, err)

	srv, err := fallback.New(fallback.Config{
		CertPath:             certPath,
		KeyPath:              keyPath,
		PeersPath:            peersPath,
		BlockedPrefixes:      blockedPrefixes,
		AllowLoopbackForTest: true,
		DialTimeout:          3 * time.Second,
		UDPIdleTimeout:       5 * time.Second,
	})
	require.NoError(t, err)

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(t, err)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		done <- srv.Serve(ctx, ln)
	}()
	t.Cleanup(func() {
		cancel()
		require.NoError(t, <-done)
	})

	srvAddr := ln.Addr().String()

	// 1. Valid peer proxies TCP with SPKI pin verification.
	aliceCli := newAnyTLSClient(t, srvAddr, "alice-password", certInfo.SHA256Pin)
	tcpConn, err := aliceCli.CreateProxy(context.Background(), M.ParseSocksaddr(tcpEchoAddr))
	require.NoError(t, err)
	_, err = tcpConn.Write([]byte("hello-anytls-tcp"))
	require.NoError(t, err)
	got := make([]byte, len("hello-anytls-tcp"))
	require.NoError(t, tcpConn.SetReadDeadline(time.Now().Add(5*time.Second)))
	_, err = io.ReadFull(tcpConn, got)
	require.NoError(t, err)
	assert.Equal(t, "hello-anytls-tcp", string(got))
	_ = tcpConn.Close()

	// 2. Valid peer proxies UDP via UoT v2.
	uotRaw, err := aliceCli.CreateProxy(context.Background(), uot.RequestDestination(uot.Version))
	require.NoError(t, err)
	udpDest := M.ParseSocksaddr(udpEchoAddr)
	req := uot.Request{IsConnect: true, Destination: udpDest}
	require.NoError(t, uot.WriteRequest(uotRaw, req))
	uotConn := uot.NewConn(uotRaw, req)
	_, err = uotConn.Write([]byte("hello-anytls-uot"))
	require.NoError(t, err)
	udpBuf := make([]byte, 64)
	require.NoError(t, uotRaw.SetReadDeadline(time.Now().Add(5*time.Second)))
	n, err := uotConn.Read(udpBuf)
	require.NoError(t, err)
	assert.Equal(t, "hello-anytls-uot", string(udpBuf[:n]))
	_ = uotRaw.Close()

	// 3. Revoked peer is rejected during AnyTLS authentication.
	// Send the raw AnyTLS auth frame over TLS instead of calling anytls.Client.CreateProxy,
	// because sing-anytls v0.0.11 has an upstream data race between Stream.Write and
	// Session.recvLoop->Stream.closeLocally when the server rejects auth immediately.
	assertAnyTLSAuthRejected(t, srvAddr, "revoked-password", certInfo.SHA256Pin)

	// 4. Blocked TUN subnet destination (including IPv4-mapped IPv6) is rejected.
	for _, blocked := range []string{"10.9.0.2:80", "[::ffff:10.9.0.2]:80", "[fd09::2]:80"} {
		bc, derr := aliceCli.CreateProxy(context.Background(), M.ParseSocksaddr(blocked))
		if derr == nil {
			_ = bc.SetReadDeadline(time.Now().Add(2 * time.Second))
			buf := make([]byte, 16)
			_, rerr := bc.Read(buf)
			require.Error(t, rerr, "blocked destination %s must close stream", blocked)
			_ = bc.Close()
		}
	}

	// 5. Hot reload peers: add bob, revoke alice -> bob works without restarting listener.
	_, err = store.Add(peers.AddOptions{Name: "bob", Password: "bob-password"})
	require.NoError(t, err)
	require.NoError(t, store.Revoke("alice", "rotated"))
	activeCount, err := srv.ReloadPeers()
	require.NoError(t, err)
	assert.Equal(t, 1, activeCount)

	bobCli := newAnyTLSClient(t, srvAddr, "bob-password", certInfo.SHA256Pin)
	bobConn, err := bobCli.CreateProxy(context.Background(), M.ParseSocksaddr(tcpEchoAddr))
	require.NoError(t, err)
	_, err = bobConn.Write([]byte("hello-bob"))
	require.NoError(t, err)
	bobGot := make([]byte, len("hello-bob"))
	require.NoError(t, bobConn.SetReadDeadline(time.Now().Add(5*time.Second)))
	_, err = io.ReadFull(bobConn, bobGot)
	require.NoError(t, err)
	assert.Equal(t, "hello-bob", string(bobGot))
	_ = bobConn.Close()

	// 6. ReloadCert picks up newly rotated self-signed certificate SPKI pin.
	certPEM2, keyPEM2, certInfo2, err := tlsutil.GenerateSelfSigned("node.tsubasax.local", "127.0.0.1", 48*time.Hour)
	require.NoError(t, err)
	require.NotEqual(t, certInfo.SHA256Pin, certInfo2.SHA256Pin)
	_, err = tlsutil.WriteCertPairAtomic(certPath, keyPath, certPEM2, keyPEM2)
	require.NoError(t, err)
	require.NoError(t, srv.ReloadCert())

	bobCli2 := newAnyTLSClient(t, srvAddr, "bob-password", certInfo2.SHA256Pin)
	bobConn2, err := bobCli2.CreateProxy(context.Background(), M.ParseSocksaddr(tcpEchoAddr))
	require.NoError(t, err)
	_, err = bobConn2.Write([]byte("after-cert-rotate"))
	require.NoError(t, err)
	got2 := make([]byte, len("after-cert-rotate"))
	require.NoError(t, bobConn2.SetReadDeadline(time.Now().Add(5*time.Second)))
	_, err = io.ReadFull(bobConn2, got2)
	require.NoError(t, err)
	assert.Equal(t, "after-cert-rotate", string(got2))
	_ = bobConn2.Close()
}

type testFallbackEnv struct {
	srv      *fallback.Server
	store    *peers.Store
	addr     string
	spkiPin  string
	cancel   context.CancelFunc
	serveErr chan error
}

func startTestFallbackServer(t *testing.T, allowLoopback bool, initialPeers ...peers.AddOptions) *testFallbackEnv {
	t.Helper()
	dir := t.TempDir()
	certPath := filepath.Join(dir, "fullchain.pem")
	keyPath := filepath.Join(dir, "privkey.pem")
	peersPath := filepath.Join(dir, "peers.toml")

	certPEM, keyPEM, certInfo, err := tlsutil.GenerateSelfSigned("node.tsubasax.local", "127.0.0.1", 24*time.Hour)
	require.NoError(t, err)
	_, err = tlsutil.WriteCertPairAtomic(certPath, keyPath, certPEM, keyPEM)
	require.NoError(t, err)

	store := &peers.Store{
		Path:          peersPath,
		LockPath:      filepath.Join(dir, "peers.lock"),
		ServerTunCIDR: "10.9.0.1/24",
	}
	for _, p := range initialPeers {
		_, err = store.Add(p)
		require.NoError(t, err)
	}

	blockedPrefixes, err := fallback.ParseBlockedPrefixes("10.9.0.1/24", "fd09::1/64")
	require.NoError(t, err)

	srv, err := fallback.New(fallback.Config{
		CertPath:             certPath,
		KeyPath:              keyPath,
		PeersPath:            peersPath,
		BlockedPrefixes:      blockedPrefixes,
		AllowLoopbackForTest: allowLoopback,
		DialTimeout:          3 * time.Second,
		UDPIdleTimeout:       5 * time.Second,
	})
	require.NoError(t, err)

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(t, err)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		done <- srv.Serve(ctx, ln)
	}()
	t.Cleanup(func() {
		cancel()
		require.NoError(t, <-done)
	})

	return &testFallbackEnv{
		srv:      srv,
		store:    store,
		addr:     ln.Addr().String(),
		spkiPin:  certInfo.SHA256Pin,
		cancel:   cancel,
		serveErr: done,
	}
}

func assertTCPEcho(t *testing.T, conn net.Conn, payload string) {
	t.Helper()
	_, err := conn.Write([]byte(payload))
	require.NoError(t, err)
	got := make([]byte, len(payload))
	require.NoError(t, conn.SetReadDeadline(time.Now().Add(3*time.Second)))
	_, err = io.ReadFull(conn, got)
	require.NoError(t, err)
	assert.Equal(t, payload, string(got))
}

func TestFallbackServerSessionReuseMultipleStreamsExceeds3500ms(t *testing.T) {
	tcpEchoAddr := startTCPEcho(t)
	env := startTestFallbackServer(t, true, peers.AddOptions{Name: "alice", Password: "alice-password"})

	var dialCount atomic.Int32
	cli, err := anytls.NewClient(context.Background(), anytls.ClientConfig{
		Password: "alice-password",
		DialOut: func(ctx context.Context) (net.Conn, error) {
			dialCount.Add(1)
			d := &tls.Dialer{
				Config: &tls.Config{
					ServerName:         "node.tsubasax.local",
					MinVersion:         tls.VersionTLS12,
					InsecureSkipVerify: true,
				},
			}
			return d.DialContext(ctx, "tcp", env.addr)
		},
		Logger: logger.NOP(),
	})
	require.NoError(t, err)
	t.Cleanup(func() { _ = cli.Close() })

	// Stream 1 warms the TLS session and returns it to the client's idle pool on Close.
	s1, err := cli.CreateProxy(context.Background(), M.ParseSocksaddr(tcpEchoAddr))
	require.NoError(t, err)
	assertTCPEcho(t, s1, "stream-1")
	require.NoError(t, s1.Close())
	require.Equal(t, int32(1), dialCount.Load())

	// Stream 2 reuses the pooled session (sid >= 2 arms the 3s cmdSYNACK deadline watcher).
	s2, err := cli.CreateProxy(context.Background(), M.ParseSocksaddr(tcpEchoAddr))
	require.NoError(t, err)
	require.Equal(t, int32(1), dialCount.Load(), "stream 2 must reuse existing AnyTLS session")
	assertTCPEcho(t, s2, "stream-2-before")

	// Open a concurrent stream while stream 2 stays alive beyond 3.5s.
	s3, err := cli.CreateProxy(context.Background(), M.ParseSocksaddr(tcpEchoAddr))
	require.NoError(t, err)
	assertTCPEcho(t, s3, "stream-3-concurrent")

	time.Sleep(3600 * time.Millisecond)

	assertTCPEcho(t, s2, "stream-2-after-3.6s")
	assertTCPEcho(t, s3, "stream-3-after-3.6s")
	require.NoError(t, s2.Close())
	require.NoError(t, s3.Close())

	// A blocked target on a reused session reports handshake failure without killing the session.
	dialsBefore := dialCount.Load()
	blockedStream, err := cli.CreateProxy(context.Background(), M.ParseSocksaddr("10.9.0.2:80"))
	require.NoError(t, err)
	require.NoError(t, blockedStream.SetReadDeadline(time.Now().Add(2*time.Second)))
	_, rerr := blockedStream.Read(make([]byte, 16))
	require.Error(t, rerr)
	_ = blockedStream.Close()

	s4, err := cli.CreateProxy(context.Background(), M.ParseSocksaddr(tcpEchoAddr))
	require.NoError(t, err)
	assertTCPEcho(t, s4, "stream-4-after-blocked")
	require.NoError(t, s4.Close())
	assert.Equal(t, dialsBefore, dialCount.Load(), "handshake failure must not tear down pooled session")
}

func TestFallbackServerUpstreamImmediateCloseNoDeadlock(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(t, err)
	var upWG sync.WaitGroup
	t.Cleanup(func() {
		_ = ln.Close()
		upWG.Wait()
	})
	upWG.Go(func() {
		for {
			c, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			upWG.Go(func() {
				defer c.Close()
				req := make([]byte, 4)
				if _, rerr := io.ReadFull(c, req); rerr != nil {
					return
				}
				_, _ = c.Write([]byte("one-shot-response"))
			})
		}
	})

	env := startTestFallbackServer(t, true, peers.AddOptions{Name: "alice", Password: "alice-password"})
	cli := newAnyTLSClient(t, env.addr, "alice-password", env.spkiPin)

	stream, err := cli.CreateProxy(context.Background(), M.ParseSocksaddr(ln.Addr().String()))
	require.NoError(t, err)
	_, err = stream.Write([]byte("ping"))
	require.NoError(t, err)

	reply := make([]byte, len("one-shot-response"))
	require.NoError(t, stream.SetReadDeadline(time.Now().Add(2*time.Second)))
	_, err = io.ReadFull(stream, reply)
	require.NoError(t, err)
	assert.Equal(t, "one-shot-response", string(reply))

	// Upstream closed immediately: server must close the AnyTLS stream rather than deadlocking in wg.Wait.
	start := time.Now()
	require.NoError(t, stream.SetReadDeadline(time.Now().Add(2*time.Second)))
	_, eofErr := stream.Read(make([]byte, 16))
	require.Error(t, eofErr)
	assert.True(t, errors.Is(eofErr, io.EOF) || errors.Is(eofErr, net.ErrClosed), "unexpected read error after upstream close: %v", eofErr)
	assert.Less(t, time.Since(start), time.Second, "client must observe EOF/close promptly")
	_ = stream.Close()
}

func TestFallbackServerDefaultBlocksLoopbackIMDSAndInvalidCIDR(t *testing.T) {
	_, err := fallback.ParseBlockedPrefixes("not-a-cidr")
	require.Error(t, err)
	_, err = fallback.ParseBlockedPrefixes("10.9.0.1/24", "10.9.0.1/33")
	require.Error(t, err)
	parsed, err := fallback.ParseBlockedPrefixes("10.9.0.1/24", " ", "fd09::1/64")
	require.NoError(t, err)
	assert.Len(t, parsed, 2)

	tcpEchoAddr := startTCPEcho(t)
	env := startTestFallbackServer(t, false, peers.AddOptions{Name: "alice", Password: "alice-password"})
	cli := newAnyTLSClient(t, env.addr, "alice-password", env.spkiPin)

	blockedTargets := []string{
		tcpEchoAddr,
		"127.0.0.1:80",
		"[::1]:80",
		"[::ffff:127.0.0.1]:80",
		"169.254.169.254:80",
		"[fd00:ec2::254]:80",
		"0.0.0.0:80",
		"[fe80::1]:80",
		"224.0.0.1:80",
	}
	for _, target := range blockedTargets {
		bc, derr := cli.CreateProxy(context.Background(), M.ParseSocksaddr(target))
		if derr == nil {
			_ = bc.SetReadDeadline(time.Now().Add(2 * time.Second))
			_, rerr := bc.Read(make([]byte, 16))
			require.Error(t, rerr, "default config must reject %s", target)
			_ = bc.Close()
		}
	}
}

func TestFallbackServerReloadPeersTerminatesRevokedAndRotatedSessions(t *testing.T) {
	tcpEchoAddr := startTCPEcho(t)
	env := startTestFallbackServer(t, true,
		peers.AddOptions{Name: "alice", Password: "alice-password"},
		peers.AddOptions{Name: "bob", Password: "bob-password"},
	)

	aliceCli := newAnyTLSClient(t, env.addr, "alice-password", env.spkiPin)
	bobCli := newAnyTLSClient(t, env.addr, "bob-password", env.spkiPin)

	aliceStream, err := aliceCli.CreateProxy(context.Background(), M.ParseSocksaddr(tcpEchoAddr))
	require.NoError(t, err)
	defer aliceStream.Close()
	assertTCPEcho(t, aliceStream, "alice-before-revoke")

	bobStream, err := bobCli.CreateProxy(context.Background(), M.ParseSocksaddr(tcpEchoAddr))
	require.NoError(t, err)
	defer bobStream.Close()
	assertTCPEcho(t, bobStream, "bob-before-revoke")

	// Revoking alice and reloading must immediately terminate alice's established session
	// while keeping bob's unaffected session open.
	require.NoError(t, env.store.Revoke("alice", "compromised"))
	active, err := env.srv.ReloadPeers()
	require.NoError(t, err)
	assert.Equal(t, 1, active)

	_ = aliceStream.SetReadDeadline(time.Now().Add(2 * time.Second))
	_, rerr := aliceStream.Read(make([]byte, 16))
	require.Error(t, rerr, "revoked peer's established stream must close immediately")

	assertTCPEcho(t, bobStream, "bob-after-alice-revoke")

	// Rotating bob's password and reloading must immediately terminate bob's established session.
	_, err = env.store.Rotate("bob", "bob-new-password")
	require.NoError(t, err)
	active, err = env.srv.ReloadPeers()
	require.NoError(t, err)
	assert.Equal(t, 1, active)

	_ = bobStream.SetReadDeadline(time.Now().Add(2 * time.Second))
	_, rerr = bobStream.Read(make([]byte, 16))
	require.Error(t, rerr, "rotated peer's established stream must close immediately")
}

func startUDPEchoOnIP(t *testing.T, ip net.IP) string {
	t.Helper()
	pc, err := net.ListenUDP("udp", &net.UDPAddr{IP: ip})
	require.NoError(t, err)
	var wg sync.WaitGroup
	t.Cleanup(func() {
		_ = pc.Close()
		wg.Wait()
	})
	wg.Go(func() {
		buf := make([]byte, 4096)
		for {
			n, from, err := pc.ReadFromUDP(buf)
			if err != nil {
				return
			}
			_, _ = pc.WriteToUDP(buf[:n], from)
		}
	})
	return pc.LocalAddr().String()
}

func TestFallbackServerNonConnectedUoTAndPerPacketResilience(t *testing.T) {
	udpEchoAddr := startUDPEcho(t)
	localhostIPs, err := net.DefaultResolver.LookupNetIP(context.Background(), "ip", "localhost")
	require.NoError(t, err)
	require.NotEmpty(t, localhostIPs)
	fqdnEchoAddr := startUDPEchoOnIP(t, localhostIPs[0].Unmap().AsSlice())
	_, fqdnPort, err := net.SplitHostPort(fqdnEchoAddr)
	require.NoError(t, err)

	env := startTestFallbackServer(t, true, peers.AddOptions{Name: "alice", Password: "alice-password"})
	cli := newAnyTLSClient(t, env.addr, "alice-password", env.spkiPin)

	uotRaw, err := cli.CreateProxy(context.Background(), uot.RequestDestination(uot.Version))
	require.NoError(t, err)
	defer uotRaw.Close()

	req := uot.Request{IsConnect: false, Destination: M.ParseSocksaddr("0.0.0.0:0")}
	require.NoError(t, uot.WriteRequest(uotRaw, req))
	uotConn := uot.NewConn(uotRaw, req)

	sendAndRecv := func(dest M.Socksaddr, payload string) {
		t.Helper()
		wb := buf.NewSize(uotConn.FrontHeadroom() + len(payload))
		wb.Resize(uotConn.FrontHeadroom(), 0)
		_, werr := wb.Write([]byte(payload))
		require.NoError(t, werr)
		require.NoError(t, uotConn.WritePacket(wb, dest))

		rb := buf.NewSize(4096)
		defer rb.Release()
		require.NoError(t, uotRaw.SetReadDeadline(time.Now().Add(3*time.Second)))
		_, rerr := uotConn.ReadPacket(rb)
		require.NoError(t, rerr)
		assert.Equal(t, payload, string(rb.Bytes()))
	}

	// 1. Valid IPv4 packet succeeds.
	sendAndRecv(M.ParseSocksaddr(udpEchoAddr), "uot-nonconnect-1")

	// 2. Blocked destination packet is dropped without tearing down the UoT session.
	blockedBuf := buf.NewSize(uotConn.FrontHeadroom() + len("drop-me"))
	blockedBuf.Resize(uotConn.FrontHeadroom(), 0)
	_, err = blockedBuf.Write([]byte("drop-me"))
	require.NoError(t, err)
	require.NoError(t, uotConn.WritePacket(blockedBuf, M.ParseSocksaddr("10.9.0.2:53")))

	// 3. FQDN destination resolves and hits DNS cache on subsequent packet.
	fqdnDest := M.ParseSocksaddr(net.JoinHostPort("localhost", fqdnPort))
	sendAndRecv(fqdnDest, "uot-fqdn-1")
	sendAndRecv(fqdnDest, "uot-fqdn-2")

	// 4. Subsequent valid IPv4 packet confirms session survived blocked packet.
	sendAndRecv(M.ParseSocksaddr(udpEchoAddr), "uot-nonconnect-2")
}

func TestFallbackServerSkipsMeshRelayPeers(t *testing.T) {
	tcpEchoAddr := startTCPEcho(t)
	env := startTestFallbackServer(t, true,
		peers.AddOptions{Name: "alice", Password: "alice-password"},
		peers.AddOptions{Name: "to-rome", Password: "relay-password", To: "rome"},
	)

	active, err := env.srv.ReloadPeers()
	require.NoError(t, err)
	assert.Equal(t, 1, active, "mesh relay peer with to= must not be accepted as local AnyTLS user")

	// Normal local peer succeeds.
	aliceCli := newAnyTLSClient(t, env.addr, "alice-password", env.spkiPin)
	aliceStream, err := aliceCli.CreateProxy(context.Background(), M.ParseSocksaddr(tcpEchoAddr))
	require.NoError(t, err)
	defer aliceStream.Close()
	assertTCPEcho(t, aliceStream, "alice-local-ok")

	// Mesh relay peer password must be rejected by AnyTLS fallback.
	assertAnyTLSAuthRejected(t, env.addr, "relay-password", env.spkiPin)

	// Converting alice into a mesh relay peer and reloading terminates alice's active session.
	raw, err := peers.Render([]peers.Peer{
		{Name: "alice", Password: "alice-password", To: "rome"},
		{Name: "to-rome", Password: "relay-password", To: "rome"},
	})
	require.NoError(t, err)
	require.NoError(t, os.WriteFile(env.store.Path, raw, 0o600))

	active, err = env.srv.ReloadPeers()
	require.NoError(t, err)
	assert.Equal(t, 0, active)

	_ = aliceStream.SetReadDeadline(time.Now().Add(2 * time.Second))
	_, rerr := aliceStream.Read(make([]byte, 16))
	require.Error(t, rerr, "peer converted to mesh relay must lose established AnyTLS session")
}
