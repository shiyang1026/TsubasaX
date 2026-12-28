package main

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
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

	t.Run("iOS env sets GOWORK=off and prepends wrapper bin dir to PATH without Android ELF flag", func(t *testing.T) {
		base := []string{"PATH=/usr/bin", "GOWORK=auto"}
		got := buildIOSEnv(base, "/tmp/ios-overlay/bin")

		gotWork, workCount := findEnv(got, "GOWORK")
		assert.Equal(t, 1, workCount)
		assert.Equal(t, "off", gotWork)

		gotPath, pathCount := findEnv(got, "PATH")
		assert.Equal(t, 1, pathCount)
		assert.Equal(t, "/tmp/ios-overlay/bin"+string(os.PathListSeparator)+"/usr/bin", gotPath)

		_, ldCount := findEnv(got, "CGO_LDFLAGS")
		assert.Equal(t, 0, ldCount)
		for _, entry := range got {
			assert.NotContains(t, entry, androidPageSizeLDFlag)
		}
	})
}

func TestPrepareIOSCryptoOverlayAndGoWrapper(t *testing.T) {
	realGoroot := t.TempDir()
	cpuDir := filepath.Join(realGoroot, "src", "internal", "cpu")
	require.NoError(t, os.MkdirAll(cpuDir, 0o750))
	realCPUFile := filepath.Join(cpuDir, "cpu_arm64_other.go")
	orig := "//go:build arm64 && ios\n\npackage cpu\n\nfunc osInit() {\n}\n"
	require.NoError(t, os.WriteFile(realCPUFile, []byte(orig), 0o600))

	// Verify symlinked GOROOT (like Homebrew /opt/homebrew/opt/go/libexec -> Cellar/...) populates both keys.
	symlinkBase := t.TempDir()
	linkedGoroot := filepath.Join(symlinkBase, "go-link")
	hasSymlink := os.Symlink(realGoroot, linkedGoroot) == nil

	gorootArg := realGoroot
	if hasSymlink {
		gorootArg = linkedGoroot
	}

	workDir := t.TempDir()
	overlayPath, err := prepareIOSCryptoOverlay(gorootArg, workDir)
	require.NoError(t, err)

	rawJSON, err := os.ReadFile(overlayPath)
	require.NoError(t, err)
	var doc struct {
		Replace map[string]string `json:"Replace"`
	}
	require.NoError(t, json.Unmarshal(rawJSON, &doc))

	expectedCleanedKey := filepath.Clean(filepath.Join(gorootArg, "src", "internal", "cpu", "cpu_arm64_other.go"))
	patchedPath, ok := doc.Replace[expectedCleanedKey]
	require.True(t, ok, "overlay must contain cleaned GOROOT key")

	if hasSymlink {
		resolvedKey, evalErr := filepath.EvalSymlinks(realCPUFile)
		require.NoError(t, evalErr)
		resolvedTarget, hasResolved := doc.Replace[filepath.Clean(resolvedKey)]
		require.True(t, hasResolved, "overlay must also contain symlink-resolved GOROOT key")
		assert.Equal(t, patchedPath, resolvedTarget)
	}

	patchedBytes, err := os.ReadFile(patchedPath)
	require.NoError(t, err)
	assert.Contains(t, string(patchedBytes), iosCPUCryptoEnableLine)

	t.Run("fails loudly when Go stdlib osInit anchor changes", func(t *testing.T) {
		badGoroot := t.TempDir()
		badCPUDir := filepath.Join(badGoroot, "src", "internal", "cpu")
		require.NoError(t, os.MkdirAll(badCPUDir, 0o750))
		require.NoError(t, os.WriteFile(filepath.Join(badCPUDir, "cpu_arm64_other.go"), []byte("package cpu\n"), 0o600))

		_, badErr := prepareIOSCryptoOverlay(badGoroot, t.TempDir())
		require.Error(t, badErr)
	})

	if runtime.GOOS == "windows" {
		return
	}

	t.Run("go wrapper injects -overlay on build even when appleEnv overwrites GOFLAGS and ignores env/mod", func(t *testing.T) {
		stubDir := t.TempDir()
		stubGo := filepath.Join(stubDir, "fake go")
		stubScript := "#!/bin/sh\nprintf 'GOFLAGS=%s\\n' \"${GOFLAGS:-}\"\nfor a in \"$@\"; do printf 'ARG=%s\\n' \"$a\"; done\n"
		require.NoError(t, os.WriteFile(stubGo, []byte(stubScript), 0o700))

		spaceWork := filepath.Join(t.TempDir(), "dir with space")
		require.NoError(t, os.MkdirAll(spaceWork, 0o750))
		spacedOverlay := filepath.Join(spaceWork, "my overlay.json")

		wrapperBinDir, wErr := prepareIOSGoOverlayWrapper(spaceWork, stubGo, spacedOverlay)
		require.NoError(t, wErr)

		buildCmd := exec.Command(filepath.Join(wrapperBinDir, "go"), "build", "-buildmode=c-archive", "./libtsubasax")
		buildCmd.Env = append(os.Environ(), "GOFLAGS=-tags=ios")
		buildOut, bErr := buildCmd.CombinedOutput()
		require.NoError(t, bErr, string(buildOut))
		assert.Contains(t, string(buildOut), "GOFLAGS=-tags=ios\n")
		assert.Contains(t, string(buildOut), "ARG=build\nARG=-overlay="+spacedOverlay+"\nARG=-buildmode=c-archive\nARG=./libtsubasax\n")

		envCmd := exec.Command(filepath.Join(wrapperBinDir, "go"), "env", "GOROOT")
		envOut, eErr := envCmd.CombinedOutput()
		require.NoError(t, eErr, string(envOut))
		assert.NotContains(t, string(envOut), "-overlay=")
		assert.Contains(t, string(envOut), "ARG=env\nARG=GOROOT\n")

		modCmd := exec.Command(filepath.Join(wrapperBinDir, "go"), "mod", "tidy")
		modOut, mErr := modCmd.CombinedOutput()
		require.NoError(t, mErr, string(modOut))
		assert.NotContains(t, string(modOut), "-overlay=")
		assert.Contains(t, string(modOut), "ARG=mod\nARG=tidy\n")
	})
}
