package controlapi_test

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/common/trafficcontrol"
	C "github.com/sagernet/sing-box/constant"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/sagernet/sing/service"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/internal/controlapi"
	tsubasaxgroup "github.com/shiyang1026/TsubasaX/core/internal/group"
)

func TestBuildExtensionMuxValidatesRoutes(t *testing.T) {
	okHandler := http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok"))
	})

	t.Run("registers valid /tsubasax/ route", func(t *testing.T) {
		mux, err := controlapi.BuildExtensionMux(nil, []controlapi.RouteProvider{
			func(adapter.OutboundManager) map[string]http.Handler {
				return map[string]http.Handler{"/tsubasax/test/ping": okHandler}
			},
		})
		require.NoError(t, err)

		rec := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodGet, "/tsubasax/test/ping", nil)
		mux.ServeHTTP(rec, req)
		assert.Equal(t, http.StatusOK, rec.Code)
		assert.Equal(t, "ok", rec.Body.String())
	})

	t.Run("rejects route outside /tsubasax/ prefix", func(t *testing.T) {
		_, err := controlapi.BuildExtensionMux(nil, []controlapi.RouteProvider{
			func(adapter.OutboundManager) map[string]http.Handler {
				return map[string]http.Handler{"/proxies": okHandler}
			},
		})
		require.Error(t, err)
	})

	t.Run("rejects nil handler", func(t *testing.T) {
		_, err := controlapi.BuildExtensionMux(nil, []controlapi.RouteProvider{
			func(adapter.OutboundManager) map[string]http.Handler {
				return map[string]http.Handler{"/tsubasax/test/nil": nil}
			},
		})
		require.Error(t, err)
	})

	t.Run("rejects duplicate route registration", func(t *testing.T) {
		provider := func(adapter.OutboundManager) map[string]http.Handler {
			return map[string]http.Handler{"/tsubasax/test/dup": okHandler}
		}
		_, err := controlapi.BuildExtensionMux(nil, []controlapi.RouteProvider{provider, provider})
		require.Error(t, err)
	})

	t.Run("registers RouteProviderWithDeps and rejects duplicate across legacy and deps", func(t *testing.T) {
		depProvider := func(controlapi.RouteDeps) map[string]http.Handler {
			return map[string]http.Handler{"/tsubasax/mesh/": okHandler}
		}
		mux, err := controlapi.BuildExtensionMuxWithDeps(controlapi.RouteDeps{}, nil, []controlapi.RouteProviderWithDeps{depProvider})
		require.NoError(t, err)

		rec := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodGet, "/tsubasax/mesh/status", nil)
		mux.ServeHTTP(rec, req)
		assert.Equal(t, http.StatusOK, rec.Code)

		legacyDup := func(adapter.OutboundManager) map[string]http.Handler {
			return map[string]http.Handler{"/tsubasax/mesh/": okHandler}
		}
		_, err = controlapi.BuildExtensionMuxWithDeps(controlapi.RouteDeps{}, []controlapi.RouteProvider{legacyDup}, []controlapi.RouteProviderWithDeps{depProvider})
		require.Error(t, err)
	})
}

func TestAuthMiddleware(t *testing.T) {
	handler := controlapi.AuthMiddleware("super-secret-token")(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
	}))

	cases := []struct {
		name   string
		method string
		target string
		header map[string]string
		want   int
	}{
		{
			name:   "missing authorization rejected",
			target: "/tsubasax/tsubasa/telemetry",
			want:   http.StatusUnauthorized,
		},
		{
			name:   "wrong bearer token rejected",
			target: "/tsubasax/tsubasa/telemetry",
			header: map[string]string{"Authorization": "Bearer wrong-token"},
			want:   http.StatusUnauthorized,
		},
		{
			name:   "non-bearer scheme rejected",
			target: "/tsubasax/tsubasa/telemetry",
			header: map[string]string{"Authorization": "Basic super-secret-token"},
			want:   http.StatusUnauthorized,
		},
		{
			name:   "valid bearer token accepted",
			target: "/tsubasax/tsubasa/telemetry",
			header: map[string]string{"Authorization": "Bearer super-secret-token"},
			want:   http.StatusOK,
		},
		{
			name:   "websocket valid query token accepted on stream path",
			target: "/traffic?token=super-secret-token",
			header: map[string]string{"Upgrade": "WebSocket", "Connection": "keep-alive, Upgrade"},
			want:   http.StatusOK,
		},
		{
			name:   "websocket query token rejected without Connection upgrade",
			target: "/traffic?token=super-secret-token",
			header: map[string]string{"Upgrade": "websocket"},
			want:   http.StatusUnauthorized,
		},
		{
			name:   "forged websocket header rejected on REST write endpoint",
			method: http.MethodPatch,
			target: "/configs?token=super-secret-token",
			header: map[string]string{"Upgrade": "websocket", "Connection": "Upgrade"},
			want:   http.StatusUnauthorized,
		},
		{
			name:   "forged websocket header rejected on DELETE connections",
			method: http.MethodDelete,
			target: "/connections?token=super-secret-token",
			header: map[string]string{"Upgrade": "websocket", "Connection": "Upgrade"},
			want:   http.StatusUnauthorized,
		},
		{
			name:   "websocket bearer header accepted without query token",
			target: "/traffic",
			header: map[string]string{
				"Upgrade":       "websocket",
				"Connection":    "Upgrade",
				"Authorization": "Bearer super-secret-token",
			},
			want: http.StatusOK,
		},
		{
			name:   "websocket query token rejected on /tsubasax extension path",
			target: "/tsubasax/tsubasa/telemetry?token=super-secret-token",
			header: map[string]string{"Upgrade": "websocket", "Connection": "Upgrade"},
			want:   http.StatusUnauthorized,
		},
		{
			name:   "websocket invalid query token rejected",
			target: "/traffic?token=wrong",
			header: map[string]string{"Upgrade": "websocket", "Connection": "Upgrade"},
			want:   http.StatusUnauthorized,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			method := tc.method
			if method == "" {
				method = http.MethodGet
			}
			rec := httptest.NewRecorder()
			req := httptest.NewRequest(method, tc.target, nil)
			for k, v := range tc.header {
				req.Header.Set(k, v)
			}
			handler.ServeHTTP(rec, req)
			assert.Equal(t, tc.want, rec.Code)
		})
	}
}

func TestParseControllerAddrSecurityBoundaries(t *testing.T) {
	valid := []struct {
		raw      string
		wantKind controlapi.TransportKind
	}{
		{raw: "", wantKind: controlapi.TransportNone},
		{raw: "127.0.0.1:9090", wantKind: controlapi.TransportTCP},
		{raw: "127.0.0.1:0", wantKind: controlapi.TransportTCP},
		{raw: "[::1]:9090", wantKind: controlapi.TransportTCP},
		{raw: "localhost:9090", wantKind: controlapi.TransportTCP},
		{raw: "unix:///tmp/tsubasax-core.sock", wantKind: controlapi.TransportUnix},
		{raw: "/tmp/tsubasax-core.sock", wantKind: controlapi.TransportUnix},
		{raw: `\\.\pipe\tsubasax-core-control`, wantKind: controlapi.TransportNamedPipe},
		{raw: `npipe://\\.\pipe\tsubasax-core-control`, wantKind: controlapi.TransportNamedPipe},
	}
	for _, tc := range valid {
		kind, _, err := controlapi.ParseControllerAddr(tc.raw)
		require.NoError(t, err, "raw=%q", tc.raw)
		assert.Equal(t, tc.wantKind, kind, "raw=%q", tc.raw)
	}

	rejected := []string{
		"0.0.0.0:9090",
		"[::]:9090",
		":9090",
		"192.168.1.10:9090",
		"example.com:9090",
		"unix://",
		`\\.\pipe\`,
		"npipe://invalid",
	}
	for _, raw := range rejected {
		_, _, err := controlapi.ParseControllerAddr(raw)
		require.Error(t, err, "must reject non-loopback or malformed address %q", raw)
	}
}

func TestGenerateBearerTokenIsRandomAndSufficientEntropy(t *testing.T) {
	t1, err := controlapi.GenerateBearerToken()
	require.NoError(t, err)
	t2, err := controlapi.GenerateBearerToken()
	require.NoError(t, err)
	assert.Len(t, t1, 64)
	assert.Len(t, t2, 64)
	assert.NotEqual(t, t1, t2)
}

type stubOutbound struct {
	obType string
	tag    string
}

func (s *stubOutbound) Type() string           { return s.obType }
func (s *stubOutbound) Tag() string            { return s.tag }
func (s *stubOutbound) Network() []string      { return []string{"tcp", "udp"} }
func (s *stubOutbound) Dependencies() []string { return nil }
func (s *stubOutbound) DialContext(context.Context, string, M.Socksaddr) (net.Conn, error) {
	return nil, nil
}
func (s *stubOutbound) ListenPacket(context.Context, M.Socksaddr) (net.PacketConn, error) {
	return nil, nil
}

type stubGroupOutbound struct {
	obType   string
	tag      string
	all      []string
	selected adapter.Outbound
}

func (g *stubGroupOutbound) Type() string           { return g.obType }
func (g *stubGroupOutbound) Tag() string            { return g.tag }
func (g *stubGroupOutbound) Network() []string      { return []string{"tcp", "udp"} }
func (g *stubGroupOutbound) Dependencies() []string { return nil }
func (g *stubGroupOutbound) DialContext(context.Context, string, M.Socksaddr) (net.Conn, error) {
	return nil, nil
}
func (g *stubGroupOutbound) ListenPacket(context.Context, M.Socksaddr) (net.PacketConn, error) {
	return nil, nil
}
func (g *stubGroupOutbound) All() []string                     { return g.all }
func (g *stubGroupOutbound) Selected(string) adapter.Outbound  { return g.selected }
func (g *stubGroupOutbound) AttachConnection(io.Closer) func() { return func() {} }

type stubOutboundManager struct {
	adapter.OutboundManager
	list []adapter.Outbound
	byID map[string]adapter.Outbound
}

func (m *stubOutboundManager) Outbounds() []adapter.Outbound { return m.list }
func (m *stubOutboundManager) Outbound(tag string) (adapter.Outbound, bool) {
	ob, ok := m.byID[tag]
	return ob, ok
}

func TestGroupsHandlerFiltersInternalNodeFallbackWrapper(t *testing.T) {
	primary := &stubOutbound{obType: "tsubasa", tag: "edge-auto::tsubasa"}
	fallback := &stubOutbound{obType: "anytls", tag: "edge-auto::anytls"}
	internalWrapper := &stubGroupOutbound{
		obType:   "fallback",
		tag:      "edge-auto",
		all:      []string{"edge-auto::tsubasa", "edge-auto::anytls"},
		selected: fallback,
	}
	userFallback := &stubGroupOutbound{
		obType:   "fallback",
		tag:      "故障转移",
		all:      []string{"edge-auto", "hk-01"},
		selected: internalWrapper,
	}
	defaultSel := &stubGroupOutbound{
		obType:   "selector",
		tag:      "默认出口",
		all:      []string{"故障转移", "edge-auto"},
		selected: internalWrapper,
	}

	assert.True(t, controlapi.IsInternalNodeFallbackGroup(internalWrapper))
	assert.False(t, controlapi.IsInternalNodeFallbackGroup(userFallback))
	assert.False(t, controlapi.IsInternalNodeFallbackGroup(defaultSel))
	assert.False(t, controlapi.IsInternalNodeFallbackGroup(primary))

	mgr := &stubOutboundManager{
		list: []adapter.Outbound{primary, fallback, internalWrapper, userFallback, defaultSel},
		byID: map[string]adapter.Outbound{
			primary.Tag():         primary,
			fallback.Tag():        fallback,
			internalWrapper.Tag(): internalWrapper,
			userFallback.Tag():    userFallback,
			defaultSel.Tag():      defaultSel,
		},
	}

	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/tsubasax/groups", nil)
	controlapi.GroupsHandler(mgr, nil).ServeHTTP(rec, req)
	require.Equal(t, http.StatusOK, rec.Code)

	var resp struct {
		Groups []controlapi.GroupInfo `json:"groups"`
	}
	require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &resp))
	require.Len(t, resp.Groups, 2)
	assert.Equal(t, "故障转移", resp.Groups[0].Tag)
	assert.Equal(t, "edge-auto", resp.Groups[0].Now)
	assert.Equal(t, "默认出口", resp.Groups[1].Tag)
	assert.Equal(t, "edge-auto", resp.Groups[1].Now)
}

type stubMBBSelector struct {
	stubGroupOutbound
	switchFn func(ctx context.Context, tag string, prewarm, force bool) (tsubasaxgroup.SwitchResult, error)
}

func (s *stubMBBSelector) SelectOutbound(tag string) bool {
	res, err := s.SelectOutboundWithPrewarm(context.Background(), tag, false, true)
	return err == nil && res.Switched
}

func (s *stubMBBSelector) SelectOutboundWithPrewarm(ctx context.Context, tag string, prewarm, force bool) (tsubasaxgroup.SwitchResult, error) {
	return s.switchFn(ctx, tag, prewarm, force)
}

func (s *stubMBBSelector) RaceStartup(context.Context) (string, error) { return "", nil }

func TestSelectorSwitchHandlerContracts(t *testing.T) {
	sel := &stubMBBSelector{
		switchFn: func(_ context.Context, tag string, prewarm, force bool) (tsubasaxgroup.SwitchResult, error) {
			if tag == "missing" {
				return tsubasaxgroup.SwitchResult{}, errors.New("outbound not found")
			}
			if tag == "dead" && prewarm && !force {
				return tsubasaxgroup.SwitchResult{
					Group:    "默认出口",
					Previous: "a",
					Target:   "dead",
					Switched: false,
					Reason:   "handshake timeout",
				}, nil
			}
			return tsubasaxgroup.SwitchResult{
				Group:     "默认出口",
				Previous:  "a",
				Target:    tag,
				Switched:  true,
				Prewarmed: prewarm && !force,
				Forced:    force,
			}, nil
		},
	}
	sel.obType = "selector"
	sel.tag = "默认出口"
	sel.all = []string{"a", "b"}
	mgr := &stubOutboundManager{
		list: []adapter.Outbound{sel},
		byID: map[string]adapter.Outbound{"默认出口": sel},
	}
	h := controlapi.SelectorSwitchHandler(mgr)

	// 1. Prewarm failure returns 200 with switched=false and reason.
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodPost, "/tsubasax/selector/switch", strings.NewReader(`{"group":"默认出口","target":"dead"}`))
	h.ServeHTTP(rec, req)
	require.Equal(t, http.StatusOK, rec.Code)
	var failRes tsubasaxgroup.SwitchResult
	require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &failRes))
	assert.False(t, failRes.Switched)
	assert.Equal(t, "a", failRes.Previous)
	assert.Equal(t, "handshake timeout", failRes.Reason)

	// 2. Force=true commits switch.
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodPost, "/tsubasax/selector/switch", strings.NewReader(`{"group":"默认出口","target":"dead","force":true}`))
	h.ServeHTTP(rec, req)
	require.Equal(t, http.StatusOK, rec.Code)
	var forceRes tsubasaxgroup.SwitchResult
	require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &forceRes))
	assert.True(t, forceRes.Switched)
	assert.True(t, forceRes.Forced)

	// 3. Unknown group returns 404; non-POST returns 405.
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodPost, "/tsubasax/selector/switch", strings.NewReader(`{"group":"nope","target":"b"}`))
	h.ServeHTTP(rec, req)
	assert.Equal(t, http.StatusNotFound, rec.Code)

	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "/tsubasax/selector/switch", nil)
	h.ServeHTTP(rec, req)
	assert.Equal(t, http.StatusMethodNotAllowed, rec.Code)
}

func TestPrometheusMetricsHandlerFormatAuthAndPluginInjection(t *testing.T) {
	pluginProvider := func(w io.Writer, _ controlapi.RouteDeps) {
		_, _ = fmt.Fprintln(w, "# HELP tsubasax_plugin_custom Custom plugin gauge.")
		_, _ = fmt.Fprintln(w, "# TYPE tsubasax_plugin_custom gauge")
		_, _ = fmt.Fprintln(w, "tsubasax_plugin_custom 42")
	}

	rawHandler := controlapi.MetricsHandler(context.Background(), controlapi.RouteDeps{}, []controlapi.MetricsProvider{pluginProvider})
	authed := controlapi.AuthMiddleware("metrics-secret")(rawHandler)

	// Unauthenticated request must be rejected.
	recUnauth := httptest.NewRecorder()
	authed.ServeHTTP(recUnauth, httptest.NewRequest(http.MethodGet, controlapi.MetricsRoutePath, nil))
	assert.Equal(t, http.StatusUnauthorized, recUnauth.Code)

	// Authenticated request returns Prometheus 0.0.4 text with core and plugin metrics.
	recOK := httptest.NewRecorder()
	reqOK := httptest.NewRequest(http.MethodGet, controlapi.MetricsRoutePath, nil)
	reqOK.Header.Set("Authorization", "Bearer metrics-secret")
	authed.ServeHTTP(recOK, reqOK)
	require.Equal(t, http.StatusOK, recOK.Code)
	assert.Equal(t, "text/plain; version=0.0.4; charset=utf-8", recOK.Header().Get("Content-Type"))

	body := recOK.Body.String()
	assert.Contains(t, body, "tsubasax_core_up 1")
	assert.Contains(t, body, "tsubasax_active_connections ")
	assert.Contains(t, body, `tsubasax_traffic_bytes_total{direction="up"} `)
	assert.Contains(t, body, `tsubasax_traffic_bytes_total{direction="down"} `)
	assert.Contains(t, body, "tsubasax_go_mem_alloc_bytes ")
	assert.Contains(t, body, `tsubasax_selector_switches_total{outcome="committed"} `)
	assert.Contains(t, body, "tsubasax_plugin_custom 42")

	assert.Equal(t, `a\"b\\c\nd`, controlapi.EscapePrometheusLabel("a\"b\\c\nd"))
}

func TestCountActiveConnectionsExcludesInternalDNS(t *testing.T) {
	tm := trafficcontrol.NewManager()
	ctx := service.ContextWithPtr(service.ContextWithDefaultRegistry(t.Context()), tm)

	newTracked := func(obType, tag string) net.Conn {
		c1, c2 := net.Pipe()
		t.Cleanup(func() {
			_ = c1.Close()
			_ = c2.Close()
		})
		ob := &stubOutbound{obType: obType, tag: tag}
		return tm.RoutedConnection(ctx, c1, adapter.InboundContext{
			OutboundChain: []adapter.Outbound{ob},
		}, nil, ob)
	}

	dnsConn := newTracked(C.TypeDNS, "dns-out")
	directConn := newTracked(C.TypeDirect, "direct")
	proxyConn := newTracked("tsubasa", "edge-1")
	defer func() {
		_ = dnsConn.Close()
		_ = directConn.Close()
		_ = proxyConn.Close()
	}()

	assert.Equal(t, 3, tm.ConnectionsLen())
	assert.Equal(t, 2, controlapi.CountActiveConnections(tm))
	assert.Equal(t, 0, controlapi.CountActiveConnections(nil))

	rec := httptest.NewRecorder()
	controlapi.MetricsHandler(ctx, controlapi.RouteDeps{}, nil).ServeHTTP(rec, httptest.NewRequest(http.MethodGet, controlapi.MetricsRoutePath, nil))
	require.Equal(t, http.StatusOK, rec.Code)
	assert.Contains(t, rec.Body.String(), "tsubasax_active_connections 2\n")
}
