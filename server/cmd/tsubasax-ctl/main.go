package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"os"
	"strings"
	"time"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
	"github.com/shiyang1026/TsubasaX/server/internal/control/client"
	"github.com/shiyang1026/TsubasaX/server/internal/control/inventory"
	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	"github.com/shiyang1026/TsubasaX/server/internal/control/service"
	"github.com/shiyang1026/TsubasaX/server/internal/control/sshops"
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
	case "nodes":
		return cmdNodes(args[1:], stdout, stderr)
	case "users":
		return cmdUsers(args[1:], stdout, stderr)
	case "tokens":
		return cmdTokens(args[1:], stdout, stderr)
	case "sync":
		return cmdSync(args[1:], stdout, stderr)
	case "health":
		return cmdHealth(args[1:], stdout, stderr)
	case "sub":
		return cmdSub(args[1:], stdout, stderr)
	case "apply":
		return cmdApply(args[1:], stdout, stderr)
	case "rotate":
		return cmdRotate(args[1:], stdout, stderr)
	case "status":
		return cmdStatus(args[1:], stdout, stderr)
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
	fmt.Fprintln(w, "Usage:")
	fmt.Fprintln(w, "  Control plane API mode (requires --server / TSUBASAX_CONTROL_URL and --token / TSUBASAX_CONTROL_TOKEN):")
	fmt.Fprintln(w, "    tsubasax-ctl <nodes|users|tokens|sync|health|sub> [subcommand] [flags]")
	fmt.Fprintln(w, "  Decentralized SSH inventory mode (uses -f nodes.yaml):")
	fmt.Fprintln(w, "    tsubasax-ctl <apply|rotate|status> -f <nodes.yaml> [flags]")
	fmt.Fprintln(w, "    tsubasax-ctl sub render -f <nodes.yaml> --user <name> [--base64]")
	fmt.Fprintln(w, "  General:")
	fmt.Fprintln(w, "    tsubasax-ctl version [--json]")
}

type apiFlags struct {
	serverURL string
	token     string
	logLevel  string
	logFormat string
	asJSON    bool
}

func registerAPIFlags(fs *flag.FlagSet, af *apiFlags) {
	fs.StringVar(&af.serverURL, "server", os.Getenv("TSUBASAX_CONTROL_URL"), "tsubasax-control base URL (env: TSUBASAX_CONTROL_URL)")
	fs.StringVar(&af.token, "token", os.Getenv("TSUBASAX_CONTROL_TOKEN"), "tsubasax-control bearer token (env: TSUBASAX_CONTROL_TOKEN)")
	fs.StringVar(&af.logLevel, "log-level", "info", "log level (debug|info|warn|error)")
	fs.StringVar(&af.logFormat, "log-format", "auto", "log format (auto|json|pretty)")
	fs.BoolVar(&af.asJSON, "json", false, "output machine-readable JSON")
}

func initLogger(levelStr, formatStr string, stderr io.Writer) (*slog.Logger, error) {
	level, err := logging.ParseLevel(levelStr)
	if err != nil {
		return nil, err
	}
	format, err := logging.ParseFormat(formatStr)
	if err != nil {
		return nil, err
	}
	cfg := logging.DefaultConfig("tsubasax-ctl")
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

func newAPIClient(af apiFlags, stderr io.Writer) (*client.Client, *slog.Logger, error) {
	logger, err := initLogger(af.logLevel, af.logFormat, stderr)
	if err != nil {
		return nil, nil, err
	}
	cli, err := client.New(af.serverURL, af.token, nil)
	if err != nil {
		return nil, logger, err
	}
	return cli, logger, nil
}

func cmdNodes(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		fmt.Fprintln(stderr, "Usage: tsubasax-ctl nodes <list|add|remove|probe> [flags]")
		return 2
	}
	sub := args[0]
	fs := flag.NewFlagSet("nodes "+sub, flag.ContinueOnError)
	fs.SetOutput(stderr)
	var af apiFlags
	registerAPIFlags(fs, &af)

	var (
		id             string
		name           string
		region         string
		tags           string
		publicHost     string
		udpPort        uint
		udpPortEnd     uint
		tcpPort        uint
		hopRange       string
		sni            string
		tlsMode        string
		tlsPin         string
		obfs           bool
		obfsPrefix     string
		transport      string
		look           string
		lookSite       string
		via            string
		carryListen    string
		carryPassword  string
		clientToClient bool
		tailRepair     bool
		also           string
		sshHost        string
		sshPort        uint
		sshUser        string
		sshKey         string
		sshKnown       string
		sshHostKey     string
		sshSudo        bool
		deployMode     string
	)
	fs.StringVar(&id, "id", "", "node id")
	fs.StringVar(&name, "name", "", "node display name")
	fs.StringVar(&region, "region", "", "node region")
	fs.StringVar(&tags, "tags", "", "comma-separated node tags")
	fs.StringVar(&publicHost, "host", "", "public IP or domain")
	fs.UintVar(&udpPort, "udp-port", 443, "UDP listening port")
	fs.UintVar(&udpPortEnd, "udp-port-end", 0, "optional end port for native multi-port UDP listening (up to 64 ports, 0 disables)")
	fs.UintVar(&tcpPort, "tcp-port", 443, "TCP fallback port")
	fs.StringVar(&hopRange, "hop-range", "off", "legacy nftables UDP hop range or off (default off)")
	fs.StringVar(&sni, "sni", "", "TLS SNI (optional with --look quic|tls; leave empty for 16-site auto-selection)")
	fs.StringVar(&tlsMode, "tls-mode", "self-signed", "TLS mode (self-signed|acme|none)")
	fs.StringVar(&tlsPin, "tls-pin", "", "TLS SHA-256 certificate pin")
	fs.BoolVar(&obfs, "obfs", true, "enable obfs")
	fs.StringVar(&obfsPrefix, "obfs-prefix", "", "obfs prefix (auto when empty, or tls|none)")
	fs.StringVar(&transport, "transport", "", "node transport (udp|tcp|auto|faketcp|faketcp-auto)")
	fs.StringVar(&look, "look", "", "wire look (quic|tls; sni may be omitted for 16-site auto-selection)")
	fs.StringVar(&lookSite, "look-site", "", "probe forwarding site host:port (avoid Cloudflare/shared multi-tenant CDN domains)")
	fs.StringVar(&via, "via", "", "relay chain first-hop password")
	fs.StringVar(&carryListen, "carry-listen", "", "relay chain last-hop UDP listen address")
	fs.StringVar(&carryPassword, "carry-password", "", "relay chain last-hop password")
	fs.BoolVar(&clientToClient, "client-to-client", false, "allow tunnel clients to reach each other (yamabiko v313.33+ peers also need let-in = true)")
	fs.BoolVar(&tailRepair, "tail-repair", true, "send proactive FEC tail repairs behind streams")
	fs.StringVar(&also, "also", "", "comma-separated additional entry IP or IP:PORT addresses")
	fs.StringVar(&sshHost, "ssh-host", "", "SSH management host")
	fs.UintVar(&sshPort, "ssh-port", 22, "SSH port")
	fs.StringVar(&sshUser, "ssh-user", "root", "SSH user")
	fs.StringVar(&sshKey, "ssh-key", "", "SSH private key path")
	fs.StringVar(&sshKnown, "known-hosts", "", "SSH known_hosts path")
	fs.StringVar(&sshHostKey, "host-key-sha256", "", "SSH expected SHA256:... host key fingerprint")
	fs.BoolVar(&sshSudo, "ssh-sudo", false, "use sudo -n on remote host")
	fs.StringVar(&deployMode, "mode", "systemd", "node deploy mode (systemd|docker)")

	if err := fs.Parse(args[1:]); err != nil {
		return 2
	}
	obfsExplicit := false
	tcpPortExplicit := false
	tlsModeExplicit := false
	fs.Visit(func(f *flag.Flag) {
		switch f.Name {
		case "obfs":
			obfsExplicit = true
		case "tcp-port":
			tcpPortExplicit = true
		case "tls-mode":
			tlsModeExplicit = true
		}
	})
	if strings.TrimSpace(look) != "" && !obfsExplicit {
		obfs = false
	}
	normTransport := strings.ToLower(strings.TrimSpace(transport))
	if !tcpPortExplicit && (normTransport == "faketcp" || normTransport == "faketcp-auto") {
		tcpPort = 0
		if !tlsModeExplicit {
			tlsMode = "none"
		}
	}
	cli, logger, err := newAPIClient(af, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "%v\n", err)
		return 1
	}
	ctx := context.Background()

	switch sub {
	case "list":
		nodes, lerr := cli.ListNodes(ctx)
		if lerr != nil {
			logger.Error("list nodes failed", logging.KeyEvent, "nodes_list_failed", logging.KeyErr, lerr)
			return 1
		}
		if af.asJSON {
			return writeJSON(stdout, nodes)
		}
		for _, n := range nodes {
			endpoint := fmt.Sprintf("%s:%d", n.PublicHost, n.UDPPort)
			if n.UDPPortEnd > n.UDPPort {
				endpoint = fmt.Sprintf("%s:%d-%d", n.PublicHost, n.UDPPort, n.UDPPortEnd)
			}
			fmt.Fprintf(stdout, "%-16s %-18s %-24s enabled=%v ssh=%v\n", n.ID, n.Name, endpoint, n.Enabled, n.SSHConfigured)
		}
		return 0
	case "add":
		if udpPort == 0 || udpPort > 65535 || udpPortEnd > 65535 || tcpPort > 65535 || sshPort > 65535 {
			fmt.Fprintln(stderr, "invalid port range")
			return 2
		}
		n := model.Node{
			ID:             id,
			Name:           name,
			Region:         region,
			Tags:           splitCSV(tags),
			Enabled:        true,
			PublicHost:     publicHost,
			UDPPort:        uint16(udpPort),
			UDPPortEnd:     uint16(udpPortEnd),
			TCPPort:        uint16(tcpPort),
			HopRange:       hopRange,
			SNI:            sni,
			TLSMode:        tlsMode,
			TLSPin:         tlsPin,
			Obfs:           obfs,
			ObfsPrefix:     obfsPrefix,
			Transport:      transport,
			Look:           look,
			LookSite:       lookSite,
			Via:            via,
			CarryListen:    carryListen,
			CarryPassword:  carryPassword,
			ClientToClient: clientToClient,
			NoTailRepair:   !tailRepair,
			Also:           splitCSV(also),
			DeployMode:     deployMode,
			SSH: model.SSHConfig{
				Host:           sshHost,
				Port:           uint16(sshPort),
				User:           sshUser,
				KeyPath:        sshKey,
				KnownHostsPath: sshKnown,
				HostKeySHA256:  sshHostKey,
				Sudo:           sshSudo,
			},
		}
		created, cerr := cli.CreateNode(ctx, n)
		if cerr != nil {
			logger.Error("add node failed", logging.KeyEvent, "node_add_failed", logging.KeyErr, cerr)
			return 1
		}
		if af.asJSON {
			return writeJSON(stdout, created)
		}
		fmt.Fprintf(stdout, "Added node %s (%s:%d)\n", created.ID, created.PublicHost, created.UDPPort)
		return 0
	case "remove":
		if fs.NArg() != 1 {
			fmt.Fprintln(stderr, "Usage: tsubasax-ctl nodes remove [flags] <node-id>")
			return 2
		}
		if rerr := cli.DeleteNode(ctx, fs.Arg(0)); rerr != nil {
			logger.Error("remove node failed", logging.KeyEvent, "node_remove_failed", logging.KeyErr, rerr)
			return 1
		}
		fmt.Fprintf(stdout, "Removed node %s\n", fs.Arg(0))
		return 0
	case "probe":
		if fs.NArg() != 1 {
			fmt.Fprintln(stderr, "Usage: tsubasax-ctl nodes probe [flags] <node-id>")
			return 2
		}
		rep, perr := cli.ProbeNode(ctx, fs.Arg(0))
		if perr != nil {
			logger.Error("probe node failed", logging.KeyEvent, "node_probe_failed", logging.KeyErr, perr)
			return 1
		}
		if af.asJSON {
			return writeJSON(stdout, rep)
		}
		fmt.Fprintf(stdout, "Node %s: status=%s mode=%s latency=%dms\n", rep.NodeID, rep.Status, rep.ProbeMode, rep.LatencyMS)
		return 0
	default:
		fmt.Fprintf(stderr, "unknown nodes subcommand %q\n", sub)
		return 2
	}
}

func cmdUsers(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		fmt.Fprintln(stderr, "Usage: tsubasax-ctl users <list|add|enable|disable|remove|rotate|links> [flags]")
		return 2
	}
	sub := args[0]
	fs := flag.NewFlagSet("users "+sub, flag.ContinueOnError)
	fs.SetOutput(stderr)
	var af apiFlags
	registerAPIFlags(fs, &af)

	var (
		nodeTags    string
		ips         string
		streamsOnly bool
		toNode      string
		reason      string
		noSync      bool
		transport   string
		quotaBytes  uint64
		expiresAt   string
	)
	fs.StringVar(&nodeTags, "tags", "", "comma-separated authorized node tags")
	fs.StringVar(&ips, "ips", "", "comma-separated explicit peer IPs")
	fs.BoolVar(&streamsOnly, "streams-only", false, "emit ips = \"none\" (streams-only peer without TUN IP)")
	fs.StringVar(&toNode, "to", "", "mesh destination node name for relay forwarding (mutually exclusive with --ips and --streams-only)")
	fs.StringVar(&reason, "reason", "disabled", "refuse reason when disabling user")
	fs.BoolVar(&noSync, "no-sync", false, "rotate password in control plane without syncing nodes")
	fs.StringVar(&transport, "transport", "", "transport override for links")
	fs.Uint64Var(&quotaBytes, "quota-bytes", 0, "optional traffic quota in bytes (0 = unlimited)")
	fs.StringVar(&expiresAt, "expires-at", "", "optional user expiry time in RFC3339 format")
	if err := fs.Parse(args[1:]); err != nil {
		return 2
	}

	cli, logger, err := newAPIClient(af, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "%v\n", err)
		return 1
	}
	ctx := context.Background()

	switch sub {
	case "list":
		users, lerr := cli.ListUsers(ctx)
		if lerr != nil {
			logger.Error("list users failed", logging.KeyEvent, "users_list_failed", logging.KeyErr, lerr)
			return 1
		}
		if af.asJSON {
			return writeJSON(stdout, users)
		}
		for _, u := range users {
			extra := ""
			if u.To != "" {
				extra = " to=" + u.To
			} else if u.StreamsOnly {
				extra = " streams_only=true"
			}
			fmt.Fprintf(stdout, "%-16s enabled=%-5v tags=%s%s\n", u.Name, u.Enabled, strings.Join(u.NodeTags, ","), extra)
		}
		return 0
	case "add":
		if fs.NArg() != 1 {
			fmt.Fprintln(stderr, "Usage: tsubasax-ctl users add [flags] <name>")
			return 2
		}
		var parsedExp time.Time
		if strings.TrimSpace(expiresAt) != "" {
			var perr error
			parsedExp, perr = time.Parse(time.RFC3339, strings.TrimSpace(expiresAt))
			if perr != nil {
				fmt.Fprintf(stderr, "invalid --expires-at (expected RFC3339): %v\n", perr)
				return 2
			}
		}
		created, cerr := cli.CreateUser(ctx, service.CreateUserRequest{
			Name:              fs.Arg(0),
			IPs:               splitCSV(ips),
			StreamsOnly:       streamsOnly,
			To:                strings.TrimSpace(toNode),
			NodeTags:          splitCSV(nodeTags),
			TrafficQuotaBytes: quotaBytes,
			ExpiresAt:         parsedExp,
		})
		if cerr != nil {
			logger.Error("create user failed", logging.KeyEvent, "user_create_failed", logging.KeyErr, cerr)
			return 1
		}
		if af.asJSON {
			return writeJSON(stdout, created)
		}
		fmt.Fprintf(stdout, "Created user %s\n", created.Name)
		return 0
	case "enable", "disable":
		if fs.NArg() != 1 {
			fmt.Fprintf(stderr, "Usage: tsubasax-ctl users %s [flags] <name>\n", sub)
			return 2
		}
		updated, uerr := cli.SetUserEnabled(ctx, fs.Arg(0), sub == "enable", reason)
		if uerr != nil {
			logger.Error("update user failed", logging.KeyEvent, "user_update_failed", logging.KeyErr, uerr)
			return 1
		}
		if af.asJSON {
			return writeJSON(stdout, updated)
		}
		fmt.Fprintf(stdout, "User %s enabled=%v\n", updated.Name, updated.Enabled)
		return 0
	case "remove":
		if fs.NArg() != 1 {
			fmt.Fprintln(stderr, "Usage: tsubasax-ctl users remove [flags] <name>")
			return 2
		}
		if rerr := cli.DeleteUser(ctx, fs.Arg(0)); rerr != nil {
			logger.Error("remove user failed", logging.KeyEvent, "user_remove_failed", logging.KeyErr, rerr)
			return 1
		}
		fmt.Fprintf(stdout, "Removed user %s\n", fs.Arg(0))
		return 0
	case "rotate":
		if fs.NArg() != 1 {
			fmt.Fprintln(stderr, "Usage: tsubasax-ctl users rotate [flags] <name>")
			return 2
		}
		res, rerr := cli.RotateUser(ctx, fs.Arg(0), service.RotateUserRequest{NoSync: noSync})
		if rerr != nil {
			logger.Error("rotate user failed", logging.KeyEvent, "user_rotate_failed", logging.KeyErr, rerr)
			return 1
		}
		if af.asJSON {
			return writeJSON(stdout, res)
		}
		fmt.Fprintf(stdout, "Rotated password for %s (committed=%v)\n", res.User.Name, res.Committed)
		return 0
	case "links":
		if fs.NArg() != 1 {
			fmt.Fprintln(stderr, "Usage: tsubasax-ctl users links [flags] <name>")
			return 2
		}
		links, lerr := cli.UserLinks(ctx, fs.Arg(0), transport)
		if lerr != nil {
			logger.Error("fetch user links failed", logging.KeyEvent, "user_links_failed", logging.KeyErr, lerr)
			return 1
		}
		if af.asJSON {
			return writeJSON(stdout, links)
		}
		for _, l := range links {
			fmt.Fprintln(stdout, l.URI)
		}
		return 0
	default:
		fmt.Fprintf(stderr, "unknown users subcommand %q\n", sub)
		return 2
	}
}

func cmdTokens(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		fmt.Fprintln(stderr, "Usage: tsubasax-ctl tokens <api-list|api-create|api-revoke|sub-list|sub-create|sub-rotate|sub-revoke> [flags]")
		return 2
	}
	sub := args[0]
	fs := flag.NewFlagSet("tokens "+sub, flag.ContinueOnError)
	fs.SetOutput(stderr)
	var af apiFlags
	registerAPIFlags(fs, &af)

	var (
		name      string
		role      string
		userName  string
		nodeTags  string
		transport string
	)
	fs.StringVar(&name, "name", "", "token display name")
	fs.StringVar(&role, "role", string(model.RoleReadOnly), "api token role (admin|readonly)")
	fs.StringVar(&userName, "user", "", "user name bound to subscription token")
	fs.StringVar(&nodeTags, "tags", "", "comma-separated node tag filter")
	fs.StringVar(&transport, "transport", "", "transport override")
	if err := fs.Parse(args[1:]); err != nil {
		return 2
	}

	cli, logger, err := newAPIClient(af, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "%v\n", err)
		return 1
	}
	ctx := context.Background()

	switch sub {
	case "api-list":
		list, lerr := cli.ListAPITokens(ctx)
		if lerr != nil {
			logger.Error("list api tokens failed", logging.KeyEvent, "api_tokens_list_failed", logging.KeyErr, lerr)
			return 1
		}
		if af.asJSON {
			return writeJSON(stdout, list)
		}
		for _, t := range list {
			fmt.Fprintf(stdout, "%-18s %-20s %-10s revoked=%v\n", t.ID, t.Name, t.Role, t.Revoked)
		}
		return 0
	case "api-create":
		created, cerr := cli.CreateAPIToken(ctx, service.CreateAPITokenRequest{Name: name, Role: model.Role(role)})
		if cerr != nil {
			logger.Error("create api token failed", logging.KeyEvent, "api_token_create_failed", logging.KeyErr, cerr)
			return 1
		}
		if af.asJSON {
			return writeJSON(stdout, created)
		}
		fmt.Fprintf(stdout, "ID:    %s\nRole:  %s\nToken: %s\n", created.Token.ID, created.Token.Role, created.Plaintext)
		return 0
	case "api-revoke":
		if fs.NArg() != 1 {
			fmt.Fprintln(stderr, "Usage: tsubasax-ctl tokens api-revoke [flags] <id>")
			return 2
		}
		if rerr := cli.RevokeAPIToken(ctx, fs.Arg(0)); rerr != nil {
			logger.Error("revoke api token failed", logging.KeyEvent, "api_token_revoke_failed", logging.KeyErr, rerr)
			return 1
		}
		fmt.Fprintf(stdout, "Revoked API token %s\n", fs.Arg(0))
		return 0
	case "sub-list":
		list, lerr := cli.ListSubTokens(ctx)
		if lerr != nil {
			logger.Error("list sub tokens failed", logging.KeyEvent, "sub_tokens_list_failed", logging.KeyErr, lerr)
			return 1
		}
		if af.asJSON {
			return writeJSON(stdout, list)
		}
		for _, t := range list {
			fmt.Fprintf(stdout, "%-18s %-20s user=%-14s revoked=%v\n", t.ID, t.Name, t.UserName, t.Revoked)
		}
		return 0
	case "sub-create":
		created, cerr := cli.CreateSubToken(ctx, service.CreateSubTokenRequest{
			Name:              name,
			UserName:          userName,
			NodeTags:          splitCSV(nodeTags),
			TransportOverride: transport,
		})
		if cerr != nil {
			logger.Error("create sub token failed", logging.KeyEvent, "sub_token_create_failed", logging.KeyErr, cerr)
			return 1
		}
		if af.asJSON {
			return writeJSON(stdout, created)
		}
		fmt.Fprintf(stdout, "ID:    %s\nPath:  %s\nToken: %s\n", created.Token.ID, created.Path, created.Plaintext)
		return 0
	case "sub-rotate":
		if fs.NArg() != 1 {
			fmt.Fprintln(stderr, "Usage: tsubasax-ctl tokens sub-rotate [flags] <id>")
			return 2
		}
		created, rerr := cli.RotateSubToken(ctx, fs.Arg(0))
		if rerr != nil {
			logger.Error("rotate sub token failed", logging.KeyEvent, "sub_token_rotate_failed", logging.KeyErr, rerr)
			return 1
		}
		if af.asJSON {
			return writeJSON(stdout, created)
		}
		fmt.Fprintf(stdout, "New ID:    %s\nNew Path:  %s\nNew Token: %s\n", created.Token.ID, created.Path, created.Plaintext)
		return 0
	case "sub-revoke":
		if fs.NArg() != 1 {
			fmt.Fprintln(stderr, "Usage: tsubasax-ctl tokens sub-revoke [flags] <id>")
			return 2
		}
		if rerr := cli.RevokeSubToken(ctx, fs.Arg(0)); rerr != nil {
			logger.Error("revoke sub token failed", logging.KeyEvent, "sub_token_revoke_failed", logging.KeyErr, rerr)
			return 1
		}
		fmt.Fprintf(stdout, "Revoked subscription token %s\n", fs.Arg(0))
		return 0
	default:
		fmt.Fprintf(stderr, "unknown tokens subcommand %q\n", sub)
		return 2
	}
}

func cmdSync(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("sync", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var af apiFlags
	registerAPIFlags(fs, &af)

	var (
		nodes      string
		dryRun     bool
		noRollback bool
		noReload   bool
		conc       int
	)
	fs.StringVar(&nodes, "nodes", "", "comma-separated target node IDs")
	fs.BoolVar(&dryRun, "dry-run", false, "validate without pushing changes")
	fs.BoolVar(&noRollback, "no-rollback", false, "disable fleet rollback when a node fails")
	fs.BoolVar(&noReload, "no-reload", false, "skip reloading remote tsubasax-node service")
	fs.IntVar(&conc, "concurrency", model.DefaultConcurrency, "max concurrent node syncs")
	if err := fs.Parse(args); err != nil {
		return 2
	}

	cli, logger, err := newAPIClient(af, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "%v\n", err)
		return 1
	}
	rb := !noRollback
	rec, serr := cli.Sync(context.Background(), service.SyncRequest{
		NodeIDs:           splitCSV(nodes),
		DryRun:            dryRun,
		NoReload:          noReload,
		RollbackOnFailure: &rb,
		Concurrency:       conc,
	})
	if serr != nil {
		logger.Error("sync failed", logging.KeyEvent, "sync_failed", logging.KeyErr, serr)
		return 1
	}
	if af.asJSON {
		return writeJSON(stdout, rec)
	}
	fmt.Fprintf(stdout, "Sync %s: status=%s nodes=%d\n", rec.ID, rec.Status, len(rec.Nodes))
	return 0
}

func cmdHealth(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("health", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var af apiFlags
	registerAPIFlags(fs, &af)
	if err := fs.Parse(args); err != nil {
		return 2
	}

	cli, logger, err := newAPIClient(af, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "%v\n", err)
		return 1
	}
	rep, herr := cli.Health(context.Background())
	if herr != nil {
		logger.Error("fetch cluster health failed", logging.KeyEvent, "health_failed", logging.KeyErr, herr)
		return 1
	}
	if af.asJSON {
		return writeJSON(stdout, rep)
	}
	fmt.Fprintf(stdout, "Cluster: %s (healthy=%d degraded=%d unhealthy=%d unknown=%d)\n",
		rep.Status, rep.HealthyNodes, rep.Degraded, rep.Unhealthy, rep.Unknown)
	for _, n := range rep.Nodes {
		fmt.Fprintf(stdout, "  %-16s %-10s %4dms mode=%s\n", n.NodeID, n.Status, n.LatencyMS, n.ProbeMode)
	}
	return 0
}

func cmdSub(args []string, stdout, stderr io.Writer) int {
	if len(args) > 0 && args[0] == "render" {
		return cmdSubRender(args[1:], stdout, stderr)
	}
	fs := flag.NewFlagSet("sub", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var af apiFlags
	registerAPIFlags(fs, &af)
	var base64Fmt bool
	fs.BoolVar(&base64Fmt, "base64", false, "request base64-encoded subscription")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if fs.NArg() != 1 {
		fmt.Fprintln(stderr, "Usage: tsubasax-ctl sub [flags] <sub-token>")
		return 2
	}
	cli, logger, err := newAPIClient(af, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "%v\n", err)
		return 1
	}
	body, _, ferr := cli.FetchSubscription(context.Background(), fs.Arg(0), base64Fmt)
	if ferr != nil {
		logger.Error("fetch subscription failed", logging.KeyEvent, "sub_fetch_failed", logging.KeyErr, ferr)
		return 1
	}
	_, _ = stdout.Write(body)
	return 0
}

func cmdSubRender(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("sub render", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var (
		invPath   string
		statePath string
		userName  string
		transport string
		base64Fmt bool
	)
	fs.StringVar(&invPath, "f", "", "path to nodes.yaml")
	fs.StringVar(&statePath, "state", "", "optional path to local state file")
	fs.StringVar(&userName, "user", "", "target user name")
	fs.StringVar(&transport, "transport", "", "transport override")
	fs.BoolVar(&base64Fmt, "base64", false, "output base64-encoded subscription")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if invPath == "" || userName == "" {
		fmt.Fprintln(stderr, "Usage: tsubasax-ctl sub render -f <nodes.yaml> --user <name> [--base64]")
		return 2
	}
	inv, err := inventory.Load(invPath, statePath)
	if err != nil {
		fmt.Fprintf(stderr, "%v\n", err)
		return 1
	}
	r := inventory.NewRunner(nil, nil)
	rendered, err := r.RenderSubscription(inv, userName, transport, base64Fmt)
	if err != nil {
		fmt.Fprintf(stderr, "%v\n", err)
		return 1
	}
	_, _ = stdout.Write(rendered.Body)
	return 0
}

func cmdApply(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("apply", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var (
		invPath         string
		statePath       string
		nodes           string
		concurrency     int
		dryRun          bool
		noReload        bool
		noRollback      bool
		ensureInstalled bool
		logLevel        string
		logFormat       string
		asJSON          bool
	)
	fs.StringVar(&invPath, "f", "", "path to nodes.yaml")
	fs.StringVar(&statePath, "state", "", "optional path to local state file")
	fs.StringVar(&nodes, "nodes", "", "comma-separated target node IDs")
	fs.IntVar(&concurrency, "concurrency", 0, "max concurrent SSH node operations")
	fs.BoolVar(&dryRun, "dry-run", false, "validate and preview without modifying nodes")
	fs.BoolVar(&noReload, "no-reload", false, "skip restarting remote tsubasax-node service")
	fs.BoolVar(&noRollback, "no-rollback", false, "disable fleet rollback on failure")
	fs.BoolVar(&ensureInstalled, "deploy", false, "run remote tsubasax-node install when node.json is missing")
	fs.StringVar(&logLevel, "log-level", "info", "log level")
	fs.StringVar(&logFormat, "log-format", "auto", "log format")
	fs.BoolVar(&asJSON, "json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if invPath == "" {
		fmt.Fprintln(stderr, "Usage: tsubasax-ctl apply -f <nodes.yaml> [flags]")
		return 2
	}
	logger, err := initLogger(logLevel, logFormat, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}
	inv, err := inventory.Load(invPath, statePath)
	if err != nil {
		logger.Error("load inventory failed", logging.KeyEvent, "inventory_load_failed", logging.KeyErr, err)
		return 1
	}
	rb := !noRollback
	r := inventory.NewRunner(sshops.NewOperator(nil), logger)
	rec, aerr := r.Apply(context.Background(), inv, inventory.ApplyOptions{
		NodeIDs:           splitCSV(nodes),
		Concurrency:       concurrency,
		DryRun:            dryRun,
		NoReload:          noReload,
		RollbackOnFailure: &rb,
		EnsureInstalled:   ensureInstalled,
	})
	if asJSON {
		_ = writeJSON(stdout, rec)
	} else {
		fmt.Fprintf(stdout, "Apply %s: status=%s nodes=%d\n", rec.ID, rec.Status, len(rec.Nodes))
		for _, nr := range rec.Nodes {
			fmt.Fprintf(stdout, "  %-16s success=%-5v rolled_back=%-5v peers=%d (%dms)\n", nr.NodeID, nr.Success, nr.RolledBack, nr.PeerCount, nr.DurationMS)
		}
	}
	if aerr != nil {
		logger.Error("apply failed", logging.KeyEvent, "inventory_apply_failed", logging.KeyErr, aerr)
		return 1
	}
	return 0
}

func cmdRotate(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("rotate", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var (
		invPath     string
		statePath   string
		userName    string
		nodes       string
		concurrency int
		noReload    bool
		logLevel    string
		logFormat   string
		asJSON      bool
	)
	fs.StringVar(&invPath, "f", "", "path to nodes.yaml")
	fs.StringVar(&statePath, "state", "", "optional path to local state file")
	fs.StringVar(&userName, "user", "", "user name to rotate")
	fs.StringVar(&nodes, "nodes", "", "comma-separated target node IDs")
	fs.IntVar(&concurrency, "concurrency", 0, "max concurrent SSH operations")
	fs.BoolVar(&noReload, "no-reload", false, "skip restarting remote tsubasax-node service")
	fs.StringVar(&logLevel, "log-level", "info", "log level")
	fs.StringVar(&logFormat, "log-format", "auto", "log format")
	fs.BoolVar(&asJSON, "json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if invPath == "" || userName == "" {
		fmt.Fprintln(stderr, "Usage: tsubasax-ctl rotate -f <nodes.yaml> --user <name> [flags]")
		return 2
	}
	logger, err := initLogger(logLevel, logFormat, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}
	inv, err := inventory.Load(invPath, statePath)
	if err != nil {
		logger.Error("load inventory failed", logging.KeyEvent, "inventory_load_failed", logging.KeyErr, err)
		return 1
	}
	r := inventory.NewRunner(sshops.NewOperator(nil), logger)
	rec, rerr := r.Rotate(context.Background(), inv, inventory.RotateOptions{
		UserName:    userName,
		NodeIDs:     splitCSV(nodes),
		Concurrency: concurrency,
		NoReload:    noReload,
	})
	if asJSON {
		_ = writeJSON(stdout, rec)
	} else {
		fmt.Fprintf(stdout, "Rotate %s (%s): status=%s\n", userName, rec.ID, rec.Status)
	}
	if rerr != nil {
		logger.Error("rotate failed", logging.KeyEvent, "inventory_rotate_failed", logging.KeyErr, rerr)
		return 1
	}
	return 0
}

func cmdStatus(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("status", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var (
		invPath   string
		statePath string
		logLevel  string
		logFormat string
		asJSON    bool
	)
	fs.StringVar(&invPath, "f", "", "path to nodes.yaml")
	fs.StringVar(&statePath, "state", "", "optional path to local state file")
	fs.StringVar(&logLevel, "log-level", "info", "log level")
	fs.StringVar(&logFormat, "log-format", "auto", "log format")
	fs.BoolVar(&asJSON, "json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if invPath == "" {
		fmt.Fprintln(stderr, "Usage: tsubasax-ctl status -f <nodes.yaml> [--json]")
		return 2
	}
	logger, err := initLogger(logLevel, logFormat, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 1
	}
	inv, err := inventory.Load(invPath, statePath)
	if err != nil {
		logger.Error("load inventory failed", logging.KeyEvent, "inventory_load_failed", logging.KeyErr, err)
		return 1
	}
	r := inventory.NewRunner(sshops.NewOperator(nil), logger)
	rep := r.Status(context.Background(), inv)
	if asJSON {
		return writeJSON(stdout, rep)
	}
	fmt.Fprintf(stdout, "Cluster: %s (healthy=%d degraded=%d unhealthy=%d)\n", rep.Status, rep.HealthyNodes, rep.Degraded, rep.Unhealthy)
	for _, n := range rep.Nodes {
		fmt.Fprintf(stdout, "  %-16s %-10s %4dms mode=%s\n", n.NodeID, n.Status, n.LatencyMS, n.ProbeMode)
	}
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
	if asJSON {
		return writeJSON(stdout, map[string]string{
			"component": "tsubasax-ctl",
			"version":   buildVersion,
			"commit":    buildCommit,
		})
	}
	fmt.Fprintf(stdout, "tsubasax-ctl %s (%s)\n", buildVersion, buildCommit)
	return 0
}

func splitCSV(raw string) []string {
	var out []string
	for part := range strings.SplitSeq(raw, ",") {
		if trimmed := strings.TrimSpace(part); trimmed != "" {
			out = append(out, trimmed)
		}
	}
	return out
}

func writeJSON(w io.Writer, v any) int {
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	if err := enc.Encode(v); err != nil {
		return 1
	}
	return 0
}
