package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"time"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
	"github.com/shiyang1026/TsubasaX/server/internal/control/auth"
	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	"github.com/shiyang1026/TsubasaX/server/internal/control/service"
	"github.com/shiyang1026/TsubasaX/server/internal/control/web"
)

const (
	sessionCookieName = "tsubasax_control_session"
	maxJSONBodyBytes  = 1 << 20 // 1 MiB
	cspHeaderValue    = "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; object-src 'none'; frame-ancestors 'none'; base-uri 'self'"
)

type principalContextKey struct{}

type ServerOptions struct {
	Service        *service.Service
	Version        string
	MetricsPublic  bool
	TrustedOrigins []string
	Logger         *slog.Logger
}

type Server struct {
	svc           *service.Service
	web           *web.Handler
	metricsPublic bool
	logger        *slog.Logger
	handler       http.Handler
}

func NewServer(opts ServerOptions) (*Server, error) {
	if opts.Service == nil {
		return nil, fmt.Errorf("%w: service must not be nil", model.ErrInvalidInput)
	}
	logger := opts.Logger
	if logger == nil {
		logger = slog.Default()
	}
	webHandler, err := web.NewHandler(opts.Version)
	if err != nil {
		return nil, err
	}

	s := &Server{
		svc:           opts.Service,
		web:           webHandler,
		metricsPublic: opts.MetricsPublic,
		logger:        logger,
	}

	mux := http.NewServeMux()
	s.registerRoutes(mux)

	cop := http.NewCrossOriginProtection()
	for _, origin := range opts.TrustedOrigins {
		if trimmed := strings.TrimSpace(origin); trimmed != "" {
			if err := cop.AddTrustedOrigin(trimmed); err != nil {
				return nil, fmt.Errorf("add trusted origin %q: %w", trimmed, err)
			}
		}
	}
	cop.SetDenyHandler(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		writeAPIError(w, http.StatusForbidden, "cross-origin request rejected")
	}))

	var h http.Handler = mux
	h = cop.Handler(h)
	h = s.securityHeadersMiddleware(h)
	h = s.accessLogMiddleware(h)
	h = s.recoverMiddleware(h)
	s.handler = h
	return s, nil
}

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	s.handler.ServeHTTP(w, r)
}

func (s *Server) registerRoutes(mux *http.ServeMux) {
	// Embedded Web UI (zero external resources).
	mux.HandleFunc("GET /{$}", s.web.ServeIndex)
	mux.HandleFunc("GET /assets/", s.web.ServeAsset)

	// Health probes and metrics.
	mux.HandleFunc("GET /healthz", s.handleLivez)
	mux.HandleFunc("GET /livez", s.handleLivez)
	mux.HandleFunc("GET /readyz", s.handleReadyz)
	mux.HandleFunc("GET /metrics", s.handleMetrics)

	// Remote subscription endpoint (token authenticated, constant-time verified).
	mux.HandleFunc("GET /sub/{token}", s.handleSubscription)
	mux.HandleFunc("HEAD /sub/{token}", s.handleSubscription)

	// Authentication endpoints for Web UI session cookies.
	mux.HandleFunc("POST /api/v1/auth/login", s.handleLogin)
	mux.HandleFunc("POST /api/v1/auth/logout", s.handleLogout)
	mux.Handle("GET /api/v1/auth/me", s.requireRole(model.RoleReadOnly, http.HandlerFunc(s.handleMe)))

	// Nodes.
	mux.Handle("GET /api/v1/nodes", s.requireRole(model.RoleReadOnly, http.HandlerFunc(s.handleListNodes)))
	mux.Handle("POST /api/v1/nodes", s.requireRole(model.RoleAdmin, http.HandlerFunc(s.handleCreateNode)))
	mux.Handle("GET /api/v1/nodes/{id}", s.requireRole(model.RoleReadOnly, http.HandlerFunc(s.handleGetNode)))
	mux.Handle("PUT /api/v1/nodes/{id}", s.requireRole(model.RoleAdmin, http.HandlerFunc(s.handleUpdateNode)))
	mux.Handle("DELETE /api/v1/nodes/{id}", s.requireRole(model.RoleAdmin, http.HandlerFunc(s.handleDeleteNode)))
	mux.Handle("POST /api/v1/nodes/{id}/probe", s.requireRole(model.RoleAdmin, http.HandlerFunc(s.handleProbeNode)))

	// Users.
	mux.Handle("GET /api/v1/users", s.requireRole(model.RoleReadOnly, http.HandlerFunc(s.handleListUsers)))
	mux.Handle("POST /api/v1/users", s.requireRole(model.RoleAdmin, http.HandlerFunc(s.handleCreateUser)))
	mux.Handle("GET /api/v1/users/{name}", s.requireRole(model.RoleReadOnly, http.HandlerFunc(s.handleGetUser)))
	mux.Handle("PUT /api/v1/users/{name}", s.requireRole(model.RoleAdmin, http.HandlerFunc(s.handleUpdateUser)))
	mux.Handle("DELETE /api/v1/users/{name}", s.requireRole(model.RoleAdmin, http.HandlerFunc(s.handleDeleteUser)))
	mux.Handle("POST /api/v1/users/{name}/rotate", s.requireRole(model.RoleAdmin, http.HandlerFunc(s.handleRotateUser)))
	mux.Handle("GET /api/v1/users/{name}/links", s.requireRole(model.RoleAdmin, http.HandlerFunc(s.handleUserLinks)))

	// Tokens.
	mux.Handle("GET /api/v1/tokens/api", s.requireRole(model.RoleReadOnly, http.HandlerFunc(s.handleListAPITokens)))
	mux.Handle("POST /api/v1/tokens/api", s.requireRole(model.RoleAdmin, http.HandlerFunc(s.handleCreateAPIToken)))
	mux.Handle("DELETE /api/v1/tokens/api/{id}", s.requireRole(model.RoleAdmin, http.HandlerFunc(s.handleRevokeAPIToken)))

	mux.Handle("GET /api/v1/tokens/sub", s.requireRole(model.RoleReadOnly, http.HandlerFunc(s.handleListSubTokens)))
	mux.Handle("POST /api/v1/tokens/sub", s.requireRole(model.RoleAdmin, http.HandlerFunc(s.handleCreateSubToken)))
	mux.Handle("DELETE /api/v1/tokens/sub/{id}", s.requireRole(model.RoleAdmin, http.HandlerFunc(s.handleRevokeSubToken)))
	mux.Handle("POST /api/v1/tokens/sub/{id}/rotate", s.requireRole(model.RoleAdmin, http.HandlerFunc(s.handleRotateSubToken)))

	// Fleet sync and health aggregation.
	mux.Handle("POST /api/v1/sync", s.requireRole(model.RoleAdmin, http.HandlerFunc(s.handleSync)))
	mux.Handle("GET /api/v1/sync/history", s.requireRole(model.RoleReadOnly, http.HandlerFunc(s.handleSyncHistory)))
	mux.Handle("GET /api/v1/health", s.requireRole(model.RoleReadOnly, http.HandlerFunc(s.handleClusterHealth)))
}

func (s *Server) securityHeadersMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Security-Policy", cspHeaderValue)
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("X-Frame-Options", "DENY")
		w.Header().Set("Referrer-Policy", "no-referrer")
		next.ServeHTTP(w, r)
	})
}

type statusRecorder struct {
	http.ResponseWriter
	status int
	bytes  int
}

func (rw *statusRecorder) WriteHeader(code int) {
	rw.status = code
	rw.ResponseWriter.WriteHeader(code)
}

func (rw *statusRecorder) Write(p []byte) (int, error) {
	if rw.status == 0 {
		rw.status = http.StatusOK
	}
	n, err := rw.ResponseWriter.Write(p)
	rw.bytes += n
	return n, err
}

func (s *Server) accessLogMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		rec := &statusRecorder{ResponseWriter: w, status: http.StatusOK}
		next.ServeHTTP(rec, r)

		s.logger.Info("http request",
			logging.KeyEvent, "http_request",
			"method", r.Method,
			"path", auth.SanitizeLogPath(r.URL.Path),
			"status", rec.status,
			"bytes", rec.bytes,
			"duration_ms", time.Since(start).Milliseconds(),
		)
	})
}

func (s *Server) recoverMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		defer func() {
			if rec := recover(); rec != nil {
				s.logger.Error("http handler panic recovered",
					logging.KeyEvent, "http_panic",
					"path", auth.SanitizeLogPath(r.URL.Path),
				)
				writeAPIError(w, http.StatusInternalServerError, "internal server error")
			}
		}()
		next.ServeHTTP(w, r)
	})
}

func (s *Server) authenticateRequest(r *http.Request) (auth.Principal, error) {
	if authz := strings.TrimSpace(r.Header.Get("Authorization")); authz != "" {
		scheme, rawToken, ok := strings.Cut(authz, " ")
		if !ok || !strings.EqualFold(scheme, "Bearer") {
			return auth.Principal{}, model.ErrUnauthorized
		}
		return s.svc.AuthenticateAPI(rawToken)
	}
	if c, err := r.Cookie(sessionCookieName); err == nil && c.Value != "" {
		if principal, serr := s.svc.AuthenticateSession(c.Value); serr == nil {
			return principal, nil
		}
	}
	return auth.Principal{}, model.ErrUnauthorized
}

func (s *Server) requireRole(minRole model.Role, next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		principal, err := s.authenticateRequest(r)
		if err != nil {
			writeAPIError(w, http.StatusUnauthorized, "authentication required")
			return
		}
		if minRole == model.RoleAdmin && principal.Role != model.RoleAdmin {
			writeAPIError(w, http.StatusForbidden, "admin role required")
			return
		}
		ctx := context.WithValue(r.Context(), principalContextKey{}, principal)
		next.ServeHTTP(w, r.WithContext(ctx))
	})
}

func principalFromContext(ctx context.Context) auth.Principal {
	if v, ok := ctx.Value(principalContextKey{}).(auth.Principal); ok {
		return v
	}
	return auth.Principal{}
}

func decodeJSONBody(w http.ResponseWriter, r *http.Request, dst any) error {
	r.Body = http.MaxBytesReader(w, r.Body, maxJSONBodyBytes)
	dec := json.NewDecoder(r.Body)
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		if errors.Is(err, io.EOF) {
			return fmt.Errorf("%w: request body must not be empty", model.ErrInvalidInput)
		}
		return fmt.Errorf("%w: invalid json body", model.ErrInvalidInput)
	}
	if err := dec.Decode(&struct{}{}); !errors.Is(err, io.EOF) {
		return fmt.Errorf("%w: unexpected trailing json content", model.ErrInvalidInput)
	}
	return nil
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	enc := json.NewEncoder(w)
	enc.SetEscapeHTML(true)
	_ = enc.Encode(payload)
}

func writeAPIError(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, map[string]string{"error": msg})
}

func (s *Server) writeDomainError(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, model.ErrInvalidInput):
		writeAPIError(w, http.StatusBadRequest, err.Error())
	case errors.Is(err, model.ErrUnauthorized):
		writeAPIError(w, http.StatusUnauthorized, "unauthorized")
	case errors.Is(err, model.ErrForbidden):
		writeAPIError(w, http.StatusForbidden, "forbidden")
	case errors.Is(err, model.ErrNotFound):
		writeAPIError(w, http.StatusNotFound, err.Error())
	case errors.Is(err, model.ErrAlreadyExists), errors.Is(err, model.ErrConflict), errors.Is(err, model.ErrPeerLimit):
		writeAPIError(w, http.StatusConflict, err.Error())
	default:
		s.logger.Error("internal api error", logging.KeyEvent, "api_internal_error", logging.KeyErr, err)
		writeAPIError(w, http.StatusInternalServerError, "internal server error")
	}
}
