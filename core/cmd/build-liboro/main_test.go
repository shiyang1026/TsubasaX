package main

import (
	"slices"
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
}
