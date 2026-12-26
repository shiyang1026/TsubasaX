package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
	"github.com/shiyang1026/TsubasaX/server/internal/control/api"
	"github.com/shiyang1026/TsubasaX/server/internal/control/health"
	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	"github.com/shiyang1026/TsubasaX/server/internal/control/service"
	"github.com/shiyang1026/TsubasaX/server/internal/control/sshops"
	"github.com/shiyang1026/TsubasaX/server/internal/control/store"
	"github.com/shiyang1026/TsubasaX/server/internal/control/syncer"
)

const (
	defaultListenAddr = "127.0.0.1:8080"
	defaultStateFile  = "/var/lib/tsubasax-control/state.json"
)

var (
	buildVersion = "dev"
	buildCommit  = "unknown"
)

func main() {
	os.Exit(runCLI(os.Args[1:], os.Stdout, os.Stderr))
}

func runCLI(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		printUsage(stderr)
		return 2
	}
	switch args[0] {
	case "serve":
		return cmdServe(args[1:], stdout, stderr)
	case "token":
		return cmdToken(args[1:], stdout, stderr)
	case "healthcheck":
		return cmdHealthcheck(args[1:], stdout, stderr)
	case "version":
		return cmdVersion(args[1:], stdout, stderr)
	case "-h", "--help", "help":
		printUsage(stdout)
		return 0
	default:
		fmt.Fprintf(stderr, "unknown command %q\n", args[0])
		printUsage(stderr)
		return 2
	}
}

func printUsage(w io.Writer) {
	fmt.Fprintln(w, "Usage: tsubasax-control <serve|token|healthcheck|version> [flags]")
}

type commonFlags struct {
	stateFile string
	logLevel  string
	logFormat string
	asJSON    bool
}

func registerCommonFlags(fs *flag.FlagSet, cf *commonFlags) {
	fs.StringVar(&cf.stateFile, "state-file", envOr("TSUBASAX_CONTROL_STATE_FILE", defaultStateFile), "path to control plane state.json")
	fs.StringVar(&cf.logLevel, "log-level", envOr("TSUBASAX_CONTROL_LOG_LEVEL", "info"), "log level (debug|info|warn|error)")
	fs.StringVar(&cf.logFormat, "log-format", envOr("TSUBASAX_CONTROL_LOG_FORMAT", "auto"), "log format (auto|json|pretty)")
	fs.BoolVar(&cf.asJSON, "json", false, "output machine-readable JSON")
}

func initLogger(cf commonFlags, stderr io.Writer) (*slog.Logger, error) {
	level, err := logging.ParseLevel(cf.logLevel)
	if err != nil {
		return nil, err
	}
	format, err := logging.ParseFormat(cf.logFormat)
	if err != nil {
		return nil, err
	}
	cfg := logging.DefaultConfig("tsubasax-control")
	cfg.Writer = stderr
	cfg.Level = level
	cfg.Format = format
	logger, _, err := logging.New(cfg)
	if err != nil {
		return nil, err
	}
	slog.SetDefault(logger)
	return logger, nil
}

func cmdServe(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("serve", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var cf commonFlags
	registerCommonFlags(fs, &cf)

	var (
		listenAddr     string
		adminToken     string
		probeInterval  time.Duration
		metricsPublic  bool
		subUserInfo    bool
		trustedOrigins string
		tlsCert        string
		tlsKey         string
		knownHosts     string
		sshKey         string
	)
	fs.StringVar(&listenAddr, "listen", envOr("TSUBASAX_CONTROL_LISTEN", defaultListenAddr), "HTTP listen address")
	fs.StringVar(&adminToken, "admin-token", os.Getenv("TSUBASAX_CONTROL_ADMIN_TOKEN"), "bootstrap admin bearer token (prefer TSUBASAX_CONTROL_ADMIN_TOKEN env)")
	fs.DurationVar(&probeInterval, "probe-interval", health.DefaultProbeInterval, "background node health probe interval")
	fs.BoolVar(&metricsPublic, "metrics-public", envBool("TSUBASAX_CONTROL_METRICS_PUBLIC"), "allow unauthenticated access to /metrics")
	fs.BoolVar(&subUserInfo, "subscription-userinfo", envBoolDefault("TSUBASAX_CONTROL_SUBSCRIPTION_USERINFO", true), "emit Subscription-Userinfo response header on /sub/{token}")
	fs.StringVar(&trustedOrigins, "trusted-origins", os.Getenv("TSUBASAX_CONTROL_TRUSTED_ORIGINS"), "comma-separated additional trusted browser origins")
	fs.StringVar(&tlsCert, "tls-cert", os.Getenv("TSUBASAX_CONTROL_TLS_CERT"), "optional TLS certificate PEM path")
	fs.StringVar(&tlsKey, "tls-key", os.Getenv("TSUBASAX_CONTROL_TLS_KEY"), "optional TLS private key PEM path")
	fs.StringVar(&knownHosts, "known-hosts", os.Getenv("TSUBASAX_CONTROL_KNOWN_HOSTS"), "default SSH known_hosts path")
	fs.StringVar(&sshKey, "ssh-key", os.Getenv("TSUBASAX_CONTROL_SSH_KEY"), "default SSH private key path")

	if err := fs.Parse(args); err != nil {
		return 2
	}
	if fs.NArg() > 0 {
		fmt.Fprintf(stderr, "unexpected positional arguments: %s\n", strings.Join(fs.Args(), " "))
		return 2
	}
	if (strings.TrimSpace(tlsCert) == "") != (strings.TrimSpace(tlsKey) == "") {
		fmt.Fprintln(stderr, "both --tls-cert and --tls-key must be set together")
		return 2
	}

	logger, err := initLogger(cf, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}

	st, err := store.OpenJSON(cf.stateFile, nil)
	if err != nil {
		logger.Error("open state store failed", logging.KeyEvent, "store_open_failed", logging.KeyErr, err)
		return 1
	}

	dialer := sshops.NewSSHDialer()
	dialer.DefaultKnownHosts = knownHosts
	dialer.DefaultKeyPath = sshKey
	op := sshops.NewOperator(dialer)
	syn := syncer.New(op, logger)
	prober := &health.DefaultProber{SSH: op, Timeout: health.DefaultProbeTimeout}
	agg := health.NewAggregator(st.Snapshot, prober, probeInterval, logger)

	svc, err := service.New(service.Options{
		Store:                       st,
		Syncer:                      syn,
		Health:                      agg,
		BootstrapToken:              adminToken,
		DisableSubscriptionUserInfo: !subUserInfo,
		Logger:                      logger,
	})
	if err != nil {
		logger.Error("initialize control service failed", logging.KeyEvent, "service_init_failed", logging.KeyErr, err)
		return 1
	}
	prober.OnNodeUsage = func(nodeID string, samples []model.NodeUserUsageSample) {
		if _, uerr := svc.RecordNodeUsage(nodeID, samples); uerr != nil {
			logger.Warn("failed to record periodic node user traffic",
				logging.KeyEvent, "traffic_record_failed",
				logging.KeyNodeID, nodeID,
				logging.KeyErr, uerr,
			)
		}
	}

	if strings.TrimSpace(adminToken) == "" && !hasActiveAdminToken(st.Snapshot()) {
		issued, ierr := svc.CreateAPIToken(service.CreateAPITokenRequest{
			Name: "initial-admin",
			Role: model.RoleAdmin,
		})
		if ierr != nil {
			logger.Error("issue initial admin token failed", logging.KeyEvent, "bootstrap_token_failed", logging.KeyErr, ierr)
			return 1
		}
		// Write bootstrap token directly to stdout once; never log the plaintext token via slog.
		fmt.Fprintf(stdout, "Initialized bootstrap admin token (shown once): %s\n", issued.Plaintext)
	}

	var origins []string
	for part := range strings.SplitSeq(trustedOrigins, ",") {
		if trimmed := strings.TrimSpace(part); trimmed != "" {
			origins = append(origins, trimmed)
		}
	}

	apiSrv, err := api.NewServer(api.ServerOptions{
		Service:        svc,
		Version:        buildVersion,
		MetricsPublic:  metricsPublic,
		TrustedOrigins: origins,
		Logger:         logger,
	})
	if err != nil {
		logger.Error("initialize http api failed", logging.KeyEvent, "api_init_failed", logging.KeyErr, err)
		return 1
	}

	httpSrv := &http.Server{
		Addr:              listenAddr,
		Handler:           apiSrv,
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       30 * time.Second,
		WriteTimeout:      120 * time.Second,
		IdleTimeout:       60 * time.Second,
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	probeCtx, cancelProbe := context.WithCancel(ctx)
	defer cancelProbe()
	var probeWG sync.WaitGroup
	probeWG.Go(func() {
		agg.Start(probeCtx)
	})

	errCh := make(chan error, 1)
	go func() {
		logger.Info("tsubasax-control server listening",
			logging.KeyEvent, "server_started",
			"addr", listenAddr,
			"state_file", filepath.Clean(cf.stateFile),
			"tls", tlsCert != "" && tlsKey != "",
		)
		if tlsCert != "" && tlsKey != "" {
			errCh <- httpSrv.ListenAndServeTLS(tlsCert, tlsKey)
			return
		}
		errCh <- httpSrv.ListenAndServe()
	}()

	select {
	case srvErr := <-errCh:
		cancelProbe()
		probeWG.Wait()
		if srvErr != nil && !errors.Is(srvErr, http.ErrServerClosed) {
			logger.Error("http server exited with error", logging.KeyEvent, "server_failed", logging.KeyErr, srvErr)
			return 1
		}
		return 0
	case <-ctx.Done():
		svc.SetReady(false)
		cancelProbe()
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		if serr := httpSrv.Shutdown(shutdownCtx); serr != nil {
			probeWG.Wait()
			logger.Error("graceful shutdown failed", logging.KeyEvent, "shutdown_failed", logging.KeyErr, serr)
			return 1
		}
		probeWG.Wait()
		logger.Info("tsubasax-control stopped cleanly", logging.KeyEvent, "server_stopped")
		return 0
	}
}

func cmdToken(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		fmt.Fprintln(stderr, "Usage: tsubasax-control token <create|list|revoke> [flags]")
		return 2
	}
	sub := args[0]
	fs := flag.NewFlagSet("token "+sub, flag.ContinueOnError)
	fs.SetOutput(stderr)
	var cf commonFlags
	registerCommonFlags(fs, &cf)

	var (
		name string
		role string
	)
	fs.StringVar(&name, "name", "", "token display name")
	fs.StringVar(&role, "role", string(model.RoleAdmin), "token role (admin|readonly)")
	if err := fs.Parse(args[1:]); err != nil {
		return 2
	}

	logger, err := initLogger(cf, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}
	st, err := store.OpenJSON(cf.stateFile, nil)
	if err != nil {
		logger.Error("open state store failed", logging.KeyEvent, "store_open_failed", logging.KeyErr, err)
		return 1
	}
	svc, err := service.New(service.Options{Store: st, Logger: logger})
	if err != nil {
		logger.Error("init service failed", logging.KeyEvent, "service_init_failed", logging.KeyErr, err)
		return 1
	}

	switch sub {
	case "create":
		if name == "" {
			fmt.Fprintln(stderr, "missing required --name")
			return 2
		}
		created, cerr := svc.CreateAPIToken(service.CreateAPITokenRequest{
			Name: name,
			Role: model.Role(role),
		})
		if cerr != nil {
			logger.Error("create token failed", logging.KeyEvent, "token_create_failed", logging.KeyErr, cerr)
			return 1
		}
		if cf.asJSON {
			return writeJSON(stdout, created)
		}
		fmt.Fprintf(stdout, "ID:    %s\nRole:  %s\nToken: %s\n", created.Token.ID, created.Token.Role, created.Plaintext)
		return 0
	case "list":
		tokens := svc.ListAPITokens()
		if cf.asJSON {
			return writeJSON(stdout, tokens)
		}
		for _, t := range tokens {
			state := "active"
			if t.Revoked {
				state = "revoked"
			}
			fmt.Fprintf(stdout, "%-18s %-20s %-10s %s\n", t.ID, t.Name, t.Role, state)
		}
		return 0
	case "revoke":
		if fs.NArg() != 1 {
			fmt.Fprintln(stderr, "Usage: tsubasax-control token revoke [flags] <token-id>")
			return 2
		}
		if rerr := svc.RevokeAPIToken(fs.Arg(0)); rerr != nil {
			logger.Error("revoke token failed", logging.KeyEvent, "token_revoke_failed", logging.KeyErr, rerr)
			return 1
		}
		if cf.asJSON {
			return writeJSON(stdout, map[string]any{"id": fs.Arg(0), "revoked": true})
		}
		fmt.Fprintf(stdout, "Revoked token %s\n", fs.Arg(0))
		return 0
	default:
		fmt.Fprintf(stderr, "unknown token subcommand %q\n", sub)
		return 2
	}
}

func cmdHealthcheck(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("healthcheck", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var (
		urlStr  string
		timeout time.Duration
	)
	fs.StringVar(&urlStr, "url", envOr("TSUBASAX_CONTROL_HEALTHCHECK_URL", "http://127.0.0.1:8080/readyz"), "readiness probe URL")
	fs.DurationVar(&timeout, "timeout", 5*time.Second, "HTTP probe timeout")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, urlStr, nil)
	if err != nil {
		fmt.Fprintf(stderr, "invalid healthcheck url: %v\n", err)
		return 1
	}
	client := &http.Client{Timeout: timeout}
	resp, err := client.Do(req)
	if err != nil {
		fmt.Fprintf(stderr, "healthcheck request failed: %v\n", err)
		return 1
	}
	defer func() { _ = resp.Body.Close() }()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
	if resp.StatusCode != http.StatusOK {
		fmt.Fprintf(stderr, "healthcheck returned HTTP %d\n", resp.StatusCode)
		return 1
	}
	fmt.Fprintln(stdout, "ok")
	return 0
}

func cmdVersion(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("version", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var asJSON bool
	fs.BoolVar(&asJSON, "json", false, "output machine-readable JSON")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if asJSON {
		return writeJSON(stdout, map[string]string{
			"component": "tsubasax-control",
			"version":   buildVersion,
			"commit":    buildCommit,
		})
	}
	fmt.Fprintf(stdout, "tsubasax-control %s (%s)\n", buildVersion, buildCommit)
	return 0
}

func hasActiveAdminToken(st model.State) bool {
	now := time.Now().UTC()
	for _, t := range st.APITokens {
		if t.Role == model.RoleAdmin && !t.Revoked && (t.ExpiresAt.IsZero() || now.Before(t.ExpiresAt)) {
			return true
		}
	}
	return false
}

func writeJSON(w io.Writer, v any) int {
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	if err := enc.Encode(v); err != nil {
		return 1
	}
	return 0
}

func envOr(key, fallback string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return fallback
}

func envBool(key string) bool {
	return envBoolDefault(key, false)
}

func envBoolDefault(key string, fallback bool) bool {
	v := strings.ToLower(strings.TrimSpace(os.Getenv(key)))
	if v == "" {
		return fallback
	}
	return v == "1" || v == "true" || v == "yes"
}
