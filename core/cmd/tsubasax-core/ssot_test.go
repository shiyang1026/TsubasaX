//go:build with_tsubasa

package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/outbound/tsubasa"
	"github.com/shiyang1026/TsubasaX/core/profile"
	"github.com/shiyang1026/TsubasaX/core/ruleset"
)

func TestCLISSOTCommands(t *testing.T) {
	const pinHex = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	uri := "tsubasa://secret@198.51.100.10:443?transport=auto&obfs=tls&sni=edge.example.com&pin=" + pinHex + "#Tokyo-01"

	t.Run("parse-uri and validate-node and format-uri", func(t *testing.T) {
		var stdout, stderr bytes.Buffer
		code := runCLIWithStdin([]string{"parse-uri"}, strings.NewReader(uri), &stdout, &stderr)
		require.Equal(t, 0, code, stderr.String())

		var node tsubasa.Node
		require.NoError(t, json.Unmarshal(stdout.Bytes(), &node))
		assert.Equal(t, "Tokyo-01", node.Name)
		assert.Equal(t, "auto", node.Transport)

		var valOut, valErr bytes.Buffer
		code = runCLIWithStdin([]string{"validate-node"}, bytes.NewReader(stdout.Bytes()), &valOut, &valErr)
		require.Equal(t, 0, code, valErr.String())
		assert.JSONEq(t, stdout.String(), valOut.String())

		var fmtOut, fmtErr bytes.Buffer
		code = runCLIWithStdin([]string{"format-uri"}, bytes.NewReader(stdout.Bytes()), &fmtOut, &fmtErr)
		require.Equal(t, 0, code, fmtErr.String())
		var formatted tsubasa.FormatURIResponse
		require.NoError(t, json.Unmarshal(fmtOut.Bytes(), &formatted))
		assert.Contains(t, formatted.URI, "tsubasa://secret@198.51.100.10:443")
	})

	t.Run("parse-subscription", func(t *testing.T) {
		encoded := base64.StdEncoding.EncodeToString([]byte(uri + "\n"))
		var stdout, stderr bytes.Buffer
		code := runCLIWithStdin([]string{"parse-subscription"}, strings.NewReader(encoded), &stdout, &stderr)
		require.Equal(t, 0, code, stderr.String())

		var resp tsubasa.SubscriptionNodesResponse
		require.NoError(t, json.Unmarshal(stdout.Bytes(), &resp))
		require.Len(t, resp.Nodes, 1)
		assert.Equal(t, "Tokyo-01", resp.Nodes[0].Name)
	})

	t.Run("build-profile and build-delay-probe", func(t *testing.T) {
		reqBody, err := json.Marshal(profile.AppProfileRequest{
			Platform:    profile.AppPlatformWindows,
			InboundMode: "tun",
			Nodes: []profile.AppNodeInput{
				{Name: "Tokyo-01", Server: "198.51.100.10:443", Password: "secret", Transport: "auto", SNI: "edge.example.com", Pin: pinHex},
			},
		})
		require.NoError(t, err)

		var stdout, stderr bytes.Buffer
		code := runCLIWithStdin([]string{"build-profile"}, bytes.NewReader(reqBody), &stdout, &stderr)
		require.Equal(t, 0, code, stderr.String())

		var resp profile.AppProfileResponse
		require.NoError(t, json.Unmarshal(stdout.Bytes(), &resp))
		assert.Equal(t, []string{"198.51.100.10"}, resp.ServerHosts)
		assert.Contains(t, resp.ConfigJSON, `"Tokyo-01::anytls"`)

		probeReq, err := json.Marshal(profile.DelayProbeProfileRequest{
			Platform: profile.AppPlatformWindows,
			Nodes: []profile.AppNodeInput{
				{Name: "Tokyo-01", Server: "198.51.100.10:443", Password: "secret", Transport: "auto"},
			},
			ControlAddr: "127.0.0.1:0",
			BearerToken: "token-123",
		})
		require.NoError(t, err)

		var probeOut, probeErr bytes.Buffer
		code = runCLIWithStdin([]string{"build-delay-probe"}, bytes.NewReader(probeReq), &probeOut, &probeErr)
		require.Equal(t, 0, code, probeErr.String())
		var probeResp profile.AppProfileResponse
		require.NoError(t, json.Unmarshal(probeOut.Bytes(), &probeResp))
		assert.Equal(t, []string{"198.51.100.10"}, probeResp.ServerHosts)
		assert.Contains(t, probeResp.ConfigJSON, `"inbounds":[]`)
		assert.Contains(t, probeResp.ConfigJSON, `"Tokyo-01::anytls"`)
	})

	t.Run("ruleset-status and ruleset-delete", func(t *testing.T) {
		dir := t.TempDir()
		customFile := filepath.Join(dir, "custom-list.srs")
		compiled, err := ruleset.ValidateAndCompileRuleSet(t.Context(), []byte(`{"version":3,"rules":[{"domain":["example.com"]}]}`), ruleset.FormatSource)
		require.NoError(t, err)
		require.NoError(t, os.WriteFile(customFile, compiled, 0o600))

		includeBuiltin := false
		statusReq, err := json.Marshal(ruleset.StatusRequest{
			Dir:            dir,
			IncludeBuiltin: &includeBuiltin,
			CustomSources: []ruleset.CustomSourceInput{
				{Tag: "custom-list", URL: "https://example.com/list.srs", Format: "binary"},
			},
		})
		require.NoError(t, err)

		var stdout, stderr bytes.Buffer
		code := runCLIWithStdin([]string{"ruleset-status"}, bytes.NewReader(statusReq), &stdout, &stderr)
		require.Equal(t, 0, code, stderr.String())
		var stResp ruleset.StatusResponse
		require.NoError(t, json.Unmarshal(stdout.Bytes(), &stResp))
		require.Len(t, stResp.Rulesets, 1)
		assert.Equal(t, "custom-list", stResp.Rulesets[0].Tag)
		assert.NotEmpty(t, stResp.Rulesets[0].SHA256)

		delReq, err := json.Marshal(ruleset.DeleteRequest{Dir: dir, Tag: "custom-list"})
		require.NoError(t, err)
		stdout.Reset()
		stderr.Reset()
		code = runCLIWithStdin([]string{"ruleset-delete"}, bytes.NewReader(delReq), &stdout, &stderr)
		require.Equal(t, 0, code, stderr.String())
		assert.NoFileExists(t, customFile)

		delBuiltinReq, err := json.Marshal(ruleset.DeleteRequest{Dir: dir, Tag: ruleset.TagGeositeCN})
		require.NoError(t, err)
		stdout.Reset()
		stderr.Reset()
		assert.Equal(t, 1, runCLIWithStdin([]string{"ruleset-delete"}, bytes.NewReader(delBuiltinReq), &stdout, &stderr))
	})

	t.Run("export-backup and validate-backup", func(t *testing.T) {
		exportReq, err := json.Marshal(profile.ExportBackupRequest{
			Mode: profile.BackupExportModeRedacted,
			Backup: profile.ConfigBackup{
				SourcePlatform: profile.AppPlatformMacOS,
				ManualNodes: []profile.AppNodeInput{
					{Name: "Tokyo-01", Server: "198.51.100.10:443", Password: "secret"},
				},
			},
		})
		require.NoError(t, err)

		var stdout, stderr bytes.Buffer
		code := runCLIWithStdin([]string{"export-backup"}, bytes.NewReader(exportReq), &stdout, &stderr)
		require.Equal(t, 0, code, stderr.String())
		assert.NotContains(t, stdout.String(), "secret")

		var valOut, valErr bytes.Buffer
		code = runCLIWithStdin([]string{"validate-backup"}, bytes.NewReader(stdout.Bytes()), &valOut, &valErr)
		require.Equal(t, 0, code, valErr.String())
		var valRes profile.BackupValidationResult
		require.NoError(t, json.Unmarshal(valOut.Bytes(), &valRes))
		assert.True(t, valRes.Valid)
		assert.True(t, valRes.Redacted)
		assert.Equal(t, 1, valRes.Summary.ManualNodeCount)

		// Reject unsupported future schema_version
		valOut.Reset()
		valErr.Reset()
		assert.Equal(t, 1, runCLIWithStdin([]string{"validate-backup"}, strings.NewReader(`{"schema_version":999}`), &valOut, &valErr))
	})

	t.Run("invalid inputs return non-zero", func(t *testing.T) {
		var stdout, stderr bytes.Buffer
		assert.Equal(t, 1, runCLIWithStdin([]string{"parse-uri"}, strings.NewReader("vmess://bad"), &stdout, &stderr))
		assert.Equal(t, 1, runCLIWithStdin([]string{"build-profile"}, strings.NewReader("{bad"), &stdout, &stderr))
		assert.Equal(t, 2, runCLIWithStdin([]string{"parse-uri", "extra-arg"}, strings.NewReader(uri), &stdout, &stderr))
	})
}
