package tsubasa

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/AFK-in-RL/tsubasa/link"
	"github.com/AFK-in-RL/tsubasa/relay"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/outbound"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing/common/json/badoption"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/engine"
	tsubasaxgroup "github.com/shiyang1026/TsubasaX/core/internal/group"
)

type telemetryStubOutbound struct {
	obType string
	tag    string
}

func (s *telemetryStubOutbound) Type() string           { return s.obType }
func (s *telemetryStubOutbound) Tag() string            { return s.tag }
func (s *telemetryStubOutbound) Network() []string      { return []string{"tcp", "udp"} }
func (s *telemetryStubOutbound) Dependencies() []string { return nil }
func (s *telemetryStubOutbound) DialContext(context.Context, string, M.Socksaddr) (net.Conn, error) {
	return nil, nil
}
func (s *telemetryStubOutbound) ListenPacket(context.Context, M.Socksaddr) (net.PacketConn, error) {
	return nil, nil
}

type telemetryStubFallback struct {
	obType        string
	tag           string
	all           []string
	selected      adapter.Outbound
	fallbackCount uint64
}

func (f *telemetryStubFallback) Type() string           { return f.obType }
func (f *telemetryStubFallback) Tag() string            { return f.tag }
func (f *telemetryStubFallback) Network() []string      { return []string{"tcp", "udp"} }
func (f *telemetryStubFallback) Dependencies() []string { return nil }
func (f *telemetryStubFallback) DialContext(context.Context, string, M.Socksaddr) (net.Conn, error) {
	return nil, nil
}
func (f *telemetryStubFallback) ListenPacket(context.Context, M.Socksaddr) (net.PacketConn, error) {
	return nil, nil
}
func (f *telemetryStubFallback) All() []string                     { return f.all }
func (f *telemetryStubFallback) Selected(string) adapter.Outbound  { return f.selected }
func (f *telemetryStubFallback) AttachConnection(io.Closer) func() { return func() {} }
func (f *telemetryStubFallback) FallbackCount() uint64             { return f.fallbackCount }

type telemetryStubManager struct {
	adapter.OutboundManager
	list []adapter.Outbound
	byID map[string]adapter.Outbound
}

func (m *telemetryStubManager) Outbounds() []adapter.Outbound { return m.list }
func (m *telemetryStubManager) Outbound(tag string) (adapter.Outbound, bool) {
	ob, ok := m.byID[tag]
	return ob, ok
}

func newTestTsubasaOutbound(tag, transport string) *Outbound {
	return &Outbound{
		Adapter: outbound.NewAdapter(Type, tag, []string{"tcp", "udp"}, nil),
		cfg: resolvedConfig{
			servers:   []string{"198.51.100.1:15300"},
			transport: transport,
		},
	}
}

func TestTelemetryHandlerAutoFallbackAndStandaloneAnyTLS(t *testing.T) {
	autoPrimary := newTestTsubasaOutbound("edge-auto::tsubasa", TransportUDP)
	autoAnyTLS := &telemetryStubOutbound{obType: C.TypeAnyTLS, tag: "edge-auto::anytls"}
	autoFallback := &telemetryStubFallback{
		obType:   tsubasaxgroup.TypeFallback,
		tag:      "edge-auto",
		all:      []string{"edge-auto::tsubasa", "edge-auto::anytls"},
		selected: autoPrimary,
	}
	standaloneAnyTLS := &telemetryStubOutbound{obType: C.TypeAnyTLS, tag: "edge-tcp"}
	plainUDP := newTestTsubasaOutbound("edge-udp", TransportUDP)

	mgr := &telemetryStubManager{
		list: []adapter.Outbound{autoPrimary, autoAnyTLS, autoFallback, standaloneAnyTLS, plainUDP},
		byID: map[string]adapter.Outbound{
			autoPrimary.Tag():      autoPrimary,
			autoAnyTLS.Tag():       autoAnyTLS,
			autoFallback.Tag():     autoFallback,
			standaloneAnyTLS.Tag(): standaloneAnyTLS,
			plainUDP.Tag():         plainUDP,
		},
	}

	handler := TelemetryHandler(mgr)

	// 1. Primary selected: edge-auto reports logical tag with transport="auto", standalone anytls reports transport="tcp".
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, TelemetryPath, nil))
	require.Equal(t, http.StatusOK, rec.Code)

	var allResp TelemetryResponse
	require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &allResp))
	require.Len(t, allResp.Outbounds, 3)

	byTag := make(map[string]OutboundTelemetry, len(allResp.Outbounds))
	for _, item := range allResp.Outbounds {
		byTag[item.Tag] = item
	}
	assert.NotContains(t, byTag, "edge-auto::tsubasa")
	assert.NotContains(t, byTag, "edge-auto::anytls")

	assert.Equal(t, TransportAuto, byTag["edge-auto"].Transport)
	assert.True(t, byTag["edge-auto"].Quiesced)
	assert.False(t, byTag["edge-auto"].FallbackActive)
	assert.Equal(t, uint64(0), byTag["edge-auto"].FallbackCount)

	assert.Equal(t, C.TypeAnyTLS, byTag["edge-tcp"].ChannelMode)
	assert.Equal(t, C.TypeAnyTLS, byTag["edge-tcp"].ActiveTransport)
	assert.Equal(t, TransportTCP, byTag["edge-tcp"].Transport)
	assert.False(t, byTag["edge-tcp"].Quiesced)
	assert.True(t, byTag["edge-tcp"].Secured)

	assert.Equal(t, TransportUDP, byTag["edge-udp"].Transport)

	// 2. Fallback switched to edge-auto::anytls: ?tag=edge-auto reports active_transport="anytls" with real fallback count and http3 downgrade count.
	autoFallback.selected = autoAnyTLS
	autoFallback.fallbackCount = 3
	autoPrimary.http3DowngradeCount.Store(7)

	recFallback := httptest.NewRecorder()
	handler.ServeHTTP(recFallback, httptest.NewRequest(http.MethodGet, TelemetryPath+"?tag=edge-auto", nil))
	require.Equal(t, http.StatusOK, recFallback.Code)

	var fbResp TelemetryResponse
	require.NoError(t, json.Unmarshal(recFallback.Body.Bytes(), &fbResp))
	require.Len(t, fbResp.Outbounds, 1)
	assert.Equal(t, "edge-auto", fbResp.Outbounds[0].Tag)
	assert.Equal(t, C.TypeAnyTLS, fbResp.Outbounds[0].ChannelMode)
	assert.Equal(t, C.TypeAnyTLS, fbResp.Outbounds[0].ActiveTransport)
	assert.Equal(t, TransportAuto, fbResp.Outbounds[0].Transport)
	assert.False(t, fbResp.Outbounds[0].Quiesced)
	assert.True(t, fbResp.Outbounds[0].Secured)
	assert.True(t, fbResp.Outbounds[0].FallbackActive)
	assert.Equal(t, uint64(3), fbResp.Outbounds[0].FallbackCount)
	assert.Equal(t, uint64(7), fbResp.Outbounds[0].HTTP3DowngradeCount)

	// 2b. Recovering back to primary preserves historical fallback_count while clearing fallback_active.
	autoFallback.selected = autoPrimary
	recRecovered := httptest.NewRecorder()
	handler.ServeHTTP(recRecovered, httptest.NewRequest(http.MethodGet, TelemetryPath+"?tag=edge-auto", nil))
	require.Equal(t, http.StatusOK, recRecovered.Code)
	var recResp TelemetryResponse
	require.NoError(t, json.Unmarshal(recRecovered.Body.Bytes(), &recResp))
	require.Len(t, recResp.Outbounds, 1)
	assert.False(t, recResp.Outbounds[0].FallbackActive)
	assert.Equal(t, uint64(3), recResp.Outbounds[0].FallbackCount)
	assert.Equal(t, uint64(7), recResp.Outbounds[0].HTTP3DowngradeCount)

	// 3. Query standalone AnyTLS by logical tag and reject unknown tag with 404.
	recTCP := httptest.NewRecorder()
	handler.ServeHTTP(recTCP, httptest.NewRequest(http.MethodGet, TelemetryPath+"?tag=edge-tcp", nil))
	require.Equal(t, http.StatusOK, recTCP.Code)
	var tcpResp TelemetryResponse
	require.NoError(t, json.Unmarshal(recTCP.Body.Bytes(), &tcpResp))
	require.Len(t, tcpResp.Outbounds, 1)
	assert.Equal(t, "edge-tcp", tcpResp.Outbounds[0].Tag)

	recMissing := httptest.NewRecorder()
	handler.ServeHTTP(recMissing, httptest.NewRequest(http.MethodGet, TelemetryPath+"?tag=does-not-exist", nil))
	assert.Equal(t, http.StatusNotFound, recMissing.Code)
}

func TestReportIntervalDefaultsOverridesAndScorecardTelemetry(t *testing.T) {
	pskHex := strings.Repeat("cd", 32)

	t.Run("desktop defaults report_interval to 2m and low-memory defaults to off", func(t *testing.T) {
		lowMemoryTestOverride.Store(-1)
		defer lowMemoryTestOverride.Store(0)

		rcDesktop, _, err := resolveOptions(Options{
			Server: "198.51.100.10:15300",
			PSK:    pskHex,
		})
		require.NoError(t, err)
		assert.Equal(t, 2*time.Minute, rcDesktop.reportInterval)

		zero := badoption.Duration(0)
		rcDisabled, _, err := resolveOptions(Options{
			Server:         "198.51.100.10:15300",
			PSK:            pskHex,
			ReportInterval: &zero,
		})
		require.NoError(t, err)
		assert.Zero(t, rcDisabled.reportInterval)

		lowMemoryTestOverride.Store(1)
		rcLowMem, _, err := resolveOptions(Options{
			Server: "198.51.100.10:15300",
			PSK:    pskHex,
		})
		require.NoError(t, err)
		assert.Zero(t, rcLowMem.reportInterval)

		explicit := badoption.Duration(30 * time.Second)
		rcExplicit, _, err := resolveOptions(Options{
			Server:         "198.51.100.10:15300",
			PSK:            pskHex,
			ReportInterval: &explicit,
		})
		require.NoError(t, err)
		assert.Equal(t, 30*time.Second, rcExplicit.reportInterval)

		neg := badoption.Duration(-time.Second)
		_, _, err = resolveOptions(Options{
			Server:         "198.51.100.10:15300",
			PSK:            pskHex,
			ReportInterval: &neg,
		})
		require.Error(t, err)
	})

	t.Run("recordScorecard populates telemetry fields and Prometheus metrics escape labels", func(t *testing.T) {
		lowMemoryTestOverride.Store(-1)
		defer lowMemoryTestOverride.Store(0)

		rawOb, err := NewOutbound(context.Background(), nil, nil, `Tokyo "Edge"\1`, Options{
			Server: "198.51.100.10:15300",
			PSK:    pskHex,
		})
		require.NoError(t, err)
		ob := rawOb.(*Outbound)

		ob.recordScorecard("score 92/100 rtt 24ms loss 0.1%")
		snap := ob.Telemetry()
		assert.Equal(t, "score 92/100 rtt 24ms loss 0.1%", snap.Scorecard)
		require.NotEmpty(t, snap.ScorecardUpdatedAt)
		_, parseErr := time.Parse(time.RFC3339, snap.ScorecardUpdatedAt)
		require.NoError(t, parseErr)

		// Verify WritePrometheusMetrics emits valid 0.0.4 text with properly escaped label values.
		var buf bytes.Buffer
		WritePrometheusMetrics(&buf, engine.ControlDeps{
			Outbounds: &telemetryStubManager{
				list: []adapter.Outbound{ob},
				byID: map[string]adapter.Outbound{ob.Tag(): ob},
			},
		})
		metricsText := buf.String()
		assert.Contains(t, metricsText, `# TYPE tsubasax_tsubasa_rtt_seconds gauge`)
		assert.Contains(t, metricsText, `tsubasax_tsubasa_rtt_seconds{tag="Tokyo \"Edge\"\\1"}`)
		assert.Contains(t, metricsText, `tsubasax_tsubasa_loss_ratio{tag="Tokyo \"Edge\"\\1"}`)
		assert.Contains(t, metricsText, `tsubasax_tsubasa_btlbw_bps{tag="Tokyo \"Edge\"\\1"}`)
		assert.Contains(t, metricsText, `tsubasax_tsubasa_fec_recovered_total{tag="Tokyo \"Edge\"\\1"}`)
		assert.Contains(t, metricsText, `tsubasax_tsubasa_fallback_total{tag="Tokyo \"Edge\"\\1"}`)
	})

	t.Run("Prewarm fails cleanly when closed or unreachable without leaking state", func(t *testing.T) {
		lowMemoryTestOverride.Store(-1)
		defer lowMemoryTestOverride.Store(0)

		rawOb, err := NewOutbound(context.Background(), nil, nil, "Unreachable", Options{
			Server: "127.0.0.1:1",
			PSK:    pskHex,
		})
		require.NoError(t, err)
		ob := rawOb.(*Outbound)

		ctx, cancel := context.WithTimeout(context.Background(), 150*time.Millisecond)
		defer cancel()
		err = ob.Prewarm(ctx)
		require.Error(t, err)

		require.NoError(t, ob.Close())
		err = ob.Prewarm(context.Background())
		require.Error(t, err)
	})
}

func TestTelemetryLookCutSites(t *testing.T) {
	prevCut := sharedRelaySites.Cut()
	t.Cleanup(func() {
		sharedRelaySites.Know(relay.SitesKnown{Cut: prevCut})
	})

	now := time.Now().UTC()
	sharedRelaySites.Know(relay.SitesKnown{
		Cut: map[string]time.Time{
			"www.zeta.example":    now.Add(-5 * time.Minute),
			"www.alpha.example":   now.Add(-1 * time.Minute),
			"www.expired.example": now.Add(-25 * time.Hour),
		},
	})

	plainOb := newTestTsubasaOutbound("edge-plain", TransportUDP)
	plainSnap := plainOb.Telemetry()
	assert.Nil(t, plainSnap.LookCutSites)
	plainJSON, err := json.Marshal(plainSnap)
	require.NoError(t, err)
	assert.NotContains(t, string(plainJSON), "look_cut_sites")

	lookOb := newTestTsubasaOutbound("edge-look::tsubasa", TransportUDP)
	lookOb.cfg.look = "quic"
	lookSnap := lookOb.Telemetry()
	assert.Equal(t, []string{"www.alpha.example", "www.zeta.example"}, lookSnap.LookCutSites)

	anytlsOb := &telemetryStubOutbound{obType: C.TypeAnyTLS, tag: "edge-look::anytls"}
	fbGroup := &telemetryStubFallback{
		obType:   tsubasaxgroup.TypeFallback,
		tag:      "edge-look",
		all:      []string{"edge-look::tsubasa", "edge-look::anytls"},
		selected: anytlsOb,
	}
	mgr := &telemetryStubManager{
		list: []adapter.Outbound{lookOb, anytlsOb, fbGroup},
		byID: map[string]adapter.Outbound{
			lookOb.Tag():   lookOb,
			anytlsOb.Tag(): anytlsOb,
			fbGroup.Tag():  fbGroup,
		},
	}

	rec := httptest.NewRecorder()
	TelemetryHandler(mgr).ServeHTTP(rec, httptest.NewRequest(http.MethodGet, TelemetryPath+"?tag=edge-look", nil))
	require.Equal(t, http.StatusOK, rec.Code)

	var resp TelemetryResponse
	require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &resp))
	require.Len(t, resp.Outbounds, 1)
	assert.True(t, resp.Outbounds[0].FallbackActive)
	assert.Equal(t, []string{"www.alpha.example", "www.zeta.example"}, resp.Outbounds[0].LookCutSites)
}

func TestAggregateActivePathLossIncludesDownlinkLossIn(t *testing.T) {
	t.Run("weights uplink Loss by Sent and downlink LossIn by Recv while skipping inactive/dead/unknown paths", func(t *testing.T) {
		paths := []link.PathStat{
			{ID: 0, Active: true, Dead: false, Known: true, Loss: 0.0, Sent: 100, InKnown: true, LossIn: 0.10, Recv: 300},
			{ID: 1, Active: true, Dead: false, Known: true, Loss: 0.04, Sent: 300, InKnown: true, LossIn: 0.20, Recv: 100},
			// Must be ignored: dead, inactive, or unknown.
			{ID: 2, Active: true, Dead: true, Known: true, Loss: 0.90, Sent: 500, InKnown: true, LossIn: 0.90, Recv: 500},
			{ID: 3, Active: false, Dead: false, Known: true, Loss: 0.80, Sent: 500, InKnown: true, LossIn: 0.80, Recv: 500},
			{ID: 4, Active: true, Dead: false, Known: false, Loss: 0.70, Sent: 500, InKnown: false, LossIn: 0.70, Recv: 500},
		}

		lossOut, outOK, lossIn, inOK := aggregateActivePathLoss(paths)
		assert.True(t, outOK)
		assert.True(t, inOK)
		assert.InDelta(t, 0.03, lossOut, 1e-9)
		assert.InDelta(t, 0.125, lossIn, 1e-9)
	})

	t.Run("downlink-only loss surfaces when uplink loss is zero and omits loss_in_rate when zero", func(t *testing.T) {
		paths := []link.PathStat{
			{ID: 0, Active: true, Dead: false, Known: true, Loss: 0.0, Sent: 100, InKnown: true, LossIn: 0.129, Recv: 200},
		}
		lossOut, outOK, lossIn, inOK := aggregateActivePathLoss(paths)
		assert.True(t, outOK)
		assert.True(t, inOK)
		assert.InDelta(t, 0.0, lossOut, 1e-9)
		assert.InDelta(t, 0.129, lossIn, 1e-9)

		tel := OutboundTelemetry{Tag: "edge-1", LossRate: max(lossOut, lossIn), LossInRate: lossIn}
		raw, err := json.Marshal(tel)
		require.NoError(t, err)
		assert.Contains(t, string(raw), `"loss_rate":0.129`)
		assert.Contains(t, string(raw), `"loss_in_rate":0.129`)

		telZero := OutboundTelemetry{Tag: "edge-2", LossRate: 0, LossInRate: 0}
		rawZero, err := json.Marshal(telZero)
		require.NoError(t, err)
		assert.NotContains(t, string(rawZero), `"loss_in_rate"`)
	})
}
