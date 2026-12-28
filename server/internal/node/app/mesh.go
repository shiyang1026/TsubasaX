package app

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
	"github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/system"
)

type MeshOptions struct {
	Subcommand string
	MeshDir    string
	TsubasaBin string
	Args       []string
}

func IsValidMeshSubcommand(sub string) bool {
	switch sub {
	case "new", "join", "invite", "share", "show", "change", "out":
		return true
	default:
		return false
	}
}

// Mesh invokes the external tsubasa-tun binary's `mesh` subcommand without linking
// PolyForm-Noncommercial tsubasa Go packages into tsubasax-node.
func (a *App) Mesh(ctx context.Context, opts MeshOptions, stdout, stderr io.Writer) error {
	sub := strings.ToLower(strings.TrimSpace(opts.Subcommand))
	if !IsValidMeshSubcommand(sub) {
		return fmt.Errorf("unsupported mesh subcommand %q (want new, join, invite, share, show, change, or out)", opts.Subcommand)
	}
	if a.Runner == nil {
		return errors.New("system command runner is not configured")
	}

	p := a.paths()
	meshDir := strings.TrimSpace(opts.MeshDir)
	tsubasaBin := strings.TrimSpace(opts.TsubasaBin)

	if cfg, err := config.Load(p.NodeJSONPath()); err == nil {
		if meshDir == "" {
			meshDir = strings.TrimSpace(cfg.MeshDir)
		}
		if tsubasaBin == "" {
			tsubasaBin = strings.TrimSpace(cfg.TsubasaBin)
		}
	}
	if meshDir == "" {
		meshDir = p.DefaultMeshDir()
	}
	if tsubasaBin == "" {
		tsubasaBin = config.DefaultTsubasaBin
	}
	if err := config.ValidateMeshDir(meshDir); err != nil {
		return err
	}

	forwardArgs, derivedName, err := a.prepareMeshCommandArgs(sub, opts.Args)
	if err != nil {
		return err
	}

	if sub == "new" || sub == "join" {
		if derr := system.EnsureDir(meshDir, 0o700); derr != nil {
			return fmt.Errorf("prepare mesh directory %s: %w", meshDir, derr)
		}
	}

	cmdArgs := make([]string, 0, 3+len(forwardArgs))
	cmdArgs = append(cmdArgs, "mesh", sub, meshDir)
	cmdArgs = append(cmdArgs, forwardArgs...)

	if derivedName != "" {
		a.logger().Info("derived default mesh node name from hostname",
			logging.KeyEvent, "mesh_node_name_derived",
			"subcommand", sub,
			"node_name", derivedName,
		)
		// Write to stderr so stdout stays strictly the raw owner key output for scripting.
		if stderr != nil {
			_, _ = fmt.Fprintf(stderr, "Using derived mesh node name: %s\n", derivedName)
		}
	}

	a.logger().Info("executing tsubasa-tun mesh command",
		logging.KeyEvent, "mesh_command_started",
		"subcommand", sub,
		"mesh_dir", meshDir,
		"arg_count", len(forwardArgs),
	)

	res, err := a.Runner.Run(ctx, tsubasaBin, cmdArgs...)
	if res.Stdout != "" && stdout != nil {
		_, _ = io.WriteString(stdout, res.Stdout)
	}
	if err != nil {
		// Never propagate raw OSRunner error strings directly because OSRunner includes
		// argv, which can contain tsubasa-owner: / tsubasa-join: credentials.
		detail := strings.TrimSpace(res.Stderr)
		if detail == "" {
			detail = strings.TrimSpace(res.Stdout)
		}
		if detail == "" {
			detail = err.Error()
		}
		safeDetail := RedactMeshSecrets(detail)
		a.logger().Error("tsubasa-tun mesh command failed",
			logging.KeyEvent, "mesh_command_failed",
			"subcommand", sub,
			"mesh_dir", meshDir,
			"exit_code", res.ExitCode,
			logging.KeyErr, safeDetail,
		)
		if res.ExitCode > 0 {
			return fmt.Errorf("tsubasa-tun mesh %s failed (exit %d): %s", sub, res.ExitCode, safeDetail)
		}
		return fmt.Errorf("tsubasa-tun mesh %s failed: %s", sub, safeDetail)
	}
	if res.Stderr != "" && stderr != nil {
		_, _ = io.WriteString(stderr, res.Stderr)
	}

	a.logger().Info("tsubasa-tun mesh command completed",
		logging.KeyEvent, "mesh_command_succeeded",
		"subcommand", sub,
		"mesh_dir", meshDir,
	)
	return nil
}

func (a *App) hostName() string {
	fn := a.Hostname
	if fn == nil {
		fn = os.Hostname
	}
	host, _ := fn()
	return host
}

// prepareMeshCommandArgs handles default hostname derivation for `mesh new` when
// NAME is omitted and fail-closed validation with normalized suggestions for
// explicitly provided node names in `new`, `join -name`, and `change -name`.
func (a *App) prepareMeshCommandArgs(sub string, args []string) (forward []string, derivedName string, err error) {
	switch sub {
	case "new":
		if len(args) == 0 || strings.HasPrefix(args[0], "-") {
			derivedName = config.NormalizeMeshNodeName(a.hostName(), config.DefaultMeshNodeFallback)
			forward = make([]string, 0, 1+len(args))
			forward = append(forward, derivedName)
			forward = append(forward, args...)
			return forward, derivedName, nil
		}
		if verr := config.ValidateMeshNodeName(args[0]); verr != nil {
			return nil, "", verr
		}
		return args, "", nil

	case "join", "change":
		if explicit, ok := extractMeshNameFlag(args); ok {
			if verr := config.ValidateMeshNodeName(explicit); verr != nil {
				return nil, "", verr
			}
		}
		return args, "", nil

	default:
		return args, "", nil
	}
}

func extractMeshNameFlag(args []string) (string, bool) {
	// Skip leading positional argument (LINE for join, MACHINE for change) when present.
	start := 0
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		start = 1
	}
	for i := start; i < len(args); i++ {
		arg := args[i]
		if arg == "--" {
			break
		}
		switch {
		case arg == "-name" || arg == "--name":
			if i+1 < len(args) {
				return args[i+1], true
			}
			return "", false
		case strings.HasPrefix(arg, "-name="):
			return strings.TrimPrefix(arg, "-name="), true
		case strings.HasPrefix(arg, "--name="):
			return strings.TrimPrefix(arg, "--name="), true
		}
	}
	return "", false
}

// RedactMeshSecrets masks tsubasa-owner:, tsubasa-join:, tsubasa-share: (case-insensitively
// via logging.RedactURI) as well as -key flag values so credentials never leak to stderr or logs.
func RedactMeshSecrets(raw string) string {
	return redactKeyFlagValues(logging.RedactURI(raw))
}

func redactKeyFlagValues(s string) string {
	idx := findKeyFlagToken(s, 0)
	if idx < 0 {
		return s
	}
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); {
		if idx < 0 {
			b.WriteString(s[i:])
			break
		}
		b.WriteString(s[i:idx])
		flagEnd := idx + len("-key")
		if flagEnd < len(s) && s[flagEnd] == '=' {
			b.WriteString(s[idx : flagEnd+1])
			j := flagEnd + 1
			if kept, next := alreadyRedactedMeshToken(s, j); kept != "" {
				b.WriteString(kept)
				i = next
				idx = findKeyFlagToken(s, i)
				continue
			}
			b.WriteString("[REDACTED]")
			for j < len(s) && !isSecretDelimiter(s[j]) {
				j++
			}
			i = j
			idx = findKeyFlagToken(s, i)
			continue
		}
		if flagEnd < len(s) && (s[flagEnd] == ' ' || s[flagEnd] == '\t') {
			b.WriteString(s[idx:flagEnd])
			j := flagEnd
			for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
				b.WriteByte(s[j])
				j++
			}
			if kept, next := alreadyRedactedMeshToken(s, j); kept != "" {
				b.WriteString(kept)
				i = next
				idx = findKeyFlagToken(s, i)
				continue
			}
			if j < len(s) && !isSecretDelimiter(s[j]) {
				b.WriteString("[REDACTED]")
				for j < len(s) && !isSecretDelimiter(s[j]) {
					j++
				}
			}
			i = j
			idx = findKeyFlagToken(s, i)
			continue
		}
		b.WriteString(s[idx:flagEnd])
		i = flagEnd
		idx = findKeyFlagToken(s, i)
	}
	return b.String()
}

func alreadyRedactedMeshToken(s string, pos int) (string, int) {
	rest := s[pos:]
	if strings.HasPrefix(rest, logging.RedactedPlaceholder) {
		return logging.RedactedPlaceholder, pos + len(logging.RedactedPlaceholder)
	}
	for _, pfx := range []string{"tsubasa-owner:", "tsubasa-join:", "tsubasa-share:"} {
		if hasASCIIFoldPrefix(rest, pfx) && strings.HasPrefix(rest[len(pfx):], logging.RedactedPlaceholder) {
			n := len(pfx) + len(logging.RedactedPlaceholder)
			return rest[:n], pos + n
		}
	}
	return "", pos
}

func findKeyFlagToken(s string, start int) int {
	const lowerFlag = "-key"
	for i := start; i < len(s); {
		rel := strings.IndexByte(s[i:], '-')
		if rel < 0 {
			return -1
		}
		pos := i + rel
		if hasASCIIFoldPrefix(s[pos:], lowerFlag) {
			prevOK := pos == 0 || isSecretDelimiter(s[pos-1]) || s[pos-1] == '-'
			after := pos + len(lowerFlag)
			nextOK := after < len(s) && (s[after] == '=' || s[after] == ' ' || s[after] == '\t')
			if prevOK && nextOK {
				return pos
			}
		}
		i = pos + 1
	}
	return -1
}

func hasASCIIFoldPrefix(s, lowerPrefix string) bool {
	if len(s) < len(lowerPrefix) {
		return false
	}
	for i := 0; i < len(lowerPrefix); i++ {
		c := s[i]
		if c >= 'A' && c <= 'Z' {
			c += 'a' - 'A'
		}
		if c != lowerPrefix[i] {
			return false
		}
	}
	return true
}

func isSecretDelimiter(c byte) bool {
	switch c {
	case ' ', '\t', '\r', '\n', '"', '\'', ')', ']', '}', ',', ';':
		return true
	default:
		return false
	}
}

func (a *App) appendMeshDoctorCheck(cfg config.NodeConfig, add func(name string, ok bool, detail string)) {
	meshDir := strings.TrimSpace(cfg.MeshDir)
	if meshDir == "" {
		return
	}
	if err := config.ValidateMeshDir(meshDir); err != nil {
		add("mesh_dir", false, err.Error())
		return
	}
	info, err := os.Stat(meshDir)
	if err != nil {
		add("mesh_dir", false, fmt.Sprintf("%s unavailable: %v", meshDir, err))
		return
	}
	if !info.IsDir() {
		add("mesh_dir", false, fmt.Sprintf("%s is not a directory", meshDir))
		return
	}
	if runtime.GOOS != "windows" {
		if perm := info.Mode().Perm(); perm != 0o700 {
			add("mesh_dir", false, fmt.Sprintf("%s has mode %04o; expected strict 0700 (run `chmod 0700 %s`)", meshDir, perm, meshDir))
			return
		}
	}
	if _, rerr := os.ReadDir(meshDir); rerr != nil {
		add("mesh_dir", false, fmt.Sprintf("%s is not readable: %v", meshDir, rerr))
		return
	}
	probe, werr := os.CreateTemp(meshDir, ".tsubasax-doctor-*")
	if werr != nil {
		add("mesh_dir", false, fmt.Sprintf("%s is not writable: %v", meshDir, werr))
		return
	}
	probePath := probe.Name()
	_ = probe.Close()
	_ = os.Remove(probePath)

	meshDirOK := true
	meshDirDetail := fmt.Sprintf("%s ready (mode 0700, read-write)", meshDir)
	if cfg.DeployMode == config.DeployModeSystemd {
		unitPath := system.UnitPath(a.SystemdDir, system.UnitMainService)
		if raw, uerr := os.ReadFile(unitPath); uerr == nil {
			wantDirective := "ReadWritePaths=" + meshDir
			if !strings.Contains(string(raw), wantDirective) {
				meshDirOK = false
				meshDirDetail = fmt.Sprintf("%s missing %s for ProtectSystem=strict", system.UnitMainService, wantDirective)
			}
		}
	}
	if meshDirOK {
		if out := strings.TrimSpace(cfg.MeshOut); out != "" {
			meshDirDetail += fmt.Sprintf(", out=%s", out)
		}
		if !fileExists(filepath.Join(meshDir, "network")) {
			meshDirDetail = fmt.Sprintf("warning: %s; mesh network not initialized (run `tsubasax-node mesh new` or `tsubasax-node mesh join`)", meshDirDetail)
		}
	}
	add("mesh_dir", meshDirOK, meshDirDetail)
	a.appendMeshRemoteBoundaryDoctorCheck(cfg, meshDir, add)
}

func (a *App) appendMeshRemoteBoundaryDoctorCheck(cfg config.NodeConfig, meshDir string, add func(name string, ok bool, detail string)) {
	sockPath := filepath.Join(filepath.Clean(meshDir), "control.sock")
	sockActive := false
	var sockIssues []string
	if len(sockPath) > config.MaxControlSocketPathLen {
		sockIssues = append(sockIssues, fmt.Sprintf("%s length %d exceeds Unix socket limit (%d bytes)", sockPath, len(sockPath), config.MaxControlSocketPathLen))
	} else if fi, err := os.Lstat(sockPath); err == nil {
		if fi.Mode()&os.ModeSocket == 0 {
			sockIssues = append(sockIssues, fmt.Sprintf("%s exists and is not a Unix domain socket", sockPath))
		} else {
			sockActive = true
			if perm := fi.Mode().Perm(); runtime.GOOS != "windows" && perm&0o007 != 0 {
				sockIssues = append(sockIssues, fmt.Sprintf("%s has overly broad mode %04o (world access must be disabled; expected 0600 or 0660)", sockPath, perm))
			}
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		sockIssues = append(sockIssues, fmt.Sprintf("stat %s failed: %v", sockPath, err))
	}

	if cfg.DeployMode != config.DeployModeSystemd {
		ok := len(sockIssues) == 0
		if !ok {
			a.logger().Warn("mesh remote observation boundary check found control.sock issues",
				logging.KeyEvent, "doctor_mesh_remote_boundary_checked",
				"ok", false,
				"deploy_mode", cfg.DeployMode,
				"mesh_dir", meshDir,
				"control_socket_active", sockActive,
				"protect_system_strict", false,
				"issues", sockIssues,
			)
			add("mesh_remote_boundary", false, strings.Join(sockIssues, "; "))
			return
		}
		a.logger().Info("checked mesh remote observation boundary",
			logging.KeyEvent, "doctor_mesh_remote_boundary_checked",
			"ok", true,
			"deploy_mode", cfg.DeployMode,
			"mesh_dir", meshDir,
			"control_socket_active", sockActive,
			"protect_system_strict", false,
		)
		if sockActive {
			add("mesh_remote_boundary", true, "remote read-only observation ready (control.sock active: /v1/users, /v1/flows, /v1/map, /v1/about); enforce container read_only rootfs and restrict manage rights to trusted nodes")
			return
		}
		add("mesh_remote_boundary", true, "remote read-only observation pending (control.sock absent); enforce container read_only rootfs and restrict manage rights to trusted nodes")
		return
	}

	unitPath := system.UnitPath(a.SystemdDir, system.UnitMainService)
	raw, err := os.ReadFile(unitPath)
	if err != nil {
		a.logger().Warn("mesh remote boundary check could not read systemd unit",
			logging.KeyEvent, "doctor_mesh_remote_boundary_checked",
			"ok", false,
			"deploy_mode", cfg.DeployMode,
			"mesh_dir", meshDir,
			"control_socket_active", sockActive,
			"unit_found", false,
			logging.KeyErr, err,
		)
		add("mesh_remote_boundary", false, fmt.Sprintf("%s unavailable; cannot verify ProtectSystem=strict remote boundary", system.UnitMainService))
		return
	}

	protectStrict, rwPaths := parseSystemdSandboxBoundary(string(raw))
	tsBin := strings.TrimSpace(cfg.TsubasaBin)
	if tsBin == "" {
		tsBin = config.DefaultTsubasaBin
	}
	serverTOML := a.paths().ServerTOMLPath()
	configDir := a.paths().ConfigDir

	meshRW := false
	configExposed := false
	binaryExposed := false
	for _, rw := range rwPaths {
		if pathCoversTarget(rw, meshDir) {
			meshRW = true
		}
		if pathCoversTarget(rw, serverTOML) || pathCoversTarget(rw, configDir) {
			configExposed = true
		}
		if pathCoversTarget(rw, tsBin) {
			binaryExposed = true
		}
	}

	issues := append([]string(nil), sockIssues...)
	if !protectStrict {
		issues = append(issues, fmt.Sprintf("%s missing ProtectSystem=strict (remote Keeper write routes are not sandboxed)", system.UnitMainService))
	}
	if !meshRW {
		issues = append(issues, fmt.Sprintf("%s missing ReadWritePaths=%s", system.UnitMainService, meshDir))
	}
	if configExposed {
		issues = append(issues, "ReadWritePaths exposes server.toml (remote Keeper POST /v1/settings could bypass tsubasax-node)")
	}
	if binaryExposed {
		issues = append(issues, "ReadWritePaths exposes tsubasa-tun binary (remote Keeper POST /v1/update could bypass tsubasax-node)")
	}

	if len(issues) > 0 {
		a.logger().Warn("mesh remote observation boundary check found sandbox issues",
			logging.KeyEvent, "doctor_mesh_remote_boundary_checked",
			"ok", false,
			"deploy_mode", cfg.DeployMode,
			"mesh_dir", meshDir,
			"control_socket_active", sockActive,
			"protect_system_strict", protectStrict,
			"mesh_rw_scoped", meshRW,
			"config_write_blocked", !configExposed,
			"binary_write_blocked", !binaryExposed,
			"issues", issues,
		)
		add("mesh_remote_boundary", false, strings.Join(issues, "; "))
		return
	}

	a.logger().Info("checked mesh remote observation boundary",
		logging.KeyEvent, "doctor_mesh_remote_boundary_checked",
		"ok", true,
		"deploy_mode", cfg.DeployMode,
		"mesh_dir", meshDir,
		"control_socket_active", sockActive,
		"protect_system_strict", protectStrict,
		"mesh_rw_scoped", meshRW,
		"config_write_blocked", true,
		"binary_write_blocked", true,
	)
	if sockActive {
		add("mesh_remote_boundary", true, "remote read-only observation ready (control.sock active: /v1/users, /v1/flows, /v1/map, /v1/about); ProtectSystem=strict blocks remote config/binary writes")
		return
	}
	add("mesh_remote_boundary", true, "remote read-only observation pending (control.sock absent; start or reload tsubasax-node.service to serve /v1/users, /v1/flows, /v1/map, /v1/about); ProtectSystem=strict blocks remote config/binary writes")
}

func parseSystemdSandboxBoundary(unitText string) (protectStrict bool, rwPaths []string) {
	for line := range strings.SplitSeq(unitText, "\n") {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") || strings.HasPrefix(trimmed, ";") {
			continue
		}
		if trimmed == "ProtectSystem=strict" {
			protectStrict = true
			continue
		}
		val, ok := strings.CutPrefix(trimmed, "ReadWritePaths=")
		if !ok {
			continue
		}
		for field := range strings.FieldsSeq(val) {
			// Systemd allows '-' (ignore missing) and '+' (root-relative) prefixes on path directives.
			clean := strings.TrimLeft(field, "-+")
			if clean != "" {
				rwPaths = append(rwPaths, filepath.Clean(clean))
			}
		}
	}
	return protectStrict, rwPaths
}

func pathCoversTarget(rwPath, target string) bool {
	rw := filepath.Clean(strings.TrimSpace(rwPath))
	dst := filepath.Clean(strings.TrimSpace(target))
	if rw == "" || rw == "." || dst == "" || dst == "." {
		return false
	}
	if rw == dst {
		return true
	}
	rel, err := filepath.Rel(rw, dst)
	if err != nil {
		return false
	}
	return rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
}
