package main

import (
	"bytes"
	"encoding/json"
	"path/filepath"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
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
