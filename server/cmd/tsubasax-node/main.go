package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
	"github.com/shiyang1026/TsubasaX/server/internal/node/app"
	"github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/fallback"
	"github.com/shiyang1026/TsubasaX/server/internal/node/link"
	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
	"github.com/shiyang1026/TsubasaX/server/internal/node/supervisor"
)

var (
	buildVersion = "dev"
	buildCommit  = "unknown"
)

func main() {
	os.Exit(runCLI(os.Args[1:], os.Stdout, os.Stderr))
}

func runCLI(args []string, stdout, stderr io.Writer) int {
	return runCLIWithStdin(args, os.Stdin, stdout, stderr)
}

func runCLIWithStdin(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		printUsage(stderr)
		return 2
	}

	switch args[0] {
	case "install":
		return cmdInstall(args[1:], stdin, stdout, stderr)
	case "upgrade":
		return cmdUpgrade(args[1:], stdout, stderr)
	case "status":
		return cmdStatus(args[1:], stdout, stderr)
	case "doctor":
		return cmdDoctor(args[1:], stdout, stderr)
	case "probe":
		return cmdProbe(args[1:], stdout, stderr)
	case "usage":
		return cmdUsage(args[1:], stdout, stderr)
	case "flows":
		return cmdFlows(args[1:], stdout, stderr)
	case "mesh-map":
		return cmdMeshMap(args[1:], stdout, stderr)
	case "reload":
		return cmdReload(args[1:], stdout, stderr)
	case "peers":
		return cmdPeers(args[1:], stdout, stderr)
	case "link":
		return cmdLink(args[1:], stdout, stderr)
	case "mesh":
		return cmdMesh(args[1:], stdout, stderr)
	case "cert":
		return cmdCert(args[1:], stdout, stderr)
	case "serve":
		return cmdServe(args[1:], stdout, stderr)
	case "fallback":
		return cmdFallback(args[1:], stderr)
	case "uninstall":
		return cmdUninstall(args[1:], stdout, stderr)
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
	fmt.Fprintln(w, "Usage: tsubasax-node <install|upgrade|status|doctor|probe|usage|flows|mesh-map|reload|peers|link|mesh|cert|serve|fallback|uninstall|version> [flags]")
}

type commonFlags struct {
	configDir string
	stateDir  string
	logLevel  string
	logFormat string
	asJSON    bool
}

func registerCommonFlags(fs *flag.FlagSet, cf *commonFlags) {
	fs.StringVar(&cf.configDir, "config-dir", config.DefaultConfigDir, "directory for node configuration")
	fs.StringVar(&cf.stateDir, "state-dir", config.DefaultStateDir, "directory for persistent node state")
	fs.StringVar(&cf.logLevel, "log-level", "info", "log level (debug|info|warn|error)")
	fs.StringVar(&cf.logFormat, "log-format", "auto", "log format (auto|json|pretty)")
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
	cfg := logging.DefaultConfig("tsubasax-node")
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

func newApp(cf commonFlags, stderr io.Writer) (*app.App, *slog.Logger, error) {
	logger, err := initLogger(cf, stderr)
	if err != nil {
		return nil, nil, err
	}
	return app.New(config.Paths{
		ConfigDir: cf.configDir,
		StateDir:  cf.stateDir,
	}, logger), logger, nil
}

func writeJSON(w io.Writer, v any) int {
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	if err := enc.Encode(v); err != nil {
		return 1
	}
	return 0
}

func rejectExtraArgs(fs *flag.FlagSet, stderr io.Writer, maxAllowed int) bool {
	if fs.NArg() > maxAllowed {
		fmt.Fprintf(stderr, "unexpected extra arguments: %s (place flags before positional arguments)\n", strings.Join(fs.Args()[maxAllowed:], " "))
		return true
	}
	return false
}

func cmdInstall(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("install", flag.ContinueOnError)
	fs.SetOutput(stderr)

	var cf commonFlags
	registerCommonFlags(fs, &cf)

	opts := app.InstallOptions{
		NodeName:        config.DefaultNodeName,
		DeployMode:      config.DeployModeSystemd,
		UDPPort:         config.DefaultUDPPort,
		TCPPort:         config.DefaultTCPPort,
		HopRange:        "off",
		TunName:         config.DefaultTunName,
		TunCIDR:         config.DefaultTunCIDR,
		TunMTU:          config.DefaultTunMTU,
		Obfs:            true,
		ObfsPrefix:      config.DefaultObfsPrefix,
		Transport:       config.WireTransportUDP,
		FEC:             true,
		HARQ:            true,
		Streams:         true,
		IdleTimeout:     config.DefaultIdleTimeout,
		ACMEChallenge:   config.ACMEChallengeHTTP01,
		TsubasaBin:      config.DefaultTsubasaBin,
		InitialPeerName: config.DefaultPeerName,
	}

	var (
		udpPort, udpPortEnd, tcpPort uint
		carryPasswordStdin           bool
		tailRepair                   bool
		udpFloodGuard                bool
		alsoFlag                     string
	)
	fs.StringVar(&opts.NodeName, "name", opts.NodeName, "node display name for share links")
	fs.StringVar(&opts.DeployMode, "mode", opts.DeployMode, "deployment mode (systemd|docker)")
	fs.StringVar(&opts.PublicHost, "host", "", "public IP or hostname clients connect to")
	fs.StringVar(&opts.Domain, "domain", "", "domain name for automatic Let's Encrypt ACME TLS")
	fs.StringVar(&opts.SNI, "sni", "", "TLS SNI override (optional with --look quic|tls; leave empty for 16-site auto-selection)")
	fs.UintVar(&udpPort, "udp-port", config.DefaultUDPPort, "primary UDP listening port")
	fs.UintVar(&udpPortEnd, "udp-port-end", 0, "optional end port for native multi-port UDP listening (up to 64 ports, 0 disables range)")
	fs.UintVar(&tcpPort, "tcp-port", config.DefaultTCPPort, "TCP/TLS fallback listening port (0 disables)")
	fs.StringVar(&opts.HopRange, "hop-range", opts.HopRange, "legacy nftables UDP port-hopping range START-END or off (default off)")
	fs.StringVar(&opts.TunName, "tun", opts.TunName, "TUN interface name")
	fs.StringVar(&opts.TunCIDR, "tun-cidr", opts.TunCIDR, "IPv4 TUN interface CIDR")
	fs.StringVar(&opts.TunCIDR6, "tun-cidr6", "", "optional IPv6 TUN interface CIDR")
	fs.IntVar(&opts.TunMTU, "tun-mtu", opts.TunMTU, "TUN interface MTU")
	fs.BoolVar(&opts.Obfs, "obfs", true, "enable wire obfuscation")
	fs.StringVar(&opts.ObfsPrefix, "obfs-prefix", opts.ObfsPrefix, "obfs prefix (auto when empty, or tls|none)")
	fs.StringVar(&opts.Transport, "transport", opts.Transport, "server wire transport (udp|faketcp|auto)")
	fs.StringVar(&opts.Look, "look", "", "wire handshake look (quic|tls; sni may be omitted for 16-site auto-selection)")
	fs.StringVar(&opts.LookSite, "look-site", "", "real site host:port for unauthenticated probe forwarding (avoid Cloudflare/shared multi-tenant CDN domains)")
	fs.BoolVar(&opts.AllowSharedCDNLookSite, "allow-shared-cdn-look-site", false, "override safety guard rejecting shared multi-tenant CDN look-site targets")
	fs.StringVar(&opts.CarryListen, "carry-listen", "", "relay chain last-hop UDP listen address (HOST:PORT or HOST:FIRST-LAST)")
	fs.StringVar(&opts.CarryPassword, "carry-password", "", "relay chain last-hop password (prefer --carry-password-stdin or TSUBASA_CARRY_PASSWORD)")
	fs.BoolVar(&carryPasswordStdin, "carry-password-stdin", false, "read carry-password from stdin")
	fs.BoolVar(&opts.ClientToClient, "client-to-client", false, "allow tunnel clients to reach each other through the server (yamabiko v313.33+ peers also need let-in = true)")
	fs.BoolVar(&tailRepair, "tail-repair", true, "send proactive FEC tail repairs behind streams")
	fs.StringVar(&alsoFlag, "also", "", "comma-separated additional entry IP or IP:PORT addresses for share links")
	fs.BoolVar(&opts.FEC, "fec", true, "enable forward error correction")
	fs.BoolVar(&opts.HARQ, "harq", true, "enable HARQ repairs")
	fs.BoolVar(&opts.Streams, "streams", true, "enable TCP streams mode")
	fs.StringVar(&opts.IdleTimeout, "idle", opts.IdleTimeout, "session idle timeout")
	fs.StringVar(&opts.MaxRate, "max-rate", "", "optional egress rate cap (e.g. 200M)")
	fs.StringVar(&opts.ACMEEmail, "acme-email", "", "contact email for ACME registration")
	fs.StringVar(&opts.ACMEChallenge, "acme-challenge", opts.ACMEChallenge, "ACME challenge (http-01|tls-alpn-01)")
	fs.StringVar(&opts.ACMEDirectory, "acme-directory", "", "optional custom ACME directory URL")
	fs.StringVar(&opts.ExternalInterface, "iface", "", "external WAN network interface (auto-detected if empty)")
	fs.StringVar(&opts.TsubasaBin, "tsubasa-bin", opts.TsubasaBin, "path to precompiled tsubasa-tun binary")
	fs.StringVar(&opts.MeshDir, "mesh-dir", "", "optional Mesh self-networking state directory (e.g. /var/lib/tsubasax-node/mesh)")
	fs.StringVar(&opts.MeshOut, "mesh-out", "", "optional Mesh exit route for server clients (NAME or BY>NAME; requires --mesh-dir)")
	fs.BoolVar(&udpFloodGuard, "udp-flood-guard", true, "enable kernel nftables anti-stranger UDP flood rate limiting")
	fs.BoolVar(&opts.FreePortFallback, "free-port-fallback", false, "delegate firewall=true to tsubasa-tun so unoccupied host UDP ports redirect to the single listen port and enable CapElsewhere spare ports (requires transport udp|auto, single port, no hop-range)")
	fs.BoolVar(&opts.OpenNAT, "open-nat", false, "enable Endpoint-Independent (Full-Cone) UDP NAT mapping for P2P games and calls")
	fs.StringVar(&opts.InitialPeerName, "peer", opts.InitialPeerName, "initial peer name")
	fs.StringVar(&opts.InitialPassword, "password", "", "optional initial peer password (random if empty)")
	fs.BoolVar(&opts.PreserveExistingPeers, "preserve-peers", false, "keep existing peers.toml untouched during reinstall")
	fs.BoolVar(&opts.SkipSysctl, "skip-sysctl", false, "skip applying sysctl tuning")
	fs.BoolVar(&opts.SkipNFTables, "skip-nftables", false, "skip applying nftables rules")
	fs.BoolVar(&opts.SkipFirewall, "skip-firewall", false, "skip configuring host firewall")
	fs.BoolVar(&opts.DryRun, "dry-run", false, "validate and preview without modifying the host")

	if err := fs.Parse(args); err != nil {
		return 2
	}
	if rejectExtraArgs(fs, stderr, 0) {
		return 2
	}
	if udpPort == 0 || udpPort > 65535 || udpPortEnd > 65535 || tcpPort > 65535 {
		fmt.Fprintln(stderr, "invalid port: must be within 0..65535 (udp-port >= 1)")
		return 2
	}
	obfsExplicit := false
	tcpPortExplicit := false
	fs.Visit(func(f *flag.Flag) {
		switch f.Name {
		case "obfs":
			obfsExplicit = true
		case "tcp-port":
			tcpPortExplicit = true
		case "mesh-dir":
			opts.MeshDirSet = true
		case "mesh-out":
			opts.MeshOutSet = true
		case "udp-flood-guard":
			opts.UDPFloodGuardSet = true
		case "free-port-fallback":
			opts.FreePortFallbackSet = true
		case "open-nat":
			opts.OpenNATSet = true
		}
	})
	if opts.UDPFloodGuardSet {
		v := udpFloodGuard
		opts.UDPFloodGuard = &v
	}
	if strings.TrimSpace(opts.Look) != "" && !obfsExplicit {
		opts.Obfs = false
	}
	wireTransport := strings.ToLower(strings.TrimSpace(opts.Transport))
	if !tcpPortExplicit && (wireTransport == config.WireTransportFakeTCP || wireTransport == config.WireTransportAuto) && strings.TrimSpace(opts.Domain) == "" {
		tcpPort = 0
	}
	if carryPasswordStdin {
		if opts.CarryPassword != "" {
			fmt.Fprintln(stderr, "cannot combine --carry-password with --carry-password-stdin")
			return 2
		}
		if stdin == nil {
			fmt.Fprintln(stderr, "stdin is unavailable for --carry-password-stdin")
			return 2
		}
		raw, rerr := io.ReadAll(io.LimitReader(stdin, 4096))
		if rerr != nil {
			fmt.Fprintf(stderr, "read carry-password from stdin: %v\n", rerr)
			return 1
		}
		opts.CarryPassword = strings.TrimRight(string(raw), "\r\n")
	} else if opts.CarryPassword == "" && strings.TrimSpace(opts.CarryListen) != "" {
		opts.CarryPassword = os.Getenv("TSUBASA_CARRY_PASSWORD")
	}
	opts.NoTailRepair = !tailRepair
	opts.Also = splitCSV(alsoFlag)
	opts.UDPPort = uint16(udpPort)
	opts.UDPPortEnd = uint16(udpPortEnd)
	opts.TCPPort = uint16(tcpPort)

	a, logger, err := newApp(cf, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}

	res, err := a.Install(context.Background(), opts)
	if err != nil {
		logger.Error("install failed", logging.KeyEvent, "install_failed", logging.KeyErr, err)
		return 1
	}
	if cf.asJSON {
		return writeJSON(stdout, res)
	}
	fmt.Fprintf(stdout, "Installed tsubasax-node (%s)\n", res.Config.DeployMode)
	fmt.Fprintf(stdout, "Endpoint:  %s (UDP %s, TCP %d, Hop %s)\n", res.Config.PublicHost, res.Config.UDPPortDisplay(), res.Config.TCPPort, res.Config.HopRange)
	fmt.Fprintf(stdout, "TLS Mode:  %s (SNI %s)\n", res.Config.TLSMode, res.Config.EffectiveSNI())
	if res.ShareLink.TLSPin != "" {
		fmt.Fprintf(stdout, "TLS Pin:   %s\n", res.ShareLink.TLSPin)
	}
	fmt.Fprintf(stdout, "Share URI: %s\n", res.ShareLink.URI)
	return 0
}

func cmdUpgrade(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("upgrade", flag.ContinueOnError)
	fs.SetOutput(stderr)

	var cf commonFlags
	registerCommonFlags(fs, &cf)

	var opts app.UpgradeOptions
	fs.StringVar(&opts.Version, "version", "", "target release version")
	fs.StringVar(&opts.ReleaseBaseURL, "release-base-url", "", "optional custom base URL containing precompiled release bundles")
	fs.StringVar(&opts.ChecksumsURL, "checksums-url", "", "optional URL to SHA256SUMS file")
	fs.StringVar(&opts.Arch, "arch", "", "target architecture override (amd64|arm64)")
	fs.BoolVar(&opts.DryRun, "dry-run", false, "preview upgrade without modifying binaries")

	if err := fs.Parse(args); err != nil {
		return 2
	}
	if rejectExtraArgs(fs, stderr, 0) {
		return 2
	}

	a, logger, err := newApp(cf, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}
	res, err := a.Upgrade(context.Background(), opts)
	if err != nil {
		logger.Error("upgrade failed", logging.KeyEvent, "upgrade_failed", logging.KeyErr, err)
		return 1
	}
	if cf.asJSON {
		return writeJSON(stdout, res)
	}
	fmt.Fprintf(stdout, "Upgraded tsubasax-node and tsubasa-tun to %s (%s)\n", res.Version, res.Arch)
	return 0
}

func cmdStatus(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("status", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var cf commonFlags
	registerCommonFlags(fs, &cf)
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if rejectExtraArgs(fs, stderr, 0) {
		return 2
	}

	a, logger, err := newApp(cf, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}
	rep, err := a.Status(context.Background())
	if err != nil {
		logger.Error("status failed", logging.KeyEvent, "status_failed", logging.KeyErr, err)
		return 1
	}
	if cf.asJSON {
		return writeJSON(stdout, rep)
	}
	fmt.Fprintf(stdout, "Mode:       %s\n", rep.DeployMode)
	fmt.Fprintf(stdout, "Service:    %s\n", rep.ServiceState)
	fmt.Fprintf(stdout, "nftables:   active=%v\n", rep.NFTTableActive)
	udpDisp := strconv.Itoa(int(rep.UDPPort))
	if rep.UDPPortEnd > rep.UDPPort {
		udpDisp = fmt.Sprintf("%d-%d", rep.UDPPort, rep.UDPPortEnd)
	}
	fmt.Fprintf(stdout, "Endpoint:   %s (UDP %s, TCP %d, Hop %s)\n", rep.PublicHost, udpDisp, rep.TCPPort, rep.HopRange)
	fmt.Fprintf(stdout, "TLS:        %s\n", rep.TLSMode)
	if rep.CertInfo != nil {
		fmt.Fprintf(stdout, "Cert Exp:   %s (%.1f days remaining)\n", rep.CertInfo.NotAfter.Format("2006-01-02"), rep.CertInfo.DaysRemaining)
	}
	fmt.Fprintf(stdout, "Peers:      %d (revoked: %d)\n", rep.PeerCount, rep.RevokedCount)
	return 0
}

func cmdDoctor(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("doctor", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var cf commonFlags
	registerCommonFlags(fs, &cf)
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if rejectExtraArgs(fs, stderr, 0) {
		return 2
	}

	a, _, err := newApp(cf, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}
	rep := a.Doctor(context.Background())
	if cf.asJSON {
		_ = writeJSON(stdout, rep)
	} else {
		for _, chk := range rep.Checks {
			status := "OK"
			if !chk.OK {
				status = "FAIL"
			}
			fmt.Fprintf(stdout, "[%s] %-16s %s\n", status, chk.Name, chk.Detail)
		}
	}
	if !rep.Healthy {
		return 1
	}
	return 0
}

func cmdProbe(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("probe", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var cf commonFlags
	registerCommonFlags(fs, &cf)
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if rejectExtraArgs(fs, stderr, 0) {
		return 2
	}

	a, _, err := newApp(cf, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}
	rep := a.Probe(context.Background())
	if cf.asJSON {
		_ = writeJSON(stdout, rep)
	} else {
		if rep.Status != nil {
			fmt.Fprintf(stdout, "Service: %s (peers=%d, nft=%v)\n", rep.Status.ServiceState, rep.Status.PeerCount, rep.Status.NFTTableActive)
		}
		for _, chk := range rep.Doctor.Checks {
			status := "OK"
			if !chk.OK {
				status = "FAIL"
			}
			fmt.Fprintf(stdout, "[%s] %-16s %s\n", status, chk.Name, chk.Detail)
		}
	}
	if !rep.Doctor.Healthy {
		return 1
	}
	return 0
}

func cmdUsage(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("usage", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var cf commonFlags
	registerCommonFlags(fs, &cf)
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if rejectExtraArgs(fs, stderr, 0) {
		return 2
	}

	a, logger, err := newApp(cf, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}
	usage, err := a.UsersUsage(context.Background())
	if err != nil {
		logger.Error("query control socket usage failed", logging.KeyEvent, "usage_failed", logging.KeyErr, err)
		return 1
	}
	if cf.asJSON {
		return writeJSON(stdout, usage)
	}
	for _, u := range usage {
		fmt.Fprintf(stdout, "%-16s up=%d down=%d sessions=%d flows=%d\n",
			u.Name, u.BytesFromClient, u.BytesToClient, u.Sessions, u.Flows)
	}
	return 0
}

func cmdFlows(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("flows", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var cf commonFlags
	registerCommonFlags(fs, &cf)
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if rejectExtraArgs(fs, stderr, 0) {
		return 2
	}

	a, logger, err := newApp(cf, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}
	flows, err := a.Flows(context.Background())
	if err != nil {
		logger.Error("query control socket flows failed", logging.KeyEvent, "flows_failed", logging.KeyErr, app.RedactMeshSecrets(err.Error()))
		return 1
	}
	if cf.asJSON {
		return writeJSON(stdout, flows)
	}
	if len(flows) == 0 {
		fmt.Fprintln(stdout, "(no active flows)")
		return 0
	}
	fmt.Fprintf(stdout, "%-16s %-6s %-28s %12s %12s %s\n", "USER", "KIND", "TO", "UP_BYTES", "DOWN_BYTES", "OPENED")
	for _, f := range flows {
		opened := "-"
		if !f.Opened.IsZero() {
			opened = f.Opened.Format("2006-01-02T15:04:05Z")
		}
		fmt.Fprintf(stdout, "%-16s %-6s %-28s %12d %12d %s\n",
			f.User, f.Kind, f.To, f.BytesFromClient, f.BytesToClient, opened)
	}
	return 0
}

func cmdMeshMap(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("mesh-map", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var cf commonFlags
	registerCommonFlags(fs, &cf)
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if rejectExtraArgs(fs, stderr, 0) {
		return 2
	}

	a, logger, err := newApp(cf, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}
	m, err := a.MeshMap(context.Background())
	if err != nil {
		logger.Error("query control socket mesh map failed", logging.KeyEvent, "mesh_map_failed", logging.KeyErr, app.RedactMeshSecrets(err.Error()))
		return 1
	}
	if cf.asJSON {
		return writeJSON(stdout, m)
	}
	fmt.Fprintf(stdout, "Self: %s  Digest: %s  Nodes: %d  Invitations: %d\n",
		m.Self, m.Digest, len(m.Nodes), len(m.Invitations))
	if len(m.Nodes) == 0 {
		return 0
	}
	fmt.Fprintf(stdout, "%-16s %-16s %-20s %-18s %s\n", "NAME", "INSIDE", "CAN", "RUNS", "LINKS")
	for _, n := range m.Nodes {
		links := make([]string, 0, len(n.Links))
		for _, l := range n.Links {
			hop := l.Name
			if hop == "" {
				hop = l.To
			}
			if l.By != "" {
				links = append(links, fmt.Sprintf("%s(via %s %.1fms)", hop, l.By, l.RTTMS))
			} else {
				links = append(links, fmt.Sprintf("%s(%.1fms)", hop, l.RTTMS))
			}
		}
		fmt.Fprintf(stdout, "%-16s %-16s %-20s %-18s %s\n",
			n.Name, n.Inside, n.Can, n.Runs, strings.Join(links, ", "))
	}
	return 0
}

func cmdReload(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("reload", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var cf commonFlags
	registerCommonFlags(fs, &cf)
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if rejectExtraArgs(fs, stderr, 0) {
		return 2
	}

	a, logger, err := newApp(cf, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}
	res, err := a.Reload(context.Background())
	if err != nil {
		logger.Error("reload failed", logging.KeyEvent, "reload_failed", logging.KeyErr, err)
		return 1
	}
	if cf.asJSON {
		return writeJSON(stdout, res)
	}
	fmt.Fprintf(stdout, "Reloaded tsubasax-node via %s\n", res.Method)
	return 0
}

func splitSubcommand(args []string) (string, []string, bool) {
	if len(args) > 0 {
		return args[0], args[1:], true
	}
	return "", nil, false
}

func cmdPeers(args []string, stdout, stderr io.Writer) int {
	sub, rest, ok := splitSubcommand(args)
	if !ok {
		fmt.Fprintln(stderr, "Usage: tsubasax-node peers <list|add|remove|revoke|restore|rotate> [flags]")
		return 2
	}

	fs := flag.NewFlagSet("peers "+sub, flag.ContinueOnError)
	fs.SetOutput(stderr)
	var cf commonFlags
	registerCommonFlags(fs, &cf)

	var (
		noReload    bool
		ipsFlag     string
		streamsOnly bool
		toNode      string
		password    string
		reason      string
	)
	fs.BoolVar(&noReload, "no-reload", false, "do not restart systemd service after modifying peers.toml")
	fs.StringVar(&ipsFlag, "ips", "", "comma-separated peer IPs or CIDRs (auto-allocated if empty; mutually exclusive with --to)")
	fs.BoolVar(&streamsOnly, "streams-only", false, "configure ips = \"none\" for streams-only peer without TUN address (mutually exclusive with --ips and --to)")
	fs.StringVar(&toNode, "to", "", "mesh exit node name for zero-trust cascading forwarding (requires --mesh-dir; mutually exclusive with --ips)")
	fs.StringVar(&password, "password", "", "explicit peer password (random if empty)")
	fs.StringVar(&reason, "reason", "revoked", "revocation reason for peers revoke")

	if err := fs.Parse(rest); err != nil {
		return 2
	}

	a, logger, err := newApp(cf, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}

	ctx := context.Background()
	switch sub {
	case "list":
		if rejectExtraArgs(fs, stderr, 0) {
			return 2
		}
		list, lerr := a.PeersList()
		if lerr != nil {
			logger.Error("list peers failed", logging.KeyEvent, "peers_list_failed", logging.KeyErr, lerr)
			return 1
		}
		if cf.asJSON {
			type safePeer struct {
				Name        string   `json:"name"`
				IPs         []string `json:"ips,omitempty"`
				StreamsOnly bool     `json:"streams_only,omitempty"`
				To          string   `json:"to,omitempty"`
				Refuse      string   `json:"refuse,omitempty"`
			}
			out := make([]safePeer, 0, len(list))
			for _, p := range list {
				out = append(out, safePeer{
					Name:        p.Name,
					IPs:         p.IPs,
					StreamsOnly: p.StreamsOnly,
					To:          p.To,
					Refuse:      p.Refuse,
				})
			}
			return writeJSON(stdout, out)
		}
		for _, p := range list {
			state := "active"
			if p.Revoked() {
				state = "revoked:" + p.Refuse
			}
			target := strings.Join(p.IPs, ",")
			switch {
			case p.To != "":
				target = "to:" + p.To
			case p.StreamsOnly:
				target = "none"
			}
			fmt.Fprintf(stdout, "%-16s %-24s %s\n", p.Name, target, state)
		}
		return 0

	case "add":
		if fs.NArg() != 1 {
			fmt.Fprintln(stderr, "Usage: tsubasax-node peers add [flags] <name>")
			return 2
		}
		var ips []string
		for part := range strings.SplitSeq(ipsFlag, ",") {
			if trimmed := strings.TrimSpace(part); trimmed != "" {
				ips = append(ips, trimmed)
			}
		}
		if strings.TrimSpace(toNode) != "" && (len(ips) > 0 || streamsOnly) {
			fmt.Fprintln(stderr, "--to cannot be combined with --ips or --streams-only")
			return 2
		}
		created, sh, aerr := a.PeersAdd(ctx, peers.AddOptions{
			Name:        fs.Arg(0),
			Password:    password,
			IPs:         ips,
			StreamsOnly: streamsOnly,
			To:          strings.TrimSpace(toNode),
		}, noReload)
		if aerr != nil {
			logger.Error("add peer failed", logging.KeyEvent, "peers_add_failed", logging.KeyErr, aerr)
			return 1
		}
		if cf.asJSON {
			payload := map[string]any{
				"peer": created.Name,
			}
			if len(created.IPs) > 0 {
				payload["ips"] = created.IPs
			}
			if created.StreamsOnly {
				payload["streams_only"] = true
			}
			if created.To != "" {
				payload["to"] = created.To
				payload["relay_password"] = created.Password
			} else {
				payload["share_link"] = sh
			}
			return writeJSON(stdout, payload)
		}
		if created.To != "" {
			fmt.Fprintf(stdout, "Added mesh relay peer %s -> %s\nRelay password: %s\nGenerate client link on %s with: tsubasax-node link --via-server <this-host>:<port> --via-password <relay-password>\n",
				created.Name, created.To, created.Password, created.To)
			return 0
		}
		target := strings.Join(created.IPs, ",")
		if created.StreamsOnly {
			target = "none"
		}
		fmt.Fprintf(stdout, "Added peer %s (%s)\n%s\n", created.Name, target, sh.URI)
		return 0

	case "remove":
		if fs.NArg() != 1 {
			fmt.Fprintln(stderr, "Usage: tsubasax-node peers remove [flags] <name>")
			return 2
		}
		if rerr := a.PeersRemove(ctx, fs.Arg(0), noReload); rerr != nil {
			logger.Error("remove peer failed", logging.KeyEvent, "peers_remove_failed", logging.KeyErr, rerr)
			return 1
		}
		if cf.asJSON {
			return writeJSON(stdout, map[string]any{"peer": fs.Arg(0), "removed": true})
		}
		fmt.Fprintf(stdout, "Removed peer %s\n", fs.Arg(0))
		return 0

	case "revoke":
		if fs.NArg() != 1 {
			fmt.Fprintln(stderr, "Usage: tsubasax-node peers revoke [flags] <name>")
			return 2
		}
		if rerr := a.PeersRevoke(ctx, fs.Arg(0), reason, noReload); rerr != nil {
			logger.Error("revoke peer failed", logging.KeyEvent, "peers_revoke_failed", logging.KeyErr, rerr)
			return 1
		}
		if cf.asJSON {
			return writeJSON(stdout, map[string]any{"peer": fs.Arg(0), "revoked": true, "reason": reason})
		}
		fmt.Fprintf(stdout, "Revoked peer %s\n", fs.Arg(0))
		return 0

	case "restore":
		if fs.NArg() != 1 {
			fmt.Fprintln(stderr, "Usage: tsubasax-node peers restore [flags] <name>")
			return 2
		}
		if rerr := a.PeersRestore(ctx, fs.Arg(0), noReload); rerr != nil {
			logger.Error("restore peer failed", logging.KeyEvent, "peers_restore_failed", logging.KeyErr, rerr)
			return 1
		}
		if cf.asJSON {
			return writeJSON(stdout, map[string]any{"peer": fs.Arg(0), "restored": true})
		}
		fmt.Fprintf(stdout, "Restored peer %s\n", fs.Arg(0))
		return 0

	case "rotate":
		if fs.NArg() != 1 {
			fmt.Fprintln(stderr, "Usage: tsubasax-node peers rotate [flags] <name>")
			return 2
		}
		updated, sh, rerr := a.PeersRotate(ctx, fs.Arg(0), password, noReload)
		if rerr != nil {
			logger.Error("rotate peer failed", logging.KeyEvent, "peers_rotate_failed", logging.KeyErr, rerr)
			return 1
		}
		if cf.asJSON {
			return writeJSON(stdout, map[string]any{"peer": updated.Name, "share_link": sh})
		}
		fmt.Fprintf(stdout, "Rotated peer %s\n%s\n", updated.Name, sh.URI)
		return 0

	default:
		fmt.Fprintf(stderr, "unknown peers subcommand %q\n", sub)
		return 2
	}
}

func cmdLink(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("link", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var cf commonFlags
	registerCommonFlags(fs, &cf)

	var (
		all         bool
		transport   string
		via         string
		viaServer   string
		viaPassword string
		alsoFlag    string
	)
	fs.BoolVar(&all, "all", false, "output share links for all active peers")
	fs.StringVar(&transport, "transport", "", "transport override (auto|udp|tcp|faketcp|faketcp-auto)")
	fs.StringVar(&via, "via", "", "relay chain first-hop password")
	fs.StringVar(&viaServer, "via-server", "", "entry relay server host:port for cascading Mesh link generation (requires --via-password)")
	fs.StringVar(&viaPassword, "via-password", "", "entry relay peer password (alias of --via; required with --via-server)")
	fs.StringVar(&alsoFlag, "also", "", "comma-separated additional entry IP or IP:PORT overrides")

	if err := fs.Parse(args); err != nil {
		return 2
	}
	if all {
		if rejectExtraArgs(fs, stderr, 0) {
			return 2
		}
	} else if rejectExtraArgs(fs, stderr, 1) {
		return 2
	}
	if via != "" && viaPassword != "" && via != viaPassword {
		fmt.Fprintln(stderr, "cannot specify conflicting values for --via and --via-password")
		return 2
	}
	effectiveVia := via
	if effectiveVia == "" {
		effectiveVia = viaPassword
	}
	if strings.TrimSpace(viaServer) != "" && effectiveVia == "" {
		fmt.Fprintln(stderr, "--via-server requires --via-password (or --via)")
		return 2
	}

	a, logger, err := newApp(cf, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}

	peerName := ""
	if fs.NArg() > 0 {
		peerName = fs.Arg(0)
	}
	links, err := a.LinkWithOptions(peerName, all, link.BuildOptions{
		Transport: transport,
		Via:       effectiveVia,
		ViaServer: strings.TrimSpace(viaServer),
		Also:      splitCSV(alsoFlag),
	})
	if err != nil {
		logger.Error("generate share link failed", logging.KeyEvent, "link_failed", logging.KeyErr, app.RedactMeshSecrets(err.Error()))
		return 1
	}
	if cf.asJSON {
		return writeJSON(stdout, links)
	}
	for _, sh := range links {
		fmt.Fprintln(stdout, sh.URI)
	}
	return 0
}

func cmdMesh(args []string, stdout, stderr io.Writer) int {
	cf := commonFlags{
		configDir: config.DefaultConfigDir,
		stateDir:  config.DefaultStateDir,
		logLevel:  "info",
		logFormat: "auto",
	}
	var (
		meshDir    string
		tsubasaBin string
		subcommand string
		forward    []string
	)

	parseWrapperFlag := func(idx int) (next int, handled bool, code int) {
		arg := args[idx]
		name, val, hasVal := strings.Cut(arg, "=")
		consumeVal := func() (string, int, bool) {
			if hasVal {
				return val, idx + 1, true
			}
			if idx+1 >= len(args) {
				fmt.Fprintf(stderr, "flag %s requires a value\n", name)
				return "", idx + 1, false
			}
			return args[idx+1], idx + 2, true
		}
		switch name {
		case "--config-dir", "-config-dir":
			v, n, ok := consumeVal()
			if !ok {
				return n, true, 2
			}
			cf.configDir = v
			return n, true, 0
		case "--state-dir", "-state-dir":
			v, n, ok := consumeVal()
			if !ok {
				return n, true, 2
			}
			cf.stateDir = v
			return n, true, 0
		case "--mesh-dir", "-mesh-dir":
			v, n, ok := consumeVal()
			if !ok {
				return n, true, 2
			}
			meshDir = v
			return n, true, 0
		case "--tsubasa-bin", "-tsubasa-bin":
			v, n, ok := consumeVal()
			if !ok {
				return n, true, 2
			}
			tsubasaBin = v
			return n, true, 0
		case "--log-level", "-log-level":
			v, n, ok := consumeVal()
			if !ok {
				return n, true, 2
			}
			cf.logLevel = v
			return n, true, 0
		case "--log-format", "-log-format":
			v, n, ok := consumeVal()
			if !ok {
				return n, true, 2
			}
			cf.logFormat = v
			return n, true, 0
		default:
			return idx, false, 0
		}
	}

	i := 0
	for i < len(args) {
		arg := args[i]
		if subcommand == "" && (arg == "-h" || arg == "--help" || arg == "help") {
			printMeshUsage(stdout)
			return 0
		}
		if subcommand != "" && (arg == "-h" || arg == "--help") {
			if !app.IsValidMeshSubcommand(subcommand) {
				fmt.Fprintf(stderr, "unknown mesh subcommand %q\n", subcommand)
				printMeshUsage(stderr)
				return 2
			}
			printMeshSubcommandUsage(stdout, subcommand)
			return 0
		}
		if arg == "--" {
			forward = append(forward, args[i+1:]...)
			break
		}
		next, handled, code := parseWrapperFlag(i)
		if handled {
			if code != 0 {
				return code
			}
			i = next
			continue
		}
		if subcommand == "" {
			if strings.HasPrefix(arg, "-") {
				fmt.Fprintf(stderr, "unknown flag %q before mesh subcommand\n", arg)
				printMeshUsage(stderr)
				return 2
			}
			subcommand = arg
			i++
			continue
		}
		forward = append(forward, arg)
		i++
	}

	if subcommand == "" {
		printMeshUsage(stderr)
		return 2
	}
	if !app.IsValidMeshSubcommand(subcommand) {
		fmt.Fprintf(stderr, "unknown mesh subcommand %q\n", subcommand)
		printMeshUsage(stderr)
		return 2
	}

	a, _, err := newApp(cf, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}
	if err := a.Mesh(context.Background(), app.MeshOptions{
		Subcommand: subcommand,
		MeshDir:    meshDir,
		TsubasaBin: tsubasaBin,
		Args:       forward,
	}, stdout, stderr); err != nil {
		fmt.Fprintln(stderr, app.RedactMeshSecrets(err.Error()))
		return 1
	}
	return 0
}

func printMeshUsage(w io.Writer) {
	fmt.Fprintln(w, "Usage: tsubasax-node mesh [wrapper flags] <new|join|invite|share|show|change|out> [tsubasa-tun mesh args...]")
	fmt.Fprintln(w)
	fmt.Fprintln(w, "Wrapper flags (auto-injects node.json mesh_dir or <state-dir>/mesh as DIR):")
	fmt.Fprintln(w, "  --config-dir <dir>    directory for node configuration (default /etc/tsubasax-node)")
	fmt.Fprintln(w, "  --state-dir <dir>     directory for persistent node state (default /var/lib/tsubasax-node)")
	fmt.Fprintln(w, "  --mesh-dir <dir>      override Mesh state directory passed to tsubasa-tun")
	fmt.Fprintln(w, "  --tsubasa-bin <path>  override tsubasa-tun binary path")
	fmt.Fprintln(w, "  --log-level <level>   log level (debug|info|warn|error)")
	fmt.Fprintln(w, "  --log-format <fmt>    log format (auto|json|pretty)")
	fmt.Fprintln(w)
	fmt.Fprintln(w, "Subcommands (forwarded to `tsubasa-tun mesh <cmd> <DIR> ...`):")
	fmt.Fprintln(w, "  new [NAME] [-can RIGHTS]                                   create a new Mesh network and print owner key (NAME defaults to normalized hostname)")
	fmt.Fprintln(w, "  join LINE [-name NAME]                                     join a Mesh network by invitation/share line (NAME defaults to normalized hostname)")
	fmt.Fprintln(w, "  invite [-can RIGHTS] [-at ADDR:PORT] [-key KEY]            issue a 24h one-time invitation line")
	fmt.Fprintln(w, "  share THING,... [-key KEY]                                 issue a 24h scoped share line")
	fmt.Fprintln(w, "  show                                                       list nodes in the Mesh network")
	fmt.Fprintln(w, "  change MACHINE [-name ...] [-can ...] [-behind ...] ...    update node name, rights, subnets, or endpoints")
	fmt.Fprintln(w, "  out MACHINE [-stay MACHINE,...] [-key KEY]                 remove/revoke a node from the Mesh network")
	fmt.Fprintln(w)
	fmt.Fprintln(w, "Node name rules: lowercase ASCII letters, digits, and '-' only ([a-z0-9-]), 1..63 characters, without leading or trailing '-'.")
}

func printMeshSubcommandUsage(w io.Writer, sub string) {
	switch sub {
	case "new":
		fmt.Fprintln(w, "Usage: tsubasax-node mesh new [wrapper flags] [NAME] [-can RIGHTS]")
		fmt.Fprintln(w, "Creates a new Mesh network in DIR and prints the one-time owner key to stdout.")
		fmt.Fprintln(w, "When NAME is omitted, a valid node name is derived from the host's hostname.")
	case "join":
		fmt.Fprintln(w, "Usage: tsubasax-node mesh join [wrapper flags] LINE [-name NAME]")
		fmt.Fprintln(w, "Joins a Mesh network using a tsubasa-join: or tsubasa-share: line.")
		fmt.Fprintln(w, "When -name is omitted, a valid node name is derived from the host's hostname.")
	case "invite":
		fmt.Fprintln(w, "Usage: tsubasax-node mesh invite [wrapper flags] [-can RIGHTS] [-at ADDR:PORT] [-key KEY]")
		fmt.Fprintln(w, "Issues a 24h one-time invitation line for another machine to join the network.")
	case "share":
		fmt.Fprintln(w, "Usage: tsubasax-node mesh share [wrapper flags] THING,... [-key KEY]")
		fmt.Fprintln(w, "Issues a 24h scoped share line (e.g. MACHINE:PORT, MACHINE:udp:PORT, MACHINE:*).")
	case "show":
		fmt.Fprintln(w, "Usage: tsubasax-node mesh show [wrapper flags]")
		fmt.Fprintln(w, "Lists nodes currently known in the Mesh network.")
	case "change":
		fmt.Fprintln(w, "Usage: tsubasax-node mesh change [wrapper flags] MACHINE [-name NAME] [-can RIGHTS] [-only THING,...] [-behind NETWORK,...] [-at ADDR:PORT,...] [-key KEY]")
		fmt.Fprintln(w, "Updates a Mesh node's name, rights, advertised subnets, or endpoints.")
	case "out":
		fmt.Fprintln(w, "Usage: tsubasax-node mesh out [wrapper flags] MACHINE [-stay MACHINE,...] [-key KEY]")
		fmt.Fprintln(w, "Removes/revokes a node from the Mesh network.")
	}
	fmt.Fprintln(w, "Node name rules: [a-z0-9-], 1..63 characters, without leading or trailing '-'.")
}

func cmdCert(args []string, stdout, stderr io.Writer) int {
	sub, rest, ok := splitSubcommand(args)
	if !ok {
		fmt.Fprintln(stderr, "Usage: tsubasax-node cert <info|renew> [flags]")
		return 2
	}
	fs := flag.NewFlagSet("cert "+sub, flag.ContinueOnError)
	fs.SetOutput(stderr)
	var cf commonFlags
	registerCommonFlags(fs, &cf)

	var force bool
	fs.BoolVar(&force, "force", false, "force ACME renewal even if certificate is not near expiry")
	if err := fs.Parse(rest); err != nil {
		return 2
	}
	if rejectExtraArgs(fs, stderr, 0) {
		return 2
	}

	a, logger, err := newApp(cf, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}

	switch sub {
	case "info":
		info, ierr := a.CertInfo()
		if ierr != nil {
			logger.Error("inspect certificate failed", logging.KeyEvent, "cert_info_failed", logging.KeyErr, ierr)
			return 1
		}
		if cf.asJSON {
			return writeJSON(stdout, info)
		}
		fmt.Fprintf(stdout, "Subject: %s\nIssuer:  %s\nExpires: %s (%.1f days remaining)\nSHA256:  %s\n",
			info.Subject, info.Issuer, info.NotAfter.Format("2006-01-02T15:04:05Z"), info.DaysRemaining, info.SHA256Pin)
		return 0

	case "renew":
		res, rerr := a.CertRenew(context.Background(), force)
		if rerr != nil {
			logger.Error("renew certificate failed", logging.KeyEvent, "cert_renew_failed", logging.KeyErr, rerr)
			return 1
		}
		if cf.asJSON {
			return writeJSON(stdout, res)
		}
		if !res.Renewed {
			fmt.Fprintf(stdout, "Certificate is still valid (%.1f days remaining); no renewal needed.\n", res.CertInfo.DaysRemaining)
			return 0
		}
		fmt.Fprintf(stdout, "Renewed certificate; valid until %s\n", res.CertInfo.NotAfter.Format("2006-01-02T15:04:05Z"))
		return 0

	default:
		fmt.Fprintf(stderr, "unknown cert subcommand %q\n", sub)
		return 2
	}
}

func cmdServe(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("serve", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var cf commonFlags
	registerCommonFlags(fs, &cf)

	var (
		autoInit     bool
		skipNFTables bool
		skipIPFwd    bool
	)
	fs.BoolVar(&autoInit, "auto-init", true, "automatically initialize docker node config from env when node.json does not exist")
	fs.BoolVar(&skipNFTables, "skip-nftables", false, "skip managing table inet tsubasax_node")
	fs.BoolVar(&skipIPFwd, "skip-ip-forward-check", false, "skip verifying host net.ipv4.ip_forward")

	if err := fs.Parse(args); err != nil {
		return 2
	}
	if rejectExtraArgs(fs, stderr, 0) {
		return 2
	}

	logger, err := initLogger(cf, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}

	paths := config.Paths{ConfigDir: cf.configDir, StateDir: cf.stateDir}.Normalized()
	if autoInit {
		if _, statErr := os.Stat(paths.NodeJSONPath()); errors.Is(statErr, os.ErrNotExist) {
			opts, envErr := installOptsFromEnv()
			if envErr != nil {
				logger.Error("invalid docker environment configuration", logging.KeyEvent, "docker_env_invalid", logging.KeyErr, envErr)
				return 1
			}
			a := app.New(paths, logger)
			res, ierr := a.Install(context.Background(), opts)
			if ierr != nil {
				logger.Error("docker auto-init failed", logging.KeyEvent, "docker_auto_init_failed", logging.KeyErr, ierr)
				return 1
			}
			logger.Info("initialized docker node configuration",
				logging.KeyEvent, "docker_auto_init_done",
				"public_host", res.Config.PublicHost,
				"tls_mode", res.Config.TLSMode,
			)
		}
	}

	err = supervisor.Run(context.Background(), supervisor.Options{
		Paths:              paths,
		Logger:             logger,
		ChildStdout:        stdout,
		ChildStderr:        stderr,
		SkipNFTables:       skipNFTables,
		SkipIPForwardCheck: skipIPFwd,
	})
	if err != nil {
		logger.Error("supervisor exited with error", logging.KeyEvent, "serve_failed", logging.KeyErr, err)
		return 1
	}
	return 0
}

func cmdFallback(args []string, stderr io.Writer) int {
	fs := flag.NewFlagSet("fallback", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var cf commonFlags
	registerCommonFlags(fs, &cf)

	if err := fs.Parse(args); err != nil {
		return 2
	}
	if rejectExtraArgs(fs, stderr, 0) {
		return 2
	}

	logger, err := initLogger(cf, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}

	paths := config.Paths{ConfigDir: cf.configDir, StateDir: cf.stateDir}.Normalized()
	cfg, err := config.Load(paths.NodeJSONPath())
	if err != nil {
		logger.Error("load node config failed", logging.KeyEvent, "fallback_config_failed", logging.KeyErr, err)
		return 1
	}
	if cfg.TCPPort == 0 || cfg.TLSMode == config.TLSModeNone {
		logger.Error("anytls fallback is disabled in node configuration",
			logging.KeyEvent, "fallback_disabled",
			"tcp_port", cfg.TCPPort,
			"tls_mode", cfg.TLSMode,
		)
		return 1
	}

	blockedPrefixes, err := fallback.ParseBlockedPrefixes(cfg.TunCIDR, cfg.TunCIDR6)
	if err != nil {
		logger.Error("parse fallback blocked prefixes failed", logging.KeyEvent, "fallback_config_failed", logging.KeyErr, err)
		return 1
	}

	srv, err := fallback.New(fallback.Config{
		ListenAddr:      fmt.Sprintf(":%d", cfg.TCPPort),
		CertPath:        paths.CertPath(),
		KeyPath:         paths.KeyPath(),
		PeersPath:       paths.PeersTOMLPath(),
		BlockedPrefixes: blockedPrefixes,
		Logger:          logger,
	})
	if err != nil {
		logger.Error("initialize anytls fallback server failed", logging.KeyEvent, "fallback_init_failed", logging.KeyErr, err)
		return 1
	}

	sigCtx, stopSig := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stopSig()

	if reloadSigs := fallback.ReloadSignals(); len(reloadSigs) > 0 {
		hupCh := make(chan os.Signal, 2)
		signal.Notify(hupCh, reloadSigs...)
		defer signal.Stop(hupCh)
		go func() {
			for {
				select {
				case <-sigCtx.Done():
					return
				case <-hupCh:
					if _, rerr := srv.ReloadPeers(); rerr != nil {
						logger.Error("reload fallback peers failed", logging.KeyEvent, "fallback_reload_peers_failed", logging.KeyErr, rerr)
					}
					if cerr := srv.ReloadCert(); cerr != nil {
						logger.Error("reload fallback tls certificate failed", logging.KeyEvent, "fallback_reload_cert_failed", logging.KeyErr, cerr)
					}
				}
			}
		}()
	}

	if err := srv.ListenAndServe(sigCtx); err != nil {
		logger.Error("anytls fallback server exited with error", logging.KeyEvent, "fallback_failed", logging.KeyErr, err)
		return 1
	}
	return 0
}

func installOptsFromEnv() (app.InstallOptions, error) {
	udpPort, err := parseEnvPort("TSUBASAX_UDP_PORT", config.DefaultUDPPort, false)
	if err != nil {
		return app.InstallOptions{}, err
	}
	udpPortEnd, err := parseEnvPort("TSUBASAX_UDP_PORT_END", 0, true)
	if err != nil {
		return app.InstallOptions{}, err
	}
	tcpPort, err := parseEnvPort("TSUBASAX_TCP_PORT", config.DefaultTCPPort, true)
	if err != nil {
		return app.InstallOptions{}, err
	}
	transport := envOr("TSUBASAX_TRANSPORT", config.WireTransportUDP)
	domain := strings.TrimSpace(os.Getenv("TSUBASAX_DOMAIN"))
	wireTransport := strings.ToLower(strings.TrimSpace(transport))
	if strings.TrimSpace(os.Getenv("TSUBASAX_TCP_PORT")) == "" && domain == "" &&
		(wireTransport == config.WireTransportFakeTCP || wireTransport == config.WireTransportAuto) {
		tcpPort = 0
	}
	tunMTU, err := parseEnvInt("TSUBASAX_TUN_MTU", config.DefaultTunMTU)
	if err != nil {
		return app.InstallOptions{}, err
	}
	obfs, err := parseEnvBoolDefaultTrue("TSUBASAX_OBFS")
	if err != nil {
		return app.InstallOptions{}, err
	}
	fec, err := parseEnvBoolDefaultTrue("TSUBASAX_FEC")
	if err != nil {
		return app.InstallOptions{}, err
	}
	harq, err := parseEnvBoolDefaultTrue("TSUBASAX_HARQ")
	if err != nil {
		return app.InstallOptions{}, err
	}
	streams, err := parseEnvBoolDefaultTrue("TSUBASAX_STREAMS")
	if err != nil {
		return app.InstallOptions{}, err
	}
	clientToClient, err := parseEnvBoolDefault("TSUBASAX_CLIENT_TO_CLIENT", false)
	if err != nil {
		return app.InstallOptions{}, err
	}
	tailRepair, err := parseEnvBoolDefault("TSUBASAX_TAIL_REPAIR", true)
	if err != nil {
		return app.InstallOptions{}, err
	}
	allowSharedCDNLookSite, err := parseEnvBoolDefault("TSUBASAX_ALLOW_SHARED_CDN_LOOK_SITE", false)
	if err != nil {
		return app.InstallOptions{}, err
	}
	udpFloodGuard, err := parseEnvBoolDefault("TSUBASAX_UDP_FLOOD_GUARD", true)
	if err != nil {
		return app.InstallOptions{}, err
	}
	freePortFallback, err := parseEnvBoolDefault("TSUBASAX_FREE_PORT_FALLBACK", false)
	if err != nil {
		return app.InstallOptions{}, err
	}
	openNAT, err := parseEnvBoolDefault("TSUBASAX_OPEN_NAT", false)
	if err != nil {
		return app.InstallOptions{}, err
	}
	var udpFloodGuardPtr *bool
	if strings.TrimSpace(os.Getenv("TSUBASAX_UDP_FLOOD_GUARD")) != "" {
		v := udpFloodGuard
		udpFloodGuardPtr = &v
	}
	look := strings.TrimSpace(os.Getenv("TSUBASAX_LOOK"))
	if look != "" && strings.TrimSpace(os.Getenv("TSUBASAX_OBFS")) == "" {
		obfs = false
	}
	carryPassword := os.Getenv("TSUBASAX_CARRY_PASSWORD")
	if carryPassword == "" {
		carryPassword = os.Getenv("TSUBASA_CARRY_PASSWORD")
	}

	opts := app.InstallOptions{
		NodeName:               envOr("TSUBASAX_NODE_NAME", config.DefaultNodeName),
		DeployMode:             config.DeployModeDocker,
		PublicHost:             strings.TrimSpace(os.Getenv("TSUBASAX_PUBLIC_HOST")),
		Domain:                 domain,
		SNI:                    strings.TrimSpace(os.Getenv("TSUBASAX_SNI")),
		UDPPort:                udpPort,
		UDPPortEnd:             udpPortEnd,
		TCPPort:                tcpPort,
		HopRange:               envOr("TSUBASAX_HOP_RANGE", "off"),
		TunName:                envOr("TSUBASAX_TUN_NAME", config.DefaultTunName),
		TunCIDR:                envOr("TSUBASAX_TUN_CIDR", config.DefaultTunCIDR),
		TunCIDR6:               strings.TrimSpace(os.Getenv("TSUBASAX_TUN_CIDR6")),
		TunMTU:                 tunMTU,
		Obfs:                   obfs,
		ObfsPrefix:             envOr("TSUBASAX_OBFS_PREFIX", config.DefaultObfsPrefix),
		Transport:              transport,
		Look:                   look,
		LookSite:               strings.TrimSpace(os.Getenv("TSUBASAX_LOOK_SITE")),
		AllowSharedCDNLookSite: allowSharedCDNLookSite,
		CarryListen:            strings.TrimSpace(os.Getenv("TSUBASAX_CARRY_LISTEN")),
		CarryPassword:          carryPassword,
		ClientToClient:         clientToClient,
		NoTailRepair:           !tailRepair,
		Also:                   splitCSV(os.Getenv("TSUBASAX_ALSO")),
		FEC:                    fec,
		HARQ:                   harq,
		Streams:                streams,
		IdleTimeout:            envOr("TSUBASAX_IDLE_TIMEOUT", config.DefaultIdleTimeout),
		MaxRate:                strings.TrimSpace(os.Getenv("TSUBASAX_MAX_RATE")),
		ACMEEmail:              strings.TrimSpace(os.Getenv("TSUBASAX_ACME_EMAIL")),
		ACMEChallenge:          envOr("TSUBASAX_ACME_CHALLENGE", config.ACMEChallengeHTTP01),
		ACMEDirectory:          strings.TrimSpace(os.Getenv("TSUBASAX_ACME_DIRECTORY")),
		ExternalInterface:      strings.TrimSpace(os.Getenv("TSUBASAX_IFACE")),
		TsubasaBin:             envOr("TSUBASAX_TSUBASA_BIN", config.DefaultTsubasaBin),
		MeshDir:                strings.TrimSpace(os.Getenv("TSUBASAX_MESH_DIR")),
		MeshOut:                strings.TrimSpace(os.Getenv("TSUBASAX_MESH_OUT")),
		UDPFloodGuard:          udpFloodGuardPtr,
		FreePortFallback:       freePortFallback,
		OpenNAT:                openNAT,
		InitialPeerName:        envOr("TSUBASAX_INITIAL_PEER", config.DefaultPeerName),
		InitialPassword:        strings.TrimSpace(os.Getenv("TSUBASAX_INITIAL_PASSWORD")),
	}
	if opts.PublicHost == "" && opts.Domain == "" {
		return app.InstallOptions{}, errors.New("TSUBASAX_PUBLIC_HOST or TSUBASAX_DOMAIN must be set for initial Docker node bootstrap")
	}
	return opts, nil
}

func envOr(key, fallback string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return fallback
}

func parseEnvPort(key string, fallback uint16, allowZero bool) (uint16, error) {
	raw := strings.TrimSpace(os.Getenv(key))
	if raw == "" {
		return fallback, nil
	}
	v, err := strconv.Atoi(raw)
	if err != nil || v < 0 || v > 65535 || (!allowZero && v == 0) {
		return 0, fmt.Errorf("invalid %s=%q", key, raw)
	}
	return uint16(v), nil
}

func parseEnvInt(key string, fallback int) (int, error) {
	raw := strings.TrimSpace(os.Getenv(key))
	if raw == "" {
		return fallback, nil
	}
	v, err := strconv.Atoi(raw)
	if err != nil {
		return 0, fmt.Errorf("invalid %s=%q", key, raw)
	}
	return v, nil
}

func parseEnvBoolDefaultTrue(key string) (bool, error) {
	return parseEnvBoolDefault(key, true)
}

func parseEnvBoolDefault(key string, fallback bool) (bool, error) {
	raw := strings.TrimSpace(os.Getenv(key))
	if raw == "" {
		return fallback, nil
	}
	v, err := strconv.ParseBool(raw)
	if err != nil {
		return false, fmt.Errorf("invalid %s=%q", key, raw)
	}
	return v, nil
}

func splitCSV(raw string) []string {
	if strings.TrimSpace(raw) == "" {
		return nil
	}
	var out []string
	for part := range strings.SplitSeq(raw, ",") {
		if trimmed := strings.TrimSpace(part); trimmed != "" {
			out = append(out, trimmed)
		}
	}
	return out
}

func cmdUninstall(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("uninstall", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var cf commonFlags
	registerCommonFlags(fs, &cf)

	var purge bool
	fs.BoolVar(&purge, "purge", false, "also remove configuration, certificates, and state directories")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if rejectExtraArgs(fs, stderr, 0) {
		return 2
	}

	a, logger, err := newApp(cf, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}
	if err := a.Uninstall(context.Background(), purge); err != nil {
		logger.Error("uninstall failed", logging.KeyEvent, "uninstall_failed", logging.KeyErr, err)
		return 1
	}
	if cf.asJSON {
		return writeJSON(stdout, map[string]any{"uninstalled": true, "purge": purge})
	}
	fmt.Fprintln(stdout, "Uninstalled tsubasax-node")
	return 0
}

func cmdVersion(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("version", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var asJSON bool
	fs.BoolVar(&asJSON, "json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if rejectExtraArgs(fs, stderr, 0) {
		return 2
	}
	if asJSON {
		return writeJSON(stdout, map[string]string{
			"component": "tsubasax-node",
			"version":   buildVersion,
			"commit":    buildCommit,
		})
	}
	fmt.Fprintf(stdout, "tsubasax-node %s (%s)\n", buildVersion, buildCommit)
	return 0
}
