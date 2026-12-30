package app

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
	"github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/link"
	"github.com/shiyang1026/TsubasaX/server/internal/node/netops"
	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
	"github.com/shiyang1026/TsubasaX/server/internal/node/system"
	"github.com/shiyang1026/TsubasaX/server/internal/node/tlsutil"
)

const (
	DefaultLicenseDir            = "/usr/share/licenses/tsubasax-node"
	DefaultReleaseRepo           = "shiyang1026/TsubasaX"
	defaultRestartVerifyDelay    = 1500 * time.Millisecond
	defaultHotReloadVerifyWindow = 12 * time.Second
	defaultHotReloadPollInterval = 200 * time.Millisecond
	minRecommendedRmemMax        = 4 * 1024 * 1024
	recommendedRmemMax           = 8 * 1024 * 1024
)

type App struct {
	Paths                 config.Paths
	SystemdDir            string
	SysctlPath            string
	ModulesLoadPath       string
	LicenseDir            string
	NodeBin               string
	Runner                system.Runner
	HTTPClient            *http.Client
	Logger                *slog.Logger
	Now                   func() time.Time
	Hostname              func() (string, error)
	TotalRAMBytes         func() uint64
	BBRAvailable          func() bool
	TryLoadBBR            func(context.Context) bool
	CurrentSysctl         func() netops.SysctlSnapshot
	ReadRmemMax           func() (int, error)
	TunDevicePath         string
	ACMEHTTPAddr          string
	ACMETLSAddr           string
	RestartVerifyDelay    time.Duration
	HotReloadVerifyWindow time.Duration
	HotReloadPollInterval time.Duration
	SkipBinaryVerify      bool
	CheckPortAvailable    func(ctx context.Context, proto string, port uint16, allowedPID int) error
	CheckLookSite         func(ctx context.Context, target string) error
	ResolveLookSiteIPs    func(ctx context.Context, host string) ([]netip.Addr, error)
	CheckFakeTCPCap       func(pid int) (hasCap bool, supported bool, err error)
}

func New(paths config.Paths, logger *slog.Logger) *App {
	if logger == nil {
		logger = slog.Default()
	}
	a := &App{
		Paths:                 paths.Normalized(),
		SystemdDir:            system.DefaultSystemdDir,
		SysctlPath:            netops.DefaultSysctlPath,
		ModulesLoadPath:       netops.DefaultModulesLoadPath,
		LicenseDir:            DefaultLicenseDir,
		NodeBin:               config.DefaultNodeBin,
		Runner:                system.OSRunner{},
		HTTPClient:            &http.Client{Timeout: 60 * time.Second},
		Logger:                logger,
		Now:                   func() time.Time { return time.Now().UTC() },
		Hostname:              os.Hostname,
		TotalRAMBytes:         netops.ReadHostTotalMemoryBytes,
		BBRAvailable:          netops.DetectBBRAvailable,
		CurrentSysctl:         netops.ReadCurrentSysctl,
		ReadRmemMax:           netops.ReadRmemMax,
		TunDevicePath:         "/dev/net/tun",
		RestartVerifyDelay:    defaultRestartVerifyDelay,
		HotReloadVerifyWindow: defaultHotReloadVerifyWindow,
		HotReloadPollInterval: defaultHotReloadPollInterval,
	}
	a.TryLoadBBR = func(ctx context.Context) bool {
		return netops.LoadBBRModule(ctx, a.Runner)
	}
	a.CheckPortAvailable = func(ctx context.Context, proto string, port uint16, allowedPID int) error {
		return netops.CheckPortAvailable(ctx, a.Runner, proto, port, allowedPID)
	}
	a.CheckLookSite = defaultCheckLookSite
	a.ResolveLookSiteIPs = netops.ResolveHostIPs
	a.CheckFakeTCPCap = defaultCheckFakeTCPCap
	return a
}

func (a *App) now() time.Time {
	if a.Now != nil {
		return a.Now().UTC()
	}
	return time.Now().UTC()
}

func (a *App) logger() *slog.Logger {
	if a.Logger != nil {
		return a.Logger
	}
	return slog.Default()
}

func (a *App) paths() config.Paths {
	return a.Paths.Normalized()
}

func fallbackEnabled(cfg config.NodeConfig) bool {
	return cfg.TCPPort > 0 && cfg.TLSMode != config.TLSModeNone
}

func (a *App) peerStore(cfg config.NodeConfig) *peers.Store {
	p := a.paths()
	return &peers.Store{
		Path:           p.PeersTOMLPath(),
		LockPath:       p.PeersLockPath(),
		ServerTunCIDR:  cfg.TunCIDR,
		ServerTunCIDR6: cfg.TunCIDR6,
	}
}

type InstallOptions struct {
	NodeName               string
	DeployMode             string
	PublicHost             string
	Domain                 string
	SNI                    string
	UDPPort                uint16
	UDPPortEnd             uint16
	TCPPort                uint16
	HopRange               string
	TunName                string
	TunCIDR                string
	TunCIDR6               string
	TunMTU                 int
	Obfs                   bool
	ObfsPrefix             string
	Transport              string
	Look                   string
	LookSite               string
	AllowSharedCDNLookSite bool
	CarryListen            string
	CarryPassword          string
	ClientToClient         bool
	NoTailRepair           bool
	Also                   []string
	FEC                    bool
	HARQ                   bool
	Streams                bool
	IdleTimeout            string
	MaxRate                string
	ACMEEmail              string
	ACMEChallenge          string
	ACMEDirectory          string
	ExternalInterface      string
	TsubasaBin             string
	MeshDir                string
	MeshOut                string
	MeshDirSet             bool
	MeshOutSet             bool
	UDPFloodGuard          *bool
	FreePortFallback       bool
	OpenNAT                bool
	UDPFloodGuardSet       bool
	FreePortFallbackSet    bool
	OpenNATSet             bool
	InitialPeerName        string
	InitialPassword        string
	PreserveExistingPeers  bool
	SkipSysctl             bool
	SkipNFTables           bool
	SkipFirewall           bool
	DryRun                 bool
}

type InstallResult struct {
	Config    config.NodeConfig `json:"config"`
	ShareLink link.ShareLink    `json:"share_link"`
	CertInfo  *tlsutil.CertInfo `json:"cert_info,omitempty"`
	DryRun    bool              `json:"dry_run"`
}

func (a *App) Install(ctx context.Context, opts InstallOptions) (InstallResult, error) {
	cfg, err := a.buildInstallConfig(ctx, opts)
	if err != nil {
		return InstallResult{}, err
	}
	if err = cfg.Validate(); err != nil {
		return InstallResult{}, err
	}

	peerName := strings.TrimSpace(opts.InitialPeerName)
	if peerName == "" {
		peerName = config.DefaultPeerName
	}
	if err = peers.ValidateName(peerName); err != nil {
		return InstallResult{}, err
	}

	if strings.TrimSpace(cfg.LookSite) != "" {
		if opts.AllowSharedCDNLookSite {
			a.logger().Warn("shared-CDN look-site safety guard bypassed by operator flag",
				logging.KeyEvent, "look_site_shared_cdn_override",
				"transport", cfg.EffectiveWireTransport(),
				"look_site", cfg.LookSite,
			)
		} else {
			match, rerr := a.checkLookSiteSharedCDN(ctx, cfg)
			if rerr != nil {
				return InstallResult{}, fmt.Errorf("resolve look-site %q for shared-CDN safety check: %w (pass --allow-shared-cdn-look-site to override)", cfg.LookSite, rerr)
			}
			if match != nil {
				a.logger().Warn("blocked look-site pointing to shared multi-tenant CDN",
					logging.KeyEvent, "look_site_shared_cdn_blocked",
					"transport", cfg.EffectiveWireTransport(),
					"look_site", cfg.LookSite,
					"cdn_provider", match.Provider,
					"resolved_ip", match.Addr.String(),
					"matched_prefix", match.Prefix.String(),
				)
				return InstallResult{}, fmt.Errorf(
					"look-site %q resolves to %s shared CDN IP %s (%s); under transport=%s, tsubasa-tun forwards unauthenticated TCP/QUIC probes directly to look-site without SNI verification, exposing this node as an open %s reverse proxy (ProxyIP); use a self-hosted static HTTPS site on your own domain with strict SNI rejection, a single-tenant origin, or pass --allow-shared-cdn-look-site if you explicitly accept this risk",
					cfg.LookSite, match.Provider, match.Addr, match.Prefix, cfg.EffectiveWireTransport(), match.Provider,
				)
			}
		}
	}

	if opts.DryRun {
		pw := opts.InitialPassword
		if pw == "" {
			pw = "<generated-on-install>"
		}
		if cfg.TLSMode == config.TLSModeSelfSigned && cfg.TLSPin == "" {
			cfg.TLSPin = strings.Repeat("0", 64)
		}
		sh, berr := link.BuildWithOptions(cfg, peers.Peer{Name: peerName, Password: pw}, link.BuildOptions{Logger: a.logger()})
		if berr != nil {
			return InstallResult{}, berr
		}
		return InstallResult{Config: cfg, ShareLink: sh, DryRun: true}, nil
	}

	p := a.paths()
	prevCfg, prevCfgErr := config.Load(p.NodeJSONPath())
	var inheritedFirewallRules []config.ManagedFirewallRule
	if prevCfgErr == nil {
		if !prevCfg.CreatedAt.IsZero() {
			cfg.CreatedAt = prevCfg.CreatedAt
		}
		if opts.PreserveExistingPeers {
			// Preserve node-local Mesh settings across control-plane config reconciliation
			// unless the caller explicitly passed --mesh-dir / --mesh-out.
			if !opts.MeshDirSet && opts.MeshDir == "" && prevCfg.MeshDir != "" {
				cfg.MeshDir = prevCfg.MeshDir
				if !opts.MeshOutSet && opts.MeshOut == "" {
					cfg.MeshOut = prevCfg.MeshOut
				}
			} else if cfg.MeshDir != "" && !opts.MeshOutSet && opts.MeshOut == "" && prevCfg.MeshDir == cfg.MeshDir {
				cfg.MeshOut = prevCfg.MeshOut
			}
			if !opts.UDPFloodGuardSet && opts.UDPFloodGuard == nil && prevCfg.UDPFloodGuard != nil {
				v := *prevCfg.UDPFloodGuard
				cfg.UDPFloodGuard = &v
			}
			if !opts.FreePortFallbackSet && !opts.FreePortFallback && prevCfg.FreePortFallback {
				cfg.FreePortFallback = prevCfg.FreePortFallback
			}
			if !opts.OpenNATSet && !opts.OpenNAT && prevCfg.OpenNAT {
				cfg.OpenNAT = prevCfg.OpenNAT
			}
			if verr := cfg.Validate(); verr != nil {
				return InstallResult{}, verr
			}
		}
		if opts.SkipFirewall {
			// Preserve existing firewall ownership records when reinstalling with --skip-firewall.
			cfg.FirewallBackend = prevCfg.FirewallBackend
			cfg.FirewallRulesTracked = prevCfg.FirewallRulesTracked
			cfg.ManagedFirewallRules = prevCfg.ManagedFirewallRules
		} else if prevCfg.FirewallBackend == cfg.FirewallBackend {
			inheritedFirewallRules = prevCfg.ManagedFirewallRules
		}
	}

	var (
		wasActive    bool
		fbWasActive  bool
		nftWasActive bool
		hadNFTTable  bool
	)
	if cfg.DeployMode == config.DeployModeSystemd {
		var (
			udpAllowedPID       int
			tcpAllowedPID       int
			fallbackStoppingPID int
		)
		if a.Runner != nil {
			_, wasActive = system.SystemctlIsActive(ctx, a.Runner, system.UnitMainService)
			_, fbWasActive = system.SystemctlIsActive(ctx, a.Runner, system.UnitFallbackService)
			_, nftWasActive = system.SystemctlIsActive(ctx, a.Runner, system.UnitNFTService)
			if exists, herr := netops.HasNFTablesTable(ctx, a.Runner); herr == nil {
				hadNFTTable = exists
			}
			if wasActive {
				udpAllowedPID = system.SystemctlMainPID(ctx, a.Runner, system.UnitMainService)
			}
			if fbWasActive {
				tcpAllowedPID = system.SystemctlMainPID(ctx, a.Runner, system.UnitFallbackService)
				if !fallbackEnabled(cfg) {
					fallbackStoppingPID = tcpAllowedPID
				}
			} else if wasActive {
				// Allow upgrading from legacy pre-v312 installs where tsubasa-tun held the TCP port.
				tcpAllowedPID = udpAllowedPID
			}
		}
		if err = a.preflightInstallPorts(ctx, cfg, udpAllowedPID, tcpAllowedPID, fallbackStoppingPID); err != nil {
			return InstallResult{}, err
		}
	}

	tx := system.NewTransaction(a.logger())
	committed := false
	defer func() {
		if !committed {
			if rbErr := tx.Rollback(); rbErr != nil {
				a.logger().Error("install rollback completed with errors",
					logging.KeyEvent, "install_rollback_error",
					logging.KeyErr, rbErr,
				)
			}
		}
	}()

	// Register bottom-of-stack rollbacks BEFORE mutating any file/unit so LIFO rollback
	// restores previous configs, units, and daemon-reload first, then reloads the prior
	// nftables rules and restarts the previously active services last.
	var fbDisabledDuringInstall bool
	if cfg.DeployMode == config.DeployModeSystemd && a.Runner != nil {
		if fbWasActive {
			tx.AddRollback("restart_previous_fallback_service", func() error {
				cleanCtx := context.WithoutCancel(ctx)
				if fbDisabledDuringInstall {
					if eerr := system.SystemctlEnableNow(cleanCtx, a.Runner, system.UnitFallbackService); eerr != nil {
						return eerr
					}
				}
				return system.SystemctlRestart(cleanCtx, a.Runner, system.UnitFallbackService)
			})
		}
		if wasActive {
			tx.AddRollback("restart_previous_main_service", func() error {
				return system.SystemctlRestart(context.WithoutCancel(ctx), a.Runner, system.UnitMainService)
			})
		}
		if hadNFTTable {
			tx.AddRollback("restore_previous_nftables", func() error {
				cleanCtx := context.WithoutCancel(ctx)
				if fileExists(p.NFTablesPath()) {
					if aerr := netops.ApplyNFTables(cleanCtx, a.Runner, p.NFTablesPath()); aerr != nil {
						return aerr
					}
				}
				if nftWasActive {
					return system.SystemctlStart(cleanCtx, a.Runner, system.UnitNFTService)
				}
				return nil
			})
		}
	}

	// Step 1: Ensure directories exist with safe permissions.
	if derr := system.EnsureDir(p.ConfigDir, 0o755); derr != nil {
		return InstallResult{}, derr
	}
	if derr := system.EnsureDir(p.StateDir, 0o700); derr != nil {
		return InstallResult{}, derr
	}
	if cfg.MeshDir != "" {
		hadMeshDir := fileExists(cfg.MeshDir)
		if derr := system.EnsureDir(cfg.MeshDir, 0o700); derr != nil {
			return InstallResult{}, derr
		}
		if !hadMeshDir {
			meshDir := cfg.MeshDir
			tx.AddRollback("remove_mesh_dir", func() error {
				_ = os.Remove(meshDir)
				return nil
			})
		}
	}

	// Step 2: Provision or reuse TLS certificate when TCP/TLS fallback is enabled.
	var certInfo *tlsutil.CertInfo
	if cfg.TCPPort > 0 && cfg.TLSMode != config.TLSModeNone {
		info, terr := a.provisionTLS(ctx, cfg, p, opts.SkipFirewall, tx)
		if terr != nil {
			return InstallResult{}, terr
		}
		certInfo = &info
		cfg.TLSPin = info.SHA256Pin
	}

	// Step 3: Initialize or preserve peers.toml and ensure initial peer exists.
	store := a.peerStore(cfg)
	initialPeer, err := a.ensureInitialPeer(store, p, peerName, opts.InitialPassword, opts.PreserveExistingPeers, tx)
	if err != nil {
		return InstallResult{}, err
	}
	if cfg.CarryPassword != "" {
		if list, lerr := store.List(); lerr == nil {
			for _, peer := range list {
				if peer.Password == cfg.CarryPassword {
					return InstallResult{}, fmt.Errorf("carry_password must not match peer %q password", peer.Name)
				}
			}
		}
	}

	// Step 4: Render and atomically write server.toml, nftables.nft, and node.json.
	serverTOML, err := config.RenderServerTOML(cfg, p)
	if err != nil {
		return InstallResult{}, err
	}
	if werr := a.writeManagedFile(p.ServerTOMLPath(), []byte(serverTOML), 0o600, tx); werr != nil {
		return InstallResult{}, werr
	}

	nftRules, err := netops.RenderNFTablesWithOptions(cfg, netops.NFTablesRenderOptions{Logger: a.logger()})
	if err != nil {
		return InstallResult{}, err
	}
	if werr := a.writeManagedFile(p.NFTablesPath(), []byte(nftRules), 0o644, tx); werr != nil {
		return InstallResult{}, werr
	}

	// Step 5: Host-level tuning, nftables, firewall, and systemd units (systemd mode only).
	// In systemd mode node.json is persisted once inside applySystemdHostSetup after
	// firewall rule ownership is resolved so there is no redundant double write.
	if cfg.DeployMode == config.DeployModeSystemd {
		if serr := a.applySystemdHostSetup(ctx, &cfg, p, opts, inheritedFirewallRules, wasActive, fbWasActive, nftWasActive, hadNFTTable, &fbDisabledDuringInstall, tx); serr != nil {
			return InstallResult{}, serr
		}
	} else {
		if werr := a.writeManagedJSON(p.NodeJSONPath(), cfg, tx); werr != nil {
			return InstallResult{}, werr
		}
	}

	tx.Commit()
	committed = true

	if cfg.DeployMode == config.DeployModeSystemd && !opts.SkipFirewall && prevCfgErr == nil && prevCfg.FirewallRulesTracked && a.Runner != nil {
		var stale []config.ManagedFirewallRule
		if prevCfg.FirewallBackend == cfg.FirewallBackend {
			stale = staleManagedFirewallRules(prevCfg.ManagedFirewallRules, cfg.ManagedFirewallRules)
		} else {
			stale = prevCfg.ManagedFirewallRules
		}
		if len(stale) > 0 && prevCfg.FirewallBackend != "" && prevCfg.FirewallBackend != config.FirewallNone {
			if cerr := netops.ApplyFirewallCloseRules(ctx, a.Runner, prevCfg.FirewallBackend, stale); cerr != nil {
				a.logger().Warn("failed to close obsolete tsubasax-node firewall rules after reinstall",
					logging.KeyEvent, "firewall_stale_cleanup_warning",
					"backend", prevCfg.FirewallBackend,
					logging.KeyErr, cerr,
				)
			}
		}
	}

	sh, err := link.BuildWithOptions(cfg, initialPeer, link.BuildOptions{Logger: a.logger()})
	if err != nil {
		return InstallResult{}, err
	}
	a.logger().Info("tsubasax-node installed successfully",
		logging.KeyEvent, "install_succeeded",
		"mode", cfg.DeployMode,
		"udp_port", cfg.UDPPort,
		"tcp_port", cfg.TCPPort,
		"hop_range", cfg.HopRange.String(),
		"tls_mode", cfg.TLSMode,
	)
	return InstallResult{
		Config:    cfg,
		ShareLink: sh,
		CertInfo:  certInfo,
	}, nil
}

func (a *App) buildInstallConfig(ctx context.Context, opts InstallOptions) (config.NodeConfig, error) {
	cfg := config.DefaultNodeConfig()
	now := a.now()
	cfg.CreatedAt = now
	cfg.UpdatedAt = now

	if opts.NodeName != "" {
		cfg.NodeName = strings.TrimSpace(opts.NodeName)
	}
	if opts.DeployMode != "" {
		cfg.DeployMode = strings.ToLower(strings.TrimSpace(opts.DeployMode))
	}
	if opts.Domain != "" {
		cfg.Domain = strings.TrimSpace(opts.Domain)
		cfg.TLSMode = config.TLSModeACME
		if opts.PublicHost == "" {
			cfg.PublicHost = cfg.Domain
		}
		if opts.SNI == "" {
			cfg.SNI = cfg.Domain
		}
	}
	if opts.PublicHost != "" {
		cfg.PublicHost = strings.TrimSpace(opts.PublicHost)
	}
	if opts.SNI != "" {
		cfg.SNI = strings.TrimSpace(opts.SNI)
	} else if cfg.SNI == "" && cfg.TLSMode != config.TLSModeNone {
		cfg.SNI = cfg.EffectiveSNI()
	}
	if opts.UDPPort > 0 {
		cfg.UDPPort = opts.UDPPort
	}
	if opts.UDPPortEnd > 0 && opts.UDPPortEnd != cfg.UDPPort {
		cfg.UDPPortEnd = opts.UDPPortEnd
	}
	cfg.TCPPort = opts.TCPPort
	if cfg.TCPPort == 0 && cfg.Domain == "" {
		cfg.TLSMode = config.TLSModeNone
		if opts.SNI == "" {
			cfg.SNI = ""
		}
	}
	if opts.HopRange != "" {
		hr, err := config.ParseHopRange(opts.HopRange)
		if err != nil {
			return config.NodeConfig{}, err
		}
		cfg.HopRange = hr
	}
	if opts.TunName != "" {
		cfg.TunName = strings.TrimSpace(opts.TunName)
	}
	if opts.TunCIDR != "" {
		cfg.TunCIDR = strings.TrimSpace(opts.TunCIDR)
	}
	cfg.TunCIDR6 = strings.TrimSpace(opts.TunCIDR6)
	if opts.TunMTU > 0 {
		cfg.TunMTU = opts.TunMTU
	}
	cfg.Obfs = opts.Obfs
	if opts.ObfsPrefix != "" {
		cfg.ObfsPrefix = strings.TrimSpace(opts.ObfsPrefix)
	}
	if t := strings.ToLower(strings.TrimSpace(opts.Transport)); t != "" {
		cfg.WireTransport = t
	}
	cfg.Look = strings.ToLower(strings.TrimSpace(opts.Look))
	cfg.LookSite = strings.TrimSpace(opts.LookSite)
	cfg.AllowSharedCDNLookSite = opts.AllowSharedCDNLookSite
	cfg.CarryListen = strings.TrimSpace(opts.CarryListen)
	cfg.CarryPassword = opts.CarryPassword
	cfg.ClientToClient = opts.ClientToClient
	cfg.NoTailRepair = opts.NoTailRepair
	if len(opts.Also) > 0 {
		also := make([]string, 0, len(opts.Also))
		for _, entry := range opts.Also {
			if trimmed := strings.TrimSpace(entry); trimmed != "" {
				also = append(also, trimmed)
			}
		}
		cfg.Also = also
	}
	cfg.FEC = opts.FEC
	cfg.HARQ = opts.HARQ
	cfg.Streams = opts.Streams
	if opts.IdleTimeout != "" {
		cfg.IdleTimeout = strings.TrimSpace(opts.IdleTimeout)
	}
	cfg.MaxRate = strings.TrimSpace(opts.MaxRate)
	cfg.ACMEEmail = strings.TrimSpace(opts.ACMEEmail)
	if opts.ACMEChallenge != "" {
		cfg.ACMEChallenge = strings.ToLower(strings.TrimSpace(opts.ACMEChallenge))
	}
	cfg.ACMEDirectory = strings.TrimSpace(opts.ACMEDirectory)
	if opts.TsubasaBin != "" {
		cfg.TsubasaBin = strings.TrimSpace(opts.TsubasaBin)
	}
	cfg.MeshDir = strings.TrimSpace(opts.MeshDir)
	cfg.MeshOut = strings.TrimSpace(opts.MeshOut)
	if opts.UDPFloodGuard != nil {
		v := *opts.UDPFloodGuard
		cfg.UDPFloodGuard = &v
	}
	cfg.FreePortFallback = opts.FreePortFallback
	cfg.OpenNAT = opts.OpenNAT

	extIface := strings.TrimSpace(opts.ExternalInterface)
	if extIface == "" && a.Runner != nil {
		if detected, err := netops.DetectExternalInterface(ctx, a.Runner); err == nil && detected != "" {
			extIface = detected
		}
	}
	cfg.ExternalInterface = extIface

	var ramBytes uint64
	if a.TotalRAMBytes != nil {
		ramBytes = a.TotalRAMBytes()
	}
	// Do not run modprobe during config construction (--dry-run, --skip-sysctl, docker mode).
	profile := netops.ComputeTuningProfile(ramBytes, false, cfg.TunCIDR6 != "", cfg.ExternalInterface)
	cfg.GoGC = profile.GoGC
	cfg.GoMemLimit = profile.GoMemLimit
	cfg.ConnWindow = profile.ConnWindow
	cfg.ControlSocket = config.DefaultControlSocket

	if cfg.DeployMode == config.DeployModeSystemd && !opts.SkipFirewall && a.Runner != nil {
		cfg.FirewallBackend = netops.DetectFirewall(ctx, a.Runner)
	}
	return cfg, nil
}

func (a *App) provisionTLS(ctx context.Context, cfg config.NodeConfig, p config.Paths, skipFirewall bool, tx *system.Transaction) (tlsutil.CertInfo, error) {
	hadCert := fileExists(p.CertPath())
	hadKey := fileExists(p.KeyPath())
	origCert, _ := os.ReadFile(p.CertPath())
	origKey, _ := os.ReadFile(p.KeyPath())

	registerTLSRollback := func() {
		tx.AddRollback("tls_certificates", func() error {
			var errs []error
			if hadCert {
				errs = append(errs, system.WriteFileAtomic(p.CertPath(), origCert, 0o644))
			} else if err := os.Remove(p.CertPath()); err != nil && !errors.Is(err, os.ErrNotExist) {
				errs = append(errs, err)
			}
			if hadKey {
				errs = append(errs, system.WriteFileAtomic(p.KeyPath(), origKey, 0o600))
			} else if err := os.Remove(p.KeyPath()); err != nil && !errors.Is(err, os.ErrNotExist) {
				errs = append(errs, err)
			}
			return errors.Join(errs...)
		})
	}

	if cfg.TLSMode == config.TLSModeACME {
		addr, chalPort := a.acmeChallengeEndpoint(cfg)
		if err := tlsutil.CheckPortAvailable(addr); err != nil {
			return tlsutil.CertInfo{}, fmt.Errorf("acme preflight failed: %w", err)
		}

		// Temporarily open the ACME challenge port in UFW/firewalld during validation.
		closePort := func() {}
		if !skipFirewall && cfg.FirewallBackend != "" && cfg.FirewallBackend != config.FirewallNone {
			var fwErr error
			closePort, fwErr = netops.OpenACMEChallengePort(ctx, a.Runner, cfg.FirewallBackend, chalPort)
			if fwErr != nil {
				return tlsutil.CertInfo{}, fmt.Errorf("open firewall for acme challenge: %w", fwErr)
			}
		}
		defer closePort()

		info, err := tlsutil.ObtainACMECert(ctx, tlsutil.ACMEConfig{
			Domain:         cfg.Domain,
			Email:          cfg.ACMEEmail,
			Challenge:      cfg.ACMEChallenge,
			DirectoryURL:   cfg.ACMEDirectory,
			AccountKeyPath: p.ACMEAccountKeyPath(),
			CertPath:       p.CertPath(),
			KeyPath:        p.KeyPath(),
			HTTPAddr:       a.ACMEHTTPAddr,
			TLSALPNAddr:    a.ACMETLSAddr,
			HTTPClient:     a.HTTPClient,
		})
		if err != nil {
			return tlsutil.CertInfo{}, err
		}
		registerTLSRollback()
		return info, nil
	}

	// Self-signed mode: reuse existing valid cert if present on idempotent reinstall.
	if hadCert && hadKey {
		if existing, err := tlsutil.InspectCertFile(p.CertPath(), p.KeyPath(), a.now()); err == nil && existing.DaysRemaining > 30 {
			return existing, nil
		}
	}
	certPEM, keyPEM, _, err := tlsutil.GenerateSelfSigned(cfg.EffectiveSNI(), cfg.PublicHost, tlsutil.DefaultSelfSignedValidity)
	if err != nil {
		return tlsutil.CertInfo{}, err
	}
	info, err := tlsutil.WriteCertPairAtomic(p.CertPath(), p.KeyPath(), certPEM, keyPEM)
	if err != nil {
		return tlsutil.CertInfo{}, err
	}
	registerTLSRollback()
	return info, nil
}

func (a *App) acmeChallengeEndpoint(cfg config.NodeConfig) (addr string, port uint16) {
	if cfg.ACMEChallenge == config.ACMEChallengeTLSALPN01 {
		if a.ACMETLSAddr != "" {
			return a.ACMETLSAddr, 443
		}
		return ":443", 443
	}
	if a.ACMEHTTPAddr != "" {
		return a.ACMEHTTPAddr, 80
	}
	return ":80", 80
}

func (a *App) ensureInitialPeer(store *peers.Store, p config.Paths, peerName, password string, preserveExisting bool, tx *system.Transaction) (peers.Peer, error) {
	if fileExists(p.PeersTOMLPath()) {
		if preserveExisting {
			if existingList, err := store.List(); err == nil && len(existingList) > 0 {
				for _, peer := range existingList {
					if !peer.Revoked() {
						return peer, nil
					}
				}
				return existingList[0], nil
			}
		}
		if existing, err := store.Get(peerName); err == nil {
			if strings.TrimSpace(password) != "" && existing.Password != strings.TrimSpace(password) {
				return peers.Peer{}, fmt.Errorf("peer %q already exists with a different password; use `tsubasax-node peers rotate %s` to change it", peerName, peerName)
			}
			return existing, nil
		}
		// Snapshot under lock so rollback cannot overwrite with stale/empty bytes.
		unlock, lerr := system.LockFile(p.PeersLockPath())
		if lerr != nil {
			return peers.Peer{}, lerr
		}
		origBytes, rerr := os.ReadFile(p.PeersTOMLPath())
		_ = unlock()
		if rerr != nil {
			return peers.Peer{}, fmt.Errorf("snapshot peers.toml before update: %w", rerr)
		}

		created, err := store.Add(peers.AddOptions{Name: peerName, Password: password})
		if err != nil {
			return peers.Peer{}, err
		}
		tx.AddRollback("restore_peers_toml", func() error {
			return system.WriteFileAtomic(p.PeersTOMLPath(), origBytes, 0o600)
		})
		return created, nil
	}

	created, err := store.Add(peers.AddOptions{Name: peerName, Password: password})
	if err != nil {
		return peers.Peer{}, err
	}
	tx.AddRollback("remove_peers_toml", func() error {
		if err := os.Remove(p.PeersTOMLPath()); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		return nil
	})
	return created, nil
}

func (a *App) preflightInstallPorts(ctx context.Context, cfg config.NodeConfig, udpAllowedPID, tcpAllowedPID, fallbackStoppingPID int) error {
	if a.CheckPortAvailable == nil {
		return nil
	}
	udpEnd := cfg.EffectiveUDPPortEnd()
	if cfg.WireUsesUDP() {
		for port := cfg.UDPPort; ; port++ {
			if err := a.CheckPortAvailable(ctx, "udp", port, udpAllowedPID); err != nil {
				a.logger().Warn("port availability preflight failed",
					logging.KeyEvent, "preflight_port_conflict",
					"proto", "udp",
					"port", port,
					logging.KeyErr, err,
				)
				return err
			}
			if port == udpEnd {
				break
			}
		}
	}
	if cfg.WireUsesFakeTCP() {
		for port := cfg.UDPPort; ; port++ {
			err := a.CheckPortAvailable(ctx, "tcp", port, udpAllowedPID)
			if err != nil && fallbackStoppingPID > 0 && fallbackStoppingPID != udpAllowedPID {
				err = a.CheckPortAvailable(ctx, "tcp", port, fallbackStoppingPID)
			}
			if err != nil {
				a.logger().Warn("port availability preflight failed",
					logging.KeyEvent, "preflight_port_conflict",
					"proto", "tcp",
					"port", port,
					logging.KeyErr, err,
				)
				return err
			}
			if port == udpEnd {
				break
			}
		}
	}
	if first, last, ok := cfg.CarryPorts(); ok {
		for port := first; ; port++ {
			if err := a.CheckPortAvailable(ctx, "udp", port, udpAllowedPID); err != nil {
				a.logger().Warn("port availability preflight failed",
					logging.KeyEvent, "preflight_port_conflict",
					"proto", "udp",
					"port", port,
					logging.KeyErr, err,
				)
				return err
			}
			if port == last {
				break
			}
		}
	}
	if cfg.TCPPort > 0 {
		if err := a.CheckPortAvailable(ctx, "tcp", cfg.TCPPort, tcpAllowedPID); err != nil {
			a.logger().Warn("port availability preflight failed",
				logging.KeyEvent, "preflight_port_conflict",
				"proto", "tcp",
				"port", cfg.TCPPort,
				logging.KeyErr, err,
			)
			return err
		}
	}
	a.logger().Info("port availability preflight passed",
		logging.KeyEvent, "preflight_ports_passed",
		"transport", cfg.EffectiveWireTransport(),
		"udp_port", cfg.UDPPort,
		"udp_port_end", cfg.EffectiveUDPPortEnd(),
		"tcp_port", cfg.TCPPort,
		"carry_listen", cfg.CarryListen,
		"udp_allowed_pid", udpAllowedPID,
		"tcp_allowed_pid", tcpAllowedPID,
	)
	return nil
}

func (a *App) verifyServiceActive(ctx context.Context, unit string) error {
	if a.RestartVerifyDelay > 0 {
		timer := time.NewTimer(a.RestartVerifyDelay)
		select {
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		}
	}
	state, active := system.SystemctlIsActive(ctx, a.Runner, unit)
	if err := ctx.Err(); err != nil {
		return err
	}
	if active {
		a.logger().Info("verified systemd service is active",
			logging.KeyEvent, "service_verified_active",
			"unit", unit,
		)
		return nil
	}
	recent := system.JournalRecentLines(ctx, a.Runner, unit, 10)
	a.logger().Error("systemd service failed post-start liveness check",
		logging.KeyEvent, "service_verify_failed",
		"unit", unit,
		"state", state,
	)
	if recent != "" {
		return fmt.Errorf("%s failed to remain active (state=%s):\n%s", unit, state, recent)
	}
	return fmt.Errorf("%s failed to remain active (state=%s)", unit, state)
}

func staleManagedFirewallRules(prev, current []config.ManagedFirewallRule) []config.ManagedFirewallRule {
	if len(prev) == 0 {
		return nil
	}
	keep := make(map[config.ManagedFirewallRule]struct{}, len(current))
	for _, r := range current {
		keep[r] = struct{}{}
	}
	var stale []config.ManagedFirewallRule
	for _, r := range prev {
		if _, ok := keep[r]; !ok {
			stale = append(stale, r)
		}
	}
	return stale
}

func (a *App) applySystemdHostSetup(
	ctx context.Context,
	cfg *config.NodeConfig,
	p config.Paths,
	opts InstallOptions,
	inheritedFirewallRules []config.ManagedFirewallRule,
	wasActive bool,
	fbWasActive bool,
	nftWasActive bool,
	hadNFTTable bool,
	fbDisabled *bool,
	tx *system.Transaction,
) error {
	if a.Runner == nil {
		return errors.New("system command runner is not configured")
	}

	if !opts.SkipSysctl {
		var ramBytes uint64
		if a.TotalRAMBytes != nil {
			ramBytes = a.TotalRAMBytes()
		}
		bbr := a.detectBBR(ctx)
		netops.LoadConntrackModule(ctx, a.Runner)
		profile := netops.ComputeTuningProfile(ramBytes, bbr, cfg.TunCIDR6 != "", cfg.ExternalInterface)
		if a.CurrentSysctl != nil {
			profile = profile.ApplyNonDowngradingBounds(a.CurrentSysctl())
		}
		sysctlContent := netops.RenderSysctlConf(profile)

		// Register runtime reload BEFORE file write so LIFO rollback restores file first, then reloads sysctl.
		tx.AddRollback("reload_sysctl", func() error {
			cleanCtx := context.WithoutCancel(ctx)
			if fileExists(a.SysctlPath) {
				return netops.ApplySysctlFile(cleanCtx, a.Runner, a.SysctlPath)
			}
			_, _ = a.Runner.Run(cleanCtx, "sysctl", "--system")
			return nil
		})
		if err := a.writeManagedFile(a.SysctlPath, []byte(sysctlContent), 0o644, tx); err != nil {
			return err
		}
		if a.ModulesLoadPath != "" {
			if modConf := netops.RenderModulesLoadConf(profile); modConf != "" {
				if err := a.writeManagedFile(a.ModulesLoadPath, []byte(modConf), 0o644, tx); err != nil {
					return err
				}
			}
		}
		if err := netops.ApplySysctlFile(ctx, a.Runner, a.SysctlPath); err != nil {
			return err
		}
		if profile.EnableBBR && cfg.ExternalInterface != "" {
			applied, fqErr := netops.ApplyLiveFQ(ctx, a.Runner, cfg.ExternalInterface)
			if fqErr != nil {
				a.logger().Warn("failed to apply live fq qdisc on external interface",
					logging.KeyEvent, "live_fq_warning",
					"interface", cfg.ExternalInterface,
					logging.KeyErr, fqErr,
				)
			} else if applied {
				a.logger().Info("applied live fq qdisc on external interface",
					logging.KeyEvent, "live_fq_applied",
					"interface", cfg.ExternalInterface,
				)
			} else {
				a.logger().Info("skipped live fq qdisc application because tc is unavailable",
					logging.KeyEvent, "live_fq_skipped",
					"interface", cfg.ExternalInterface,
				)
			}
		}
	}

	if !opts.SkipNFTables {
		if _, err := netops.ApplyNFTablesWithFallback(ctx, a.Runner, p.NFTablesPath(), *cfg, a.logger()); err != nil {
			return err
		}
		if !hadNFTTable {
			tx.AddRollback("remove_nftables", func() error {
				return netops.RemoveNFTables(context.WithoutCancel(ctx), a.Runner)
			})
		}
	}

	if !opts.SkipFirewall && cfg.FirewallBackend != "" && cfg.FirewallBackend != config.FirewallNone {
		managed, newlyAdded, err := netops.ApplyFirewallOpen(ctx, a.Runner, cfg.FirewallBackend, *cfg, inheritedFirewallRules)
		if err != nil {
			return err
		}
		if len(newlyAdded) > 0 {
			backend := cfg.FirewallBackend
			tx.AddRollback("close_firewall_ports", func() error {
				return netops.ApplyFirewallCloseRules(context.WithoutCancel(ctx), a.Runner, backend, newlyAdded)
			})
		}
		desiredCount := len(netops.DesiredFirewallRules(cfg.FirewallBackend, *cfg))
		cfg.FirewallRulesTracked = true
		cfg.ManagedFirewallRules = managed
		a.logger().Info("configured host firewall rules",
			logging.KeyEvent, "firewall_configured",
			"backend", cfg.FirewallBackend,
			"managed_count", len(managed),
			"newly_added_count", len(newlyAdded),
			"preserved_host_count", max(0, desiredCount-len(managed)),
		)
	}

	if werr := a.writeManagedJSON(p.NodeJSONPath(), *cfg, tx); werr != nil {
		return werr
	}

	nftBin := "/usr/sbin/nft"
	if found, err := a.Runner.LookPath("nft"); err == nil && found != "" {
		nftBin = found
	}

	// Register daemon-reload rollback BEFORE writing unit files so LIFO rollback
	// removes unit files first and reloads systemd afterwards.
	tx.AddRollback("systemctl_daemon_reload", func() error {
		return system.SystemctlDaemonReload(context.WithoutCancel(ctx), a.Runner)
	})

	nftUnitPath := system.UnitPath(a.SystemdDir, system.UnitNFTService)
	nftUnitContent := system.RenderNFTService(nftBin, p.NFTablesPath(), netops.NFTTableName)
	if err := a.writeManagedFile(nftUnitPath, []byte(nftUnitContent), 0o644, tx); err != nil {
		return err
	}

	mainUnitPath := system.UnitPath(a.SystemdDir, system.UnitMainService)
	mainUnitContent := system.RenderMainService(system.MainUnitOptions{
		TsubasaBin:     cfg.TsubasaBin,
		ServerTOMLPath: p.ServerTOMLPath(),
		GoGC:           cfg.GoGC,
		GoMemLimit:     cfg.GoMemLimit,
		EnableFakeTCP:  cfg.WireUsesFakeTCP(),
		MeshDir:        cfg.MeshDir,
	})
	if err := a.writeManagedFile(mainUnitPath, []byte(mainUnitContent), 0o644, tx); err != nil {
		return err
	}

	fbUnitPath := system.UnitPath(a.SystemdDir, system.UnitFallbackService)
	if fallbackEnabled(*cfg) {
		fbUnitContent := system.RenderFallbackService(system.FallbackUnitOptions{
			NodeBin:    a.NodeBin,
			ConfigDir:  p.ConfigDir,
			StateDir:   p.StateDir,
			GoGC:       cfg.GoGC,
			GoMemLimit: cfg.GoMemLimit,
		})
		if err := a.writeManagedFile(fbUnitPath, []byte(fbUnitContent), 0o644, tx); err != nil {
			return err
		}
	} else if fileExists(fbUnitPath) {
		origFBUnit, readErr := os.ReadFile(fbUnitPath)
		if readErr != nil {
			return fmt.Errorf("snapshot %s before removal: %w", fbUnitPath, readErr)
		}
		_ = system.SystemctlDisableStop(ctx, a.Runner, system.UnitFallbackService)
		if fbDisabled != nil {
			*fbDisabled = true
		}
		if rmErr := os.Remove(fbUnitPath); rmErr != nil && !errors.Is(rmErr, os.ErrNotExist) {
			return fmt.Errorf("remove %s: %w", fbUnitPath, rmErr)
		}
		tx.AddRollback("restore_fallback_unit", func() error {
			return system.WriteFileAtomic(fbUnitPath, origFBUnit, 0o644)
		})
	}

	if cfg.TLSMode == config.TLSModeACME {
		renewSvcPath := system.UnitPath(a.SystemdDir, system.UnitRenewService)
		renewTimerPath := system.UnitPath(a.SystemdDir, system.UnitRenewTimer)
		if err := a.writeManagedFile(renewSvcPath, []byte(system.RenderRenewService(a.NodeBin, p.ConfigDir, p.StateDir)), 0o644, tx); err != nil {
			return err
		}
		if err := a.writeManagedFile(renewTimerPath, []byte(system.RenderRenewTimer()), 0o644, tx); err != nil {
			return err
		}
	}

	if err := system.SystemctlDaemonReload(ctx, a.Runner); err != nil {
		return fmt.Errorf("systemctl daemon-reload: %w", err)
	}

	if !opts.SkipNFTables {
		// Register disable rollback before enable --now so a failed start never leaves dangling .wants symlinks.
		if !nftWasActive {
			tx.AddRollback("disable_nft_service", func() error {
				return system.SystemctlDisableStop(context.WithoutCancel(ctx), a.Runner, system.UnitNFTService)
			})
		}
		if err := system.SystemctlEnableNow(ctx, a.Runner, system.UnitNFTService); err != nil {
			return fmt.Errorf("enable %s: %w", system.UnitNFTService, err)
		}
	}

	if !wasActive {
		tx.AddRollback("disable_main_service", func() error {
			return system.SystemctlDisableStop(context.WithoutCancel(ctx), a.Runner, system.UnitMainService)
		})
	}
	if err := system.SystemctlEnableNow(ctx, a.Runner, system.UnitMainService); err != nil {
		return fmt.Errorf("enable %s: %w", system.UnitMainService, err)
	}
	if wasActive {
		// Reinstall over a running unit must restart to pick up the updated config.
		if err := system.SystemctlRestart(ctx, a.Runner, system.UnitMainService); err != nil {
			return fmt.Errorf("restart %s: %w", system.UnitMainService, err)
		}
	}

	if err := a.verifyServiceActive(ctx, system.UnitMainService); err != nil {
		return err
	}

	if fallbackEnabled(*cfg) {
		if !fbWasActive {
			tx.AddRollback("disable_fallback_service", func() error {
				return system.SystemctlDisableStop(context.WithoutCancel(ctx), a.Runner, system.UnitFallbackService)
			})
		}
		if err := system.SystemctlEnableNow(ctx, a.Runner, system.UnitFallbackService); err != nil {
			return fmt.Errorf("enable %s: %w", system.UnitFallbackService, err)
		}
		if fbWasActive {
			if err := system.SystemctlRestart(ctx, a.Runner, system.UnitFallbackService); err != nil {
				return fmt.Errorf("restart %s: %w", system.UnitFallbackService, err)
			}
		}
		if err := a.verifyServiceActive(ctx, system.UnitFallbackService); err != nil {
			return err
		}
	}

	if cfg.TLSMode == config.TLSModeACME {
		_, renewWasActive := system.SystemctlIsActive(ctx, a.Runner, system.UnitRenewTimer)
		if !renewWasActive {
			tx.AddRollback("disable_renew_timer", func() error {
				return system.SystemctlDisableStop(context.WithoutCancel(ctx), a.Runner, system.UnitRenewTimer)
			})
		}
		if err := system.SystemctlEnableNow(ctx, a.Runner, system.UnitRenewTimer); err != nil {
			return fmt.Errorf("enable %s: %w", system.UnitRenewTimer, err)
		}
	}
	return nil
}

type UpgradeOptions struct {
	Version        string
	ReleaseBaseURL string
	ChecksumsURL   string
	Arch           string
	DryRun         bool
}

type UpgradeResult struct {
	Version      string `json:"version"`
	Arch         string `json:"arch"`
	Archive      string `json:"archive"`
	NodeBin      string `json:"tsubasax_node_bin"`
	TsubasaBin   string `json:"tsubasa_bin"`
	ReloadMethod string `json:"reload_method,omitempty"`
	DryRun       bool   `json:"dry_run"`
}

func (a *App) Upgrade(ctx context.Context, opts UpgradeOptions) (UpgradeResult, error) {
	version := strings.TrimSpace(opts.Version)
	if version == "" {
		return UpgradeResult{}, errors.New("upgrade requires --version")
	}
	arch := strings.TrimSpace(opts.Arch)
	if arch == "" {
		arch = runtime.GOARCH
	}
	if arch != "amd64" && arch != "arm64" {
		return UpgradeResult{}, fmt.Errorf("unsupported target arch %q (want amd64 or arm64)", arch)
	}

	cfg, err := config.Load(a.paths().NodeJSONPath())
	if err != nil {
		return UpgradeResult{}, err
	}

	baseURL := strings.TrimRight(strings.TrimSpace(opts.ReleaseBaseURL), "/")
	if baseURL == "" {
		if version == "latest" {
			baseURL = fmt.Sprintf("https://github.com/%s/releases/latest/download", DefaultReleaseRepo)
		} else {
			baseURL = fmt.Sprintf("https://github.com/%s/releases/download/%s", DefaultReleaseRepo, version)
		}
	}
	checksumsURL := strings.TrimSpace(opts.ChecksumsURL)
	if checksumsURL == "" {
		checksumsURL = baseURL + "/SHA256SUMS"
	}

	archiveName := fmt.Sprintf("tsubasax-node-tsubasa-noncommercial-%s-linux-%s.tar.gz", version, arch)

	if opts.DryRun {
		return UpgradeResult{
			Version:    version,
			Arch:       arch,
			Archive:    archiveName,
			NodeBin:    a.NodeBin,
			TsubasaBin: cfg.TsubasaBin,
			DryRun:     true,
		}, nil
	}

	sumBytes, err := system.FetchBytes(ctx, a.HTTPClient, checksumsURL, system.MaxChecksumBytes)
	if err != nil {
		return UpgradeResult{}, fmt.Errorf("fetch checksums: %w", err)
	}
	sums, err := system.ParseChecksums(sumBytes)
	if err != nil {
		return UpgradeResult{}, err
	}
	archiveSum, ok := sums[archiveName]
	if !ok {
		return UpgradeResult{}, fmt.Errorf("checksum missing for %s", archiveName)
	}

	stageDir, err := os.MkdirTemp("", "tsubasax-node-upgrade-*")
	if err != nil {
		return UpgradeResult{}, err
	}
	defer func() { _ = os.RemoveAll(stageDir) }()

	stagedArchive := filepath.Join(stageDir, archiveName)
	if derr := system.DownloadAndVerify(ctx, a.HTTPClient, baseURL+"/"+archiveName, archiveSum, stagedArchive, 0o600); derr != nil {
		return UpgradeResult{}, derr
	}

	stagedNode := filepath.Join(stageDir, "tsubasax-node")
	stagedTS := filepath.Join(stageDir, "tsubasa-tun")
	stagedLicense := filepath.Join(stageDir, "LICENSE")
	stagedNotice := filepath.Join(stageDir, "NOTICE")
	stagedThirdParty := filepath.Join(stageDir, "THIRD-PARTY-LICENSES.txt")

	wanted := map[string]string{
		"tsubasax-node":            stagedNode,
		"tsubasa-tun":              stagedTS,
		"LICENSE":                  stagedLicense,
		"NOTICE":                   stagedNotice,
		"THIRD-PARTY-LICENSES.txt": stagedThirdParty,
	}
	perms := map[string]fs.FileMode{
		"tsubasax-node":            0o755,
		"tsubasa-tun":              0o755,
		"LICENSE":                  0o644,
		"NOTICE":                   0o644,
		"THIRD-PARTY-LICENSES.txt": 0o644,
	}
	extracted, err := system.ExtractTarGzFiles(stagedArchive, wanted, perms)
	if err != nil {
		return UpgradeResult{}, err
	}
	for _, reqName := range []string{"tsubasax-node", "tsubasa-tun", "LICENSE", "NOTICE"} {
		if !extracted[reqName] {
			return UpgradeResult{}, fmt.Errorf("release archive %s missing required file %q", archiveName, reqName)
		}
	}

	if !a.SkipBinaryVerify && runtime.GOOS == "linux" && runtime.GOARCH == arch {
		if _, verr := a.Runner.Run(ctx, stagedNode, "version", "--json"); verr != nil {
			return UpgradeResult{}, fmt.Errorf("verify staged tsubasax-node binary: %w", verr)
		}
		if _, verr := a.Runner.Run(ctx, stagedTS, "-version"); verr != nil {
			return UpgradeResult{}, fmt.Errorf("verify staged tsubasa-tun binary: %w", verr)
		}
	}

	var (
		prevAbout   controlAbout
		prevAboutOK bool
	)
	if cfg.DeployMode == config.DeployModeSystemd {
		if sock := strings.TrimSpace(cfg.ControlSocket); sock != "" && fileExists(sock) {
			if about, aerr := fetchAboutViaControlSocket(ctx, sock); aerr == nil && about.Began != "" {
				prevAbout = about
				prevAboutOK = true
			}
		}
	}

	tx := system.NewTransaction(a.logger())
	committed := false
	defer func() {
		if !committed {
			_ = tx.Rollback()
		}
	}()

	rbNode, cleanNode, err := system.ReplaceBinaryWithBackup(stagedNode, a.NodeBin, 0o755)
	if err != nil {
		return UpgradeResult{}, err
	}
	tx.AddRollback("restore_tsubasax_node_bin", rbNode)

	rbTS, cleanTS, err := system.ReplaceBinaryWithBackup(stagedTS, cfg.TsubasaBin, 0o755)
	if err != nil {
		return UpgradeResult{}, err
	}
	tx.AddRollback("restore_tsubasa_bin", rbTS)

	// Install bundled PolyForm-Noncommercial-1.0.0 LICENSE, NOTICE, and THIRD-PARTY-LICENSES.txt.
	if a.LicenseDir != "" {
		for _, lic := range []struct {
			name string
			src  string
		}{
			{"LICENSE", stagedLicense},
			{"NOTICE", stagedNotice},
			{"THIRD-PARTY-LICENSES.txt", stagedThirdParty},
		} {
			if !extracted[lic.name] {
				continue
			}
			data, rerr := os.ReadFile(lic.src)
			if rerr != nil {
				return UpgradeResult{}, rerr
			}
			if werr := a.writeManagedFile(filepath.Join(a.LicenseDir, lic.name), data, 0o644, tx); werr != nil {
				return UpgradeResult{}, werr
			}
		}
	}

	var reloadMethod string
	if cfg.MeshDir != "" {
		if derr := system.EnsureDir(cfg.MeshDir, 0o700); derr != nil {
			return UpgradeResult{}, fmt.Errorf("ensure mesh directory %s during upgrade: %w", cfg.MeshDir, derr)
		}
	}
	if cfg.DeployMode == config.DeployModeSystemd {
		p := a.paths()
		if fileExists(p.ServerTOMLPath()) {
			if renderedTOML, rerr := config.RenderServerTOML(cfg, p); rerr == nil {
				existingTOML, readErr := os.ReadFile(p.ServerTOMLPath())
				if readErr == nil && string(existingTOML) != renderedTOML {
					if werr := a.writeManagedFile(p.ServerTOMLPath(), []byte(renderedTOML), 0o600, tx); werr != nil {
						return UpgradeResult{}, werr
					}
					a.logger().Info("refreshed server.toml during upgrade",
						logging.KeyEvent, "upgrade_server_toml_refreshed",
						"path", p.ServerTOMLPath(),
					)
				}
			}
		}
		restartReason := "control_socket_unavailable_or_legacy"
		if cfg.MeshDir != "" && a.Runner != nil {
			mainUnitPath := system.UnitPath(a.SystemdDir, system.UnitMainService)
			if existingUnit, readErr := os.ReadFile(mainUnitPath); readErr == nil && !strings.Contains(string(existingUnit), "ReadWritePaths="+cfg.MeshDir) {
				renderedUnit := system.RenderMainService(system.MainUnitOptions{
					TsubasaBin:     cfg.TsubasaBin,
					ServerTOMLPath: p.ServerTOMLPath(),
					GoGC:           cfg.GoGC,
					GoMemLimit:     cfg.GoMemLimit,
					EnableFakeTCP:  cfg.WireUsesFakeTCP(),
					MeshDir:        cfg.MeshDir,
				})
				tx.AddRollback("systemctl_daemon_reload", func() error {
					return system.SystemctlDaemonReload(context.WithoutCancel(ctx), a.Runner)
				})
				if werr := a.writeManagedFile(mainUnitPath, []byte(renderedUnit), 0o644, tx); werr != nil {
					return UpgradeResult{}, werr
				}
				if derr := system.SystemctlDaemonReload(ctx, a.Runner); derr != nil {
					return UpgradeResult{}, fmt.Errorf("systemctl daemon-reload during upgrade: %w", derr)
				}
				a.logger().Info("refreshed systemd unit for Mesh ReadWritePaths during upgrade",
					logging.KeyEvent, "upgrade_unit_refreshed",
					"unit", system.UnitMainService,
					"mesh_dir", cfg.MeshDir,
				)
				// A systemd unit mount-namespace change (ReadWritePaths=) requires a full restart,
				// because in-place SIGHUP exec retains the previous mount namespace.
				prevAboutOK = false
				restartReason = "systemd_unit_changed"
			}
		}
		if a.Runner != nil && fileExists(p.NFTablesPath()) {
			if renderedNFT, rerr := netops.RenderNFTablesWithOptions(cfg, netops.NFTablesRenderOptions{Logger: a.logger()}); rerr == nil {
				existingNFT, readErr := os.ReadFile(p.NFTablesPath())
				if readErr == nil && string(existingNFT) != renderedNFT {
					_, nftActive := system.SystemctlIsActive(ctx, a.Runner, system.UnitNFTService)
					hasNFT, herr := netops.HasNFTablesTable(ctx, a.Runner)
					shouldApplyNFT := nftActive || (herr == nil && hasNFT)
					if shouldApplyNFT {
						tx.AddRollback("restore_previous_nftables", func() error {
							return netops.ApplyNFTables(context.WithoutCancel(ctx), a.Runner, p.NFTablesPath())
						})
					}
					if werr := a.writeManagedFile(p.NFTablesPath(), []byte(renderedNFT), 0o644, tx); werr != nil {
						return UpgradeResult{}, werr
					}
					if shouldApplyNFT {
						if _, aerr := netops.ApplyNFTablesWithFallback(ctx, a.Runner, p.NFTablesPath(), cfg, a.logger()); aerr != nil {
							return UpgradeResult{}, fmt.Errorf("apply updated nftables ruleset during upgrade: %w", aerr)
						}
					}
				}
			}
		}
		hasFallback := fallbackEnabled(cfg) && fileExists(system.UnitPath(a.SystemdDir, system.UnitFallbackService))
		restartUnits := []string{system.UnitMainService}
		if hasFallback {
			restartUnits = append(restartUnits, system.UnitFallbackService)
		}
		rollbackRestart := func() {
			_ = tx.Rollback()
			cleanCtx := context.WithoutCancel(ctx)
			for _, u := range restartUnits {
				_ = system.SystemctlRestart(cleanCtx, a.Runner, u)
			}
		}

		// Under tsubasax-node.service (ProtectSystem=strict, PrivateTmp=yes, NoNewPrivileges=yes,
		// AmbientCapabilities), tsubasa-tun v313+ anew SIGHUP hot-upgrade works cleanly:
		// binaries/config are updated externally by tsubasax-node, anew uses memfd_create + F_SETFD
		// fd handoff and in-place syscall.Exec preserving ambient capabilities, and /run/tsubasax-node
		// stays writable via RuntimeDirectory. Pre-v313 binaries lack GET /v1/about and only reload
		// peers on SIGHUP, so hot reload is attempted only when /v1/about reports a baseline `began`
		// timestamp and verified by observing `began` advance; otherwise we fall back to restart.
		mainHotReloaded := false
		if prevAboutOK {
			sock := strings.TrimSpace(cfg.ControlSocket)
			if rerr := system.SystemctlReload(ctx, a.Runner, system.UnitMainService); rerr != nil {
				restartReason = "sighup_reload_failed"
				a.logger().Warn("systemctl reload failed during upgrade; falling back to restart",
					logging.KeyEvent, "upgrade_hot_reload_fallback",
					logging.KeyErr, rerr,
				)
			} else if newBegan, advanced, werr := a.waitForHotReloadBeganAdvance(ctx, sock, prevAbout.Began); werr != nil {
				rollbackRestart()
				return UpgradeResult{}, werr
			} else if advanced {
				mainHotReloaded = true
				reloadMethod = "sighup_hot_reload"
				a.logger().Info("tsubasa-tun hot-upgraded via SIGHUP without dropping active sessions",
					logging.KeyEvent, "upgrade_hot_reload_succeeded",
					"control_socket", sock,
					"prev_began", prevAbout.Began,
					"new_began", newBegan,
				)
			} else {
				restartReason = "sighup_began_timeout"
				a.logger().Warn("tsubasa-tun SIGHUP hot-upgrade did not advance process epoch; falling back to restart",
					logging.KeyEvent, "upgrade_hot_reload_timeout",
					"control_socket", sock,
				)
			}
		}
		if !mainHotReloaded {
			reloadMethod = "systemd_restart"
			a.logger().Info("restarting main service for upgrade",
				logging.KeyEvent, "upgrade_restart_selected",
				"unit", system.UnitMainService,
				"reason", restartReason,
			)
			if rerr := system.SystemctlRestart(ctx, a.Runner, system.UnitMainService); rerr != nil {
				rollbackRestart()
				return UpgradeResult{}, fmt.Errorf("restart %s after upgrade: %w", system.UnitMainService, rerr)
			}
		}
		if hasFallback {
			if rerr := system.SystemctlRestart(ctx, a.Runner, system.UnitFallbackService); rerr != nil {
				rollbackRestart()
				return UpgradeResult{}, fmt.Errorf("restart %s after upgrade: %w", system.UnitFallbackService, rerr)
			}
		}
		if (!mainHotReloaded || hasFallback) && a.RestartVerifyDelay > 0 {
			timer := time.NewTimer(a.RestartVerifyDelay)
			select {
			case <-timer.C:
			case <-ctx.Done():
				timer.Stop()
				rollbackRestart()
				return UpgradeResult{}, ctx.Err()
			}
		}
		for _, u := range restartUnits {
			state, active := system.SystemctlIsActive(ctx, a.Runner, u)
			if !active {
				rollbackRestart()
				return UpgradeResult{}, fmt.Errorf("service %s unhealthy after upgrade (state=%s)", u, state)
			}
		}
	}

	tx.Commit()
	committed = true
	cleanNode()
	cleanTS()

	a.logger().Info("tsubasax-node binaries upgraded",
		logging.KeyEvent, "upgrade_succeeded",
		"version", version,
		"arch", arch,
		"reload_method", reloadMethod,
	)
	return UpgradeResult{
		Version:      version,
		Arch:         arch,
		Archive:      archiveName,
		NodeBin:      a.NodeBin,
		TsubasaBin:   cfg.TsubasaBin,
		ReloadMethod: reloadMethod,
	}, nil
}

type StatusReport struct {
	DeployMode           string            `json:"deploy_mode"`
	ServiceState         string            `json:"service_state"`
	FallbackServiceState string            `json:"fallback_service_state,omitempty"`
	NFTServiceState      string            `json:"nft_service_state,omitempty"`
	NFTTableActive       bool              `json:"nft_table_active"`
	PublicHost           string            `json:"public_host"`
	UDPPort              uint16            `json:"udp_port"`
	UDPPortEnd           uint16            `json:"udp_port_end,omitempty"`
	TCPPort              uint16            `json:"tcp_port,omitempty"`
	WireTransport        string            `json:"transport,omitempty"`
	Look                 string            `json:"look,omitempty"`
	LookSite             string            `json:"look_site,omitempty"`
	CarryListen          string            `json:"carry_listen,omitempty"`
	ClientToClient       bool              `json:"client_to_client,omitempty"`
	TailRepair           bool              `json:"tail_repair"`
	HopRange             string            `json:"hop_range"`
	TLSMode              string            `json:"tls_mode"`
	ControlSocket        string            `json:"control_socket,omitempty"`
	MeshDir              string            `json:"mesh_dir,omitempty"`
	MeshOut              string            `json:"mesh_out,omitempty"`
	UDPFloodGuard        bool              `json:"udp_flood_guard"`
	FreePortFallback     bool              `json:"free_port_fallback,omitempty"`
	OpenNAT              bool              `json:"open_nat,omitempty"`
	CertInfo             *tlsutil.CertInfo `json:"cert_info,omitempty"`
	PeerCount            int               `json:"peer_count"`
	RevokedCount         int               `json:"revoked_count"`
}

type ReloadResult struct {
	Method        string `json:"method"`
	ControlSocket string `json:"control_socket,omitempty"`
}

type ControlUserUsage struct {
	Name            string    `json:"name"`
	Sessions        int       `json:"sessions"`
	Flows           int       `json:"flows"`
	BytesFromClient uint64    `json:"bytes_from_client"`
	BytesToClient   uint64    `json:"bytes_to_client"`
	Since           time.Time `json:"since,omitzero"`
}

type ProbeReport struct {
	Status    *StatusReport      `json:"status,omitempty"`
	Doctor    DoctorReport       `json:"doctor"`
	UserUsage []ControlUserUsage `json:"user_usage,omitempty"`
}

// UsersUsage queries GET /v1/users on tsubasa-tun's local Unix control socket.
func (a *App) UsersUsage(ctx context.Context) ([]ControlUserUsage, error) {
	cfg, err := config.Load(a.paths().NodeJSONPath())
	if err != nil {
		return nil, err
	}
	sock := strings.TrimSpace(cfg.ControlSocket)
	if sock == "" || !fileExists(sock) {
		return nil, errors.New("tsubasa control socket is unavailable")
	}
	return fetchUsersViaControlSocket(ctx, sock)
}

func (a *App) Status(ctx context.Context) (StatusReport, error) {
	p := a.paths()
	cfg, err := config.Load(p.NodeJSONPath())
	if err != nil {
		return StatusReport{}, err
	}
	return a.collectStatus(ctx, cfg, p), nil
}

func (a *App) collectStatus(ctx context.Context, cfg config.NodeConfig, p config.Paths) StatusReport {
	report := StatusReport{
		DeployMode:       cfg.DeployMode,
		ServiceState:     "not-managed",
		PublicHost:       cfg.PublicHost,
		UDPPort:          cfg.UDPPort,
		UDPPortEnd:       cfg.UDPPortEnd,
		TCPPort:          cfg.TCPPort,
		WireTransport:    cfg.EffectiveWireTransport(),
		Look:             cfg.Look,
		LookSite:         cfg.LookSite,
		CarryListen:      cfg.CarryListen,
		ClientToClient:   cfg.ClientToClient,
		TailRepair:       !cfg.NoTailRepair,
		HopRange:         cfg.HopRange.String(),
		TLSMode:          cfg.TLSMode,
		ControlSocket:    cfg.ControlSocket,
		MeshDir:          cfg.MeshDir,
		MeshOut:          cfg.MeshOut,
		UDPFloodGuard:    cfg.EffectiveUDPFloodGuard(),
		FreePortFallback: cfg.FreePortFallback,
		OpenNAT:          cfg.OpenNAT,
	}

	if cfg.DeployMode == config.DeployModeSystemd {
		report.ServiceState, _ = system.SystemctlIsActive(ctx, a.Runner, system.UnitMainService)
		if fallbackEnabled(cfg) {
			report.FallbackServiceState, _ = system.SystemctlIsActive(ctx, a.Runner, system.UnitFallbackService)
		}
		report.NFTServiceState, _ = system.SystemctlIsActive(ctx, a.Runner, system.UnitNFTService)
	}
	if active, nerr := netops.HasNFTablesTable(ctx, a.Runner); nerr == nil {
		report.NFTTableActive = active
	}
	if cfg.TCPPort > 0 && cfg.TLSMode != config.TLSModeNone {
		if info, cerr := tlsutil.InspectCertFile(p.CertPath(), p.KeyPath(), a.now()); cerr == nil {
			report.CertInfo = &info
		}
	}
	if list, perr := a.peerStore(cfg).List(); perr == nil {
		report.PeerCount = len(list)
		for _, peer := range list {
			if peer.Revoked() {
				report.RevokedCount++
			}
		}
	}
	return report
}

// Probe collects both Status and Doctor diagnostics in a single pass so remote
// health checks avoid spawning two processes and repeating file/systemd/nft queries.
func (a *App) Probe(ctx context.Context) ProbeReport {
	p := a.paths()
	doc := DoctorReport{Healthy: true}
	add := func(name string, ok bool, detail string) {
		doc.Checks = append(doc.Checks, DoctorCheck{Name: name, OK: ok, Detail: detail})
		if !ok {
			doc.Healthy = false
		}
	}

	cfg, err := config.Load(p.NodeJSONPath())
	if err != nil {
		add("node_config", false, err.Error())
		return ProbeReport{Doctor: doc}
	}
	add("node_config", true, p.NodeJSONPath())

	st := StatusReport{
		DeployMode:       cfg.DeployMode,
		ServiceState:     "not-managed",
		PublicHost:       cfg.PublicHost,
		UDPPort:          cfg.UDPPort,
		UDPPortEnd:       cfg.UDPPortEnd,
		TCPPort:          cfg.TCPPort,
		WireTransport:    cfg.EffectiveWireTransport(),
		Look:             cfg.Look,
		LookSite:         cfg.LookSite,
		CarryListen:      cfg.CarryListen,
		ClientToClient:   cfg.ClientToClient,
		TailRepair:       !cfg.NoTailRepair,
		HopRange:         cfg.HopRange.String(),
		TLSMode:          cfg.TLSMode,
		ControlSocket:    cfg.ControlSocket,
		MeshDir:          cfg.MeshDir,
		MeshOut:          cfg.MeshOut,
		UDPFloodGuard:    cfg.EffectiveUDPFloodGuard(),
		FreePortFallback: cfg.FreePortFallback,
		OpenNAT:          cfg.OpenNAT,
	}

	if info, statErr := os.Stat(cfg.TsubasaBin); statErr != nil || info.IsDir() {
		add("tsubasa_binary", false, fmt.Sprintf("missing binary %s", cfg.TsubasaBin))
	} else {
		add("tsubasa_binary", true, cfg.TsubasaBin)
	}

	if fileExists(p.ServerTOMLPath()) {
		add("server_toml", true, p.ServerTOMLPath())
	} else {
		add("server_toml", false, "missing "+p.ServerTOMLPath())
	}

	var peerList []peers.Peer
	if list, perr := a.peerStore(cfg).List(); perr != nil {
		add("peers_toml", false, perr.Error())
	} else {
		peerList = list
		st.PeerCount = len(list)
		for _, peer := range list {
			if peer.Revoked() {
				st.RevokedCount++
			}
		}
		add("peers_toml", true, fmt.Sprintf("%d peer(s) valid", len(list)))
	}

	if a.TunDevicePath != "" {
		if _, terr := os.Stat(a.TunDevicePath); terr != nil {
			add("tun_device", false, fmt.Sprintf("%s unavailable: %v", a.TunDevicePath, terr))
		} else {
			add("tun_device", true, a.TunDevicePath)
		}
	}

	if fwd, ferr := netops.ReadIPForwardEnabled(); ferr == nil {
		if fwd {
			add("ip_forward", true, "net.ipv4.ip_forward = 1")
		} else {
			add("ip_forward", false, "net.ipv4.ip_forward is 0")
		}
	}

	readRmemMax := a.ReadRmemMax
	if readRmemMax == nil {
		readRmemMax = netops.ReadRmemMax
	}
	if rmemMax, rerr := readRmemMax(); rerr == nil {
		if rmemMax < minRecommendedRmemMax {
			add("udp_rmem_max", true, fmt.Sprintf("warning: net.core.rmem_max=%d (< %d); raise on host with `sysctl -w net.core.rmem_max=%d` to avoid UDP packet drops under load", rmemMax, minRecommendedRmemMax, recommendedRmemMax))
		} else {
			add("udp_rmem_max", true, fmt.Sprintf("net.core.rmem_max = %d", rmemMax))
		}
	}

	if active, nerr := netops.HasNFTablesTable(ctx, a.Runner); nerr != nil {
		add("nftables", false, nerr.Error())
	} else {
		st.NFTTableActive = active
		if !active {
			add("nftables", false, fmt.Sprintf("table inet %s is not loaded", netops.NFTTableName))
		} else {
			add("nftables", true, fmt.Sprintf("table inet %s loaded", netops.NFTTableName))
			a.appendNFTablesFeaturesDoctorCheck(ctx, cfg, add)
		}
	}

	if cfg.TCPPort > 0 && cfg.TLSMode != config.TLSModeNone {
		info, cerr := tlsutil.InspectCertFile(p.CertPath(), p.KeyPath(), a.now())
		if cerr != nil {
			add("tls_certificate", false, cerr.Error())
		} else {
			st.CertInfo = &info
			if info.DaysRemaining <= 0 {
				add("tls_certificate", false, "certificate expired")
			} else if cfg.TLSMode == config.TLSModeACME && info.DaysRemaining < 14 {
				add("tls_certificate", false, fmt.Sprintf("expires in %.1f days", info.DaysRemaining))
			} else {
				add("tls_certificate", true, fmt.Sprintf("%s (%.1f days remaining)", cfg.TLSMode, info.DaysRemaining))
			}
		}
	}

	var (
		mainActive bool
		mainPID    int
	)
	if cfg.DeployMode == config.DeployModeSystemd {
		state, active := system.SystemctlIsActive(ctx, a.Runner, system.UnitMainService)
		mainActive = active
		if active {
			mainPID = system.SystemctlMainPID(ctx, a.Runner, system.UnitMainService)
		}
		st.ServiceState = state
		st.NFTServiceState, _ = system.SystemctlIsActive(ctx, a.Runner, system.UnitNFTService)
		add("systemd_service", active, fmt.Sprintf("%s: %s", system.UnitMainService, state))
		if fallbackEnabled(cfg) {
			fbState, fbActive := system.SystemctlIsActive(ctx, a.Runner, system.UnitFallbackService)
			st.FallbackServiceState = fbState
			add("fallback_service", fbActive, fmt.Sprintf("%s: %s", system.UnitFallbackService, fbState))
		}
	} else if a.Runner != nil {
		if _, ierr := a.Runner.Run(ctx, "ip", "link", "show", cfg.TunName); ierr != nil {
			add("tun_interface", false, fmt.Sprintf("interface %s not active", cfg.TunName))
		} else {
			mainActive = true
			st.ServiceState = "active"
			add("tun_interface", true, fmt.Sprintf("interface %s up", cfg.TunName))
		}
	}

	a.appendOrchestrationDoctorChecks(ctx, cfg, peerList, mainActive, mainPID, add)

	failedChecks := 0
	for _, chk := range doc.Checks {
		if !chk.OK {
			failedChecks++
			a.logger().Warn("doctor check failed",
				logging.KeyEvent, "doctor_check_failed",
				"check", chk.Name,
				"detail", chk.Detail,
			)
		} else if strings.HasPrefix(chk.Detail, "warning:") {
			a.logger().Warn("doctor check reported warning",
				logging.KeyEvent, "doctor_check_warning",
				"check", chk.Name,
				"detail", chk.Detail,
			)
		}
	}
	if !doc.Healthy {
		a.logger().Warn("node doctor reported unhealthy state",
			logging.KeyEvent, "doctor_unhealthy",
			"failed_count", failedChecks,
			"total_checks", len(doc.Checks),
		)
	}

	var userUsage []ControlUserUsage
	if sock := strings.TrimSpace(cfg.ControlSocket); sock != "" && fileExists(sock) {
		if usage, uerr := fetchUsersViaControlSocket(ctx, sock); uerr == nil {
			userUsage = usage
		}
	}

	return ProbeReport{
		Status:    &st,
		Doctor:    doc,
		UserUsage: userUsage,
	}
}

// Reload applies peers.toml changes to the running tsubasa-tun process via its
// Unix control socket without interrupting active sessions, falling back to a
// systemd restart only when the control socket is unavailable in systemd mode.
func (a *App) Reload(ctx context.Context) (ReloadResult, error) {
	cfg, err := config.Load(a.paths().NodeJSONPath())
	if err != nil {
		return ReloadResult{}, err
	}
	return a.reloadService(ctx, cfg)
}

type DoctorCheck struct {
	Name   string `json:"name"`
	OK     bool   `json:"ok"`
	Detail string `json:"detail"`
}

type DoctorReport struct {
	Healthy bool          `json:"healthy"`
	Checks  []DoctorCheck `json:"checks"`
}

func (a *App) Doctor(ctx context.Context) DoctorReport {
	return a.Probe(ctx).Doctor
}

func (a *App) appendOrchestrationDoctorChecks(
	ctx context.Context,
	cfg config.NodeConfig,
	peerList []peers.Peer,
	mainActive bool,
	mainPID int,
	add func(name string, ok bool, detail string),
) {
	if site := strings.TrimSpace(cfg.LookSite); site != "" {
		checkFn := a.CheckLookSite
		if checkFn == nil {
			checkFn = defaultCheckLookSite
		}
		if err := checkFn(ctx, site); err != nil {
			add("look_site", false, fmt.Sprintf("%s unreachable: %v", site, err))
		} else {
			add("look_site", true, fmt.Sprintf("%s reachable", site))
		}
		match, rerr := a.checkLookSiteSharedCDN(ctx, cfg)
		switch {
		case rerr != nil:
			// Transient DNS failures during periodic probe/peers-sync doctor runs emit a warning
			// instead of marking the node down or rolling back peers.toml; install remains fail-closed.
			add("look_site_cdn", true, fmt.Sprintf("warning: could not resolve %s for shared-CDN check: %v", site, rerr))
		case match != nil && cfg.AllowSharedCDNLookSite:
			add("look_site_cdn", true, fmt.Sprintf("warning: %s resolves to %s shared CDN IP %s (%s) (explicitly allowed via --allow-shared-cdn-look-site; ProxyIP abuse risk remains)", site, match.Provider, match.Addr, match.Prefix))
		case match != nil:
			add("look_site_cdn", false, fmt.Sprintf("%s resolves to %s shared CDN IP %s (%s); unauthenticated TCP/QUIC probe forwarding can be abused as an open %s reverse proxy (ProxyIP); switch look-site to a self-hosted SNI-locked site or single-tenant origin", site, match.Provider, match.Addr, match.Prefix, match.Provider))
		default:
			add("look_site_cdn", true, fmt.Sprintf("%s does not resolve to known shared multi-tenant CDN ranges (Cloudflare)", site))
		}
	}

	if carry := strings.TrimSpace(cfg.CarryListen); carry != "" {
		first, last, ok := cfg.CarryPorts()
		if !ok {
			add("carry_listen", false, fmt.Sprintf("invalid carry_listen %q", carry))
		} else if cfg.CarryPassword == "" {
			add("carry_listen", false, "carry_password is empty")
		} else {
			collidingPeer := ""
			for _, peer := range peerList {
				if peer.Password == cfg.CarryPassword {
					collidingPeer = peer.Name
					break
				}
			}
			if collidingPeer != "" {
				add("carry_listen", false, fmt.Sprintf("carry_password matches peer %q password", collidingPeer))
			} else if mainActive && a.Runner != nil {
				if _, err := a.Runner.LookPath("ss"); err == nil {
					res, serr := a.Runner.Run(ctx, "ss", "-H", "-ulnp", fmt.Sprintf("sport = :%d", first))
					if serr != nil {
						add("carry_listen", false, fmt.Sprintf("inspect carry_listen port %d: %v", first, serr))
					} else {
						owners := netops.ParseSSListeningOwners(res.Stdout)
						if len(owners) == 0 {
							add("carry_listen", false, fmt.Sprintf("carry_listen %s (udp/%d) is not listening", carry, first))
						} else if mainPID > 0 && !ownersContainPID(owners, mainPID) {
							add("carry_listen", false, fmt.Sprintf("carry_listen udp/%d owned by unexpected process (expected pid %d)", first, mainPID))
						} else if last > first {
							add("carry_listen", true, fmt.Sprintf("%s listening (udp/%d-%d)", carry, first, last))
						} else {
							add("carry_listen", true, fmt.Sprintf("%s listening (udp/%d)", carry, first))
						}
					}
				} else {
					add("carry_listen", true, fmt.Sprintf("%s configured", carry))
				}
			} else {
				add("carry_listen", true, fmt.Sprintf("%s configured", carry))
			}
		}
	}

	if cfg.WireUsesFakeTCP() {
		var issues []string
		rstTool := ""
		if a.Runner != nil {
			if _, err := a.Runner.LookPath("iptables"); err == nil {
				rstTool = "iptables"
			} else if _, err := a.Runner.LookPath("nft"); err == nil {
				rstTool = "nft"
			} else {
				issues = append(issues, "neither iptables nor nft found for kernel RST suppression")
			}
		}
		if cfg.DeployMode == config.DeployModeSystemd {
			unitPath := system.UnitPath(a.SystemdDir, system.UnitMainService)
			if raw, rerr := os.ReadFile(unitPath); rerr == nil {
				if !strings.Contains(string(raw), "CAP_NET_RAW") {
					issues = append(issues, fmt.Sprintf("%s missing CAP_NET_RAW", system.UnitMainService))
				}
			}
		}
		capFn := a.CheckFakeTCPCap
		if capFn == nil {
			capFn = defaultCheckFakeTCPCap
		}
		if hasCap, supported, cerr := capFn(mainPID); cerr != nil {
			issues = append(issues, fmt.Sprintf("check CAP_NET_RAW: %v", cerr))
		} else if supported && !hasCap {
			issues = append(issues, "CAP_NET_RAW is not in effective capabilities")
		}
		if len(issues) > 0 {
			add("faketcp", false, strings.Join(issues, "; "))
		} else {
			detail := fmt.Sprintf("transport=%s ready", cfg.EffectiveWireTransport())
			if rstTool != "" {
				detail += fmt.Sprintf(" (rst-drop=%s)", rstTool)
			}
			add("faketcp", true, detail)
		}
		a.appendFakeTCPPortDoctorCheck(ctx, cfg, mainActive, mainPID, add)
	}

	a.appendControlSocketDoctorCheck(cfg, add)
	if cfg.Look == config.LookQUIC {
		switch {
		case cfg.UDPPortRangeEnabled():
			add("look_quic_spare_ports", true, fmt.Sprintf("multi-port range %s available for CapElsewhere SNI-block failover", cfg.UDPPortDisplay()))
		case cfg.FreePortFallback:
			add("look_quic_spare_ports", true, fmt.Sprintf("free_port_fallback delegated via firewall=true (table inet tsubasa_%d) for CapElsewhere spare ports", cfg.UDPPort))
		default:
			add("look_quic_spare_ports", true, "warning: look=quic on a single UDP port without --free-port-fallback has no spare ports for fast SNI-block failover (CapElsewhere); configure --udp-port-end or enable --free-port-fallback")
		}
	}
	a.appendMeshDoctorCheck(cfg, add)
	a.appendMeshRelayPeersDoctorCheck(cfg, peerList, add)
}

func (a *App) appendMeshRelayPeersDoctorCheck(
	cfg config.NodeConfig,
	peerList []peers.Peer,
	add func(name string, ok bool, detail string),
) {
	var relayPeers []string
	for _, peer := range peerList {
		if to := strings.TrimSpace(peer.To); to != "" {
			relayPeers = append(relayPeers, fmt.Sprintf("%s->%s", peer.Name, to))
		}
	}
	if len(relayPeers) == 0 {
		return
	}
	if strings.TrimSpace(cfg.MeshDir) == "" {
		add("mesh_relay_peers", false, fmt.Sprintf("%d peer(s) [%s] forward via mesh 'to', but mesh_dir is not enabled on this node (re-run install with --mesh-dir)", len(relayPeers), strings.Join(relayPeers, ", ")))
		return
	}
	add("mesh_relay_peers", true, fmt.Sprintf("%d mesh relay peer(s) configured (%s)", len(relayPeers), strings.Join(relayPeers, ", ")))
}

func (a *App) appendControlSocketDoctorCheck(
	cfg config.NodeConfig,
	add func(name string, ok bool, detail string),
) {
	sock := strings.TrimSpace(cfg.ControlSocket)
	if sock == "" {
		return
	}
	if len(sock) > config.MaxControlSocketPathLen {
		a.logger().Warn("control socket path exceeds Unix socket length limit",
			logging.KeyEvent, "doctor_control_socket_checked",
			"ok", false,
			"control_socket", sock,
			"path_len", len(sock),
			"max_len", config.MaxControlSocketPathLen,
		)
		add("control_socket", false, fmt.Sprintf("%s length %d exceeds Unix socket limit (%d bytes)", sock, len(sock), config.MaxControlSocketPathLen))
		return
	}
	info, err := os.Lstat(sock)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			add("control_socket", true, fmt.Sprintf("%s configured (socket absent until tsubasa-tun starts)", sock))
			return
		}
		add("control_socket", false, fmt.Sprintf("stat %s failed: %v", sock, err))
		return
	}
	if info.Mode()&os.ModeSocket == 0 {
		add("control_socket", false, fmt.Sprintf("%s exists and is not a Unix domain socket", sock))
		return
	}
	perm := info.Mode().Perm()
	if runtime.GOOS != "windows" && perm&0o007 != 0 {
		a.logger().Warn("control socket exposes world permissions",
			logging.KeyEvent, "doctor_control_socket_checked",
			"ok", false,
			"control_socket", sock,
			"mode", fmt.Sprintf("%04o", perm),
		)
		add("control_socket", false, fmt.Sprintf("%s has overly broad mode %04o (world access must be disabled; expected 0600 or 0660)", sock, perm))
		return
	}
	a.logger().Info("checked control socket security",
		logging.KeyEvent, "doctor_control_socket_checked",
		"ok", true,
		"control_socket", sock,
		"mode", fmt.Sprintf("%04o", perm),
	)
	add("control_socket", true, fmt.Sprintf("%s ready (unix socket, mode %04o)", sock, perm))
}

func (a *App) appendNFTablesFeaturesDoctorCheck(
	ctx context.Context,
	cfg config.NodeConfig,
	add func(name string, ok bool, detail string),
) {
	status, ok, err := netops.InspectNFTablesFeatures(ctx, a.Runner)
	if err != nil || !ok {
		return
	}
	delegated := cfg.DelegatesHostFirewall()
	wantFlood := !delegated && cfg.EffectiveUDPFloodGuard() && (cfg.WireUsesUDP() || strings.TrimSpace(cfg.CarryListen) != "")
	wantOpenNAT := cfg.OpenNAT

	var active, missing []string
	if netops.HasSourcePortIsolationPool(cfg) {
		if status.HasSourcePortIsolation {
			active = append(active, "source_port_isolation")
		} else {
			missing = append(missing, "source_port_isolation")
		}
	}
	if status.HasConfusedTCPGuard {
		active = append(active, "confused_tcp_guard")
	} else {
		missing = append(missing, "confused_tcp_guard")
	}
	if wantFlood {
		if status.HasUDPFloodGuard {
			active = append(active, "udp_flood_guard")
		} else {
			missing = append(missing, "udp_flood_guard")
		}
	}
	if delegated {
		tsStatus, tsErr := netops.InspectTsubasaFirewallTable(ctx, a.Runner, cfg.UDPPort)
		if tsErr == nil && tsStatus.Present {
			if tsStatus.HasStrangerGuard {
				active = append(active, fmt.Sprintf("udp_flood_guard(%s)", tsStatus.TableName))
			} else if cfg.EffectiveUDPFloodGuard() {
				missing = append(missing, "udp_flood_guard")
			}
			if tsStatus.HasFreePortRedirect {
				active = append(active, fmt.Sprintf("free_port_fallback(%s)", tsStatus.TableName))
			} else {
				missing = append(missing, "free_port_fallback")
			}
		} else {
			missing = append(missing, fmt.Sprintf("free_port_fallback(%s)", tsStatus.TableName))
		}
	}
	if wantOpenNAT {
		if status.HasOpenNAT {
			active = append(active, "open_nat")
		} else {
			missing = append(missing, "open_nat")
		}
	}
	if len(missing) > 0 {
		add("nftables_features", true, fmt.Sprintf("warning: configured nftables feature(s) [%s] not active in table inet %s / delegated tsubasa table (host kernel/nftables may lack dynamic maps or masquerade port ranges, or ruleset/service needs reload)", strings.Join(missing, ", "), netops.NFTTableName))
		return
	}
	add("nftables_features", true, fmt.Sprintf("active features: %s", strings.Join(active, ", ")))
}

func (a *App) appendFakeTCPPortDoctorCheck(
	ctx context.Context,
	cfg config.NodeConfig,
	mainActive bool,
	mainPID int,
	add func(name string, ok bool, detail string),
) {
	if a.Runner == nil {
		return
	}
	udpEnd := cfg.EffectiveUDPPortEnd()
	ownersByPort, supported, serr := netops.InspectListeningOwnersRange(ctx, a.Runner, "tcp", cfg.UDPPort, udpEnd)
	if !supported {
		add("faketcp_tcp_ports", true, "ss unavailable; skipped FakeTCP TCP port ownership check")
		return
	}
	if serr != nil {
		add("faketcp_tcp_ports", false, fmt.Sprintf("tcp/%s inspect failed: %v; tsubasa-tun v313+ FakeTCP requires exclusive TCP port ownership or silently falls back to UDP", cfg.UDPPortDisplay(), serr))
		return
	}
	var conflicts []string
	for port := cfg.UDPPort; ; port++ {
		for _, owner := range ownersByPort[port] {
			if isExternalFakeTCPOwner(owner, mainActive, mainPID) {
				conflicts = append(conflicts, fmt.Sprintf("tcp/%d occupied by %s", port, owner.String()))
			}
		}
		if port == udpEnd {
			break
		}
	}
	if len(conflicts) > 0 {
		add("faketcp_tcp_ports", false, fmt.Sprintf("%s; tsubasa-tun v313+ FakeTCP requires exclusive TCP port ownership or silently falls back to UDP", strings.Join(conflicts, "; ")))
		return
	}
	add("faketcp_tcp_ports", true, fmt.Sprintf("tcp/%s clear for FakeTCP", cfg.UDPPortDisplay()))
}

func isExternalFakeTCPOwner(owner netops.PortOwner, mainActive bool, mainPID int) bool {
	if mainPID > 0 && owner.PID > 0 {
		return owner.PID != mainPID
	}
	if owner.Process != "" {
		return owner.Process != "tsubasa-tun"
	}
	return !mainActive
}

func ownersContainPID(owners []netops.PortOwner, pid int) bool {
	for _, o := range owners {
		if o.PID == pid {
			return true
		}
	}
	return false
}

func (a *App) checkLookSiteSharedCDN(ctx context.Context, cfg config.NodeConfig) (*netops.SharedCDNMatch, error) {
	site := strings.TrimSpace(cfg.LookSite)
	if site == "" {
		return nil, nil
	}
	host, _, err := net.SplitHostPort(site)
	if err != nil {
		return nil, err
	}
	resolveFn := a.ResolveLookSiteIPs
	if resolveFn == nil {
		resolveFn = netops.ResolveHostIPs
	}
	addrs, err := resolveFn(ctx, host)
	if err != nil {
		return nil, err
	}
	if len(addrs) == 0 {
		return nil, fmt.Errorf("no IP addresses resolved for look-site host %q", host)
	}
	if match, ok := netops.FindSharedCDN(addrs); ok {
		return &match, nil
	}
	return nil, nil
}

func defaultCheckLookSite(ctx context.Context, target string) error {
	dialCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	var d net.Dialer
	conn, err := d.DialContext(dialCtx, "tcp", target)
	if err != nil {
		return err
	}
	return conn.Close()
}

// defaultCheckFakeTCPCap checks bit 13 (CAP_NET_RAW) in CapEff from /proc/<pid>/status on Linux.
func defaultCheckFakeTCPCap(pid int) (hasCap bool, supported bool, err error) {
	if runtime.GOOS != "linux" {
		return false, false, nil
	}
	statusPath := "/proc/self/status"
	if pid > 0 {
		statusPath = fmt.Sprintf("/proc/%d/status", pid)
	}
	raw, err := os.ReadFile(statusPath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return false, false, nil
		}
		return false, true, err
	}
	for line := range strings.SplitSeq(string(raw), "\n") {
		val, ok := strings.CutPrefix(line, "CapEff:")
		if !ok {
			continue
		}
		mask, perr := strconv.ParseUint(strings.TrimSpace(val), 16, 64)
		if perr != nil {
			return false, true, perr
		}
		const capNetRawBit = 13
		return (mask & (1 << capNetRawBit)) != 0, true, nil
	}
	return false, false, nil
}

func (a *App) PeersList() ([]peers.Peer, error) {
	cfg, err := config.Load(a.paths().NodeJSONPath())
	if err != nil {
		return nil, err
	}
	return a.peerStore(cfg).List()
}

func (a *App) PeersAdd(ctx context.Context, opts peers.AddOptions, noReload bool) (peers.Peer, link.ShareLink, error) {
	cfg, err := config.Load(a.paths().NodeJSONPath())
	if err != nil {
		return peers.Peer{}, link.ShareLink{}, err
	}
	if to := strings.TrimSpace(opts.To); to != "" && strings.TrimSpace(cfg.MeshDir) == "" {
		return peers.Peer{}, link.ShareLink{}, fmt.Errorf("cannot add mesh relay peer (--to %s): mesh_dir is not configured on this node (enable --mesh-dir via install first)", to)
	}
	created, err := a.peerStore(cfg).Add(opts)
	if err != nil {
		return peers.Peer{}, link.ShareLink{}, err
	}
	if rerr := a.maybeReloadService(ctx, cfg, noReload); rerr != nil {
		return created, link.ShareLink{}, rerr
	}
	if strings.TrimSpace(created.To) != "" {
		return created, link.ShareLink{
			PeerName: created.Name,
			NodeName: cfg.NodeName,
		}, nil
	}
	sh, err := link.BuildWithOptions(cfg, created, link.BuildOptions{Logger: a.logger()})
	return created, sh, err
}

func (a *App) PeersRemove(ctx context.Context, name string, noReload bool) error {
	cfg, err := config.Load(a.paths().NodeJSONPath())
	if err != nil {
		return err
	}
	if err := a.peerStore(cfg).Remove(name); err != nil {
		return err
	}
	return a.maybeReloadService(ctx, cfg, noReload)
}

func (a *App) PeersRevoke(ctx context.Context, name, reason string, noReload bool) error {
	cfg, err := config.Load(a.paths().NodeJSONPath())
	if err != nil {
		return err
	}
	if err := a.peerStore(cfg).Revoke(name, reason); err != nil {
		return err
	}
	return a.maybeReloadService(ctx, cfg, noReload)
}

func (a *App) PeersRestore(ctx context.Context, name string, noReload bool) error {
	cfg, err := config.Load(a.paths().NodeJSONPath())
	if err != nil {
		return err
	}
	if err := a.peerStore(cfg).Restore(name); err != nil {
		return err
	}
	return a.maybeReloadService(ctx, cfg, noReload)
}

func (a *App) PeersRotate(ctx context.Context, name, newPassword string, noReload bool) (peers.Peer, link.ShareLink, error) {
	cfg, err := config.Load(a.paths().NodeJSONPath())
	if err != nil {
		return peers.Peer{}, link.ShareLink{}, err
	}
	updated, err := a.peerStore(cfg).Rotate(name, newPassword)
	if err != nil {
		return peers.Peer{}, link.ShareLink{}, err
	}
	if rerr := a.maybeReloadService(ctx, cfg, noReload); rerr != nil {
		return updated, link.ShareLink{}, rerr
	}
	sh, err := link.BuildWithOptions(cfg, updated, link.BuildOptions{Logger: a.logger()})
	return updated, sh, err
}

func (a *App) Link(peerName string, all bool, transport string) ([]link.ShareLink, error) {
	return a.LinkWithOptions(peerName, all, link.BuildOptions{Transport: transport})
}

func (a *App) LinkWithOptions(peerName string, all bool, opts link.BuildOptions) ([]link.ShareLink, error) {
	if opts.Logger == nil {
		opts.Logger = a.logger()
	}
	cfg, err := config.Load(a.paths().NodeJSONPath())
	if err != nil {
		return nil, err
	}
	store := a.peerStore(cfg)
	if all {
		list, lerr := store.List()
		if lerr != nil {
			return nil, lerr
		}
		out := make([]link.ShareLink, 0, len(list))
		for _, peer := range list {
			if peer.Revoked() {
				continue
			}
			if to := strings.TrimSpace(peer.To); to != "" {
				opts.Logger.Info("skipped mesh relay peer while building share links",
					logging.KeyEvent, "share_link_skipped_mesh_relay",
					"node", cfg.NodeName,
					"peer", peer.Name,
					"to", to,
				)
				continue
			}
			sh, berr := link.BuildWithOptions(cfg, peer, opts)
			if berr != nil {
				return nil, berr
			}
			out = append(out, sh)
		}
		return out, nil
	}
	if strings.TrimSpace(peerName) == "" {
		peerName = config.DefaultPeerName
	}
	peer, err := store.Get(peerName)
	if err != nil {
		return nil, err
	}
	if peer.Revoked() {
		return nil, fmt.Errorf("peer %q is revoked (%s)", peer.Name, peer.Refuse)
	}
	sh, err := link.BuildWithOptions(cfg, peer, opts)
	if err != nil {
		return nil, err
	}
	return []link.ShareLink{sh}, nil
}

type CertRenewResult struct {
	Renewed  bool             `json:"renewed"`
	CertInfo tlsutil.CertInfo `json:"cert_info"`
}

func (a *App) CertInfo() (tlsutil.CertInfo, error) {
	p := a.paths()
	return tlsutil.InspectCertFile(p.CertPath(), p.KeyPath(), a.now())
}

func (a *App) CertRenew(ctx context.Context, force bool) (CertRenewResult, error) {
	p := a.paths()
	unlock, err := system.LockFile(p.ACMELockPath())
	if err != nil {
		return CertRenewResult{}, fmt.Errorf("acquire acme renewal lock: %w", err)
	}
	defer func() { _ = unlock() }()

	cfg, err := config.Load(p.NodeJSONPath())
	if err != nil {
		return CertRenewResult{}, err
	}
	if cfg.TLSMode != config.TLSModeACME {
		return CertRenewResult{}, fmt.Errorf("cert renew requires tls_mode=acme (current mode: %s)", cfg.TLSMode)
	}
	needs, info, nerr := tlsutil.NeedsRenewal(p.CertPath(), p.KeyPath(), tlsutil.DefaultRenewBefore, a.now())
	if nerr == nil && !needs && !force {
		return CertRenewResult{Renewed: false, CertInfo: info}, nil
	}

	// For tls-alpn-01 on port 443, stop only the AnyTLS fallback service so UDP tsubasa-tun
	// stays online without interruption, and guarantee restart with a non-cancelled context.
	yieldedFallback := false
	if cfg.DeployMode == config.DeployModeSystemd && fallbackEnabled(cfg) && cfg.ACMEChallenge == config.ACMEChallengeTLSALPN01 && cfg.TCPPort == 443 {
		if serr := system.SystemctlStop(ctx, a.Runner, system.UnitFallbackService); serr != nil {
			return CertRenewResult{}, fmt.Errorf("stop %s before tls-alpn-01 renewal: %w", system.UnitFallbackService, serr)
		}
		yieldedFallback = true
		defer func() {
			if yieldedFallback {
				restoreCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 15*time.Second)
				defer cancel()
				_ = system.SystemctlStart(restoreCtx, a.Runner, system.UnitFallbackService)
			}
		}()
	}

	addr, chalPort := a.acmeChallengeEndpoint(cfg)
	if perr := tlsutil.CheckPortAvailable(addr); perr != nil {
		return CertRenewResult{}, fmt.Errorf("acme renewal preflight failed: %w", perr)
	}

	closePort := func() {}
	if cfg.FirewallBackend != "" && cfg.FirewallBackend != config.FirewallNone {
		// Port 443 is already open when tcp_port == 443; only open ephemeral challenge port (e.g. 80/tcp).
		if cfg.ACMEChallenge == config.ACMEChallengeHTTP01 || cfg.TCPPort != chalPort {
			var fwErr error
			closePort, fwErr = netops.OpenACMEChallengePort(ctx, a.Runner, cfg.FirewallBackend, chalPort)
			if fwErr != nil {
				return CertRenewResult{}, fmt.Errorf("open firewall for acme renewal: %w", fwErr)
			}
		}
	}
	defer closePort()

	renewedInfo, err := tlsutil.ObtainACMECert(ctx, tlsutil.ACMEConfig{
		Domain:         cfg.Domain,
		Email:          cfg.ACMEEmail,
		Challenge:      cfg.ACMEChallenge,
		DirectoryURL:   cfg.ACMEDirectory,
		AccountKeyPath: p.ACMEAccountKeyPath(),
		CertPath:       p.CertPath(),
		KeyPath:        p.KeyPath(),
		HTTPAddr:       a.ACMEHTTPAddr,
		TLSALPNAddr:    a.ACMETLSAddr,
		HTTPClient:     a.HTTPClient,
	})
	if err != nil {
		return CertRenewResult{}, err
	}

	cfg.TLSPin = renewedInfo.SHA256Pin
	cfg.UpdatedAt = a.now()
	if serr := config.Save(p.NodeJSONPath(), cfg); serr != nil {
		return CertRenewResult{}, serr
	}

	if cfg.DeployMode == config.DeployModeSystemd && fallbackEnabled(cfg) {
		if yieldedFallback {
			if serr := system.SystemctlStart(ctx, a.Runner, system.UnitFallbackService); serr != nil {
				return CertRenewResult{}, fmt.Errorf("start %s after renewal: %w", system.UnitFallbackService, serr)
			}
			yieldedFallback = false
		} else {
			if rerr := system.SystemctlReload(ctx, a.Runner, system.UnitFallbackService); rerr != nil {
				if fallbackErr := system.SystemctlRestart(ctx, a.Runner, system.UnitFallbackService); fallbackErr != nil {
					return CertRenewResult{}, fmt.Errorf("reload %s after renewal: %w", system.UnitFallbackService, fallbackErr)
				}
			}
		}
	}

	a.logger().Info("ACME certificate renewed",
		logging.KeyEvent, "cert_renewed",
		"domain", cfg.Domain,
		"not_after", renewedInfo.NotAfter.Format(time.RFC3339),
	)
	return CertRenewResult{Renewed: true, CertInfo: renewedInfo}, nil
}

func (a *App) Uninstall(ctx context.Context, purge bool) error {
	p := a.paths()
	cfg, cfgErr := config.Load(p.NodeJSONPath())

	var errs []error
	units := []string{
		system.UnitRenewTimer,
		system.UnitRenewService,
		system.UnitFallbackService,
		system.UnitMainService,
		system.UnitNFTService,
	}
	for _, unit := range units {
		unitPath := system.UnitPath(a.SystemdDir, unit)
		if fileExists(unitPath) {
			if a.Runner != nil {
				_ = system.SystemctlDisableStop(ctx, a.Runner, unit)
			}
			if err := os.Remove(unitPath); err != nil && !errors.Is(err, os.ErrNotExist) {
				errs = append(errs, err)
			}
		}
	}
	if a.Runner != nil {
		if _, err := a.Runner.LookPath("systemctl"); err == nil {
			_ = system.SystemctlDaemonReload(ctx, a.Runner)
		}
		if _, err := a.Runner.LookPath("nft"); err == nil {
			if err := netops.RemoveNFTables(ctx, a.Runner); err != nil {
				errs = append(errs, err)
			}
		}
		if cfgErr == nil && cfg.FirewallBackend != "" && cfg.FirewallBackend != config.FirewallNone {
			var fwErr error
			if cfg.FirewallRulesTracked {
				fwErr = netops.ApplyFirewallCloseRules(ctx, a.Runner, cfg.FirewallBackend, cfg.ManagedFirewallRules)
			} else {
				fwErr = netops.ApplyFirewallClose(ctx, a.Runner, cfg.FirewallBackend, cfg)
			}
			if fwErr != nil {
				errs = append(errs, fwErr)
			}
		}
	}

	if err := os.Remove(a.SysctlPath); err != nil && !errors.Is(err, os.ErrNotExist) {
		errs = append(errs, err)
	}
	if a.ModulesLoadPath != "" {
		if err := os.Remove(a.ModulesLoadPath); err != nil && !errors.Is(err, os.ErrNotExist) {
			errs = append(errs, err)
		}
	}

	if purge {
		if err := os.RemoveAll(p.ConfigDir); err != nil {
			errs = append(errs, err)
		}
		if err := os.RemoveAll(p.StateDir); err != nil {
			errs = append(errs, err)
		}
	}

	a.logger().Info("tsubasax-node uninstalled",
		logging.KeyEvent, "uninstall_completed",
		"purge", purge,
	)
	return errors.Join(errs...)
}

func (a *App) detectBBR(ctx context.Context) bool {
	if a.BBRAvailable == nil {
		return false
	}
	if a.BBRAvailable() {
		return true
	}
	if a.TryLoadBBR != nil && a.TryLoadBBR(ctx) {
		return a.BBRAvailable()
	}
	return false
}

func (a *App) maybeReloadService(ctx context.Context, cfg config.NodeConfig, noReload bool) error {
	if noReload {
		return nil
	}
	if cfg.DeployMode != config.DeployModeSystemd {
		if sock := strings.TrimSpace(cfg.ControlSocket); sock != "" && fileExists(sock) {
			if err := reloadViaControlSocket(ctx, sock); err != nil {
				if ctx.Err() != nil {
					return ctx.Err()
				}
				if _, ok := errors.AsType[*controlReloadHTTPError](err); ok {
					return err
				}
				a.logger().Warn("tsubasa control socket unavailable in non-systemd mode",
					logging.KeyEvent, "control_reload_warning",
					"control_socket", sock,
					logging.KeyErr, err,
				)
			}
		}
		return nil
	}
	_, err := a.reloadService(ctx, cfg)
	return err
}

func (a *App) reloadFallbackIfActive(ctx context.Context, cfg config.NodeConfig) {
	if cfg.DeployMode != config.DeployModeSystemd || !fallbackEnabled(cfg) || a.Runner == nil {
		return
	}
	if _, active := system.SystemctlIsActive(ctx, a.Runner, system.UnitFallbackService); !active {
		return
	}
	if err := system.SystemctlReload(ctx, a.Runner, system.UnitFallbackService); err != nil {
		a.logger().Warn("failed to hot-reload anytls fallback service peers",
			logging.KeyEvent, "fallback_reload_warning",
			"unit", system.UnitFallbackService,
			logging.KeyErr, err,
		)
	}
}

func (a *App) reloadService(ctx context.Context, cfg config.NodeConfig) (ReloadResult, error) {
	if sock := strings.TrimSpace(cfg.ControlSocket); sock != "" && fileExists(sock) {
		err := reloadViaControlSocket(ctx, sock)
		if err == nil {
			a.reloadFallbackIfActive(ctx, cfg)
			a.logger().Info("reloaded peers via tsubasa control socket without interrupting active sessions",
				logging.KeyEvent, "peers_hot_reloaded",
				"control_socket", sock,
			)
			return ReloadResult{Method: "control_socket", ControlSocket: sock}, nil
		}
		if ctx.Err() != nil {
			return ReloadResult{}, ctx.Err()
		}
		if cfg.DeployMode != config.DeployModeSystemd {
			return ReloadResult{}, fmt.Errorf("control socket reload %s: %w", sock, err)
		}
		a.logger().Warn("tsubasa control socket reload failed, falling back to systemd restart",
			logging.KeyEvent, "control_reload_fallback",
			"control_socket", sock,
			logging.KeyErr, err,
		)
	} else if cfg.DeployMode != config.DeployModeSystemd {
		return ReloadResult{}, errors.New("tsubasa control socket is unavailable for non-systemd hot reload")
	}
	if err := system.SystemctlRestart(ctx, a.Runner, system.UnitMainService); err != nil {
		return ReloadResult{}, fmt.Errorf("reload %s: %w", system.UnitMainService, err)
	}
	a.reloadFallbackIfActive(ctx, cfg)
	return ReloadResult{Method: "systemd_restart"}, nil
}

type controlReloadHTTPError struct {
	StatusCode int
	Body       string
}

func (e *controlReloadHTTPError) Error() string {
	return fmt.Sprintf("control reload returned HTTP %d: %s", e.StatusCode, e.Body)
}

func reloadViaControlSocket(ctx context.Context, socketPath string) error {
	// Upstream POST /v1/reload synchronously derives Argon2id keys for all peers (up to 64 on a 1-vCPU VPS).
	reqCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	transport := &http.Transport{
		DisableKeepAlives: true,
		DialContext: func(dialCtx context.Context, _, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(dialCtx, "unix", socketPath)
		},
	}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport}
	req, err := http.NewRequestWithContext(reqCtx, http.MethodPost, "http://localhost/v1/reload", nil)
	if err != nil {
		return err
	}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
	if resp.StatusCode != http.StatusOK {
		return &controlReloadHTTPError{
			StatusCode: resp.StatusCode,
			Body:       strings.TrimSpace(string(body)),
		}
	}
	return nil
}

type controlAbout struct {
	Program string `json:"program"`
	Version string `json:"version"`
	Began   string `json:"began"`
}

func fetchAboutViaControlSocket(ctx context.Context, socketPath string) (controlAbout, error) {
	reqCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	transport := &http.Transport{
		DisableKeepAlives: true,
		DialContext: func(dialCtx context.Context, _, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(dialCtx, "unix", socketPath)
		},
	}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport}
	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, "http://localhost/v1/about", nil)
	if err != nil {
		return controlAbout{}, err
	}
	resp, err := client.Do(req)
	if err != nil {
		return controlAbout{}, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 16*1024))
	if err != nil {
		return controlAbout{}, err
	}
	if resp.StatusCode != http.StatusOK {
		return controlAbout{}, &controlReloadHTTPError{
			StatusCode: resp.StatusCode,
			Body:       strings.TrimSpace(string(body)),
		}
	}
	var about controlAbout
	if err := json.Unmarshal(body, &about); err != nil {
		return controlAbout{}, fmt.Errorf("decode control /v1/about: %w", err)
	}
	return about, nil
}

func (a *App) waitForHotReloadBeganAdvance(ctx context.Context, socketPath, prevBegan string) (string, bool, error) {
	window := a.HotReloadVerifyWindow
	if window <= 0 {
		window = defaultHotReloadVerifyWindow
	}
	poll := a.HotReloadPollInterval
	if poll <= 0 {
		poll = defaultHotReloadPollInterval
	}
	deadline := time.NewTimer(window)
	defer deadline.Stop()
	ticker := time.NewTicker(poll)
	defer ticker.Stop()

	for {
		if about, err := fetchAboutViaControlSocket(ctx, socketPath); err == nil && about.Began != "" && about.Began != prevBegan {
			return about.Began, true, nil
		}
		if ctx.Err() != nil {
			return "", false, ctx.Err()
		}
		select {
		case <-ctx.Done():
			return "", false, ctx.Err()
		case <-deadline.C:
			return "", false, nil
		case <-ticker.C:
		}
	}
}

func fetchUsersViaControlSocket(ctx context.Context, socketPath string) ([]ControlUserUsage, error) {
	reqCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	transport := &http.Transport{
		DisableKeepAlives: true,
		DialContext: func(dialCtx context.Context, _, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(dialCtx, "unix", socketPath)
		},
	}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport}
	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, "http://localhost/v1/users", nil)
	if err != nil {
		return nil, err
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	const maxControlUsersBody = 1 << 20
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxControlUsersBody+1))
	if err != nil {
		return nil, err
	}
	if len(body) > maxControlUsersBody {
		return nil, errors.New("control /v1/users response exceeds 1 MiB")
	}
	if resp.StatusCode != http.StatusOK {
		return nil, &controlReloadHTTPError{
			StatusCode: resp.StatusCode,
			Body:       strings.TrimSpace(string(body)),
		}
	}
	var raw []struct {
		Name            string `json:"name"`
		Sessions        int    `json:"sessions"`
		Flows           int    `json:"flows"`
		BytesFromClient uint64 `json:"bytes_from_client"`
		BytesToClient   uint64 `json:"bytes_to_client"`
		Since           string `json:"since"`
	}
	if err := json.Unmarshal(body, &raw); err != nil {
		return nil, fmt.Errorf("decode control /v1/users: %w", err)
	}
	out := make([]ControlUserUsage, 0, len(raw))
	for _, entry := range raw {
		var since time.Time
		if ts := strings.TrimSpace(entry.Since); ts != "" {
			if parsed, perr := time.Parse(time.RFC3339, ts); perr == nil {
				since = parsed.UTC()
			}
		}
		out = append(out, ControlUserUsage{
			Name:            entry.Name,
			Sessions:        entry.Sessions,
			Flows:           entry.Flows,
			BytesFromClient: entry.BytesFromClient,
			BytesToClient:   entry.BytesToClient,
			Since:           since,
		})
	}
	return out, nil
}

func (a *App) writeManagedFile(path string, data []byte, perm os.FileMode, tx *system.Transaction) error {
	existed := fileExists(path)
	var orig []byte
	if existed {
		orig, _ = os.ReadFile(path)
	}
	if err := system.WriteFileAtomic(path, data, perm); err != nil {
		return err
	}
	tx.AddRollback("file:"+path, func() error {
		if existed {
			return system.WriteFileAtomic(path, orig, perm)
		}
		if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		return nil
	})
	return nil
}

func (a *App) writeManagedJSON(path string, cfg config.NodeConfig, tx *system.Transaction) error {
	existed := fileExists(path)
	var orig []byte
	if existed {
		orig, _ = os.ReadFile(path)
	}
	if err := config.Save(path, cfg); err != nil {
		return err
	}
	tx.AddRollback("file:"+path, func() error {
		if existed {
			return system.WriteFileAtomic(path, orig, 0o600)
		}
		if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		return nil
	})
	return nil
}

func fileExists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}
