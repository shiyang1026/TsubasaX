//go:build with_tsubasa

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

func TestCLITsubasaPluginRegisteredWhenBuiltWithTag(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := runCLI([]string{"version", "-json"}, &stdout, &stderr)
	require.Equal(t, 0, code)

	var payload struct {
		Capabilities engine.Capabilities `json:"capabilities"`
	}
	require.NoError(t, json.Unmarshal(stdout.Bytes(), &payload))
	assert.Contains(t, payload.Capabilities.Plugins, "tsubasa")

	cfgPath := filepath.Join(t.TempDir(), "tsubasa.json")
	cfg := `{
		"outbounds": [{
			"type": "tsubasa",
			"tag": "proxy",
			"server": "198.51.100.10:15300",
			"psk": "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"
		}],
		"route": {"final": "proxy"}
	}`
	require.NoError(t, os.WriteFile(cfgPath, []byte(cfg), 0o600))

	stdout.Reset()
	stderr.Reset()
	code = runCLI([]string{"check", "-c", cfgPath, "-log-format", "json"}, &stdout, &stderr)
	assert.Equal(t, 0, code)
	assert.Contains(t, stderr.String(), "config_checked")

	if engine.IsLowMemory() {
		pwPath := filepath.Join(t.TempDir(), "tsubasa-password.json")
		pwCfg := `{
			"outbounds": [{
				"type": "tsubasa",
				"tag": "proxy",
				"server": "198.51.100.10:15300",
				"password": "test-password"
			}],
			"route": {"final": "proxy"}
		}`
		require.NoError(t, os.WriteFile(pwPath, []byte(pwCfg), 0o600))

		stdout.Reset()
		stderr.Reset()
		code = runCLI([]string{"check", "-c", pwPath, "-log-format", "json"}, &stdout, &stderr)
		assert.Equal(t, 1, code)
		assert.Contains(t, stderr.String(), "config_check_failed")
	}
}
