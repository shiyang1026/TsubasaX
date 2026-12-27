package profile_test

import (
	"encoding/json"
	"math"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/profile"
)

func TestExportAndValidateConfigBackupModes(t *testing.T) {
	const pskHex = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

	input := profile.ConfigBackup{
		SourcePlatform: profile.AppPlatformWindows,
		AppVersion:     "0.2.0",
		ManualNodes: []profile.AppNodeInput{
			{
				Name:       "JP-UDP",
				Server:     "198.51.100.10:15300",
				Password:   "super-secret-pw",
				PSK:        pskHex,
				Transport:  "udp",
				Obfs:       false,
				ObfsPrefix: "",
				Look:       "quic",
				Hello:      "browser",
				SNI:        "edge.example.com",
				Also:       []string{"2001:db8::1", "198.51.100.11:8443"},
				Protocol: &profile.AppProtocolOptions{
					Paths:          new(2),
					MaxRate:        "50M",
					HTTP3Downgrade: new(true),
					Rests:          new(true),
				},
			},
		},
		Subscriptions: []profile.BackupSubscription{
			{
				Name:    "Control Sub",
				URL:     "https://user:pass@panel.example.com/sub/secret-token-xyz?token=abc&format=uri",
				Cadence: "daily",
			},
		},
		UserRules: []profile.BackupUserRule{
			makeBackupRule("DOMAIN-SUFFIX", "internal.example", profile.OutboundDirect, "office"),
		},
		CustomGroups: []profile.AppCustomGroup{
			{
				Tag:       "Streaming",
				Type:      "urltest",
				Outbounds: []string{"JP-UDP"},
				Interval:  "3m",
				Tolerance: 50,
			},
		},
		CustomRuleSets: []profile.AppCustomRuleSet{
			{
				Tag:      "custom-ads",
				URL:      "https://rules.example.com/ads.srs",
				Format:   "binary",
				Reject:   true,
				Outbound: "",
			},
		},
		SelectedMembers: map[string]string{
			profile.GroupDefault: "JP-UDP",
		},
		Settings: profile.BackupCoreSettings{
			OutboundMode:   "rule",
			RulesetCadence: "weekly",
			URLTestURL:     profile.DefaultURLTest,
			LogLevel:       "info",
			MixedPort:      7890,
			AllowLAN:       true,
			DNS: profile.AppDNSInput{
				RemoteProtocol:  "doh",
				RemoteServer:    "1.1.1.1",
				DirectProtocol:  "udp",
				DirectServer:    "223.5.5.5",
				BootstrapServer: "114.114.114.114",
			},
			ProtocolDefaults: &profile.AppProtocolOptions{
				Paths:          new(2),
				MaxRate:        "100M",
				HTTP3Downgrade: new(true),
			},
		},
	}

	// Default mode is redacted: node secrets stripped, subscription URL secrets redacted.
	redactedJSON, err := profile.ExportConfigBackupJSON(mustMarshalJSON(t, profile.ExportBackupRequest{
		Backup: input,
	}))
	require.NoError(t, err)
	assert.NotContains(t, string(redactedJSON), "super-secret-pw")
	assert.NotContains(t, string(redactedJSON), pskHex)
	assert.NotContains(t, string(redactedJSON), "secret-token-xyz")
	assert.NotContains(t, string(redactedJSON), "user:pass")
	assert.NotContains(t, string(redactedJSON), "token=abc")
	assert.Contains(t, string(redactedJSON), "/sub/REDACTED")
	assert.Contains(t, string(redactedJSON), "token=REDACTED")
	assert.Contains(t, string(redactedJSON), "format=uri")

	// Validate redacted backup produces preview summary and warnings.
	valRaw, err := profile.ValidateConfigBackupJSON(redactedJSON)
	require.NoError(t, err)
	var valRes profile.BackupValidationResult
	require.NoError(t, json.Unmarshal(valRaw, &valRes))
	assert.True(t, valRes.Valid)
	assert.Equal(t, profile.CurrentBackupSchemaVersion, valRes.SchemaVersion)
	assert.False(t, valRes.Migrated)
	assert.True(t, valRes.Redacted)
	assert.Equal(t, 1, valRes.Summary.ManualNodeCount)
	assert.Equal(t, 1, valRes.Summary.NodesMissingCredentials)
	assert.Equal(t, 1, valRes.Summary.SubscriptionCount)
	assert.Equal(t, 1, valRes.Summary.SubscriptionsRedacted)
	assert.Equal(t, 1, valRes.Summary.UserRuleCount)
	assert.Equal(t, 1, valRes.Summary.CustomGroupCount)
	assert.Equal(t, 1, valRes.Summary.CustomRuleSetCount)
	assert.Len(t, valRes.Warnings, 2)

	// Export with credentials preserves secrets verbatim.
	fullJSON, err := profile.ExportConfigBackupJSON(mustMarshalJSON(t, profile.ExportBackupRequest{
		Mode:   profile.BackupExportModeWithCredentials,
		Backup: input,
	}))
	require.NoError(t, err)
	assert.Contains(t, string(fullJSON), "super-secret-pw")
	assert.Contains(t, string(fullJSON), pskHex)
	assert.Contains(t, string(fullJSON), "secret-token-xyz")

	fullValRaw, err := profile.ValidateConfigBackupJSON(fullJSON)
	require.NoError(t, err)
	var fullVal profile.BackupValidationResult
	require.NoError(t, json.Unmarshal(fullValRaw, &fullVal))
	assert.True(t, fullVal.Valid)
	assert.False(t, fullVal.Redacted)
	assert.Zero(t, fullVal.Summary.NodesMissingCredentials)
	assert.Zero(t, fullVal.Summary.SubscriptionsRedacted)
	assert.Empty(t, fullVal.Warnings)
}

func TestValidateConfigBackupRejectsInvalidInputs(t *testing.T) {
	cases := []struct {
		name    string
		backup  profile.ConfigBackup
		wantErr string
	}{
		{
			name:    "missing schema version",
			backup:  profile.ConfigBackup{},
			wantErr: "schema_version",
		},
		{
			name:    "unsupported future schema version",
			backup:  profile.ConfigBackup{SchemaVersion: profile.CurrentBackupSchemaVersion + 1},
			wantErr: "unsupported backup schema_version",
		},
		{
			name: "also incompatible with auto transport",
			backup: profile.ConfigBackup{
				SchemaVersion: 1,
				ManualNodes: []profile.AppNodeInput{
					{Name: "BadAlso", Server: "1.2.3.4:443", Transport: "auto", Also: []string{"2.3.4.5"}},
				},
			},
			wantErr: "also requires transport udp or faketcp-auto",
		},
		{
			name: "invalid domain regex",
			backup: profile.ConfigBackup{
				SchemaVersion: 1,
				UserRules: []profile.BackupUserRule{
					makeBackupRule("DOMAIN-REGEX", "[bad", profile.OutboundDirect, ""),
				},
			},
			wantErr: "invalid domain_regex",
		},
		{
			name: "builtin tag in custom rule sets",
			backup: profile.ConfigBackup{
				SchemaVersion: 1,
				CustomRuleSets: []profile.AppCustomRuleSet{
					{Tag: "geosite-cn", URL: "https://example.com/cn.srs", Outbound: profile.OutboundDirect},
				},
			},
			wantErr: "conflicts with builtin ruleset",
		},
		{
			name: "unsupported ruleset format",
			backup: profile.ConfigBackup{
				SchemaVersion: 1,
				CustomRuleSets: []profile.AppCustomRuleSet{
					{Tag: "yaml-rs", URL: "https://example.com/list.yaml", Format: "yaml", Outbound: profile.OutboundDirect},
				},
			},
			wantErr: "unsupported ruleset format",
		},
		{
			name: "invalid bootstrap server",
			backup: profile.ConfigBackup{
				SchemaVersion: 1,
				Settings: profile.BackupCoreSettings{
					DNS: profile.AppDNSInput{BootstrapServer: "not-an-ip"},
				},
			},
			wantErr: "bootstrap_server",
		},
		{
			name: "node rests true without look",
			backup: profile.ConfigBackup{
				SchemaVersion: 1,
				ManualNodes: []profile.AppNodeInput{
					{
						Name:      "NoLook",
						Server:    "1.2.3.4:443",
						Transport: "udp",
						Protocol:  &profile.AppProtocolOptions{Rests: new(true)},
					},
				},
			},
			wantErr: "rests requires look=quic",
		},
		{
			name: "invalid max_rate missing unit",
			backup: profile.ConfigBackup{
				SchemaVersion: 1,
				Settings: profile.BackupCoreSettings{
					ProtocolDefaults: &profile.AppProtocolOptions{MaxRate: "100"},
				},
			},
			wantErr: "max_rate",
		},
		{
			name: "invalid fec_residual_target NaN",
			backup: profile.ConfigBackup{
				SchemaVersion: 1,
				Settings: profile.BackupCoreSettings{
					ProtocolDefaults: &profile.AppProtocolOptions{FECResidualTarget: new(math.NaN())},
				},
			},
			wantErr: "fec_residual_target",
		},
		{
			name: "unsupported node hello",
			backup: profile.ConfigBackup{
				SchemaVersion: 1,
				ManualNodes: []profile.AppNodeInput{
					{
						Name:      "BadHello",
						Server:    "1.2.3.4:443",
						Transport: "udp",
						Look:      "quic",
						SNI:       "edge.example.com",
						Hello:     "chrome",
					},
				},
			},
			wantErr: "unsupported hello",
		},
		{
			name: "invalid node ip",
			backup: profile.ConfigBackup{
				SchemaVersion: 1,
				ManualNodes: []profile.AppNodeInput{
					{
						Name:   "BadIP",
						Server: "1.2.3.4:15300",
						IP:     "10.9.0.5",
					},
				},
			},
			wantErr: "invalid ip",
		},
		{
			name: "invalid protocol autotune",
			backup: profile.ConfigBackup{
				SchemaVersion: 1,
				Settings: profile.BackupCoreSettings{
					ProtocolDefaults: &profile.AppProtocolOptions{Autotune: "not-a-duration"},
				},
			},
			wantErr: "invalid autotune",
		},
		{
			name: "custom group with empty outbounds",
			backup: profile.ConfigBackup{
				SchemaVersion: 1,
				CustomGroups: []profile.AppCustomGroup{
					{Tag: "EmptyGroup", Type: "selector", Outbounds: nil},
				},
			},
			wantErr: "outbounds must not be empty",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := profile.ValidateConfigBackup(tc.backup)
			require.Error(t, err)
			assert.Contains(t, err.Error(), tc.wantErr)
		})
	}
}

func TestValidateConfigBackupMaxRateBoundaries(t *testing.T) {
	validRates := []string{"", " ", "0", " 0 ", "none", " none ", "500k", "500K", "50m", "50M", "1.5g", "1.5G", " 25.5M "}
	for _, rate := range validRates {
		t.Run("valid/"+rate, func(t *testing.T) {
			_, err := profile.ValidateConfigBackup(profile.ConfigBackup{
				SchemaVersion: profile.CurrentBackupSchemaVersion,
				Settings: profile.BackupCoreSettings{
					ProtocolDefaults: &profile.AppProtocolOptions{MaxRate: rate},
				},
			})
			require.NoError(t, err)
		})
	}

	invalidRates := []string{"100", "M", "0M", "-10M", "NaNM", "InfG", "+InfM", "100T", "100 M", "1e12G", "1e309G", "noneM"}
	for _, rate := range invalidRates {
		t.Run("invalid/"+rate, func(t *testing.T) {
			_, err := profile.ValidateConfigBackup(profile.ConfigBackup{
				SchemaVersion: profile.CurrentBackupSchemaVersion,
				Settings: profile.BackupCoreSettings{
					ProtocolDefaults: &profile.AppProtocolOptions{MaxRate: rate},
				},
			})
			require.Error(t, err)
			assert.Contains(t, err.Error(), "max_rate")
		})
	}
}

func makeBackupRule(kind, pattern, outbound, note string) profile.BackupUserRule {
	var r profile.BackupUserRule
	r.Kind = kind
	r.Pattern = pattern
	r.Outbound = outbound
	r.Note = note
	return r
}

func mustMarshalJSON(t *testing.T, v any) []byte {
	t.Helper()
	b, err := json.Marshal(v)
	require.NoError(t, err)
	return b
}
