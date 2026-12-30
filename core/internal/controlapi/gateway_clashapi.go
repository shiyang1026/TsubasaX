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
	"sync"
	"time"

	"github.com/sagernet/cors"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/common/urltest"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/experimental/clashapi"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	sgroup "github.com/sagernet/sing-box/protocol/group"
	"github.com/sagernet/sing/common/batch"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"

	tsubasaxgroup "github.com/shiyang1026/TsubasaX/core/internal/group"
)

const (
	innerStartAttempts       = 3
	headerReadTimeout        = 5 * time.Second
	defaultGroupDelayWorkers = 6
	lowMemGroupDelayWorkers  = 2
	maxGatewayGroupBudget    = 45 * time.Second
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
		if s.handleProxyDelayRequest(w, r) {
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

func extractSingleEncodedSegment(escapedPath, prefix, suffix string) (string, bool) {
	if !strings.HasPrefix(escapedPath, prefix) {
		return "", false
	}
	rest := strings.TrimPrefix(escapedPath, prefix)
	if suffix != "" {
		if !strings.HasSuffix(rest, suffix) {
			return "", false
		}
		rest = strings.TrimSuffix(rest, suffix)
	}
	if rest == "" || strings.Contains(rest, "/") {
		return "", false
	}
	decoded, err := url.PathUnescape(rest)
	if err != nil || decoded == "" {
		return "", false
	}
	return decoded, true
}

func (s *GatewayServer) handleCustomSelectorUpdate(w http.ResponseWriter, r *http.Request) bool {
	if s.outbounds == nil || r.Method != http.MethodPut {
		return false
	}
	name, ok := extractSingleEncodedSegment(r.URL.EscapedPath(), "/proxies/", "")
	if !ok {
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
	if s.outbounds == nil || r.Method != http.MethodGet {
		return false
	}
	escapedPath := r.URL.EscapedPath()
	if name, isDelay := extractSingleEncodedSegment(escapedPath, "/group/", "/delay"); isDelay {
		return s.handleGroupDelayRequest(w, r, name)
	}
	name, ok := extractSingleEncodedSegment(escapedPath, "/group/", "")
	if !ok {
		name, ok = extractSingleEncodedSegment(escapedPath, "/group/", "/")
		if !ok {
			return false
		}
	}
	ob, loaded := s.outbounds.Outbound(name)
	if !loaded {
		return false
	}
	if _, isCustom := ob.(tsubasaxgroup.DelayTestable); !isCustom {
		return false
	}
	if info, ok := BuildGroupInfo(ob, s.outbounds, s.history); ok {
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_ = json.NewEncoder(w).Encode(info)
		return true
	}
	return false
}

func (s *GatewayServer) handleGroupDelayRequest(w http.ResponseWriter, r *http.Request, name string) bool {
	ob, loaded := s.outbounds.Outbound(name)
	if !loaded || ob == nil {
		writeControlJSONError(w, http.StatusNotFound, "Resource not found")
		return true
	}
	timeoutMS, parseErr := strconv.ParseInt(r.URL.Query().Get("timeout"), 10, 32)
	if parseErr != nil || timeoutMS <= 0 {
		writeControlJSONError(w, http.StatusBadRequest, "Bad Request")
		return true
	}
	perProbeTimeout := time.Duration(timeoutMS) * time.Millisecond

	if customGroup, ok := ob.(tsubasaxgroup.DelayTestable); ok {
		ctx, cancel := context.WithTimeout(r.Context(), perProbeTimeout)
		defer cancel()
		delays, testErr := customGroup.URLTest(ctx)
		if testErr != nil {
			writeControlJSONError(w, http.StatusGatewayTimeout, testErr.Error())
			return true
		}
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_ = json.NewEncoder(w).Encode(delays)
		return true
	}

	grp, ok := ob.(adapter.OutboundGroup)
	if !ok {
		writeControlJSONError(w, http.StatusNotFound, "Resource not found")
		return true
	}

	testURL := strings.TrimSpace(r.URL.Query().Get("url"))
	if testURL == "" {
		testURL = tsubasaxgroup.DefaultUnifiedURLTest
	}
	delays := s.urlTestOutboundGroup(r.Context(), grp, testURL, perProbeTimeout)
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	_ = json.NewEncoder(w).Encode(delays)
	return true
}

func (s *GatewayServer) urlTestOutboundGroup(
	parentCtx context.Context,
	grp adapter.OutboundGroup,
	testURL string,
	perProbeTimeout time.Duration,
) map[string]uint16 {
	type probeTarget struct {
		tag string
		ob  adapter.Outbound
	}
	var targets []probeTarget
	for _, memberTag := range grp.All() {
		member, exists := s.outbounds.Outbound(memberTag)
		if !exists || member == nil {
			continue
		}
		if _, isNested := member.(adapter.OutboundGroup); isNested && !IsInternalNodeFallbackGroup(member) {
			continue
		}
		if member.Type() == C.TypeDirect || member.Type() == C.TypeBlock {
			continue
		}
		targets = append(targets, probeTarget{tag: memberTag, ob: member})
	}
	if len(targets) == 0 {
		return map[string]uint16{}
	}

	concurrency := defaultGroupDelayWorkers
	if tsubasaxgroup.IsLowMemory() {
		concurrency = lowMemGroupDelayWorkers
	}
	batches := (len(targets) + concurrency - 1) / concurrency
	groupBudget := min(max(time.Duration(batches)*perProbeTimeout, perProbeTimeout), maxGatewayGroupBudget)
	groupCtx, cancel := context.WithTimeout(parentCtx, groupBudget)
	defer cancel()

	workers, _ := batch.New(groupCtx, batch.WithConcurrencyNum[any](concurrency))
	var (
		mu      sync.Mutex
		delays  = make(map[string]uint16)
		stored  = make(map[string]*adapter.URLTestHistory)
		deleted []string
	)
	for _, entry := range targets {
		target := entry.ob
		tTag := entry.tag
		workers.Go(tTag, func() (any, error) {
			oneCtx, oneCancel := context.WithTimeout(groupCtx, perProbeTimeout)
			defer oneCancel()
			defer reclaimGatewayOutboundAfterProbe(s.outbounds, target)

			d, probeErr := tsubasaxgroup.UnifiedURLTest(oneCtx, testURL, target)
			realTag := sgroup.RealTag(target, N.NetworkTCP)
			mu.Lock()
			defer mu.Unlock()
			if probeErr != nil {
				deleted = append(deleted, realTag)
				return nil, nil
			}
			delays[tTag] = d
			stored[realTag] = &adapter.URLTestHistory{Time: time.Now(), Delay: d}
			return nil, nil
		})
	}
	_ = workers.Wait()
	if s.history != nil {
		s.history.UpdateURLTestHistory(stored, deleted)
		s.history.NotifyUpdated()
	}
	s.refreshCustomGroups()
	return delays
}

func (s *GatewayServer) handleProxyDelayRequest(w http.ResponseWriter, r *http.Request) bool {
	if s.outbounds == nil || r.Method != http.MethodGet {
		return false
	}
	name, ok := extractSingleEncodedSegment(r.URL.EscapedPath(), "/proxies/", "/delay")
	if !ok {
		return false
	}
	ob, loaded := s.outbounds.Outbound(name)
	if !loaded || ob == nil {
		writeControlJSONError(w, http.StatusNotFound, "Resource not found")
		return true
	}
	timeoutMS, parseErr := strconv.ParseInt(r.URL.Query().Get("timeout"), 10, 32)
	if parseErr != nil || timeoutMS <= 0 {
		writeControlJSONError(w, http.StatusBadRequest, "Bad Request")
		return true
	}
	testURL := strings.TrimSpace(r.URL.Query().Get("url"))
	if testURL == "" {
		testURL = tsubasaxgroup.DefaultUnifiedURLTest
	}
	ctx, cancel := context.WithTimeout(r.Context(), time.Duration(timeoutMS)*time.Millisecond)
	defer cancel()
	defer reclaimGatewayOutboundAfterProbe(s.outbounds, ob)

	delay, testErr := tsubasaxgroup.UnifiedURLTest(ctx, testURL, ob)
	realTag := sgroup.RealTag(ob, N.NetworkTCP)
	if testErr != nil {
		if s.history != nil {
			s.history.DeleteURLTestHistory(realTag)
		}
		s.refreshCustomGroups()
		status := http.StatusServiceUnavailable
		if errors.Is(testErr, context.DeadlineExceeded) {
			status = http.StatusGatewayTimeout
		}
		writeControlJSONError(w, status, testErr.Error())
		return true
	}
	if s.history != nil {
		s.history.StoreURLTestHistory(realTag, &adapter.URLTestHistory{
			Time:  time.Now(),
			Delay: delay,
		})
	}
	s.refreshCustomGroups()
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	_ = json.NewEncoder(w).Encode(map[string]uint16{"delay": delay})
	return true
}

func reclaimGatewayOutboundAfterProbe(mgr adapter.OutboundManager, target adapter.Outbound) {
	if !tsubasaxgroup.IsLowMemory() || target == nil {
		return
	}
	if mgr != nil {
		if defOb := mgr.Default(); defOb != nil {
			defReal := sgroup.RealTag(defOb, N.NetworkTCP)
			if defReal != "" && defReal == sgroup.RealTag(target, N.NetworkTCP) {
				return
			}
		}
	}
	if IsInternalNodeFallbackGroup(target) {
		if grp, ok := target.(adapter.OutboundGroup); ok && mgr != nil {
			for _, memberTag := range grp.All() {
				if member, loaded := mgr.Outbound(memberTag); loaded && member != nil {
					if keeper, ok := member.(adapter.IdleConnectionKeeper); ok {
						keeper.CloseIdleConnections()
					}
				}
			}
		}
		return
	}
	if keeper, ok := target.(adapter.IdleConnectionKeeper); ok {
		keeper.CloseIdleConnections()
	}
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
