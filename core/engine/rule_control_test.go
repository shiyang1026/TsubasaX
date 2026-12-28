package engine_test

import (
	"bytes"
	"context"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/miekg/dns"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing/common/buf"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/engine"
	"github.com/shiyang1026/TsubasaX/core/profile"
	"github.com/shiyang1026/TsubasaX/core/ruleset"
)

func buildRuleControlTestInstance(t *testing.T, dnsUDPAddr string) (*engine.Instance, string) {
	t.Helper()

	rsDir := t.TempDir()
	mgr, err := ruleset.NewManager(ruleset.Config{Dir: rsDir, Cadence: ruleset.CadenceManual})
	require.NoError(t, err)
	_, err = mgr.EnsureBaseline(context.Background())
	require.NoError(t, err)

	host, portStr, err := net.SplitHostPort(dnsUDPAddr)
	require.NoError(t, err)
	var port uint16
	for _, ch := range portStr {
		port = port*10 + uint16(ch-'0')
	}

	resp, err := profile.BuildAppProfile(profile.AppProfileRequest{
		Platform:     profile.AppPlatformWindows,
		InboundMode:  string(profile.InboundSystemProxy),
		OutboundMode: "rule",
		MixedPort:    0,
		Nodes:        nil,
		UserRules: []profile.AppUserRule{
			{Kind: "DOMAIN-SUFFIX", Pattern: "blocked.example", Reject: true},
			{Kind: "DOMAIN-KEYWORD", Pattern: "corp-direct", Outbound: profile.OutboundDirect},
			{Kind: "PROCESS-NAME", Pattern: "curl.exe", Outbound: profile.GroupDefault},
		},
		DNS: profile.AppDNSInput{
			DirectProtocol:  "udp",
			DirectServer:    host,
			DirectPort:      port,
			RemoteProtocol:  "doh",
			RemoteServer:    "1.1.1.1",
			BootstrapServer: host,
		},
		RulesetDir: rsDir,
		ControlAPI: &profile.AppControlAPIInput{
			Listen: "127.0.0.1:0",
			Secret: "test-secret",
		},
	})
	require.NoError(t, err)

	// Remove mixed-in so the test binds no fixed port.
	var doc map[string]any
	require.NoError(t, json.Unmarshal([]byte(resp.ConfigJSON), &doc))
	doc["inbounds"] = []any{}
	patched, err := json.Marshal(doc)
	require.NoError(t, err)

	inst, err := engine.New(context.Background(), engine.Options{
		ConfigJSON: patched,
		WorkingDir: t.TempDir(),
		TempDir:    t.TempDir(),
	})
	require.NoError(t, err)
	require.NoError(t, inst.Start())
	t.Cleanup(func() {
		_ = inst.Close()
	})
	return inst, "test-secret"
}

func startMockUDPDNSServer(t *testing.T) string {
	t.Helper()
	pc, err := net.ListenPacket("udp", "127.0.0.1:0")
	require.NoError(t, err)
	mux := dns.NewServeMux()
	mux.HandleFunc(".", func(w dns.ResponseWriter, r *dns.Msg) {
		m := new(dns.Msg)
		m.SetReply(r)
		for _, q := range r.Question {
			if q.Qtype == dns.TypeA {
				rr, rrErr := dns.NewRR(q.Name + " 60 IN A 223.5.5.5")
				if rrErr == nil {
					m.Answer = append(m.Answer, rr)
				}
			}
		}
		_ = w.WriteMsg(m)
	})
	srv := &dns.Server{PacketConn: pc, Handler: mux}
	go func() {
		_ = srv.ActivateAndServe()
	}()
	t.Cleanup(func() {
		_ = srv.Shutdown()
	})
	return pc.LocalAddr().String()
}

func TestTryRuleAndModeChanges(t *testing.T) {
	dnsAddr := startMockUDPDNSServer(t)
	inst, secret := buildRuleControlTestInstance(t, dnsAddr)
	handler := inst.ControlAPIHandler()
	require.NotNil(t, handler)

	doGet := func(target string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodGet, target, nil)
		req.Header.Set("Authorization", "Bearer "+secret)
		rec := httptest.NewRecorder()
		handler.ServeHTTP(rec, req)
		return rec
	}

	// Reject user rule
	rec := doGet("/tsubasax/rules/try?domain=ads.blocked.example")
	require.Equal(t, http.StatusOK, rec.Code)
	var res engine.RuleTryResult
	require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &res))
	assert.True(t, res.Matched)
	assert.Equal(t, "reject", res.Action)
	assert.Empty(t, res.Outbound)
	assert.Equal(t, "reject", res.DNSAction)

	// Built-in geosite-ai rule
	rec = doGet("/tsubasax/rules/try?domain=api.openai.com")
	require.Equal(t, http.StatusOK, rec.Code)
	require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &res))
	assert.True(t, res.Matched)
	assert.Equal(t, "route", res.Action)
	assert.Equal(t, profile.GroupAI, res.Outbound)
	assert.Equal(t, profile.DNSServerFakeIP, res.DNSServer)

	// Built-in geosite-cn rule
	rec = doGet("/tsubasax/rules/try?domain=www.baidu.com")
	require.Equal(t, http.StatusOK, rec.Code)
	require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &res))
	assert.True(t, res.Matched)
	assert.Equal(t, profile.GroupDirectCN, res.Outbound)
	assert.Equal(t, profile.DNSServerDirect, res.DNSServer)

	// Private IP rule
	rec = doGet("/tsubasax/rules/try?ip=192.168.1.10&port=80")
	require.Equal(t, http.StatusOK, rec.Code)
	require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &res))
	assert.True(t, res.Matched)
	assert.Equal(t, profile.OutboundDirect, res.Outbound)

	// Process rule
	rec = doGet("/tsubasax/rules/try?domain=unknown.invalid&process=curl.exe")
	require.Equal(t, http.StatusOK, rec.Code)
	require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &res))
	assert.True(t, res.Matched)
	assert.Equal(t, profile.GroupDefault, res.Outbound)

	// ReclaimMemory releases cached DNS dry-run rules in low-memory mode and TryRule lazily rebuilds them.
	inst.ReclaimMemory(engine.MemoryPressureWarning)
	recAfterReclaim := doGet("/tsubasax/rules/try?domain=ads.blocked.example")
	require.Equal(t, http.StatusOK, recAfterReclaim.Code)
	var resAfter engine.RuleTryResult
	require.NoError(t, json.Unmarshal(recAfterReclaim.Body.Bytes(), &resAfter))
	assert.Equal(t, "reject", resAfter.DNSAction)

	// Direct mode overrides routing
	require.NoError(t, inst.SetOutboundMode("Direct"))
	rec = doGet("/tsubasax/rules/try?domain=api.openai.com")
	require.Equal(t, http.StatusOK, rec.Code)
	require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &res))
	assert.Equal(t, "Direct", res.Mode)
	assert.Equal(t, profile.OutboundDirect, res.Outbound)
	assert.Equal(t, profile.DNSServerDirect, res.DNSServer)

	// Validation errors
	assert.Equal(t, http.StatusBadRequest, doGet("/tsubasax/rules/try").Code)
	assert.Equal(t, http.StatusBadRequest, doGet("/tsubasax/rules/try?ip=not-an-ip").Code)
	assert.Equal(t, http.StatusBadRequest, doGet("/tsubasax/rules/try?domain=a.com&port=99999").Code)
	assert.Equal(t, http.StatusBadRequest, doGet("/tsubasax/rules/try?domain=a.com&network=icmp").Code)
}

type capturePacketWriter struct {
	ch chan []byte
}

func (w *capturePacketWriter) WritePacket(buffer *buf.Buffer, _ M.Socksaddr) error {
	cp := append([]byte(nil), buffer.Bytes()...)
	buffer.Release()
	select {
	case w.ch <- cp:
	default:
	}
	return nil
}

func hijackDNSQuery(t *testing.T, router adapter.Router, domain string, qType uint16) *dns.Msg {
	t.Helper()
	msg := new(dns.Msg)
	msg.SetQuestion(domain, qType)
	raw, err := msg.Pack()
	require.NoError(t, err)

	writer := &capturePacketWriter{ch: make(chan []byte, 1)}
	var meta adapter.InboundContext
	meta.Inbound = "tun-in"
	meta.InboundType = "tun"
	meta.Network = "udp"
	router.HijackDNSPacket(context.Background(), raw, writer, meta)

	select {
	case respBytes := <-writer.ch:
		resp := new(dns.Msg)
		require.NoError(t, resp.Unpack(respBytes))
		return resp
	case <-time.After(5 * time.Second):
		t.Fatalf("timed out waiting for hijacked DNS response for %s", domain)
		return nil
	}
}

func TestDNSDecisionsRingObservationAndClear(t *testing.T) {
	dnsAddr := startMockUDPDNSServer(t)
	inst, secret := buildRuleControlTestInstance(t, dnsAddr)
	router := inst.Box().Router()

	// Query a CN domain -> routed to dns-direct (our mock UDP server)
	respCN := hijackDNSQuery(t, router, "www.baidu.com.", dns.TypeA)
	require.NotEmpty(t, respCN.Answer)

	// Query an AI domain -> routed to dns-fakeip
	respAI := hijackDNSQuery(t, router, "api.openai.com.", dns.TypeA)
	require.NotEmpty(t, respAI.Answer)

	handler := inst.ControlAPIHandler()
	req := httptest.NewRequest(http.MethodGet, "/tsubasax/dns/decisions", nil)
	req.Header.Set("Authorization", "Bearer "+secret)
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	require.Equal(t, http.StatusOK, rec.Code)

	var snap engine.DNSDecisionsSnapshot
	require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &snap))
	require.GreaterOrEqual(t, snap.Count, 2)
	if engine.IsLowMemory() {
		assert.Equal(t, 64, snap.Capacity)
		assert.True(t, snap.LowMemory)
	} else {
		assert.Equal(t, 256, snap.Capacity)
		assert.False(t, snap.LowMemory)
	}
	assert.Equal(t, "api.openai.com", snap.Decisions[0].Domain)
	assert.Equal(t, profile.DNSServerFakeIP, snap.Decisions[0].Server)
	assert.True(t, snap.Decisions[0].IsFakeIP)
	assert.Equal(t, profile.GroupAI, snap.Decisions[0].Outbound)
	assert.NotEmpty(t, snap.Decisions[0].Answers)

	assert.Equal(t, "www.baidu.com", snap.Decisions[1].Domain)
	assert.Equal(t, profile.DNSServerDirect, snap.Decisions[1].Server)
	assert.False(t, snap.Decisions[1].IsFakeIP)
	assert.Equal(t, profile.GroupDirectCN, snap.Decisions[1].Outbound)
	assert.Equal(t, []string{"223.5.5.5"}, snap.Decisions[1].Answers)

	// Substring filter
	reqFilter := httptest.NewRequest(http.MethodGet, "/tsubasax/dns/decisions?q=openai", nil)
	reqFilter.Header.Set("Authorization", "Bearer "+secret)
	recFilter := httptest.NewRecorder()
	handler.ServeHTTP(recFilter, reqFilter)
	require.Equal(t, http.StatusOK, recFilter.Code)
	var filtered engine.DNSDecisionsSnapshot
	require.NoError(t, json.Unmarshal(recFilter.Body.Bytes(), &filtered))
	require.Equal(t, 1, filtered.Count)
	assert.Equal(t, "api.openai.com", filtered.Decisions[0].Domain)

	// Memory pressure reclaim clears DNS decisions ring
	inst.ReclaimMemory(engine.MemoryPressureWarning)
	afterReclaim, err := inst.DNSDecisions(0, "")
	require.NoError(t, err)
	assert.Zero(t, afterReclaim.Count)

	// DELETE endpoint clears ring cleanly
	_ = hijackDNSQuery(t, router, "api.openai.com.", dns.TypeA)
	delReq := httptest.NewRequest(http.MethodDelete, "/tsubasax/dns/decisions", nil)
	delReq.Header.Set("Authorization", "Bearer "+secret)
	delRec := httptest.NewRecorder()
	handler.ServeHTTP(delRec, delReq)
	assert.Equal(t, http.StatusNoContent, delRec.Code)

	afterDel, err := inst.DNSDecisions(0, "")
	require.NoError(t, err)
	assert.Zero(t, afterDel.Count)
}

func TestCloseConnectionsByRuleEndpoint(t *testing.T) {
	dnsAddr := startMockUDPDNSServer(t)
	inst, secret := buildRuleControlTestInstance(t, dnsAddr)
	handler := inst.ControlAPIHandler()

	// Start a real local TCP echo target and route two connections through the live Router via direct outbound.
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(t, err)
	defer ln.Close()
	go func() {
		for {
			c, aErr := ln.Accept()
			if aErr != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				buf := make([]byte, 64)
				for {
					if _, rErr := conn.Read(buf); rErr != nil {
						return
					}
				}
			}(c)
		}
	}()

	// Use HTTP endpoint validation first.
	badReq := httptest.NewRequest(http.MethodPost, "/tsubasax/connections/close-by-rule", bytes.NewReader([]byte(`{}`)))
	badReq.Header.Set("Authorization", "Bearer "+secret)
	badRec := httptest.NewRecorder()
	handler.ServeHTTP(badRec, badReq)
	assert.Equal(t, http.StatusBadRequest, badRec.Code)

	badRegexReq := httptest.NewRequest(http.MethodPost, "/tsubasax/connections/close-by-rule", bytes.NewReader([]byte(`{"kind":"DOMAIN-REGEX","pattern":"[invalid"}`)))
	badRegexReq.Header.Set("Authorization", "Bearer "+secret)
	badRegexRec := httptest.NewRecorder()
	handler.ServeHTTP(badRegexRec, badRegexReq)
	assert.Equal(t, http.StatusBadRequest, badRegexRec.Code)

	getReq := httptest.NewRequest(http.MethodGet, "/tsubasax/connections/close-by-rule", nil)
	getReq.Header.Set("Authorization", "Bearer "+secret)
	getRec := httptest.NewRecorder()
	handler.ServeHTTP(getRec, getReq)
	assert.Equal(t, http.StatusMethodNotAllowed, getRec.Code)

	// Open two tracked connections through the live Router using net.Pipe.
	targetAddr := ln.Addr().(*net.TCPAddr)
	c1Client, c1Server := net.Pipe()
	defer c1Client.Close()
	c2Client, c2Server := net.Pipe()
	defer c2Client.Close()

	router := inst.Box().Router()
	var meta1 adapter.InboundContext
	meta1.Inbound = "test-in"
	meta1.InboundType = "mixed"
	meta1.Domain = "api.match.example"
	meta1.Destination = M.SocksaddrFromNetIP(targetAddr.AddrPort())
	meta1.ProcessInfo = &adapter.ConnectionOwner{ProcessPath: filepath.Join(os.TempDir(), "app-one.exe")}

	var meta2 adapter.InboundContext
	meta2.Inbound = "test-in"
	meta2.InboundType = "mixed"
	meta2.Domain = "keep.other.example"
	meta2.Destination = M.SocksaddrFromNetIP(targetAddr.AddrPort())
	meta2.ProcessInfo = &adapter.ConnectionOwner{ProcessPath: filepath.Join(os.TempDir(), "app-two.exe")}

	go router.RouteConnectionEx(context.Background(), c1Server, meta1, nil)
	go router.RouteConnectionEx(context.Background(), c2Server, meta2, nil)

	require.Eventually(t, func() bool {
		snap, sErr := inst.ConnectionsSnapshot(10)
		return sErr == nil && snap.TotalCount == 2
	}, 3*time.Second, 20*time.Millisecond)

	// Close only connections matching domain_suffix "match.example"
	closeBody := []byte(`{"kind":"DOMAIN-SUFFIX","pattern":"match.example"}`)
	postReq := httptest.NewRequest(http.MethodPost, "/tsubasax/connections/close-by-rule", bytes.NewReader(closeBody))
	postReq.Header.Set("Authorization", "Bearer "+secret)
	postRec := httptest.NewRecorder()
	handler.ServeHTTP(postRec, postReq)
	require.Equal(t, http.StatusOK, postRec.Code)

	var closeRes engine.CloseConnectionsResult
	require.NoError(t, json.Unmarshal(postRec.Body.Bytes(), &closeRes))
	assert.Equal(t, 1, closeRes.Closed)
	assert.Len(t, closeRes.ClosedIDs, 1)

	require.Eventually(t, func() bool {
		snap, sErr := inst.ConnectionsSnapshot(10)
		return sErr == nil && snap.TotalCount == 1 && snap.Connections[0].Host == "keep.other.example"
	}, 3*time.Second, 20*time.Millisecond)

	// Close remaining connection by process_name
	procRes, err := inst.CloseConnectionsByRule(context.Background(), engine.ConnectionRuleMatcher{
		ProcessName: []string{"app-two.exe"},
	})
	require.NoError(t, err)
	assert.Equal(t, 1, procRes.Closed)

	require.Eventually(t, func() bool {
		snap, sErr := inst.ConnectionsSnapshot(10)
		return sErr == nil && snap.TotalCount == 0
	}, 3*time.Second, 20*time.Millisecond)
}
