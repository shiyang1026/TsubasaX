//go:build with_tsubasa

package libtsubasax

import (
	"encoding/json"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/outbound/tsubasa"
	"github.com/shiyang1026/TsubasaX/core/profile"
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
		Platform: profile.AppPlatformMacOS,
		Nodes: []profile.AppNodeInput{
			{Name: "Tokyo", Server: "198.51.100.10:443", Password: "secret", PSK: pskHex, Transport: "auto"},
		},
		ControlAddr: "127.0.0.1:0",
	})
	require.NoError(t, err)
	probeOut, err := BuildDelayProbeProfileJSON(string(probeReqJSON))
	require.NoError(t, err)
	var probeResp profile.AppProfileResponse
	require.NoError(t, json.Unmarshal([]byte(probeOut), &probeResp))
	assert.Equal(t, []string{"198.51.100.10"}, probeResp.ServerHosts)
	assert.Contains(t, probeResp.ConfigJSON, `"inbounds":[]`)
}
