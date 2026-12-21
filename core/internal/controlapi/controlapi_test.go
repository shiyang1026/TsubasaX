package controlapi_test

import (
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/sagernet/sing-box/adapter"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/allrealai/oro-proxy/core/internal/controlapi"
)

func TestBuildExtensionMuxValidatesRoutes(t *testing.T) {
	okHandler := http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok"))
	})

	t.Run("registers valid /oro/ route", func(t *testing.T) {
		mux, err := controlapi.BuildExtensionMux(nil, []controlapi.RouteProvider{
			func(adapter.OutboundManager) map[string]http.Handler {
				return map[string]http.Handler{"/oro/test/ping": okHandler}
			},
		})
		require.NoError(t, err)

		rec := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodGet, "/oro/test/ping", nil)
		mux.ServeHTTP(rec, req)
		assert.Equal(t, http.StatusOK, rec.Code)
		assert.Equal(t, "ok", rec.Body.String())
	})

	t.Run("rejects route outside /oro/ prefix", func(t *testing.T) {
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
				return map[string]http.Handler{"/oro/test/nil": nil}
			},
		})
		require.Error(t, err)
	})

	t.Run("rejects duplicate route registration", func(t *testing.T) {
		provider := func(adapter.OutboundManager) map[string]http.Handler {
			return map[string]http.Handler{"/oro/test/dup": okHandler}
		}
		_, err := controlapi.BuildExtensionMux(nil, []controlapi.RouteProvider{provider, provider})
		require.Error(t, err)
	})
}

func TestAuthMiddleware(t *testing.T) {
	handler := controlapi.AuthMiddleware("super-secret-token")(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
	}))

	cases := []struct {
		name   string
		target string
		header map[string]string
		want   int
	}{
		{
			name:   "missing authorization rejected",
			target: "/oro/tsubasa/telemetry",
			want:   http.StatusUnauthorized,
		},
		{
			name:   "wrong bearer token rejected",
			target: "/oro/tsubasa/telemetry",
			header: map[string]string{"Authorization": "Bearer wrong-token"},
			want:   http.StatusUnauthorized,
		},
		{
			name:   "non-bearer scheme rejected",
			target: "/oro/tsubasa/telemetry",
			header: map[string]string{"Authorization": "Basic super-secret-token"},
			want:   http.StatusUnauthorized,
		},
		{
			name:   "valid bearer token accepted",
			target: "/oro/tsubasa/telemetry",
			header: map[string]string{"Authorization": "Bearer super-secret-token"},
			want:   http.StatusOK,
		},
		{
			name:   "websocket valid query token accepted",
			target: "/traffic?token=super-secret-token",
			header: map[string]string{"Upgrade": "websocket"},
			want:   http.StatusOK,
		},
		{
			name:   "websocket bearer header accepted without query token",
			target: "/traffic",
			header: map[string]string{
				"Upgrade":       "websocket",
				"Authorization": "Bearer super-secret-token",
			},
			want: http.StatusOK,
		},
		{
			name:   "websocket query token rejected on /oro extension path",
			target: "/oro/tsubasa/telemetry?token=super-secret-token",
			header: map[string]string{"Upgrade": "websocket"},
			want:   http.StatusUnauthorized,
		},
		{
			name:   "websocket invalid query token rejected",
			target: "/traffic?token=wrong",
			header: map[string]string{"Upgrade": "websocket"},
			want:   http.StatusUnauthorized,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			rec := httptest.NewRecorder()
			req := httptest.NewRequest(http.MethodGet, tc.target, nil)
			for k, v := range tc.header {
				req.Header.Set(k, v)
			}
			handler.ServeHTTP(rec, req)
			assert.Equal(t, tc.want, rec.Code)
		})
	}
}
