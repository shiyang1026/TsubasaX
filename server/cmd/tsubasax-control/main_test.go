package main

import (
	"bytes"
	"encoding/json"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/server/internal/control/service"
)

func TestControlCLITokenAndVersion(t *testing.T) {
	stateFile := filepath.Join(t.TempDir(), "state.json")

	var out, errBuf bytes.Buffer
	code := runCLI([]string{"version", "--json"}, &out, &errBuf)
	require.Equal(t, 0, code)
	require.Contains(t, out.String(), `"component": "tsubasax-control"`)

	out.Reset()
	errBuf.Reset()
	code = runCLI([]string{"token", "create", "--state-file", stateFile, "--name", "ops-admin", "--role", "admin", "--json"}, &out, &errBuf)
	require.Equal(t, 0, code, errBuf.String())
	var created service.CreatedAPIToken
	require.NoError(t, json.Unmarshal(out.Bytes(), &created))
	require.NotEmpty(t, created.Plaintext)
	require.NotEmpty(t, created.Token.ID)

	out.Reset()
	errBuf.Reset()
	code = runCLI([]string{"token", "list", "--state-file", stateFile, "--json"}, &out, &errBuf)
	require.Equal(t, 0, code, errBuf.String())
	require.Contains(t, out.String(), created.Token.ID)
	require.NotContains(t, out.String(), created.Plaintext)

	out.Reset()
	errBuf.Reset()
	code = runCLI([]string{"token", "revoke", "--state-file", stateFile, created.Token.ID}, &out, &errBuf)
	require.Equal(t, 0, code, errBuf.String())

	// Partial TLS flags must fail fast rather than silently falling back to plaintext HTTP.
	out.Reset()
	errBuf.Reset()
	code = runCLI([]string{"serve", "--state-file", stateFile, "--tls-cert", "/tmp/cert.pem"}, &out, &errBuf)
	require.Equal(t, 2, code)
	require.Contains(t, errBuf.String(), "both --tls-cert and --tls-key")
}
