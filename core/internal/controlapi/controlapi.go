package controlapi

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"path"
	"slices"
	"strings"
	"sync"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/common/urltest"
	sgroup "github.com/sagernet/sing-box/protocol/group"
	N "github.com/sagernet/sing/common/network"

	tsubasaxgroup "github.com/shiyang1026/TsubasaX/core/internal/group"
)

const (
	ExtensionPrefix  = "/tsubasax/"
	bearerTokenBytes = 32
	groupsRoutePath  = "/tsubasax/groups"
)

type RouteDeps struct {
	Outbounds adapter.OutboundManager
	Endpoints adapter.EndpointManager
}

type RouteProvider func(outbounds adapter.OutboundManager) map[string]http.Handler

type RouteProviderWithDeps func(deps RouteDeps) map[string]http.Handler

type Runtime struct {
	mu        sync.RWMutex
	addr      string
	secret    string
	transport string
	handler   http.Handler
}

func NewRuntime() *Runtime {
	return &Runtime{}
}

func (r *Runtime) SetAddr(addr string) {
	if r == nil {
		return
	}
	r.mu.Lock()
	r.addr = addr
	r.mu.Unlock()
}

func (r *Runtime) Addr() string {
	if r == nil {
		return ""
	}
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.addr
}

func (r *Runtime) SetSecret(secret string) {
	if r == nil {
		return
	}
	r.mu.Lock()
	r.secret = secret
	r.mu.Unlock()
}

func (r *Runtime) Secret() string {
	if r == nil {
		return ""
	}
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.secret
}

func (r *Runtime) SetTransport(transport string) {
	if r == nil {
		return
	}
	r.mu.Lock()
	r.transport = transport
	r.mu.Unlock()
}

func (r *Runtime) Transport() string {
	if r == nil {
		return ""
	}
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.transport
}

func (r *Runtime) SetHandler(handler http.Handler) {
	if r == nil {
		return
	}
	r.mu.Lock()
	r.handler = handler
	r.mu.Unlock()
}

func (r *Runtime) Handler() http.Handler {
	if r == nil {
		return nil
	}
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.handler
}

func GenerateBearerToken() (string, error) {
	raw := make([]byte, bearerTokenBytes)
	if _, err := rand.Read(raw); err != nil {
		return "", fmt.Errorf("generate control api bearer token: %w", err)
	}
	return hex.EncodeToString(raw), nil
}

type (
	routeProvidersContextKey         struct{}
	routeProvidersWithDepsContextKey struct{}
	runtimeContextKey                struct{}
)

func WithRouteProviders(ctx context.Context, providers []RouteProvider) context.Context {
	if len(providers) == 0 {
		return ctx
	}
	copied := append([]RouteProvider(nil), providers...)
	return context.WithValue(ctx, routeProvidersContextKey{}, copied)
}

func RouteProvidersFromContext(ctx context.Context) []RouteProvider {
	if ctx == nil {
		return nil
	}
	providers, _ := ctx.Value(routeProvidersContextKey{}).([]RouteProvider)
	return providers
}

func WithRouteProvidersWithDeps(ctx context.Context, providers []RouteProviderWithDeps) context.Context {
	if len(providers) == 0 {
		return ctx
	}
	copied := append([]RouteProviderWithDeps(nil), providers...)
	return context.WithValue(ctx, routeProvidersWithDepsContextKey{}, copied)
}

func RouteProvidersWithDepsFromContext(ctx context.Context) []RouteProviderWithDeps {
	if ctx == nil {
		return nil
	}
	providers, _ := ctx.Value(routeProvidersWithDepsContextKey{}).([]RouteProviderWithDeps)
	return providers
}

func WithRuntime(ctx context.Context, rt *Runtime) context.Context {
	if rt == nil {
		return ctx
	}
	return context.WithValue(ctx, runtimeContextKey{}, rt)
}

func RuntimeFromContext(ctx context.Context) *Runtime {
	if ctx == nil {
		return nil
	}
	rt, _ := ctx.Value(runtimeContextKey{}).(*Runtime)
	return rt
}

func BuildExtensionMux(outbounds adapter.OutboundManager, providers []RouteProvider) (*http.ServeMux, error) {
	return BuildExtensionMuxWithDeps(RouteDeps{Outbounds: outbounds}, providers, nil)
}

func BuildExtensionMuxWithDeps(
	deps RouteDeps,
	providers []RouteProvider,
	depProviders []RouteProviderWithDeps,
) (*http.ServeMux, error) {
	mux := http.NewServeMux()
	registered := make(map[string]struct{})

	registerRoutes := func(routes map[string]http.Handler) error {
		for pattern, handler := range routes {
			if !strings.HasPrefix(pattern, ExtensionPrefix) {
				return fmt.Errorf("%w: %q", ErrExtensionPrefix, pattern)
			}
			if handler == nil {
				return fmt.Errorf("control api extension route %q handler must not be nil", pattern)
			}
			if _, exists := registered[pattern]; exists {
				return fmt.Errorf("duplicate control api extension route %q", pattern)
			}
			registered[pattern] = struct{}{}
			mux.Handle(pattern, handler)
		}
		return nil
	}

	for _, provider := range providers {
		if provider == nil {
			continue
		}
		if err := registerRoutes(provider(deps.Outbounds)); err != nil {
			return nil, err
		}
	}
	for _, provider := range depProviders {
		if provider == nil {
			continue
		}
		if err := registerRoutes(provider(deps)); err != nil {
			return nil, err
		}
	}
	return mux, nil
}

type GroupInfo struct {
	Tag         string            `json:"tag"`
	Type        string            `json:"type"`
	DisplayType string            `json:"display_type"`
	Now         string            `json:"now"`
	All         []string          `json:"all"`
	UDP         bool              `json:"udp"`
	Strategy    string            `json:"strategy,omitempty"`
	DelayMS     uint16            `json:"delay_ms,omitempty"`
	Delays      map[string]uint16 `json:"delays,omitempty"`
}

func CoreGroupsProvider(history *urltest.HistoryStorage) RouteProvider {
	return func(outbounds adapter.OutboundManager) map[string]http.Handler {
		return map[string]http.Handler{
			groupsRoutePath:         GroupsHandler(outbounds, history),
			selectorSwitchRoutePath: SelectorSwitchHandler(outbounds),
		}
	}
}

func IsInternalNodeFallbackGroup(ob adapter.Outbound) bool {
	if ob == nil || ob.Type() != tsubasaxgroup.TypeFallback {
		return false
	}
	var all []string
	switch typed := ob.(type) {
	case adapter.OutboundGroup:
		all = typed.All()
	case tsubasaxgroup.Inspector:
		all = typed.All()
	default:
		return false
	}
	return isInternalNodeFallbackGroup(ob.Type(), ob.Tag(), all)
}

func isInternalNodeFallbackGroup(obType, tag string, all []string) bool {
	return obType == tsubasaxgroup.TypeFallback &&
		len(all) == 2 &&
		all[0] == tag+"::tsubasa" &&
		all[1] == tag+"::anytls"
}

func BuildGroupInfo(ob adapter.Outbound, outbounds adapter.OutboundManager, history *urltest.HistoryStorage) (GroupInfo, bool) {
	var (
		all      []string
		now      string
		strategy string
	)
	switch typed := ob.(type) {
	case adapter.OutboundGroup:
		all = typed.All()
		if selected := typed.Selected(N.NetworkTCP); selected != nil {
			now = selected.Tag()
		}
	case tsubasaxgroup.Inspector:
		all = typed.All()
		now = typed.Now(N.NetworkTCP)
		strategy = typed.Strategy()
	default:
		return GroupInfo{}, false
	}

	if isInternalNodeFallbackGroup(ob.Type(), ob.Tag(), all) {
		return GroupInfo{}, false
	}

	info := GroupInfo{
		Tag:         ob.Tag(),
		Type:        ob.Type(),
		DisplayType: tsubasaxgroup.DisplayName(ob.Type()),
		Now:         now,
		All:         all,
		UDP:         slices.Contains(ob.Network(), N.NetworkUDP),
		Strategy:    strategy,
	}
	if history != nil {
		if h := history.LoadURLTestHistory(sgroup.RealTag(ob, N.NetworkTCP)); h != nil {
			info.DelayMS = h.Delay
		}
		delays := make(map[string]uint16)
		for _, memberTag := range info.All {
			if outbounds == nil {
				continue
			}
			member, loaded := outbounds.Outbound(memberTag)
			if !loaded {
				continue
			}
			if mh := history.LoadURLTestHistory(sgroup.RealTag(member, N.NetworkTCP)); mh != nil {
				delays[memberTag] = mh.Delay
			}
		}
		if len(delays) > 0 {
			info.Delays = delays
		}
	}
	return info, true
}

func GroupsHandler(outbounds adapter.OutboundManager, history *urltest.HistoryStorage) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			w.Header().Set("Allow", http.MethodGet)
			w.Header().Set("Content-Type", "application/json; charset=utf-8")
			w.WriteHeader(http.StatusMethodNotAllowed)
			_ = json.NewEncoder(w).Encode(map[string]string{"message": "method not allowed"})
			return
		}

		items := make([]GroupInfo, 0)
		if outbounds != nil {
			for _, ob := range outbounds.Outbounds() {
				if info, ok := BuildGroupInfo(ob, outbounds, history); ok {
					items = append(items, info)
				}
			}
		}

		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_ = json.NewEncoder(w).Encode(map[string]any{"groups": items})
	})
}

func isWebSocketStreamRequest(r *http.Request) bool {
	if r.Method != http.MethodGet {
		return false
	}
	if !strings.EqualFold(strings.TrimSpace(r.Header.Get("Upgrade")), "websocket") {
		return false
	}
	if !headerContainsToken(r.Header, "Connection", "upgrade") {
		return false
	}
	if slices.Contains(strings.Split(r.URL.Path, "/"), "..") {
		return false
	}
	switch path.Clean(r.URL.Path) {
	case "/traffic", "/logs", "/connections":
		return true
	default:
		return false
	}
}

func headerContainsToken(hdr http.Header, key, token string) bool {
	for _, raw := range hdr.Values(key) {
		for part := range strings.SplitSeq(raw, ",") {
			if strings.EqualFold(strings.TrimSpace(part), token) {
				return true
			}
		}
	}
	return false
}

func AuthMiddleware(secret string) func(http.Handler) http.Handler {
	secretBytes := []byte(secret)
	return func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if len(secretBytes) == 0 {
				next.ServeHTTP(w, r)
				return
			}

			// Allow ?token= strictly on GET WebSocket upgrades for Clash streaming endpoints.
			if isWebSocketStreamRequest(r) {
				if token := r.URL.Query().Get("token"); token != "" {
					if constantTimeEquals(token, secretBytes) {
						next.ServeHTTP(w, r)
						return
					}
					writeUnauthorized(w)
					return
				}
			}

			bearer, token, found := strings.Cut(r.Header.Get("Authorization"), " ")
			if bearer != "Bearer" || !found || !constantTimeEquals(token, secretBytes) {
				writeUnauthorized(w)
				return
			}
			next.ServeHTTP(w, r)
		})
	}
}

func constantTimeEquals(candidate string, expected []byte) bool {
	return subtle.ConstantTimeCompare([]byte(candidate), expected) == 1
}

func writeUnauthorized(w http.ResponseWriter) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(http.StatusUnauthorized)
	_ = json.NewEncoder(w).Encode(map[string]string{"message": "Unauthorized"})
}

var ErrExtensionPrefix = errors.New("control api extension route must start with /tsubasax/")
