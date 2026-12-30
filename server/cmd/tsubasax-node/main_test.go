package main

import (
	"bytes"
	"encoding/json"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/server/internal/node/config"
)

func TestCLIInstallDockerModePeersLinkAndDualModeLogging(t *testing.T) {
	dir := t.TempDir()
	cfgDir := filepath.Join(dir, "etc")
	stateDir := filepath.Join(dir, "var")

	var stdout, stderr bytes.Buffer
	code := runCLI([]string{
		"install",
		"--mode", "docker",
		"--config-dir", cfgDir,
		"--state-dir", stateDir,
		"--host", "203.0.113.10",
		"--name", "DockerNode",
		"--password", "super-secret-password-123",
		"--log-format", "json",
		"--json",
	}, &stdout, &stderr)
	require.Equal(t, 0, code, "stderr: %s", stderr.String())

	// Non-TTY / json format emits valid JSON log lines and never leaks the password.
	assert.NotContains(t, stderr.String(), "super-secret-password-123")
	for line := range strings.SplitSeq(strings.TrimSpace(stderr.String()), "\n") {
		if line == "" {
			continue
		}
		var obj map[string]any
		require.NoError(t, json.Unmarshal([]byte(line), &obj), "expected JSON log line: %s", line)
		assert.Equal(t, "tsubasax-node", obj["component"])
	}

	var installOut struct {
		ShareLink struct {
			URI    string `json:"uri"`
			TLSPin string `json:"tls_pin"`
		} `json:"share_link"`
	}
	require.NoError(t, json.Unmarshal(stdout.Bytes(), &installOut))
	assert.Contains(t, installOut.ShareLink.URI, "tsubasa://super-secret-password-123@203.0.113.10:443")
	assert.Len(t, installOut.ShareLink.TLSPin, 64)

	// Pretty TTY log format also works cleanly.
	stdout.Reset()
	stderr.Reset()
	code = runCLI([]string{
		"peers", "add",
		"--config-dir", cfgDir,
		"--state-dir", stateDir,
		"--log-format", "pretty",
		"laptop",
	}, &stdout, &stderr)
	require.Equal(t, 0, code, "stderr: %s", stderr.String())
	assert.Contains(t, stdout.String(), "Added peer laptop")

	// Link outputs pure tsubasa:// URI on stdout.
	stdout.Reset()
	stderr.Reset()
	code = runCLI([]string{
		"link",
		"--config-dir", cfgDir,
		"--state-dir", stateDir,
		"laptop",
	}, &stdout, &stderr)
	require.Equal(t, 0, code, "stderr: %s", stderr.String())
	assert.True(t, strings.HasPrefix(strings.TrimSpace(stdout.String()), "tsubasa://"))

	// Version command.
	stdout.Reset()
	code = runCLI([]string{"version", "--json"}, &stdout, &stderr)
	require.Equal(t, 0, code)
	assert.Contains(t, stdout.String(), `"component": "tsubasax-node"`)

	// Extra positional args after peer name must be rejected so trailing flags are never silently dropped.
	stdout.Reset()
	stderr.Reset()
	assert.Equal(t, 2, runCLI([]string{
		"peers", "add",
		"--config-dir", cfgDir,
		"--state-dir", stateDir,
		"alice", "--password", "ignored-flag",
	}, &stdout, &stderr))

	// JSON output on peers revoke and uninstall.
	stdout.Reset()
	stderr.Reset()
	assert.Equal(t, 0, runCLI([]string{
		"peers", "revoke",
		"--config-dir", cfgDir,
		"--state-dir", stateDir,
		"--json",
		"laptop",
	}, &stdout, &stderr))
	assert.Contains(t, stdout.String(), `"revoked": true`)

	// Unknown command returns exit code 2.
	stdout.Reset()
	stderr.Reset()
	assert.Equal(t, 2, runCLI([]string{"nonexistent"}, &stdout, &stderr))
}

func TestCLIInstallFakeTCPSharedCDNLookSiteGuard(t *testing.T) {
	dir := t.TempDir()
	cfgDir := filepath.Join(dir, "etc")
	stateDir := filepath.Join(dir, "var")

	var stdout, stderr bytes.Buffer
	code := runCLI([]string{
		"install",
		"--mode", "docker",
		"--config-dir", cfgDir,
		"--state-dir", stateDir,
		"--host", "203.0.113.10",
		"--transport", "faketcp",
		"--look", "tls",
		"--sni", "edge.example.com",
		"--look-site", "104.16.1.1:443",
		"--dry-run",
	}, &stdout, &stderr)
	require.NotEqual(t, 0, code)
	assert.Contains(t, stderr.String(), "Cloudflare")
	assert.Contains(t, stderr.String(), "--allow-shared-cdn-look-site")

	stdout.Reset()
	stderr.Reset()
	code = runCLI([]string{
		"install",
		"--mode", "docker",
		"--config-dir", cfgDir,
		"--state-dir", stateDir,
		"--host", "203.0.113.10",
		"--transport", "faketcp",
		"--look", "tls",
		"--sni", "edge.example.com",
		"--look-site", "104.16.1.1:443",
		"--allow-shared-cdn-look-site",
		"--dry-run",
	}, &stdout, &stderr)
	require.Equal(t, 0, code, "stderr: %s", stderr.String())
}

func TestInstallOptsFromEnvFakeTCPAndSharedCDNOverride(t *testing.T) {
	t.Setenv("TSUBASAX_PUBLIC_HOST", "203.0.113.10")
	t.Setenv("TSUBASAX_TRANSPORT", "faketcp")
	t.Setenv("TSUBASAX_LOOK", "tls")
	t.Setenv("TSUBASAX_SNI", "edge.example.com")
	t.Setenv("TSUBASAX_LOOK_SITE", "104.16.1.1:443")
	t.Setenv("TSUBASAX_ALLOW_SHARED_CDN_LOOK_SITE", "true")

	opts, err := installOptsFromEnv()
	require.NoError(t, err)
	assert.Equal(t, uint16(0), opts.TCPPort, "faketcp without explicit TSUBASAX_TCP_PORT or domain should default TCPPort to 0")
	assert.False(t, opts.Obfs)
	assert.True(t, opts.AllowSharedCDNLookSite)

	t.Setenv("TSUBASAX_ALLOW_SHARED_CDN_LOOK_SITE", "not-a-bool")
	_, err = installOptsFromEnv()
	require.Error(t, err)
}

func TestCLIMeshWrapperAndInstallMeshFlags(t *testing.T) {
	t.Setenv("TMPDIR", "/tmp")

	dir := t.TempDir()
	cfgDir := filepath.Join(dir, "etc")
	stateDir := filepath.Join(dir, "var")
	meshDir := filepath.Join(stateDir, "mesh")

	// 1. mesh --help and subcommand --help list supported subcommands and node name rules.
	var stdout, stderr bytes.Buffer
	code := runCLI([]string{"mesh", "--help"}, &stdout, &stderr)
	require.Equal(t, 0, code)
	for _, sub := range []string{"new", "join", "invite", "share", "show", "change", "out"} {
		assert.Contains(t, stdout.String(), sub)
	}
	assert.Contains(t, stdout.String(), "[a-z0-9-]")

	stdout.Reset()
	stderr.Reset()
	code = runCLI([]string{"mesh", "new", "--help"}, &stdout, &stderr)
	require.Equal(t, 0, code)
	assert.Contains(t, stdout.String(), "tsubasax-node mesh new")
	assert.Contains(t, stdout.String(), "[a-z0-9-]")

	// 2. Unknown mesh subcommand exits 2.
	stdout.Reset()
	stderr.Reset()
	assert.Equal(t, 2, runCLI([]string{"mesh", "bogus"}, &stdout, &stderr))

	// 3. install --mesh-dir and --mesh-out render into config and server.toml.
	stdout.Reset()
	stderr.Reset()
	code = runCLI([]string{
		"install",
		"--mode", "docker",
		"--config-dir", cfgDir,
		"--state-dir", stateDir,
		"--host", "203.0.113.10",
		"--mesh-dir", meshDir,
		"--mesh-out", "hk>tokyo",
		"--json",
	}, &stdout, &stderr)
	require.Equal(t, 0, code, "stderr: %s", stderr.String())
	var meshInstallOut struct {
		Config struct {
			MeshDir string `json:"mesh_dir"`
			MeshOut string `json:"mesh_out"`
		} `json:"config"`
	}
	require.NoError(t, json.Unmarshal(stdout.Bytes(), &meshInstallOut))
	assert.Equal(t, meshDir, meshInstallOut.Config.MeshDir)
	assert.Equal(t, "hk>tokyo", meshInstallOut.Config.MeshOut)

	// 4. Fake tsubasa-tun script verifies arg forwarding and secret redaction on error.
	fakeTS := filepath.Join(dir, "fake-tsubasa-tun.sh")
	script := `#!/bin/sh
if [ "$2" = "join" ]; then
  echo "rejecting $4 with -key tsubasa-owner:SECRET_OWNER_ABC" >&2
  exit 1
fi
printf 'ARGS:%s\n' "$*"
`
	require.NoError(t, os.WriteFile(fakeTS, []byte(script), 0o755))

	stdout.Reset()
	stderr.Reset()
	code = runCLI([]string{
		"mesh", "invite",
		"--config-dir", cfgDir,
		"--state-dir", stateDir,
		"--tsubasa-bin", fakeTS,
		"-can", "own",
	}, &stdout, &stderr)
	require.Equal(t, 0, code, "stderr: %s", stderr.String())
	assert.Equal(t, "ARGS:mesh invite "+meshDir+" -can own\n", stdout.String())

	stdout.Reset()
	stderr.Reset()
	code = runCLI([]string{
		"mesh",
		"--config-dir", cfgDir,
		"--state-dir", stateDir,
		"--tsubasa-bin", fakeTS,
		"--log-format", "json",
		"join", "tsubasa-join:SECRET_JOIN_XYZ", "-name", "tokyo",
	}, &stdout, &stderr)
	require.Equal(t, 1, code)
	assert.NotContains(t, stderr.String(), "SECRET_JOIN_XYZ")
	assert.NotContains(t, stderr.String(), "SECRET_OWNER_ABC")
	assert.Contains(t, stderr.String(), "tsubasa-owner:[REDACTED]")

	// 4b. mesh new omitting NAME derives a valid hostname automatically; invalid explicit NAME fails with suggestion.
	stdout.Reset()
	stderr.Reset()
	code = runCLI([]string{
		"mesh", "new",
		"--config-dir", cfgDir,
		"--state-dir", stateDir,
		"--tsubasa-bin", fakeTS,
		"-can", "server",
	}, &stdout, &stderr)
	require.Equal(t, 0, code, "stderr: %s", stderr.String())
	assert.Contains(t, stderr.String(), "Using derived mesh node name:")
	assert.Contains(t, stdout.String(), "ARGS:mesh new "+meshDir+" ")

	stdout.Reset()
	stderr.Reset()
	code = runCLI([]string{
		"mesh", "new",
		"--config-dir", cfgDir,
		"--state-dir", stateDir,
		"--tsubasa-bin", fakeTS,
		"Bad_Host.example.com",
	}, &stdout, &stderr)
	require.Equal(t, 1, code)
	assert.Contains(t, stderr.String(), `suggestion: "bad-host"`)

	// 5. Docker env bootstrap reads TSUBASAX_MESH_DIR and TSUBASAX_MESH_OUT.
	t.Setenv("TSUBASAX_PUBLIC_HOST", "203.0.113.10")
	t.Setenv("TSUBASAX_MESH_DIR", meshDir)
	t.Setenv("TSUBASAX_MESH_OUT", "tokyo")
	opts, err := installOptsFromEnv()
	require.NoError(t, err)
	assert.Equal(t, meshDir, opts.MeshDir)
	assert.Equal(t, "tokyo", opts.MeshOut)
}

func TestCLINFTablesFlagsAndObservabilityCommands(t *testing.T) {
	t.Setenv("TMPDIR", "/tmp")
	dir := t.TempDir()
	cfgDir := filepath.Join(dir, "etc")
	stateDir := filepath.Join(dir, "var")

	// 1. Install with --udp-flood-guard=false, --free-port-fallback, --open-nat.
	var stdout, stderr bytes.Buffer
	code := runCLI([]string{
		"install",
		"--mode", "docker",
		"--config-dir", cfgDir,
		"--state-dir", stateDir,
		"--host", "203.0.113.10",
		"--udp-flood-guard=false",
		"--free-port-fallback",
		"--open-nat",
		"--json",
	}, &stdout, &stderr)
	require.Equal(t, 0, code, "stderr: %s", stderr.String())

	cfg, err := config.Load(filepath.Join(cfgDir, "node.json"))
	require.NoError(t, err)
	require.NotNil(t, cfg.UDPFloodGuard)
	assert.False(t, *cfg.UDPFloodGuard)
	assert.True(t, cfg.FreePortFallback)
	assert.True(t, cfg.OpenNAT)

	// 2. flows and mesh-map CLI commands (JSON + table).
	sockPath := filepath.Join(dir, "ctl.sock")
	ln, err := net.Listen("unix", sockPath)
	require.NoError(t, err)
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/flows", func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode([]map[string]any{
			{
				"user":              "alice",
				"kind":              "udp",
				"to":                "8.8.8.8:53",
				"bytes_from_client": 100,
				"bytes_to_client":   200,
				"opened":            "2026-12-27T14:00:00Z",
			},
		})
	})
	mux.HandleFunc("GET /v1/map", func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"self":   "id-tokyo",
			"digest": "abcd",
			"nodes": []map[string]any{
				{
					"id":     "id-tokyo",
					"name":   "tokyo",
					"inside": "10.1.2.3",
					"can":    "relay,exit",
					"runs":   "tsubasa-tun v313.05",
				},
			},
			"invitations": []map[string]any{},
		})
	})
	srv := &http.Server{Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	go func() { _ = srv.Serve(ln) }()
	defer func() { _ = srv.Close() }()

	cfg.ControlSocket = sockPath
	require.NoError(t, config.Save(filepath.Join(cfgDir, "node.json"), cfg))

	stdout.Reset()
	stderr.Reset()
	code = runCLI([]string{"flows", "--config-dir", cfgDir, "--state-dir", stateDir}, &stdout, &stderr)
	require.Equal(t, 0, code, "stderr: %s", stderr.String())
	assert.Contains(t, stdout.String(), "alice")
	assert.Contains(t, stdout.String(), "8.8.8.8:53")

	stdout.Reset()
	stderr.Reset()
	code = runCLI([]string{"flows", "--config-dir", cfgDir, "--state-dir", stateDir, "--json"}, &stdout, &stderr)
	require.Equal(t, 0, code, "stderr: %s", stderr.String())
	assert.Contains(t, stdout.String(), `"to": "8.8.8.8:53"`)

	stdout.Reset()
	stderr.Reset()
	code = runCLI([]string{"mesh-map", "--config-dir", cfgDir, "--state-dir", stateDir}, &stdout, &stderr)
	require.Equal(t, 0, code, "stderr: %s", stderr.String())
	assert.Contains(t, stdout.String(), "Self: id-tokyo")
	assert.Contains(t, stdout.String(), "tokyo")

	stdout.Reset()
	stderr.Reset()
	code = runCLI([]string{"mesh-map", "--config-dir", cfgDir, "--state-dir", stateDir, "--json"}, &stdout, &stderr)
	require.Equal(t, 0, code, "stderr: %s", stderr.String())
	assert.Contains(t, stdout.String(), `"self": "id-tokyo"`)

	// 3. Docker env vars for nftables options.
	t.Setenv("TSUBASAX_PUBLIC_HOST", "203.0.113.10")
	t.Setenv("TSUBASAX_UDP_FLOOD_GUARD", "false")
	t.Setenv("TSUBASAX_FREE_PORT_FALLBACK", "true")
	t.Setenv("TSUBASAX_OPEN_NAT", "true")
	opts, err := installOptsFromEnv()
	require.NoError(t, err)
	require.NotNil(t, opts.UDPFloodGuard)
	assert.False(t, *opts.UDPFloodGuard)
	assert.True(t, opts.FreePortFallback)
	assert.True(t, opts.OpenNAT)
}

func TestCLIMeshRelayPeerAndViaServerLink(t *testing.T) {
	t.Setenv("TMPDIR", "/tmp")
	dir := t.TempDir()
	cfgDir := filepath.Join(dir, "etc")
	stateDir := filepath.Join(dir, "var")
	meshDir := filepath.Join(stateDir, "mesh")

	var stdout, stderr bytes.Buffer
	code := runCLI([]string{
		"install",
		"--mode", "docker",
		"--config-dir", cfgDir,
		"--state-dir", stateDir,
		"--host", "203.0.113.10",
		"--tcp-port", "0",
		"--mesh-dir", meshDir,
	}, &stdout, &stderr)
	require.Equal(t, 0, code, "stderr: %s", stderr.String())

	// Add mesh relay peer (--to) and streams-only peer (--streams-only).
	stdout.Reset()
	stderr.Reset()
	code = runCLI([]string{
		"peers", "add",
		"--config-dir", cfgDir,
		"--state-dir", stateDir,
		"--to", "rome",
		"--password", "relay-hop-pw-123",
		"--no-reload",
		"relay-rome",
	}, &stdout, &stderr)
	require.Equal(t, 0, code, "stderr: %s", stderr.String())
	assert.Contains(t, stdout.String(), "Added mesh relay peer relay-rome -> rome")
	assert.Contains(t, stdout.String(), "Relay password: relay-hop-pw-123")
	assert.Contains(t, stdout.String(), "tsubasax-node link --via-server")
	assert.Contains(t, stdout.String(), "--via-password")

	stdout.Reset()
	stderr.Reset()
	code = runCLI([]string{
		"peers", "add",
		"--config-dir", cfgDir,
		"--state-dir", stateDir,
		"--streams-only",
		"--no-reload",
		"stream-user",
	}, &stdout, &stderr)
	require.Equal(t, 0, code, "stderr: %s", stderr.String())
	assert.Contains(t, stdout.String(), "Added peer stream-user")

	// Reject mutually exclusive --to and --ips.
	stdout.Reset()
	stderr.Reset()
	assert.Equal(t, 2, runCLI([]string{
		"peers", "add",
		"--config-dir", cfgDir,
		"--state-dir", stateDir,
		"--to", "rome",
		"--ips", "10.9.0.5",
		"bad-relay",
	}, &stdout, &stderr))

	// peers list shows to:rome and none in text and structured fields in JSON.
	stdout.Reset()
	stderr.Reset()
	code = runCLI([]string{"peers", "list", "--config-dir", cfgDir, "--state-dir", stateDir}, &stdout, &stderr)
	require.Equal(t, 0, code, "stderr: %s", stderr.String())
	assert.Contains(t, stdout.String(), "to:rome")
	assert.Contains(t, stdout.String(), "none")

	stdout.Reset()
	stderr.Reset()
	code = runCLI([]string{"peers", "list", "--config-dir", cfgDir, "--state-dir", stateDir, "--json"}, &stdout, &stderr)
	require.Equal(t, 0, code, "stderr: %s", stderr.String())
	assert.Contains(t, stdout.String(), `"to": "rome"`)
	assert.Contains(t, stdout.String(), `"streams_only": true`)

	// link --via-server + --via-password emits entry host with via query.
	stdout.Reset()
	stderr.Reset()
	code = runCLI([]string{
		"link",
		"--config-dir", cfgDir,
		"--state-dir", stateDir,
		"--via-server", "198.51.100.8:8443",
		"--via-password", "relay-hop-pw-123",
		"default",
	}, &stdout, &stderr)
	require.Equal(t, 0, code, "stderr: %s", stderr.String())
	outURI := strings.TrimSpace(stdout.String())
	assert.Contains(t, outURI, "@198.51.100.8:8443?")
	assert.Contains(t, outURI, "via=relay-hop-pw-123")

	// --via-server without --via-password fails with exit 2.
	stdout.Reset()
	stderr.Reset()
	assert.Equal(t, 2, runCLI([]string{
		"link",
		"--config-dir", cfgDir,
		"--state-dir", stateDir,
		"--via-server", "198.51.100.8:8443",
		"default",
	}, &stdout, &stderr))

	// Conflicting --via and --via-password fails with exit 2.
	stdout.Reset()
	stderr.Reset()
	assert.Equal(t, 2, runCLI([]string{
		"link",
		"--config-dir", cfgDir,
		"--state-dir", stateDir,
		"--via", "pw-a",
		"--via-password", "pw-b",
		"default",
	}, &stdout, &stderr))
}
