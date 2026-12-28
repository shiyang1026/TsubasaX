package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"

	// Pins sagernet/gomobile in core/go.mod so gomobile bind resolves runtime bindings.
	_ "github.com/sagernet/gomobile"
)

var (
	desktopBuildTags = []string{
		"with_gvisor",
		"with_quic",
		"with_wireguard",
		"with_clash_api",
		"with_tsubasa",
		"http2legacy",
		"badlinkname",
		"tfogo_checklinkname0",
	}
	// Mobile targets omit with_wireguard because mobile clients never configure WireGuard endpoints,
	// avoiding wireguard-go binary size and static memory overhead inside the 50 MiB iOS NE.
	mobileBuildTags = []string{
		"with_gvisor",
		"with_quic",
		"with_clash_api",
		"with_tsubasa",
		"http2legacy",
		"badlinkname",
		"tfogo_checklinkname0",
		"with_low_memory",
	}
)

const (
	androidPageSizeLDFlag  = "-Wl,-z,max-page-size=16384"
	iosCPUOsInitAnchor     = "func osInit() {"
	iosCPUCryptoEnableLine = "func osInit() {\n\tARM64.HasAES, ARM64.HasPMULL, ARM64.HasSHA1, ARM64.HasSHA2 = true, true, true, true\n"
)

func mergeAndroidCGOLDFlags(existing string) string {
	fields := strings.Fields(existing)
	if slices.Contains(fields, androidPageSizeLDFlag) {
		return strings.TrimSpace(existing)
	}
	if len(fields) == 0 {
		return androidPageSizeLDFlag
	}
	return strings.TrimSpace(existing) + " " + androidPageSizeLDFlag
}

func shellSingleQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

// prepareIOSCryptoOverlay builds a Go -overlay JSON that patches stdlib internal/cpu/cpu_arm64_other.go
// to enable ARMv8 hardware AES/PMULL/SHA instructions on iOS arm64. Go's stdlib leaves osInit() empty
// on iOS, forcing pure-Go software AES (~40x slower on every tunnel packet), whereas all 64-bit iOS
// devices ship ARMv8 Crypto extensions (matching AFK-in-RL/yamabiko mobile/bind.sh).
func prepareIOSCryptoOverlay(goroot, workDir string) (string, error) {
	if strings.TrimSpace(goroot) == "" {
		return "", errors.New("GOROOT must not be empty")
	}
	if resolvedWork, evalErr := filepath.EvalSymlinks(workDir); evalErr == nil {
		workDir = resolvedWork
	}
	srcPath := filepath.Clean(filepath.Join(goroot, "src", "internal", "cpu", "cpu_arm64_other.go"))
	raw, err := os.ReadFile(srcPath)
	if err != nil {
		return "", fmt.Errorf("read %s: %w", srcPath, err)
	}
	srcText := string(raw)
	if !strings.Contains(srcText, iosCPUOsInitAnchor) {
		return "", fmt.Errorf("unexpected %s layout: missing %q anchor", srcPath, iosCPUOsInitAnchor)
	}
	patched := strings.Replace(srcText, iosCPUOsInitAnchor, iosCPUCryptoEnableLine, 1)
	root, err := os.OpenRoot(workDir)
	if err != nil {
		return "", fmt.Errorf("open overlay work dir %s: %w", workDir, err)
	}
	defer func() { _ = root.Close() }()

	const patchedFileName = "cpu_arm64_other.go"
	if err = root.WriteFile(patchedFileName, []byte(patched), 0o600); err != nil {
		return "", fmt.Errorf("write patched %s: %w", patchedFileName, err)
	}
	patchedPath := filepath.Join(workDir, patchedFileName)
	replaceMap := map[string]string{
		srcPath: patchedPath,
	}
	// Go's -overlay matches Replace keys by exact cleaned path without resolving symlinks;
	// register both the cleaned path and the symlink-resolved path (e.g. Homebrew opt/go -> Cellar).
	if resolvedSrc, evalErr := filepath.EvalSymlinks(srcPath); evalErr == nil {
		resolvedSrc = filepath.Clean(resolvedSrc)
		if resolvedSrc != srcPath {
			replaceMap[resolvedSrc] = patchedPath
		}
	}
	overlayDoc := struct {
		Replace map[string]string `json:"Replace"`
	}{
		Replace: replaceMap,
	}
	overlayBytes, err := json.Marshal(overlayDoc)
	if err != nil {
		return "", fmt.Errorf("marshal overlay json: %w", err)
	}
	const overlayFileName = "ios-arm64-crypto-overlay.json"
	if err = root.WriteFile(overlayFileName, overlayBytes, 0o600); err != nil {
		return "", fmt.Errorf("write %s: %w", overlayFileName, err)
	}
	return filepath.Join(workDir, overlayFileName), nil
}

// prepareIOSGoOverlayWrapper creates a PATH-prepended `go` wrapper that injects `-overlay=<overlayPath>`
// on `go build` invocations. sagernet/gomobile's appleEnv overwrites GOFLAGS with `-tags=ios,...`
// during `go build -buildmode=c-archive`, so a CLI flag injected by the wrapper survives intact while
// leaving `go env`, `go list`, and `go mod` untouched.
func prepareIOSGoOverlayWrapper(workDir, realGoBin, overlayPath string) (string, error) {
	if strings.TrimSpace(realGoBin) == "" {
		return "", errors.New("real go binary path must not be empty")
	}
	if strings.TrimSpace(overlayPath) == "" {
		return "", errors.New("overlay path must not be empty")
	}
	if resolvedWork, evalErr := filepath.EvalSymlinks(workDir); evalErr == nil {
		workDir = resolvedWork
	}
	root, err := os.OpenRoot(workDir)
	if err != nil {
		return "", fmt.Errorf("open wrapper work dir %s: %w", workDir, err)
	}
	defer func() { _ = root.Close() }()

	if err = root.Mkdir("bin", 0o700); err != nil && !errors.Is(err, os.ErrExist) {
		return "", fmt.Errorf("create wrapper bin dir: %w", err)
	}
	binRoot, err := root.OpenRoot("bin")
	if err != nil {
		return "", fmt.Errorf("open wrapper bin dir: %w", err)
	}
	defer func() { _ = binRoot.Close() }()

	script := fmt.Sprintf(
		"#!/bin/sh\nif [ \"${1:-}\" = \"build\" ]; then\n\tshift\n\texec %s build %s \"$@\"\nfi\nexec %s \"$@\"\n",
		shellSingleQuote(realGoBin),
		shellSingleQuote("-overlay="+overlayPath),
		shellSingleQuote(realGoBin),
	)
	if err = binRoot.WriteFile("go", []byte(script), 0o700); err != nil {
		return "", fmt.Errorf("write go overlay wrapper: %w", err)
	}
	return filepath.Join(workDir, "bin"), nil
}

func buildIOSEnv(baseEnv []string, wrapperBinDir string) []string {
	out := make([]string, 0, len(baseEnv)+2)
	var currentPath string
	hasPath := false
	for _, entry := range baseEnv {
		k, v, ok := strings.Cut(entry, "=")
		if ok && strings.EqualFold(k, "GOWORK") {
			continue
		}
		if ok && strings.EqualFold(k, "PATH") {
			currentPath = v
			hasPath = true
			continue
		}
		out = append(out, entry)
	}
	if wrapperBinDir != "" {
		if hasPath && currentPath != "" {
			out = append(out, "PATH="+wrapperBinDir+string(os.PathListSeparator)+currentPath)
		} else {
			out = append(out, "PATH="+wrapperBinDir)
		}
	} else if hasPath {
		out = append(out, "PATH="+currentPath)
	}
	return append(out, "GOWORK=off")
}

func buildAndroidEnv(baseEnv []string) []string {
	out := make([]string, 0, len(baseEnv)+2)
	var cgoLDFlags string
	for _, entry := range baseEnv {
		k, v, ok := strings.Cut(entry, "=")
		if ok && strings.EqualFold(k, "CGO_LDFLAGS") {
			cgoLDFlags = v
			continue
		}
		if ok && strings.EqualFold(k, "GOWORK") {
			continue
		}
		out = append(out, entry)
	}
	return append(
		out,
		"CGO_LDFLAGS="+mergeAndroidCGOLDFlags(cgoLDFlags),
		"GOWORK=off",
	)
}

type buildConfig struct {
	target     string
	platform   string
	output     string
	version    string
	debug      bool
	tsubasa    bool
	androidAPI int
	iosVersion string
	javaPkg    string
	libName    string
	gomobile   string
}

func resolveBuildTags(base []string, withTsubasa bool) []string {
	tags := make([]string, 0, len(base))
	for _, t := range base {
		if t == "with_tsubasa" && !withTsubasa {
			continue
		}
		tags = append(tags, t)
	}
	return tags
}

func main() {
	var cfg buildConfig
	flag.StringVar(&cfg.target, "target", "desktop", "build target (desktop|ios|android)")
	flag.StringVar(&cfg.platform, "platform", "", "platform override (e.g. linux/amd64, ios,iossimulator, android/arm64)")
	flag.StringVar(&cfg.output, "output", "", "output file or directory path")
	flag.StringVar(&cfg.version, "version", "dev", "version injected into engine.Version")
	flag.BoolVar(&cfg.debug, "debug", false, "preserve debug symbols")
	flag.BoolVar(&cfg.tsubasa, "tsubasa", true, "include optional tsubasa outbound plugin (PolyForm-Noncommercial-1.0.0)")
	flag.IntVar(&cfg.androidAPI, "androidapi", 26, "minimum Android API level")
	flag.StringVar(&cfg.iosVersion, "iosversion", "17.0", "minimum iOS deployment target")
	flag.StringVar(&cfg.javaPkg, "javapkg", "io.github.shiyang1026.tsubasax", "Android Java package prefix")
	flag.StringVar(&cfg.libName, "libname", "tsubasax", "mobile shared/framework library name")
	flag.StringVar(&cfg.gomobile, "gomobile", "", "explicit path to gomobile executable")
	flag.Parse()

	if err := run(cfg); err != nil {
		fmt.Fprintf(os.Stderr, "build-libtsubasax: %v\n", err)
		os.Exit(1)
	}
}

func run(cfg buildConfig) error {
	switch cfg.target {
	case "desktop":
		return buildDesktop(cfg)
	case "ios":
		return buildIOS(cfg)
	case "android":
		return buildAndroid(cfg)
	default:
		return fmt.Errorf("unsupported target %q (expected desktop, ios, or android)", cfg.target)
	}
}

func resolveSingBoxVersion() string {
	out, err := exec.Command("go", "list", "-m", "-f", "{{.Version}}", "github.com/sagernet/sing-box").Output()
	if err != nil {
		return ""
	}
	return strings.TrimPrefix(strings.TrimSpace(string(out)), "v")
}

func linkerFlags(version string, debug bool) string {
	flags := []string{
		"-X runtime.godebugDefault=multipathtcp=0,tlssha1=1",
		"-checklinkname=0",
		"-X github.com/shiyang1026/TsubasaX/core/engine.Version=" + version,
	}
	if sbVer := resolveSingBoxVersion(); sbVer != "" {
		flags = append(flags, "-X github.com/sagernet/sing-box/constant.Version="+sbVer)
	}
	if !debug {
		flags = append(flags, "-s", "-w", "-buildid=")
	}
	return strings.Join(flags, " ")
}

func buildDesktop(cfg buildConfig) error {
	goos := runtime.GOOS
	goarch := runtime.GOARCH
	if cfg.platform != "" {
		parts := strings.Split(cfg.platform, "/")
		if len(parts) != 2 || parts[0] == "" || parts[1] == "" {
			return fmt.Errorf("invalid desktop platform %q (expected os/arch)", cfg.platform)
		}
		goos, goarch = parts[0], parts[1]
	}

	out := cfg.output
	if out == "" {
		name := fmt.Sprintf("tsubasax-core-%s-%s", goos, goarch)
		if goos == "windows" {
			name += ".exe"
		}
		out = filepath.Join("dist", name)
	}
	if mkErr := os.MkdirAll(filepath.Dir(out), 0o750); mkErr != nil {
		return fmt.Errorf("create output dir: %w", mkErr)
	}

	args := []string{
		"build",
		"-trimpath",
		"-buildvcs=false",
		"-tags", strings.Join(resolveBuildTags(desktopBuildTags, cfg.tsubasa), ","),
		"-ldflags", linkerFlags(cfg.version, cfg.debug),
		"-o", out,
		"./cmd/tsubasax-core",
	}

	cmd := exec.Command("go", args...)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	cmd.Env = append(
		os.Environ(),
		"GOOS="+goos,
		"GOARCH="+goarch,
		"CGO_ENABLED=0",
	)
	return cmd.Run()
}

func resolveGomobile(explicit string) (string, error) {
	if explicit != "" {
		return explicit, nil
	}
	if found, err := exec.LookPath("gomobile"); err == nil {
		return found, nil
	}
	out, err := exec.Command("go", "env", "GOPATH").Output()
	if err != nil {
		return "", fmt.Errorf("resolve GOPATH for gomobile: %w", err)
	}
	goBin := filepath.Join(strings.TrimSpace(string(out)), "bin")
	name := "gomobile"
	if runtime.GOOS == "windows" {
		name += ".exe"
	}
	candidate := filepath.Join(goBin, name)
	if _, statErr := os.Stat(candidate); statErr != nil {
		return "", errors.New("gomobile not found in PATH or GOPATH/bin; install github.com/sagernet/gomobile/cmd/gomobile@v0.1.13")
	}
	return candidate, nil
}

func buildIOS(cfg buildConfig) error {
	gomobileBin, err := resolveGomobile(cfg.gomobile)
	if err != nil {
		return err
	}
	target := cfg.platform
	if target == "" {
		target = "ios,iossimulator"
	}
	out := cfg.output
	if out == "" {
		out = filepath.Join("dist", "libtsubasax.xcframework")
	}
	if mkErr := os.MkdirAll(filepath.Dir(out), 0o750); mkErr != nil {
		return fmt.Errorf("create output dir: %w", mkErr)
	}

	realGoBin, err := exec.LookPath("go")
	if err != nil {
		return fmt.Errorf("resolve go binary for iOS crypto overlay: %w", err)
	}
	gorootOut, err := exec.Command(realGoBin, "env", "GOROOT").Output()
	if err != nil {
		return fmt.Errorf("resolve GOROOT for iOS crypto overlay: %w", err)
	}
	overlayDir, err := os.MkdirTemp("", "tsubasax-ios-overlay-*")
	if err != nil {
		return fmt.Errorf("create iOS overlay temp dir: %w", err)
	}
	defer func() { _ = os.RemoveAll(overlayDir) }()

	overlayPath, err := prepareIOSCryptoOverlay(strings.TrimSpace(string(gorootOut)), overlayDir)
	if err != nil {
		return fmt.Errorf("prepare iOS ARM64 crypto overlay: %w", err)
	}
	wrapperBinDir, err := prepareIOSGoOverlayWrapper(overlayDir, realGoBin, overlayPath)
	if err != nil {
		return fmt.Errorf("prepare iOS go overlay wrapper: %w", err)
	}
	iosEnv := buildIOSEnv(os.Environ(), wrapperBinDir)

	args := []string{
		"bind",
		"-v",
		"-target", target,
		"-iosversion=" + cfg.iosVersion,
		"-o", out,
		"-trimpath",
		"-buildvcs=false",
		"-ldflags", linkerFlags(cfg.version, cfg.debug),
		"-tags", strings.Join(resolveBuildTags(mobileBuildTags, cfg.tsubasa), ","),
		"./libtsubasax",
	}

	cmd := exec.Command(gomobileBin, args...)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	// Disable go.work so gomobile generates a self-contained binding go.mod against core/go.mod,
	// and prepend the `go` overlay wrapper on PATH so `go build` keeps `-overlay` even when
	// sagernet/gomobile's appleEnv overwrites GOFLAGS with `-tags=ios,...`.
	cmd.Env = iosEnv
	return cmd.Run()
}

func buildAndroid(cfg buildConfig) error {
	gomobileBin, err := resolveGomobile(cfg.gomobile)
	if err != nil {
		return err
	}
	target := cfg.platform
	if target == "" {
		target = "android"
	}
	out := cfg.output
	if out == "" {
		out = filepath.Join("dist", "libtsubasax.aar")
	}
	if mkErr := os.MkdirAll(filepath.Dir(out), 0o750); mkErr != nil {
		return fmt.Errorf("create output dir: %w", mkErr)
	}

	args := []string{
		"bind",
		"-v",
		"-target", target,
		"-androidapi", strconv.Itoa(cfg.androidAPI),
		"-javapkg=" + cfg.javaPkg,
		"-libname=" + cfg.libName,
		"-o", out,
		"-trimpath",
		"-buildvcs=false",
		"-ldflags", linkerFlags(cfg.version, cfg.debug),
		"-tags", strings.Join(resolveBuildTags(mobileBuildTags, cfg.tsubasa), ","),
		"./libtsubasax",
	}

	cmd := exec.Command(gomobileBin, args...)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	// Disable go.work for self-contained gomobile binding and enforce Android 15+ 16 KB ELF LOAD alignment.
	cmd.Env = buildAndroidEnv(os.Environ())
	return cmd.Run()
}
