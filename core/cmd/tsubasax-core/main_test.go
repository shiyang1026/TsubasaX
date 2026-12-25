package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/engine"
)

func TestCLICheckAndVersionCommands(t *testing.T) {
	t.Run("version plain text", func(t *testing.T) {
		var stdout, stderr bytes.Buffer
		code := runCLI([]string{"version"}, &stdout, &stderr)
		assert.Equal(t, 0, code)
		assert.Contains(t, stdout.String(), "tsubasax-core")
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

	t.Run("check extracts baseline rulesets into workdir", func(t *testing.T) {
		dir := t.TempDir()
		workDir := filepath.Join(dir, "workdir")
		require.NoError(t, os.MkdirAll(workDir, 0o700))

		cfgPath := filepath.Join(dir, "rulesets-config.json")
		cfg := `{
			"inbounds": [{"type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": 0}],
			"outbounds": [{"type": "direct", "tag": "direct"}],
			"route": {
				"rule_set": [
					{"tag": "geosite-cn", "type": "local", "format": "binary", "path": "rulesets/geosite-cn.srs"},
					{"tag": "geoip-cn", "type": "local", "format": "binary", "path": "rulesets/geoip-cn.srs"},
					{"tag": "geosite-ai", "type": "local", "format": "binary", "path": "rulesets/geosite-ai.srs"}
				],
				"rules": [
					{"rule_set": ["geosite-cn", "geoip-cn"], "outbound": "direct"}
				],
				"final": "direct"
			}
		}`
		require.NoError(t, os.WriteFile(cfgPath, []byte(cfg), 0o600))

		var stdout, stderr bytes.Buffer
		code := runCLI([]string{"check", "-c", cfgPath, "-D", workDir, "-log-format", "json"}, &stdout, &stderr)
		assert.Equal(t, 0, code, stderr.String())
		assert.Contains(t, stderr.String(), "config_checked")

		for _, file := range []string{"geosite-cn.srs", "geoip-cn.srs", "geosite-ai.srs"} {
			info, err := os.Stat(filepath.Join(workDir, "rulesets", file))
			require.NoError(t, err)
			assert.Greater(t, info.Size(), int64(0))
		}
	})

	t.Run("check missing path and unknown command", func(t *testing.T) {
		var stdout, stderr bytes.Buffer
		assert.Equal(t, 1, runCLI([]string{"check", "-log-format", "json"}, &stdout, &stderr))
		assert.Equal(t, 2, runCLI([]string{"unknown-cmd"}, &stdout, &stderr))
	})
}
