package tsubasa_test

import (
	"encoding/base64"
	"encoding/json"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/outbound/tsubasa"
)

func TestSSOTURISubscriptionValidateAndFormatJSON(t *testing.T) {
	const rawPin = "SHA-256:01:23:45:67:89:ab:cd:ef:0123456789abcdef0123456789abcdef0123456789abcdef"
	const normPin = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

	uri := "tsubasa://my-secret@edge.example.com:443?transport=auto&obfs=tls&sni=edge.example.com&pin=" + rawPin + "#Tokyo-01"

	parsedJSON, err := tsubasa.ParseURIJSON(uri)
	require.NoError(t, err)

	var node tsubasa.Node
	require.NoError(t, json.Unmarshal(parsedJSON, &node))
	assert.Equal(t, "Tokyo-01", node.Name)
	assert.Equal(t, "edge.example.com:443", node.Server)
	assert.Equal(t, "my-secret", node.Password)
	assert.Equal(t, "auto", node.Transport)
	assert.True(t, node.Obfs)
	assert.Equal(t, "", node.ObfsPrefix)
	assert.Equal(t, "edge.example.com", node.SNI)
	assert.Equal(t, normPin, node.Pin)

	validatedJSON, err := tsubasa.ValidateNodeJSON(parsedJSON)
	require.NoError(t, err)
	var validated tsubasa.Node
	require.NoError(t, json.Unmarshal(validatedJSON, &validated))
	assert.Equal(t, node, validated)

	formattedJSON, err := tsubasa.FormatURIJSON(parsedJSON)
	require.NoError(t, err)
	var formatted tsubasa.FormatURIResponse
	require.NoError(t, json.Unmarshal(formattedJSON, &formatted))
	reparsed, err := tsubasa.ParseURI(formatted.URI)
	require.NoError(t, err)
	assert.Equal(t, node, reparsed)

	subBody := base64.StdEncoding.EncodeToString([]byte(uri + "\n"))
	subJSON, err := tsubasa.ParseSubscriptionJSON([]byte(subBody))
	require.NoError(t, err)
	var subResp tsubasa.SubscriptionNodesResponse
	require.NoError(t, json.Unmarshal(subJSON, &subResp))
	require.Len(t, subResp.Nodes, 1)
	assert.Equal(t, node, subResp.Nodes[0])

	// Reject incompatible look + transport combination in ValidateNodeJSON.
	_, err = tsubasa.ValidateNodeJSON([]byte(`{
		"name": "bad-look",
		"server": "198.51.100.1:443",
		"password": "secret",
		"transport": "tcp",
		"look": "tls",
		"sni": "cdn.example.com"
	}`))
	require.Error(t, err)

	// Reject malformed JSON.
	_, err = tsubasa.FormatURIJSON([]byte(`{not-json`))
	require.Error(t, err)

	// ValidateNodeJSON normalizes and preserves also entries for udp/faketcp-auto and rejects invalid combos.
	alsoJSON, err := tsubasa.ValidateNodeJSON([]byte(`{
		"name": "multi-entry",
		"server": "198.51.100.1:15300",
		"password": "secret",
		"transport": "udp",
		"also": " 2001:0db8::1 , 198.51.100.2:443 "
	}`))
	require.NoError(t, err)
	var alsoNode tsubasa.Node
	require.NoError(t, json.Unmarshal(alsoJSON, &alsoNode))
	assert.Equal(t, "2001:db8::1,198.51.100.2:443", alsoNode.Also)

	_, err = tsubasa.ValidateNodeJSON([]byte(`{
		"name": "bad-also-via",
		"server": "198.51.100.1:15300",
		"password": "secret",
		"transport": "udp",
		"via": "hop",
		"also": "198.51.100.2"
	}`))
	require.Error(t, err)

	// ValidateNodeJSON preserves auto ("") and explicit ("none", "tls") obfs_prefix overrides.
	for _, prefix := range []string{"", "none", "tls"} {
		raw, valErr := tsubasa.ValidateNodeJSON([]byte(`{
			"name": "obfs-prefix",
			"server": "198.51.100.1:15300",
			"password": "secret",
			"transport": "udp",
			"obfs": true,
			"obfs_prefix": "` + prefix + `"
		}`))
		require.NoError(t, valErr)
		var out tsubasa.Node
		require.NoError(t, json.Unmarshal(raw, &out))
		assert.True(t, out.Obfs)
		assert.Equal(t, prefix, out.ObfsPrefix)
	}

	// ValidateNodeJSON supports hello="browser" with look, clears hello without look, and rejects unknown values.
	helloJSON, err := tsubasa.ValidateNodeJSON([]byte(`{
		"name": "quic-browser",
		"server": "198.51.100.1:443",
		"password": "secret",
		"transport": "udp",
		"look": "quic",
		"sni": "www.example.com",
		"hello": "BROWSER"
	}`))
	require.NoError(t, err)
	var helloNode tsubasa.Node
	require.NoError(t, json.Unmarshal(helloJSON, &helloNode))
	assert.Equal(t, "browser", helloNode.Hello)

	fmtHelloJSON, err := tsubasa.FormatURIJSON(helloJSON)
	require.NoError(t, err)
	var fmtHello tsubasa.FormatURIResponse
	require.NoError(t, json.Unmarshal(fmtHelloJSON, &fmtHello))
	assert.Contains(t, fmtHello.URI, "hello=browser")

	noLookHelloJSON, err := tsubasa.ValidateNodeJSON([]byte(`{
		"name": "no-look",
		"server": "198.51.100.1:15300",
		"password": "secret",
		"transport": "udp",
		"hello": "browser"
	}`))
	require.NoError(t, err)
	var noLookNode tsubasa.Node
	require.NoError(t, json.Unmarshal(noLookHelloJSON, &noLookNode))
	assert.Empty(t, noLookNode.Hello)

	_, err = tsubasa.ValidateNodeJSON([]byte(`{
		"name": "bad-hello",
		"server": "198.51.100.1:443",
		"password": "secret",
		"transport": "udp",
		"look": "quic",
		"sni": "www.example.com",
		"hello": "firefox"
	}`))
	require.Error(t, err)

	// ValidateNodeJSON and FormatURIJSON permit empty sni for look=quic and look=tls and omit sni from formatted URI.
	autoSiteJSON, err := tsubasa.ValidateNodeJSON([]byte(`{
		"name": "quic-auto-site",
		"server": "198.51.100.1:443",
		"password": "secret",
		"transport": "udp",
		"look": "quic",
		"hello": "browser"
	}`))
	require.NoError(t, err)
	var autoSiteNode tsubasa.Node
	require.NoError(t, json.Unmarshal(autoSiteJSON, &autoSiteNode))
	assert.Equal(t, "quic", autoSiteNode.Look)
	assert.Empty(t, autoSiteNode.SNI)
	assert.Equal(t, "browser", autoSiteNode.Hello)

	fmtAutoSiteJSON, err := tsubasa.FormatURIJSON(autoSiteJSON)
	require.NoError(t, err)
	var fmtAutoSite tsubasa.FormatURIResponse
	require.NoError(t, json.Unmarshal(fmtAutoSiteJSON, &fmtAutoSite))
	assert.Contains(t, fmtAutoSite.URI, "look=quic")
	assert.Contains(t, fmtAutoSite.URI, "hello=browser")
	assert.NotContains(t, fmtAutoSite.URI, "sni=")

	tlsAutoSiteJSON, err := tsubasa.ValidateNodeJSON([]byte(`{
		"name": "tls-auto-site",
		"server": "198.51.100.2:443",
		"password": "secret",
		"transport": "faketcp",
		"look": "tls"
	}`))
	require.NoError(t, err)
	var tlsAutoSiteNode tsubasa.Node
	require.NoError(t, json.Unmarshal(tlsAutoSiteJSON, &tlsAutoSiteNode))
	assert.Equal(t, "tls", tlsAutoSiteNode.Look)
	assert.Empty(t, tlsAutoSiteNode.SNI)
}
