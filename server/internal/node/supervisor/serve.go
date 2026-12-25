package supervisor

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"os/exec"
	"os/signal"
	"sync"
	"syscall"
	"time"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
	"github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/netops"
	"github.com/shiyang1026/TsubasaX/server/internal/node/system"
	"github.com/shiyang1026/TsubasaX/server/internal/node/tlsutil"
)

const (
	defaultRenewCheckInterval = 12 * time.Hour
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
	RenewHook          func(ctx context.Context, cfg config.NodeConfig, paths config.Paths) (bool, tlsutil.CertInfo, error)
}

type pauseRequest struct {
	paused chan struct{}
	resume chan struct{}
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
		rules, rerr := netops.RenderNFTables(cfg)
		if rerr != nil {
			return rerr
		}
		if werr := system.WriteFileAtomic(paths.NFTablesPath(), []byte(rules), 0o644); werr != nil {
			return werr
		}
		if aerr := netops.ApplyNFTables(ctx, runner, paths.NFTablesPath()); aerr != nil {
			return aerr
		}
		logger.Info("applied isolated nftables table for container supervisor",
			logging.KeyEvent, "nftables_applied",
			"table", netops.NFTTableName,
			"hop_range", cfg.HopRange.String(),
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
	defer func() {
		close(bgStopCh)
		bgWG.Wait()
	}()

	if cfg.TLSMode == config.TLSModeACME {
		bgWG.Go(func() {
			runRenewalLoop(sigCtx, bgStopCh, opts, paths, logger, &cfgMu, &cfg, pauseReqCh, restartCh)
		})
	}

	for {
		if sigCtx.Err() != nil {
			return nil
		}

		cfgMu.Lock()
		tsBin := cfg.TsubasaBin
		goMemLimit := cfg.GoMemLimit
		udpPort := cfg.UDPPort
		tcpPort := cfg.TCPPort
		cfgMu.Unlock()

		cmd := exec.Command(tsBin, "-config", paths.ServerTOMLPath())
		cmd.Stdout = opts.ChildStdout
		cmd.Stderr = opts.ChildStderr
		cmd.Env = append(os.Environ(), "GOGC=75")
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
					select {
					case restartCh <- struct{}{}:
					default:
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
				select {
				case restartCh <- struct{}{}:
				default:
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
