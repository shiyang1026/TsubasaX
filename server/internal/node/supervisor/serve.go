package supervisor

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
	"github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/fallback"
	"github.com/shiyang1026/TsubasaX/server/internal/node/netops"
	"github.com/shiyang1026/TsubasaX/server/internal/node/system"
	"github.com/shiyang1026/TsubasaX/server/internal/node/tlsutil"
)

const (
	defaultRenewCheckInterval = 12 * time.Hour
	defaultPeersPollInterval  = 3 * time.Second
	defaultGracefulStopWait   = 15 * time.Second
)

type Options struct {
	Paths              config.Paths
	Runner             system.Runner
	Logger             *slog.Logger
	ChildStdout        io.Writer
	ChildStderr        io.Writer
	RenewCheckInterval time.Duration
	SkipIPForwardCheck bool
	SkipNFTables       bool
	SkipFallback       bool
	FallbackListenAddr string
	RenewHook          func(ctx context.Context, cfg config.NodeConfig, paths config.Paths) (bool, tlsutil.CertInfo, error)
}

type pauseRequest struct {
	paused chan struct{}
	resume chan struct{}
}

type fallbackController struct {
	srv        *fallback.Server
	peersPath  string
	logger     *slog.Logger
	pauseReqCh chan pauseRequest
	reloadCh   chan struct{}
}

func startFallbackController(ctx context.Context, wg *sync.WaitGroup, cfg config.NodeConfig, paths config.Paths, opts Options, logger *slog.Logger) (*fallbackController, error) {
	if opts.SkipFallback || cfg.TCPPort == 0 || cfg.TLSMode == config.TLSModeNone {
		return nil, nil
	}
	listenAddr := strings.TrimSpace(opts.FallbackListenAddr)
	if listenAddr == "" {
		listenAddr = fmt.Sprintf(":%d", cfg.TCPPort)
	}
	blockedPrefixes, err := fallback.ParseBlockedPrefixes(cfg.TunCIDR, cfg.TunCIDR6)
	if err != nil {
		return nil, fmt.Errorf("parse fallback blocked prefixes: %w", err)
	}
	srv, err := fallback.New(fallback.Config{
		ListenAddr:      listenAddr,
		CertPath:        paths.CertPath(),
		KeyPath:         paths.KeyPath(),
		PeersPath:       paths.PeersTOMLPath(),
		BlockedPrefixes: blockedPrefixes,
		Logger:          logger,
	})
	if err != nil {
		return nil, err
	}
	ctrl := &fallbackController{
		srv:        srv,
		peersPath:  paths.PeersTOMLPath(),
		logger:     logger,
		pauseReqCh: make(chan pauseRequest),
		reloadCh:   make(chan struct{}, 1),
	}

	wg.Go(func() {
		ctrl.run(ctx)
	})
	wg.Go(func() {
		ctrl.watchPeers(ctx)
	})
	return ctrl, nil
}

func (c *fallbackController) run(ctx context.Context) {
	for {
		if ctx.Err() != nil {
			return
		}
		runCtx, runCancel := context.WithCancel(ctx)
		errCh := make(chan error, 1)
		go func() {
			errCh <- c.srv.ListenAndServe(runCtx)
		}()

		select {
		case <-ctx.Done():
			runCancel()
			if stopErr := <-errCh; stopErr != nil {
				c.logger.Debug("fallback server exited during shutdown", logging.KeyErr, stopErr)
			}
			return
		case req := <-c.pauseReqCh:
			runCancel()
			if stopErr := <-errCh; stopErr != nil {
				c.logger.Debug("fallback server exited during pause", logging.KeyErr, stopErr)
			}
			close(req.paused)
			select {
			case <-req.resume:
				if cerr := c.srv.ReloadCert(); cerr != nil {
					c.logger.Warn("reload fallback tls certificate after resume failed",
						logging.KeyEvent, "fallback_cert_reload_failed",
						logging.KeyErr, cerr,
					)
				}
				continue
			case <-ctx.Done():
				return
			}
		case err := <-errCh:
			runCancel()
			if ctx.Err() != nil {
				return
			}
			if err != nil {
				c.logger.Error("in-process anytls fallback server exited; retrying",
					logging.KeyEvent, "fallback_supervisor_restart",
					logging.KeyErr, err,
				)
				timer := time.NewTimer(2 * time.Second)
				select {
				case <-timer.C:
				case <-ctx.Done():
					timer.Stop()
					return
				}
			}
		}
	}
}

func (c *fallbackController) watchPeers(ctx context.Context) {
	var lastMod time.Time
	var lastSize int64
	if info, err := os.Stat(c.peersPath); err == nil {
		lastMod = info.ModTime()
		lastSize = info.Size()
	}

	var hupCh chan os.Signal
	if sigs := fallback.ReloadSignals(); len(sigs) > 0 {
		hupCh = make(chan os.Signal, 2)
		signal.Notify(hupCh, sigs...)
		defer signal.Stop(hupCh)
	}

	ticker := time.NewTicker(defaultPeersPollInterval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-hupCh:
			_, _ = c.srv.ReloadPeers()
			_ = c.srv.ReloadCert()
		case <-c.reloadCh:
			_, _ = c.srv.ReloadPeers()
			_ = c.srv.ReloadCert()
		case <-ticker.C:
			info, err := os.Stat(c.peersPath)
			if err != nil {
				continue
			}
			if info.ModTime().Equal(lastMod) && info.Size() == lastSize {
				continue
			}
			if _, rerr := c.srv.ReloadPeers(); rerr == nil {
				lastMod = info.ModTime()
				lastSize = info.Size()
			}
		}
	}
}

func (c *fallbackController) reloadCert() {
	if c == nil {
		return
	}
	select {
	case c.reloadCh <- struct{}{}:
	default:
	}
}

func Run(ctx context.Context, opts Options) error {
	paths := opts.Paths.Normalized()
	logger := opts.Logger
	if logger == nil {
		logger = slog.Default()
	}
	runner := opts.Runner
	if runner == nil {
		runner = system.OSRunner{}
	}
	if opts.ChildStdout == nil {
		opts.ChildStdout = os.Stdout
	}
	if opts.ChildStderr == nil {
		opts.ChildStderr = os.Stderr
	}
	if opts.RenewCheckInterval <= 0 {
		opts.RenewCheckInterval = defaultRenewCheckInterval
	}

	cfg, err := config.Load(paths.NodeJSONPath())
	if err != nil {
		return fmt.Errorf("load node config (run `tsubasax-node install --mode docker` first): %w", err)
	}

	if !opts.SkipIPForwardCheck {
		fwd, ferr := netops.ReadIPForwardEnabled()
		if ferr != nil {
			logger.Warn("unable to verify host net.ipv4.ip_forward",
				logging.KeyEvent, "ip_forward_check_failed",
				logging.KeyErr, ferr,
			)
		} else if !fwd {
			return errors.New("host kernel net.ipv4.ip_forward is disabled; enable it on the host via `sysctl -w net.ipv4.ip_forward=1` before running the container")
		}
	}

	if !opts.SkipNFTables {
		rules, rerr := netops.RenderNFTablesWithOptions(cfg, netops.NFTablesRenderOptions{Logger: logger})
		if rerr != nil {
			return rerr
		}
		if werr := system.WriteFileAtomic(paths.NFTablesPath(), []byte(rules), 0o644); werr != nil {
			return werr
		}
		applyRes, aerr := netops.ApplyNFTablesWithFallback(ctx, runner, paths.NFTablesPath(), cfg, logger)
		if aerr != nil {
			return aerr
		}
		logger.Info("applied isolated nftables table for container supervisor",
			logging.KeyEvent, "nftables_applied",
			"table", netops.NFTTableName,
			"hop_range", cfg.HopRange.String(),
			"firewall_delegated", applyRes.FirewallDelegated,
			"udp_flood_guard", applyRes.UDPFloodGuardActive,
			"free_port_fallback", applyRes.FreePortFallbackActive,
			"open_nat", applyRes.OpenNATActive,
			"source_port_isolation", applyRes.SourcePortIsolationActive,
			"confused_tcp_guard", applyRes.ConfusedTCPGuardActive,
			"degraded_features", applyRes.DegradedFeatures,
		)
		defer func() {
			cleanCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
			defer cancel()
			if rerr := netops.RemoveNFTables(cleanCtx, runner); rerr != nil {
				logger.Warn("failed to remove nftables table on exit",
					logging.KeyEvent, "nftables_cleanup_failed",
					logging.KeyErr, rerr,
				)
			}
		}()
	}

	sigCtx, stopSig := signal.NotifyContext(ctx, os.Interrupt, syscall.SIGTERM)
	defer stopSig()

	var (
		cfgMu      sync.Mutex
		bgWG       sync.WaitGroup
		pauseReqCh = make(chan pauseRequest)
		restartCh  = make(chan struct{}, 1)
		bgStopCh   = make(chan struct{})
	)
	fbCtrl, err := startFallbackController(sigCtx, &bgWG, cfg, paths, opts, logger)
	if err != nil {
		return fmt.Errorf("start anytls fallback controller: %w", err)
	}
	defer func() {
		stopSig()
		close(bgStopCh)
		bgWG.Wait()
	}()

	if site := strings.TrimSpace(cfg.LookSite); site != "" {
		transport := cfg.EffectiveWireTransport()
		allowOverride := cfg.AllowSharedCDNLookSite
		bgWG.Go(func() {
			host, _, serr := net.SplitHostPort(site)
			if serr != nil {
				return
			}
			addrs, rerr := netops.ResolveHostIPs(sigCtx, host)
			if rerr != nil {
				return
			}
			if match, ok := netops.FindSharedCDN(addrs); ok {
				logger.Warn("configured look_site resolves to shared multi-tenant CDN; unauthenticated probes may be abused as an open reverse proxy (ProxyIP)",
					logging.KeyEvent, "look_site_shared_cdn_warning",
					"transport", transport,
					"look_site", site,
					"cdn_provider", match.Provider,
					"resolved_ip", match.Addr.String(),
					"matched_prefix", match.Prefix.String(),
					"allow_override", allowOverride,
				)
			}
		})
	}

	if cfg.TLSMode == config.TLSModeACME {
		fbPauseCh := pauseReqCh
		if fbCtrl != nil {
			fbPauseCh = fbCtrl.pauseReqCh
		}
		bgWG.Go(func() {
			runRenewalLoop(sigCtx, bgStopCh, opts, paths, logger, &cfgMu, &cfg, fbPauseCh, restartCh, fbCtrl)
		})
	}

	for {
		if sigCtx.Err() != nil {
			return nil
		}

		cfgMu.Lock()
		tsBin := cfg.TsubasaBin
		goGC := cfg.EffectiveGoGC()
		goMemLimit := cfg.GoMemLimit
		udpPort := cfg.UDPPort
		udpPortEnd := cfg.EffectiveUDPPortEnd()
		tcpPort := cfg.TCPPort
		controlSocket := strings.TrimSpace(cfg.ControlSocket)
		meshDir := strings.TrimSpace(cfg.MeshDir)
		cfgMu.Unlock()

		if controlSocket != "" {
			if mkErr := os.MkdirAll(filepath.Dir(controlSocket), 0o750); mkErr != nil {
				logger.Warn("prepare control socket directory failed",
					logging.KeyEvent, "control_socket_dir_failed",
					"dir", filepath.Dir(controlSocket),
					logging.KeyErr, mkErr,
				)
			}
		}
		if meshDir != "" {
			if mkErr := system.EnsureDir(meshDir, 0o700); mkErr != nil {
				return fmt.Errorf("prepare mesh directory %s: %w", meshDir, mkErr)
			}
		}

		cmd := exec.Command(tsBin, "-config", paths.ServerTOMLPath())
		cmd.Stdout = opts.ChildStdout
		cmd.Stderr = opts.ChildStderr
		cmd.Env = append(os.Environ(), "GOGC="+strconv.Itoa(goGC))
		if goMemLimit != "" {
			cmd.Env = append(cmd.Env, "GOMEMLIMIT="+goMemLimit)
		}

		if err := cmd.Start(); err != nil {
			return fmt.Errorf("start %s: %w", tsBin, err)
		}

		logger.Info("tsubasa-tun child process started",
			logging.KeyEvent, "child_started",
			"pid", cmd.Process.Pid,
			"udp_port", udpPort,
			"udp_port_end", udpPortEnd,
			"tcp_port", tcpPort,
		)

		waitCh := make(chan error, 1)
		go func() {
			waitCh <- cmd.Wait()
		}()

		select {
		case <-sigCtx.Done():
			waitErr := stopProcessGracefully(cmd, waitCh)
			logger.Info("supervisor stopped cleanly",
				logging.KeyEvent, "supervisor_stopped",
				logging.KeyErr, waitErr,
			)
			return nil

		case req := <-pauseReqCh:
			// Confirm child has exited and released port 443 before handing off to ACME solver.
			_ = stopProcessGracefully(cmd, waitCh)
			close(req.paused)
			select {
			case <-req.resume:
				logger.Info("resuming tsubasa-tun after paused maintenance window",
					logging.KeyEvent, "child_resuming",
				)
				continue
			case <-sigCtx.Done():
				return nil
			}

		case <-restartCh:
			_ = stopProcessGracefully(cmd, waitCh)
			logger.Info("restarting tsubasa-tun child process after reload",
				logging.KeyEvent, "child_restarting",
			)
			continue

		case waitErr := <-waitCh:
			if sigCtx.Err() != nil {
				return nil
			}
			if waitErr != nil {
				return fmt.Errorf("tsubasa-tun exited unexpectedly: %w", waitErr)
			}
			return nil
		}
	}
}

func stopProcessGracefully(cmd *exec.Cmd, waitCh <-chan error) error {
	if cmd != nil && cmd.Process != nil {
		if err := cmd.Process.Signal(syscall.SIGTERM); err != nil {
			_ = cmd.Process.Kill()
			return <-waitCh
		}
	}
	select {
	case err := <-waitCh:
		return err
	case <-time.After(defaultGracefulStopWait):
		if cmd != nil && cmd.Process != nil {
			_ = cmd.Process.Kill()
		}
		return <-waitCh
	}
}

func runRenewalLoop(
	ctx context.Context,
	stopCh <-chan struct{},
	opts Options,
	paths config.Paths,
	logger *slog.Logger,
	cfgMu *sync.Mutex,
	cfg *config.NodeConfig,
	pauseReqCh chan<- pauseRequest,
	restartCh chan<- struct{},
	fbCtrl *fallbackController,
) {
	ticker := time.NewTicker(opts.RenewCheckInterval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-stopCh:
			return
		case <-ticker.C:
		}

		cfgMu.Lock()
		snap := *cfg
		cfgMu.Unlock()

		var (
			renewed bool
			info    tlsutil.CertInfo
			err     error
		)
		if opts.RenewHook != nil {
			if snap.ACMEChallenge == config.ACMEChallengeTLSALPN01 && snap.TCPPort == 443 {
				resume := requestChildPause(ctx, stopCh, pauseReqCh)
				if resume == nil {
					return
				}
				renewed, info, err = opts.RenewHook(ctx, snap, paths)
				resume()
			} else {
				renewed, info, err = opts.RenewHook(ctx, snap, paths)
				if err == nil && renewed {
					if fbCtrl != nil {
						fbCtrl.reloadCert()
					} else {
						select {
						case restartCh <- struct{}{}:
						default:
						}
					}
				}
			}
		} else {
			needs, _, nerr := tlsutil.NeedsRenewal(paths.CertPath(), paths.KeyPath(), tlsutil.DefaultRenewBefore, time.Now().UTC())
			if nerr != nil {
				logger.Warn("certificate renewal check error",
					logging.KeyEvent, "cert_check_failed",
					logging.KeyErr, nerr,
				)
			}
			if !needs {
				continue
			}

			unlock, lerr := system.LockFile(paths.ACMELockPath())
			if lerr != nil {
				logger.Error("acquire acme lock failed", logging.KeyEvent, "cert_lock_failed", logging.KeyErr, lerr)
				continue
			}

			var resume func()
			if snap.ACMEChallenge == config.ACMEChallengeTLSALPN01 && snap.TCPPort == 443 {
				resume = requestChildPause(ctx, stopCh, pauseReqCh)
				if resume == nil {
					_ = unlock()
					return
				}
			}

			info, err = tlsutil.ObtainACMECert(ctx, tlsutil.ACMEConfig{
				Domain:         snap.Domain,
				Email:          snap.ACMEEmail,
				Challenge:      snap.ACMEChallenge,
				DirectoryURL:   snap.ACMEDirectory,
				AccountKeyPath: paths.ACMEAccountKeyPath(),
				CertPath:       paths.CertPath(),
				KeyPath:        paths.KeyPath(),
			})
			renewed = err == nil

			if resume != nil {
				resume()
			} else if renewed {
				if fbCtrl != nil {
					fbCtrl.reloadCert()
				} else {
					select {
					case restartCh <- struct{}{}:
					default:
					}
				}
			}
			_ = unlock()
		}

		if err != nil {
			logger.Error("scheduled ACME certificate renewal failed",
				logging.KeyEvent, "cert_renew_failed",
				logging.KeyErr, err,
			)
			continue
		}
		if !renewed {
			continue
		}

		cfgMu.Lock()
		cfg.TLSPin = info.SHA256Pin
		cfg.UpdatedAt = time.Now().UTC()
		updated := *cfg
		cfgMu.Unlock()

		if serr := config.Save(paths.NodeJSONPath(), updated); serr != nil {
			logger.Warn("persist renewed certificate metadata failed",
				logging.KeyEvent, "cert_metadata_save_failed",
				logging.KeyErr, serr,
			)
		}
		logger.Info("ACME certificate renewed in supervisor",
			logging.KeyEvent, "cert_renew_succeeded",
			"not_after", info.NotAfter.Format(time.RFC3339),
		)
	}
}

func requestChildPause(ctx context.Context, stopCh <-chan struct{}, pauseReqCh chan<- pauseRequest) func() {
	req := pauseRequest{
		paused: make(chan struct{}),
		resume: make(chan struct{}),
	}
	select {
	case pauseReqCh <- req:
	case <-ctx.Done():
		return nil
	case <-stopCh:
		return nil
	}
	select {
	case <-req.paused:
	case <-ctx.Done():
		return nil
	case <-stopCh:
		return nil
	}
	var once sync.Once
	return func() {
		once.Do(func() {
			close(req.resume)
		})
	}
}
