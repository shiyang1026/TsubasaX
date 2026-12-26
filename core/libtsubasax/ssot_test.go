//go:build with_tsubasa

package libtsubasax

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/engine"
	"github.com/shiyang1026/TsubasaX/core/outbound/tsubasa"
	"github.com/shiyang1026/TsubasaX/core/profile"
	"github.com/shiyang1026/TsubasaX/core/ruleset"
)

func TestLibtsubasaxSSOTExports(t *testing.T) {
	const pskHex = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	uri := "tsubasa://secret@198.51.100.10:443?transport=auto&obfs=tls&sni=edge.example.com&pin=" + pskHex + "#Tokyo"

	nodeJSON, err := ParseTsubasaURIJSON(uri)
	require.NoError(t, err)

	var node tsubasa.Node
	require.NoError(t, json.Unmarshal([]byte(nodeJSON), &node))
	assert.Equal(t, "Tokyo", node.Name)
	assert.Equal(t, "auto", node.Transport)

	validatedJSON, err := ValidateTsubasaNodeJSON(nodeJSON)
	require.NoError(t, err)
	assert.JSONEq(t, nodeJSON, validatedJSON)

	formattedJSON, err := FormatTsubasaURIJSON(nodeJSON)
	require.NoError(t, err)
	var formatted tsubasa.FormatURIResponse
	require.NoError(t, json.Unmarshal([]byte(formattedJSON), &formatted))
	assert.Contains(t, formatted.URI, "tsubasa://secret@198.51.100.10:443")

	subJSON, err := ParseTsubasaSubscriptionJSON([]byte(uri + "\n"))
	require.NoError(t, err)
	var subResp tsubasa.SubscriptionNodesResponse
	require.NoError(t, json.Unmarshal([]byte(subJSON), &subResp))
	require.Len(t, subResp.Nodes, 1)
	assert.Equal(t, "Tokyo", subResp.Nodes[0].Name)

	reqJSON, err := json.Marshal(profile.AppProfileRequest{
		Platform: profile.AppPlatformIOS,
		Nodes: []profile.AppNodeInput{
			{
				Name:      "Tokyo",
				Server:    "198.51.100.10:443",
				Password:  "secret",
				PSK:       pskHex,
				Transport: "auto",
				SNI:       "edge.example.com",
				Pin:       pskHex,
			},
		},
	})
	require.NoError(t, err)

	profileOut, err := BuildCoreProfileJSON(string(reqJSON))
	require.NoError(t, err)
	var profileResp profile.AppProfileResponse
	require.NoError(t, json.Unmarshal([]byte(profileOut), &profileResp))
	assert.Equal(t, []string{"198.51.100.10"}, profileResp.ServerHosts)
	assert.Contains(t, profileResp.ConfigJSON, `"Tokyo::anytls"`)

	probeReqJSON, err := json.Marshal(profile.DelayProbeProfileRequest{
		Platform: profile.AppPlatformIOS,
		Nodes: []profile.AppNodeInput{
			{Name: "Tokyo", Server: "198.51.100.10:443", Password: "secret", PSK: pskHex, Transport: "auto"},
		},
		ControlAddr: "",
	})
	require.NoError(t, err)
	probeOut, err := BuildDelayProbeProfileJSON(string(probeReqJSON))
	require.NoError(t, err)
	var probeResp profile.AppProfileResponse
	require.NoError(t, json.Unmarshal([]byte(probeOut), &probeResp))
	assert.Equal(t, []string{"198.51.100.10"}, probeResp.ServerHosts)
	assert.Contains(t, probeResp.ConfigJSON, `"inbounds":[]`)
	assert.Contains(t, probeResp.ConfigJSON, `"Tokyo::anytls"`)

	// Verify iOS offline delay probe profile runs in-process without PlatformInterface or TCP listener.
	require.NoError(t, Setup(&SetupOptions{
		BasePath:    t.TempDir(),
		WorkingPath: t.TempDir(),
		TempPath:    t.TempDir(),
	}))
	svc, err := NewService(probeResp.ConfigJSON, nil)
	require.NoError(t, err)
	require.NoError(t, svc.Start())
	defer func() { _ = svc.Close() }()

	tryRaw, err := svc.TryRuleJSON("example.com", "", "tcp", "", 443)
	require.NoError(t, err)
	var tryRes engine.RuleTryResult
	require.NoError(t, json.Unmarshal(tryRaw, &tryRes))
	assert.Equal(t, profile.OutboundDirect, tryRes.Outbound)

	dnsRaw, err := svc.DNSDecisionsJSON(16)
	require.NoError(t, err)
	var dnsSnap engine.DNSDecisionsSnapshot
	require.NoError(t, json.Unmarshal(dnsRaw, &dnsSnap))
	assert.Greater(t, dnsSnap.Capacity, 0)

	closeRaw, err := svc.CloseMatchingConnectionsJSON(`{"kind":"DOMAIN-SUFFIX","pattern":"example.com"}`)
	require.NoError(t, err)
	var closeRes engine.CloseConnectionsResult
	require.NoError(t, json.Unmarshal(closeRaw, &closeRes))
	assert.Equal(t, 0, closeRes.Closed)
	assert.NotNil(t, closeRes.ClosedIDs)

	// Custom ruleset validation/compilation and deletion.
	compiled, err := ValidateAndCompileRuleSet([]byte(`{"version":3,"rules":[{"domain_suffix":["ads.example"]}]}`), ruleset.FormatSource)
	require.NoError(t, err)
	require.NoError(t, ValidateSRS(compiled))
	_, err = ValidateAndCompileRuleSet([]byte("payload:\n  - DOMAIN,a.com\n"), "yaml")
	require.Error(t, err)

	rsDir := t.TempDir()
	customPath := filepath.Join(rsDir, "custom-ads.srs")
	require.NoError(t, os.WriteFile(customPath, compiled, 0o600))
	require.NoError(t, DeleteCustomRuleset(rsDir, "custom-ads"))
	assert.NoFileExists(t, customPath)
	require.Error(t, DeleteCustomRuleset(rsDir, ruleset.TagGeositeCN))

	// Backup export (redacted) & validation.
	backupReq, err := json.Marshal(profile.ExportBackupRequest{
		Mode: profile.BackupExportModeRedacted,
		Backup: profile.ConfigBackup{
			SourcePlatform: profile.AppPlatformIOS,
			ManualNodes: []profile.AppNodeInput{
				{Name: "Tokyo", Server: "198.51.100.10:443", Password: "secret", PSK: pskHex},
			},
			Subscriptions: []profile.BackupSubscription{
				{Name: "Main", URL: "https://panel.example.com/sub/my-secret-token"},
			},
		},
	})
	require.NoError(t, err)
	exported, err := ExportConfigBackupJSON(string(backupReq))
	require.NoError(t, err)
	assert.NotContains(t, exported, "my-secret-token")
	assert.NotContains(t, exported, pskHex)

	validatedBackup, err := ValidateConfigBackupJSON(exported)
	require.NoError(t, err)
	var valRes profile.BackupValidationResult
	require.NoError(t, json.Unmarshal([]byte(validatedBackup), &valRes))
	assert.True(t, valRes.Valid)
	assert.True(t, valRes.Redacted)
	assert.Equal(t, 1, valRes.Summary.ManualNodeCount)
}
