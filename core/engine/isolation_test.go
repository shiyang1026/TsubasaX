package engine_test

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sagernet/sing-box/adapter"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/engine"
)

func TestCorePackagesRemainIsolatedFromTsubasa(t *testing.T) {
	packagesToCheck := []struct {
		name string
		args []string
	}{
		{
			name: "engine, profile, ruleset, and internal packages never import tsubasa",
			args: []string{"list", "-deps", "./", "../profile", "../ruleset", "../internal/..."},
		},
		{
			name: "tsubasax-core without with_tsubasa tag has zero tsubasa dependency",
			args: []string{"list", "-deps", "-tags", "with_gvisor,with_quic,with_wireguard,with_clash_api,http2legacy", "../cmd/tsubasax-core"},
		},
		{
			name: "libtsubasax without with_tsubasa tag has zero tsubasa dependency",
			args: []string{"list", "-deps", "-tags", "with_gvisor,with_quic,with_wireguard,with_clash_api,with_low_memory,http2legacy", "../libtsubasax"},
		},
	}

	for _, tc := range packagesToCheck {
		t.Run(tc.name, func(t *testing.T) {
			cmd := exec.Command("go", tc.args...)
			out, err := cmd.CombinedOutput()
			require.NoError(t, err, "go list output:\n%s", string(out))
			for line := range strings.SplitSeq(string(out), "\n") {
				pkg := strings.TrimSpace(line)
				assert.NotContains(t, pkg, "github.com/AFK-in-RL/tsubasa", "unexpected tsubasa dependency in %s", tc.name)
				assert.NotContains(t, pkg, "core/outbound/tsubasa", "unexpected tsubasa plugin import in %s", tc.name)
			}
		})
	}
}

func TestControlAPIGatewayServesPluginRoutesAndClashAPI(t *testing.T) {
	caps := engine.BuildCapabilities()
	if !caps.ClashAPI {
		t.Skip("with_clash_api tag not enabled")
	}

	plugin := newStubPlugin("stub-telemetry")
	plugin.ControlRoutes = func(adapter.OutboundManager) map[string]http.Handler {
		return map[string]http.Handler{
			"/tsubasax/stub/status": http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				_ = json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
			}),
		}
	}

	uiDir := t.TempDir()
	require.NoError(t, os.WriteFile(filepath.Join(uiDir, "index.html"), []byte("<html>ui</html>"), 0o600))

	cfg := `{
		"log": {"disabled": true},
		"outbounds": [
			{"type": "direct", "tag": "direct"}
		],
		"route": {"final": "direct"},
		"experimental": {
			"clash_api": {
				"external_controller": "127.0.0.1:0",
				"external_ui": ` + jsonString(t, uiDir) + `,
				"secret": "gateway-secret"
			}
		}
	}`

	inst, err := engine.New(context.Background(), engine.Options{
		ConfigJSON:           []byte(cfg),
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{plugin},
	})
	require.NoError(t, err)
	require.NoError(t, inst.Start())
	defer func() { assert.NoError(t, inst.Close()) }()

	addr := inst.ControlAPIAddr()
	require.NotEmpty(t, addr)
	baseURL := "http://" + addr

	// Unauthenticated requests must be rejected on plugin, Clash API, and traversal paths.
	for _, path := range []string{"/tsubasax/stub/status", "/version", "/ui/../version"} {
		req, reqErr := http.NewRequestWithContext(context.Background(), http.MethodGet, baseURL+path, nil)
		require.NoError(t, reqErr)
		resp, doErr := http.DefaultClient.Do(req)
		require.NoError(t, doErr)
		assert.Equal(t, http.StatusUnauthorized, resp.StatusCode, "path %s must require auth", path)
		_ = resp.Body.Close()
	}

	// Static external_ui assets remain publicly accessible without leaking API auth.
	uiReq, err := http.NewRequestWithContext(context.Background(), http.MethodGet, baseURL+"/ui/index.html", nil)
	require.NoError(t, err)
	uiResp, err := http.DefaultClient.Do(uiReq)
	require.NoError(t, err)
	assert.Equal(t, http.StatusOK, uiResp.StatusCode)
	_ = uiResp.Body.Close()

	client := &http.Client{}
	doAuthedGet := func(path string) (int, []byte, http.Header) {
		req, reqErr := http.NewRequestWithContext(context.Background(), http.MethodGet, baseURL+path, nil)
		require.NoError(t, reqErr)
		req.Header.Set("Authorization", "Bearer gateway-secret")
		req.Header.Set("Origin", "https://dashboard.example.com")
		resp, doErr := client.Do(req)
		require.NoError(t, doErr)
		defer resp.Body.Close()
		body, readErr := io.ReadAll(resp.Body)
		require.NoError(t, readErr)
		return resp.StatusCode, body, resp.Header
	}

	code, body, hdr := doAuthedGet("/tsubasax/stub/status")
	assert.Equal(t, http.StatusOK, code)
	assert.JSONEq(t, `{"status":"ok"}`, string(body))
	assert.Len(t, hdr.Values("Access-Control-Allow-Origin"), 1)

	code, body, hdr = doAuthedGet("/version")
	assert.Equal(t, http.StatusOK, code)
	assert.Contains(t, string(body), "sing-box")
	assert.Len(t, hdr.Values("Access-Control-Allow-Origin"), 1, "gateway must not duplicate CORS headers")
}

func jsonString(t *testing.T, s string) string {
	t.Helper()
	b, err := json.Marshal(s)
	require.NoError(t, err)
	return string(b)
}

func TestControlAPIHandlerWorksWithoutClashAPIConfig(t *testing.T) {
	plugin := newStubPlugin("stub-inproc")
	plugin.ControlRoutes = func(adapter.OutboundManager) map[string]http.Handler {
		return map[string]http.Handler{
			"/tsubasax/stub/inproc": http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				_ = json.NewEncoder(w).Encode(map[string]string{"mode": "in-process"})
			}),
		}
	}

	cfg := `{
		"log": {"disabled": true},
		"outbounds": [{"type": "direct", "tag": "direct"}],
		"route": {"final": "direct"}
	}`

	inst, err := engine.New(context.Background(), engine.Options{
		ConfigJSON:           []byte(cfg),
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{plugin},
	})
	require.NoError(t, err)
	require.NoError(t, inst.Start())
	defer func() { assert.NoError(t, inst.Close()) }()

	handler := inst.ControlAPIHandler()
	require.NotNil(t, handler)

	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/tsubasax/stub/inproc", nil)
	handler.ServeHTTP(rec, req)
	assert.Equal(t, http.StatusOK, rec.Code)
	assert.JSONEq(t, `{"mode":"in-process"}`, rec.Body.String())
}
