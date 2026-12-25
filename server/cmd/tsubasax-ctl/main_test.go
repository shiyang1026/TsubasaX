package main

import (
	"bytes"
	"encoding/json"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/server/internal/control/api"
	"github.com/shiyang1026/TsubasaX/server/internal/control/service"
	"github.com/shiyang1026/TsubasaX/server/internal/control/store"
)

func TestTsubasaXCtlAPIModeAndOfflineSubRender(t *testing.T) {
	st, err := store.OpenJSON(filepath.Join(t.TempDir(), "state.json"), nil)
	require.NoError(t, err)

	adminTok := "test-bootstrap-admin-token-123456"
	svc, err := service.New(service.Options{Store: st, BootstrapToken: adminTok})
	require.NoError(t, err)
	apiSrv, err := api.NewServer(api.ServerOptions{Service: svc, Version: "test"})
	require.NoError(t, err)
	ts := httptest.NewServer(apiSrv)
	defer ts.Close()

	var out, errBuf bytes.Buffer
	code := runCLI([]string{
		"nodes", "add",
		"--server", ts.URL,
		"--token", adminTok,
		"--id", "sg-1",
		"--name", "Singapore-1",
		"--host", "sg1.example.com",
		"--tls-mode", "acme",
		"--sni", "sg1.example.com",
		"--json",
	}, &out, &errBuf)
	require.Equal(t, 0, code, errBuf.String())
	require.Contains(t, out.String(), `"id": "sg-1"`)

	out.Reset()
	errBuf.Reset()
	code = runCLI([]string{"users", "add", "--server", ts.URL, "--token", adminTok, "alice"}, &out, &errBuf)
	require.Equal(t, 0, code, errBuf.String())

	out.Reset()
	errBuf.Reset()
	code = runCLI([]string{"tokens", "sub-create", "--server", ts.URL, "--token", adminTok, "--name", "phone", "--user", "alice", "--json"}, &out, &errBuf)
	require.Equal(t, 0, code, errBuf.String())
	var subTok service.CreatedSubToken
	require.NoError(t, json.Unmarshal(out.Bytes(), &subTok))

	out.Reset()
	errBuf.Reset()
	code = runCLI([]string{"sub", "--server", ts.URL, subTok.Plaintext}, &out, &errBuf)
	require.Equal(t, 0, code, errBuf.String())
	require.Contains(t, out.String(), "tsubasa://")
	require.Contains(t, out.String(), "@sg1.example.com:443")

	// Offline inventory sub render.
	invPath := filepath.Join(t.TempDir(), "nodes.yaml")
	yamlContent := `version: 1
nodes:
  - id: jp-1
    name: Tokyo-1
    public_host: jp1.example.com
    udp_port: 443
    tcp_port: 443
    tls_mode: acme
    sni: jp1.example.com
users:
  - name: bob
    password: bob-offline-password
`
	require.NoError(t, os.WriteFile(invPath, []byte(yamlContent), 0o600))

	out.Reset()
	errBuf.Reset()
	code = runCLI([]string{"sub", "render", "-f", invPath, "--user", "bob"}, &out, &errBuf)
	require.Equal(t, 0, code, errBuf.String())
	require.Contains(t, out.String(), "tsubasa://bob-offline-password@jp1.example.com:443")
}
