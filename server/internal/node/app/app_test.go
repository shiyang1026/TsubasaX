package app_test

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"log/slog"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"golang.org/x/crypto/acme"

	"github.com/shiyang1026/TsubasaX/server/internal/node/app"
	"github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
	"github.com/shiyang1026/TsubasaX/server/internal/node/system"
)

type fakeRunner struct {
	mu              sync.Mutex
	calls           []string
	failOnMatch     string
	nftActive       bool
	nftTableOut     string
	tsubasaTableOut map[string]string
	svcActive       bool
	svcCrashLoop    bool
	mainPID         int
	ssTCPOutput     map[uint16]string
	onReload        func(unit string)
	journalOut      string
	ufwActive       bool
	ufwAdded        string
}

func (f *fakeRunner) Run(_ context.Context, name string, args ...string) (system.CommandResult, error) {
	line := strings.TrimSpace(name + " " + strings.Join(args, " "))
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, line)

	if f.failOnMatch != "" && strings.Contains(line, f.failOnMatch) {
		return system.CommandResult{ExitCode: 1, Stderr: "injected failure"}, fmt.Errorf("injected failure on %q", line)
	}

	switch {
	case line == "ip -4 route show default":
		return system.CommandResult{Stdout: "default via 192.0.2.1 dev eth0\n"}, nil
	case line == "ufw status":
		if f.ufwActive {
			return system.CommandResult{Stdout: "Status: active\n"}, nil
		}
		return system.CommandResult{Stdout: "Status: inactive\n"}, nil
	case line == "ufw show added":
		return system.CommandResult{Stdout: f.ufwAdded}, nil
	case line == "firewall-cmd --state":
		return system.CommandResult{ExitCode: 1}, errors.New("not running")
	case name == "nft" && len(args) >= 2 && args[0] == "-f":
		f.nftActive = true
		if raw, rerr := os.ReadFile(args[1]); rerr == nil {
			f.nftTableOut = string(raw)
		}
		return system.CommandResult{}, nil
	case line == "nft list tables":
		if f.nftActive {
			return system.CommandResult{Stdout: "table inet tsubasax_node\n"}, nil
		}
		return system.CommandResult{}, nil
	case line == "nft list table inet tsubasax_node":
		if f.nftActive {
			return system.CommandResult{Stdout: f.nftTableOut}, nil
		}
		return system.CommandResult{ExitCode: 1}, errors.New("table does not exist")
	case name == "nft" && len(args) == 4 && args[0] == "list" && args[1] == "table" && args[2] == "inet" && strings.HasPrefix(args[3], "tsubasa_"):
		if f.tsubasaTableOut != nil {
			if out, ok := f.tsubasaTableOut[args[3]]; ok {
				return system.CommandResult{Stdout: out}, nil
			}
		}
		return system.CommandResult{ExitCode: 1}, errors.New("table does not exist")
	case line == "nft delete table inet tsubasax_node":
		f.nftActive = false
		f.nftTableOut = ""
		return system.CommandResult{}, nil
	case name == "systemctl" && len(args) >= 3 && args[0] == "enable" && args[2] == system.UnitMainService:
		if !f.svcCrashLoop {
			f.svcActive = true
		}
		return system.CommandResult{}, nil
	case name == "systemctl" && len(args) >= 3 && args[0] == "disable" && args[2] == system.UnitMainService:
		f.svcActive = false
		return system.CommandResult{}, nil
	case name == "systemctl" && len(args) >= 2 && args[0] == "is-active":
		if f.svcActive {
			return system.CommandResult{Stdout: "active\n"}, nil
		}
		if f.svcCrashLoop {
			return system.CommandResult{Stdout: "activating\n", ExitCode: 3}, errors.New("activating")
		}
		return system.CommandResult{Stdout: "inactive\n", ExitCode: 3}, errors.New("inactive")
	case name == "systemctl" && len(args) >= 4 && args[0] == "show" && args[2] == "MainPID":
		if f.mainPID > 0 {
			return system.CommandResult{Stdout: fmt.Sprintf("%d\n", f.mainPID)}, nil
		}
		return system.CommandResult{Stdout: "0\n"}, nil
	case name == "systemctl" && len(args) >= 2 && args[0] == "reload":
		if f.onReload != nil {
			f.onReload(args[1])
		}
		return system.CommandResult{}, nil
	case name == "ss" && len(args) >= 3 && args[1] == "-tlnp":
		if f.ssTCPOutput != nil {
			var startPort, endPort uint16
			if n, err := fmt.Sscanf(args[2], "sport >= :%d and sport <= :%d", &startPort, &endPort); err == nil && n == 2 {
				var lines []string
				for port := startPort; ; port++ {
					if out, ok := f.ssTCPOutput[port]; ok && strings.TrimSpace(out) != "" {
						lines = append(lines, out)
					}
					if port == endPort {
						break
					}
				}
				return system.CommandResult{Stdout: strings.Join(lines, "\n")}, nil
			}
			for port, out := range f.ssTCPOutput {
				if args[2] == fmt.Sprintf("sport = :%d", port) {
					return system.CommandResult{Stdout: out}, nil
				}
			}
		}
		return system.CommandResult{}, nil
	case name == "journalctl":
		return system.CommandResult{Stdout: f.journalOut}, nil
	default:
		return system.CommandResult{}, nil
	}
}

func (f *fakeRunner) RunWithStdin(ctx context.Context, _ string, name string, args ...string) (system.CommandResult, error) {
	return f.Run(ctx, name, args...)
}

func (f *fakeRunner) LookPath(name string) (string, error) {
	return "/usr/sbin/" + name, nil
}

func newTestApp(t *testing.T, runner *fakeRunner) (*app.App, string) {
	t.Helper()
	root := t.TempDir()
	tsBin := filepath.Join(root, "tsubasa-tun")
	nodeBin := filepath.Join(root, "tsubasax-node")
	tunDev := filepath.Join(root, "tun")
	require.NoError(t, os.WriteFile(tsBin, []byte("tsubasa-v1"), 0o755))
	require.NoError(t, os.WriteFile(nodeBin, []byte("node-v1"), 0o755))
	require.NoError(t, os.WriteFile(tunDev, []byte{}, 0o600))

	a := app.New(config.Paths{
		ConfigDir: filepath.Join(root, "etc"),
		StateDir:  filepath.Join(root, "var"),
	}, nil)
	a.SystemdDir = filepath.Join(root, "systemd")
	a.SysctlPath = filepath.Join(root, "sysctl.d", "99-tsubasax-node.conf")
	a.ModulesLoadPath = filepath.Join(root, "modules-load.d", "tsubasax-node.conf")
	a.LicenseDir = filepath.Join(root, "licenses")
	a.NodeBin = nodeBin
	a.Runner = runner
	a.TotalRAMBytes = func() uint64 { return 512 * 1024 * 1024 }
	a.BBRAvailable = func() bool { return true }
	a.TunDevicePath = tunDev
	a.RestartVerifyDelay = 0
	a.HotReloadVerifyWindow = 100 * time.Millisecond
	a.HotReloadPollInterval = 10 * time.Millisecond
	a.SkipBinaryVerify = true
	a.ReadRmemMax = func() (int, error) { return 0, os.ErrNotExist }
	a.CheckPortAvailable = func(context.Context, string, uint16, int) error { return nil }
	return a, tsBin
}

func tempUnixSocketPath(t *testing.T, name string) string {
	t.Helper()
	t.Setenv("TMPDIR", "/tmp")
	return filepath.Join(t.TempDir(), name)
}

func buildTestBundleTarGz(t *testing.T, files map[string][]byte) []byte {
	t.Helper()
	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gz)
	for name, content := range files {
		hdr := &tar.Header{
			Name:     "tsubasax-node-tsubasa-noncommercial-v0.2.0-linux-amd64/" + name,
			Mode:     0o755,
			Size:     int64(len(content)),
			Typeflag: tar.TypeReg,
		}
		require.NoError(t, tw.WriteHeader(hdr))
		_, err := tw.Write(content)
		require.NoError(t, err)
	}
	require.NoError(t, tw.Close())
	require.NoError(t, gz.Close())
	return buf.Bytes()
}

func TestInstallLifecycleStatusDoctorPeersLinkAndIdempotentUninstall(t *testing.T) {
	runner := &fakeRunner{ufwActive: true}
	a, tsBin := newTestApp(t, runner)

	res, err := a.Install(context.Background(), app.InstallOptions{
		NodeName:    "Tokyo-Edge",
		DeployMode:  config.DeployModeSystemd,
		PublicHost:  "203.0.113.10",
		UDPPort:     443,
		TCPPort:     443,
		HopRange:    "20000-50000",
		TunName:     "tsub0",
		TunCIDR:     "10.9.0.1/24",
		TunMTU:      1380,
		Obfs:        true,
		ObfsPrefix:  "tls",
		FEC:         true,
		HARQ:        true,
		Streams:     true,
		IdleTimeout: "2m",
		TsubasaBin:  tsBin,
	})
	require.NoError(t, err)
	assert.Equal(t, config.TLSModeSelfSigned, res.Config.TLSMode)
	assert.Equal(t, 50, res.Config.GoGC)
	assert.Equal(t, "256MiB", res.Config.GoMemLimit)
	assert.Equal(t, "eth0", res.Config.ExternalInterface)
	assert.Equal(t, config.FirewallUFW, res.Config.FirewallBackend)
	assert.Contains(t, res.ShareLink.URI, "tsubasa://")
	assert.Contains(t, res.ShareLink.URI, "pin=")

	// Verify status & doctor.
	st, err := a.Status(context.Background())
	require.NoError(t, err)
	assert.Equal(t, "active", st.ServiceState)
	assert.True(t, st.NFTTableActive)
	assert.Equal(t, 1, st.PeerCount)

	doc := a.Doctor(context.Background())
	assert.True(t, doc.Healthy, "checks: %+v", doc.Checks)

	// Add second peer & export links.
	added, sh, err := a.PeersAdd(context.Background(), peers.AddOptions{Name: "phone"}, false)
	require.NoError(t, err)
	assert.Equal(t, []string{"10.9.0.3"}, added.IPs)
	assert.Contains(t, sh.URI, "#Tokyo-Edge-phone")

	allLinks, err := a.Link("", true, "")
	require.NoError(t, err)
	assert.Len(t, allLinks, 2)

	// Revoke excludes peer from Link --all.
	require.NoError(t, a.PeersRevoke(context.Background(), "phone", "lost", false))
	allLinks, err = a.Link("", true, "")
	require.NoError(t, err)
	assert.Len(t, allLinks, 1)

	// Uninstall twice must be idempotent and clean up nft table, systemd units, and files.
	require.NoError(t, a.Uninstall(context.Background(), true))
	assert.False(t, runner.nftActive)
	assert.False(t, runner.svcActive)
	_, err = os.Stat(a.Paths.ConfigDir)
	assert.True(t, errors.Is(err, os.ErrNotExist))
	_, err = os.Stat(a.SysctlPath)
	assert.True(t, errors.Is(err, os.ErrNotExist))

	require.NoError(t, a.Uninstall(context.Background(), true))
}

func TestInstallRollsBackCompletelyOnSystemdStartFailure(t *testing.T) {
	runner := &fakeRunner{
		ufwActive:   true,
		failOnMatch: "enable --now tsubasax-node.service",
	}
	a, tsBin := newTestApp(t, runner)

	_, err := a.Install(context.Background(), app.InstallOptions{
		NodeName:    "Rollback-Test",
		DeployMode:  config.DeployModeSystemd,
		PublicHost:  "203.0.113.10",
		UDPPort:     443,
		TCPPort:     443,
		HopRange:    "20000-50000",
		TunName:     "tsub0",
		TunCIDR:     "10.9.0.1/24",
		TunMTU:      1380,
		Obfs:        true,
		FEC:         true,
		HARQ:        true,
		Streams:     true,
		IdleTimeout: "2m",
		TsubasaBin:  tsBin,
	})
	require.Error(t, err)

	// All artifacts written during failed install must be rolled back.
	assert.False(t, runner.nftActive, "nftables table must be removed on rollback")
	for _, path := range []string{
		a.Paths.NodeJSONPath(),
		a.Paths.ServerTOMLPath(),
		a.Paths.PeersTOMLPath(),
		a.Paths.NFTablesPath(),
		a.Paths.CertPath(),
		a.Paths.KeyPath(),
		a.SysctlPath,
		system.UnitPath(a.SystemdDir, system.UnitMainService),
		system.UnitPath(a.SystemdDir, system.UnitNFTService),
	} {
		_, statErr := os.Stat(path)
		assert.True(t, errors.Is(statErr, os.ErrNotExist), "expected %s to be rolled back", path)
	}
}

func TestInstallFailsFastOnPortConflictWithoutTouchingHost(t *testing.T) {
	runner := &fakeRunner{ufwActive: true}
	a, tsBin := newTestApp(t, runner)
	a.CheckPortAvailable = func(_ context.Context, proto string, port uint16, _ int) error {
		if proto == "udp" && port == 443 {
			return errors.New("udp port 443 is already in use by caddy (pid 994704)")
		}
		return nil
	}

	_, err := a.Install(context.Background(), app.InstallOptions{
		NodeName:    "Conflict-Test",
		DeployMode:  config.DeployModeSystemd,
		PublicHost:  "203.0.113.10",
		UDPPort:     443,
		TCPPort:     443,
		HopRange:    "20000-50000",
		TunName:     "tsub0",
		TunCIDR:     "10.9.0.1/24",
		TunMTU:      1380,
		Obfs:        true,
		IdleTimeout: "2m",
		TsubasaBin:  tsBin,
	})
	require.Error(t, err)
	assert.Contains(t, err.Error(), "caddy (pid 994704)")
	assert.False(t, runner.nftActive)
	_, statErr := os.Stat(a.Paths.NodeJSONPath())
	assert.True(t, errors.Is(statErr, os.ErrNotExist))
}

func TestInstallRollsBackWhenServiceCrashLoopsAfterEnableAndPreservesHostFirewall(t *testing.T) {
	runner := &fakeRunner{
		ufwActive:    true,
		svcCrashLoop: true,
		journalOut:   "tsubasa-tun: UDP listen: listen udp :443: bind: address already in use",
		ufwAdded:     "ufw allow 443/tcp comment 'Caddy HTTPS'\nufw allow 443/udp comment 'Caddy HTTP3'\n",
	}
	a, tsBin := newTestApp(t, runner)

	_, err := a.Install(context.Background(), app.InstallOptions{
		NodeName:    "CrashLoop-Test",
		DeployMode:  config.DeployModeSystemd,
		PublicHost:  "203.0.113.10",
		UDPPort:     443,
		TCPPort:     443,
		HopRange:    "20000-50000",
		TunName:     "tsub0",
		TunCIDR:     "10.9.0.1/24",
		TunMTU:      1380,
		Obfs:        true,
		IdleTimeout: "2m",
		TsubasaBin:  tsBin,
	})
	require.Error(t, err)
	assert.Contains(t, err.Error(), "state=activating")
	assert.Contains(t, err.Error(), "address already in use")
	assert.False(t, runner.nftActive)
	_, statErr := os.Stat(a.Paths.ServerTOMLPath())
	assert.True(t, errors.Is(statErr, os.ErrNotExist))

	assert.Contains(t, runner.calls, "ufw --force delete allow 20000:50000/udp")
	for _, call := range runner.calls {
		assert.NotContains(t, call, "delete allow 443/tcp")
		assert.NotContains(t, call, "delete allow 443/udp")
	}
}

func TestInstallAndUninstallPreservePreexistingHostFirewallRules(t *testing.T) {
	runner := &fakeRunner{
		ufwActive: true,
		ufwAdded:  "ufw allow 443/tcp comment 'Caddy HTTPS'\nufw allow 443/udp comment 'Caddy HTTP3'\n",
	}
	a, tsBin := newTestApp(t, runner)

	res, err := a.Install(context.Background(), app.InstallOptions{
		NodeName:    "Coexist-Test",
		DeployMode:  config.DeployModeSystemd,
		PublicHost:  "203.0.113.10",
		UDPPort:     443,
		TCPPort:     443,
		HopRange:    "20000-50000",
		TunName:     "tsub0",
		TunCIDR:     "10.9.0.1/24",
		TunMTU:      1380,
		Obfs:        true,
		IdleTimeout: "2m",
		TsubasaBin:  tsBin,
	})
	require.NoError(t, err)
	assert.True(t, res.Config.FirewallRulesTracked)
	assert.NotContains(t, res.Config.ManagedFirewallRules, config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "443/tcp"})
	assert.NotContains(t, res.Config.ManagedFirewallRules, config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "443/udp"})

	require.NoError(t, a.Uninstall(context.Background(), true))
	assert.Contains(t, runner.calls, "ufw --force delete allow 20000:50000/udp")
	for _, call := range runner.calls {
		assert.NotContains(t, call, "delete allow 443/tcp")
		assert.NotContains(t, call, "delete allow 443/udp")
	}
}

func TestReinstallFailureRollsBackBeforeRestartingPriorService(t *testing.T) {
	runner := &fakeRunner{ufwActive: true}
	a, tsBin := newTestApp(t, runner)

	_, err := a.Install(context.Background(), app.InstallOptions{
		NodeName:    "Orig-Edge",
		DeployMode:  config.DeployModeSystemd,
		PublicHost:  "203.0.113.10",
		UDPPort:     8443,
		TCPPort:     8443,
		HopRange:    "20000-50000",
		TunName:     "tsub0",
		TunCIDR:     "10.9.0.1/24",
		TunMTU:      1380,
		Obfs:        true,
		IdleTimeout: "2m",
		TsubasaBin:  tsBin,
	})
	require.NoError(t, err)
	origServerTOML, err := os.ReadFile(a.Paths.ServerTOMLPath())
	require.NoError(t, err)

	// Reinstall fails after restarting the service: rollback must restore files/nftables
	// and restart the original service LAST without disabling tsubasax-node or removing nftables.
	runner.calls = nil
	runner.svcCrashLoop = true
	runner.svcActive = true
	// Make post-restart is-active fail while pre-install check saw active.
	failOnRestart := &reinstallCrashRunner{fakeRunner: runner}
	a.Runner = failOnRestart

	_, err = a.Install(context.Background(), app.InstallOptions{
		NodeName:    "Broken-Reinstall",
		DeployMode:  config.DeployModeSystemd,
		PublicHost:  "203.0.113.10",
		UDPPort:     9443,
		TCPPort:     9443,
		HopRange:    "20000-50000",
		TunName:     "tsub0",
		TunCIDR:     "10.9.0.1/24",
		TunMTU:      1380,
		Obfs:        true,
		IdleTimeout: "2m",
		TsubasaBin:  tsBin,
	})
	require.Error(t, err)

	restoredTOML, err := os.ReadFile(a.Paths.ServerTOMLPath())
	require.NoError(t, err)
	assert.Equal(t, string(origServerTOML), string(restoredTOML))
	assert.True(t, runner.nftActive, "existing nftables table must remain loaded after reinstall rollback")

	lastDaemonReload := -1
	lastRestart := -1
	for i, call := range runner.calls {
		assert.NotContains(t, call, "disable --now tsubasax-node.service")
		if call == "systemctl daemon-reload" {
			lastDaemonReload = i
		}
		if call == "systemctl restart tsubasax-node.service" {
			lastRestart = i
		}
	}
	assert.Greater(t, lastRestart, lastDaemonReload, "rollback must restart previous service after daemon-reload and file restoration")
}

type reinstallCrashRunner struct {
	*fakeRunner
	restarted bool
}

func (r *reinstallCrashRunner) Run(ctx context.Context, name string, args ...string) (system.CommandResult, error) {
	if name == "systemctl" && len(args) >= 2 && args[0] == "restart" && args[1] == system.UnitMainService {
		if !r.restarted {
			r.restarted = true
			r.svcActive = false
		} else {
			r.svcActive = true
		}
	}
	return r.fakeRunner.Run(ctx, name, args...)
}

func TestReinstallSkipFirewallPreservesTrackedOwnership(t *testing.T) {
	runner := &fakeRunner{ufwActive: true}
	a, tsBin := newTestApp(t, runner)

	first, err := a.Install(context.Background(), app.InstallOptions{
		NodeName:    "Keep-FW",
		DeployMode:  config.DeployModeSystemd,
		PublicHost:  "203.0.113.10",
		UDPPort:     8443,
		TCPPort:     8443,
		HopRange:    "20000-50000",
		TunName:     "tsub0",
		TunCIDR:     "10.9.0.1/24",
		TunMTU:      1380,
		Obfs:        true,
		IdleTimeout: "2m",
		TsubasaBin:  tsBin,
	})
	require.NoError(t, err)
	require.True(t, first.Config.FirewallRulesTracked)
	require.NotEmpty(t, first.Config.ManagedFirewallRules)

	second, err := a.Install(context.Background(), app.InstallOptions{
		NodeName:     "Keep-FW",
		DeployMode:   config.DeployModeSystemd,
		PublicHost:   "203.0.113.10",
		UDPPort:      8443,
		TCPPort:      8443,
		HopRange:     "20000-50000",
		TunName:      "tsub0",
		TunCIDR:      "10.9.0.1/24",
		TunMTU:       1380,
		Obfs:         true,
		IdleTimeout:  "2m",
		TsubasaBin:   tsBin,
		SkipFirewall: true,
	})
	require.NoError(t, err)
	assert.Equal(t, first.Config.FirewallBackend, second.Config.FirewallBackend)
	assert.True(t, second.Config.FirewallRulesTracked)
	assert.Equal(t, first.Config.ManagedFirewallRules, second.Config.ManagedFirewallRules)
}

func TestUpgradeVerifiesChecksumsAndRollsBackOnUnhealthyService(t *testing.T) {
	runner := &fakeRunner{}
	a, tsBin := newTestApp(t, runner)

	_, err := a.Install(context.Background(), app.InstallOptions{
		PublicHost:  "203.0.113.10",
		UDPPort:     443,
		TCPPort:     443,
		HopRange:    "20000-50000",
		TunName:     "tsub0",
		TunCIDR:     "10.9.0.1/24",
		TunMTU:      1380,
		Obfs:        true,
		FEC:         true,
		HARQ:        true,
		Streams:     true,
		IdleTimeout: "2m",
		TsubasaBin:  tsBin,
	})
	require.NoError(t, err)

	nodeV2 := []byte("node-v2-binary")
	tsV2 := []byte("tsubasa-v2-binary")
	bundleBytes := buildTestBundleTarGz(t, map[string][]byte{
		"tsubasax-node":            nodeV2,
		"tsubasa-tun":              tsV2,
		"LICENSE":                  []byte("PolyForm-Noncommercial-1.0.0"),
		"NOTICE":                   []byte("Required Notice: Copyright 2026 AFK-in-RL"),
		"THIRD-PARTY-LICENSES.txt": []byte("Go stdlib"),
	})
	bundleSum := sha256.Sum256(bundleBytes)
	bundleName := "tsubasax-node-tsubasa-noncommercial-v0.2.0-linux-amd64.tar.gz"

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/SHA256SUMS":
			fmt.Fprintf(w, "%s  %s\n", hex.EncodeToString(bundleSum[:]), bundleName)
		case "/" + bundleName:
			_, _ = w.Write(bundleBytes)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()
	a.HTTPClient = srv.Client()

	// Inject service restart failure -> binaries must roll back to v1!
	runner.failOnMatch = "systemctl restart tsubasax-node.service"
	_, err = a.Upgrade(context.Background(), app.UpgradeOptions{
		Version:        "v0.2.0",
		ReleaseBaseURL: srv.URL,
		Arch:           "amd64",
	})
	require.Error(t, err)
	gotNode, _ := os.ReadFile(a.NodeBin)
	gotTS, _ := os.ReadFile(tsBin)
	assert.Equal(t, []byte("node-v1"), gotNode)
	assert.Equal(t, []byte("tsubasa-v1"), gotTS)

	// Clear injected failure -> upgrade succeeds, installs license notices, and cleans up .bak.
	runner.failOnMatch = ""
	upRes, err := a.Upgrade(context.Background(), app.UpgradeOptions{
		Version:        "v0.2.0",
		ReleaseBaseURL: srv.URL,
		Arch:           "amd64",
	})
	require.NoError(t, err)
	assert.Equal(t, "v0.2.0", upRes.Version)
	gotNode, _ = os.ReadFile(a.NodeBin)
	gotTS, _ = os.ReadFile(tsBin)
	assert.Equal(t, nodeV2, gotNode)
	assert.Equal(t, tsV2, gotTS)
	_, bakErr := os.Stat(a.NodeBin + ".bak")
	assert.True(t, errors.Is(bakErr, os.ErrNotExist))
	_, licErr := os.Stat(filepath.Join(a.LicenseDir, "NOTICE"))
	require.NoError(t, licErr)
}

func TestCertRenewTLSALPN01RestoresServiceOnCancelledContext(t *testing.T) {
	runner := &fakeRunner{}
	a, tsBin := newTestApp(t, runner)

	cfg := config.DefaultNodeConfig()
	cfg.PublicHost = "edge.example.com"
	cfg.Domain = "edge.example.com"
	cfg.TLSMode = config.TLSModeACME
	cfg.ACMEChallenge = config.ACMEChallengeTLSALPN01
	cfg.ACMEDirectory = "http://127.0.0.1:1/unreachable"
	cfg.TsubasaBin = tsBin
	cfg.CreatedAt = time.Now().UTC()
	cfg.UpdatedAt = cfg.CreatedAt
	require.NoError(t, config.Save(a.Paths.NodeJSONPath(), cfg))
	a.ACMETLSAddr = "127.0.0.1:0"

	ctx, cancel := context.WithCancel(context.Background())
	// Trigger cancellation during ObtainACMECert; defer must still call systemctl start.
	cancel()
	_, err := a.CertRenew(ctx, true)
	require.Error(t, err)

	runner.mu.Lock()
	calls := append([]string(nil), runner.calls...)
	runner.mu.Unlock()
	// Because ctx was already cancelled before SystemctlStop, test active stop then failed ACME:
	_ = calls

	// Now run with live ctx where stop succeeds and unreachable ACME fails -> start MUST be called.
	runner.mu.Lock()
	runner.calls = nil
	runner.mu.Unlock()
	_, err = a.CertRenew(context.Background(), true)
	require.Error(t, err)
	runner.mu.Lock()
	calls = append([]string(nil), runner.calls...)
	runner.mu.Unlock()
	assert.Contains(t, calls, "systemctl stop tsubasax-node-fallback.service")
	assert.Contains(t, calls, "systemctl start tsubasax-node-fallback.service")
	assert.NotContains(t, calls, "systemctl stop tsubasax-node.service")
}

func TestBBRAndHotReload(t *testing.T) {
	runner := &fakeRunner{}
	a, tsBin := newTestApp(t, runner)

	var bbrLoaded atomic.Bool
	var modprobeCalls atomic.Int32
	a.BBRAvailable = bbrLoaded.Load
	a.TryLoadBBR = func(_ context.Context) bool {
		modprobeCalls.Add(1)
		bbrLoaded.Store(true)
		return true
	}

	// Dry-run must not trigger host modprobe side effects.
	_, err := a.Install(context.Background(), app.InstallOptions{
		NodeName:   "DryRun-NoModprobe",
		DeployMode: config.DeployModeSystemd,
		PublicHost: "203.0.113.10",
		UDPPort:    8443,
		TCPPort:    8443,
		TsubasaBin: tsBin,
		DryRun:     true,
	})
	require.NoError(t, err)
	assert.Equal(t, int32(0), modprobeCalls.Load())

	res, err := a.Install(context.Background(), app.InstallOptions{
		NodeName:    "BBR-Live-Test",
		DeployMode:  config.DeployModeSystemd,
		PublicHost:  "203.0.113.10",
		UDPPort:     8443,
		TCPPort:     8443,
		HopRange:    "20000-50000",
		TunName:     "tsub0",
		TunCIDR:     "10.9.0.1/24",
		TunMTU:      1380,
		Obfs:        true,
		ObfsPrefix:  "tls",
		FEC:         true,
		HARQ:        true,
		Streams:     true,
		IdleTimeout: "2m",
		TsubasaBin:  tsBin,
	})
	require.NoError(t, err)
	assert.Equal(t, int32(1), modprobeCalls.Load())
	assert.Equal(t, "16M", res.Config.ConnWindow)
	assert.Equal(t, config.DefaultControlSocket, res.Config.ControlSocket)
	modBytes, modErr := os.ReadFile(a.ModulesLoadPath)
	require.NoError(t, modErr)
	assert.Contains(t, string(modBytes), "tcp_bbr\n")

	runner.mu.Lock()
	calls := append([]string(nil), runner.calls...)
	runner.mu.Unlock()
	assert.Contains(t, calls, "tc qdisc replace dev eth0 root fq")

	// Start a mock Unix control socket and verify PeersAdd hot-reloads without restarting systemd.
	sockPath := filepath.Join(t.TempDir(), "c.sock")
	ln, err := net.Listen("unix", sockPath)
	require.NoError(t, err)
	var reloadHits atomic.Int32
	var reloadStatus atomic.Int32
	reloadStatus.Store(http.StatusOK)
	srv := &http.Server{
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method == http.MethodPost && r.URL.Path == "/v1/reload" {
				reloadHits.Add(1)
				w.WriteHeader(int(reloadStatus.Load()))
				return
			}
			w.WriteHeader(http.StatusNotFound)
		}),
	}
	go func() { _ = srv.Serve(ln) }()
	defer func() { _ = srv.Close() }()

	cfg, err := config.Load(a.Paths.NodeJSONPath())
	require.NoError(t, err)
	cfg.ControlSocket = sockPath
	require.NoError(t, config.Save(a.Paths.NodeJSONPath(), cfg))

	runner.mu.Lock()
	runner.calls = nil
	runner.mu.Unlock()

	_, _, err = a.PeersAdd(context.Background(), peers.AddOptions{Name: "hot-peer"}, false)
	require.NoError(t, err)
	assert.Equal(t, int32(1), reloadHits.Load())
	runner.mu.Lock()
	afterHotCalls := append([]string(nil), runner.calls...)
	runner.mu.Unlock()
	assert.NotContains(t, afterHotCalls, "systemctl restart tsubasax-node.service")
	assert.Contains(t, afterHotCalls, "systemctl reload tsubasax-node-fallback.service")

	// When the control endpoint returns an error, PeersRevoke falls back to systemctl restart.
	reloadStatus.Store(http.StatusInternalServerError)
	require.NoError(t, a.PeersRevoke(context.Background(), "hot-peer", "test", false))
	assert.Equal(t, int32(2), reloadHits.Load())
	runner.mu.Lock()
	afterFallbackCalls := append([]string(nil), runner.calls...)
	runner.mu.Unlock()
	assert.Contains(t, afterFallbackCalls, "systemctl restart tsubasax-node.service")

	// Cancelled caller context must return context.Canceled without falling back to systemctl restart.
	runner.mu.Lock()
	runner.calls = nil
	runner.mu.Unlock()
	cancelledCtx, cancel := context.WithCancel(context.Background())
	cancel()
	err = a.PeersRestore(cancelledCtx, "hot-peer", false)
	require.ErrorIs(t, err, context.Canceled)
	runner.mu.Lock()
	afterCancelCalls := append([]string(nil), runner.calls...)
	runner.mu.Unlock()
	assert.NotContains(t, afterCancelCalls, "systemctl restart tsubasax-node.service")

	// Uninstall cleans up modules-load.d file alongside sysctl.
	require.NoError(t, a.Uninstall(context.Background(), true))
	_, statErr := os.Stat(a.ModulesLoadPath)
	assert.True(t, errors.Is(statErr, os.ErrNotExist))
}

func TestInstallMultiPortRangeProbeAndReload(t *testing.T) {
	t.Setenv("TMPDIR", "/tmp")
	runner := &fakeRunner{ufwActive: true}
	a, tsBin := newTestApp(t, runner)
	a.TotalRAMBytes = func() uint64 { return 4 * 1024 * 1024 * 1024 }

	var checkedUDPPorts []uint16
	a.CheckPortAvailable = func(_ context.Context, proto string, port uint16, _ int) error {
		if proto == "udp" {
			checkedUDPPorts = append(checkedUDPPorts, port)
		}
		return nil
	}

	res, err := a.Install(context.Background(), app.InstallOptions{
		NodeName:    "MultiPort-Edge",
		DeployMode:  config.DeployModeSystemd,
		PublicHost:  "203.0.113.10",
		UDPPort:     15300,
		UDPPortEnd:  15303,
		TCPPort:     443,
		TunName:     "tsub0",
		TunCIDR:     "10.9.0.1/24",
		TunMTU:      1380,
		Obfs:        true,
		ObfsPrefix:  "tls",
		FEC:         true,
		HARQ:        true,
		Streams:     true,
		IdleTimeout: "2m",
		TsubasaBin:  tsBin,
	})
	require.NoError(t, err)
	assert.Equal(t, []uint16{15300, 15301, 15302, 15303}, checkedUDPPorts)
	assert.False(t, res.Config.HopRange.Enabled())
	assert.Equal(t, 100, res.Config.GoGC)
	assert.Equal(t, "64M", res.Config.ConnWindow)
	assert.Equal(t, "2048MiB", res.Config.GoMemLimit)

	// Single-pass Probe returns both Status and Doctor diagnostics.
	probe := a.Probe(context.Background())
	require.NotNil(t, probe.Status)
	assert.Equal(t, uint16(15300), probe.Status.UDPPort)
	assert.Equal(t, uint16(15303), probe.Status.UDPPortEnd)
	assert.Equal(t, 1, probe.Status.PeerCount)
	assert.True(t, probe.Doctor.Healthy, "checks: %+v", probe.Doctor.Checks)

	// App.Reload prefers control socket and reports control_socket method.
	sockPath := tempUnixSocketPath(t, "c.sock")
	ln, err := net.Listen("unix", sockPath)
	require.NoError(t, err)
	var hits atomic.Int32
	srv := &http.Server{
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method == http.MethodPost && r.URL.Path == "/v1/reload" {
				hits.Add(1)
				w.WriteHeader(http.StatusOK)
				return
			}
			w.WriteHeader(http.StatusNotFound)
		}),
	}
	go func() { _ = srv.Serve(ln) }()
	defer func() { _ = srv.Close() }()

	cfg, err := config.Load(a.Paths.NodeJSONPath())
	require.NoError(t, err)
	cfg.ControlSocket = sockPath
	require.NoError(t, config.Save(a.Paths.NodeJSONPath(), cfg))

	reloadRes, err := a.Reload(context.Background())
	require.NoError(t, err)
	assert.Equal(t, "control_socket", reloadRes.Method)
	assert.Equal(t, int32(1), hits.Load())
}

func TestReinstallDisablingFallbackRestoresUnitAndServiceOnRollback(t *testing.T) {
	runner := &fakeRunner{ufwActive: true}
	a, tsBin := newTestApp(t, runner)

	_, err := a.Install(context.Background(), app.InstallOptions{
		NodeName:    "FB-Enabled",
		DeployMode:  config.DeployModeSystemd,
		PublicHost:  "203.0.113.10",
		UDPPort:     8443,
		TCPPort:     8443,
		TunName:     "tsub0",
		TunCIDR:     "10.9.0.1/24",
		TunMTU:      1380,
		Obfs:        true,
		IdleTimeout: "2m",
		TsubasaBin:  tsBin,
	})
	require.NoError(t, err)

	fbUnitPath := system.UnitPath(a.SystemdDir, system.UnitFallbackService)
	origFBUnit, err := os.ReadFile(fbUnitPath)
	require.NoError(t, err)
	require.NotEmpty(t, origFBUnit)

	runner.mu.Lock()
	runner.calls = nil
	runner.svcActive = true
	runner.failOnMatch = "restart tsubasax-node.service"
	runner.mu.Unlock()

	_, err = a.Install(context.Background(), app.InstallOptions{
		NodeName:    "FB-Disabled-Fail",
		DeployMode:  config.DeployModeSystemd,
		PublicHost:  "203.0.113.10",
		UDPPort:     8443,
		TCPPort:     0,
		TunName:     "tsub0",
		TunCIDR:     "10.9.0.1/24",
		TunMTU:      1380,
		Obfs:        true,
		IdleTimeout: "2m",
		TsubasaBin:  tsBin,
	})
	require.Error(t, err)

	restoredFBUnit, err := os.ReadFile(fbUnitPath)
	require.NoError(t, err)
	assert.Equal(t, string(origFBUnit), string(restoredFBUnit))

	runner.mu.Lock()
	calls := append([]string(nil), runner.calls...)
	runner.mu.Unlock()

	lastDaemonReload := -1
	lastEnableFB := -1
	lastRestartFB := -1
	for i, call := range calls {
		switch call {
		case "systemctl daemon-reload":
			lastDaemonReload = i
		case "systemctl enable --now " + system.UnitFallbackService:
			lastEnableFB = i
		case "systemctl restart " + system.UnitFallbackService:
			lastRestartFB = i
		}
	}
	assert.Greater(t, lastEnableFB, lastDaemonReload, "rollback must re-enable fallback unit after daemon-reload")
	assert.Greater(t, lastRestartFB, lastDaemonReload, "rollback must restart previous fallback service after daemon-reload")
}

type failFirstFallbackStartRunner struct {
	*fakeRunner
	startAttempts atomic.Int32
	secondCtxErr  atomic.Value
}

func (r *failFirstFallbackStartRunner) Run(ctx context.Context, name string, args ...string) (system.CommandResult, error) {
	if name == "systemctl" && len(args) >= 2 && args[0] == "start" && args[1] == system.UnitFallbackService {
		attempt := r.startAttempts.Add(1)
		if attempt == 1 {
			return system.CommandResult{ExitCode: 1}, errors.New("transient start failure")
		}
		if err := ctx.Err(); err != nil {
			r.secondCtxErr.Store(err.Error())
		}
	}
	return r.fakeRunner.Run(ctx, name, args...)
}

func startMockTLSALPN01ACME(t *testing.T, domain, verifyAddr string) *httptest.Server {
	t.Helper()
	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	require.NoError(t, err)
	caTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "Mock ACME CA"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(24 * time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageDigitalSignature,
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	caDER, err := x509.CreateCertificate(rand.Reader, caTmpl, caTmpl, &caKey.PublicKey, caKey)
	require.NoError(t, err)
	caCert, err := x509.ParseCertificate(caDER)
	require.NoError(t, err)

	const token = "mock-renew-token"
	var (
		mu         sync.Mutex
		authzValid bool
		certPEM    []byte
		srv        *httptest.Server
	)
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Replay-Nonce", "nonce-1")
		switch r.URL.Path {
		case "/dir":
			_ = json.NewEncoder(w).Encode(map[string]string{
				"newNonce":   srv.URL + "/nonce",
				"newAccount": srv.URL + "/acct",
				"newOrder":   srv.URL + "/order",
			})
		case "/nonce":
			w.WriteHeader(http.StatusOK)
		case "/acct":
			w.Header().Set("Location", srv.URL+"/acct/1")
			w.WriteHeader(http.StatusCreated)
			_ = json.NewEncoder(w).Encode(map[string]string{"status": "valid"})
		case "/order":
			w.Header().Set("Location", srv.URL+"/order/1")
			w.WriteHeader(http.StatusCreated)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"status":         "pending",
				"authorizations": []string{srv.URL + "/authz/1"},
				"finalize":       srv.URL + "/finalize/1",
			})
		case "/authz/1":
			mu.Lock()
			valid := authzValid
			mu.Unlock()
			if valid {
				_ = json.NewEncoder(w).Encode(map[string]any{
					"status":     "valid",
					"identifier": map[string]string{"type": "dns", "value": domain},
				})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"status":     "pending",
				"identifier": map[string]string{"type": "dns", "value": domain},
				"challenges": []map[string]any{
					{
						"type":   "tls-alpn-01",
						"url":    srv.URL + "/chal/1",
						"token":  token,
						"status": "pending",
					},
				},
			})
		case "/chal/1":
			conn, derr := tls.Dial("tcp", verifyAddr, &tls.Config{
				ServerName:         domain,
				InsecureSkipVerify: true,
				NextProtos:         []string{acme.ALPNProto},
			})
			if derr != nil {
				http.Error(w, derr.Error(), http.StatusBadRequest)
				return
			}
			_ = conn.Close()
			mu.Lock()
			authzValid = true
			mu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{
				"type":   "tls-alpn-01",
				"url":    srv.URL + "/chal/1",
				"token":  token,
				"status": "valid",
			})
		case "/order/1":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"status":      "ready",
				"finalize":    srv.URL + "/finalize/1",
				"certificate": srv.URL + "/cert/1",
			})
		case "/finalize/1":
			var jws struct {
				Payload string `json:"payload"`
			}
			_ = json.NewDecoder(r.Body).Decode(&jws)
			rawPayload, _ := base64.RawURLEncoding.DecodeString(jws.Payload)
			var req struct {
				CSR string `json:"csr"`
			}
			_ = json.Unmarshal(rawPayload, &req)
			csrDER, _ := base64.RawURLEncoding.DecodeString(req.CSR)
			csr, _ := x509.ParseCertificateRequest(csrDER)

			leafTmpl := &x509.Certificate{
				SerialNumber: big.NewInt(2),
				Subject:      csr.Subject,
				DNSNames:     csr.DNSNames,
				NotBefore:    time.Now().Add(-time.Minute),
				NotAfter:     time.Now().Add(90 * 24 * time.Hour),
				KeyUsage:     x509.KeyUsageDigitalSignature,
				ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
			}
			leafDER, _ := x509.CreateCertificate(rand.Reader, leafTmpl, caCert, csr.PublicKey, caKey)
			mu.Lock()
			certPEM = append(
				pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: leafDER}),
				pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER})...,
			)
			mu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{
				"status":      "valid",
				"certificate": srv.URL + "/cert/1",
			})
		case "/cert/1":
			mu.Lock()
			out := certPEM
			mu.Unlock()
			w.Header().Set("Content-Type", "application/pem-certificate-chain")
			_, _ = w.Write(out)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(srv.Close)
	return srv
}

func TestCertRenewTLSALPN01RetriesFallbackStartInDeferOnStartFailure(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(t, err)
	alpnAddr := ln.Addr().String()
	require.NoError(t, ln.Close())

	acmeSrv := startMockTLSALPN01ACME(t, "edge.test.example", alpnAddr)

	baseRunner := &fakeRunner{}
	runner := &failFirstFallbackStartRunner{fakeRunner: baseRunner}
	a, tsBin := newTestApp(t, baseRunner)
	a.Runner = runner
	a.HTTPClient = acmeSrv.Client()
	a.ACMETLSAddr = alpnAddr

	cfg := config.DefaultNodeConfig()
	cfg.DeployMode = config.DeployModeSystemd
	cfg.PublicHost = "edge.test.example"
	cfg.Domain = "edge.test.example"
	cfg.TLSMode = config.TLSModeACME
	cfg.ACMEChallenge = config.ACMEChallengeTLSALPN01
	cfg.ACMEDirectory = acmeSrv.URL + "/dir"
	cfg.TCPPort = 443
	cfg.TsubasaBin = tsBin
	cfg.CreatedAt = time.Now().UTC()
	cfg.UpdatedAt = cfg.CreatedAt
	require.NoError(t, config.Save(a.Paths.NodeJSONPath(), cfg))

	_, err = a.CertRenew(context.Background(), true)
	require.Error(t, err)
	assert.Contains(t, err.Error(), "start "+system.UnitFallbackService+" after renewal")
	assert.Equal(t, int32(2), runner.startAttempts.Load(), "defer must retry starting fallback service when initial start fails")
	assert.Nil(t, runner.secondCtxErr.Load())
}

func TestInstallAndDoctorV312Orchestration(t *testing.T) {
	// Start a local TCP listener to act as a reachable look_site.
	lookLn, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(t, err)
	defer func() { _ = lookLn.Close() }()
	go func() {
		for {
			c, aerr := lookLn.Accept()
			if aerr != nil {
				return
			}
			_ = c.Close()
		}
	}()

	runner := &fakeRunner{ufwActive: true}
	a, tsBin := newTestApp(t, runner)
	a.CheckFakeTCPCap = func(_ int) (bool, bool, error) { return true, true, nil }

	res, err := a.Install(context.Background(), app.InstallOptions{
		NodeName:        "JP-Auto",
		DeployMode:      config.DeployModeSystemd,
		PublicHost:      "203.0.113.50",
		UDPPort:         443,
		TCPPort:         0,
		Obfs:            false,
		Transport:       config.WireTransportAuto,
		Look:            config.LookQUIC,
		LookSite:        lookLn.Addr().String(),
		SNI:             "www.example.com",
		CarryListen:     ":16000-16002",
		CarryPassword:   "carry-chain-secret",
		ClientToClient:  true,
		NoTailRepair:    true,
		Also:            []string{"2001:db8::1"},
		FEC:             true,
		HARQ:            true,
		Streams:         true,
		TsubasaBin:      tsBin,
		InitialPassword: "user-initial-secret",
	})
	require.NoError(t, err)
	assert.Equal(t, "faketcp-auto", res.ShareLink.Transport)
	assert.Contains(t, res.ShareLink.URI, "look=quic")
	assert.Contains(t, res.ShareLink.URI, "hello=browser")
	assert.Contains(t, res.ShareLink.URI, "also=2001%3Adb8%3A%3A1")

	serverTOML, err := os.ReadFile(a.Paths.ServerTOMLPath())
	require.NoError(t, err)
	assert.Contains(t, string(serverTOML), `firewall = false`)
	assert.Contains(t, string(serverTOML), `transport = "auto"`)
	assert.Contains(t, string(serverTOML), `look = "quic"`)
	assert.Contains(t, string(serverTOML), `carry-listen = ":16000-16002"`)
	assert.Contains(t, string(serverTOML), `carry-password = "carry-chain-secret"`)
	assert.Contains(t, string(serverTOML), `client-to-client = true`)
	assert.Contains(t, string(serverTOML), `tail-repair = false`)

	unitBytes, err := os.ReadFile(system.UnitPath(a.SystemdDir, system.UnitMainService))
	require.NoError(t, err)
	assert.Contains(t, string(unitBytes), "CAP_NET_RAW")

	// UFW opened both 443/udp and 443/tcp plus 16000:16002/udp.
	joinedCalls := strings.Join(runner.calls, "\n")
	assert.Contains(t, joinedCalls, "ufw allow 443/udp comment tsubasax-node")
	assert.Contains(t, joinedCalls, "ufw allow 443/tcp comment tsubasax-node")
	assert.Contains(t, joinedCalls, "ufw allow 16000:16002/udp comment tsubasax-node")

	// Doctor checks look_site, carry_listen, and faketcp.
	// Note fakeRunner returns empty stdout for `ss`, so carry_listen fails unless ss is absent or reports a listener.
	doc := a.Doctor(context.Background())
	checks := make(map[string]app.DoctorCheck, len(doc.Checks))
	for _, c := range doc.Checks {
		checks[c.Name] = c
	}
	assert.True(t, checks["look_site"].OK, "look_site should be reachable: %+v", checks["look_site"])
	assert.True(t, checks["faketcp"].OK, "faketcp should be ready: %+v", checks["faketcp"])
	assert.False(t, checks["carry_listen"].OK, "carry_listen should fail when ss shows no listener")

	// Missing CAP_NET_RAW causes faketcp check to fail.
	a.CheckFakeTCPCap = func(_ int) (bool, bool, error) { return false, true, nil }
	docNoCap := a.Doctor(context.Background())
	for _, c := range docNoCap.Checks {
		if c.Name == "faketcp" {
			assert.False(t, c.OK)
			assert.Contains(t, c.Detail, "CAP_NET_RAW")
		}
	}

	// Unreachable look_site fails doctor.
	a.CheckFakeTCPCap = func(_ int) (bool, bool, error) { return true, true, nil }
	a.CheckLookSite = func(_ context.Context, _ string) error { return errors.New("connection refused") }
	docBadLook := a.Doctor(context.Background())
	for _, c := range docBadLook.Checks {
		if c.Name == "look_site" {
			assert.False(t, c.OK)
			assert.Contains(t, c.Detail, "unreachable")
		}
	}

	// Reinstall with PreserveExistingPeers must keep existing peers untouched and reject carry_password collision.
	_, err = a.Install(context.Background(), app.InstallOptions{
		NodeName:              "JP-Auto",
		DeployMode:            config.DeployModeSystemd,
		PublicHost:            "203.0.113.50",
		UDPPort:               443,
		TCPPort:               0,
		Obfs:                  false,
		Transport:             config.WireTransportAuto,
		Look:                  config.LookQUIC,
		LookSite:              lookLn.Addr().String(),
		SNI:                   "www.example.com",
		CarryListen:           ":16000-16002",
		CarryPassword:         "user-initial-secret",
		TsubasaBin:            tsBin,
		PreserveExistingPeers: true,
	})
	require.Error(t, err)
	assert.Contains(t, err.Error(), "carry_password must not match peer")

	// Switching from auto+carry_listen back to udp without carry_listen closes obsolete managed firewall rules.
	runner.ufwAdded = "ufw allow 443/udp comment 'tsubasax-node'\nufw allow 443/tcp comment 'tsubasax-node'\nufw allow 16000:16002/udp comment 'tsubasax-node'\nufw route allow in on tsub0 comment 'tsubasax-node'\nufw route allow out on tsub0 comment 'tsubasax-node'\n"
	runner.calls = nil
	_, err = a.Install(context.Background(), app.InstallOptions{
		NodeName:              "JP-UDP",
		DeployMode:            config.DeployModeSystemd,
		PublicHost:            "203.0.113.50",
		UDPPort:               443,
		TCPPort:               0,
		Obfs:                  true,
		ObfsPrefix:            "tls",
		Transport:             config.WireTransportUDP,
		FEC:                   true,
		HARQ:                  true,
		Streams:               true,
		TsubasaBin:            tsBin,
		PreserveExistingPeers: true,
	})
	require.NoError(t, err)
	reinstallCalls := strings.Join(runner.calls, "\n")
	assert.Contains(t, reinstallCalls, "ufw --force delete allow 443/tcp")
	assert.Contains(t, reinstallCalls, "ufw --force delete allow 16000:16002/udp")
}

func TestUsersUsageAndProbeReadLocalControlSocket(t *testing.T) {
	runner := &fakeRunner{svcActive: true, nftActive: true}
	a, tsBin := newTestApp(t, runner)

	sockPath := filepath.Join(t.TempDir(), "control.sock")
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Skipf("unix domain sockets unsupported in this environment: %v", err)
	}
	defer func() { _ = ln.Close() }()

	since := time.Date(2026, 12, 26, 4, 0, 0, 0, time.UTC)
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/users", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode([]map[string]any{
			{
				"name":              "alice",
				"sessions":          2,
				"flows":             5,
				"bytes_from_client": 123456,
				"bytes_to_client":   654321,
				"since":             since.Format(time.RFC3339),
			},
		})
	})
	srv := &http.Server{Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	go func() { _ = srv.Serve(ln) }()
	defer func() { _ = srv.Close() }()

	cfg := config.DefaultNodeConfig()
	cfg.DeployMode = config.DeployModeSystemd
	cfg.PublicHost = "203.0.113.10"
	cfg.TCPPort = 0
	cfg.TLSMode = config.TLSModeNone
	cfg.ControlSocket = sockPath
	cfg.TsubasaBin = tsBin
	cfg.CreatedAt = since
	cfg.UpdatedAt = since
	require.NoError(t, config.Save(a.Paths.NodeJSONPath(), cfg))

	usage, err := a.UsersUsage(context.Background())
	require.NoError(t, err)
	require.Len(t, usage, 1)
	assert.Equal(t, "alice", usage[0].Name)
	assert.Equal(t, 2, usage[0].Sessions)
	assert.Equal(t, 5, usage[0].Flows)
	assert.Equal(t, uint64(123456), usage[0].BytesFromClient)
	assert.Equal(t, uint64(654321), usage[0].BytesToClient)
	assert.True(t, usage[0].Since.Equal(since))

	probe := a.Probe(context.Background())
	require.Len(t, probe.UserUsage, 1)
	assert.Equal(t, uint64(654321), probe.UserUsage[0].BytesToClient)

	// Missing control socket returns an error on UsersUsage without failing Probe.
	cfg.ControlSocket = filepath.Join(t.TempDir(), "missing.sock")
	require.NoError(t, config.Save(a.Paths.NodeJSONPath(), cfg))
	_, err = a.UsersUsage(context.Background())
	require.Error(t, err)
}

func TestLookSiteSharedCDNGuardInstallDoctorAndUpgrade(t *testing.T) {
	runner := &fakeRunner{svcActive: true, nftActive: true}
	a, tsBin := newTestApp(t, runner)
	a.CheckLookSite = func(_ context.Context, _ string) error { return nil }
	a.CheckFakeTCPCap = func(_ int) (bool, bool, error) { return true, true, nil }

	baseOpts := func(transport, lookSite string) app.InstallOptions {
		look := config.LookTLS
		if transport != config.WireTransportFakeTCP {
			look = config.LookQUIC
		}
		return app.InstallOptions{
			NodeName:   "SG-Edge",
			DeployMode: config.DeployModeSystemd,
			PublicHost: "203.0.113.20",
			UDPPort:    443,
			TCPPort:    0,
			Obfs:       false,
			Transport:  transport,
			Look:       look,
			LookSite:   lookSite,
			TsubasaBin: tsBin,
			DryRun:     true,
		}
	}

	// Cloudflare IPv4 under faketcp is rejected by default (including dry-run).
	a.ResolveLookSiteIPs = func(_ context.Context, _ string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("104.16.132.229")}, nil
	}
	_, err := a.Install(context.Background(), baseOpts(config.WireTransportFakeTCP, "cf.example.com:443"))
	require.Error(t, err)
	assert.Contains(t, err.Error(), "Cloudflare")
	assert.Contains(t, err.Error(), "ProxyIP")
	assert.Contains(t, err.Error(), "--allow-shared-cdn-look-site")

	// Cloudflare IPv6 under auto transport is also rejected by default.
	a.ResolveLookSiteIPs = func(_ context.Context, _ string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("2606:4700::6815:1")}, nil
	}
	_, err = a.Install(context.Background(), baseOpts(config.WireTransportAuto, "cf6.example.com:443"))
	require.Error(t, err)
	assert.Contains(t, err.Error(), "Cloudflare")

	// UDP mode with --look-site also relays unauthenticated QUIC probes without SNI verification,
	// so Cloudflare look-site is rejected by default too.
	a.ResolveLookSiteIPs = func(_ context.Context, _ string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("104.16.132.229")}, nil
	}
	_, err = a.Install(context.Background(), baseOpts(config.WireTransportUDP, "cf.example.com:443"))
	require.Error(t, err)
	assert.Contains(t, err.Error(), "Cloudflare")

	// DNS resolution failure or empty result fails closed at install time unless explicitly overridden.
	a.ResolveLookSiteIPs = func(_ context.Context, _ string) ([]netip.Addr, error) {
		return nil, errors.New("dns lookup failed")
	}
	_, err = a.Install(context.Background(), baseOpts(config.WireTransportFakeTCP, "broken.example.com:443"))
	require.Error(t, err)
	assert.Contains(t, err.Error(), "--allow-shared-cdn-look-site")

	a.ResolveLookSiteIPs = func(_ context.Context, _ string) ([]netip.Addr, error) {
		return nil, nil
	}
	_, err = a.Install(context.Background(), baseOpts(config.WireTransportFakeTCP, "empty.example.com:443"))
	require.Error(t, err)
	assert.Contains(t, err.Error(), "no IP addresses resolved")

	// Non-CDN origin under faketcp succeeds.
	a.ResolveLookSiteIPs = func(_ context.Context, _ string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("198.51.100.42")}, nil
	}
	_, err = a.Install(context.Background(), baseOpts(config.WireTransportFakeTCP, "origin.example.com:443"))
	require.NoError(t, err)

	// Explicit override persists AllowSharedCDNLookSite in node.json; Doctor reports a warning
	// while keeping look_site_cdn OK so control-plane peers.toml sync does not roll back.
	a.ResolveLookSiteIPs = func(_ context.Context, _ string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("104.16.132.229")}, nil
	}
	overrideOpts := baseOpts(config.WireTransportFakeTCP, "cf.example.com:443")
	overrideOpts.DryRun = false
	overrideOpts.AllowSharedCDNLookSite = true
	res, err := a.Install(context.Background(), overrideOpts)
	require.NoError(t, err)
	assert.True(t, res.Config.AllowSharedCDNLookSite)

	docAck := a.Doctor(context.Background())
	ackChecks := make(map[string]app.DoctorCheck, len(docAck.Checks))
	for _, c := range docAck.Checks {
		ackChecks[c.Name] = c
	}
	assert.True(t, ackChecks["look_site"].OK)
	assert.True(t, ackChecks["look_site_cdn"].OK)
	assert.Contains(t, ackChecks["look_site_cdn"].Detail, "explicitly allowed")
	assert.Contains(t, ackChecks["look_site_cdn"].Detail, "Cloudflare")

	// Legacy/unacknowledged shared-CDN config (AllowSharedCDNLookSite == false) fails Doctor.
	persisted, err := config.Load(a.Paths.NodeJSONPath())
	require.NoError(t, err)
	persisted.AllowSharedCDNLookSite = false
	require.NoError(t, config.Save(a.Paths.NodeJSONPath(), persisted))

	docUnack := a.Doctor(context.Background())
	unackChecks := make(map[string]app.DoctorCheck, len(docUnack.Checks))
	for _, c := range docUnack.Checks {
		unackChecks[c.Name] = c
	}
	assert.False(t, unackChecks["look_site_cdn"].OK)
	assert.Contains(t, unackChecks["look_site_cdn"].Detail, "Cloudflare")
	assert.Contains(t, unackChecks["look_site_cdn"].Detail, "ProxyIP")

	// Transient DNS resolution failure during runtime Doctor degrades to a warning instead of unhealthy.
	a.ResolveLookSiteIPs = func(_ context.Context, _ string) ([]netip.Addr, error) {
		return nil, errors.New("temporary dns timeout")
	}
	docDNS := a.Doctor(context.Background())
	dnsChecks := make(map[string]app.DoctorCheck, len(docDNS.Checks))
	for _, c := range docDNS.Checks {
		dnsChecks[c.Name] = c
	}
	assert.True(t, dnsChecks["look_site_cdn"].OK)
	assert.Contains(t, dnsChecks["look_site_cdn"].Detail, "warning")

	// Non-CDN origin passes Doctor cleanly.
	a.ResolveLookSiteIPs = func(_ context.Context, _ string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("198.51.100.42")}, nil
	}
	docSafe := a.Doctor(context.Background())
	safeChecks := make(map[string]app.DoctorCheck, len(docSafe.Checks))
	for _, c := range docSafe.Checks {
		safeChecks[c.Name] = c
	}
	assert.True(t, safeChecks["look_site_cdn"].OK)

	// Upgrade refreshes stale nftables.nft so existing FakeTCP nodes receive SYN rate-limiting.
	require.NoError(t, os.WriteFile(a.Paths.NFTablesPath(), []byte("# legacy nftables without faketcp syn limit\n"), 0o644))
	bundleBytes := buildTestBundleTarGz(t, map[string][]byte{
		"tsubasax-node": []byte("node-v2"),
		"tsubasa-tun":   []byte("tsubasa-v2"),
		"LICENSE":       []byte("PolyForm-Noncommercial-1.0.0"),
		"NOTICE":        []byte("Required Notice"),
	})
	bundleSum := sha256.Sum256(bundleBytes)
	bundleName := "tsubasax-node-tsubasa-noncommercial-v0.3.0-linux-amd64.tar.gz"
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/SHA256SUMS":
			fmt.Fprintf(w, "%s  %s\n", hex.EncodeToString(bundleSum[:]), bundleName)
		case "/" + bundleName:
			_, _ = w.Write(bundleBytes)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()
	a.HTTPClient = srv.Client()

	_, err = a.Upgrade(context.Background(), app.UpgradeOptions{
		Version:        "v0.3.0",
		ReleaseBaseURL: srv.URL,
		Arch:           "amd64",
	})
	require.NoError(t, err)
	refreshedNFT, err := os.ReadFile(a.Paths.NFTablesPath())
	require.NoError(t, err)
	assert.Contains(t, string(refreshedNFT), "faketcp_syn_limit_v4")
	assert.Contains(t, string(refreshedNFT), "faketcp_syn_limit_v6")
}

func TestDoctorFakeTCPPortOwnershipAndRmemMax(t *testing.T) {
	runner := &fakeRunner{
		svcActive: true,
		nftActive: true,
		mainPID:   5555,
		ssTCPOutput: map[uint16]string{
			15300: `LISTEN 0 4096 *:15300 *:* users:(("tsubasa-tun",pid=5555,fd=7))`,
			15301: `LISTEN 0 511 0.0.0.0:15301 0.0.0.0:* users:(("nginx",pid=2222,fd=6))`,
		},
	}
	a, tsBin := newTestApp(t, runner)
	var docLogBuf bytes.Buffer
	a.Logger = slog.New(slog.NewJSONHandler(&docLogBuf, nil))
	a.CheckFakeTCPCap = func(_ int) (bool, bool, error) { return true, true, nil }
	a.ReadRmemMax = func() (int, error) { return 212992, nil }

	cfg := config.DefaultNodeConfig()
	cfg.DeployMode = config.DeployModeSystemd
	cfg.PublicHost = "203.0.113.10"
	cfg.UDPPort = 15300
	cfg.UDPPortEnd = 15301
	cfg.TCPPort = 0
	cfg.TLSMode = config.TLSModeNone
	cfg.WireTransport = config.WireTransportAuto
	cfg.TsubasaBin = tsBin
	cfg.CreatedAt = time.Now().UTC()
	cfg.UpdatedAt = cfg.CreatedAt
	require.NoError(t, config.Save(a.Paths.NodeJSONPath(), cfg))
	serverTOML, err := config.RenderServerTOML(cfg, a.Paths)
	require.NoError(t, err)
	require.NoError(t, os.WriteFile(a.Paths.ServerTOMLPath(), []byte(serverTOML), 0o600))
	require.NoError(t, os.WriteFile(a.Paths.PeersTOMLPath(), []byte(""), 0o600))

	runner.calls = nil
	doc := a.Doctor(context.Background())
	var ssCalls []string
	for _, call := range runner.calls {
		if strings.HasPrefix(call, "ss -H -tlnp ") {
			ssCalls = append(ssCalls, call)
		}
	}
	assert.Equal(t, []string{"ss -H -tlnp sport >= :15300 and sport <= :15301"}, ssCalls)
	checks := make(map[string]app.DoctorCheck, len(doc.Checks))
	for _, c := range doc.Checks {
		checks[c.Name] = c
	}
	assert.False(t, checks["faketcp_tcp_ports"].OK)
	assert.Contains(t, checks["faketcp_tcp_ports"].Detail, "tcp/15301 occupied by nginx (pid 2222)")
	assert.Contains(t, checks["faketcp_tcp_ports"].Detail, "silently falls back to UDP")
	assert.NotContains(t, checks["faketcp_tcp_ports"].Detail, "15300")

	assert.True(t, checks["udp_rmem_max"].OK, "low rmem_max should warn without failing doctor health")
	assert.Contains(t, checks["udp_rmem_max"].Detail, "warning:")
	assert.Contains(t, checks["udp_rmem_max"].Detail, "sysctl -w net.core.rmem_max=8388608")
	assert.Contains(t, docLogBuf.String(), `"event":"doctor_check_failed"`)
	assert.Contains(t, docLogBuf.String(), `"event":"doctor_check_warning"`)
	assert.Contains(t, docLogBuf.String(), `"event":"doctor_unhealthy"`)

	// Clearing the external listener and raising rmem_max makes both checks clean.
	runner.ssTCPOutput[15301] = `LISTEN 0 4096 *:15301 *:* users:(("tsubasa-tun",pid=5555,fd=8))`
	a.ReadRmemMax = func() (int, error) { return 8388608, nil }

	docOK := a.Doctor(context.Background())
	okChecks := make(map[string]app.DoctorCheck, len(docOK.Checks))
	for _, c := range docOK.Checks {
		okChecks[c.Name] = c
	}
	assert.True(t, okChecks["faketcp_tcp_ports"].OK, "%+v", okChecks["faketcp_tcp_ports"])
	assert.True(t, okChecks["udp_rmem_max"].OK)
	assert.NotContains(t, okChecks["udp_rmem_max"].Detail, "warning:")
}

func TestUpgradeSIGHUPHotReloadAndFallbackToRestart(t *testing.T) {
	newUpgradeServer := func(t *testing.T, version string) *httptest.Server {
		t.Helper()
		bundleBytes := buildTestBundleTarGz(t, map[string][]byte{
			"tsubasax-node": []byte("node-" + version),
			"tsubasa-tun":   []byte("tsubasa-" + version),
			"LICENSE":       []byte("PolyForm-Noncommercial-1.0.0"),
			"NOTICE":        []byte("Required Notice"),
		})
		bundleSum := sha256.Sum256(bundleBytes)
		bundleName := fmt.Sprintf("tsubasax-node-tsubasa-noncommercial-%s-linux-amd64.tar.gz", version)
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/SHA256SUMS":
				fmt.Fprintf(w, "%s  %s\n", hex.EncodeToString(bundleSum[:]), bundleName)
			case "/" + bundleName:
				_, _ = w.Write(bundleBytes)
			default:
				w.WriteHeader(http.StatusNotFound)
			}
		}))
		t.Cleanup(srv.Close)
		return srv
	}

	t.Run("hot_reload_succeeds", func(t *testing.T) {
		var began atomic.Value
		began.Store("2026-12-27T10:00:00Z")

		sockPath := tempUnixSocketPath(t, "hot.sock")
		ln, err := net.Listen("unix", sockPath)
		require.NoError(t, err)
		ctlSrv := &http.Server{
			Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Method == http.MethodGet && r.URL.Path == "/v1/about" {
					_ = json.NewEncoder(w).Encode(map[string]any{
						"program": "tsubasa-tun",
						"version": "v1.313.6",
						"began":   began.Load().(string),
					})
					return
				}
				w.WriteHeader(http.StatusNotFound)
			}),
		}
		go func() { _ = ctlSrv.Serve(ln) }()
		defer func() { _ = ctlSrv.Close() }()

		runner := &fakeRunner{
			svcActive: true,
			nftActive: true,
			onReload: func(unit string) {
				if unit == system.UnitMainService {
					began.Store("2026-12-27T10:05:00Z")
				}
			},
		}
		a, tsBin := newTestApp(t, runner)
		var hotLogBuf bytes.Buffer
		a.Logger = slog.New(slog.NewJSONHandler(&hotLogBuf, nil))
		dlSrv := newUpgradeServer(t, "v0.4.0")
		a.HTTPClient = dlSrv.Client()

		cfg := config.DefaultNodeConfig()
		cfg.DeployMode = config.DeployModeSystemd
		cfg.PublicHost = "203.0.113.10"
		cfg.TCPPort = 0
		cfg.TLSMode = config.TLSModeNone
		cfg.ControlSocket = sockPath
		cfg.TsubasaBin = tsBin
		cfg.CreatedAt = time.Now().UTC()
		cfg.UpdatedAt = cfg.CreatedAt
		require.NoError(t, config.Save(a.Paths.NodeJSONPath(), cfg))
		// Write legacy server.toml missing firewall = false.
		require.NoError(t, os.WriteFile(a.Paths.ServerTOMLPath(), []byte("mode = \"server\"\ngateway = false\n"), 0o600))

		res, err := a.Upgrade(context.Background(), app.UpgradeOptions{
			Version:        "v0.4.0",
			ReleaseBaseURL: dlSrv.URL,
			Arch:           "amd64",
		})
		require.NoError(t, err)
		assert.Equal(t, "sighup_hot_reload", res.ReloadMethod)
		assert.Contains(t, runner.calls, "systemctl reload tsubasax-node.service")
		assert.NotContains(t, runner.calls, "systemctl restart tsubasax-node.service")
		assert.Contains(t, hotLogBuf.String(), `"event":"upgrade_hot_reload_succeeded"`)
		assert.Contains(t, hotLogBuf.String(), `"event":"upgrade_server_toml_refreshed"`)

		updatedTOML, err := os.ReadFile(a.Paths.ServerTOMLPath())
		require.NoError(t, err)
		assert.Contains(t, string(updatedTOML), "firewall = false")
		assert.NotContains(t, string(updatedTOML), "obfs-prefix")
	})

	t.Run("stalled_reload_falls_back", func(t *testing.T) {
		sockPath := tempUnixSocketPath(t, "stall.sock")
		ln, err := net.Listen("unix", sockPath)
		require.NoError(t, err)
		ctlSrv := &http.Server{
			Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Method == http.MethodGet && r.URL.Path == "/v1/about" {
					_ = json.NewEncoder(w).Encode(map[string]any{
						"program": "tsubasa-tun",
						"version": "v1.313.6",
						"began":   "2026-12-27T10:00:00Z",
					})
					return
				}
				w.WriteHeader(http.StatusNotFound)
			}),
		}
		go func() { _ = ctlSrv.Serve(ln) }()
		defer func() { _ = ctlSrv.Close() }()

		runner := &fakeRunner{svcActive: true, nftActive: true}
		a, tsBin := newTestApp(t, runner)
		dlSrv := newUpgradeServer(t, "v0.4.1")
		a.HTTPClient = dlSrv.Client()

		cfg := config.DefaultNodeConfig()
		cfg.DeployMode = config.DeployModeSystemd
		cfg.PublicHost = "203.0.113.10"
		cfg.TCPPort = 0
		cfg.TLSMode = config.TLSModeNone
		cfg.ControlSocket = sockPath
		cfg.TsubasaBin = tsBin
		cfg.CreatedAt = time.Now().UTC()
		cfg.UpdatedAt = cfg.CreatedAt
		require.NoError(t, config.Save(a.Paths.NodeJSONPath(), cfg))

		res, err := a.Upgrade(context.Background(), app.UpgradeOptions{
			Version:        "v0.4.1",
			ReleaseBaseURL: dlSrv.URL,
			Arch:           "amd64",
		})
		require.NoError(t, err)
		assert.Equal(t, "systemd_restart", res.ReloadMethod)
		assert.Contains(t, runner.calls, "systemctl reload tsubasax-node.service")
		assert.Contains(t, runner.calls, "systemctl restart tsubasax-node.service")
	})

	t.Run("legacy_404_restarts", func(t *testing.T) {
		sockPath := tempUnixSocketPath(t, "legacy.sock")
		ln, err := net.Listen("unix", sockPath)
		require.NoError(t, err)
		ctlSrv := &http.Server{
			Handler: http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.WriteHeader(http.StatusNotFound)
			}),
		}
		go func() { _ = ctlSrv.Serve(ln) }()
		defer func() { _ = ctlSrv.Close() }()

		runner := &fakeRunner{svcActive: true, nftActive: true}
		a, tsBin := newTestApp(t, runner)
		dlSrv := newUpgradeServer(t, "v0.4.2")
		a.HTTPClient = dlSrv.Client()

		cfg := config.DefaultNodeConfig()
		cfg.DeployMode = config.DeployModeSystemd
		cfg.PublicHost = "203.0.113.10"
		cfg.TCPPort = 0
		cfg.TLSMode = config.TLSModeNone
		cfg.ControlSocket = sockPath
		cfg.TsubasaBin = tsBin
		cfg.CreatedAt = time.Now().UTC()
		cfg.UpdatedAt = cfg.CreatedAt
		require.NoError(t, config.Save(a.Paths.NodeJSONPath(), cfg))

		res, err := a.Upgrade(context.Background(), app.UpgradeOptions{
			Version:        "v0.4.2",
			ReleaseBaseURL: dlSrv.URL,
			Arch:           "amd64",
		})
		require.NoError(t, err)
		assert.Equal(t, "systemd_restart", res.ReloadMethod)
		assert.NotContains(t, runner.calls, "systemctl reload tsubasax-node.service")
		assert.Contains(t, runner.calls, "systemctl restart tsubasax-node.service")
	})
}
