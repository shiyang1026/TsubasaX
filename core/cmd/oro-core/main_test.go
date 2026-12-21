package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/allrealai/oro-proxy/core/engine"
)

func TestCLICheckAndVersionCommands(t *testing.T) {
	t.Run("version plain text", func(t *testing.T) {
		var stdout, stderr bytes.Buffer
		code := runCLI([]string{"version"}, &stdout, &stderr)
		assert.Equal(t, 0, code)
		assert.Contains(t, stdout.String(), "oro-core")
		assert.Empty(t, stderr.String())
	})

	t.Run("version json", func(t *testing.T) {
		var stdout, stderr bytes.Buffer
		code := runCLI([]string{"version", "-json"}, &stdout, &stderr)
		assert.Equal(t, 0, code)

		var payload struct {
			Version      string              `json:"version"`
			FullVersion  string              `json:"full_version"`
			Capabilities engine.Capabilities `json:"capabilities"`
		}
		require.NoError(t, json.Unmarshal(stdout.Bytes(), &payload))
		assert.NotEmpty(t, payload.FullVersion)
		assert.Contains(t, payload.Capabilities.Inbounds, "tun")
		assert.Contains(t, payload.Capabilities.Inbounds, "mixed")
		assert.Contains(t, payload.Capabilities.Outbounds, "direct")
		assert.Contains(t, payload.Capabilities.Outbounds, "fallback")
		assert.Contains(t, payload.Capabilities.Outbounds, "loadbalance")
	})

	t.Run("check valid config file", func(t *testing.T) {
		dir := t.TempDir()
		cfgPath := filepath.Join(dir, "config.json")
		cfg := `{
			"inbounds": [{"type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": 0}],
			"outbounds": [{"type": "direct", "tag": "direct"}],
			"route": {"final": "direct"}
		}`
		require.NoError(t, os.WriteFile(cfgPath, []byte(cfg), 0o600))

		var stdout, stderr bytes.Buffer
		code := runCLI([]string{"check", "-c", cfgPath, "-log-format", "json"}, &stdout, &stderr)
		assert.Equal(t, 0, code)
		assert.Contains(t, stderr.String(), "config_checked")
	})

	t.Run("check rejects trimmed protocol config", func(t *testing.T) {
		dir := t.TempDir()
		cfgPath := filepath.Join(dir, "bad.json")
		cfg := `{"outbounds": [{"type": "vmess", "tag": "v", "server": "198.51.100.1", "server_port": 443, "uuid": "00000000-0000-0000-0000-000000000000"}]}`
		require.NoError(t, os.WriteFile(cfgPath, []byte(cfg), 0o600))

		var stdout, stderr bytes.Buffer
		code := runCLI([]string{"check", "-c", cfgPath, "-log-format", "json"}, &stdout, &stderr)
		assert.Equal(t, 1, code)
		assert.Contains(t, stderr.String(), "config_check_failed")
	})

	t.Run("check missing path and unknown command", func(t *testing.T) {
		var stdout, stderr bytes.Buffer
		assert.Equal(t, 1, runCLI([]string{"check", "-log-format", "json"}, &stdout, &stderr))
		assert.Equal(t, 2, runCLI([]string{"unknown-cmd"}, &stdout, &stderr))
	})
}
