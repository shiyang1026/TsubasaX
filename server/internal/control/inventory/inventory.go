package inventory

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"go.yaml.in/yaml/v3"

	"github.com/shiyang1026/TsubasaX/server/internal/control/health"
	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	"github.com/shiyang1026/TsubasaX/server/internal/control/sshops"
	"github.com/shiyang1026/TsubasaX/server/internal/control/sub"
	"github.com/shiyang1026/TsubasaX/server/internal/control/syncer"
	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
	"github.com/shiyang1026/TsubasaX/server/internal/node/system"
)

type Defaults struct {
	SSHUser           string `yaml:"ssh_user,omitempty"`
	SSHPort           uint16 `yaml:"ssh_port,omitempty"`
	SSHKey            string `yaml:"ssh_key,omitempty"`
	KnownHosts        string `yaml:"known_hosts,omitempty"`
	Sudo              bool   `yaml:"sudo,omitempty"`
	ConfigDir         string `yaml:"config_dir,omitempty"`
	StateDir          string `yaml:"state_dir,omitempty"`
	NodeBin           string `yaml:"tsubasax_node_bin,omitempty"`
	Concurrency       int    `yaml:"concurrency,omitempty"`
	RollbackOnFailure *bool  `yaml:"rollback_on_failure,omitempty"`
}

type NodeSpec struct {
	ID               string          `yaml:"id"`
	Name             string          `yaml:"name,omitempty"`
	Region           string          `yaml:"region,omitempty"`
	Tags             []string        `yaml:"tags,omitempty"`
	Enabled          *bool           `yaml:"enabled,omitempty"`
	PublicHost       string          `yaml:"public_host"`
	UDPPort          uint16          `yaml:"udp_port,omitempty"`
	UDPPortEnd       uint16          `yaml:"udp_port_end,omitempty"`
	TCPPort          uint16          `yaml:"tcp_port,omitempty"`
	HopRange         string          `yaml:"hop_range,omitempty"`
	SNI              string          `yaml:"sni,omitempty"`
	TLSMode          string          `yaml:"tls_mode,omitempty"`
	TLSPin           string          `yaml:"tls_pin,omitempty"`
	Obfs             *bool           `yaml:"obfs,omitempty"`
	ObfsPrefix       string          `yaml:"obfs_prefix,omitempty"`
	Transport        string          `yaml:"transport,omitempty"`
	Look             string          `yaml:"look,omitempty"`
	LookSite         string          `yaml:"look_site,omitempty"`
	Via              string          `yaml:"via,omitempty"`
	CarryListen      string          `yaml:"carry_listen,omitempty"`
	CarryPassword    string          `yaml:"carry_password,omitempty"`
	CarryPasswordEnv string          `yaml:"carry_password_env,omitempty"`
	ClientToClient   bool            `yaml:"client_to_client,omitempty"`
	NoTailRepair     bool            `yaml:"no_tail_repair,omitempty"`
	Also             []string        `yaml:"also,omitempty"`
	TunCIDR          string          `yaml:"tun_cidr,omitempty"`
	TunCIDR6         string          `yaml:"tun_cidr6,omitempty"`
	DeployMode       string          `yaml:"deploy_mode,omitempty"`
	SSH              model.SSHConfig `yaml:"ssh,omitempty"`
}

type UserSpec struct {
	Name              string    `yaml:"name"`
	Password          string    `yaml:"password,omitempty"`
	PasswordEnv       string    `yaml:"password_env,omitempty"`
	IPs               []string  `yaml:"ips,omitempty"`
	StreamsOnly       bool      `yaml:"streams_only,omitempty"`
	To                string    `yaml:"to,omitempty"`
	Enabled           *bool     `yaml:"enabled,omitempty"`
	RefuseReason      string    `yaml:"refuse_reason,omitempty"`
	NodeTags          []string  `yaml:"node_tags,omitempty"`
	TrafficQuotaBytes uint64    `yaml:"traffic_quota_bytes,omitempty"`
	ExpiresAt         time.Time `yaml:"expires_at,omitempty"`
}

type File struct {
	Version  int        `yaml:"version"`
	Defaults Defaults   `yaml:"defaults,omitempty"`
	Nodes    []NodeSpec `yaml:"nodes"`
	Users    []UserSpec `yaml:"users"`
}

// LocalState stores generated or rotated user passwords in a 0600 sidecar file
// next to nodes.yaml so hand-authored YAML comments remain untouched.
type LocalState struct {
	Version       int               `json:"version"`
	UserPasswords map[string]string `json:"user_passwords"`
	NodeTLSPins   map[string]string `json:"node_tls_pins,omitempty"`
	UpdatedAt     time.Time         `json:"updated_at"`
}

type Loaded struct {
	Path      string
	StatePath string
	Defaults  Defaults
	Nodes     []model.Node
	Users     []model.User
	State     LocalState
	Dirty     bool
}

func DefaultStatePath(inventoryPath string) string {
	dir := filepath.Dir(inventoryPath)
	base := strings.TrimSuffix(filepath.Base(inventoryPath), filepath.Ext(inventoryPath))
	return filepath.Join(dir, "."+base+".state.json")
}

func Load(inventoryPath, statePath string) (*Loaded, error) {
	cleanPath := filepath.Clean(inventoryPath)
	raw, err := os.ReadFile(cleanPath)
	if err != nil {
		return nil, fmt.Errorf("read inventory %s: %w", cleanPath, err)
	}
	var f File
	if uerr := yaml.Unmarshal(raw, &f); uerr != nil {
		return nil, fmt.Errorf("parse inventory %s: %w", cleanPath, uerr)
	}
	if f.Version <= 0 {
		f.Version = model.SchemaVersion
	}

	if strings.TrimSpace(statePath) == "" {
		statePath = DefaultStatePath(cleanPath)
	}
	localState, err := loadLocalState(statePath)
	if err != nil {
		return nil, err
	}

	nodes := make([]model.Node, 0, len(f.Nodes))
	for _, spec := range f.Nodes {
		enabled := true
		if spec.Enabled != nil {
			enabled = *spec.Enabled
		}
		obfs := true
		if spec.Obfs != nil {
			obfs = *spec.Obfs
		} else if strings.TrimSpace(spec.Look) != "" {
			obfs = false
		}
		carryPW := spec.CarryPassword
		if carryPW == "" && spec.CarryPasswordEnv != "" {
			if err := model.ValidateEnvVarName(spec.CarryPasswordEnv); err != nil {
				return nil, fmt.Errorf("inventory node %q carry_password_env: %w", spec.ID, err)
			}
			carryPW = os.Getenv(spec.CarryPasswordEnv)
		}
		sshCfg := spec.SSH
		if sshCfg.Host != "" {
			if sshCfg.Port == 0 && f.Defaults.SSHPort > 0 {
				sshCfg.Port = f.Defaults.SSHPort
			}
			if sshCfg.User == "" && f.Defaults.SSHUser != "" {
				sshCfg.User = f.Defaults.SSHUser
			}
			if sshCfg.KeyPath == "" && f.Defaults.SSHKey != "" {
				sshCfg.KeyPath = f.Defaults.SSHKey
			}
			if sshCfg.KnownHostsPath == "" && f.Defaults.KnownHosts != "" {
				sshCfg.KnownHostsPath = f.Defaults.KnownHosts
			}
			if !sshCfg.Sudo && f.Defaults.Sudo {
				sshCfg.Sudo = true
			}
			if sshCfg.ConfigDir == "" && f.Defaults.ConfigDir != "" {
				sshCfg.ConfigDir = f.Defaults.ConfigDir
			}
			if sshCfg.StateDir == "" && f.Defaults.StateDir != "" {
				sshCfg.StateDir = f.Defaults.StateDir
			}
			if sshCfg.NodeBin == "" && f.Defaults.NodeBin != "" {
				sshCfg.NodeBin = f.Defaults.NodeBin
			}
		}

		pin := spec.TLSPin
		if pin == "" {
			pin = localState.NodeTLSPins[spec.ID]
		}
		n := model.Node{
			ID:             spec.ID,
			Name:           spec.Name,
			Region:         spec.Region,
			Tags:           spec.Tags,
			Enabled:        enabled,
			PublicHost:     spec.PublicHost,
			UDPPort:        spec.UDPPort,
			UDPPortEnd:     spec.UDPPortEnd,
			TCPPort:        spec.TCPPort,
			HopRange:       spec.HopRange,
			SNI:            spec.SNI,
			TLSMode:        spec.TLSMode,
			TLSPin:         pin,
			Obfs:           obfs,
			ObfsPrefix:     spec.ObfsPrefix,
			Transport:      spec.Transport,
			Look:           spec.Look,
			LookSite:       spec.LookSite,
			Via:            spec.Via,
			CarryListen:    spec.CarryListen,
			CarryPassword:  carryPW,
			ClientToClient: spec.ClientToClient,
			NoTailRepair:   spec.NoTailRepair,
			Also:           spec.Also,
			TunCIDR:        spec.TunCIDR,
			TunCIDR6:       spec.TunCIDR6,
			DeployMode:     spec.DeployMode,
			SSH:            sshCfg,
		}
		if err := n.NormalizeAndValidate(); err != nil {
			return nil, fmt.Errorf("inventory node %q: %w", spec.ID, err)
		}
		nodes = append(nodes, n)
	}

	users := make([]model.User, 0, len(f.Users))
	stateDirty := false
	for _, spec := range f.Users {
		enabled := true
		if spec.Enabled != nil {
			enabled = *spec.Enabled
		}
		pw, changed, err := resolveUserPassword(spec, localState)
		if err != nil {
			return nil, fmt.Errorf("inventory user %q: %w", spec.Name, err)
		}
		if changed {
			stateDirty = true
		}
		u := model.User{
			Name:              spec.Name,
			Password:          pw,
			IPs:               spec.IPs,
			StreamsOnly:       spec.StreamsOnly,
			To:                spec.To,
			Enabled:           enabled,
			RefuseReason:      spec.RefuseReason,
			NodeTags:          spec.NodeTags,
			TrafficQuotaBytes: spec.TrafficQuotaBytes,
			ExpiresAt:         spec.ExpiresAt.UTC(),
		}
		if err := u.NormalizeAndValidate(); err != nil {
			return nil, fmt.Errorf("inventory user %q: %w", spec.Name, err)
		}
		users = append(users, u)
	}

	st := model.State{
		Version: model.SchemaVersion,
		Nodes:   nodes,
		Users:   users,
	}
	if err := st.Validate(); err != nil {
		return nil, fmt.Errorf("validate inventory: %w", err)
	}

	loaded := &Loaded{
		Path:      cleanPath,
		StatePath: statePath,
		Defaults:  f.Defaults,
		Nodes:     st.Nodes,
		Users:     st.Users,
		State:     localState,
		Dirty:     stateDirty,
	}
	return loaded, nil
}

func resolveUserPassword(spec UserSpec, st LocalState) (pw string, stateChanged bool, err error) {
	// Precedence: rotated sidecar state > explicit password_env > inline password > auto-generated.
	if existing, ok := st.UserPasswords[spec.Name]; ok && strings.TrimSpace(existing) != "" {
		return existing, false, nil
	}
	if envName := strings.TrimSpace(spec.PasswordEnv); envName != "" {
		if verr := model.ValidateEnvVarName(envName); verr != nil {
			return "", false, verr
		}
		v := strings.TrimSpace(os.Getenv(envName))
		if v == "" {
			return "", false, fmt.Errorf("password_env %s is not set or empty", envName)
		}
		return v, false, nil
	}
	if v := strings.TrimSpace(spec.Password); v != "" {
		return v, false, nil
	}
	generated, err := peers.GeneratePassword()
	if err != nil {
		return "", false, err
	}
	st.UserPasswords[spec.Name] = generated
	return generated, true, nil
}

func loadLocalState(path string) (LocalState, error) {
	raw, err := os.ReadFile(filepath.Clean(path))
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return LocalState{
				Version:       model.SchemaVersion,
				UserPasswords: make(map[string]string),
				NodeTLSPins:   make(map[string]string),
			}, nil
		}
		return LocalState{}, fmt.Errorf("read local state %s: %w", path, err)
	}
	var st LocalState
	if err := json.Unmarshal(raw, &st); err != nil {
		return LocalState{}, fmt.Errorf("parse local state %s: %w", path, err)
	}
	if st.UserPasswords == nil {
		st.UserPasswords = make(map[string]string)
	}
	if st.NodeTLSPins == nil {
		st.NodeTLSPins = make(map[string]string)
	}
	return st, nil
}

func (l *Loaded) SaveState() error {
	unlock, err := system.LockFile(l.StatePath + ".lock")
	if err != nil {
		return fmt.Errorf("lock local state: %w", err)
	}
	defer func() { _ = unlock() }()

	l.State.Version = model.SchemaVersion
	l.State.UpdatedAt = time.Now().UTC()
	raw, err := json.MarshalIndent(l.State, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal local state: %w", err)
	}
	raw = append(raw, '\n')
	if err := system.WriteFileAtomic(l.StatePath, raw, 0o600); err != nil {
		return err
	}
	l.Dirty = false
	return nil
}

type Runner struct {
	Operator *sshops.Operator
	Syncer   *syncer.Syncer
	Logger   *slog.Logger
}

func NewRunner(op *sshops.Operator, logger *slog.Logger) *Runner {
	if op == nil {
		op = sshops.NewOperator(nil)
	}
	if logger == nil {
		logger = slog.Default()
	}
	return &Runner{
		Operator: op,
		Syncer:   syncer.New(op, logger),
		Logger:   logger,
	}
}

type ApplyOptions struct {
	NodeIDs           []string
	Concurrency       int
	DryRun            bool
	NoReload          bool
	RollbackOnFailure *bool
	EnsureInstalled   bool
}

func (r *Runner) Apply(ctx context.Context, inv *Loaded, opts ApplyOptions) (model.SyncRecord, error) {
	conc := opts.Concurrency
	if conc <= 0 {
		conc = inv.Defaults.Concurrency
	}
	rollback := true
	if inv.Defaults.RollbackOnFailure != nil {
		rollback = *inv.Defaults.RollbackOnFailure
	}
	if opts.RollbackOnFailure != nil {
		rollback = *opts.RollbackOnFailure
	}

	var commitFn func(model.SyncRecord) error
	if inv.Dirty && !opts.DryRun {
		commitFn = func(_ model.SyncRecord) error {
			return inv.SaveState()
		}
	}

	return r.Syncer.SyncFleetWithCommit(ctx, inv.Nodes, inv.Users, syncer.SyncOptions{
		Action:            "apply",
		NodeIDs:           opts.NodeIDs,
		Concurrency:       conc,
		DryRun:            opts.DryRun,
		NoReload:          opts.NoReload,
		RollbackOnFailure: rollback,
		EnsureInstalled:   opts.EnsureInstalled,
		SyncNodeConfig:    true,
	}, commitFn)
}

type RotateOptions struct {
	UserName    string
	NewPassword string
	NodeIDs     []string
	Concurrency int
	NoReload    bool
}

// Rotate performs two-phase Commit-After-Sync password rotation for decentralized SSH operations.
// Local sidecar state is persisted inside the commit hook; if persistence fails, updated nodes are rolled back.
func (r *Runner) Rotate(ctx context.Context, inv *Loaded, opts RotateOptions) (model.SyncRecord, error) {
	idx := slices.IndexFunc(inv.Users, func(u model.User) bool { return u.Name == opts.UserName })
	if idx < 0 {
		return model.SyncRecord{}, fmt.Errorf("%w: user %q", model.ErrNotFound, opts.UserName)
	}
	newPW := opts.NewPassword
	if newPW == "" {
		var err error
		newPW, err = peers.GeneratePassword()
		if err != nil {
			return model.SyncRecord{}, err
		}
	}

	candidateUsers := make([]model.User, len(inv.Users))
	for i, u := range inv.Users {
		candidateUsers[i] = u.Clone()
	}
	candidateUsers[idx].Password = newPW
	if err := candidateUsers[idx].NormalizeAndValidate(); err != nil {
		return model.SyncRecord{}, err
	}

	conc := opts.Concurrency
	if conc <= 0 {
		conc = inv.Defaults.Concurrency
	}

	var expectedIDs []string
	allIDs := make(map[string]struct{}, len(inv.Nodes))
	for _, n := range inv.Nodes {
		allIDs[n.ID] = struct{}{}
		if n.Enabled && candidateUsers[idx].MatchesNode(n) {
			expectedIDs = append(expectedIDs, n.ID)
		}
	}
	if len(opts.NodeIDs) > 0 {
		reqSet := make(map[string]struct{}, len(opts.NodeIDs))
		for _, id := range opts.NodeIDs {
			trimmed := strings.TrimSpace(id)
			if trimmed == "" {
				continue
			}
			if _, ok := allIDs[trimmed]; !ok {
				return model.SyncRecord{}, fmt.Errorf("%w: node %q", model.ErrNotFound, trimmed)
			}
			reqSet[trimmed] = struct{}{}
		}
		for _, expID := range expectedIDs {
			if _, ok := reqSet[expID]; !ok {
				return model.SyncRecord{}, fmt.Errorf("%w: rotation nodes must cover all authorized enabled nodes (missing %q)", model.ErrInvalidInput, expID)
			}
		}
	}

	commitLocal := func(_ model.SyncRecord) error {
		prevPW, hadPrev := inv.State.UserPasswords[opts.UserName]
		inv.State.UserPasswords[opts.UserName] = newPW
		if err := inv.SaveState(); err != nil {
			if hadPrev {
				inv.State.UserPasswords[opts.UserName] = prevPW
			} else {
				delete(inv.State.UserPasswords, opts.UserName)
			}
			return fmt.Errorf("persist rotated local state: %w", err)
		}
		inv.Users[idx].Password = newPW
		return nil
	}

	if len(expectedIDs) == 0 {
		rec := model.SyncRecord{
			Action:     "rotate",
			TargetUser: opts.UserName,
			Status:     model.SyncSucceeded,
			StartedAt:  time.Now().UTC(),
			FinishedAt: time.Now().UTC(),
		}
		if err := commitLocal(rec); err != nil {
			rec.Status = model.SyncFailed
			return rec, err
		}
		return rec, nil
	}

	return r.Syncer.SyncFleetWithCommit(ctx, inv.Nodes, candidateUsers, syncer.SyncOptions{
		Action:            "rotate",
		TargetUser:        opts.UserName,
		NodeIDs:           expectedIDs,
		Concurrency:       conc,
		NoReload:          opts.NoReload,
		RollbackOnFailure: true,
	}, commitLocal)
}

func (r *Runner) Status(ctx context.Context, inv *Loaded) model.ClusterHealth {
	stateFn := func() model.State {
		return model.State{
			Version: model.SchemaVersion,
			Nodes:   inv.Nodes,
			Users:   inv.Users,
		}
	}
	prober := &health.DefaultProber{SSH: r.Operator}
	agg := health.NewAggregator(stateFn, prober, health.DefaultProbeInterval, r.Logger)
	agg.ProbeAll(ctx)
	return agg.Snapshot()
}

func (r *Runner) RenderSubscription(inv *Loaded, userName, transportOverride string, asBase64 bool) (sub.RenderedSubscription, error) {
	idx := slices.IndexFunc(inv.Users, func(u model.User) bool { return u.Name == userName })
	if idx < 0 {
		return sub.RenderedSubscription{}, fmt.Errorf("%w: user %q", model.ErrNotFound, userName)
	}
	return sub.Render(inv.Nodes, inv.Users[idx], sub.RenderOptions{
		TransportOverride: transportOverride,
		Base64:            asBase64,
	})
}
