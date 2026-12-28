package main

import (
	"slices"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestLinkerFlags(t *testing.T) {
	releaseFlags := linkerFlags("1.2.3", false)
	assert.Contains(t, releaseFlags, "-checklinkname=0")
	assert.Contains(t, releaseFlags, "multipathtcp=0,tlssha1=1")
	assert.Contains(t, releaseFlags, "core/engine.Version=1.2.3")
	assert.Contains(t, releaseFlags, "-s -w -buildid=")

	debugFlags := linkerFlags("1.2.3", true)
	assert.Contains(t, debugFlags, "-checklinkname=0")
	assert.NotContains(t, debugFlags, "-s -w")
}

func TestRunRejectsInvalidTargetAndDesktopPlatform(t *testing.T) {
	require.Error(t, run(buildConfig{target: "unknown"}))
	require.Error(t, run(buildConfig{target: "desktop", platform: "invalid-format"}))
	require.Error(t, run(buildConfig{target: "desktop", platform: "/amd64"}))
}

func TestResolveBuildTags(t *testing.T) {
	withPlugin := resolveBuildTags(desktopBuildTags, true)
	assert.True(t, slices.Contains(withPlugin, "with_tsubasa"))

	withoutPlugin := resolveBuildTags(desktopBuildTags, false)
	assert.False(t, slices.Contains(withoutPlugin, "with_tsubasa"))
	assert.Equal(t, len(desktopBuildTags)-1, len(withoutPlugin))

	mobileWithPlugin := resolveBuildTags(mobileBuildTags, true)
	assert.True(t, slices.Contains(mobileWithPlugin, "with_low_memory"))
	assert.True(t, slices.Contains(mobileWithPlugin, "with_tsubasa"))
	assert.False(t, slices.Contains(mobileWithPlugin, "with_wireguard"))

	mobileWithoutPlugin := resolveBuildTags(mobileBuildTags, false)
	assert.True(t, slices.Contains(mobileWithoutPlugin, "with_low_memory"))
	assert.False(t, slices.Contains(mobileWithoutPlugin, "with_tsubasa"))
	assert.False(t, slices.Contains(mobileWithoutPlugin, "with_wireguard"))
	assert.Equal(t, len(mobileBuildTags)-1, len(mobileWithoutPlugin))
}

func TestBuildAndroidEnvCGOLDFlags(t *testing.T) {
	findEnv := func(env []string, key string) (string, int) {
		var val string
		count := 0
		for _, entry := range env {
			k, v, ok := strings.Cut(entry, "=")
			if ok && strings.EqualFold(k, key) {
				val = v
				count++
			}
		}
		return val, count
	}

	cases := []struct {
		name           string
		baseEnv        []string
		wantCGOLDFlags string
	}{
		{
			name:           "absent CGO_LDFLAGS injects 16KB page size flag",
			baseEnv:        []string{"PATH=/usr/bin"},
			wantCGOLDFlags: androidPageSizeLDFlag,
		},
		{
			name:           "empty or whitespace CGO_LDFLAGS injects cleanly without leading space",
			baseEnv:        []string{"CGO_LDFLAGS=   "},
			wantCGOLDFlags: androidPageSizeLDFlag,
		},
		{
			name:           "existing CGO_LDFLAGS preserves flags and appends 16KB alignment",
			baseEnv:        []string{"CGO_LDFLAGS=-Wl,--as-needed -L/opt/lib"},
			wantCGOLDFlags: "-Wl,--as-needed -L/opt/lib " + androidPageSizeLDFlag,
		},
		{
			name:           "already present 16KB flag is not duplicated",
			baseEnv:        []string{"CGO_LDFLAGS=-Wl,--as-needed " + androidPageSizeLDFlag + " -Wl,--gc-sections"},
			wantCGOLDFlags: "-Wl,--as-needed " + androidPageSizeLDFlag + " -Wl,--gc-sections",
		},
		{
			name:           "case-insensitive duplicate key on Windows is normalized",
			baseEnv:        []string{"cgo_ldflags=-Wl,--as-needed", "GOWORK=auto"},
			wantCGOLDFlags: "-Wl,--as-needed " + androidPageSizeLDFlag,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			origCopy := slices.Clone(tc.baseEnv)
			got := buildAndroidEnv(tc.baseEnv)
			assert.Equal(t, origCopy, tc.baseEnv, "must not mutate caller environment slice")

			gotLD, ldCount := findEnv(got, "CGO_LDFLAGS")
			assert.Equal(t, 1, ldCount)
			assert.Equal(t, tc.wantCGOLDFlags, gotLD)

			gotWork, workCount := findEnv(got, "GOWORK")
			assert.Equal(t, 1, workCount)
			assert.Equal(t, "off", gotWork)
		})
	}

	t.Run("iOS env sets GOWORK=off without injecting Android ELF page-size flag", func(t *testing.T) {
		base := []string{"PATH=/usr/bin", "GOWORK=auto"}
		got := buildIOSEnv(base)
		gotWork, workCount := findEnv(got, "GOWORK")
		assert.Equal(t, 1, workCount)
		assert.Equal(t, "off", gotWork)

		_, ldCount := findEnv(got, "CGO_LDFLAGS")
		assert.Equal(t, 0, ldCount)
		for _, entry := range got {
			assert.NotContains(t, entry, androidPageSizeLDFlag)
		}
	})
}
