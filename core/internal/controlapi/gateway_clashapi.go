//go:build with_clash_api

package controlapi

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"path"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/sagernet/cors"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/common/urltest"
	"github.com/sagernet/sing-box/experimental/clashapi"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/service"

	tsubasaxgroup "github.com/shiyang1026/TsubasaX/core/internal/group"
)

const (
	innerStartAttempts = 3
	headerReadTimeout  = 5 * time.Second
)

var _ adapter.LifecycleService = (*GatewayServer)(nil)

type GatewayServer struct {
	ctx             context.Context
	logFactory      log.ObservableFactory
	logger          log.Logger
	options         option.ClashAPIOptions
	outbounds       adapter.OutboundManager
	history         *urltest.HistoryStorage
	transportKind   TransportKind
	effectiveSecret string
	extMux          *http.ServeMux
	metricsHandler  http.Handler
	runtime         *Runtime
}

func NewServer(ctx context.Context, logFactory log.ObservableFactory, options option.ClashAPIOptions) (adapter.LifecycleService, error) {
	if err := ValidateControllerAddr(options.ExternalController); err != nil {
		return nil, err
	}
	kind, _, err := ParseControllerAddr(options.ExternalController)
	if err != nil {
		return nil, err
	}

	// Validate upstream ClashAPIOptions eagerly during New/CheckConfig without opening a socket.
	dryOpts := options
	dryOpts.ExternalController = ""
	if _, dryErr := clashapi.NewServer(ctx, logFactory, dryOpts); dryErr != nil {
		return nil, dryErr
	}

	effectiveSecret := options.Secret
	if kind == TransportTCP && effectiveSecret == "" {
		generated, genErr := GenerateBearerToken()
		if genErr != nil {
			return nil, genErr
		}
		effectiveSecret = generated
	}

	outbounds := service.FromContext[adapter.OutboundManager](ctx)
	endpoints := service.FromContext[adapter.EndpointManager](ctx)
	history := service.PtrFromContext[urltest.HistoryStorage](ctx)
	providers := append([]RouteProvider{CoreGroupsProvider(history)}, RouteProvidersFromContext(ctx)...)
	depProviders := RouteProvidersWithDepsFromContext(ctx)
	deps := RouteDeps{Outbounds: outbounds, Endpoints: endpoints}
	extMux, err := BuildExtensionMuxWithDeps(deps, providers, depProviders)
	if err != nil {
		return nil, err
	}
	metricsHandler := MetricsHandler(ctx, deps, MetricsProvidersFromContext(ctx))

	srv := &GatewayServer{
		ctx:             ctx,
		logFactory:      logFactory,
		logger:          logFactory.NewLogger("control-api"),
		options:         options,
		outbounds:       outbounds,
		history:         history,
		transportKind:   kind,
		effectiveSecret: effectiveSecret,
		extMux:          extMux,
		metricsHandler:  metricsHandler,
		runtime:         RuntimeFromContext(ctx),
	}

	// Expose extension routes in-process even when no external_controller is configured (e.g. mobile).
	srv.runtime.SetTransport(string(kind))
	srv.runtime.SetSecret(effectiveSecret)
	srv.runtime.SetHandler(srv.buildHandler(nil, nil))
	return srv, nil
}

func (s *GatewayServer) Name() string {
	return "control api gateway"
}

func (s *GatewayServer) Start(stage adapter.StartStage, scope *adapter.Scope) error {
	if stage != adapter.StartStateStarted {
		return nil
	}
	if s.options.ExternalController == "" {
		return nil
	}

	listener, kind, cleanup, err := listenController(s.options.ExternalController)
	if err != nil {
		return fmt.Errorf("external controller listen error: %w", err)
	}
	if cleanup != nil {
		scope.Add(cleanup)
	}

	innerAddr, innerSecret, err := s.startInnerClashAPI(scope)
	if err != nil {
		_ = listener.Close()
		return err
	}

	innerTransport := &http.Transport{
		Proxy:           nil,
		MaxIdleConns:    16,
		IdleConnTimeout: 30 * time.Second,
	}
	scope.Add(func() error {
		innerTransport.CloseIdleConnections()
		return nil
	})

	apiProxy, err := newInnerProxy(innerAddr, innerSecret, innerTransport)
	if err != nil {
		_ = listener.Close()
		return err
	}
	uiProxy, err := newInnerProxy(innerAddr, "", innerTransport)
	if err != nil {
		_ = listener.Close()
		return err
	}

	handler := s.buildHandler(apiProxy, uiProxy)
	httpServer := &http.Server{
		Addr:              listener.Addr().String(),
		Handler:           handler,
		ReadHeaderTimeout: headerReadTimeout,
	}

	s.runtime.SetTransport(string(kind))
	s.runtime.SetAddr(listener.Addr().String())
	s.runtime.SetSecret(s.effectiveSecret)
	s.runtime.SetHandler(handler)
	scope.Add(httpServer.Close)

	s.logger.Info("control api listening (", string(kind), ") at ", listener.Addr())
	go func() {
		serveErr := httpServer.Serve(listener)
		if serveErr != nil && !errors.Is(serveErr, http.ErrServerClosed) {
			s.logger.Error("control api serve error: ", serveErr)
		}
	}()
	return nil
}

func isStrictExternalUIPath(rawPath string) bool {
	if rawPath == "" {
		return false
	}
	// Reject any traversal segment before matching /ui so requests like /ui/../version never bypass auth.
	if slices.Contains(strings.Split(rawPath, "/"), "..") {
		return false
	}
	cleaned := path.Clean(rawPath)
	return cleaned == "/ui" || strings.HasPrefix(cleaned, "/ui/")
}

func (s *GatewayServer) buildHandler(apiProxy, uiProxy http.Handler) http.Handler {
	allowedOrigins := []string(s.options.AccessControlAllowOrigin)
	if len(allowedOrigins) == 0 {
		allowedOrigins = []string{"*"}
	}
	corsMW := cors.New(cors.Options{
		AllowedOrigins:      allowedOrigins,
		AllowedMethods:      []string{"GET", "POST", "PUT", "PATCH", "DELETE"},
		AllowedHeaders:      []string{"Content-Type", "Authorization"},
		AllowPrivateNetwork: s.options.AccessControlAllowPrivateNetwork,
		MaxAge:              300,
	})

	authed := AuthMiddleware(s.effectiveSecret)(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == MetricsRoutePath && s.metricsHandler != nil {
			s.metricsHandler.ServeHTTP(w, r)
			return
		}
		if strings.HasPrefix(r.URL.Path, ExtensionPrefix) {
			s.extMux.ServeHTTP(w, r)
			return
		}
		if s.handleCustomSelectorUpdate(w, r) {
			return
		}
		if s.handleCustomGroupRequest(w, r) {
			return
		}
		if apiProxy == nil {
			http.NotFound(w, r)
			return
		}
		apiProxy.ServeHTTP(w, r)
		if r.Method == http.MethodGet && strings.HasPrefix(r.URL.Path, "/proxies/") && strings.HasSuffix(r.URL.Path, "/delay") {
			s.refreshCustomGroups()
		}
	}))

	return corsMW.Handler(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if s.options.ExternalUI != "" && uiProxy != nil && isStrictExternalUIPath(r.URL.Path) {
			uiProxy.ServeHTTP(w, r)
			return
		}
		authed.ServeHTTP(w, r)
	}))
}

func (s *GatewayServer) handleCustomSelectorUpdate(w http.ResponseWriter, r *http.Request) bool {
	if s.outbounds == nil || r.Method != http.MethodPut || !strings.HasPrefix(r.URL.Path, "/proxies/") {
		return false
	}
	rawName := strings.TrimPrefix(r.URL.Path, "/proxies/")
	if rawName == "" || strings.Contains(rawName, "/") {
		return false
	}
	name, err := url.PathUnescape(rawName)
	if err != nil {
		return false
	}
	ob, loaded := s.outbounds.Outbound(name)
	if !loaded {
		return false
	}
	sel, ok := ob.(tsubasaxgroup.Selectable)
	if !ok {
		return false
	}

	raw, readErr := io.ReadAll(io.LimitReader(r.Body, maxSelectorSwitchBodyBytes+1))
	if readErr != nil || len(raw) > maxSelectorSwitchBodyBytes {
		writeControlJSONError(w, http.StatusBadRequest, "Bad Request")
		return true
	}
	var req struct {
		Name string `json:"name"`
	}
	if err := json.Unmarshal(raw, &req); err != nil {
		writeControlJSONError(w, http.StatusBadRequest, "Bad Request")
		return true
	}
	if !sel.SelectOutbound(req.Name) {
		writeControlJSONError(w, http.StatusBadRequest, "Selector update error: not found")
		return true
	}
	w.WriteHeader(http.StatusNoContent)
	return true
}

func (s *GatewayServer) handleCustomGroupRequest(w http.ResponseWriter, r *http.Request) bool {
	if s.outbounds == nil || r.Method != http.MethodGet || !strings.HasPrefix(r.URL.Path, "/group/") {
		return false
	}
	rest := strings.TrimPrefix(r.URL.Path, "/group/")
	if rest == "" {
		return false
	}
	rawName, suffix, hasSuffix := strings.Cut(rest, "/")
	if hasSuffix && suffix != "delay" && suffix != "" {
		return false
	}
	name, err := url.PathUnescape(rawName)
	if err != nil {
		return false
	}
	ob, loaded := s.outbounds.Outbound(name)
	if !loaded {
		return false
	}
	customGroup, ok := ob.(tsubasaxgroup.DelayTestable)
	if !ok {
		return false
	}

	if hasSuffix && suffix == "delay" {
		timeoutMS, parseErr := strconv.ParseInt(r.URL.Query().Get("timeout"), 10, 32)
		if parseErr != nil || timeoutMS <= 0 {
			w.Header().Set("Content-Type", "application/json; charset=utf-8")
			w.WriteHeader(http.StatusBadRequest)
			_ = json.NewEncoder(w).Encode(map[string]string{"message": "Bad Request"})
			return true
		}
		ctx, cancel := context.WithTimeout(r.Context(), time.Duration(timeoutMS)*time.Millisecond)
		defer cancel()
		delays, testErr := customGroup.URLTest(ctx)
		if testErr != nil {
			w.Header().Set("Content-Type", "application/json; charset=utf-8")
			w.WriteHeader(http.StatusGatewayTimeout)
			_ = json.NewEncoder(w).Encode(map[string]string{"message": testErr.Error()})
			return true
		}
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_ = json.NewEncoder(w).Encode(delays)
		return true
	}

	if info, ok := BuildGroupInfo(ob, s.outbounds, s.history); ok {
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_ = json.NewEncoder(w).Encode(info)
		return true
	}
	return false
}

func (s *GatewayServer) refreshCustomGroups() {
	if s.outbounds == nil {
		return
	}
	for _, ob := range s.outbounds.Outbounds() {
		if customGroup, ok := ob.(tsubasaxgroup.DelayTestable); ok {
			customGroup.PerformUpdateCheck()
		}
	}
}

func (s *GatewayServer) startInnerClashAPI(scope *adapter.Scope) (string, string, error) {
	innerSecret, err := GenerateBearerToken()
	if err != nil {
		return "", "", fmt.Errorf("generate inner clash api secret: %w", err)
	}

	var lastErr error
	for range innerStartAttempts {
		innerAddr, err := reserveLoopbackAddr()
		if err != nil {
			return "", "", err
		}

		innerOpts := s.options
		innerOpts.ExternalController = innerAddr
		innerOpts.Secret = innerSecret

		innerServer, err := clashapi.NewServer(s.ctx, s.logFactory, innerOpts)
		if err != nil {
			return "", "", fmt.Errorf("create inner clash api server: %w", err)
		}
		if err := innerServer.Start(adapter.StartStateStarted, scope); err != nil {
			lastErr = err
			continue
		}
		return innerAddr, innerSecret, nil
	}
	return "", "", fmt.Errorf("start inner clash api server: %w", lastErr)
}

func reserveLoopbackAddr() (string, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return "", fmt.Errorf("allocate loopback port for inner clash api: %w", err)
	}
	addr := ln.Addr().String()
	if err := ln.Close(); err != nil {
		return "", fmt.Errorf("release loopback probe listener: %w", err)
	}
	return addr, nil
}

func newInnerProxy(innerAddr, innerSecret string, transport http.RoundTripper) (*httputil.ReverseProxy, error) {
	target, err := url.Parse("http://" + innerAddr)
	if err != nil {
		return nil, fmt.Errorf("parse inner clash api target: %w", err)
	}
	return &httputil.ReverseProxy{
		Transport: transport,
		Rewrite: func(pr *httputil.ProxyRequest) {
			pr.SetURL(target)
			// Outer gateway owns CORS headers; strip Origin so inner clashapi does not duplicate them.
			pr.Out.Header.Del("Origin")
			if innerSecret == "" {
				pr.Out.Header.Del("Authorization")
				q := pr.Out.URL.Query()
				q.Del("token")
				pr.Out.URL.RawQuery = q.Encode()
				return
			}
			if isWebSocketStreamRequest(pr.In) {
				// Upstream clashapi compares Upgrade header case-sensitively against lowercase "websocket".
				pr.Out.Header.Set("Upgrade", "websocket")
				q := pr.Out.URL.Query()
				q.Set("token", innerSecret)
				pr.Out.URL.RawQuery = q.Encode()
				pr.Out.Header.Del("Authorization")
				return
			}
			q := pr.Out.URL.Query()
			q.Del("token")
			pr.Out.URL.RawQuery = q.Encode()
			pr.Out.Header.Set("Authorization", "Bearer "+innerSecret)
		},
		FlushInterval: -1,
	}, nil
}
