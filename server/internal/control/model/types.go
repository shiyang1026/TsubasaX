package model

import (
	"fmt"
	"maps"
	"math"
	"slices"
	"time"

	nodeconfig "github.com/shiyang1026/TsubasaX/server/internal/node/config"
)

const (
	SchemaVersion      = 1
	MaxSyncHistorySize = 100
	DefaultSSHPort     = 22
	DefaultConcurrency = 5
)

type Role string

const (
	RoleAdmin    Role = "admin"
	RoleReadOnly Role = "readonly"
)

type HealthStatus string

const (
	HealthUnknown   HealthStatus = "unknown"
	HealthHealthy   HealthStatus = "healthy"
	HealthDegraded  HealthStatus = "degraded"
	HealthUnhealthy HealthStatus = "unhealthy"
)

type SyncStatus string

const (
	SyncSucceeded  SyncStatus = "succeeded"
	SyncRolledBack SyncStatus = "rolled_back"
	SyncFailed     SyncStatus = "failed"
)

type NodeUserTrafficCursor struct {
	UploadBytes   uint64    `json:"upload_bytes"`
	DownloadBytes uint64    `json:"download_bytes"`
	Since         time.Time `json:"since,omitzero"`
	UpdatedAt     time.Time `json:"updated_at,omitzero"`
}

type NodeUserUsageSample struct {
	Name            string
	BytesFromClient uint64
	BytesToClient   uint64
	Since           time.Time
}

type State struct {
	Version        int                                         `json:"version"`
	Revision       uint64                                      `json:"revision"`
	Nodes          []Node                                      `json:"nodes"`
	Users          []User                                      `json:"users"`
	APITokens      []APIToken                                  `json:"api_tokens"`
	SubTokens      []SubToken                                  `json:"sub_tokens"`
	SyncHistory    []SyncRecord                                `json:"sync_history,omitempty"`
	TrafficCursors map[string]map[string]NodeUserTrafficCursor `json:"traffic_cursors,omitempty"`
	UpdatedAt      time.Time                                   `json:"updated_at"`
}

func NewState(now time.Time) State {
	if now.IsZero() {
		now = time.Now().UTC()
	}
	return State{
		Version:     SchemaVersion,
		Nodes:       []Node{},
		Users:       []User{},
		APITokens:   []APIToken{},
		SubTokens:   []SubToken{},
		SyncHistory: []SyncRecord{},
		UpdatedAt:   now.UTC(),
	}
}

func (s State) Clone() State {
	out := State{
		Version:     s.Version,
		Revision:    s.Revision,
		Nodes:       make([]Node, len(s.Nodes)),
		Users:       make([]User, len(s.Users)),
		APITokens:   slices.Clone(s.APITokens),
		SubTokens:   make([]SubToken, len(s.SubTokens)),
		SyncHistory: make([]SyncRecord, len(s.SyncHistory)),
		UpdatedAt:   s.UpdatedAt,
	}
	for i, n := range s.Nodes {
		out.Nodes[i] = n.Clone()
	}
	for i, u := range s.Users {
		out.Users[i] = u.Clone()
	}
	for i, st := range s.SubTokens {
		out.SubTokens[i] = st.Clone()
	}
	for i, rec := range s.SyncHistory {
		out.SyncHistory[i] = rec.Clone()
	}
	if len(s.TrafficCursors) > 0 {
		out.TrafficCursors = make(map[string]map[string]NodeUserTrafficCursor, len(s.TrafficCursors))
		for nodeID, perUser := range s.TrafficCursors {
			out.TrafficCursors[nodeID] = maps.Clone(perUser)
		}
	}
	return out
}

// ApplyNodeUsage merges raw per-user byte counters from a node's GET /v1/users
// endpoint into cumulative user totals using per-node high-water marks. A drop in
// counter value or a changed process `since` timestamp is treated as a node restart
// reset so post-restart traffic is added rather than lost.
func (s *State) ApplyNodeUsage(nodeID string, samples []NodeUserUsageSample, observedAt time.Time) bool {
	if nodeID == "" || len(samples) == 0 {
		return false
	}
	userIdxByName := make(map[string]int, len(s.Users))
	for i := range s.Users {
		userIdxByName[s.Users[i].Name] = i
	}
	if observedAt.IsZero() {
		observedAt = time.Now().UTC()
	} else {
		observedAt = observedAt.UTC()
	}

	changed := false
	for _, sample := range samples {
		idx, ok := userIdxByName[sample.Name]
		if !ok {
			continue
		}
		var (
			prev    NodeUserTrafficCursor
			existed bool
		)
		if nodeMap := s.TrafficCursors[nodeID]; nodeMap != nil {
			prev, existed = nodeMap[sample.Name]
		}
		sinceUTC := sample.Since.UTC()
		if sample.Since.IsZero() {
			sinceUTC = time.Time{}
		}
		epochReset := existed && !prev.Since.IsZero() && !sinceUTC.IsZero() && !sinceUTC.Equal(prev.Since)

		var deltaUp, deltaDown uint64
		if !existed || epochReset || sample.BytesFromClient < prev.UploadBytes {
			deltaUp = sample.BytesFromClient
		} else {
			deltaUp = sample.BytesFromClient - prev.UploadBytes
		}
		if !existed || epochReset || sample.BytesToClient < prev.DownloadBytes {
			deltaDown = sample.BytesToClient
		} else {
			deltaDown = sample.BytesToClient - prev.DownloadBytes
		}

		cursorChanged := !existed || epochReset ||
			sample.BytesFromClient != prev.UploadBytes ||
			sample.BytesToClient != prev.DownloadBytes
		if deltaUp == 0 && deltaDown == 0 && !cursorChanged {
			continue
		}

		s.Users[idx].TrafficUpload = saturatingAddUint64(s.Users[idx].TrafficUpload, deltaUp)
		s.Users[idx].TrafficDownload = saturatingAddUint64(s.Users[idx].TrafficDownload, deltaDown)
		if s.TrafficCursors == nil {
			s.TrafficCursors = make(map[string]map[string]NodeUserTrafficCursor)
		}
		if s.TrafficCursors[nodeID] == nil {
			s.TrafficCursors[nodeID] = make(map[string]NodeUserTrafficCursor)
		}
		s.TrafficCursors[nodeID][sample.Name] = NodeUserTrafficCursor{
			UploadBytes:   sample.BytesFromClient,
			DownloadBytes: sample.BytesToClient,
			Since:         sinceUTC,
			UpdatedAt:     observedAt,
		}
		changed = true
	}
	return changed
}

func saturatingAddUint64(a, b uint64) uint64 {
	if a > math.MaxUint64-b {
		return math.MaxUint64
	}
	return a + b
}

type SSHConfig struct {
	Host            string `json:"host,omitempty" yaml:"host,omitempty"`
	Port            uint16 `json:"port,omitempty" yaml:"port,omitempty"`
	User            string `json:"user,omitempty" yaml:"user,omitempty"`
	KeyPath         string `json:"key_path,omitempty" yaml:"key_path,omitempty"`
	PassphraseEnv   string `json:"passphrase_env,omitempty" yaml:"passphrase_env,omitempty"`
	KnownHostsPath  string `json:"known_hosts_path,omitempty" yaml:"known_hosts_path,omitempty"`
	HostKeySHA256   string `json:"host_key_sha256,omitempty" yaml:"host_key_sha256,omitempty"`
	Sudo            bool   `json:"sudo,omitempty" yaml:"sudo,omitempty"`
	ConfigDir       string `json:"config_dir,omitempty" yaml:"config_dir,omitempty"`
	StateDir        string `json:"state_dir,omitempty" yaml:"state_dir,omitempty"`
	NodeBin         string `json:"tsubasax_node_bin,omitempty" yaml:"tsubasax_node_bin,omitempty"`
	DockerContainer string `json:"docker_container,omitempty" yaml:"docker_container,omitempty"`
}

func (c SSHConfig) Configured() bool {
	return c.Host != ""
}

func (c SSHConfig) EffectivePort() uint16 {
	if c.Port == 0 {
		return DefaultSSHPort
	}
	return c.Port
}

func (c SSHConfig) EffectiveUser() string {
	if c.User == "" {
		return "root"
	}
	return c.User
}

func (c SSHConfig) EffectiveConfigDir() string {
	if c.ConfigDir == "" {
		return nodeconfig.DefaultConfigDir
	}
	return c.ConfigDir
}

func (c SSHConfig) EffectiveStateDir() string {
	if c.StateDir == "" {
		return nodeconfig.DefaultStateDir
	}
	return c.StateDir
}

func (c SSHConfig) EffectiveNodeBin() string {
	if c.NodeBin == "" {
		return nodeconfig.DefaultNodeBin
	}
	return c.NodeBin
}

type Node struct {
	ID             string    `json:"id" yaml:"id"`
	Name           string    `json:"name" yaml:"name"`
	Region         string    `json:"region,omitempty" yaml:"region,omitempty"`
	Tags           []string  `json:"tags,omitempty" yaml:"tags,omitempty"`
	Enabled        bool      `json:"enabled" yaml:"enabled"`
	PublicHost     string    `json:"public_host" yaml:"public_host"`
	UDPPort        uint16    `json:"udp_port" yaml:"udp_port"`
	UDPPortEnd     uint16    `json:"udp_port_end,omitempty" yaml:"udp_port_end,omitempty"`
	TCPPort        uint16    `json:"tcp_port,omitempty" yaml:"tcp_port,omitempty"`
	HopRange       string    `json:"hop_range,omitempty" yaml:"hop_range,omitempty"`
	SNI            string    `json:"sni,omitempty" yaml:"sni,omitempty"`
	TLSMode        string    `json:"tls_mode" yaml:"tls_mode"`
	TLSPin         string    `json:"tls_pin,omitempty" yaml:"tls_pin,omitempty"`
	Obfs           bool      `json:"obfs" yaml:"obfs"`
	ObfsPrefix     string    `json:"obfs_prefix,omitempty" yaml:"obfs_prefix,omitempty"`
	Transport      string    `json:"transport,omitempty" yaml:"transport,omitempty"`
	Look           string    `json:"look,omitempty" yaml:"look,omitempty"`
	LookSite       string    `json:"look_site,omitempty" yaml:"look_site,omitempty"`
	Via            string    `json:"via,omitempty" yaml:"via,omitempty"`
	CarryListen    string    `json:"carry_listen,omitempty" yaml:"carry_listen,omitempty"`
	CarryPassword  string    `json:"carry_password,omitempty" yaml:"carry_password,omitempty"`
	ClientToClient bool      `json:"client_to_client,omitempty" yaml:"client_to_client,omitempty"`
	NoTailRepair   bool      `json:"no_tail_repair,omitempty" yaml:"no_tail_repair,omitempty"`
	Also           []string  `json:"also,omitempty" yaml:"also,omitempty"`
	TunCIDR        string    `json:"tun_cidr,omitempty" yaml:"tun_cidr,omitempty"`
	TunCIDR6       string    `json:"tun_cidr6,omitempty" yaml:"tun_cidr6,omitempty"`
	DeployMode     string    `json:"deploy_mode,omitempty" yaml:"deploy_mode,omitempty"`
	SSH            SSHConfig `json:"ssh,omitzero" yaml:"ssh,omitempty"`
	LastSyncedAt   time.Time `json:"last_synced_at,omitzero" yaml:"-"`
	LastSyncHash   string    `json:"last_sync_hash,omitempty" yaml:"-"`
	LastSyncError  string    `json:"last_sync_error,omitempty" yaml:"-"`
	CreatedAt      time.Time `json:"created_at" yaml:"-"`
	UpdatedAt      time.Time `json:"updated_at" yaml:"-"`
}

func (n Node) Clone() Node {
	n.Tags = slices.Clone(n.Tags)
	n.Also = slices.Clone(n.Also)
	return n
}

// EffectiveWireTransport maps the control-plane client transport onto the
// tsubasa-tun server -transport flag (udp | faketcp | auto).
func (n Node) EffectiveWireTransport() string {
	switch n.Transport {
	case "faketcp":
		return nodeconfig.WireTransportFakeTCP
	case "faketcp-auto":
		return nodeconfig.WireTransportAuto
	default:
		return nodeconfig.WireTransportUDP
	}
}

func (n Node) EffectiveTunCIDR() string {
	if n.TunCIDR == "" {
		return nodeconfig.DefaultTunCIDR
	}
	return n.TunCIDR
}

func (n Node) EffectiveDeployMode() string {
	if n.DeployMode == "" {
		return nodeconfig.DeployModeSystemd
	}
	return n.DeployMode
}

type NodeView struct {
	ID                 string    `json:"id"`
	Name               string    `json:"name"`
	Region             string    `json:"region,omitempty"`
	Tags               []string  `json:"tags,omitempty"`
	Enabled            bool      `json:"enabled"`
	PublicHost         string    `json:"public_host"`
	UDPPort            uint16    `json:"udp_port"`
	UDPPortEnd         uint16    `json:"udp_port_end,omitempty"`
	TCPPort            uint16    `json:"tcp_port,omitempty"`
	HopRange           string    `json:"hop_range,omitempty"`
	SNI                string    `json:"sni,omitempty"`
	TLSMode            string    `json:"tls_mode"`
	TLSPin             string    `json:"tls_pin,omitempty"`
	Obfs               bool      `json:"obfs"`
	ObfsPrefix         string    `json:"obfs_prefix,omitempty"`
	Transport          string    `json:"transport,omitempty"`
	Look               string    `json:"look,omitempty"`
	LookSite           string    `json:"look_site,omitempty"`
	CarryListen        string    `json:"carry_listen,omitempty"`
	CarryPasswordSet   bool      `json:"carry_password_set,omitempty"`
	ClientToClient     bool      `json:"client_to_client,omitempty"`
	NoTailRepair       bool      `json:"no_tail_repair,omitempty"`
	Also               []string  `json:"also,omitempty"`
	TunCIDR            string    `json:"tun_cidr,omitempty"`
	TunCIDR6           string    `json:"tun_cidr6,omitempty"`
	DeployMode         string    `json:"deploy_mode,omitempty"`
	SSHConfigured      bool      `json:"ssh_configured"`
	SSHHost            string    `json:"ssh_host,omitempty"`
	SSHPort            uint16    `json:"ssh_port,omitempty"`
	SSHUser            string    `json:"ssh_user,omitempty"`
	SSHHostKeySHA256   string    `json:"ssh_host_key_sha256,omitempty"`
	SSHSudo            bool      `json:"ssh_sudo,omitempty"`
	SSHConfigDir       string    `json:"ssh_config_dir,omitempty"`
	SSHStateDir        string    `json:"ssh_state_dir,omitempty"`
	SSHDockerContainer string    `json:"ssh_docker_container,omitempty"`
	LastSyncedAt       time.Time `json:"last_synced_at,omitzero"`
	LastSyncHash       string    `json:"last_sync_hash,omitempty"`
	LastSyncError      string    `json:"last_sync_error,omitempty"`
	CreatedAt          time.Time `json:"created_at"`
	UpdatedAt          time.Time `json:"updated_at"`
}

func (n Node) View() NodeView {
	v := NodeView{
		ID:               n.ID,
		Name:             n.Name,
		Region:           n.Region,
		Tags:             slices.Clone(n.Tags),
		Enabled:          n.Enabled,
		PublicHost:       n.PublicHost,
		UDPPort:          n.UDPPort,
		UDPPortEnd:       n.UDPPortEnd,
		TCPPort:          n.TCPPort,
		HopRange:         n.HopRange,
		SNI:              n.SNI,
		TLSMode:          n.TLSMode,
		TLSPin:           n.TLSPin,
		Obfs:             n.Obfs,
		ObfsPrefix:       n.ObfsPrefix,
		Transport:        n.Transport,
		Look:             n.Look,
		LookSite:         n.LookSite,
		CarryListen:      n.CarryListen,
		CarryPasswordSet: n.CarryPassword != "",
		ClientToClient:   n.ClientToClient,
		NoTailRepair:     n.NoTailRepair,
		Also:             slices.Clone(n.Also),
		TunCIDR:          n.EffectiveTunCIDR(),
		TunCIDR6:         n.TunCIDR6,
		DeployMode:       n.EffectiveDeployMode(),
		SSHConfigured:    n.SSH.Configured(),
		LastSyncedAt:     n.LastSyncedAt,
		LastSyncHash:     n.LastSyncHash,
		LastSyncError:    n.LastSyncError,
		CreatedAt:        n.CreatedAt,
		UpdatedAt:        n.UpdatedAt,
	}
	if n.SSH.Configured() {
		v.SSHHost = n.SSH.Host
		v.SSHPort = n.SSH.EffectivePort()
		v.SSHUser = n.SSH.EffectiveUser()
		v.SSHHostKeySHA256 = n.SSH.HostKeySHA256
		v.SSHSudo = n.SSH.Sudo
		v.SSHConfigDir = n.SSH.EffectiveConfigDir()
		v.SSHStateDir = n.SSH.EffectiveStateDir()
		v.SSHDockerContainer = n.SSH.DockerContainer
	}
	return v
}

type User struct {
	Name              string    `json:"name" yaml:"name"`
	Password          string    `json:"password" yaml:"password,omitempty"`
	IPs               []string  `json:"ips,omitempty" yaml:"ips,omitempty"`
	StreamsOnly       bool      `json:"streams_only,omitempty" yaml:"streams_only,omitempty"`
	To                string    `json:"to,omitempty" yaml:"to,omitempty"`
	Enabled           bool      `json:"enabled" yaml:"enabled"`
	RefuseReason      string    `json:"refuse_reason,omitempty" yaml:"refuse_reason,omitempty"`
	NodeTags          []string  `json:"node_tags,omitempty" yaml:"node_tags,omitempty"`
	TrafficQuotaBytes uint64    `json:"traffic_quota_bytes,omitempty" yaml:"traffic_quota_bytes,omitempty"`
	TrafficUpload     uint64    `json:"traffic_upload_bytes,omitempty" yaml:"-"`
	TrafficDownload   uint64    `json:"traffic_download_bytes,omitempty" yaml:"-"`
	ExpiresAt         time.Time `json:"expires_at,omitzero" yaml:"expires_at,omitempty"`
	CreatedAt         time.Time `json:"created_at" yaml:"-"`
	UpdatedAt         time.Time `json:"updated_at" yaml:"-"`
	RotatedAt         time.Time `json:"rotated_at,omitzero" yaml:"-"`
}

func (u User) Clone() User {
	u.IPs = slices.Clone(u.IPs)
	u.NodeTags = slices.Clone(u.NodeTags)
	return u
}

// SubscriptionUserInfoHeader renders the standard Subscription-Userinfo header value.
// Returns empty when neither traffic quota, recorded usage, nor expiry is set.
func (u User) SubscriptionUserInfoHeader() string {
	if u.TrafficQuotaBytes == 0 && u.TrafficUpload == 0 && u.TrafficDownload == 0 && u.ExpiresAt.IsZero() {
		return ""
	}
	var expire int64
	if !u.ExpiresAt.IsZero() {
		if ts := u.ExpiresAt.UTC().Unix(); ts > 0 {
			expire = ts
		}
	}
	return fmt.Sprintf("upload=%d; download=%d; total=%d; expire=%d",
		u.TrafficUpload, u.TrafficDownload, u.TrafficQuotaBytes, expire)
}

func (u User) MatchesNode(n Node) bool {
	if len(u.NodeTags) == 0 {
		return true
	}
	for _, want := range u.NodeTags {
		if slices.Contains(n.Tags, want) {
			return true
		}
	}
	return false
}

type UserView struct {
	Name              string    `json:"name"`
	IPs               []string  `json:"ips,omitempty"`
	StreamsOnly       bool      `json:"streams_only,omitempty"`
	To                string    `json:"to,omitempty"`
	Enabled           bool      `json:"enabled"`
	RefuseReason      string    `json:"refuse_reason,omitempty"`
	NodeTags          []string  `json:"node_tags,omitempty"`
	TrafficQuotaBytes uint64    `json:"traffic_quota_bytes,omitempty"`
	TrafficUpload     uint64    `json:"traffic_upload_bytes,omitempty"`
	TrafficDownload   uint64    `json:"traffic_download_bytes,omitempty"`
	ExpiresAt         time.Time `json:"expires_at,omitzero"`
	CreatedAt         time.Time `json:"created_at"`
	UpdatedAt         time.Time `json:"updated_at"`
	RotatedAt         time.Time `json:"rotated_at,omitzero"`
}

func (u User) View() UserView {
	return UserView{
		Name:              u.Name,
		IPs:               slices.Clone(u.IPs),
		StreamsOnly:       u.StreamsOnly,
		To:                u.To,
		Enabled:           u.Enabled,
		RefuseReason:      u.RefuseReason,
		NodeTags:          slices.Clone(u.NodeTags),
		TrafficQuotaBytes: u.TrafficQuotaBytes,
		TrafficUpload:     u.TrafficUpload,
		TrafficDownload:   u.TrafficDownload,
		ExpiresAt:         u.ExpiresAt,
		CreatedAt:         u.CreatedAt,
		UpdatedAt:         u.UpdatedAt,
		RotatedAt:         u.RotatedAt,
	}
}

type APIToken struct {
	ID         string    `json:"id"`
	Name       string    `json:"name"`
	Role       Role      `json:"role"`
	SecretHash string    `json:"secret_hash"`
	Revoked    bool      `json:"revoked"`
	ExpiresAt  time.Time `json:"expires_at,omitzero"`
	LastUsedAt time.Time `json:"last_used_at,omitzero"`
	CreatedAt  time.Time `json:"created_at"`
}

type APITokenView struct {
	ID         string    `json:"id"`
	Name       string    `json:"name"`
	Role       Role      `json:"role"`
	Revoked    bool      `json:"revoked"`
	ExpiresAt  time.Time `json:"expires_at,omitzero"`
	LastUsedAt time.Time `json:"last_used_at,omitzero"`
	CreatedAt  time.Time `json:"created_at"`
}

func (t APIToken) View() APITokenView {
	return APITokenView{
		ID:         t.ID,
		Name:       t.Name,
		Role:       t.Role,
		Revoked:    t.Revoked,
		ExpiresAt:  t.ExpiresAt,
		LastUsedAt: t.LastUsedAt,
		CreatedAt:  t.CreatedAt,
	}
}

type SubToken struct {
	ID                string    `json:"id"`
	Name              string    `json:"name"`
	UserName          string    `json:"user_name"`
	NodeTags          []string  `json:"node_tags,omitempty"`
	TransportOverride string    `json:"transport_override,omitempty"`
	SecretHash        string    `json:"secret_hash"`
	Revoked           bool      `json:"revoked"`
	ExpiresAt         time.Time `json:"expires_at,omitzero"`
	LastUsedAt        time.Time `json:"last_used_at,omitzero"`
	CreatedAt         time.Time `json:"created_at"`
}

func (t SubToken) Clone() SubToken {
	t.NodeTags = slices.Clone(t.NodeTags)
	return t
}

type SubTokenView struct {
	ID                string    `json:"id"`
	Name              string    `json:"name"`
	UserName          string    `json:"user_name"`
	NodeTags          []string  `json:"node_tags,omitempty"`
	TransportOverride string    `json:"transport_override,omitempty"`
	Revoked           bool      `json:"revoked"`
	ExpiresAt         time.Time `json:"expires_at,omitzero"`
	LastUsedAt        time.Time `json:"last_used_at,omitzero"`
	CreatedAt         time.Time `json:"created_at"`
}

func (t SubToken) View() SubTokenView {
	return SubTokenView{
		ID:                t.ID,
		Name:              t.Name,
		UserName:          t.UserName,
		NodeTags:          slices.Clone(t.NodeTags),
		TransportOverride: t.TransportOverride,
		Revoked:           t.Revoked,
		ExpiresAt:         t.ExpiresAt,
		LastUsedAt:        t.LastUsedAt,
		CreatedAt:         t.CreatedAt,
	}
}

type NodeSyncResult struct {
	NodeID      string `json:"node_id"`
	NodeName    string `json:"node_name"`
	Success     bool   `json:"success"`
	Skipped     bool   `json:"skipped,omitempty"`
	DryRun      bool   `json:"dry_run,omitempty"`
	RolledBack  bool   `json:"rolled_back,omitempty"`
	RollbackErr string `json:"rollback_error,omitempty"`
	PeersHash   string `json:"peers_hash,omitempty"`
	PeerCount   int    `json:"peer_count"`
	DurationMS  int64  `json:"duration_ms"`
	Error       string `json:"error,omitempty"`
}

type SyncRecord struct {
	ID           string           `json:"id"`
	Action       string           `json:"action"`
	ActorTokenID string           `json:"actor_token_id,omitempty"`
	TargetUser   string           `json:"target_user,omitempty"`
	Status       SyncStatus       `json:"status"`
	DryRun       bool             `json:"dry_run,omitempty"`
	StartedAt    time.Time        `json:"started_at"`
	FinishedAt   time.Time        `json:"finished_at"`
	Nodes        []NodeSyncResult `json:"nodes"`
}

func (r SyncRecord) Clone() SyncRecord {
	r.Nodes = slices.Clone(r.Nodes)
	return r
}

type NodeHealth struct {
	NodeID        string       `json:"node_id"`
	NodeName      string       `json:"node_name"`
	Region        string       `json:"region,omitempty"`
	Enabled       bool         `json:"enabled"`
	Status        HealthStatus `json:"status"`
	ProbeMode     string       `json:"probe_mode"`
	LatencyMS     int64        `json:"latency_ms"`
	ServiceState  string       `json:"service_state,omitempty"`
	NFTActive     *bool        `json:"nft_active,omitempty"`
	PeerCount     int          `json:"peer_count"`
	CertDaysLeft  *float64     `json:"cert_days_left,omitempty"`
	ObservedPin   string       `json:"observed_pin,omitempty"`
	PinMismatch   bool         `json:"pin_mismatch,omitempty"`
	CheckedAt     time.Time    `json:"checked_at,omitzero"`
	LastSyncAt    time.Time    `json:"last_sync_at,omitzero"`
	LastSyncError string       `json:"last_sync_error,omitempty"`
	Error         string       `json:"error,omitempty"`
}

type ClusterHealth struct {
	Status       HealthStatus `json:"status"`
	TotalNodes   int          `json:"total_nodes"`
	EnabledNodes int          `json:"enabled_nodes"`
	HealthyNodes int          `json:"healthy_nodes"`
	Degraded     int          `json:"degraded_nodes"`
	Unhealthy    int          `json:"unhealthy_nodes"`
	Unknown      int          `json:"unknown_nodes"`
	GeneratedAt  time.Time    `json:"generated_at"`
	Nodes        []NodeHealth `json:"nodes"`
}
