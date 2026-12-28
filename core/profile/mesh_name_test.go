package profile_test

import (
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/profile"
)

func TestValidateMeshNodeName(t *testing.T) {
	tests := []struct {
		name  string
		input string
		valid bool
	}{
		{name: "simple lowercase", input: "mac", valid: true},
		{name: "digits and hyphens", input: "node-01-tokyo", valid: true},
		{name: "single char", input: "a", valid: true},
		{name: "single digit", input: "9", valid: true},
		{name: "max length 63", input: strings.Repeat("a", 63), valid: true},
		{name: "exceeds max length 64", input: strings.Repeat("a", 64), valid: false},
		{name: "empty", input: "", valid: false},
		{name: "leading hyphen", input: "-mac", valid: false},
		{name: "trailing hyphen", input: "mac-", valid: false},
		{name: "only hyphen", input: "-", valid: false},
		{name: "uppercase rejected", input: "MacBook", valid: false},
		{name: "space rejected", input: "my mac", valid: false},
		{name: "underscore rejected", input: "my_mac", valid: false},
		{name: "chinese rejected", input: "Sia的 MacBook Pro", valid: false},
		{name: "apostrophe rejected", input: "Sia 's iPhone 17", valid: false},
		{name: "dot rejected", input: "vps.example.com", valid: false},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			assert.Equal(t, tc.valid, profile.IsValidMeshNodeName(tc.input))
			err := profile.ValidateMeshNodeName(tc.input)
			if tc.valid {
				require.NoError(t, err)
			} else {
				require.Error(t, err)
			}
		})
	}
}

func TestNormalizeMeshNodeName(t *testing.T) {
	tests := []struct {
		name     string
		raw      string
		fallback string
		want     string
	}{
		{name: "chinese macOS localized name", raw: "Sia的 MacBook Pro", fallback: "mac", want: "sia-macbook-pro"},
		{name: "iOS device name with apostrophe", raw: "Sia 's iPhone 17", fallback: "iphone", want: "sia-s-iphone-17"},
		{name: "FQDN truncated at first dot", raw: "VPS_01.prod.example.com", fallback: "machine", want: "vps-01"},
		{name: "windows uppercase hostname", raw: "DESKTOP-AB12CD", fallback: "windows", want: "desktop-ab12cd"},
		{name: "collapses repeated invalid chars", raw: "  My___Super   PC!!!  ", fallback: "machine", want: "my-super-pc"},
		{name: "all non-ascii uses fallback", raw: "我的手机", fallback: "iphone", want: "iphone"},
		{name: "empty uses fallback", raw: "   ", fallback: "android", want: "android"},
		{name: "dot-leading fqdn uses fallback", raw: ".local", fallback: "mac", want: "mac"},
		{name: "invalid fallback normalized or defaults to machine", raw: "中文", fallback: "无效", want: "machine"},
		{name: "truncates 63 bytes and strips trailing hyphen", raw: strings.Repeat("a", 62) + "-b", fallback: "machine", want: strings.Repeat("a", 62)},
		{name: "truncates 63 bytes cleanly", raw: strings.Repeat("x", 80), fallback: "machine", want: strings.Repeat("x", 63)},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got := profile.NormalizeMeshNodeName(tc.raw, tc.fallback)
			assert.Equal(t, tc.want, got)
			assert.True(t, profile.IsValidMeshNodeName(got), "normalized name %q must be valid", got)
		})
	}
}
