package tsubasa

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/outbound"
	C "github.com/sagernet/sing-box/constant"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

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
