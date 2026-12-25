package ruleset_test

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"

	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/option"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/ruleset"
)

func compileTestSRS(t *testing.T, domains ...string) []byte {
	t.Helper()
	raw, err := ruleset.CompileSRS(option.PlainRuleSet{
		Rules: []option.HeadlessRule{
			{
				Type: C.RuleTypeDefault,
				DefaultOptions: option.DefaultHeadlessRule{
					DomainSuffix: domains,
				},
			},
		},
	})
	require.NoError(t, err)
	return raw
}

func sumHex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func TestManagerColdStartBaselineAndCorruptRecovery(t *testing.T) {
	dir := t.TempDir()
	mgr, err := ruleset.NewManager(ruleset.Config{
		Dir:     dir,
		Cadence: ruleset.CadenceManual,
	})
	require.NoError(t, err)

	records, err := mgr.EnsureBaseline(context.Background())
	require.NoError(t, err)
	require.Len(t, records, 3)

	for _, rec := range records {
		assert.Equal(t, ruleset.OriginBaseline, rec.Origin)
		assert.FileExists(t, rec.Path)
		raw, readErr := os.ReadFile(rec.Path)
		require.NoError(t, readErr)
		require.NoError(t, ruleset.ValidateSRS(context.Background(), raw))
		assert.Equal(t, sumHex(raw), rec.SHA256)
	}

	// Corrupt one local file and verify EnsureBaseline restores a valid baseline.
	cnPath, ok := mgr.Path(ruleset.TagGeositeCN)
	require.True(t, ok)
	require.NoError(t, os.WriteFile(cnPath, []byte("corrupted-not-srs"), 0o600))

	recovered, err := mgr.EnsureBaseline(context.Background())
	require.NoError(t, err)
	require.Len(t, recovered, 3)
	rawCN, err := os.ReadFile(cnPath)
	require.NoError(t, err)
	require.NoError(t, ruleset.ValidateSRS(context.Background(), rawCN))
}

func TestManagerAtomicUpdateValidationAndRollback(t *testing.T) {
	validV2 := compileTestSRS(t, "updated-cn.example", "cn")
	validV2Sum := sumHex(validV2)

	var mode atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/geosite-cn.srs":
			switch mode.Load() {
			case 0:
				w.WriteHeader(http.StatusInternalServerError)
			case 1:
				w.WriteHeader(http.StatusOK)
				_, _ = w.Write([]byte("not-a-valid-srs-binary"))
			case 2:
				if r.Header.Get("If-None-Match") == `"v2"` {
					w.WriteHeader(http.StatusNotModified)
					return
				}
				w.Header().Set("ETag", `"v2"`)
				w.WriteHeader(http.StatusOK)
				_, _ = w.Write(validV2)
			}
		case "/geosite-cn.srs.sha256":
			if mode.Load() == 3 {
				_, _ = w.Write([]byte("0000000000000000000000000000000000000000000000000000000000000000  geosite-cn.srs\n"))
				return
			}
			_, _ = w.Write([]byte(validV2Sum + "  geosite-cn.srs\n"))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	dir := t.TempDir()
	var updatedCount atomic.Int32
	mgr, err := ruleset.NewManager(ruleset.Config{
		Dir:     dir,
		Cadence: ruleset.CadenceWeekly,
		Sources: []ruleset.SourceSpec{
			{
				Tag:       ruleset.TagGeositeCN,
				URL:       srv.URL + "/geosite-cn.srs",
				SHA256URL: srv.URL + "/geosite-cn.srs.sha256",
			},
		},
		HTTPClient: srv.Client(),
		OnUpdated: func(ruleset.Record) {
			updatedCount.Add(1)
		},
	})
	require.NoError(t, err)
	_, err = mgr.EnsureBaseline(context.Background())
	require.NoError(t, err)

	cnPath, ok := mgr.Path(ruleset.TagGeositeCN)
	require.True(t, ok)
	baselineBytes, err := os.ReadFile(cnPath)
	require.NoError(t, err)

	// 1. Remote 500 keeps baseline untouched.
	mode.Store(0)
	_, err = mgr.UpdateOne(context.Background(), ruleset.TagGeositeCN)
	require.Error(t, err)
	afterFail, err := os.ReadFile(cnPath)
	require.NoError(t, err)
	assert.Equal(t, baselineBytes, afterFail)

	// 2. Malformed binary payload rejected without overwriting baseline.
	mode.Store(1)
	_, err = mgr.UpdateOne(context.Background(), ruleset.TagGeositeCN)
	require.Error(t, err)
	afterCorrupt, err := os.ReadFile(cnPath)
	require.NoError(t, err)
	assert.Equal(t, baselineBytes, afterCorrupt)

	// 3. Valid payload with matching SHA-256 replaces atomically.
	mode.Store(2)
	rec, err := mgr.UpdateOne(context.Background(), ruleset.TagGeositeCN)
	require.NoError(t, err)
	assert.Equal(t, ruleset.OriginRemote, rec.Origin)
	assert.Equal(t, validV2Sum, rec.SHA256)
	assert.Equal(t, `"v2"`, rec.ETag)
	assert.Equal(t, int32(1), updatedCount.Load())

	diskBytes, err := os.ReadFile(cnPath)
	require.NoError(t, err)
	assert.Equal(t, validV2, diskBytes)

	// 4. Subsequent fetch sends If-None-Match and handles 304 without rewriting.
	rec304, err := mgr.UpdateOne(context.Background(), ruleset.TagGeositeCN)
	require.NoError(t, err)
	assert.Equal(t, validV2Sum, rec304.SHA256)
	assert.Equal(t, int32(1), updatedCount.Load())

	// 5. Static SHA-256 mismatch rejects update and preserves existing valid file.
	mgrBadHash, err := ruleset.NewManager(ruleset.Config{
		Dir:     dir,
		Cadence: ruleset.CadenceManual,
		Sources: []ruleset.SourceSpec{
			{
				Tag:    ruleset.TagGeositeCN,
				URL:    srv.URL + "/geosite-cn.srs",
				SHA256: "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
			},
		},
		HTTPClient: srv.Client(),
	})
	require.NoError(t, err)
	_, err = mgrBadHash.EnsureBaseline(context.Background())
	require.NoError(t, err)
	// Force fresh 200 by using a new server returning validV2 without matching ETag.
	srvNoETag := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write(validV2)
	}))
	defer srvNoETag.Close()
	mgrBadHash2, err := ruleset.NewManager(ruleset.Config{
		Dir:     dir,
		Cadence: ruleset.CadenceManual,
		Sources: []ruleset.SourceSpec{
			{
				Tag:    ruleset.TagGeositeCN,
				URL:    srvNoETag.URL,
				SHA256: "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
			},
		},
		HTTPClient: srvNoETag.Client(),
	})
	require.NoError(t, err)
	_, err = mgrBadHash2.EnsureBaseline(context.Background())
	require.NoError(t, err)
	_, err = mgrBadHash2.UpdateOne(context.Background(), ruleset.TagGeositeCN)
	require.Error(t, err)
	assert.Contains(t, err.Error(), "sha256 mismatch")

	// Verify no temporary files leaked in the ruleset directory.
	entries, err := os.ReadDir(dir)
	require.NoError(t, err)
	for _, entry := range entries {
		assert.NotContains(t, entry.Name(), ".srs-tmp-")
	}
	assert.FileExists(t, filepath.Join(dir, "manifest.json"))
}

func TestManagerControlRoutesAndCadenceParsing(t *testing.T) {
	for _, raw := range []string{"", "manual", "daily", "weekly", "WEEKLY"} {
		c, err := ruleset.ParseCadence(raw)
		require.NoError(t, err)
		if raw == "manual" {
			assert.Zero(t, c.Interval())
		} else {
			assert.Positive(t, c.Interval())
		}
	}
	_, err := ruleset.ParseCadence("hourly")
	require.Error(t, err)

	v2 := compileTestSRS(t, "fresh.cn")
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write(v2)
	}))
	defer srv.Close()

	mgr, err := ruleset.NewManager(ruleset.Config{
		Dir:     t.TempDir(),
		Cadence: ruleset.CadenceDaily,
		Sources: []ruleset.SourceSpec{
			{Tag: ruleset.TagGeositeCN, URL: srv.URL},
		},
		HTTPClient: srv.Client(),
	})
	require.NoError(t, err)
	_, err = mgr.EnsureBaseline(context.Background())
	require.NoError(t, err)

	routes := mgr.ControlRoutes(nil)
	recList := httptest.NewRecorder()
	routes["/tsubasax/rulesets"].ServeHTTP(recList, httptest.NewRequest(http.MethodGet, "/tsubasax/rulesets", nil))
	assert.Equal(t, http.StatusOK, recList.Code)

	var listBody struct {
		Cadence  ruleset.Cadence  `json:"cadence"`
		Rulesets []ruleset.Record `json:"rulesets"`
	}
	require.NoError(t, json.Unmarshal(recList.Body.Bytes(), &listBody))
	assert.Equal(t, ruleset.CadenceDaily, listBody.Cadence)
	require.Len(t, listBody.Rulesets, 1)
	assert.Equal(t, ruleset.OriginBaseline, listBody.Rulesets[0].Origin)

	recUpd := httptest.NewRecorder()
	routes["/tsubasax/rulesets/update"].ServeHTTP(recUpd, httptest.NewRequest(http.MethodPost, "/tsubasax/rulesets/update?tag=geosite-cn", nil))
	assert.Equal(t, http.StatusOK, recUpd.Code)
	assert.Equal(t, ruleset.OriginRemote, mgr.Snapshot()[0].Origin)

	recNotFound := httptest.NewRecorder()
	routes["/tsubasax/rulesets/update"].ServeHTTP(recNotFound, httptest.NewRequest(http.MethodPost, "/tsubasax/rulesets/update?tag=missing", nil))
	assert.Equal(t, http.StatusNotFound, recNotFound.Code)

	mgr.Start(context.Background())
	require.NoError(t, mgr.Close())
	require.NoError(t, mgr.Close(), "Close must be idempotent")

	// Reject invalid tag characters and plaintext HTTP when using default production HTTP client.
	_, err = ruleset.NewManager(ruleset.Config{
		Dir:     t.TempDir(),
		Sources: []ruleset.SourceSpec{{Tag: "bad:tag"}},
	})
	require.Error(t, err)

	_, err = ruleset.NewManager(ruleset.Config{
		Dir:     t.TempDir(),
		Sources: []ruleset.SourceSpec{{Tag: "ok-tag", URL: "http://example.com/a.srs"}},
	})
	require.Error(t, err)
}
