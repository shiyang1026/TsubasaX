package main

import (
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

const androidPageSizeLDFlag = "-Wl,-z,max-page-size=16384"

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

func buildIOSEnv(baseEnv []string) []string {
	out := make([]string, 0, len(baseEnv)+1)
	for _, entry := range baseEnv {
		k, _, ok := strings.Cut(entry, "=")
		if ok && strings.EqualFold(k, "GOWORK") {
			continue
		}
		out = append(out, entry)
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
	if err := os.MkdirAll(filepath.Dir(out), 0o750); err != nil {
		return fmt.Errorf("create output dir: %w", err)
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
	if err := os.MkdirAll(filepath.Dir(out), 0o750); err != nil {
		return fmt.Errorf("create output dir: %w", err)
	}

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
	// Disable go.work so gomobile generates a self-contained binding go.mod against core/go.mod.
	cmd.Env = buildIOSEnv(os.Environ())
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
	if err := os.MkdirAll(filepath.Dir(out), 0o750); err != nil {
		return fmt.Errorf("create output dir: %w", err)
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
