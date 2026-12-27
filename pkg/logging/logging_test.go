package logging_test

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/url"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
)

type sampleTextMarshaler string

func (s sampleTextMarshaler) MarshalText() ([]byte, error) {
	return []byte(s), nil
}

func TestNewRejectsInvalidConfig(t *testing.T) {
	cases := []struct {
		name string
		cfg  logging.Config
	}{
		{
			name: "nil writer",
			cfg: logging.Config{
				Writer: nil,
				Format: logging.FormatJSON,
				Level:  slog.LevelInfo,
			},
		},
		{
			name: "unknown format",
			cfg: logging.Config{
				Writer: &bytes.Buffer{},
				Format: logging.Format("xml"),
				Level:  slog.LevelInfo,
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, _, err := logging.New(tc.cfg)
			require.Error(t, err)
		})
	}
}

func TestResolveFormat(t *testing.T) {
	cases := []struct {
		name      string
		requested logging.Format
		isTTY     bool
		want      logging.Format
		wantErr   bool
	}{
		{name: "auto non-tty selects json", requested: logging.FormatAuto, isTTY: false, want: logging.FormatJSON},
		{name: "auto tty selects pretty", requested: logging.FormatAuto, isTTY: true, want: logging.FormatPretty},
		{name: "explicit json overrides tty", requested: logging.FormatJSON, isTTY: true, want: logging.FormatJSON},
		{name: "explicit pretty overrides non-tty", requested: logging.FormatPretty, isTTY: false, want: logging.FormatPretty},
		{name: "invalid format fails", requested: logging.Format("invalid"), isTTY: false, wantErr: true},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, err := logging.ResolveFormat(tc.requested, tc.isTTY)
			if tc.wantErr {
				require.Error(t, err)
				return
			}
			require.NoError(t, err)
			assert.Equal(t, tc.want, got)
		})
	}
}

func TestParseLevelAndFormat(t *testing.T) {
	levelCases := []struct {
		input   string
		want    slog.Level
		wantErr bool
	}{
		{input: "debug", want: slog.LevelDebug},
		{input: "INFO", want: slog.LevelInfo},
		{input: "warning", want: slog.LevelWarn},
		{input: " warn ", want: slog.LevelWarn},
		{input: "error", want: slog.LevelError},
		{input: "trace", wantErr: true},
		{input: "", wantErr: true},
	}

	for _, tc := range levelCases {
		got, err := logging.ParseLevel(tc.input)
		if tc.wantErr {
			require.Error(t, err, "input=%q", tc.input)
			continue
		}
		require.NoError(t, err, "input=%q", tc.input)
		assert.Equal(t, tc.want, got, "input=%q", tc.input)
	}

	formatCases := []struct {
		input   string
		want    logging.Format
		wantErr bool
	}{
		{input: "auto", want: logging.FormatAuto},
		{input: "JSON", want: logging.FormatJSON},
		{input: " pretty ", want: logging.FormatPretty},
		{input: "unknown", wantErr: true},
	}

	for _, tc := range formatCases {
		got, err := logging.ParseFormat(tc.input)
		if tc.wantErr {
			require.Error(t, err, "input=%q", tc.input)
			continue
		}
		require.NoError(t, err, "input=%q", tc.input)
		assert.Equal(t, tc.want, got, "input=%q", tc.input)
	}
}

func TestIsSensitiveKeyVariants(t *testing.T) {
	cases := []struct {
		key  string
		want bool
	}{
		{key: "psk", want: true},
		{key: "subToken", want: true},
		{key: "accessToken", want: true},
		{key: "nodePassword", want: true},
		{key: "x_api_key", want: true},
		{key: "tls_private_key", want: true},
		{key: "owner_key", want: true},
		{key: "ownerKey", want: true},
		{key: "clientSecret", want: true},
		{key: "via", want: true},
		{key: "node_id", want: false},
		{key: "component", want: false},
		{key: "outbound", want: false},
		{key: "", want: false},
	}

	for _, tc := range cases {
		assert.Equal(t, tc.want, logging.IsSensitiveKey(tc.key), "key=%q", tc.key)
	}
}

func TestJSONOutputRedactsSecretsErrorsGroupsAndPreservesCallerSource(t *testing.T) {
	var buf bytes.Buffer
	logger, _, err := logging.New(logging.Config{
		Writer:    &buf,
		Format:    logging.FormatAuto,
		Level:     slog.LevelInfo,
		AddSource: true,
		Component: "tsubasax-core",
	})
	require.NoError(t, err)

	parsedURL, err := url.Parse("https://alice:url-pass@example.com/sub?token=url-tok")
	require.NoError(t, err)
	dialErr := fmt.Errorf("dial failed: %w", errors.New("connect tsubasa://err-psk@198.51.100.10:15300?via=err-via timeout"))

	logger.Error(
		"handshake failed for tsubasa://msg-psk@198.51.100.10:15300#Tokyo",
		logging.KeyEvent, "handshake_error",
		logging.KeyNodeID, "jp-tokyo-01",
		"psk", "super-secret-psk-32bytes",
		"subToken", "bearer-tok-999",
		"x_api_key", "api-key-val",
		logging.KeyErr, dialErr,
		"url_obj", parsedURL,
		"marshaler", sampleTextMarshaler("tsubasa://marshal-psk@198.51.100.20:443"),
		slog.Group("credentials", slog.String("raw", "group-secret-val")),
	)

	var record map[string]any
	require.NoError(t, json.Unmarshal(buf.Bytes(), &record))

	raw := buf.String()
	for _, leaked := range []string{
		"super-secret-psk-32bytes",
		"bearer-tok-999",
		"api-key-val",
		"url-pass",
		"url-tok",
		"err-psk",
		"err-via",
		"msg-psk",
		"marshal-psk",
		"group-secret-val",
	} {
		assert.NotContains(t, raw, leaked)
	}

	assert.Equal(t, "tsubasax-core", record["component"])
	assert.Equal(t, "jp-tokyo-01", record["node_id"])
	assert.Equal(t, logging.RedactedPlaceholder, record["psk"])
	assert.Equal(t, logging.RedactedPlaceholder, record["subToken"])
	assert.Contains(t, record["msg"], "[REDACTED]@198.51.100.10:15300#Tokyo")
	assert.Contains(t, record["err"], "[REDACTED]@198.51.100.10:15300?via=[REDACTED]")

	src, ok := record["source"].(map[string]any)
	require.True(t, ok, "expected source object in JSON log")
	filePath, _ := src["file"].(string)
	assert.True(t, strings.HasSuffix(filePath, "logging_test.go"), "caller file=%q", filePath)
}

func TestDynamicLevelAndPrettyMode(t *testing.T) {
	var buf bytes.Buffer
	logger, levelVar, err := logging.New(logging.Config{
		Writer:    &buf,
		Format:    logging.FormatPretty,
		Level:     slog.LevelWarn,
		AddSource: false,
		NoColor:   true,
		Component: "tsubasax-node",
	})
	require.NoError(t, err)

	logger.Info("suppressed before raise")
	assert.Empty(t, buf.String())

	levelVar.Set(slog.LevelDebug)
	logger.Debug("visible after raise", "password", "never-print-me")

	out := buf.String()
	assert.Contains(t, out, "visible after raise")
	assert.NotContains(t, out, "never-print-me")
	assert.NotContains(t, out, "\x1b[")
}

func TestRedactURIEdgeCases(t *testing.T) {
	cases := []struct {
		name  string
		input string
		want  string
	}{
		{
			name:  "plain text untouched",
			input: "connected to gateway ops@example.com",
			want:  "connected to gateway ops@example.com",
		},
		{
			name:  "safe url followed by email untouched",
			input: "see https://example.com/docs ops@example.com",
			want:  "see https://example.com/docs ops@example.com",
		},
		{
			name:  "password containing at-sign",
			input: "tsubasa://u:p@ss@198.51.100.10:15300?obfs=quic",
			want:  "tsubasa://[REDACTED]@198.51.100.10:15300?obfs=quic",
		},
		{
			name:  "malformed percent in earlier query still redacts later token",
			input: "https://example.com/sub?note=100%&token=secret123;via=relaypass",
			want:  "https://example.com/sub?note=100%&token=[REDACTED];via=[REDACTED]",
		},
		{
			name:  "multiple embedded uris in one log line",
			input: `dial "tsubasa://psk1@1.1.1.1:443" failed, fallback tsubasa://psk2@2.2.2.2:443?via=v2#东京`,
			want:  `dial "tsubasa://[REDACTED]@1.1.1.1:443" failed, fallback tsubasa://[REDACTED]@2.2.2.2:443?via=[REDACTED]#东京`,
		},
		{
			name:  "safe first uri does not mask second sensitive uri",
			input: "proxy https://a.example via tsubasa://psk@198.51.100.10:15300",
			want:  "proxy https://a.example via tsubasa://[REDACTED]@198.51.100.10:15300",
		},
		{
			name:  "leading non-alpha scheme prefix still redacts",
			input: "1.https://u:p@example.com ...tsubasa://psk@198.51.100.10:443 -tsubasa://psk2@198.51.100.20:443",
			want:  "1.https://[REDACTED]@example.com ...tsubasa://[REDACTED]@198.51.100.10:443 -tsubasa://[REDACTED]@198.51.100.20:443",
		},
		{
			name:  "nested uri inside non-sensitive query value and path",
			input: "https://gw.example.com/proxy?next=tsubasa://psk@198.51.100.10:443?via=relay-pass",
			want:  "https://gw.example.com/proxy?next=tsubasa://[REDACTED]@198.51.100.10:443?via=[REDACTED]",
		},
		{
			name:  "subscription path token redacted",
			input: `Get "https://control.example.com/sub/tsxs_123456_secretvalue?format=base64": dial tcp timeout`,
			want:  `Get "https://control.example.com/sub/[REDACTED]?format=base64": dial tcp timeout`,
		},
		{
			name:  "mesh owner and join and share credentials redacted",
			input: `failed with tsubasa-owner:AbCdEf123456_- and "tsubasa-join:XyZ987654321" plus tsubasa-share:ShArE000111; ok`,
			want:  `failed with tsubasa-owner:[REDACTED] and "tsubasa-join:[REDACTED]" plus tsubasa-share:[REDACTED]; ok`,
		},
		{
			name:  "mesh public net identifier untouched and already redacted idempotent",
			input: `net=tsubasa-net:PublicNetKey123 key=tsubasa-owner:[REDACTED]`,
			want:  `net=tsubasa-net:PublicNetKey123 key=tsubasa-owner:[REDACTED]`,
		},
		{
			name:  "mixed case mesh invite prefix redacted",
			input: `bad invite TSUBASA-JOIN:MixedCaseSecret999`,
			want:  `bad invite TSUBASA-JOIN:[REDACTED]`,
		},
		{
			name:  "lan device txlan_ keys redacted case-insensitively and idempotently",
			input: `auth txlan_AbCd1234567890ef and "TXLAN_Secret99999999" already TxLan_[REDACTED] ok`,
			want:  `auth txlan_[REDACTED] and "TXLAN_[REDACTED]" already TxLan_[REDACTED] ok`,
		},
		{
			name:  "utf8 multi-byte uppercase chars before secrets do not shift redaction offsets",
			input: `İ İstanbul 节点 tsubasa-owner:Utf8OwnerSecret123 和 TXLAN_Utf8LanKey987654`,
			want:  `İ İstanbul 节点 tsubasa-owner:[REDACTED] 和 TXLAN_[REDACTED]`,
		},
		{
			name:  "mesh and lan secrets embedded inside http uri path query and fragment are redacted",
			input: `https://example.com/txlan_PathSecret123/info?line=tsubasa-join:QuerySecret456&x=1#txlan_FragSecret789`,
			want:  `https://example.com/txlan_[REDACTED]/info?line=tsubasa-join:[REDACTED]&x=1#txlan_[REDACTED]`,
		},
		{
			name:  "mesh owner secret in fragment alongside userinfo credential is redacted",
			input: `http://tv:txlan_a@192.168.1.5:7890#tsubasa-owner:FragOwnerSecret`,
			want:  `http://[REDACTED]@192.168.1.5:7890#tsubasa-owner:[REDACTED]`,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := logging.RedactURI(tc.input)
			assert.Equal(t, tc.want, got)
			assert.Equal(t, tc.want, logging.RedactURI(got), "RedactURI must be idempotent")
		})
	}

	assert.True(t, logging.IsSensitiveKey("lan_key"))
	assert.True(t, logging.IsSensitiveKey("lanKey"))
	assert.True(t, logging.IsSensitiveKey("socks_key"))
	assert.True(t, logging.IsSensitiveKey("socksKey"))

	// Verify zero-allocation hot path when no secret or sensitive URI is present.
	plain := "proxy connection established to edge.example.com:443 in 24ms"
	safeURL := "see https://example.com/docs?page=2#intro ops@example.com"
	assert.Equal(t, 0.0, testing.AllocsPerRun(50, func() {
		_ = logging.RedactURI(plain)
		_ = logging.RedactURI(safeURL)
	}))
	assert.Equal(t, 0.0, testing.AllocsPerRun(50, func() {
		_ = logging.IsSensitiveKey("password")
		_ = logging.IsSensitiveKey("component")
		_ = logging.IsSensitiveKey("lan_key")
		_ = logging.IsSensitiveKey("x_api_key")
	}))
}

func TestTypedNilPointersDoNotPanic(t *testing.T) {
	var buf bytes.Buffer
	logger, _, err := logging.New(logging.Config{
		Writer: &buf,
		Format: logging.FormatJSON,
		Level:  slog.LevelInfo,
	})
	require.NoError(t, err)

	var nilURLErr *url.Error
	var nilURL *url.URL
	logger.Info("typed nil values", logging.KeyErr, nilURLErr, "url", nilURL)

	var record map[string]any
	require.NoError(t, json.Unmarshal(buf.Bytes(), &record))
}
