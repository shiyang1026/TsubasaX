//go:build with_clash_api

package controlapi

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"path"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"time"

	"github.com/sagernet/cors"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/experimental/clashapi"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"
)

const (
	innerStartAttempts = 3
	headerReadTimeout  = 5 * time.Second
)

var _ adapter.LifecycleService = (*GatewayServer)(nil)

type GatewayServer struct {
	ctx        context.Context
	logFactory log.ObservableFactory
	logger     log.Logger
	options    option.ClashAPIOptions
	extMux     *http.ServeMux
	runtime    *Runtime
}

func NewServer(ctx context.Context, logFactory log.ObservableFactory, options option.ClashAPIOptions) (adapter.LifecycleService, error) {
	// Validate upstream ClashAPIOptions eagerly during New/CheckConfig without opening a socket.
	dryOpts := options
	dryOpts.ExternalController = ""
	if _, err := clashapi.NewServer(ctx, logFactory, dryOpts); err != nil {
		return nil, err
	}

	outbounds := service.FromContext[adapter.OutboundManager](ctx)
	extMux, err := BuildExtensionMux(outbounds, RouteProvidersFromContext(ctx))
	if err != nil {
		return nil, err
	}

	srv := &GatewayServer{
		ctx:        ctx,
		logFactory: logFactory,
		logger:     logFactory.NewLogger("control-api"),
		options:    options,
		extMux:     extMux,
		runtime:    RuntimeFromContext(ctx),
	}

	// Expose extension routes in-process even when no TCP external_controller is configured (e.g. mobile).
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

	listener, err := listenController(s.options.ExternalController)
	if err != nil {
		return fmt.Errorf("external controller listen error: %w", err)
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

	s.runtime.SetAddr(listener.Addr().String())
	s.runtime.SetHandler(handler)
	scope.Add(httpServer.Close)

	s.logger.Info("control api listening at ", listener.Addr())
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

	authed := AuthMiddleware(s.options.Secret)(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasPrefix(r.URL.Path, ExtensionPrefix) {
			s.extMux.ServeHTTP(w, r)
			return
		}
		if apiProxy == nil {
			http.NotFound(w, r)
			return
		}
		apiProxy.ServeHTTP(w, r)
	}))

	return corsMW.Handler(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if s.options.ExternalUI != "" && uiProxy != nil && isStrictExternalUIPath(r.URL.Path) {
			uiProxy.ServeHTTP(w, r)
			return
		}
		authed.ServeHTTP(w, r)
	}))
}

func (s *GatewayServer) startInnerClashAPI(scope *adapter.Scope) (string, string, error) {
	secretBytes := make([]byte, 24)
	if _, err := rand.Read(secretBytes); err != nil {
		return "", "", fmt.Errorf("generate inner clash api secret: %w", err)
	}
	innerSecret := hex.EncodeToString(secretBytes)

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

func listenController(addr string) (net.Listener, error) {
	network := M.NetworkFromNetAddr(N.NetworkTCP, M.ParseSocksaddr(addr).Addr)
	var (
		listener net.Listener
		err      error
	)
	for range 3 {
		listener, err = net.Listen(network, addr)
		if runtime.GOOS == "android" && errors.Is(err, syscall.EADDRINUSE) {
			time.Sleep(100 * time.Millisecond)
			continue
		}
		break
	}
	return listener, err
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
			if strings.EqualFold(pr.In.Header.Get("Upgrade"), "websocket") {
				q := pr.Out.URL.Query()
				q.Set("token", innerSecret)
				pr.Out.URL.RawQuery = q.Encode()
				pr.Out.Header.Del("Authorization")
				return
			}
			pr.Out.Header.Set("Authorization", "Bearer "+innerSecret)
		},
		FlushInterval: -1,
	}, nil
}
