package controlapi

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"sync"

	"github.com/sagernet/sing-box/adapter"
)

const ExtensionPrefix = "/oro/"

type RouteProvider func(outbounds adapter.OutboundManager) map[string]http.Handler

type Runtime struct {
	mu      sync.RWMutex
	addr    string
	handler http.Handler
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

type (
	routeProvidersContextKey struct{}
	runtimeContextKey        struct{}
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
	mux := http.NewServeMux()
	registered := make(map[string]struct{})

	for _, provider := range providers {
		if provider == nil {
			continue
		}
		routes := provider(outbounds)
		for pattern, handler := range routes {
			if !strings.HasPrefix(pattern, ExtensionPrefix) {
				return nil, fmt.Errorf("control api extension route %q must start with %q", pattern, ExtensionPrefix)
			}
			if handler == nil {
				return nil, fmt.Errorf("control api extension route %q handler must not be nil", pattern)
			}
			if _, exists := registered[pattern]; exists {
				return nil, fmt.Errorf("duplicate control api extension route %q", pattern)
			}
			registered[pattern] = struct{}{}
			mux.Handle(pattern, handler)
		}
	}
	return mux, nil
}

func AuthMiddleware(secret string) func(http.Handler) http.Handler {
	secretBytes := []byte(secret)
	return func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if len(secretBytes) == 0 {
				next.ServeHTTP(w, r)
				return
			}

			// Allow WebSocket ?token= only on non-/oro/ Clash streaming endpoints when query token is supplied;
			// native clients using Authorization: Bearer on WebSocket upgrades fall through to header auth.
			if !strings.HasPrefix(r.URL.Path, ExtensionPrefix) && strings.EqualFold(r.Header.Get("Upgrade"), "websocket") {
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

var ErrExtensionPrefix = errors.New("control api extension route must start with /oro/")
