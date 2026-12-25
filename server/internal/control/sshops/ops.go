package sshops

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"path"
	"strconv"
	"strings"
	"time"

	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	nodeapp "github.com/shiyang1026/TsubasaX/server/internal/node/app"
	nodeconfig "github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
)

const (
	defaultReloadVerifyDelay = 1200 * time.Millisecond
	remoteNotFoundExitCode   = 44
)

var ErrNoPeersForNode = errors.New("no authorized users match node")

type NodeSnapshot struct {
	HasNodeConfig bool
	NodeConfig    nodeconfig.NodeConfig
	HasPeers      bool
	PeersRaw      []byte
	Peers         []peers.Peer
}

type ProbeResult struct {
	Status  *nodeapp.StatusReport
	Doctor  *nodeapp.DoctorReport
	Latency time.Duration
}

type Operator struct {
	Dialer            Dialer
	ReloadVerifyDelay time.Duration
}

func NewOperator(dialer Dialer) *Operator {
	if dialer == nil {
		dialer = NewSSHDialer()
	}
	return &Operator{
		Dialer:            dialer,
		ReloadVerifyDelay: defaultReloadVerifyDelay,
	}
}

// readRemoteFile distinguishes "file does not exist" (exit 44) from I/O, permission,
// sudo, or SSH transport errors so rollback never deletes an existing peers.toml by mistake.
func readRemoteFile(ctx context.Context, sess RemoteSession, sudo bool, targetPath string) (data []byte, exists bool, err error) {
	if err := model.ValidateSafeRemotePath(targetPath); err != nil {
		return nil, false, err
	}
	script := fmt.Sprintf(`set -eu
target="$1"
if [ ! -e "$target" ]; then
  exit %d
fi
cat "$target"
`, remoteNotFoundExitCode)
	res, runErr := sess.Run(ctx, BuildCommand(sudo, "sh", "-c", script, "--", targetPath), nil)
	if runErr != nil {
		if res.ExitCode == remoteNotFoundExitCode {
			return nil, false, nil
		}
		return nil, false, fmt.Errorf("read remote %s failed: %w (%s)", targetPath, runErr, summarizeStderr(res.Stderr))
	}
	return res.Stdout, true, nil
}

func (o *Operator) FetchSnapshot(ctx context.Context, node model.Node) (NodeSnapshot, error) {
	sess, err := o.Dialer.Dial(ctx, node)
	if err != nil {
		return NodeSnapshot{}, err
	}
	defer func() { _ = sess.Close() }()

	return o.fetchSnapshotWithSession(ctx, sess, node)
}

func (o *Operator) fetchSnapshotWithSession(ctx context.Context, sess RemoteSession, node model.Node) (NodeSnapshot, error) {
	cfgDir := node.SSH.EffectiveConfigDir()
	nodeJSONPath := path.Join(cfgDir, "node.json")
	peersPath := path.Join(cfgDir, "peers.toml")

	var snap NodeSnapshot

	nodeRaw, nodeExists, err := readRemoteFile(ctx, sess, node.SSH.Sudo, nodeJSONPath)
	if err != nil {
		return NodeSnapshot{}, err
	}
	if nodeExists && len(nodeRaw) > 0 {
		var cfg nodeconfig.NodeConfig
		if uerr := json.Unmarshal(nodeRaw, &cfg); uerr != nil {
			return NodeSnapshot{}, fmt.Errorf("parse remote node.json on %s: %w", node.ID, uerr)
		}
		snap.HasNodeConfig = true
		snap.NodeConfig = cfg
	}

	peersRaw, peersExists, err := readRemoteFile(ctx, sess, node.SSH.Sudo, peersPath)
	if err != nil {
		return NodeSnapshot{}, err
	}
	if peersExists {
		snap.HasPeers = true
		snap.PeersRaw = peersRaw
		if len(peersRaw) > 0 {
			if parsed, perr := peers.Parse(peersRaw); perr == nil {
				snap.Peers = parsed
			}
		}
	}
	return snap, nil
}

// SyncPeersAtomic writes peers.toml via stdin to a same-directory temporary file,
// atomically moves it into place, reloads the node service, and verifies health.
// On any failure after replacing peers.toml, it restores the previous snapshot and reloads.
func (o *Operator) SyncPeersAtomic(ctx context.Context, node model.Node, desiredPeers []byte, reload bool) (prevSnapshot []byte, hadPrev bool, err error) {
	if _, perr := peers.Parse(desiredPeers); perr != nil {
		return nil, false, fmt.Errorf("validate desired peers.toml before sync: %w", perr)
	}

	sess, err := o.Dialer.Dial(ctx, node)
	if err != nil {
		return nil, false, err
	}
	defer func() { _ = sess.Close() }()

	snap, snapErr := o.fetchSnapshotWithSession(ctx, sess, node)
	if snapErr != nil {
		return nil, false, fmt.Errorf("capture remote snapshot before sync on %s: %w", node.ID, snapErr)
	}
	return o.syncWithSession(ctx, sess, node, snap, desiredPeers, reload)
}

// SyncPeersWithBuilder performs snapshot fetch, peers rendering, atomic write, reload,
// and verification inside a single SSH session so remote state cannot drift between steps.
func (o *Operator) SyncPeersWithBuilder(
	ctx context.Context,
	node model.Node,
	ensureInstalled bool,
	reload bool,
	buildFn func(snap NodeSnapshot) (desiredPeers []byte, err error),
) (prevSnapshot []byte, hadPrev bool, err error) {
	sess, err := o.Dialer.Dial(ctx, node)
	if err != nil {
		return nil, false, err
	}
	defer func() { _ = sess.Close() }()

	snap, err := o.fetchSnapshotWithSession(ctx, sess, node)
	if err != nil {
		return nil, false, fmt.Errorf("capture remote snapshot on %s: %w", node.ID, err)
	}

	if ensureInstalled && !snap.HasNodeConfig {
		cfg, ierr := o.installWithSession(ctx, sess, node)
		if ierr != nil {
			return nil, false, ierr
		}
		snap.HasNodeConfig = true
		snap.NodeConfig = cfg
		// Re-read peers.toml created by initial install for accurate rollback snapshot.
		peersPath := path.Join(node.SSH.EffectiveConfigDir(), "peers.toml")
		if raw, exists, rerr := readRemoteFile(ctx, sess, node.SSH.Sudo, peersPath); rerr == nil && exists {
			snap.HasPeers = true
			snap.PeersRaw = raw
			if parsed, perr := peers.Parse(raw); perr == nil {
				snap.Peers = parsed
			}
		}
	}

	desiredPeers, err := buildFn(snap)
	if err != nil {
		return snap.PeersRaw, snap.HasPeers, err
	}
	if _, perr := peers.Parse(desiredPeers); perr != nil {
		return snap.PeersRaw, snap.HasPeers, fmt.Errorf("validate desired peers.toml before sync: %w", perr)
	}
	return o.syncWithSession(ctx, sess, node, snap, desiredPeers, reload)
}

func (o *Operator) syncWithSession(
	ctx context.Context,
	sess RemoteSession,
	node model.Node,
	snap NodeSnapshot,
	desiredPeers []byte,
	reload bool,
) (prevSnapshot []byte, hadPrev bool, err error) {
	cfgDir := node.SSH.EffectiveConfigDir()
	peersPath := path.Join(cfgDir, "peers.toml")
	prevSnapshot = snap.PeersRaw
	hadPrev = snap.HasPeers

	if err := writeRemoteFileAtomic(ctx, sess, node.SSH.Sudo, cfgDir, peersPath, desiredPeers); err != nil {
		return prevSnapshot, hadPrev, fmt.Errorf("write remote peers.toml: %w", err)
	}

	if !reload {
		return prevSnapshot, hadPrev, nil
	}

	if err := o.reloadAndVerify(ctx, sess, node); err != nil {
		rbCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), DefaultCmdTimeout)
		defer cancel()
		if rbErr := o.restoreWithSession(rbCtx, sess, node, prevSnapshot, hadPrev, true); rbErr != nil {
			return prevSnapshot, hadPrev, fmt.Errorf("%w (local rollback failed: %w)", err, rbErr)
		}
		return prevSnapshot, hadPrev, fmt.Errorf("%w (rolled back node %s)", err, node.ID)
	}

	return prevSnapshot, hadPrev, nil
}

// RestorePeers restores a previously captured peers.toml snapshot on the remote node.
func (o *Operator) RestorePeers(ctx context.Context, node model.Node, snapshot []byte, existed bool, reload bool) error {
	sess, err := o.Dialer.Dial(ctx, node)
	if err != nil {
		return err
	}
	defer func() { _ = sess.Close() }()
	return o.restoreWithSession(ctx, sess, node, snapshot, existed, reload)
}

func (o *Operator) restoreWithSession(ctx context.Context, sess RemoteSession, node model.Node, snapshot []byte, existed bool, reload bool) error {
	cfgDir := node.SSH.EffectiveConfigDir()
	peersPath := path.Join(cfgDir, "peers.toml")
	if existed {
		if err := writeRemoteFileAtomic(ctx, sess, node.SSH.Sudo, cfgDir, peersPath, snapshot); err != nil {
			return fmt.Errorf("restore remote peers.toml: %w", err)
		}
	} else {
		if _, err := sess.Run(ctx, BuildCommand(node.SSH.Sudo, "rm", "-f", peersPath), nil); err != nil {
			return fmt.Errorf("remove newly created peers.toml during rollback: %w", err)
		}
	}
	if reload {
		if _, err := o.reloadService(ctx, sess, node); err != nil {
			return fmt.Errorf("reload service after rollback: %w", err)
		}
	}
	return nil
}

// writeRemoteFileAtomic streams content strictly over stdin so secrets never appear in remote process argv.
func writeRemoteFileAtomic(ctx context.Context, sess RemoteSession, sudo bool, dir, targetPath string, content []byte) error {
	if err := model.ValidateSafeRemotePath(dir); err != nil {
		return err
	}
	if err := model.ValidateSafeRemotePath(targetPath); err != nil {
		return err
	}
	script := `set -eu
dir="$1"
target="$2"
mkdir -p "$dir"
umask 077
tmp="$(mktemp "${dir}/.peers.toml.tmp.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
cat > "$tmp"
chmod 0600 "$tmp"
mv -f "$tmp" "$target"
trap - EXIT
`
	cmd := BuildCommand(sudo, "sh", "-c", script, "--", dir, targetPath)
	res, err := sess.Run(ctx, cmd, content)
	if err != nil {
		return fmt.Errorf("atomic remote write %s failed: %w (%s)", targetPath, err, summarizeStderr(res.Stderr))
	}
	return nil
}

func dockerContainerName(node model.Node) string {
	if node.SSH.DockerContainer != "" {
		return node.SSH.DockerContainer
	}
	return "tsubasax-node"
}

func isUnsupportedSubcommand(res ExecResult) bool {
	if res.ExitCode == 127 {
		return true
	}
	return res.ExitCode == 2 && strings.Contains(strings.ToLower(string(res.Stderr)), "unknown command")
}

// reloadService prefers zero-downtime hot reload via `tsubasax-node reload --json`
// (which posts to the tsubasa-tun Unix control socket) and falls back to full service
// restart only when the remote node does not yet support hot reload or (in Docker mode)
// when the control socket is unavailable.
func (o *Operator) reloadService(ctx context.Context, sess RemoteSession, node model.Node) (hotReloaded bool, err error) {
	reloadCmd := o.buildNodeCommand(node,
		"reload",
		"--config-dir", node.SSH.EffectiveConfigDir(),
		"--state-dir", node.SSH.EffectiveStateDir(),
		"--json",
	)
	res, rerr := sess.Run(ctx, reloadCmd, nil)
	if ctx.Err() != nil {
		return false, ctx.Err()
	}
	if rerr == nil && len(res.Stdout) > 0 {
		var rep nodeapp.ReloadResult
		if jerr := json.Unmarshal(res.Stdout, &rep); jerr == nil {
			switch rep.Method {
			case "control_socket":
				return true, nil
			case "systemd_restart":
				return false, nil
			}
		}
	}

	switch node.EffectiveDeployMode() {
	case nodeconfig.DeployModeDocker:
		container := dockerContainerName(node)
		dRes, dErr := sess.Run(ctx, BuildCommand(node.SSH.Sudo, "docker", "restart", container), nil)
		if dErr != nil {
			return false, fmt.Errorf("docker restart %s failed: %w (%s)", container, dErr, summarizeStderr(dRes.Stderr))
		}
		return false, nil
	default:
		// In systemd mode `tsubasax-node reload` already attempted control-socket reload
		// and its own systemd restart fallback; only fall back here when the remote binary
		// is too old to recognize the `reload` subcommand.
		if rerr != nil && !isUnsupportedSubcommand(res) {
			return false, fmt.Errorf("tsubasax-node reload failed: %w (%s)", rerr, summarizeStderr(res.Stderr))
		}
		sRes, sErr := sess.Run(ctx, BuildCommand(node.SSH.Sudo, "systemctl", "restart", "tsubasax-node.service"), nil)
		if sErr != nil {
			return false, fmt.Errorf("systemctl restart tsubasax-node.service failed: %w (%s)", sErr, summarizeStderr(sRes.Stderr))
		}
		return false, nil
	}
}

func (o *Operator) buildNodeCommand(node model.Node, subArgs ...string) string {
	nodeBin := node.SSH.EffectiveNodeBin()
	if node.EffectiveDeployMode() == nodeconfig.DeployModeDocker {
		args := make([]string, 0, len(subArgs)+4)
		args = append(args, "docker", "exec", dockerContainerName(node), nodeBin)
		args = append(args, subArgs...)
		return BuildCommand(node.SSH.Sudo, args...)
	}
	args := make([]string, 0, len(subArgs)+1)
	args = append(args, nodeBin)
	args = append(args, subArgs...)
	return BuildCommand(node.SSH.Sudo, args...)
}

func (o *Operator) reloadAndVerify(ctx context.Context, sess RemoteSession, node model.Node) error {
	hotReloaded, err := o.reloadService(ctx, sess, node)
	if err != nil {
		return err
	}
	if !hotReloaded {
		if o.ReloadVerifyDelay > 0 {
			timer := time.NewTimer(o.ReloadVerifyDelay)
			select {
			case <-timer.C:
			case <-ctx.Done():
				timer.Stop()
				return ctx.Err()
			}
		}

		if node.EffectiveDeployMode() == nodeconfig.DeployModeDocker {
			container := dockerContainerName(node)
			res, checkErr := sess.Run(ctx, BuildCommand(node.SSH.Sudo, "docker", "inspect", "-f", "{{.State.Running}}", container), nil)
			if checkErr != nil || strings.TrimSpace(string(res.Stdout)) != "true" {
				return fmt.Errorf("docker container %s unhealthy after reload (running=%q)", container, strings.TrimSpace(string(res.Stdout)))
			}
		} else {
			res, checkErr := sess.Run(ctx, BuildCommand(node.SSH.Sudo, "systemctl", "is-active", "tsubasax-node.service"), nil)
			state := strings.TrimSpace(string(res.Stdout))
			if checkErr != nil || state != "active" {
				return fmt.Errorf("tsubasax-node.service unhealthy after reload (state=%q)", state)
			}
		}
	}

	cmd := o.buildNodeCommand(node,
		"doctor",
		"--config-dir", node.SSH.EffectiveConfigDir(),
		"--state-dir", node.SSH.EffectiveStateDir(),
		"--json",
	)
	res, err := sess.Run(ctx, cmd, nil)
	if len(res.Stdout) > 0 {
		var rep nodeapp.DoctorReport
		if jerr := json.Unmarshal(res.Stdout, &rep); jerr == nil {
			if !rep.Healthy {
				return fmt.Errorf("tsubasax-node doctor reported unhealthy after reload: %s", failedDoctorChecks(rep))
			}
			return nil
		}
	}
	if err != nil {
		return fmt.Errorf("tsubasax-node doctor failed after reload: %w (%s)", err, summarizeStderr(res.Stderr))
	}
	return nil
}

func (o *Operator) ProbeNode(ctx context.Context, node model.Node) (ProbeResult, error) {
	start := time.Now()
	sess, err := o.Dialer.Dial(ctx, node)
	if err != nil {
		return ProbeResult{Latency: time.Since(start)}, err
	}
	defer func() { _ = sess.Close() }()

	cfgDir := node.SSH.EffectiveConfigDir()
	stateDir := node.SSH.EffectiveStateDir()

	// Prefer single-roundtrip `probe --json` which collects status and doctor together.
	probeCmd := o.buildNodeCommand(node, "probe", "--config-dir", cfgDir, "--state-dir", stateDir, "--json")
	probeRes, probeErr := sess.Run(ctx, probeCmd, nil)
	if ctx.Err() != nil {
		return ProbeResult{Latency: time.Since(start)}, ctx.Err()
	}
	if len(probeRes.Stdout) > 0 {
		var combined nodeapp.ProbeReport
		if jerr := json.Unmarshal(probeRes.Stdout, &combined); jerr == nil && (combined.Status != nil || len(combined.Doctor.Checks) > 0) {
			doc := combined.Doctor
			return ProbeResult{
				Status:  combined.Status,
				Doctor:  &doc,
				Latency: time.Since(start),
			}, nil
		}
	}
	if probeErr != nil && !isUnsupportedSubcommand(probeRes) {
		return ProbeResult{Latency: time.Since(start)}, fmt.Errorf("probe node %s via tsubasax-node: %w (%s)", node.ID, probeErr, summarizeStderr(probeRes.Stderr))
	}

	var out ProbeResult
	statusCmd := o.buildNodeCommand(node, "status", "--config-dir", cfgDir, "--state-dir", stateDir, "--json")
	if res, serr := sess.Run(ctx, statusCmd, nil); serr == nil && len(res.Stdout) > 0 {
		var rep nodeapp.StatusReport
		if jerr := json.Unmarshal(res.Stdout, &rep); jerr == nil {
			out.Status = &rep
		}
	}
	if ctx.Err() != nil {
		out.Latency = time.Since(start)
		return out, ctx.Err()
	}

	doctorCmd := o.buildNodeCommand(node, "doctor", "--config-dir", cfgDir, "--state-dir", stateDir, "--json")
	docRes, docErr := sess.Run(ctx, doctorCmd, nil)
	if len(docRes.Stdout) > 0 {
		var rep nodeapp.DoctorReport
		if jerr := json.Unmarshal(docRes.Stdout, &rep); jerr == nil {
			out.Doctor = &rep
		}
	}
	out.Latency = time.Since(start)
	if out.Status == nil && out.Doctor == nil {
		if docErr != nil {
			return out, fmt.Errorf("probe node %s via tsubasax-node: %w (%s)", node.ID, docErr, summarizeStderr(docRes.Stderr))
		}
		return out, fmt.Errorf("probe node %s returned empty diagnostics", node.ID)
	}
	return out, nil
}

// EnsureNodeInstalled checks if node.json exists remotely; if missing, runs `tsubasax-node install --json`.
func (o *Operator) EnsureNodeInstalled(ctx context.Context, node model.Node) (nodeconfig.NodeConfig, bool, error) {
	sess, err := o.Dialer.Dial(ctx, node)
	if err != nil {
		return nodeconfig.NodeConfig{}, false, err
	}
	defer func() { _ = sess.Close() }()

	snap, err := o.fetchSnapshotWithSession(ctx, sess, node)
	if err != nil {
		return nodeconfig.NodeConfig{}, false, err
	}
	if snap.HasNodeConfig {
		return snap.NodeConfig, false, nil
	}
	cfg, err := o.installWithSession(ctx, sess, node)
	return cfg, err == nil, err
}

func (o *Operator) installWithSession(ctx context.Context, sess RemoteSession, node model.Node) (nodeconfig.NodeConfig, error) {
	args := []string{
		node.SSH.EffectiveNodeBin(),
		"install",
		"--config-dir", node.SSH.EffectiveConfigDir(),
		"--state-dir", node.SSH.EffectiveStateDir(),
		"--name", node.Name,
		"--mode", node.EffectiveDeployMode(),
		"--host", node.PublicHost,
		"--udp-port", strconv.Itoa(int(node.UDPPort)),
		"--tcp-port", strconv.Itoa(int(node.TCPPort)),
		"--tun-cidr", node.EffectiveTunCIDR(),
		"--obfs=" + strconv.FormatBool(node.Obfs),
		"--json",
	}
	if node.UDPPortEnd > node.UDPPort {
		args = append(args, "--udp-port-end", strconv.Itoa(int(node.UDPPortEnd)))
	}
	if node.HopRange != "" {
		args = append(args, "--hop-range", node.HopRange)
	} else {
		args = append(args, "--hop-range", "off")
	}
	if node.SNI != "" {
		args = append(args, "--sni", node.SNI)
	}
	if node.TLSMode == nodeconfig.TLSModeACME {
		domain := node.SNI
		if domain == "" {
			domain = node.PublicHost
		}
		args = append(args, "--domain", domain)
	}
	if node.ObfsPrefix != "" {
		args = append(args, "--obfs-prefix", node.ObfsPrefix)
	}
	if node.TunCIDR6 != "" {
		args = append(args, "--tun-cidr6", node.TunCIDR6)
	}

	res, err := sess.Run(ctx, BuildCommand(node.SSH.Sudo, args...), nil)
	if err != nil {
		return nodeconfig.NodeConfig{}, fmt.Errorf("remote tsubasax-node install on %s failed: %w (%s)", node.ID, err, summarizeStderr(res.Stderr))
	}
	var inst nodeapp.InstallResult
	if err := json.Unmarshal(res.Stdout, &inst); err != nil {
		return nodeconfig.NodeConfig{}, fmt.Errorf("parse remote install output on %s: %w", node.ID, err)
	}
	return inst.Config, nil
}

func failedDoctorChecks(rep nodeapp.DoctorReport) string {
	var failed []string
	for _, c := range rep.Checks {
		if !c.OK {
			failed = append(failed, c.Name+": "+c.Detail)
		}
	}
	if len(failed) == 0 {
		return "unknown doctor failure"
	}
	return strings.Join(failed, "; ")
}

func summarizeStderr(stderr []byte) string {
	s := strings.TrimSpace(string(stderr))
	if s == "" {
		return "no stderr"
	}
	if len(s) > 256 {
		s = s[:256] + "..."
	}
	return strings.ReplaceAll(s, "\n", " ")
}
