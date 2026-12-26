package ruleset_test

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/ruleset"
)

func TestValidateAndCompileRuleSet(t *testing.T) {
	ctx := context.Background()
	validSRS := compileTestSRS(t, "example.com")
	validSourceJSON := []byte(`{"version":3,"rules":[{"domain_suffix":["example.org","sub.example.net"]}]}`)
	invalidRegexJSON := []byte(`{"version":3,"rules":[{"domain_regex":["[invalid"]}]}`)
	emptyRulesJSON := []byte(`{"version":3,"rules":[]}`)
	clashYAML := []byte("payload:\n  - DOMAIN-SUFFIX,example.com\n")
	plainText := []byte("example.com\nexample.org\n")

	cases := []struct {
		name    string
		data    []byte
		format  string
		wantErr string
	}{
		{name: "binary explicit", data: validSRS, format: ruleset.FormatBinary},
		{name: "binary auto", data: validSRS, format: ""},
		{name: "source explicit", data: validSourceJSON, format: ruleset.FormatSource},
		{name: "source auto", data: validSourceJSON, format: "auto"},
		{name: "empty payload", data: nil, format: "", wantErr: "empty"},
		{name: "unsupported yaml format", data: clashYAML, format: "yaml", wantErr: "unsupported ruleset format"},
		{name: "unsupported text format", data: plainText, format: "text", wantErr: "unsupported ruleset format"},
		{name: "clash yaml rejected on auto", data: clashYAML, format: "", wantErr: "decode srs binary"},
		{name: "plain text rejected on source", data: plainText, format: ruleset.FormatSource, wantErr: "decode sing-box source ruleset json"},
		{name: "invalid regex rejected", data: invalidRegexJSON, format: ruleset.FormatSource, wantErr: "validate source ruleset"},
		{name: "empty rules rejected", data: emptyRulesJSON, format: ruleset.FormatSource, wantErr: "contains no rules"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			compiled, err := ruleset.ValidateAndCompileRuleSet(ctx, tc.data, tc.format)
			if tc.wantErr != "" {
				require.Error(t, err)
				assert.Contains(t, err.Error(), tc.wantErr)
				return
			}
			require.NoError(t, err)
			require.NotEmpty(t, compiled)
			require.NoError(t, ruleset.ValidateSRS(ctx, compiled))
		})
	}
}

func TestInspectRuleSetFile(t *testing.T) {
	dir := t.TempDir()

	domainJSONPath := filepath.Join(dir, "domain.json")
	require.NoError(t, os.WriteFile(domainJSONPath, []byte(`{"version":3,"rules":[{"domain_suffix":["openai.com"]}]}`), 0o600))
	info, err := ruleset.InspectRuleSetFile(domainJSONPath, ruleset.FormatSource)
	require.NoError(t, err)
	assert.True(t, info.HasDomainRule)
	assert.False(t, info.HasIPCIDRRule)

	ipJSON := []byte(`{"version":3,"rules":[{"ip_cidr":["1.1.1.0/24"]}]}`)
	ipSRS, err := ruleset.ValidateAndCompileRuleSet(context.Background(), ipJSON, ruleset.FormatSource)
	require.NoError(t, err)
	ipSRSPath := filepath.Join(dir, "ip.srs")
	require.NoError(t, os.WriteFile(ipSRSPath, ipSRS, 0o600))
	info, err = ruleset.InspectRuleSetFile(ipSRSPath, ruleset.FormatBinary)
	require.NoError(t, err)
	assert.False(t, info.HasDomainRule)
	assert.True(t, info.HasIPCIDRRule)

	mixedJSON := []byte(`{"version":3,"rules":[{"type":"logical","mode":"or","rules":[{"domain":["a.example.com"]},{"ip_cidr":["8.8.8.8/32"]}]}]}`)
	mixedSRS, err := ruleset.ValidateAndCompileRuleSet(context.Background(), mixedJSON, ruleset.FormatSource)
	require.NoError(t, err)
	mixedPath := filepath.Join(dir, "mixed.srs")
	require.NoError(t, os.WriteFile(mixedPath, mixedSRS, 0o600))
	info, err = ruleset.InspectRuleSetFile(mixedPath, "")
	require.NoError(t, err)
	assert.True(t, info.HasDomainRule)
	assert.True(t, info.HasIPCIDRRule)
}

func TestSyncStatusAndDeleteCustomRulesets(t *testing.T) {
	validSRS := compileTestSRS(t, "custom-bin.example")
	validSource := []byte(`{"version":3,"rules":[{"domain_suffix":["custom-src.example"]}]}`)
	validSourceSum := sumHex(validSource)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/bin.srs":
			w.Header().Set("ETag", `"bin-v1"`)
			_, _ = w.Write(validSRS)
		case "/src.json":
			w.Header().Set("ETag", `"src-v1"`)
			_, _ = w.Write(validSource)
		case "/broken.srs":
			w.WriteHeader(http.StatusBadGateway)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	dir := t.TempDir()
	includeBuiltin := false
	resp, err := ruleset.Sync(context.Background(), ruleset.SyncRequest{
		Dir:            dir,
		IncludeBuiltin: &includeBuiltin,
		CustomSources: []ruleset.CustomSourceInput{
			{Tag: "custom-bin", URL: srv.URL + "/bin.srs", Format: ruleset.FormatBinary},
			{Tag: "custom-src", URL: srv.URL + "/src.json", Format: ruleset.FormatSource, SHA256: validSourceSum},
			{Tag: "custom-fail", URL: srv.URL + "/broken.srs", Format: ruleset.FormatBinary},
		},
	}, srv.Client())
	require.NoError(t, err)
	require.Len(t, resp.Rulesets, 3)
	require.Contains(t, resp.Errors, "custom-fail")
	assert.NotContains(t, resp.Errors, "custom-bin")
	assert.NotContains(t, resp.Errors, "custom-src")

	// Compiled .srs files exist for both binary and JSON source rulesets.
	for _, tag := range []string{"custom-bin", "custom-src"} {
		p := filepath.Join(dir, tag+".srs")
		assert.FileExists(t, p)
		raw, rErr := os.ReadFile(p)
		require.NoError(t, rErr)
		require.NoError(t, ruleset.ValidateSRS(context.Background(), raw))
	}

	// Status reads manifest without network calls.
	st, err := ruleset.Status(context.Background(), ruleset.StatusRequest{
		Dir:            dir,
		IncludeBuiltin: &includeBuiltin,
		CustomSources: []ruleset.CustomSourceInput{
			{Tag: "custom-bin", URL: srv.URL + "/bin.srs", Format: ruleset.FormatBinary},
			{Tag: "custom-src", URL: srv.URL + "/src.json", Format: ruleset.FormatSource},
		},
	})
	require.NoError(t, err)
	require.Len(t, st.Rulesets, 2)
	assert.True(t, st.Rulesets[0].Custom)
	assert.Equal(t, ruleset.FormatSource, st.Rulesets[1].Format)

	// Builtin tag cannot be deleted.
	err = ruleset.DeleteCustomFile(dir, ruleset.TagGeositeCN)
	require.Error(t, err)
	assert.Contains(t, err.Error(), "builtin")

	// Custom tag can be deleted cleanly.
	require.NoError(t, ruleset.DeleteCustomFile(dir, "custom-src"))
	assert.NoFileExists(t, filepath.Join(dir, "custom-src.srs"))
}

func TestManagerControlRoutesSyncAndDeleteCustom(t *testing.T) {
	validSource := []byte(`{"version":3,"rules":[{"domain_suffix":["api.custom.example"]}]}`)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/custom.json":
			_, _ = w.Write(validSource)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	dir := t.TempDir()
	mgr, err := ruleset.NewManager(ruleset.Config{
		Dir:        dir,
		Cadence:    ruleset.CadenceManual,
		HTTPClient: srv.Client(),
	})
	require.NoError(t, err)
	_, err = mgr.EnsureBaseline(context.Background())
	require.NoError(t, err)

	routes := mgr.ControlRoutes(nil)
	syncHandler := routes["/tsubasax/rulesets/sync"]
	listHandler := routes["/tsubasax/rulesets"]
	require.NotNil(t, syncHandler)
	require.NotNil(t, listHandler)

	body, err := json.Marshal(map[string]any{
		"custom_sources": []ruleset.CustomSourceInput{
			{Tag: "custom-dev", URL: srv.URL + "/custom.json", Format: ruleset.FormatSource},
		},
		"tags": []string{"custom-dev"},
	})
	require.NoError(t, err)
	req := httptest.NewRequest(http.MethodPost, "/tsubasax/rulesets/sync", bytes.NewReader(body))
	rec := httptest.NewRecorder()
	syncHandler.ServeHTTP(rec, req)
	require.Equal(t, http.StatusOK, rec.Code)

	var syncResp ruleset.SyncResponse
	require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &syncResp))
	assert.Empty(t, syncResp.Errors)
	assert.FileExists(t, filepath.Join(dir, "custom-dev.srs"))

	// Reject deleting builtin via HTTP.
	delBuiltin := httptest.NewRequest(http.MethodDelete, "/tsubasax/rulesets?tag=geosite-cn", nil)
	delRec := httptest.NewRecorder()
	listHandler.ServeHTTP(delRec, delBuiltin)
	assert.Equal(t, http.StatusBadRequest, delRec.Code)

	// Delete custom via HTTP.
	delCustom := httptest.NewRequest(http.MethodDelete, "/tsubasax/rulesets?tag=custom-dev", nil)
	delCustomRec := httptest.NewRecorder()
	listHandler.ServeHTTP(delCustomRec, delCustom)
	require.Equal(t, http.StatusOK, delCustomRec.Code)
	assert.NoFileExists(t, filepath.Join(dir, "custom-dev.srs"))
}

func TestSyncJSONReportsFailureWhenSingleTargetedCustomFails(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusBadGateway)
	}))
	defer srv.Close()

	dir := t.TempDir()
	includeBuiltin := true
	reqRaw, err := json.Marshal(ruleset.SyncRequest{
		Dir:            dir,
		IncludeBuiltin: &includeBuiltin,
		CustomSources: []ruleset.CustomSourceInput{
			{Tag: "custom-bad", URL: srv.URL + "/bad.srs", Format: ruleset.FormatBinary},
		},
		Tags: []string{"custom-bad"},
	})
	require.NoError(t, err)

	out, err := ruleset.SyncJSONWithClient(context.Background(), reqRaw, srv.Client())
	require.Error(t, err)
	assert.Contains(t, err.Error(), "all ruleset updates failed")
	var resp ruleset.SyncResponse
	require.NoError(t, json.Unmarshal(out, &resp))
	assert.Contains(t, resp.Errors, "custom-bad")
}

func TestDeleteCustomDuringInFlightUpdateDoesNotResurrect(t *testing.T) {
	validSRS := compileTestSRS(t, "race.example")
	entered := make(chan struct{})
	release := make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		close(entered)
		<-release
		_, _ = w.Write(validSRS)
	}))
	defer srv.Close()

	dir := t.TempDir()
	mgr, err := ruleset.NewManager(ruleset.Config{
		Dir:        dir,
		Cadence:    ruleset.CadenceManual,
		HTTPClient: srv.Client(),
	})
	require.NoError(t, err)
	_, err = mgr.EnsureBaseline(context.Background())
	require.NoError(t, err)

	require.NoError(t, mgr.UpsertCustomSources([]ruleset.CustomSourceInput{
		{Tag: "custom-race", URL: srv.URL + "/race.srs", Format: ruleset.FormatBinary},
	}))

	updateDone := make(chan error, 1)
	go func() {
		_, uErr := mgr.UpdateOne(context.Background(), "custom-race")
		updateDone <- uErr
	}()

	<-entered
	require.NoError(t, mgr.DeleteCustom("custom-race"))
	close(release)

	updateErr := <-updateDone
	require.Error(t, updateErr)
	assert.Contains(t, updateErr.Error(), "deleted during update")
	assert.NoFileExists(t, filepath.Join(dir, "custom-race.srs"))
	for _, rec := range mgr.Snapshot() {
		assert.NotEqual(t, "custom-race", rec.Tag)
	}
}
