//go:build with_clash_api

package controlapi

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/common/urltest"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/log"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	tsubasaxgroup "github.com/shiyang1026/TsubasaX/core/internal/group"
)

type delayStubOutbound struct {
	obType    string
	tag       string
	dialDelay time.Duration
	dialCount atomic.Int32
}

func (s *delayStubOutbound) Type() string           { return s.obType }
func (s *delayStubOutbound) Tag() string            { return s.tag }
func (s *delayStubOutbound) Network() []string      { return []string{N.NetworkTCP, N.NetworkUDP} }
func (s *delayStubOutbound) Dependencies() []string { return nil }
func (s *delayStubOutbound) DialContext(ctx context.Context, network string, dst M.Socksaddr) (net.Conn, error) {
	s.dialCount.Add(1)
	if s.dialDelay > 0 {
		select {
		case <-time.After(s.dialDelay):
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	var dialer net.Dialer
	return dialer.DialContext(ctx, network, dst.String())
}
func (s *delayStubOutbound) ListenPacket(context.Context, M.Socksaddr) (net.PacketConn, error) {
	return nil, net.ErrClosed
}

type delayStubSelectorGroup struct {
	obType   string
	tag      string
	all      []string
	selected adapter.Outbound
	byTag    map[string]adapter.Outbound
}

func (g *delayStubSelectorGroup) Type() string           { return g.obType }
func (g *delayStubSelectorGroup) Tag() string            { return g.tag }
func (g *delayStubSelectorGroup) Network() []string      { return []string{N.NetworkTCP, N.NetworkUDP} }
func (g *delayStubSelectorGroup) Dependencies() []string { return nil }
func (g *delayStubSelectorGroup) DialContext(context.Context, string, M.Socksaddr) (net.Conn, error) {
	return nil, net.ErrClosed
}
func (g *delayStubSelectorGroup) ListenPacket(context.Context, M.Socksaddr) (net.PacketConn, error) {
	return nil, net.ErrClosed
}
func (g *delayStubSelectorGroup) All() []string                     { return g.all }
func (g *delayStubSelectorGroup) Selected(string) adapter.Outbound  { return g.selected }
func (g *delayStubSelectorGroup) AttachConnection(io.Closer) func() { return func() {} }
func (g *delayStubSelectorGroup) SelectOutbound(tag string) bool {
	ob, ok := g.byTag[tag]
	if !ok {
		return false
	}
	g.selected = ob
	return true
}
func (g *delayStubSelectorGroup) SwitchOutbound(context.Context, string, bool) (tsubasaxgroup.SwitchResult, error) {
	return tsubasaxgroup.SwitchResult{}, nil
}

var _ adapter.OutboundGroup = (*delayStubSelectorGroup)(nil)

type delayStubOutboundManager struct {
	list []adapter.Outbound
	byID map[string]adapter.Outbound
}

func (m *delayStubOutboundManager) Start(adapter.StartStage, *adapter.Scope) error { return nil }
func (m *delayStubOutboundManager) Outbounds() []adapter.Outbound                  { return m.list }
func (m *delayStubOutboundManager) Outbound(tag string) (adapter.Outbound, bool) {
	ob, ok := m.byID[tag]
	return ob, ok
}
func (m *delayStubOutboundManager) Default() adapter.Outbound {
	if len(m.list) == 0 {
		return nil
	}
	return m.list[0]
}
func (m *delayStubOutboundManager) Create(context.Context, adapter.Router, log.ContextLogger, string, string, any) error {
	return nil
}

func TestGatewayDelayEndpointsPreventUpstreamFallthroughAndUseUnifiedDelay(t *testing.T) {
	var hits atomic.Int32
	probeSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		assert.Equal(t, http.MethodHead, r.Method)
		hits.Add(1)
		w.WriteHeader(http.StatusNoContent)
	}))
	defer probeSrv.Close()

	slashNode := &delayStubOutbound{obType: "tsubasa", tag: "US/LA-01", dialDelay: 180 * time.Millisecond}
	percentNode := &delayStubOutbound{obType: "tsubasa", tag: "JP 50%", dialDelay: 180 * time.Millisecond}
	directNode := &delayStubOutbound{obType: C.TypeDirect, tag: "direct"}
	members := map[string]adapter.Outbound{
		slashNode.tag:   slashNode,
		percentNode.tag: percentNode,
		directNode.tag:  directNode,
	}
	selectorGroup := &delayStubSelectorGroup{
		obType:   C.TypeSelector,
		tag:      "Region/US",
		all:      []string{slashNode.tag, percentNode.tag, directNode.tag},
		selected: slashNode,
		byTag:    members,
	}
	allByID := map[string]adapter.Outbound{
		slashNode.tag:     slashNode,
		percentNode.tag:   percentNode,
		directNode.tag:    directNode,
		selectorGroup.tag: selectorGroup,
	}
	mgr := &delayStubOutboundManager{
		list: []adapter.Outbound{selectorGroup, slashNode, percentNode, directNode},
		byID: allByID,
	}
	history := urltest.NewHistoryStorage()
	gw := &GatewayServer{
		outbounds: mgr,
		history:   history,
		extMux:    http.NewServeMux(),
	}

	upstreamSentinel := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Errorf("request %s %s must not fall through to upstream clashapi", r.Method, r.URL.EscapedPath())
		w.WriteHeader(http.StatusTeapot)
	})
	handler := gw.buildHandler(upstreamSentinel, nil)

	t.Run("GET /proxies/:name/delay decodes %2F and %25 once and strips dial handshake", func(t *testing.T) {
		for _, tc := range []struct {
			encodedPath string
			node        *delayStubOutbound
		}{
			{encodedPath: "/proxies/US%2FLA-01/delay", node: slashNode},
			{encodedPath: "/proxies/JP%2050%25/delay", node: percentNode},
		} {
			req := httptest.NewRequest(http.MethodGet, tc.encodedPath+"?timeout=3000&url="+url.QueryEscape(probeSrv.URL), nil)
			rec := httptest.NewRecorder()
			handler.ServeHTTP(rec, req)

			require.Equal(t, http.StatusOK, rec.Code, rec.Body.String())
			var resp struct {
				Delay uint16 `json:"delay"`
			}
			require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &resp))
			assert.GreaterOrEqual(t, resp.Delay, uint16(1))
			assert.Less(t, resp.Delay, uint16(120), "UnifiedURLTest must strip 180ms dial handshake for %s", tc.node.tag)
			assert.Equal(t, int32(1), tc.node.dialCount.Load(), "must reuse single keep-alive connection for %s", tc.node.tag)
			require.NotNil(t, history.LoadURLTestHistory(tc.node.tag))
			assert.Equal(t, resp.Delay, history.LoadURLTestHistory(tc.node.tag).Delay)
		}
	})

	t.Run("GET /group/:name/delay intercepts selector group with %2F and preserves http:// probe URL", func(t *testing.T) {
		slashNode.dialCount.Store(0)
		percentNode.dialCount.Store(0)
		hitsBefore := hits.Load()

		req := httptest.NewRequest(http.MethodGet, "/group/Region%2FUS/delay?timeout=3000&url="+url.QueryEscape(probeSrv.URL), nil)
		rec := httptest.NewRecorder()
		handler.ServeHTTP(rec, req)

		require.Equal(t, http.StatusOK, rec.Code, rec.Body.String())
		var delays map[string]uint16
		require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &delays))
		assert.Contains(t, delays, slashNode.tag)
		assert.Contains(t, delays, percentNode.tag)
		assert.NotContains(t, delays, directNode.tag)
		assert.Less(t, delays[slashNode.tag], uint16(120))
		assert.Less(t, delays[percentNode.tag], uint16(120))
		assert.Equal(t, int32(1), slashNode.dialCount.Load())
		assert.Equal(t, int32(1), percentNode.dialCount.Load())
		assert.GreaterOrEqual(t, hits.Load()-hitsBefore, int32(4), "both nodes must issue warmup + measurement HEAD to http:// URL")
	})

	t.Run("PUT /proxies/:name decodes %2F selector group name without falling through", func(t *testing.T) {
		req := httptest.NewRequest(http.MethodPut, "/proxies/Region%2FUS", strings.NewReader(`{"name":"JP 50%"}`))
		rec := httptest.NewRecorder()
		handler.ServeHTTP(rec, req)
		require.Equal(t, http.StatusNoContent, rec.Code, rec.Body.String())
		assert.Equal(t, percentNode, selectorGroup.Selected(N.NetworkTCP))
	})
}
