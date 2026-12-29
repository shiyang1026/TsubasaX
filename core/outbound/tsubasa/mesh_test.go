package tsubasa_test

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/AFK-in-RL/tsubasa/mesh"
	"github.com/AFK-in-RL/tsubasa/netstack"
	"github.com/AFK-in-RL/tsubasa/relay"
	"github.com/AFK-in-RL/tsubasa/sizing"
	mDNS "github.com/miekg/dns"
	"github.com/sagernet/sing-box/adapter"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/engine"
	"github.com/shiyang1026/TsubasaX/core/outbound/tsubasa"
	"github.com/shiyang1026/TsubasaX/core/profile"
)

func meshControlRequest(t *testing.T, inst *engine.Instance, method, path string, body any) (int, []byte) {
	t.Helper()
	var reader io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		require.NoError(t, err)
		reader = bytes.NewReader(raw)
	}
	req := httptest.NewRequest(method, path, reader)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	rec := httptest.NewRecorder()
	inst.ControlAPIHandler().ServeHTTP(rec, req)
	return rec.Code, rec.Body.Bytes()
}

func reserveFreeLoopbackUDPPort(t *testing.T) int {
	t.Helper()
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	require.NoError(t, err)
	port := conn.LocalAddr().(*net.UDPAddr).Port
	require.NoError(t, conn.Close())
	return port
}

type mockFlowReturn struct {
	headroom int
	onPacket func(pkt []byte)
}

func (r *mockFlowReturn) ReturnHeadroom() int { return r.headroom }

func (r *mockFlowReturn) ReturnPackets(packets [][]byte) [][]byte {
	for _, raw := range packets {
		if len(raw) <= r.headroom {
			continue
		}
		pkt := slices.Clone(raw[r.headroom:])
		r.onPacket(pkt)
	}
	return packets[:0]
}

// attachProviderEchoBridge attaches a simulated host netstack.Engine to a Desktop Provider
// MeshEndpoint through the exact FlowOutbound (AttachReturn / ReturnPackets / WritePackets)
// contract so remote Mesh peers can dial local ports over TCP and UDP.
func attachProviderEchoBridge(t *testing.T, ep *tsubasa.MeshEndpoint) {
	t.Helper()
	v4, _ := ep.PortAddresses()
	require.True(t, v4.IsValid(), "provider endpoint must expose a valid IPv4 port address")

	dialer := providerEchoDialer{}
	nsEngine, err := netstack.New(ep.PortMTU(), dialer, func(pkt []byte) error {
		return ep.WritePackets([][]byte{slices.Clone(pkt)})
	})
	require.NoError(t, err)

	ctx, cancel := context.WithCancel(context.Background())
	go nsEngine.Run(ctx)

	ret := &mockFlowReturn{
		headroom: 16,
		onPacket: func(pkt []byte) {
			nsEngine.Inject(pkt)
		},
	}
	require.NoError(t, ep.AttachReturn(ret))
	t.Cleanup(func() {
		_ = ep.DetachReturn(ret)
		cancel()
		nsEngine.Close()
	})
}

type providerEchoDialer struct{}

func (providerEchoDialer) DialContext(ctx context.Context, network, addr string) (net.Conn, error) {
	here, there := net.Pipe()
	src := netstack.Source(ctx).Addr().String()
	go func() {
		defer there.Close()
		buf := make([]byte, 1<<16)
		for {
			n, err := there.Read(buf)
			if err != nil {
				return
			}
			reply := fmt.Sprintf("%s|%s|%s|%s", network, src, addr, string(buf[:n]))
			if _, werr := there.Write([]byte(reply)); werr != nil {
				return
			}
		}
	}()
	return here, nil
}

func startPureMeshCoreInstance(t *testing.T, stateDir string, exposeLocal bool) *engine.Instance {
	t.Helper()
	resp, err := profile.BuildAppProfile(profile.AppProfileRequest{
		Platform:     profile.AppPlatformWindows,
		InboundMode:  "system_proxy",
		OutboundMode: "rule",
		LogDisabled:  true,
		MixedPort:    uint16(reserveFreeLoopbackTCPPort(t)),
		Mesh: &profile.AppMeshInput{
			Enabled:          true,
			StateDir:         stateDir,
			Transport:        "udp",
			EnableDHT:        new(false),
			ExposeLocalPorts: exposeLocal,
			AllowMeshOnly:    true,
		},
	})
	require.NoError(t, err)

	inst, err := engine.New(context.Background(), engine.Options{
		ConfigJSON:           []byte(resp.ConfigJSON),
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
	})
	require.NoError(t, err)
	require.NoError(t, inst.Start())
	t.Cleanup(func() { _ = inst.Close() })
	return inst
}

func reserveFreeLoopbackTCPPort(t *testing.T) int {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(t, err)
	port := ln.Addr().(*net.TCPAddr).Port
	require.NoError(t, ln.Close())
	return port
}

func meshStatusNodes(t *testing.T, inst *engine.Instance) (map[string]any, map[string]map[string]any) {
	t.Helper()
	code, raw := meshControlRequest(t, inst, http.MethodGet, "/tsubasax/mesh/status", nil)
	require.Equal(t, http.StatusOK, code, string(raw))
	var doc map[string]any
	require.NoError(t, json.Unmarshal(raw, &doc))

	byName := make(map[string]map[string]any)
	if primary, ok := doc["primary"].(map[string]any); ok {
		if nodes, ok := primary["nodes"].([]any); ok {
			for _, item := range nodes {
				if m, ok := item.(map[string]any); ok {
					if name, _ := m["name"].(string); name != "" {
						byName[name] = m
					}
				}
			}
		}
	}
	return doc, byName
}

func TestMeshEndToEndCreateInviteJoinDNSTCPUDPProviderAndShareRevoke(t *testing.T) {
	if engine.IsLowMemory() {
		t.Skip("desktop provider FlowOutbound test skipped under with_low_memory build")
	}

	dirA := t.TempDir()
	dirB := t.TempDir()
	dirC := t.TempDir()

	instA := startPureMeshCoreInstance(t, dirA, true)
	instB := startPureMeshCoreInstance(t, dirB, false)
	instC := startPureMeshCoreInstance(t, dirC, false)

	// Uninitialized mesh endpoints report configured=true, running=false.
	statusA, _ := meshStatusNodes(t, instA)
	assert.Equal(t, true, statusA["configured"])
	assert.Equal(t, false, statusA["running"])
	assert.Equal(t, true, statusA["provider_mode"])

	// Attach FlowOutbound host netstack echo bridge to Provider Node A.
	rawEpA, loaded := instA.Box().Endpoint().Get(profile.MeshEndpointTag)
	require.True(t, loaded)
	epA := rawEpA.(*tsubasa.MeshEndpoint)
	assert.Equal(t, adapter.PreMatchFlow, epA.PreMatchFlow(N.NetworkTCP, netip.Addr{}))
	attachProviderEchoBridge(t, epA)

	// Verify Consumer Node B stays in Consumer mode (PreMatchContinue, zero PortAddresses).
	rawEpB, loaded := instB.Box().Endpoint().Get(profile.MeshEndpointTag)
	require.True(t, loaded)
	epB := rawEpB.(*tsubasa.MeshEndpoint)
	assert.Equal(t, adapter.PreMatchContinue, epB.PreMatchFlow(N.NetworkTCP, netip.Addr{}))
	v4B, _ := epB.PortAddresses()
	assert.False(t, v4B.IsValid())

	// 1. Create primary mesh on Node A; verify one-time owner_key is returned and NEVER persisted.
	code, rawCreate := meshControlRequest(t, instA, http.MethodPost, "/tsubasax/mesh/create", map[string]any{
		"name": "alpha",
		"can":  "own,relay,exit",
	})
	require.Equal(t, http.StatusOK, code, string(rawCreate))
	var createResp struct {
		OwnerKey string `json:"owner_key"`
		Network  string `json:"network"`
		Name     string `json:"name"`
		Self     string `json:"self"`
	}
	require.NoError(t, json.Unmarshal(rawCreate, &createResp))
	assert.True(t, strings.HasPrefix(createResp.OwnerKey, "tsubasa-owner:"))
	assert.True(t, strings.HasPrefix(createResp.Network, "tsubasa-net:"))
	assert.Equal(t, "alpha", createResp.Name)

	errWalk := filepath.WalkDir(dirA, func(path string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		content, rerr := os.ReadFile(path)
		if rerr != nil {
			return rerr
		}
		assert.NotContains(t, string(content), createResp.OwnerKey, "owner_key must never be written to disk (%s)", path)
		assert.NotContains(t, string(content), "tsubasa-owner:", "tsubasa-owner prefix must never be written to disk (%s)", path)
		return nil
	})
	require.NoError(t, errWalk)

	// Configure loopback reachable address on Node A so lateDoor opens a UDP listener for peers.
	portA := reserveFreeLoopbackUDPPort(t)
	code, rawChange := meshControlRequest(t, instA, http.MethodPost, "/tsubasax/mesh/change", map[string]any{
		"who": "alpha",
		"at":  []string{fmt.Sprintf("127.0.0.1:%d", portA)},
	})
	require.Equal(t, http.StatusOK, code, string(rawChange))

	// 2. Invite Node B and hot-join without restarting sing-box.
	code, rawInvite := meshControlRequest(t, instA, http.MethodPost, "/tsubasax/mesh/invite", map[string]any{
		"can": "own",
	})
	require.Equal(t, http.StatusOK, code, string(rawInvite))
	var inviteResp struct {
		Line string `json:"line"`
	}
	require.NoError(t, json.Unmarshal(rawInvite, &inviteResp))
	assert.True(t, strings.HasPrefix(inviteResp.Line, "tsubasa-join:"))

	code, rawJoinB := meshControlRequest(t, instB, http.MethodPost, "/tsubasax/mesh/join", map[string]any{
		"line": inviteResp.Line,
		"name": "beta",
	})
	require.Equal(t, http.StatusOK, code, string(rawJoinB))
	var joinBResp struct {
		Kind string `json:"kind"`
		ID   string `json:"id"`
		Name string `json:"name"`
	}
	require.NoError(t, json.Unmarshal(rawJoinB, &joinBResp))
	assert.Equal(t, "primary", joinBResp.Kind)
	assert.Equal(t, "beta", joinBResp.Name)

	// Wait until Node A and Node B exchange maps and know each other.
	var alphaInsideIP netip.Addr
	require.Eventually(t, func() bool {
		_, nodesB := meshStatusNodes(t, instB)
		alpha, ok := nodesB["alpha"]
		if !ok {
			return false
		}
		ipStr, _ := alpha["inside"].(string)
		ip, parseErr := netip.ParseAddr(ipStr)
		if parseErr != nil || !ip.Is4() {
			return false
		}
		alphaInsideIP = ip
		return epB.PreferredDomain(nil, "alpha.internal") && epB.PreferredAddress(nil, ip)
	}, 15*time.Second, 100*time.Millisecond)

	// 3. Verify .internal DNS resolution via sing-box DNSRouter (bypassing FakeIP).
	dnsRouter := instB.DNSRouter()
	require.NotNil(t, dnsRouter)
	queryDNS := func(qname string, qtype uint16) *mDNS.Msg {
		msg := new(mDNS.Msg)
		msg.SetQuestion(qname, qtype)
		resp, qerr := dnsRouter.Exchange(context.Background(), msg, adapter.DNSQueryOptions{})
		require.NoError(t, qerr)
		return resp
	}

	respA := queryDNS("alpha.internal.", mDNS.TypeA)
	assert.Equal(t, mDNS.RcodeSuccess, respA.Rcode)
	require.Len(t, respA.Answer, 1)
	aRec, ok := respA.Answer[0].(*mDNS.A)
	require.True(t, ok)
	assert.Equal(t, alphaInsideIP.String(), aRec.A.String())
	assert.Equal(t, uint32(30), aRec.Hdr.Ttl)

	respAAAA := queryDNS("alpha.internal.", mDNS.TypeAAAA)
	assert.Equal(t, mDNS.RcodeSuccess, respAAAA.Rcode)
	assert.Empty(t, respAAAA.Answer)

	respUnknown := queryDNS("does-not-exist.internal.", mDNS.TypeA)
	assert.Equal(t, mDNS.RcodeNameError, respUnknown.Rcode)
	assert.Empty(t, respUnknown.Answer)

	// 4. Verify TCP and UDP over Mesh from Consumer Node B -> Provider Node A (FlowOutbound bridge).
	tcpConn, err := epB.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr("alpha.internal:9001"))
	require.NoError(t, err)
	defer tcpConn.Close()
	require.NoError(t, tcpConn.SetDeadline(time.Now().Add(10*time.Second)))
	_, err = tcpConn.Write([]byte("hello-mesh-tcp"))
	require.NoError(t, err)
	buf := make([]byte, 256)
	n, err := tcpConn.Read(buf)
	require.NoError(t, err)
	assert.Contains(t, string(buf[:n]), "tcp|")
	assert.Contains(t, string(buf[:n]), ":9001|hello-mesh-tcp")

	// UDP via DialContext("udp", ...) and ListenPacket.
	udpConn, err := epB.DialContext(context.Background(), N.NetworkUDP, M.ParseSocksaddr(fmt.Sprintf("%s:9002", alphaInsideIP.String())))
	require.NoError(t, err)
	defer udpConn.Close()
	var udpReply string
	for range 5 {
		require.NoError(t, udpConn.SetDeadline(time.Now().Add(2*time.Second)))
		_, err = udpConn.Write([]byte("hello-mesh-udp"))
		require.NoError(t, err)
		n, err = udpConn.Read(buf)
		if err == nil {
			udpReply = string(buf[:n])
			break
		}
	}
	require.NotEmpty(t, udpReply)
	assert.Contains(t, udpReply, "udp|")
	assert.Contains(t, udpReply, ":9002|hello-mesh-udp")

	pc, err := epB.ListenPacket(context.Background(), M.ParseSocksaddr("alpha.internal:9003"))
	require.NoError(t, err)
	defer pc.Close()
	var pktReply string
	for range 5 {
		require.NoError(t, pc.SetDeadline(time.Now().Add(2*time.Second)))
		_, err = pc.WriteTo([]byte("hello-mesh-pkt"), &net.UDPAddr{IP: alphaInsideIP.AsSlice(), Port: 9003})
		require.NoError(t, err)
		n, _, err = pc.ReadFrom(buf)
		if err == nil {
			pktReply = string(buf[:n])
			break
		}
	}
	require.NotEmpty(t, pktReply)
	assert.Contains(t, pktReply, ":9003|hello-mesh-pkt")

	// 5. 24h Temporary Guest Share & Immediate Revoke.
	code, rawShare := meshControlRequest(t, instA, http.MethodPost, "/tsubasax/mesh/share", map[string]any{
		"targets": []string{"alpha:9001"},
	})
	require.Equal(t, http.StatusOK, code, string(rawShare))
	var shareResp struct {
		Line string `json:"line"`
	}
	require.NoError(t, json.Unmarshal(rawShare, &shareResp))
	assert.True(t, strings.HasPrefix(shareResp.Line, "tsubasa-share:"))

	code, rawJoinC := meshControlRequest(t, instC, http.MethodPost, "/tsubasax/mesh/join", map[string]any{
		"line": shareResp.Line,
		"name": "guest-carol",
	})
	require.Equal(t, http.StatusOK, code, string(rawJoinC))
	var joinCResp struct {
		Kind string `json:"kind"`
		ID   string `json:"id"`
	}
	require.NoError(t, json.Unmarshal(rawJoinC, &joinCResp))
	assert.Equal(t, "share", joinCResp.Kind)
	assert.True(t, strings.HasPrefix(joinCResp.ID, "share-"))

	rawEpC, loaded := instC.Box().Endpoint().Get(profile.MeshEndpointTag)
	require.True(t, loaded)
	epC := rawEpC.(*tsubasa.MeshEndpoint)

	// Wait for Guest C to discover alpha and be admitted on Node A.
	require.Eventually(t, func() bool {
		_, nodesA := meshStatusNodes(t, instA)
		_, hasGuest := nodesA["guest-carol"]
		return hasGuest && epC.PreferredDomain(nil, "alpha.internal")
	}, 15*time.Second, 100*time.Millisecond)

	// Guest C can reach granted port 9001.
	guestConn, err := epC.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr("alpha.internal:9001"))
	require.NoError(t, err)
	require.NoError(t, guestConn.SetDeadline(time.Now().Add(5*time.Second)))
	_, err = guestConn.Write([]byte("guest-ok"))
	require.NoError(t, err)
	n, err = guestConn.Read(buf)
	require.NoError(t, err)
	assert.Contains(t, string(buf[:n]), ":9001|guest-ok")

	// Guest C is rejected on ungranted port 9002.
	deniedConn, derr := epC.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr("alpha.internal:9002"))
	if derr == nil {
		_ = deniedConn.SetDeadline(time.Now().Add(3 * time.Second))
		_, _ = deniedConn.Write([]byte("guest-denied"))
		_, rerr := deniedConn.Read(buf)
		_ = deniedConn.Close()
		assert.Error(t, rerr, "ungranted port 9002 must reject guest stream")
	}

	// Revoke Guest C on Node A: active connection must terminate promptly.
	code, rawRevoke := meshControlRequest(t, instA, http.MethodPost, "/tsubasax/mesh/revoke", map[string]any{
		"who": "guest-carol",
	})
	require.Equal(t, http.StatusOK, code, string(rawRevoke))

	require.NoError(t, guestConn.SetReadDeadline(time.Now().Add(5*time.Second)))
	_, err = guestConn.Read(buf)
	assert.Error(t, err, "revoking guest must immediately cut active stream")
	_ = guestConn.Close()

	// Guest C leaves share cleanly and state directory is removed.
	code, rawLeave := meshControlRequest(t, instC, http.MethodPost, "/tsubasax/mesh/leave", map[string]any{
		"id": joinCResp.ID,
	})
	require.Equal(t, http.StatusOK, code, string(rawLeave))
	assert.NoDirExists(t, filepath.Join(dirC, "shares", joinCResp.ID))

	// 6. Verify error responses never leak invitation/share/owner secrets.
	const fakeSecret = "SUPERSECRET_MESH_CRED_999"
	code, badJoin := meshControlRequest(t, instC, http.MethodPost, "/tsubasax/mesh/join", map[string]any{
		"line": "tsubasa-join:" + fakeSecret,
	})
	assert.Equal(t, http.StatusBadRequest, code)
	assert.NotContains(t, string(badJoin), fakeSecret)

	code, badInvite := meshControlRequest(t, instA, http.MethodPost, "/tsubasax/mesh/invite", map[string]any{
		"owner_key": "tsubasa-owner:" + fakeSecret,
	})
	assert.Equal(t, http.StatusBadRequest, code)
	assert.NotContains(t, string(badInvite), fakeSecret)
}

func TestMeshExitOutboundEndToEndAndTelemetry(t *testing.T) {
	echoTCPAddr := startTCPEchoServer(t)
	echoUDPAddr := startUDPEchoServer(t)

	// Start a standalone relay.Mesh exit server with a local dialer pointing at our echo servers.
	srvDir := mesh.Dir(t.TempDir())
	srvConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	require.NoError(t, err)
	defer srvConn.Close()
	srvAddr := netip.MustParseAddrPort(srvConn.LocalAddr().String())

	owner, err := srvDir.Found("exit-tokyo", mesh.Own|mesh.Serves, time.Now())
	require.NoError(t, err)
	srvMap, err := srvDir.Open(time.Now())
	require.NoError(t, err)

	_, err = srvMap.Do(mesh.Ask{
		Do:  "change",
		Who: "exit-tokyo",
		At:  []string{srvAddr.String()},
		Key: owner.String(),
	}, time.Now())
	require.NoError(t, err)
	invAns, err := srvMap.Do(mesh.Ask{
		Do:  "invite",
		Can: "own",
		Key: owner.String(),
	}, time.Now())
	require.NoError(t, err)
	require.NoError(t, srvDir.Keep(srvMap))

	srvCfg := relay.Config{
		PSK:     relay.NoClients(),
		MaxWire: 1452,
		Policy:  sizing.Auto,
		FEC:     relay.FECConfig{Enabled: true, MaxGen: 8},
		Measure: true,
		Users:   relay.NewUsers(),
		Streams: true,
		Logger:  log.New(io.Discard, "", 0),
		Dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
			var d net.Dialer
			if network == "udp" {
				return d.DialContext(ctx, "udp", echoUDPAddr)
			}
			return d.DialContext(ctx, "tcp", echoTCPAddr)
		},
	}
	exitMesh := relay.NewMesh(srvMap, srvDir.Keep, srvCfg)
	srvCfg.Mesh = exitMesh
	dummyUpstream, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	require.NoError(t, err)
	defer dummyUpstream.Close()

	srv := relay.NewServer(srvConn, dummyUpstream.LocalAddr().(*net.UDPAddr), srvCfg)
	srvCtx, srvCancel := context.WithCancel(context.Background())
	var srvWG sync.WaitGroup
	srvWG.Go(func() {
		_ = srv.Run(srvCtx)
	})
	t.Cleanup(func() {
		srvCancel()
		_ = srvConn.Close()
		srvWG.Wait()
	})

	// Build a client profile with Mesh + tsubasa-mesh-exit outbound and join via Control API.
	clientStateDir := t.TempDir()
	resp, err := profile.BuildAppProfile(profile.AppProfileRequest{
		Platform:     profile.AppPlatformWindows,
		InboundMode:  "system_proxy",
		OutboundMode: "rule",
		LogDisabled:  true,
		MixedPort:    uint16(reserveFreeLoopbackTCPPort(t)),
		Mesh: &profile.AppMeshInput{
			Enabled:       true,
			StateDir:      clientStateDir,
			EnableDHT:     new(false),
			AllowMeshOnly: true,
			Exits: []profile.AppMeshExitInput{
				{Tag: "Tokyo-Mesh-Exit", ExitNode: "exit-tokyo"},
			},
		},
	})
	require.NoError(t, err)

	inst, err := engine.New(context.Background(), engine.Options{
		ConfigJSON:           []byte(resp.ConfigJSON),
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
	})
	require.NoError(t, err)
	require.NoError(t, inst.Start())
	defer func() { _ = inst.Close() }()

	code, rawJoin := meshControlRequest(t, inst, http.MethodPost, "/tsubasax/mesh/join", map[string]any{
		"line": invAns.Line,
		"name": "client-one",
	})
	require.Equal(t, http.StatusOK, code, string(rawJoin))

	require.Eventually(t, func() bool {
		doc, nodes := meshStatusNodes(t, inst)
		exits, _ := doc["exits"].([]any)
		_, hasExit := nodes["exit-tokyo"]
		return hasExit && len(exits) == 1
	}, 15*time.Second, 100*time.Millisecond)

	exitOb, loaded := inst.Box().Outbound().Outbound("Tokyo-Mesh-Exit")
	require.True(t, loaded)

	// TCP echo through tsubasa-mesh-exit.
	conn, err := exitOb.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr("198.51.100.77:80"))
	require.NoError(t, err)
	defer conn.Close()
	want := []byte("mesh-exit-tcp-payload")
	require.NoError(t, conn.SetDeadline(time.Now().Add(10*time.Second)))
	_, err = conn.Write(want)
	require.NoError(t, err)
	got := make([]byte, len(want))
	_, err = io.ReadFull(conn, got)
	require.NoError(t, err)
	assert.Equal(t, want, got)

	// UDP echo through tsubasa-mesh-exit ListenPacket.
	pc, err := exitOb.ListenPacket(context.Background(), M.ParseSocksaddr("198.51.100.77:5353"))
	require.NoError(t, err)
	defer pc.Close()
	buf := make([]byte, 128)
	var gotUDP string
	for range 5 {
		require.NoError(t, pc.SetDeadline(time.Now().Add(2*time.Second)))
		_, err = pc.WriteTo([]byte("mesh-exit-udp"), &net.UDPAddr{IP: net.IPv4(198, 51, 100, 77), Port: 5353})
		require.NoError(t, err)
		n, _, rerr := pc.ReadFrom(buf)
		if rerr == nil {
			gotUDP = string(buf[:n])
			break
		}
	}
	assert.Equal(t, "mesh-exit-udp", gotUDP)

	// Verify /tsubasax/tsubasa/telemetry exposes MeshExitOutbound telemetry.
	rawTele, err := inst.QueryControlRoute(tsubasa.TelemetryPath + "?tag=Tokyo-Mesh-Exit")
	require.NoError(t, err)
	var tele tsubasa.TelemetryResponse
	require.NoError(t, json.Unmarshal(rawTele, &tele))
	require.Len(t, tele.Outbounds, 1)
	assert.Equal(t, "Tokyo-Mesh-Exit", tele.Outbounds[0].Tag)
	assert.Equal(t, "mesh_exit", tele.Outbounds[0].ChannelMode)
	assert.Equal(t, "exit-tokyo", tele.Outbounds[0].ActiveServer)
	assert.False(t, tele.Outbounds[0].Quiesced)
	assert.Greater(t, tele.Outbounds[0].BytesUp, uint64(0))
	assert.Greater(t, tele.Outbounds[0].BytesDown, uint64(0))
}

func TestMeshEndpointCapabilitiesAndLowMemoryGuard(t *testing.T) {
	caps := engine.BuildCapabilities(tsubasa.Plugin())
	assert.Contains(t, caps.Endpoints, tsubasa.MeshEndpointType)
	assert.Contains(t, caps.DNSTransports, tsubasa.MeshDNSType)

	// Verify pure Mesh config on iOS defaults enable_dht=false while forcing expose_local_ports=false,
	// and honors explicit enable_dht=true.
	iosDefaultResp, err := profile.BuildAppProfile(profile.AppProfileRequest{
		Platform:    profile.AppPlatformIOS,
		LogDisabled: true,
		Mesh: &profile.AppMeshInput{
			Enabled:          true,
			StateDir:         t.TempDir(),
			ExposeLocalPorts: true,
			AllowMeshOnly:    true,
		},
	})
	require.NoError(t, err)

	var doc map[string]any
	require.NoError(t, json.Unmarshal([]byte(iosDefaultResp.ConfigJSON), &doc))
	endpoints := doc["endpoints"].([]any)
	require.Len(t, endpoints, 1)
	epDoc := endpoints[0].(map[string]any)
	assert.Equal(t, false, epDoc["enable_dht"])
	assert.Equal(t, false, epDoc["expose_local_ports"])

	require.NoError(t, engine.CheckConfig(context.Background(), engine.Options{
		ConfigJSON:           []byte(iosDefaultResp.ConfigJSON),
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
	}))

	iosOptInDHTResp, err := profile.BuildAppProfile(profile.AppProfileRequest{
		Platform:    profile.AppPlatformIOS,
		LogDisabled: true,
		Mesh: &profile.AppMeshInput{
			Enabled:   true,
			StateDir:  t.TempDir(),
			EnableDHT: new(true),
		},
	})
	require.NoError(t, err)
	var optInDHTDoc map[string]any
	require.NoError(t, json.Unmarshal([]byte(iosOptInDHTResp.ConfigJSON), &optInDHTDoc))
	assert.Equal(t, true, optInDHTDoc["endpoints"].([]any)[0].(map[string]any)["enable_dht"])

	// Verify runtime endpoint defaults enable_dht=!lowMemory when omitted.
	instDefaultDHT, err := engine.New(context.Background(), engine.Options{
		ConfigJSON: []byte(fmt.Sprintf(`{
			"log": {"disabled": true},
			"endpoints": [{"type": "tsubasa-mesh", "tag": "mesh", "state_dir": %q}],
			"outbounds": [{"type": "direct", "tag": "direct"}],
			"route": {"final": "direct"}
		}`, t.TempDir())),
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
	})
	require.NoError(t, err)
	require.NoError(t, instDefaultDHT.Start())
	defer func() { _ = instDefaultDHT.Close() }()
	statusDefault, _ := meshStatusNodes(t, instDefaultDHT)
	assert.Equal(t, !engine.IsLowMemory(), statusDefault["enable_dht"])
}

func TestMeshConcurrentPrimaryCreateAndJoinSerializeWithoutLeak(t *testing.T) {
	inst := startPureMeshCoreInstance(t, t.TempDir(), false)

	const callers = 8
	var (
		wg        sync.WaitGroup
		succeeded atomic.Int32
		conflicts atomic.Int32
		startCh   = make(chan struct{})
	)
	for i := range callers {
		wg.Go(func() {
			<-startCh
			code, _ := meshControlRequest(t, inst, http.MethodPost, "/tsubasax/mesh/create", map[string]any{
				"name": fmt.Sprintf("node-%d", i),
			})
			switch code {
			case http.StatusOK:
				succeeded.Add(1)
			case http.StatusConflict:
				conflicts.Add(1)
			default:
				t.Errorf("unexpected status %d from concurrent create", code)
			}
		})
	}
	close(startCh)
	wg.Wait()

	assert.Equal(t, int32(1), succeeded.Load(), "exactly one concurrent create must succeed")
	assert.Equal(t, int32(callers-1), conflicts.Load(), "all losing concurrent creates must return 409")
}

// TestMeshProviderEchoHelperProcess runs as a distinct child process (different PID from the
// test runner) listening on 0.0.0.0 (TCP+UDP) and 127.0.0.1 (TCP) so Desktop Provider's
// real PID and non-loopback listener enforcement is exercised without test backdoors.
func TestMeshProviderEchoHelperProcess(t *testing.T) {
	if os.Getenv("TSUBASAX_MESH_ECHO_HELPER") != "1" {
		return
	}
	openTCP, err := net.Listen("tcp4", "0.0.0.0:0")
	if err != nil {
		os.Exit(2)
	}
	defer openTCP.Close()

	loopTCP, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		os.Exit(3)
	}
	defer loopTCP.Close()

	openUDP, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4zero, Port: 0})
	if err != nil {
		os.Exit(4)
	}
	defer openUDP.Close()

	serveTCP := func(ln net.Listener, tag string) {
		for {
			c, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				buf := make([]byte, 4096)
				for {
					n, rerr := conn.Read(buf)
					if rerr != nil {
						return
					}
					if _, werr := conn.Write(append([]byte(tag+":"), buf[:n]...)); werr != nil {
						return
					}
				}
			}(c)
		}
	}
	go serveTCP(openTCP, "open-tcp")
	go serveTCP(loopTCP, "loop-tcp")
	go func() {
		buf := make([]byte, 4096)
		for {
			n, from, rerr := openUDP.ReadFromUDP(buf)
			if rerr != nil {
				return
			}
			_, _ = openUDP.WriteToUDP(append([]byte("open-udp:"), buf[:n]...), from)
		}
	}()

	fmt.Printf("%d %d %d\n",
		openTCP.Addr().(*net.TCPAddr).Port,
		loopTCP.Addr().(*net.TCPAddr).Port,
		openUDP.LocalAddr().(*net.UDPAddr).Port,
	)
	_, _ = io.Copy(io.Discard, os.Stdin)
	os.Exit(0)
}

func startExternalProviderEchoHelper(t *testing.T) (openTCPPort, loopbackTCPPort, openUDPPort int) {
	t.Helper()
	cmd := exec.Command(os.Args[0], "-test.run=^TestMeshProviderEchoHelperProcess$")
	cmd.Env = append(os.Environ(), "TSUBASAX_MESH_ECHO_HELPER=1")
	stdin, err := cmd.StdinPipe()
	require.NoError(t, err)
	stdout, err := cmd.StdoutPipe()
	require.NoError(t, err)
	require.NoError(t, cmd.Start())
	t.Cleanup(func() {
		_ = stdin.Close()
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
	})

	var line strings.Builder
	b := make([]byte, 1)
	for {
		n, rerr := stdout.Read(b)
		require.NoError(t, rerr)
		if n == 0 || b[0] == '\n' {
			break
		}
		line.WriteByte(b[0])
	}
	parts := strings.Fields(line.String())
	require.Len(t, parts, 3, "unexpected helper port line: %q", line.String())
	openTCPPort, err = strconv.Atoi(parts[0])
	require.NoError(t, err)
	loopbackTCPPort, err = strconv.Atoi(parts[1])
	require.NoError(t, err)
	openUDPPort, err = strconv.Atoi(parts[2])
	require.NoError(t, err)
	return openTCPPort, loopbackTCPPort, openUDPPort
}

type passThroughReturn struct {
	headroom int
	calls    atomic.Int32
}

func (r *passThroughReturn) ReturnHeadroom() int { return r.headroom }

func (r *passThroughReturn) ReturnPackets(packets [][]byte) [][]byte {
	r.calls.Add(1)
	return packets // Simulate real sing-tun forwardReturn returning returnPass for unsolicited inbound flows.
}

func TestMeshDesktopProviderInboundFallbackSystemProxyAndSingTunPassThrough(t *testing.T) {
	if engine.IsLowMemory() {
		t.Skip("desktop provider inbound bridge test skipped under with_low_memory build")
	}

	openTCPPort, loopbackTCPPort, openUDPPort := startExternalProviderEchoHelper(t)

	// Start Provider Node A (NO AttachReturn initially -> simulates system_proxy / pre-outbound TUN)
	// and Consumer Node B.
	instA := startPureMeshCoreInstance(t, t.TempDir(), true)
	instB := startPureMeshCoreInstance(t, t.TempDir(), false)

	code, rawCreate := meshControlRequest(t, instA, http.MethodPost, "/tsubasax/mesh/create", map[string]any{
		"name": "provider-a",
		"can":  "own,relay",
	})
	require.Equal(t, http.StatusOK, code, string(rawCreate))

	portA := reserveFreeLoopbackUDPPort(t)
	code, rawChange := meshControlRequest(t, instA, http.MethodPost, "/tsubasax/mesh/change", map[string]any{
		"who": "provider-a",
		"at":  []string{fmt.Sprintf("127.0.0.1:%d", portA)},
	})
	require.Equal(t, http.StatusOK, code, string(rawChange))

	code, rawInvite := meshControlRequest(t, instA, http.MethodPost, "/tsubasax/mesh/invite", map[string]any{
		"can": "own",
	})
	require.Equal(t, http.StatusOK, code, string(rawInvite))
	var inv struct {
		Line string `json:"line"`
	}
	require.NoError(t, json.Unmarshal(rawInvite, &inv))

	code, rawJoin := meshControlRequest(t, instB, http.MethodPost, "/tsubasax/mesh/join", map[string]any{
		"line": inv.Line,
		"name": "consumer-b",
	})
	require.Equal(t, http.StatusOK, code, string(rawJoin))

	rawEpA, loaded := instA.Box().Endpoint().Get(profile.MeshEndpointTag)
	require.True(t, loaded)
	epA := rawEpA.(*tsubasa.MeshEndpoint)

	rawEpB, loaded := instB.Box().Endpoint().Get(profile.MeshEndpointTag)
	require.True(t, loaded)
	epB := rawEpB.(*tsubasa.MeshEndpoint)

	require.Eventually(t, func() bool {
		return epB.PreferredDomain(nil, "provider-a.internal")
	}, 15*time.Second, 100*time.Millisecond)

	assertOpenAndLoopback := func(label string) {
		t.Helper()
		// 0.0.0.0 TCP service in external PID succeeds.
		c, err := epB.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr(fmt.Sprintf("provider-a.internal:%d", openTCPPort)))
		require.NoError(t, err, label)
		require.NoError(t, c.SetDeadline(time.Now().Add(5*time.Second)))
		_, err = c.Write([]byte("ping-" + label))
		require.NoError(t, err)
		buf := make([]byte, 128)
		n, err := c.Read(buf)
		require.NoError(t, err, label)
		_ = c.Close()
		assert.Equal(t, "open-tcp:ping-"+label, string(buf[:n]))

		// 0.0.0.0 UDP service in external PID succeeds.
		uc, err := epB.DialContext(context.Background(), N.NetworkUDP, M.ParseSocksaddr(fmt.Sprintf("provider-a.internal:%d", openUDPPort)))
		require.NoError(t, err, label)
		var udpGot string
		for range 5 {
			require.NoError(t, uc.SetDeadline(time.Now().Add(1500*time.Millisecond)))
			_, err = uc.Write([]byte("uping-" + label))
			require.NoError(t, err)
			n, err = uc.Read(buf)
			if err == nil {
				udpGot = string(buf[:n])
				break
			}
		}
		_ = uc.Close()
		assert.Equal(t, "open-udp:uping-"+label, udpGot)

		// Pure 127.0.0.1 loopback-only listener must be REJECTED (prevents Control API exposure).
		lc, lerr := epB.DialContext(context.Background(), N.NetworkTCP, M.ParseSocksaddr(fmt.Sprintf("provider-a.internal:%d", loopbackTCPPort)))
		if lerr == nil {
			_ = lc.SetDeadline(time.Now().Add(3 * time.Second))
			_, _ = lc.Write([]byte("must-reject"))
			_, rerr := lc.Read(buf)
			_ = lc.Close()
			assert.Error(t, rerr, "%s: loopback-only 127.0.0.1 listener must be rejected", label)
		}
	}

	// Path 1: No AttachReturn (system_proxy / before first outbound TUN flow).
	assertOpenAndLoopback("no-return")

	// Path 2: Attached tun.Return that returns unconsumed packets (simulating real sing-tun forwardReturn).
	passRet := &passThroughReturn{headroom: 16}
	require.NoError(t, epA.AttachReturn(passRet))
	defer func() { _ = epA.DetachReturn(passRet) }()
	assertOpenAndLoopback("sing-tun-pass")
	assert.Greater(t, passRet.calls.Load(), int32(0), "attached ReturnPackets must be consulted before provider bridge fallback")
}

func TestMeshInProcessInvokeControlRouteAndErrorRedaction(t *testing.T) {
	inst := startPureMeshCoreInstance(t, t.TempDir(), false)

	createdRaw, err := inst.InvokeControlRoute(http.MethodPost, "/tsubasax/mesh/create", []byte(`{"name":"mobile-node"}`))
	require.NoError(t, err)
	var created struct {
		OwnerKey string `json:"owner_key"`
		Network  string `json:"network"`
		Name     string `json:"name"`
		Self     string `json:"self"`
	}
	require.NoError(t, json.Unmarshal(createdRaw, &created))
	assert.True(t, strings.HasPrefix(created.OwnerKey, "tsubasa-owner:"))
	assert.Equal(t, "mobile-node", created.Name)
	assert.NotEmpty(t, created.Network)
	assert.NotEmpty(t, created.Self)

	statusRaw, err := inst.InvokeControlRoute(http.MethodGet, "/tsubasax/mesh/status", nil)
	require.NoError(t, err)
	assert.Contains(t, string(statusRaw), `"mobile-node"`)

	// Duplicate create must surface HTTP 409 and lossless structured JSON error payload.
	_, err = inst.InvokeControlRoute(http.MethodPost, "/tsubasax/mesh/create", []byte(`{"name":"second-node"}`))
	require.Error(t, err)
	assert.Contains(t, err.Error(), "status 409")
	assert.Contains(t, err.Error(), `"code":"already_joined"`)
	assert.Contains(t, err.Error(), "primary mesh network is already initialized")

	// Invalid node name on change must preserve code and suggestion across InvokeControlRoute.
	_, err = inst.InvokeControlRoute(http.MethodPost, "/tsubasax/mesh/change", []byte(`{"who":"mobile-node","name":"Sia的 MacBook Pro"}`))
	require.Error(t, err)
	assert.Contains(t, err.Error(), "status 400")
	assert.Contains(t, err.Error(), `"code":"invalid_node_name"`)
	assert.Contains(t, err.Error(), `"suggestion":"sia-macbook-pro"`)

	// Invalid join must redact tsubasa-join secret in the returned error.
	_, err = inst.InvokeControlRoute(http.MethodPost, "/tsubasax/mesh/join", []byte(`{"line":"tsubasa-join:super-secret-payload","name":"dup"}`))
	require.Error(t, err)
	assert.NotContains(t, err.Error(), "super-secret-payload")
}

func TestMeshThingsDiscoveryProviderVsConsumer(t *testing.T) {
	if engine.IsLowMemory() {
		t.Skip("desktop provider things discovery test skipped under with_low_memory build")
	}

	openTCPPort, loopbackTCPPort, _ := startExternalProviderEchoHelper(t)

	// Provider A omits adapter_addr intentionally to verify fallback to default valid IPv4;
	// Consumer B disables expose_local_ports and must return an empty things list.
	instA := startPureMeshCoreInstance(t, t.TempDir(), true)
	instB := startPureMeshCoreInstance(t, t.TempDir(), false)

	code, rawCreate := meshControlRequest(t, instA, http.MethodPost, "/tsubasax/mesh/create", map[string]any{
		"name": "provider-a",
		"can":  "own,relay",
	})
	require.Equal(t, http.StatusOK, code, string(rawCreate))
	var createResp struct {
		OwnerKey string `json:"owner_key"`
	}
	require.NoError(t, json.Unmarshal(rawCreate, &createResp))

	portA := reserveFreeLoopbackUDPPort(t)
	code, rawChange := meshControlRequest(t, instA, http.MethodPost, "/tsubasax/mesh/change", map[string]any{
		"who":       "provider-a",
		"owner_key": createResp.OwnerKey,
		"at":        []string{fmt.Sprintf("127.0.0.1:%d", portA)},
	})
	require.Equal(t, http.StatusOK, code, string(rawChange))

	code, rawInv := meshControlRequest(t, instA, http.MethodPost, "/tsubasax/mesh/invite", map[string]any{
		"owner_key": createResp.OwnerKey,
		"can":       "open,relay",
	})
	require.Equal(t, http.StatusOK, code, string(rawInv))
	var invResp struct {
		Line string `json:"line"`
	}
	require.NoError(t, json.Unmarshal(rawInv, &invResp))

	code, rawJoin := meshControlRequest(t, instB, http.MethodPost, "/tsubasax/mesh/join", map[string]any{
		"line": invResp.Line,
		"name": "consumer-b",
	})
	require.Equal(t, http.StatusOK, code, string(rawJoin))

	require.Eventually(t, func() bool {
		_, nodesA := meshStatusNodes(t, instA)
		_, nodesB := meshStatusNodes(t, instB)
		_, aSeesB := nodesA["consumer-b"]
		_, bSeesA := nodesB["provider-a"]
		return aSeesB && bSeesA
	}, 15*time.Second, 100*time.Millisecond)

	// Consumer B queries Provider A's exposed local services: 0.0.0.0 port is visible, 127.0.0.1 is hidden.
	var providerPorts []int
	require.Eventually(t, func() bool {
		rawThings, err := instB.InvokeControlRoute(http.MethodGet, "/tsubasax/mesh/nodes/provider-a/things", nil)
		if err != nil {
			return false
		}
		var resp struct {
			Node   string `json:"node"`
			Things []struct {
				Port uint16 `json:"port"`
			} `json:"things"`
		}
		if err := json.Unmarshal(rawThings, &resp); err != nil {
			return false
		}
		ports := make([]int, 0, len(resp.Things))
		for _, item := range resp.Things {
			ports = append(ports, int(item.Port))
		}
		providerPorts = ports
		return slices.Contains(ports, openTCPPort)
	}, 15*time.Second, 200*time.Millisecond)
	assert.Contains(t, providerPorts, openTCPPort)
	assert.NotContains(t, providerPorts, loopbackTCPPort, "loopback-only 127.0.0.1 port must not be advertised")

	// Provider A queries Consumer B's things: Consumer mode must never scan or advertise local ports.
	rawConsumerThings, err := instA.InvokeControlRoute(http.MethodGet, "/tsubasax/mesh/nodes/consumer-b/things", nil)
	require.NoError(t, err)
	var consumerResp struct {
		Node   string `json:"node"`
		Things []any  `json:"things"`
	}
	require.NoError(t, json.Unmarshal(rawConsumerThings, &consumerResp))
	assert.Equal(t, "consumer-b", consumerResp.Node)
	assert.Empty(t, consumerResp.Things, "consumer node must return empty things list")

	// Provider A queries its own things endpoint: non-loopback exposed port is returned, loopback-only port is excluded.
	rawSelfProviderThings, err := instA.InvokeControlRoute(http.MethodGet, "/tsubasax/mesh/nodes/provider-a/things", nil)
	require.NoError(t, err)
	var selfProviderResp struct {
		Node   string `json:"node"`
		Things []struct {
			Port uint16 `json:"port"`
		} `json:"things"`
	}
	require.NoError(t, json.Unmarshal(rawSelfProviderThings, &selfProviderResp))
	assert.Equal(t, "provider-a", selfProviderResp.Node)
	selfPorts := make([]int, 0, len(selfProviderResp.Things))
	for _, item := range selfProviderResp.Things {
		selfPorts = append(selfPorts, int(item.Port))
	}
	assert.Contains(t, selfPorts, openTCPPort)
	assert.NotContains(t, selfPorts, loopbackTCPPort)

	// Consumer B queries its own things endpoint: must return an empty list without advertising local ports.
	rawSelfConsumerThings, err := instB.InvokeControlRoute(http.MethodGet, "/tsubasax/mesh/nodes/consumer-b/things", nil)
	require.NoError(t, err)
	var selfConsumerResp struct {
		Node   string `json:"node"`
		Things []any  `json:"things"`
	}
	require.NoError(t, json.Unmarshal(rawSelfConsumerThings, &selfConsumerResp))
	assert.Equal(t, "consumer-b", selfConsumerResp.Node)
	assert.Empty(t, selfConsumerResp.Things)
}

func TestMeshSelfInternalRoutingAndStatusDiagnostics(t *testing.T) {
	if engine.IsLowMemory() {
		t.Skip("desktop provider self-routing test skipped under with_low_memory build")
	}

	openTCPPort, loopbackTCPPort, openUDPPort := startExternalProviderEchoHelper(t)

	instProvider := startPureMeshCoreInstance(t, t.TempDir(), true)
	instConsumer := startPureMeshCoreInstance(t, t.TempDir(), false)

	code, rawCreate := meshControlRequest(t, instProvider, http.MethodPost, "/tsubasax/mesh/create", map[string]any{
		"name": "self-provider",
		"can":  "own,relay",
	})
	require.Equal(t, http.StatusOK, code, string(rawCreate))
	var created struct {
		OwnerKey string `json:"owner_key"`
	}
	require.NoError(t, json.Unmarshal(rawCreate, &created))

	// Check status diagnostics right after creating network without public anchor.
	readPrimaryDiag := func(t *testing.T, inst *engine.Instance) (inNet, hasAnchor, canManage bool, pending int) {
		t.Helper()
		rawStatus, err := inst.InvokeControlRoute(http.MethodGet, "/tsubasax/mesh/status", nil)
		require.NoError(t, err)
		var st struct {
			Primary struct {
				In               bool `json:"in"`
				HasPublicAnchor  bool `json:"has_public_anchor"`
				CanManage        bool `json:"can_manage"`
				PendingPeerCount int  `json:"pending_peer_count"`
			} `json:"primary"`
		}
		require.NoError(t, json.Unmarshal(rawStatus, &st))
		return st.Primary.In, st.Primary.HasPublicAnchor, st.Primary.CanManage, st.Primary.PendingPeerCount
	}

	inNet, hasAnchor, canManage, pending := readPrimaryDiag(t, instProvider)
	assert.True(t, inNet)
	assert.False(t, hasAnchor)
	assert.True(t, canManage)
	assert.Equal(t, 0, pending)

	getMeshEndpoint := func(t *testing.T, inst *engine.Instance) *tsubasa.MeshEndpoint {
		t.Helper()
		rawEp, loaded := inst.Box().Endpoint().Get(profile.MeshEndpointTag)
		require.True(t, loaded)
		return rawEp.(*tsubasa.MeshEndpoint)
	}

	// Self domain and self inside IP must be matched by PreferredDomain/PreferredAddress,
	// while PreMatchFlow skips self inside IP so it takes the L4 DialContext/ListenPacket path.
	epProvider := getMeshEndpoint(t, instProvider)
	selfIP, ok := epProvider.LookupDomainIP("self-provider.internal")
	require.True(t, ok)
	assert.True(t, epProvider.PreferredDomain(nil, "self-provider.internal"))
	assert.True(t, epProvider.PreferredAddress(nil, selfIP))
	assert.Equal(t, adapter.PreMatchContinue, epProvider.PreMatchFlow(N.NetworkTCP, selfIP))

	// Provider dials <self>.internal and <selfIP> over TCP to exposed port.
	for _, dst := range []M.Socksaddr{
		{Fqdn: "self-provider.internal", Port: uint16(openTCPPort)},
		{Addr: selfIP, Port: uint16(openTCPPort)},
	} {
		conn, err := epProvider.DialContext(t.Context(), N.NetworkTCP, dst)
		require.NoError(t, err, "self TCP dial to %v should succeed", dst)
		_, err = conn.Write([]byte("ping-self"))
		require.NoError(t, err)
		wantReply := "open-tcp:ping-self"
		buf := make([]byte, len(wantReply))
		require.NoError(t, conn.SetReadDeadline(time.Now().Add(3*time.Second)))
		_, err = io.ReadFull(conn, buf)
		require.NoError(t, err)
		assert.Equal(t, wantReply, string(buf))
		_ = conn.Close()
	}

	// Provider dials <self>.internal over UDP to exposed UDP port.
	pconn, err := epProvider.ListenPacket(t.Context(), M.Socksaddr{Fqdn: "self-provider.internal", Port: uint16(openUDPPort)})
	require.NoError(t, err)
	_, err = pconn.WriteTo([]byte("udp-self"), &net.UDPAddr{IP: selfIP.AsSlice(), Port: openUDPPort})
	require.NoError(t, err)
	require.NoError(t, pconn.SetReadDeadline(time.Now().Add(3*time.Second)))
	udpBuf := make([]byte, 64)
	n, _, err := pconn.ReadFrom(udpBuf)
	require.NoError(t, err)
	assert.Equal(t, "open-udp:udp-self", string(udpBuf[:n]))
	_ = pconn.Close()

	// Provider must still block loopback-only port on <self>.internal.
	_, err = epProvider.DialContext(t.Context(), N.NetworkTCP, M.Socksaddr{Fqdn: "self-provider.internal", Port: uint16(loopbackTCPPort)})
	require.Error(t, err)
	assert.Contains(t, err.Error(), "not exposed")

	// Add a fixed address to provider, then join a consumer without admit rights to verify diagnostics & disabled self-dial.
	portA := reserveFreeLoopbackUDPPort(t)
	code, rawChange := meshControlRequest(t, instProvider, http.MethodPost, "/tsubasax/mesh/change", map[string]any{
		"who":       "self-provider",
		"owner_key": created.OwnerKey,
		"at":        []string{fmt.Sprintf("127.0.0.1:%d", portA)},
	})
	require.Equal(t, http.StatusOK, code, string(rawChange))
	_, hasAnchor, _, _ = readPrimaryDiag(t, instProvider)
	assert.True(t, hasAnchor)

	code, rawInv := meshControlRequest(t, instProvider, http.MethodPost, "/tsubasax/mesh/invite", map[string]any{
		"owner_key": created.OwnerKey,
		"can":       "open,relay",
	})
	require.Equal(t, http.StatusOK, code, string(rawInv))
	var inv struct {
		Line string `json:"line"`
	}
	require.NoError(t, json.Unmarshal(rawInv, &inv))

	code, rawJoin := meshControlRequest(t, instConsumer, http.MethodPost, "/tsubasax/mesh/join", map[string]any{
		"line": inv.Line,
		"name": "self-consumer",
	})
	require.Equal(t, http.StatusOK, code, string(rawJoin))

	require.Eventually(t, func() bool {
		inC, hasAnchorC, canManageC, pendingC := readPrimaryDiag(t, instConsumer)
		return inC && hasAnchorC && !canManageC && pendingC == 0
	}, 15*time.Second, 100*time.Millisecond)

	// Consumer matches <self>.internal and <selfIP> locally (never leaks to proxy) and returns explicit local disabled error.
	epConsumer := getMeshEndpoint(t, instConsumer)
	consumerSelfIP, ok := epConsumer.LookupDomainIP("self-consumer.internal")
	require.True(t, ok)
	assert.True(t, epConsumer.PreferredDomain(nil, "self-consumer.internal"))
	assert.True(t, epConsumer.PreferredAddress(nil, consumerSelfIP))

	_, err = epConsumer.DialContext(t.Context(), N.NetworkTCP, M.Socksaddr{Fqdn: "self-consumer.internal", Port: uint16(openTCPPort)})
	require.Error(t, err)
	assert.Contains(t, err.Error(), "local service sharing is disabled")

	_, err = epConsumer.ListenPacket(t.Context(), M.Socksaddr{Addr: consumerSelfIP, Port: uint16(openUDPPort)})
	require.Error(t, err)
	assert.Contains(t, err.Error(), "local service sharing is disabled")
}

func TestProfileMeshNodeNameMatchesUpstreamGoodName(t *testing.T) {
	samples := []string{
		"",
		"-",
		"a",
		"9",
		"-abc",
		"abc-",
		"a-b",
		"a--b",
		"MacBook",
		"Sia的 MacBook Pro",
		"Sia 's iPhone 17",
		"my_host",
		"vps.example.com",
		"node-01",
		strings.Repeat("a", 63),
		strings.Repeat("a", 64),
		strings.Repeat("a", 62) + "-",
		"a\x00b",
		"café",
	}
	for _, sample := range samples {
		assert.Equal(t, mesh.GoodName(sample), profile.IsValidMeshNodeName(sample), "mismatch for %q", sample)
		normalized := profile.NormalizeMeshNodeName(sample, "machine")
		assert.True(t, mesh.GoodName(normalized), "normalized %q -> %q must satisfy upstream mesh.GoodName", sample, normalized)
	}
}

func TestMeshControlStructuredErrorContract(t *testing.T) {
	type apiErr struct {
		Code       string `json:"code"`
		Message    string `json:"message"`
		Suggestion string `json:"suggestion"`
	}
	decodeErr := func(t *testing.T, raw []byte) apiErr {
		t.Helper()
		var out apiErr
		require.NoError(t, json.Unmarshal(raw, &out), "raw=%s", string(raw))
		return out
	}

	t.Run("mesh_not_configured returns 503 when endpoint is absent", func(t *testing.T) {
		h := tsubasa.MeshControlHandler(nil)
		req := httptest.NewRequest(http.MethodPost, "/tsubasax/mesh/create", strings.NewReader(`{"name":"node-a"}`))
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		assert.Equal(t, http.StatusServiceUnavailable, rec.Code)
		e := decodeErr(t, rec.Body.Bytes())
		assert.Equal(t, "mesh_not_configured", e.Code)
		assert.NotEmpty(t, e.Message)
	})

	inst := startPureMeshCoreInstance(t, t.TempDir(), false)

	t.Run("not_joined and network_not_found return 404", func(t *testing.T) {
		for _, ep := range []struct {
			path string
			body map[string]any
		}{
			{path: "/tsubasax/mesh/invite", body: map[string]any{}},
			{path: "/tsubasax/mesh/share", body: map[string]any{"targets": []string{"nas:8096"}}},
			{path: "/tsubasax/mesh/change", body: map[string]any{"who": "node-a", "name": "node-b"}},
			{path: "/tsubasax/mesh/revoke", body: map[string]any{"who": "node-a"}},
		} {
			code, raw := meshControlRequest(t, inst, http.MethodPost, ep.path, ep.body)
			assert.Equal(t, http.StatusNotFound, code, "%s: %s", ep.path, string(raw))
			assert.Equal(t, "not_joined", decodeErr(t, raw).Code)
		}

		code, raw := meshControlRequest(t, inst, http.MethodPost, "/tsubasax/mesh/leave", map[string]any{"id": "primary"})
		assert.Equal(t, http.StatusNotFound, code, string(raw))
		assert.Equal(t, "network_not_found", decodeErr(t, raw).Code)
	})

	t.Run("invalid_node_name returns 400 with suggestion on create, join, and InvokeControlRoute", func(t *testing.T) {
		code, raw := meshControlRequest(t, inst, http.MethodPost, "/tsubasax/mesh/create", map[string]any{
			"name": "Sia的 MacBook Pro",
		})
		assert.Equal(t, http.StatusBadRequest, code, string(raw))
		e := decodeErr(t, raw)
		assert.Equal(t, "invalid_node_name", e.Code)
		assert.Equal(t, "sia-macbook-pro", e.Suggestion)

		_, invokeErr := inst.InvokeControlRoute(http.MethodPost, "/tsubasax/mesh/create", []byte(`{"name":"Sia 's iPhone 17"}`))
		require.Error(t, invokeErr)
		assert.Contains(t, invokeErr.Error(), "status 400")
		assert.Contains(t, invokeErr.Error(), `"code":"invalid_node_name"`)
		assert.Contains(t, invokeErr.Error(), `"suggestion":"sia-s-iphone-17"`)

		code, raw = meshControlRequest(t, inst, http.MethodPost, "/tsubasax/mesh/join", map[string]any{
			"line": "tsubasa-join:dummy",
			"name": "Bad Name!",
		})
		assert.Equal(t, http.StatusBadRequest, code, string(raw))
		e = decodeErr(t, raw)
		assert.Equal(t, "invalid_node_name", e.Code)
		assert.Equal(t, "bad-name", e.Suggestion)
	})

	t.Run("invalid_join_line returns 400 and redacts secret", func(t *testing.T) {
		const secret = "MY_PRIVATE_JOIN_SECRET_123"
		code, raw := meshControlRequest(t, inst, http.MethodPost, "/tsubasax/mesh/join", map[string]any{
			"line": "tsubasa-join:" + secret,
			"name": "valid-name",
		})
		assert.Equal(t, http.StatusBadRequest, code, string(raw))
		assert.NotContains(t, string(raw), secret)
		assert.Equal(t, "invalid_join_line", decodeErr(t, raw).Code)
	})

	// Create primary network to test change/rename/owner_key/already_joined errors.
	code, rawCreate := meshControlRequest(t, inst, http.MethodPost, "/tsubasax/mesh/create", map[string]any{
		"name": "node-alpha",
		"can":  "own,relay",
	})
	require.Equal(t, http.StatusOK, code, string(rawCreate))
	var created struct {
		OwnerKey string `json:"owner_key"`
	}
	require.NoError(t, json.Unmarshal(rawCreate, &created))

	t.Run("already_joined returns 409", func(t *testing.T) {
		code, raw := meshControlRequest(t, inst, http.MethodPost, "/tsubasax/mesh/create", map[string]any{
			"name": "node-beta",
		})
		assert.Equal(t, http.StatusConflict, code, string(raw))
		assert.Equal(t, "already_joined", decodeErr(t, raw).Code)
	})

	t.Run("handleMeshChange validates node name with suggestion and maps owner_key_required", func(t *testing.T) {
		code, raw := meshControlRequest(t, inst, http.MethodPost, "/tsubasax/mesh/change", map[string]any{
			"who":  "node-alpha",
			"name": "Invalid Name",
		})
		assert.Equal(t, http.StatusBadRequest, code, string(raw))
		e := decodeErr(t, raw)
		assert.Equal(t, "invalid_node_name", e.Code)
		assert.Equal(t, "invalid-name", e.Suggestion)

		code, raw = meshControlRequest(t, inst, http.MethodPost, "/tsubasax/mesh/change", map[string]any{
			"who":       "node-alpha",
			"can":       "own",
			"owner_key": "tsubasa-owner:invalid-short-key",
		})
		assert.Equal(t, http.StatusBadRequest, code, string(raw))
		assert.NotContains(t, string(raw), "invalid-short-key")
		assert.Equal(t, "owner_key_required", decodeErr(t, raw).Code)
	})

	t.Run("handleMeshChange returns 409 name_conflict when renaming to existing peer name", func(t *testing.T) {
		instB := startPureMeshCoreInstance(t, t.TempDir(), false)
		portA := reserveFreeLoopbackUDPPort(t)
		code, raw := meshControlRequest(t, inst, http.MethodPost, "/tsubasax/mesh/change", map[string]any{
			"who":       "node-alpha",
			"owner_key": created.OwnerKey,
			"at":        []string{fmt.Sprintf("127.0.0.1:%d", portA)},
		})
		require.Equal(t, http.StatusOK, code, string(raw))

		code, rawInv := meshControlRequest(t, inst, http.MethodPost, "/tsubasax/mesh/invite", map[string]any{
			"owner_key": created.OwnerKey,
			"can":       "own,relay",
		})
		require.Equal(t, http.StatusOK, code, string(rawInv))
		var inv struct {
			Line string `json:"line"`
		}
		require.NoError(t, json.Unmarshal(rawInv, &inv))

		code, rawJoin := meshControlRequest(t, instB, http.MethodPost, "/tsubasax/mesh/join", map[string]any{
			"line": inv.Line,
			"name": "node-beta",
		})
		require.Equal(t, http.StatusOK, code, string(rawJoin))

		require.Eventually(t, func() bool {
			_, nodes := meshStatusNodes(t, inst)
			_, hasBeta := nodes["node-beta"]
			return hasBeta
		}, 15*time.Second, 100*time.Millisecond)

		code, rawConflict := meshControlRequest(t, inst, http.MethodPost, "/tsubasax/mesh/change", map[string]any{
			"who":       "node-beta",
			"name":      "node-alpha",
			"owner_key": created.OwnerKey,
		})
		assert.Equal(t, http.StatusConflict, code, string(rawConflict))
		assert.Equal(t, "name_conflict", decodeErr(t, rawConflict).Code)
	})

	t.Run("invalid_request returns 400 for missing required fields", func(t *testing.T) {
		code, raw := meshControlRequest(t, inst, http.MethodPost, "/tsubasax/mesh/change", map[string]any{
			"name": "node-gamma",
		})
		assert.Equal(t, http.StatusBadRequest, code, string(raw))
		assert.Equal(t, "invalid_request", decodeErr(t, raw).Code)
	})

	t.Run("io_error returns 500 on leave storage failure and on create/join storage failure without echoing secrets", func(t *testing.T) {
		stateDir := filepath.Join(t.TempDir(), "mesh-state")
		require.NoError(t, os.MkdirAll(stateDir, 0o700))
		ioInst := startPureMeshCoreInstance(t, stateDir, false)

		code, raw := meshControlRequest(t, ioInst, http.MethodPost, "/tsubasax/mesh/create", map[string]any{
			"name": "io-node",
		})
		require.Equal(t, http.StatusOK, code, string(raw))

		// Replace stateDir with a regular file so os.OpenRoot(stateDir) deterministically returns ENOTDIR (*os.PathError).
		require.NoError(t, os.RemoveAll(stateDir))
		require.NoError(t, os.WriteFile(stateDir, []byte("not-a-directory"), 0o600))

		code, rawLeave := meshControlRequest(t, ioInst, http.MethodPost, "/tsubasax/mesh/leave", map[string]any{
			"id": "primary",
		})
		assert.Equal(t, http.StatusInternalServerError, code, string(rawLeave))
		assert.Equal(t, "io_error", decodeErr(t, rawLeave).Code)

		// Subsequent create against the blocked stateDir path must also map to 500 io_error.
		code, rawCreate := meshControlRequest(t, ioInst, http.MethodPost, "/tsubasax/mesh/create", map[string]any{
			"name": "io-node-2",
		})
		assert.Equal(t, http.StatusInternalServerError, code, string(rawCreate))
		assert.Equal(t, "io_error", decodeErr(t, rawCreate).Code)

		// Subsequent join against the blocked stateDir path must map to 500 io_error and never echo credentials.
		const secret = "TOP_SECRET_JOIN_CREDENTIAL_999"
		code, rawJoin := meshControlRequest(t, ioInst, http.MethodPost, "/tsubasax/mesh/join", map[string]any{
			"line": "tsubasa-join:" + secret,
			"name": "io-node-3",
		})
		assert.Equal(t, http.StatusInternalServerError, code, string(rawJoin))
		assert.NotContains(t, string(rawJoin), secret)
		assert.Equal(t, "io_error", decodeErr(t, rawJoin).Code)
	})
}
