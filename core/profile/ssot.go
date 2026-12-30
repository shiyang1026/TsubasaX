package profile

import (
	"encoding/json"
	"fmt"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode"

	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/option"

	tsubasaxgroup "github.com/shiyang1026/TsubasaX/core/internal/group"
	"github.com/shiyang1026/TsubasaX/core/ruleset"
)

const (
	AppPlatformIOS     = "ios"
	AppPlatformMacOS   = "macos"
	AppPlatformWindows = "windows"
	AppPlatformDesktop = "desktop"
	AppPlatformAndroid = "android"

	DefaultIOSConservativeTUNMTU     uint32 = 1280
	DefaultAndroidConservativeTUNMTU uint32 = 1280
	DefaultDesktopTUNMTU             uint32 = 1500
	DefaultOOMMemoryLimitMB          int    = 50
	DefaultOOMSafetyMarginMB         int    = 8
	DefaultAndroidOOMMemoryLimitMB   int    = 256
	DefaultAndroidOOMSafetyMarginMB  int    = 32

	MeshEndpointTag      = "mesh"
	MeshEndpointType     = "tsubasa-mesh"
	MeshDNSTag           = "mesh-dns"
	MeshDNSType          = "tsubasa-mesh"
	MeshExitOutboundType = "tsubasa-mesh-exit"
)

var (
	defaultMacOSTUNExcludeIPv4 = []string{
		"10.0.0.0/8",
		"100.64.0.0/10",
		"127.0.0.0/8",
		"169.254.0.0/16",
		"172.16.0.0/12",
		"192.168.0.0/16",
		"224.0.0.0/4",
		"255.255.255.255/32",
	}
	// Exclude fd00::/8 (LAN ULA) instead of fc00::/7 so DefaultFakeIPv6 (fc00::/18) stays routable into TUN.
	defaultMacOSTUNExcludeIPv6 = []string{
		"fd00::/8",
		"fe80::/10",
		"ff00::/8",
	}
	// Keep RFC 2544 (198.18.0.0/15) routable so DefaultFakeIPv4 enters TUN on Android.
	defaultAndroidTUNExcludeIPv4 = []string{
		"10.0.0.0/8",
		"100.64.0.0/10",
		"127.0.0.0/8",
		"169.254.0.0/16",
		"172.16.0.0/12",
		"192.168.0.0/16",
		"224.0.0.0/4",
		"255.255.255.255/32",
	}
	// Exclude fd00::/8 (LAN ULA) instead of fc00::/7 so DefaultFakeIPv6 (fc00::/18) stays routable into TUN.
	defaultAndroidTUNExcludeIPv6 = []string{
		"fd00::/8",
		"fe80::/10",
		"ff00::/8",
	}
)

type AppProtocolOptions struct {
	Paths             *int     `json:"paths,omitempty"`
	Hop               string   `json:"hop,omitempty"`
	FEC               *bool    `json:"fec,omitempty"`
	FECMinRedundancy  *int     `json:"fec_min_redundancy,omitempty"`
	FECResidualTarget *float64 `json:"fec_residual_target,omitempty"`
	HARQ              *bool    `json:"harq,omitempty"`
	UDPOverStream     *bool    `json:"udp_over_stream,omitempty"`
	MaxRate           string   `json:"max_rate,omitempty"`
	ConnWindow        *uint64  `json:"conn_window,omitempty"`
	MTU               *int     `json:"mtu,omitempty"`
	HTTP3Downgrade    *bool    `json:"http3_downgrade,omitempty"`
	Rests             *bool    `json:"rests,omitempty"`
	NoTailRepair      *bool    `json:"no_tail_repair,omitempty"`
	Autotune          string   `json:"autotune,omitempty"`
	FallbackTimeout   string   `json:"fallback_timeout,omitempty"`
}

type AppNodeInput struct {
	Name        string              `json:"name"`
	Server      string              `json:"server"`
	TCPServer   string              `json:"tcp_server,omitempty"`
	Password    string              `json:"password,omitempty"`
	PSK         string              `json:"psk,omitempty"`
	ViaPassword string              `json:"via_password,omitempty"`
	ViaPSK      string              `json:"via_psk,omitempty"`
	Transport   string              `json:"transport,omitempty"`
	Obfs        bool                `json:"obfs,omitempty"`
	ObfsPrefix  string              `json:"obfs_prefix,omitempty"`
	SNI         string              `json:"sni,omitempty"`
	Pin         string              `json:"pin,omitempty"`
	Look        string              `json:"look,omitempty"`
	Hello       string              `json:"hello,omitempty"`
	IP          string              `json:"ip,omitempty"`
	Also        []string            `json:"also,omitempty"`
	Protocol    *AppProtocolOptions `json:"protocol,omitempty"`
	Enabled     *bool               `json:"enabled,omitempty"`
}

type AppCustomRuleSet struct {
	Tag      string `json:"tag"`
	URL      string `json:"url"`
	Format   string `json:"format,omitempty"`
	Outbound string `json:"outbound,omitempty"`
	Reject   bool   `json:"reject,omitempty"`
	Enabled  *bool  `json:"enabled,omitempty"`
}

func (r AppCustomRuleSet) isEnabled() bool {
	return r.Enabled == nil || *r.Enabled
}

func (n AppNodeInput) isEnabled() bool {
	return n.Enabled == nil || *n.Enabled
}

type AppCustomGroup struct {
	Tag                       string   `json:"tag"`
	Type                      string   `json:"type"`
	Outbounds                 []string `json:"outbounds"`
	Default                   string   `json:"default,omitempty"`
	URL                       string   `json:"url,omitempty"`
	Interval                  string   `json:"interval,omitempty"`
	Tolerance                 uint16   `json:"tolerance,omitempty"`
	IdleTimeout               string   `json:"idle_timeout,omitempty"`
	Strategy                  string   `json:"strategy,omitempty"`
	InterruptExistConnections bool     `json:"interrupt_exist_connections,omitempty"`
}

type AppUserRule struct {
	Kind          string   `json:"kind,omitempty"`
	Pattern       string   `json:"pattern,omitempty"`
	Domain        []string `json:"domain,omitempty"`
	DomainSuffix  []string `json:"domain_suffix,omitempty"`
	DomainKeyword []string `json:"domain_keyword,omitempty"`
	DomainRegex   []string `json:"domain_regex,omitempty"`
	IPCIDR        []string `json:"ip_cidr,omitempty"`
	ProcessName   []string `json:"process_name,omitempty"`
	Outbound      string   `json:"outbound,omitempty"`
	Reject        bool     `json:"reject,omitempty"`
	Enabled       *bool    `json:"enabled,omitempty"`
}

func (r AppUserRule) isEnabled() bool {
	return r.Enabled == nil || *r.Enabled
}

type AppDNSInput struct {
	DisableFakeIP   bool   `json:"disable_fakeip,omitempty"`
	FakeIPv4Range   string `json:"fakeip_v4_range,omitempty"`
	FakeIPv6Range   string `json:"fakeip_v6_range,omitempty"`
	RemoteProtocol  string `json:"remote_protocol,omitempty"`
	RemoteServer    string `json:"remote_server,omitempty"`
	RemotePort      uint16 `json:"remote_port,omitempty"`
	RemotePath      string `json:"remote_path,omitempty"`
	DirectProtocol  string `json:"direct_protocol,omitempty"`
	DirectServer    string `json:"direct_server,omitempty"`
	DirectPort      uint16 `json:"direct_port,omitempty"`
	DirectPath      string `json:"direct_path,omitempty"`
	BootstrapServer string `json:"bootstrap_server,omitempty"`
	EnableIPv6      bool   `json:"enable_ipv6,omitempty"`
}

type AppTUNInput struct {
	InterfaceName             string   `json:"interface_name,omitempty"`
	MTU                       uint32   `json:"mtu,omitempty"`
	Stack                     string   `json:"stack,omitempty"`
	AutoRoute                 *bool    `json:"auto_route,omitempty"`
	StrictRoute               *bool    `json:"strict_route,omitempty"`
	IPv4Address               string   `json:"ipv4_address,omitempty"`
	IPv6Address               string   `json:"ipv6_address,omitempty"`
	IncludeAllNetworks        bool     `json:"include_all_networks,omitempty"`
	ConservativeMTU           bool     `json:"conservative_mtu,omitempty"`
	ExcludeLocalAndContinuity bool     `json:"exclude_local_and_continuity,omitempty"`
	RouteExcludeAddress       []string `json:"route_exclude_address,omitempty"`
	IncludePackage            []string `json:"include_package,omitempty"`
	ExcludePackage            []string `json:"exclude_package,omitempty"`
}

type AppControlAPIInput struct {
	Listen         string   `json:"listen,omitempty"`
	Secret         string   `json:"secret,omitempty"`
	ExternalUI     string   `json:"external_ui,omitempty"`
	AllowedOrigins []string `json:"allowed_origins,omitempty"`
}

type AppMeshExitInput struct {
	Tag      string `json:"tag"`
	ExitNode string `json:"exit_node"`
	ViaNode  string `json:"via_node,omitempty"`
	Enabled  *bool  `json:"enabled,omitempty"`
}

func (e AppMeshExitInput) isEnabled() bool {
	return e.Enabled == nil || *e.Enabled
}

const (
	minLANDeviceKeyLength = 16
)

var defaultLANPrivateSourceCIDRs = []string{
	"127.0.0.0/8",
	"::1/128",
	"10.0.0.0/8",
	"172.16.0.0/12",
	"192.168.0.0/16",
	"100.64.0.0/10",
	"169.254.0.0/16",
	"fc00::/7",
	"fe80::/10",
}

type AppLANDeviceKey struct {
	ID      string `json:"id,omitempty"`
	Name    string `json:"name"`
	Key     string `json:"key"`
	Enabled *bool  `json:"enabled,omitempty"`
}

func (d AppLANDeviceKey) isEnabled() bool {
	return d.Enabled == nil || *d.Enabled
}

type AppMeshInput struct {
	Enabled           bool               `json:"enabled,omitempty"`
	StateDir          string             `json:"state_dir,omitempty"`
	Transport         string             `json:"transport,omitempty"`
	EnableDHT         *bool              `json:"enable_dht,omitempty"`
	ExposeLocalPorts  bool               `json:"expose_local_ports,omitempty"`
	AllowRemoteManage bool               `json:"allow_remote_manage,omitempty"`
	AllowMeshOnly     bool               `json:"allow_mesh_only,omitempty"`
	AdapterAddr       string             `json:"adapter_addr,omitempty"`
	AdapterMTU        int                `json:"adapter_mtu,omitempty"`
	Exits             []AppMeshExitInput `json:"exits,omitempty"`
}

type AppProfileRequest struct {
	Platform          string              `json:"platform"`
	InboundMode       string              `json:"inbound_mode,omitempty"`
	OutboundMode      string              `json:"outbound_mode,omitempty"`
	Nodes             []AppNodeInput      `json:"nodes"`
	Mesh              *AppMeshInput       `json:"mesh,omitempty"`
	SelectedMembers   map[string]string   `json:"selected_members,omitempty"`
	CustomGroups      []AppCustomGroup    `json:"custom_groups,omitempty"`
	CustomRuleSets    []AppCustomRuleSet  `json:"custom_rule_sets,omitempty"`
	UserRules         []AppUserRule       `json:"user_rules,omitempty"`
	DNS               AppDNSInput         `json:"dns,omitzero"`
	ProtocolDefaults  *AppProtocolOptions `json:"protocol_defaults,omitempty"`
	MixedPort         uint16              `json:"mixed_port,omitempty"`
	AllowLAN          bool                `json:"allow_lan,omitempty"`
	LANDevices        []AppLANDeviceKey   `json:"lan_devices,omitempty"`
	LANAllowCIDRs     []string            `json:"lan_allow_cidrs,omitempty"`
	LANNoKeyCIDRs     []string            `json:"lan_no_key_cidrs,omitempty"`
	TUN               AppTUNInput         `json:"tun,omitzero"`
	URLTestURL        string              `json:"url_test_url,omitempty"`
	LogLevel          string              `json:"log_level,omitempty"`
	LogDisabled       bool                `json:"log_disabled,omitempty"`
	CacheFilePath     string              `json:"cache_file_path,omitempty"`
	RulesetDir        string              `json:"ruleset_dir,omitempty"`
	ControlAPI        *AppControlAPIInput `json:"control_api,omitempty"`
	OOMMemoryLimitMB  int                 `json:"oom_memory_limit_mb,omitempty"`
	OOMSafetyMarginMB int                 `json:"oom_safety_margin_mb,omitempty"`
}

type AppProfileResponse struct {
	ConfigJSON  string   `json:"config_json"`
	ServerHosts []string `json:"server_hosts"`
}

type DelayProbeProfileRequest struct {
	Platform         string              `json:"platform,omitempty"`
	Nodes            []AppNodeInput      `json:"nodes"`
	TargetNodes      []string            `json:"target_nodes,omitempty"`
	ProtocolDefaults *AppProtocolOptions `json:"protocol_defaults,omitempty"`
	ControlAddr      string              `json:"control_addr"`
	BearerToken      string              `json:"bearer_token,omitempty"`
	EnableIPv6       bool                `json:"enable_ipv6,omitempty"`
	URLTestURL       string              `json:"url_test_url,omitempty"`
}

func BuildAppProfileJSON(reqJSON []byte) ([]byte, error) {
	var req AppProfileRequest
	if err := json.Unmarshal(reqJSON, &req); err != nil {
		return nil, fmt.Errorf("decode app profile request: %w", err)
	}
	resp, err := BuildAppProfile(req)
	if err != nil {
		return nil, err
	}
	return json.Marshal(resp)
}

func BuildAppProfile(req AppProfileRequest) (AppProfileResponse, error) {
	appPlatform, corePlatform, err := normalizeAppPlatform(req.Platform)
	if err != nil {
		return AppProfileResponse{}, err
	}
	outboundMode, err := normalizeAppOutboundMode(req.OutboundMode)
	if err != nil {
		return AppProfileResponse{}, err
	}
	inboundMode, err := normalizeAppInboundMode(appPlatform, req.InboundMode)
	if err != nil {
		return AppProfileResponse{}, err
	}

	lanUsers, lanAllowedCIDRs, hasControlledLAN, err := validateAndBuildLANConfig(req)
	if err != nil {
		return AppProfileResponse{}, err
	}
	endpoints, err := buildAppMeshEndpoints(corePlatform, req.Mesh)
	if err != nil {
		return AppProfileResponse{}, err
	}
	inbounds, err := buildAppInbounds(appPlatform, inboundMode, req, lanUsers)
	if err != nil {
		return AppProfileResponse{}, err
	}
	outbounds, outboundTags, serverHosts, err := buildAppOutbounds(corePlatform, req)
	if err != nil {
		return AppProfileResponse{}, err
	}
	if len(endpoints) > 0 {
		outboundTags[MeshEndpointTag] = struct{}{}
	}

	userRules, err := convertAppUserRules(req.UserRules)
	if err != nil {
		return AppProfileResponse{}, err
	}

	ruleSets := buildAppLocalRuleSets(appPlatform, req.RulesetDir)
	customRuleSets, resolvedCustom, err := resolveAppCustomRuleSets(req.RulesetDir, req.CustomRuleSets, outboundTags)
	if err != nil {
		return AppProfileResponse{}, err
	}
	ruleSets = append(ruleSets, customRuleSets...)
	ruleSetTags := collectRuleSetTags(ruleSets)

	coreCfg := Config{
		Platform:      corePlatform,
		InboundMode:   inboundMode,
		OutboundMode:  outboundMode,
		UserRules:     userRules,
		RuleSets:      ruleSets,
		DNS:           convertAppDNS(req.DNS),
		URLTestURL:    req.URLTestURL,
		CacheFilePath: req.CacheFilePath,
		LogLevel:      req.LogLevel,
		LogDisabled:   req.LogDisabled,
	}
	if req.ControlAPI != nil {
		coreCfg.ControlAPI = ControlAPIConfig{
			Listen:         req.ControlAPI.Listen,
			Secret:         req.ControlAPI.Secret,
			ExternalUI:     req.ControlAPI.ExternalUI,
			AllowedOrigins: req.ControlAPI.AllowedOrigins,
		}
	}

	dnsSection, localDNSTag, err := buildDNS(corePlatform, coreCfg, ruleSetTags)
	if err != nil {
		return AppProfileResponse{}, err
	}
	if len(resolvedCustom) > 0 {
		injectCustomRuleSetDNSRules(dnsSection, resolvedCustom, req.DNS)
	}
	if len(endpoints) > 0 {
		injectMeshDNS(dnsSection)
	}
	routeSection, err := buildRoute(corePlatform, coreCfg, outboundTags, ruleSetTags, localDNSTag)
	if err != nil {
		return AppProfileResponse{}, err
	}
	if len(resolvedCustom) > 0 {
		injectCustomRuleSetRouteRules(routeSection, resolvedCustom)
	}
	if len(endpoints) > 0 {
		injectMeshRouteRule(routeSection)
	}
	if corePlatform == PlatformDesktop && !req.DNS.EnableIPv6 {
		// On desktop when IPv6 is disabled, reject public IPv6 while preserving LAN (fe80::/10, fc00::/7)
		// and Mesh routes via a logical AND rule (ip_version=6 && !ip_is_private).
		injectDesktopPublicIPv6RejectRule(routeSection)
	}
	if req.AllowLAN && hasControlledLAN && (inboundMode == InboundSystemProxy || inboundMode == InboundBoth) {
		injectLANSourceProtectionRule(routeSection, lanAllowedCIDRs)
	}
	if (corePlatform == PlatformIOS || corePlatform == PlatformAndroid) && !req.DNS.EnableIPv6 {
		// Prepend IPv6 reject before sniff: iOS always binds a TUN IPv6 address to capture and drop
		// IPv6 at L3; Android omits TUN IPv6 so VpnService natively blocks AF_INET6 when allowFamily(AF_INET6)
		// is not called, and this rule provides L3 defense-in-depth for mixed-in or literal IPv6 traffic.
		existingRules, _ := routeSection["rules"].([]map[string]any)
		prefixed := make([]map[string]any, 0, len(existingRules)+1)
		prefixed = append(prefixed, map[string]any{
			"ip_version": 6,
			"action":     C.RuleActionTypeReject,
		})
		prefixed = append(prefixed, existingRules...)
		routeSection["rules"] = prefixed
	}

	doc := map[string]any{
		"log":       buildAppLog(corePlatform, req),
		"dns":       dnsSection,
		"inbounds":  inbounds,
		"outbounds": outbounds,
		"route":     routeSection,
	}
	if len(endpoints) > 0 {
		doc["endpoints"] = endpoints
	}
	if services := buildAppServices(corePlatform, req); len(services) > 0 {
		doc["services"] = services
	}
	if exp := buildExperimental(coreCfg, outboundMode); len(exp) > 0 {
		doc["experimental"] = exp
	}

	encoded, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return AppProfileResponse{}, fmt.Errorf("encode app profile config: %w", err)
	}
	return AppProfileResponse{
		ConfigJSON:  string(encoded),
		ServerHosts: serverHosts,
	}, nil
}

func BuildDelayProbeProfileJSON(reqJSON []byte) ([]byte, error) {
	var req DelayProbeProfileRequest
	if err := json.Unmarshal(reqJSON, &req); err != nil {
		return nil, fmt.Errorf("decode delay probe profile request: %w", err)
	}
	resp, err := BuildDelayProbeProfile(req)
	if err != nil {
		return nil, err
	}
	return json.Marshal(resp)
}

func BuildDelayProbeProfile(req DelayProbeProfileRequest) (AppProfileResponse, error) {
	platformRaw := req.Platform
	if strings.TrimSpace(platformRaw) == "" {
		platformRaw = AppPlatformWindows
	}
	_, corePlatform, err := normalizeAppPlatform(platformRaw)
	if err != nil {
		return AppProfileResponse{}, err
	}

	testURL := strings.TrimSpace(req.URLTestURL)
	if testURL == "" {
		testURL = DefaultURLTest
	}
	probeInterval := "3m"
	if corePlatform == PlatformIOS {
		probeInterval = "5m"
	}

	reserved := reservedOutboundTagSet()
	targetFilter := make(map[string]struct{}, len(req.TargetNodes))
	for _, t := range req.TargetNodes {
		if trimmed := strings.TrimSpace(t); trimmed != "" {
			targetFilter[trimmed] = struct{}{}
		}
	}

	outbounds := make([]any, 0, len(req.Nodes)*3+3)
	declared := make(map[string]struct{}, len(req.Nodes)*3+3)
	nodeTags := make([]string, 0, len(req.Nodes))
	serverHosts := make([]string, 0, len(req.Nodes))
	seenHosts := make(map[string]struct{}, len(req.Nodes))

	if req.ProtocolDefaults != nil && strings.TrimSpace(req.ProtocolDefaults.Autotune) != "" {
		if d, durErr := time.ParseDuration(strings.TrimSpace(req.ProtocolDefaults.Autotune)); durErr != nil || d < 0 {
			return AppProfileResponse{}, fmt.Errorf("protocol_defaults invalid autotune duration %q", req.ProtocolDefaults.Autotune)
		}
	}

	for i, node := range req.Nodes {
		if !node.isEnabled() {
			continue
		}
		tag := strings.TrimSpace(node.Name)
		if tag == "" || isReservedTag(tag, reserved) {
			continue
		}
		if len(targetFilter) > 0 {
			if _, ok := targetFilter[tag]; !ok {
				continue
			}
		}
		if _, dup := declared[tag]; dup {
			return AppProfileResponse{}, fmt.Errorf("node[%d] duplicate tag %q", i, tag)
		}

		transport := strings.ToLower(strings.TrimSpace(node.Transport))
		if transport == "" {
			transport = "udp"
		}
		if corePlatform == PlatformIOS && transport != "tcp" && strings.TrimSpace(node.PSK) == "" {
			return AppProfileResponse{}, fmt.Errorf("missing derived psk for node %q on ios", tag)
		}

		rawObj := appNodeToRawMap(tag, node, req.ProtocolDefaults)
		expanded, expandErr := expandTsubasaFallbackNode(tag, rawObj, corePlatform, testURL, probeInterval)
		if expandErr != nil {
			return AppProfileResponse{}, fmt.Errorf("node %q: %w", tag, expandErr)
		}
		for _, item := range expanded {
			itemTag, _ := item["tag"].(string)
			if itemTag != "" && itemTag != tag {
				if isReservedTag(itemTag, reserved) {
					return AppProfileResponse{}, fmt.Errorf("node %q synthetic outbound tag %q conflicts with reserved outbound tag", tag, itemTag)
				}
				if _, dup := declared[itemTag]; dup {
					return AppProfileResponse{}, fmt.Errorf("node %q synthetic outbound tag %q conflicts with existing outbound tag", tag, itemTag)
				}
			}
		}
		for _, item := range expanded {
			itemTag, _ := item["tag"].(string)
			if itemTag != "" {
				declared[itemTag] = struct{}{}
			}
			outbounds = append(outbounds, item)
		}
		declared[tag] = struct{}{}
		nodeTags = append(nodeTags, tag)

		if host := extractHostOnly(node.Server); host != "" {
			if _, seen := seenHosts[host]; !seen {
				seenHosts[host] = struct{}{}
				serverHosts = append(serverHosts, host)
			}
		}
	}

	outbounds = append(outbounds,
		map[string]any{"type": C.TypeDirect, "tag": OutboundDirect},
		map[string]any{"type": C.TypeBlock, "tag": OutboundBlock},
	)
	selectorMembers := make([]string, 0, len(nodeTags)+1)
	selectorMembers = append(selectorMembers, nodeTags...)
	selectorMembers = append(selectorMembers, OutboundDirect)
	outbounds = append(outbounds, map[string]any{
		"type":      C.TypeSelector,
		"tag":       GroupDefault,
		"outbounds": selectorMembers,
		"default":   OutboundDirect,
	})

	strategy := "ipv4_only"
	if req.EnableIPv6 {
		strategy = "prefer_ipv4"
	}
	clashAPI := map[string]any{
		"default_mode": string(ModeRule),
	}
	if addr := strings.TrimSpace(req.ControlAddr); addr != "" {
		clashAPI["external_controller"] = addr
	}
	if req.BearerToken != "" {
		clashAPI["secret"] = req.BearerToken
	}

	doc := map[string]any{
		"log": map[string]any{
			"level":     "error",
			"timestamp": false,
		},
		"dns": map[string]any{
			"servers": []map[string]any{
				{
					"tag":  "local",
					"type": C.DNSTypeLocal,
				},
			},
			"final":    "local",
			"strategy": strategy,
		},
		"inbounds":  []any{},
		"outbounds": outbounds,
		"route": map[string]any{
			"final":                   OutboundDirect,
			"default_domain_resolver": "local",
		},
		"experimental": map[string]any{
			"clash_api": clashAPI,
		},
	}

	encoded, err := json.Marshal(doc)
	if err != nil {
		return AppProfileResponse{}, fmt.Errorf("encode delay probe profile config: %w", err)
	}
	return AppProfileResponse{
		ConfigJSON:  string(encoded),
		ServerHosts: serverHosts,
	}, nil
}

func normalizeAppPlatform(raw string) (string, Platform, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case AppPlatformIOS:
		return AppPlatformIOS, PlatformIOS, nil
	case AppPlatformMacOS:
		return AppPlatformMacOS, PlatformDesktop, nil
	case "", AppPlatformWindows, AppPlatformDesktop:
		return AppPlatformWindows, PlatformDesktop, nil
	case AppPlatformAndroid:
		return AppPlatformAndroid, PlatformAndroid, nil
	default:
		return "", "", fmt.Errorf("unsupported platform %q", raw)
	}
}

func normalizeAppOutboundMode(raw string) (OutboundMode, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "", "rule":
		return ModeRule, nil
	case "global":
		return ModeGlobal, nil
	case "direct":
		return ModeDirect, nil
	default:
		return "", fmt.Errorf("unsupported outbound mode %q", raw)
	}
}

func normalizeAppInboundMode(appPlatform, raw string) (InboundMode, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "":
		switch appPlatform {
		case AppPlatformIOS, AppPlatformAndroid:
			return InboundTUN, nil
		case AppPlatformMacOS:
			return InboundBoth, nil
		default:
			return InboundSystemProxy, nil
		}
	case "off":
		if appPlatform == AppPlatformMacOS {
			return InboundBoth, nil
		}
		return InboundSystemProxy, nil
	case string(InboundSystemProxy):
		return InboundSystemProxy, nil
	case string(InboundTUN):
		if appPlatform == AppPlatformWindows {
			return InboundBoth, nil
		}
		return InboundTUN, nil
	case string(InboundBoth):
		return InboundBoth, nil
	default:
		return "", fmt.Errorf("unsupported inbound mode %q", raw)
	}
}

func buildAppLog(platform Platform, req AppProfileRequest) map[string]any {
	if req.LogDisabled {
		return map[string]any{"disabled": true}
	}
	level := strings.ToLower(strings.TrimSpace(req.LogLevel))
	if level == "" {
		if platform == PlatformIOS {
			level = "warn"
		} else {
			level = "info"
		}
	}
	return map[string]any{
		"level":     level,
		"timestamp": true,
	}
}

func buildAppServices(platform Platform, req AppProfileRequest) []map[string]any {
	var defaultLimitMB, defaultMarginMB int
	switch platform {
	case PlatformIOS:
		defaultLimitMB = DefaultOOMMemoryLimitMB
		defaultMarginMB = DefaultOOMSafetyMarginMB
	case PlatformAndroid:
		// On Linux/Android, sing-box oom-killer reads /proc/self/statm VmRSS (which includes
		// shared ART/Framework pages alongside private Go heap), so the last-resort threshold
		// sits above idle VmRSS while PSS stays bounded via mixed stack + GOMEMLIMIT.
		defaultLimitMB = DefaultAndroidOOMMemoryLimitMB
		defaultMarginMB = DefaultAndroidOOMSafetyMarginMB
	default:
		return nil
	}
	limitMB := req.OOMMemoryLimitMB
	if limitMB <= 0 {
		limitMB = defaultLimitMB
	}
	marginMB := req.OOMSafetyMarginMB
	if marginMB <= 0 {
		marginMB = defaultMarginMB
	}
	return []map[string]any{
		{
			"type":          C.TypeOOMKiller,
			"tag":           ServiceOOMKiller,
			"memory_limit":  strconv.Itoa(limitMB) + "MB",
			"safety_margin": strconv.Itoa(marginMB) + "MB",
		},
	}
}

func buildAppInbounds(appPlatform string, mode InboundMode, req AppProfileRequest, lanUsers []map[string]string) ([]map[string]any, error) {
	inbounds := make([]map[string]any, 0, 2)

	if mode == InboundSystemProxy || mode == InboundBoth {
		listen := DefaultMixedHost
		if req.AllowLAN {
			listen = "0.0.0.0"
		}
		port := req.MixedPort
		if port == 0 {
			port = DefaultMixedPort
		}
		mixedInbound := map[string]any{
			"type":             C.TypeMixed,
			"tag":              "mixed-in",
			"listen":           listen,
			"listen_port":      port,
			"set_system_proxy": false,
		}
		if req.AllowLAN && len(lanUsers) > 0 {
			// sing-box mixed inbound enforces uniform credential authentication across all
			// clients on this listener whenever users is populated; LANNoKeyCIDRs is validated
			// and merged into allowed private source CIDRs while key authentication stays active.
			mixedInbound["users"] = lanUsers
		}
		inbounds = append(inbounds, mixedInbound)
	}

	if mode == InboundTUN || mode == InboundBoth {
		tunInbound, err := buildAppTUNInbound(appPlatform, req)
		if err != nil {
			return nil, err
		}
		inbounds = append(inbounds, tunInbound)
	}

	return inbounds, nil
}

func buildAppTUNInbound(appPlatform string, req AppProfileRequest) (map[string]any, error) {
	tun := req.TUN
	ipv4 := strings.TrimSpace(tun.IPv4Address)
	if ipv4 == "" {
		ipv4 = DefaultTUNIPv4
	}
	v4Prefix, err := netip.ParsePrefix(ipv4)
	if err != nil {
		return nil, fmt.Errorf("invalid tun ipv4 address %q: %w", ipv4, err)
	}
	addrs := []string{ipv4}
	tunPrefixes := []netip.Prefix{v4Prefix}

	ipv6 := strings.TrimSpace(tun.IPv6Address)
	if appPlatform == AppPlatformIOS {
		if ipv6 == "" {
			ipv6 = DefaultTUNIPv6
		}
		v6Prefix, v6Err := netip.ParsePrefix(ipv6)
		if v6Err != nil {
			return nil, fmt.Errorf("invalid tun ipv6 address %q: %w", ipv6, v6Err)
		}
		addrs = append(addrs, ipv6)
		tunPrefixes = append(tunPrefixes, v6Prefix)
	} else if req.DNS.EnableIPv6 {
		if ipv6 == "" {
			ipv6 = DefaultTUNIPv6
		}
		v6Prefix, v6Err := netip.ParsePrefix(ipv6)
		if v6Err != nil {
			return nil, fmt.Errorf("invalid tun ipv6 address %q: %w", ipv6, v6Err)
		}
		addrs = append(addrs, ipv6)
		tunPrefixes = append(tunPrefixes, v6Prefix)
	}

	stack := strings.ToLower(strings.TrimSpace(tun.Stack))
	switch appPlatform {
	case AppPlatformIOS:
		// sing-tun rejects system/mixed stacks when includeAllNetworks is active (SagerNet/sing-tun#25).
		// Otherwise default to system so TCP stays in the XNU kernel (outside the 50 MiB NE Jetsam budget)
		// and UDP uses lightweight UDPNat without instantiating gVisor.
		if tun.IncludeAllNetworks {
			stack = "gvisor"
		} else if stack == "" {
			stack = "system"
		}
	case AppPlatformAndroid:
		if stack == "" {
			// On Android non-root VpnService, addDisallowedApplication(self) excludes the :vpn UID
			// from VPN policy routing so system/mixed TCP listener SYN-ACK cannot route back to tun0;
			// sing-tun GVisor.Start() already caps TCP buffers at 32 KiB / 128 KiB via isLocalStack=true.
			stack = "gvisor"
		}
	default:
		if stack == "" {
			stack = "mixed"
		}
	}
	switch stack {
	case "system", "gvisor", "mixed":
	default:
		return nil, fmt.Errorf("unsupported tun stack %q", stack)
	}

	autoRoute := true
	if tun.AutoRoute != nil {
		autoRoute = *tun.AutoRoute
	}
	strictRoute := true
	if tun.StrictRoute != nil {
		strictRoute = *tun.StrictRoute
	}

	tunInbound := map[string]any{
		"type":       C.TypeTun,
		"tag":        "tun-in",
		"address":    addrs,
		"dns_mode":   "hijack",
		"auto_route": autoRoute,
		"stack":      stack,
	}
	if strictRoute || appPlatform == AppPlatformMacOS || appPlatform == AppPlatformIOS {
		tunInbound["strict_route"] = strictRoute
	}
	if name := strings.TrimSpace(tun.InterfaceName); name != "" && appPlatform != AppPlatformIOS {
		tunInbound["interface_name"] = name
	}

	switch appPlatform {
	case AppPlatformIOS:
		mtu := tun.MTU
		if mtu == 0 {
			if tun.ConservativeMTU {
				mtu = DefaultIOSConservativeTUNMTU
			} else {
				mtu = DefaultIOSTUNMTU
			}
		}
		tunInbound["mtu"] = mtu
	case AppPlatformAndroid:
		mtu := tun.MTU
		if mtu == 0 {
			if tun.ConservativeMTU {
				mtu = DefaultAndroidConservativeTUNMTU
			} else {
				mtu = DefaultAndroidTUNMTU
			}
		} else if mtu < 576 {
			mtu = 576
		}
		tunInbound["mtu"] = mtu
		if len(tun.RouteExcludeAddress) > 0 {
			tunInbound["route_exclude_address"] = slices.Clone(tun.RouteExcludeAddress)
		} else {
			tunInbound["route_exclude_address"] = buildAndroidDefaultTUNExcludes(tunPrefixes, req.DNS, req.Mesh != nil && req.Mesh.Enabled)
		}
	case AppPlatformMacOS:
		mtu := tun.MTU
		if mtu == 0 {
			mtu = DefaultDesktopTUNMTU
		} else if mtu < 576 {
			mtu = 576
		}
		tunInbound["mtu"] = mtu
		if len(tun.RouteExcludeAddress) > 0 {
			tunInbound["route_exclude_address"] = slices.Clone(tun.RouteExcludeAddress)
		} else if tun.ExcludeLocalAndContinuity {
			tunInbound["route_exclude_address"] = buildMacOSDefaultTUNExcludes(tunPrefixes, req.DNS, req.Mesh != nil && req.Mesh.Enabled)
		} else {
			tunInbound["route_exclude_address"] = []string{}
		}
	default:
		if tun.MTU > 0 {
			tunInbound["mtu"] = tun.MTU
		}
		if len(tun.RouteExcludeAddress) > 0 {
			tunInbound["route_exclude_address"] = slices.Clone(tun.RouteExcludeAddress)
		}
	}

	if len(tun.IncludePackage) > 0 {
		tunInbound["include_package"] = slices.Clone(tun.IncludePackage)
	}
	if len(tun.ExcludePackage) > 0 {
		tunInbound["exclude_package"] = slices.Clone(tun.ExcludePackage)
	}
	return tunInbound, nil
}

func subtractPrefix(base, cut netip.Prefix) []netip.Prefix {
	base = base.Masked()
	cut = cut.Masked()
	if !base.Overlaps(cut) {
		return []netip.Prefix{base}
	}
	if cut.Bits() <= base.Bits() {
		return nil
	}
	rawBytes := cut.Addr().AsSlice()
	out := make([]netip.Prefix, 0, cut.Bits()-base.Bits())
	for bit := base.Bits(); bit < cut.Bits(); bit++ {
		sibling := slices.Clone(rawBytes)
		sibling[bit/8] ^= byte(0x80) >> (bit % 8)
		addr, ok := netip.AddrFromSlice(sibling)
		if !ok {
			continue
		}
		out = append(out, netip.PrefixFrom(addr, bit+1).Masked())
	}
	return out
}

// buildMacOSDefaultTUNExcludes builds macOS LAN/continuity route exclusions while carving out
// active TUN subnets and FakeIP ranges (including FakeIPv6 fc00::/18). When Mesh is enabled,
// 10.0.0.0/8 is kept routable into TUN so Mesh 10.x.x.x node addresses hit preferred_by:["mesh"].
func buildMacOSDefaultTUNExcludes(tunPrefixes []netip.Prefix, dnsCfg AppDNSInput, meshEnabled bool) []string {
	rawExcludes := make([]string, 0, len(defaultMacOSTUNExcludeIPv4)+len(defaultMacOSTUNExcludeIPv6))
	for _, cidr := range defaultMacOSTUNExcludeIPv4 {
		if meshEnabled && cidr == "10.0.0.0/8" {
			continue
		}
		rawExcludes = append(rawExcludes, cidr)
	}
	if dnsCfg.EnableIPv6 {
		rawExcludes = append(rawExcludes, defaultMacOSTUNExcludeIPv6...)
	}
	return subtractTUNExcludedPrefixes(rawExcludes, tunPrefixes, dnsCfg)
}

// buildAndroidDefaultTUNExcludes builds Android private/LAN route exclusions while carving out
// active TUN subnets (so TUN address and next-IP DNS hijack stay in GetInet4/6RouteRange and
// bypass API 33+ excludeRoute) and active FakeIP ranges. When Mesh is enabled, 10.0.0.0/8 is
// omitted so Mesh 10.x.x.x node addresses enter TUN and route to preferred_by:["mesh"].
func buildAndroidDefaultTUNExcludes(tunPrefixes []netip.Prefix, dnsCfg AppDNSInput, meshEnabled bool) []string {
	rawExcludes := make([]string, 0, len(defaultAndroidTUNExcludeIPv4)+len(defaultAndroidTUNExcludeIPv6))
	for _, cidr := range defaultAndroidTUNExcludeIPv4 {
		if meshEnabled && cidr == "10.0.0.0/8" {
			continue
		}
		rawExcludes = append(rawExcludes, cidr)
	}
	if dnsCfg.EnableIPv6 {
		rawExcludes = append(rawExcludes, defaultAndroidTUNExcludeIPv6...)
	}
	return subtractTUNExcludedPrefixes(rawExcludes, tunPrefixes, dnsCfg)
}

func subtractTUNExcludedPrefixes(rawExcludes []string, tunPrefixes []netip.Prefix, dnsCfg AppDNSInput) []string {
	prefixes := make([]netip.Prefix, 0, len(rawExcludes))
	for _, raw := range rawExcludes {
		prefixes = append(prefixes, netip.MustParsePrefix(raw))
	}

	keepRouted := slices.Clone(tunPrefixes)
	if !dnsCfg.DisableFakeIP {
		fakeV4 := strings.TrimSpace(dnsCfg.FakeIPv4Range)
		if fakeV4 == "" {
			fakeV4 = DefaultFakeIPv4
		}
		if pfx, err := netip.ParsePrefix(fakeV4); err == nil {
			keepRouted = append(keepRouted, pfx)
		}
		if dnsCfg.EnableIPv6 {
			fakeV6 := strings.TrimSpace(dnsCfg.FakeIPv6Range)
			if fakeV6 == "" {
				fakeV6 = DefaultFakeIPv6
			}
			if pfx, err := netip.ParsePrefix(fakeV6); err == nil {
				keepRouted = append(keepRouted, pfx)
			}
		}
	}

	for _, cut := range keepRouted {
		next := make([]netip.Prefix, 0, len(prefixes))
		for _, base := range prefixes {
			next = append(next, subtractPrefix(base, cut)...)
		}
		prefixes = next
	}

	out := make([]string, 0, len(prefixes))
	for _, pfx := range prefixes {
		out = append(out, pfx.String())
	}
	return out
}

func injectDesktopPublicIPv6RejectRule(routeSection map[string]any) {
	existing, _ := routeSection["rules"].([]map[string]any)
	insertIdx := 0
	for i, ruleMap := range existing {
		action, _ := ruleMap["action"].(string)
		if action == C.RuleActionTypeSniff || action == C.RuleActionTypeHijackDNS {
			insertIdx = i + 1
			continue
		}
		if _, hasPreferred := ruleMap["preferred_by"]; hasPreferred {
			insertIdx = i + 1
			continue
		}
		break
	}
	rejectRule := map[string]any{
		"type": C.RuleTypeLogical,
		"mode": C.LogicalTypeAnd,
		"rules": []map[string]any{
			{"ip_version": 6},
			{"ip_is_private": true, "invert": true},
		},
		"action": C.RuleActionTypeReject,
	}
	merged := make([]map[string]any, 0, len(existing)+1)
	merged = append(merged, existing[:insertIdx]...)
	merged = append(merged, rejectRule)
	merged = append(merged, existing[insertIdx:]...)
	routeSection["rules"] = merged
}

func buildAppOutbounds(platform Platform, req AppProfileRequest) ([]any, map[string]struct{}, []string, error) {
	reserved := reservedOutboundTagSet()
	testURL := strings.TrimSpace(req.URLTestURL)
	if testURL == "" {
		testURL = DefaultURLTest
	}
	probeInterval := "3m"
	if platform == PlatformIOS {
		probeInterval = "5m"
	}

	outbounds := make([]any, 0, len(req.Nodes)*3+len(req.CustomGroups)+7)
	declared := make(map[string]struct{}, len(req.Nodes)*3+len(req.CustomGroups)+7)
	if req.Mesh != nil && req.Mesh.Enabled {
		declared[MeshEndpointTag] = struct{}{}
	}
	nodeTags := make([]string, 0, len(req.Nodes))
	serverHosts := make([]string, 0, len(req.Nodes))
	seenHosts := make(map[string]struct{}, len(req.Nodes))

	if req.ProtocolDefaults != nil && strings.TrimSpace(req.ProtocolDefaults.Autotune) != "" {
		if d, durErr := time.ParseDuration(strings.TrimSpace(req.ProtocolDefaults.Autotune)); durErr != nil || d < 0 {
			return nil, nil, nil, fmt.Errorf("protocol_defaults invalid autotune duration %q", req.ProtocolDefaults.Autotune)
		}
	}

	for i, node := range req.Nodes {
		if !node.isEnabled() {
			continue
		}
		tag := strings.TrimSpace(node.Name)
		if tag == "" {
			return nil, nil, nil, fmt.Errorf("node[%d] tag must not be empty", i)
		}
		if isReservedTag(tag, reserved) {
			return nil, nil, nil, fmt.Errorf("node[%d] tag %q conflicts with reserved outbound tag", i, tag)
		}
		if _, dup := declared[tag]; dup {
			return nil, nil, nil, fmt.Errorf("duplicate node tag %q", tag)
		}

		transport := strings.ToLower(strings.TrimSpace(node.Transport))
		if transport == "" {
			transport = "udp"
		}
		if platform == PlatformIOS && transport != "tcp" && strings.TrimSpace(node.PSK) == "" {
			return nil, nil, nil, fmt.Errorf("missing derived psk for node %q on ios", tag)
		}
		if node.IP != "" {
			canonicalIP, ipErr := normalizeAppNodeIP(node.IP)
			if ipErr != nil {
				return nil, nil, nil, fmt.Errorf("node %q invalid ip: %w", tag, ipErr)
			}
			node.IP = canonicalIP
		}
		if node.Protocol != nil && strings.TrimSpace(node.Protocol.Autotune) != "" {
			if d, durErr := time.ParseDuration(strings.TrimSpace(node.Protocol.Autotune)); durErr != nil || d < 0 {
				return nil, nil, nil, fmt.Errorf("node %q invalid autotune duration %q", tag, node.Protocol.Autotune)
			}
		}

		rawObj := appNodeToRawMap(tag, node, req.ProtocolDefaults)
		expanded, expandErr := expandTsubasaFallbackNode(tag, rawObj, platform, testURL, probeInterval)
		if expandErr != nil {
			return nil, nil, nil, fmt.Errorf("expand node %q: %w", tag, expandErr)
		}
		for _, item := range expanded {
			itemTag, _ := item["tag"].(string)
			if itemTag != "" && itemTag != tag {
				if isReservedTag(itemTag, reserved) {
					return nil, nil, nil, fmt.Errorf("node %q synthetic outbound tag %q conflicts with reserved outbound tag", tag, itemTag)
				}
				if _, dup := declared[itemTag]; dup {
					return nil, nil, nil, fmt.Errorf("node %q synthetic outbound tag %q conflicts with existing outbound tag", tag, itemTag)
				}
			}
		}
		for _, item := range expanded {
			itemTag, _ := item["tag"].(string)
			if itemTag != "" {
				declared[itemTag] = struct{}{}
			}
			outbounds = append(outbounds, item)
		}
		declared[tag] = struct{}{}
		nodeTags = append(nodeTags, tag)

		if host := extractHostOnly(node.Server); host != "" {
			if _, seen := seenHosts[host]; !seen {
				seenHosts[host] = struct{}{}
				serverHosts = append(serverHosts, host)
			}
		}
	}

	if req.Mesh != nil && req.Mesh.Enabled {
		for i, exit := range req.Mesh.Exits {
			if !exit.isEnabled() {
				continue
			}
			tag := strings.TrimSpace(exit.Tag)
			if tag == "" {
				return nil, nil, nil, fmt.Errorf("mesh.exits[%d] tag must not be empty", i)
			}
			if isReservedTag(tag, reserved) {
				return nil, nil, nil, fmt.Errorf("mesh.exits[%d] tag %q conflicts with reserved outbound tag", i, tag)
			}
			if _, dup := declared[tag]; dup {
				return nil, nil, nil, fmt.Errorf("duplicate mesh exit tag %q", tag)
			}
			exitNode := strings.TrimSpace(exit.ExitNode)
			if exitNode == "" {
				return nil, nil, nil, fmt.Errorf("mesh.exits[%d] (%s) exit_node must not be empty", i, tag)
			}
			entry := map[string]any{
				"type":      MeshExitOutboundType,
				"tag":       tag,
				"endpoint":  MeshEndpointTag,
				"exit_node": exitNode,
			}
			if via := strings.TrimSpace(exit.ViaNode); via != "" {
				entry["via_node"] = via
			}
			outbounds = append(outbounds, entry)
			declared[tag] = struct{}{}
			nodeTags = append(nodeTags, tag)
		}
	}

	outbounds = append(outbounds,
		map[string]any{"type": C.TypeDirect, "tag": OutboundDirect},
		map[string]any{"type": C.TypeBlock, "tag": OutboundBlock},
	)
	declared[OutboundDirect] = struct{}{}
	declared[OutboundBlock] = struct{}{}

	if len(nodeTags) > 0 {
		outbounds = append(outbounds,
			map[string]any{
				"type":      C.TypeURLTest,
				"tag":       GroupAuto,
				"outbounds": slices.Clone(nodeTags),
				"url":       testURL,
				"interval":  probeInterval,
				"tolerance": 50,
			},
			map[string]any{
				"type":      tsubasaxgroup.TypeFallback,
				"tag":       GroupFallback,
				"outbounds": slices.Clone(nodeTags),
				"url":       testURL,
				"interval":  probeInterval,
			},
		)
		declared[GroupAuto] = struct{}{}
		declared[GroupFallback] = struct{}{}

		defaultMembers := make([]string, 0, len(nodeTags)+3)
		defaultMembers = append(defaultMembers, GroupAuto, GroupFallback)
		defaultMembers = append(defaultMembers, nodeTags...)
		defaultMembers = append(defaultMembers, OutboundDirect)

		aiMembers := make([]string, 0, len(nodeTags)+3)
		aiMembers = append(aiMembers, GroupDefault, GroupAuto, GroupFallback)
		aiMembers = append(aiMembers, nodeTags...)

		cnMembers := []string{OutboundDirect, GroupDefault}

		outbounds = append(outbounds,
			map[string]any{
				"type":      C.TypeSelector,
				"tag":       GroupDefault,
				"outbounds": defaultMembers,
				"default":   selectedOrFallback(req.SelectedMembers[GroupDefault], defaultMembers, GroupAuto),
			},
			map[string]any{
				"type":      C.TypeSelector,
				"tag":       GroupAI,
				"outbounds": aiMembers,
				"default":   selectedOrFallback(req.SelectedMembers[GroupAI], aiMembers, GroupDefault),
			},
			map[string]any{
				"type":      C.TypeSelector,
				"tag":       GroupDirectCN,
				"outbounds": cnMembers,
				"default":   selectedOrFallback(req.SelectedMembers[GroupDirectCN], cnMembers, OutboundDirect),
			},
		)
	} else {
		outbounds = append(outbounds,
			map[string]any{
				"type":      C.TypeSelector,
				"tag":       GroupDefault,
				"outbounds": []string{OutboundDirect},
				"default":   OutboundDirect,
			},
			map[string]any{
				"type":      C.TypeSelector,
				"tag":       GroupAI,
				"outbounds": []string{GroupDefault, OutboundDirect},
				"default":   GroupDefault,
			},
			map[string]any{
				"type":      C.TypeSelector,
				"tag":       GroupDirectCN,
				"outbounds": []string{OutboundDirect, GroupDefault},
				"default":   OutboundDirect,
			},
		)
	}
	declared[GroupDefault] = struct{}{}
	declared[GroupAI] = struct{}{}
	declared[GroupDirectCN] = struct{}{}

	for i, cg := range req.CustomGroups {
		tag := strings.TrimSpace(cg.Tag)
		if tag == "" {
			return nil, nil, nil, fmt.Errorf("custom_groups[%d] tag must not be empty", i)
		}
		if _, dup := declared[tag]; dup {
			return nil, nil, nil, fmt.Errorf("duplicate custom group tag %q", tag)
		}
		validMembers := make([]string, 0, len(cg.Outbounds))
		for _, m := range cg.Outbounds {
			if m == tag {
				continue
			}
			if _, ok := declared[m]; ok {
				validMembers = append(validMembers, m)
			}
		}
		if len(validMembers) == 0 {
			if platform == PlatformIOS {
				continue
			}
			return nil, nil, nil, fmt.Errorf("custom group %q has no valid members", tag)
		}

		groupType := strings.ToLower(strings.TrimSpace(cg.Type))
		entry := map[string]any{
			"type":      groupType,
			"tag":       tag,
			"outbounds": validMembers,
		}
		if cg.InterruptExistConnections {
			entry["interrupt_exist_connections"] = true
		}

		switch groupType {
		case C.TypeSelector:
			if cg.Default != "" && slices.Contains(validMembers, cg.Default) {
				entry["default"] = cg.Default
			}
		case C.TypeURLTest:
			if cg.URL != "" {
				entry["url"] = cg.URL
			} else {
				entry["url"] = testURL
			}
			if cg.Interval != "" {
				entry["interval"] = cg.Interval
			}
			if cg.Tolerance > 0 {
				entry["tolerance"] = cg.Tolerance
			}
			if cg.IdleTimeout != "" {
				entry["idle_timeout"] = cg.IdleTimeout
			}
		case tsubasaxgroup.TypeFallback:
			if cg.URL != "" {
				entry["url"] = cg.URL
			} else {
				entry["url"] = testURL
			}
			if cg.Interval != "" {
				entry["interval"] = cg.Interval
			}
			if cg.IdleTimeout != "" {
				entry["idle_timeout"] = cg.IdleTimeout
			}
		case tsubasaxgroup.TypeLoadBalance:
			if cg.URL != "" {
				entry["url"] = cg.URL
			} else {
				entry["url"] = testURL
			}
			if cg.Interval != "" {
				entry["interval"] = cg.Interval
			}
			if cg.IdleTimeout != "" {
				entry["idle_timeout"] = cg.IdleTimeout
			}
			strategy := strings.ToLower(strings.TrimSpace(cg.Strategy))
			if strategy != "" {
				if strategy != tsubasaxgroup.StrategyRoundRobin && strategy != tsubasaxgroup.StrategyConsistentHashing {
					return nil, nil, nil, fmt.Errorf("custom group %q unsupported loadbalance strategy %q", tag, cg.Strategy)
				}
				entry["strategy"] = strategy
			}
		default:
			return nil, nil, nil, fmt.Errorf("custom group %q unsupported type %q", tag, cg.Type)
		}

		declared[tag] = struct{}{}
		outbounds = append(outbounds, entry)
	}

	return outbounds, declared, serverHosts, nil
}

func appNodeToRawMap(tag string, node AppNodeInput, defaults *AppProtocolOptions) map[string]any {
	obj := map[string]any{
		"type":   "tsubasa",
		"tag":    tag,
		"server": strings.TrimSpace(node.Server),
		"obfs":   node.Obfs,
	}
	transport := strings.ToLower(strings.TrimSpace(node.Transport))
	if transport == "" {
		transport = "udp"
	}
	obj["transport"] = transport

	if tcpSrv := strings.TrimSpace(node.TCPServer); tcpSrv != "" {
		obj["tcp_server"] = tcpSrv
	}
	if psk := strings.TrimSpace(node.PSK); psk != "" {
		obj["psk"] = psk
	}
	if pw := strings.TrimSpace(node.Password); pw != "" {
		obj["password"] = pw
	}
	if viaPSK := strings.TrimSpace(node.ViaPSK); viaPSK != "" {
		obj["via_psk"] = viaPSK
	}
	if viaPW := strings.TrimSpace(node.ViaPassword); viaPW != "" {
		obj["via_password"] = viaPW
	}
	if prefix := strings.TrimSpace(node.ObfsPrefix); prefix != "" {
		obj["obfs_prefix"] = prefix
	}
	if sni := strings.TrimSpace(node.SNI); sni != "" {
		obj["sni"] = sni
	}
	if pin := strings.TrimSpace(node.Pin); pin != "" {
		obj["tls_pin"] = pin
	}
	if look := strings.TrimSpace(node.Look); look != "" {
		obj["look"] = look
	}
	if hello := strings.TrimSpace(node.Hello); hello != "" {
		obj["hello"] = hello
	}
	if node.IP != "" {
		obj["ip"] = node.IP
	}
	if also := normalizeAlsoList(node.Also); len(also) > 0 {
		obj["also"] = also
	}
	mergedProto := mergeProtocolOptions(defaults, node.Protocol)
	// Global protocol_defaults.rests=true applies only to eligible nodes (look=quic without via);
	// explicit per-node rests overrides always pass through for strict outbound validation.
	if mergedProto.Rests != nil && *mergedProto.Rests && (node.Protocol == nil || node.Protocol.Rests == nil) {
		hasVia := strings.TrimSpace(node.ViaPassword) != "" || strings.TrimSpace(node.ViaPSK) != ""
		if !strings.EqualFold(strings.TrimSpace(node.Look), "quic") || hasVia {
			mergedProto.Rests = nil
		}
	}
	applyProtocolOptionsToRawMap(obj, mergedProto)
	return obj
}

func normalizeAlsoList(entries []string) []string {
	if len(entries) == 0 {
		return nil
	}
	out := make([]string, 0, len(entries))
	for _, raw := range entries {
		for part := range strings.SplitSeq(raw, ",") {
			if trimmed := strings.TrimSpace(part); trimmed != "" {
				out = append(out, trimmed)
			}
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func mergeProtocolOptions(defaults, override *AppProtocolOptions) AppProtocolOptions {
	var merged AppProtocolOptions
	if defaults != nil {
		merged = *defaults
	}
	if override == nil {
		return merged
	}
	if override.Paths != nil {
		merged.Paths = override.Paths
	}
	if strings.TrimSpace(override.Hop) != "" {
		merged.Hop = override.Hop
	}
	if override.FEC != nil {
		merged.FEC = override.FEC
	}
	if override.FECMinRedundancy != nil {
		merged.FECMinRedundancy = override.FECMinRedundancy
	}
	if override.FECResidualTarget != nil {
		merged.FECResidualTarget = override.FECResidualTarget
	}
	if override.HARQ != nil {
		merged.HARQ = override.HARQ
	}
	if override.UDPOverStream != nil {
		merged.UDPOverStream = override.UDPOverStream
	}
	if strings.TrimSpace(override.MaxRate) != "" {
		merged.MaxRate = override.MaxRate
	}
	if override.ConnWindow != nil {
		merged.ConnWindow = override.ConnWindow
	}
	if override.MTU != nil {
		merged.MTU = override.MTU
	}
	if override.HTTP3Downgrade != nil {
		merged.HTTP3Downgrade = override.HTTP3Downgrade
	}
	if override.Rests != nil {
		merged.Rests = override.Rests
	}
	if override.NoTailRepair != nil {
		merged.NoTailRepair = override.NoTailRepair
	}
	if strings.TrimSpace(override.Autotune) != "" {
		merged.Autotune = override.Autotune
	}
	if strings.TrimSpace(override.FallbackTimeout) != "" {
		merged.FallbackTimeout = override.FallbackTimeout
	}
	return merged
}

func applyProtocolOptionsToRawMap(obj map[string]any, opts AppProtocolOptions) {
	if opts.Paths != nil && *opts.Paths > 0 {
		obj["paths"] = *opts.Paths
	}
	if hop := strings.TrimSpace(opts.Hop); hop != "" {
		obj["hop"] = hop
	}
	if opts.FEC != nil {
		obj["fec"] = *opts.FEC
	}
	if opts.FECMinRedundancy != nil && *opts.FECMinRedundancy > 0 {
		obj["fec_min_redundancy"] = *opts.FECMinRedundancy
	}
	if opts.FECResidualTarget != nil && *opts.FECResidualTarget > 0 {
		obj["fec_residual_target"] = *opts.FECResidualTarget
	}
	if opts.HARQ != nil {
		obj["harq"] = *opts.HARQ
	}
	if opts.UDPOverStream != nil {
		obj["udp_over_stream"] = *opts.UDPOverStream
	}
	if maxRate := strings.TrimSpace(opts.MaxRate); maxRate != "" {
		obj["max_rate"] = maxRate
	}
	if opts.ConnWindow != nil && *opts.ConnWindow > 0 {
		obj["conn_window"] = *opts.ConnWindow
	}
	if opts.MTU != nil && *opts.MTU > 0 {
		obj["mtu"] = *opts.MTU
	}
	if opts.HTTP3Downgrade != nil {
		obj["http3_downgrade"] = *opts.HTTP3Downgrade
	}
	if opts.Rests != nil {
		obj["rests"] = *opts.Rests
	}
	if opts.NoTailRepair != nil {
		obj["no_tail_repair"] = *opts.NoTailRepair
	}
	if autotune := strings.TrimSpace(opts.Autotune); autotune != "" {
		obj["autotune"] = autotune
	}
	if fbTimeout := strings.TrimSpace(opts.FallbackTimeout); fbTimeout != "" {
		obj["fallback_timeout"] = fbTimeout
	}
}

func normalizeAppNodeIP(raw string) (string, error) {
	if raw == "" {
		return "", nil
	}
	for _, r := range raw {
		if unicode.IsControl(r) || unicode.IsSpace(r) {
			return "", fmt.Errorf("must not contain whitespace or control characters")
		}
	}
	var p4, p6 netip.Prefix
	for part := range strings.SplitSeq(raw, ",") {
		if part == "" {
			return "", fmt.Errorf("empty CIDR entry")
		}
		pfx, err := netip.ParsePrefix(part)
		if err != nil {
			return "", fmt.Errorf("invalid CIDR %q", part)
		}
		addr := pfx.Addr()
		if addr.Zone() != "" {
			return "", fmt.Errorf("IPv6 zone is not allowed in %q", part)
		}
		addr = addr.Unmap()
		if addr.IsUnspecified() || addr.IsMulticast() || addr.IsLoopback() {
			return "", fmt.Errorf("address %q is not a usable tunnel host IP", part)
		}
		normalized := netip.PrefixFrom(addr, pfx.Bits())
		if addr.Is4() {
			if p4.IsValid() {
				return "", fmt.Errorf("duplicate IPv4 CIDR")
			}
			p4 = normalized
		} else {
			if p6.IsValid() {
				return "", fmt.Errorf("duplicate IPv6 CIDR")
			}
			p6 = normalized
		}
	}
	if !p4.IsValid() && !p6.IsValid() {
		return "", fmt.Errorf("at least one CIDR is required")
	}
	switch {
	case p4.IsValid() && p6.IsValid():
		return p4.String() + "," + p6.String(), nil
	case p4.IsValid():
		return p4.String(), nil
	default:
		return p6.String(), nil
	}
}

func convertAppUserRules(rules []AppUserRule) ([]UserRule, error) {
	out := make([]UserRule, 0, len(rules))
	for i, r := range rules {
		if !r.isEnabled() {
			continue
		}
		ur := UserRule{
			Domain:        slices.Clone(r.Domain),
			DomainSuffix:  slices.Clone(r.DomainSuffix),
			DomainKeyword: slices.Clone(r.DomainKeyword),
			DomainRegex:   slices.Clone(r.DomainRegex),
			IPCIDR:        slices.Clone(r.IPCIDR),
			ProcessName:   slices.Clone(r.ProcessName),
			Outbound:      strings.TrimSpace(r.Outbound),
			Reject:        r.Reject,
		}
		if kind := strings.ToUpper(strings.TrimSpace(r.Kind)); kind != "" {
			pattern := strings.TrimSpace(r.Pattern)
			if pattern == "" {
				return nil, fmt.Errorf("user_rules[%d]: pattern must not be empty", i)
			}
			switch kind {
			case "DOMAIN":
				ur.Domain = append(ur.Domain, pattern)
			case "DOMAIN-SUFFIX":
				ur.DomainSuffix = append(ur.DomainSuffix, pattern)
			case "DOMAIN-KEYWORD":
				ur.DomainKeyword = append(ur.DomainKeyword, pattern)
			case "DOMAIN-REGEX":
				ur.DomainRegex = append(ur.DomainRegex, pattern)
			case "IP-CIDR":
				ur.IPCIDR = append(ur.IPCIDR, pattern)
			case "PROCESS-NAME":
				ur.ProcessName = append(ur.ProcessName, pattern)
			default:
				return nil, fmt.Errorf("user_rules[%d]: unsupported kind %q", i, r.Kind)
			}
		}
		out = append(out, ur)
	}
	return out, nil
}

func convertAppDNS(d AppDNSInput) DNSConfig {
	return DNSConfig{
		DisableFakeIP:   d.DisableFakeIP,
		FakeIPv4Range:   d.FakeIPv4Range,
		FakeIPv6Range:   d.FakeIPv6Range,
		RemoteProtocol:  RemoteDNSProtocol(strings.ToLower(strings.TrimSpace(d.RemoteProtocol))),
		RemoteServer:    d.RemoteServer,
		RemotePort:      d.RemotePort,
		RemotePath:      d.RemotePath,
		DirectProtocol:  DirectDNSProtocol(strings.ToLower(strings.TrimSpace(d.DirectProtocol))),
		DirectServer:    d.DirectServer,
		DirectPort:      d.DirectPort,
		DirectPath:      d.DirectPath,
		BootstrapServer: d.BootstrapServer,
		EnableIPv6:      d.EnableIPv6,
	}
}

func buildAppLocalRuleSets(appPlatform, rulesetDir string) []option.RuleSet {
	candidates := []struct {
		tag  string
		file string
	}{
		{ruleset.TagGeositeCN, ruleset.TagGeositeCN + ".srs"},
		{ruleset.TagGeoIPCN, ruleset.TagGeoIPCN + ".srs"},
		{ruleset.TagGeositeAI, ruleset.TagGeositeAI + ".srs"},
	}

	dir := strings.TrimSpace(rulesetDir)
	if dir == "" {
		// macOS tsubasax-core materializes embedded baseline .srs files into <workdir>/rulesets/.
		if appPlatform == AppPlatformMacOS {
			sets := make([]option.RuleSet, 0, len(candidates))
			for _, c := range candidates {
				sets = append(sets, option.RuleSet{
					Type:   C.RuleSetTypeLocal,
					Tag:    []string{c.tag},
					Format: C.RuleSetFormatBinary,
					LocalOptions: option.LocalRuleSet{
						Path: "rulesets/" + c.file,
					},
				})
			}
			return sets
		}
		return nil
	}

	sets := make([]option.RuleSet, 0, len(candidates))
	for _, c := range candidates {
		fullPath := filepath.Join(dir, c.file)
		info, err := os.Stat(fullPath)
		if err == nil && !info.IsDir() {
			sets = append(sets, option.RuleSet{
				Type:   C.RuleSetTypeLocal,
				Tag:    []string{c.tag},
				Format: C.RuleSetFormatBinary,
				LocalOptions: option.LocalRuleSet{
					Path: fullPath,
				},
			})
		}
	}
	return sets
}

type resolvedCustomRuleSet struct {
	tag        string
	outbound   string
	reject     bool
	pureDomain bool
}

func resolveAppCustomRuleSets(
	rulesetDir string,
	customs []AppCustomRuleSet,
	outboundTags map[string]struct{},
) ([]option.RuleSet, []resolvedCustomRuleSet, error) {
	if len(customs) == 0 {
		return nil, nil, nil
	}
	dir := strings.TrimSpace(rulesetDir)
	seen := make(map[string]struct{}, len(customs))
	sets := make([]option.RuleSet, 0, len(customs))
	resolved := make([]resolvedCustomRuleSet, 0, len(customs))

	for i, item := range customs {
		tag := strings.TrimSpace(item.Tag)
		if err := ruleset.ValidateTag(tag); err != nil {
			return nil, nil, fmt.Errorf("custom_rule_sets[%d]: %w", i, err)
		}
		if ruleset.IsBuiltinTag(tag) {
			return nil, nil, fmt.Errorf("custom_rule_sets[%d]: tag %q conflicts with builtin ruleset", i, tag)
		}
		if _, dup := seen[tag]; dup {
			return nil, nil, fmt.Errorf("custom_rule_sets[%d]: duplicate ruleset tag %q", i, tag)
		}
		seen[tag] = struct{}{}

		if _, err := ruleset.NormalizeFormat(item.Format); err != nil {
			return nil, nil, fmt.Errorf("custom_rule_sets[%d] (%s): %w", i, tag, err)
		}
		if !item.isEnabled() {
			continue
		}
		outbound := strings.TrimSpace(item.Outbound)
		if !item.Reject {
			if outbound == "" {
				return nil, nil, fmt.Errorf("custom_rule_sets[%d] (%s): outbound is required when reject is false", i, tag)
			}
			if _, ok := outboundTags[outbound]; !ok {
				return nil, nil, fmt.Errorf("custom_rule_sets[%d] (%s): unknown outbound %q", i, tag, outbound)
			}
		}
		if dir == "" {
			continue
		}

		fullPath, resolvedFmt, found := locateMaterializedRuleSet(dir, tag)
		if !found {
			continue
		}
		info, inspectErr := ruleset.InspectRuleSetFile(fullPath, resolvedFmt)
		if inspectErr != nil {
			return nil, nil, fmt.Errorf("custom_rule_sets[%d] (%s): inspect %q: %w", i, tag, fullPath, inspectErr)
		}
		sets = append(sets, option.RuleSet{
			Type:   C.RuleSetTypeLocal,
			Tag:    []string{tag},
			Format: resolvedFmt,
			LocalOptions: option.LocalRuleSet{
				Path: fullPath,
			},
		})
		resolved = append(resolved, resolvedCustomRuleSet{
			tag:        tag,
			outbound:   outbound,
			reject:     item.Reject,
			pureDomain: info.HasDomainRule && !info.HasIPCIDRRule,
		})
	}
	return sets, resolved, nil
}

func locateMaterializedRuleSet(dir, tag string) (string, string, bool) {
	srsPath := filepath.Join(dir, tag+".srs")
	if info, err := os.Stat(srsPath); err == nil && !info.IsDir() {
		return srsPath, C.RuleSetFormatBinary, true
	}
	jsonPath := filepath.Join(dir, tag+".json")
	if info, err := os.Stat(jsonPath); err == nil && !info.IsDir() {
		return jsonPath, C.RuleSetFormatSource, true
	}
	return "", "", false
}

func injectCustomRuleSetRouteRules(routeSection map[string]any, customs []resolvedCustomRuleSet) {
	existing, _ := routeSection["rules"].([]map[string]any)
	insertIdx := len(existing)

	// Anchor right after the non-clash_mode LocalDomainSuffixes() direct rule (which follows ip_is_private),
	// falling back to the first built-in rule_set rule so custom rulesets never preempt LAN bypass.
	for i, ruleMap := range existing {
		if _, hasClashMode := ruleMap["clash_mode"]; hasClashMode {
			continue
		}
		if out, ok := ruleMap["outbound"].(string); ok && out == OutboundDirect {
			if suffixes, hasSuffix := ruleMap["domain_suffix"].([]string); hasSuffix && len(suffixes) > 0 {
				insertIdx = i + 1
			}
		}
	}
	if insertIdx == len(existing) {
		for i, ruleMap := range existing {
			if rs, ok := ruleMap["rule_set"].([]string); ok && len(rs) > 0 {
				insertIdx = i
				break
			}
		}
	}

	customRules := make([]map[string]any, 0, len(customs))
	for _, cr := range customs {
		if cr.reject {
			customRules = append(customRules, map[string]any{
				"rule_set": []string{cr.tag},
				"action":   C.RuleActionTypeReject,
			})
		} else {
			customRules = append(customRules, map[string]any{
				"rule_set": []string{cr.tag},
				"outbound": cr.outbound,
			})
		}
	}

	merged := make([]map[string]any, 0, len(existing)+len(customRules))
	merged = append(merged, existing[:insertIdx]...)
	merged = append(merged, customRules...)
	merged = append(merged, existing[insertIdx:]...)
	routeSection["rules"] = merged
}

func injectCustomRuleSetDNSRules(dnsSection map[string]any, customs []resolvedCustomRuleSet, dnsInput AppDNSInput) {
	fakeIPEnabled := !dnsInput.DisableFakeIP
	fakeIPQueryTypes := []string{"A"}
	if dnsInput.EnableIPv6 {
		fakeIPQueryTypes = []string{"A", "AAAA"}
	}

	customDNSRules := make([]map[string]any, 0, len(customs)*2)
	for _, cr := range customs {
		if !cr.pureDomain {
			continue
		}
		switch {
		case cr.reject:
			customDNSRules = append(customDNSRules, map[string]any{
				"rule_set": []string{cr.tag},
				"action":   C.RuleActionTypeReject,
			})
		case cr.outbound == OutboundDirect || cr.outbound == GroupDirectCN:
			customDNSRules = append(customDNSRules, map[string]any{
				"rule_set": []string{cr.tag},
				"server":   DNSServerDirect,
			})
		case fakeIPEnabled:
			customDNSRules = append(customDNSRules,
				map[string]any{
					"rule_set":    []string{cr.tag},
					"query_type":  fakeIPQueryTypes,
					"server":      DNSServerFakeIP,
					"rewrite_ttl": DefaultFakeIPTTL,
				},
				map[string]any{
					"rule_set": []string{cr.tag},
					"server":   DNSServerRemote,
				},
			)
		default:
			customDNSRules = append(customDNSRules, map[string]any{
				"rule_set": []string{cr.tag},
				"server":   DNSServerRemote,
			})
		}
	}
	if len(customDNSRules) == 0 {
		return
	}

	existing, _ := dnsSection["rules"].([]map[string]any)
	insertIdx := len(existing)
	for i, ruleMap := range existing {
		if rs, ok := ruleMap["rule_set"].([]string); ok && slices.Contains(rs, ruleset.TagGeositeCN) {
			insertIdx = i
			break
		}
		if srv, ok := ruleMap["server"].(string); ok && srv == DNSServerFakeIP {
			if _, hasClashMode := ruleMap["clash_mode"]; !hasClashMode {
				if _, hasDomain := ruleMap["domain"]; !hasDomain {
					if _, hasSuffix := ruleMap["domain_suffix"]; !hasSuffix {
						if _, hasKW := ruleMap["domain_keyword"]; !hasKW {
							if _, hasRe := ruleMap["domain_regex"]; !hasRe {
								insertIdx = i
								break
							}
						}
					}
				}
			}
		}
	}

	merged := make([]map[string]any, 0, len(existing)+len(customDNSRules))
	merged = append(merged, existing[:insertIdx]...)
	merged = append(merged, customDNSRules...)
	merged = append(merged, existing[insertIdx:]...)
	dnsSection["rules"] = merged
}

func buildAppMeshEndpoints(platform Platform, meshCfg *AppMeshInput) ([]map[string]any, error) {
	if meshCfg == nil || !meshCfg.Enabled {
		return nil, nil
	}
	transport := strings.ToLower(strings.TrimSpace(meshCfg.Transport))
	if transport == "" {
		transport = "udp"
	}
	switch transport {
	case "udp", "auto":
	default:
		return nil, fmt.Errorf("unsupported mesh transport %q", meshCfg.Transport)
	}

	isMobile := platform == PlatformIOS || platform == PlatformAndroid
	var enableDHT bool
	if meshCfg.EnableDHT != nil {
		enableDHT = *meshCfg.EnableDHT
	} else {
		// Default DHT off on iOS to stay within the 50 MiB PacketTunnel Jetsam budget;
		// explicit EnableDHT=true remains supported.
		enableDHT = platform != PlatformIOS
	}
	exposeLocal := meshCfg.ExposeLocalPorts && !isMobile

	ep := map[string]any{
		"type":                MeshEndpointType,
		"tag":                 MeshEndpointTag,
		"transport":           transport,
		"enable_dht":          enableDHT,
		"expose_local_ports":  exposeLocal,
		"allow_remote_manage": meshCfg.AllowRemoteManage,
	}
	if stateDir := strings.TrimSpace(meshCfg.StateDir); stateDir != "" {
		ep["state_dir"] = stateDir
	}
	if addr := strings.TrimSpace(meshCfg.AdapterAddr); addr != "" {
		ep["adapter_addr"] = addr
	}
	if meshCfg.AdapterMTU > 0 {
		ep["adapter_mtu"] = meshCfg.AdapterMTU
	}
	return []map[string]any{ep}, nil
}

func injectMeshDNS(dnsSection map[string]any) {
	servers, _ := dnsSection["servers"].([]map[string]any)
	servers = append(servers, map[string]any{
		"type":     MeshDNSType,
		"tag":      MeshDNSTag,
		"endpoint": MeshEndpointTag,
	})
	dnsSection["servers"] = servers

	// Prepend .internal -> mesh-dns above clash_mode, user rules, and FakeIP so private mesh
	// hostnames always resolve deterministically without FakeIP hijacking or public DNS leaks.
	existing, _ := dnsSection["rules"].([]map[string]any)
	prefixed := make([]map[string]any, 0, len(existing)+1)
	prefixed = append(prefixed, map[string]any{
		"domain_suffix": []string{".internal"},
		"server":        MeshDNSTag,
	})
	prefixed = append(prefixed, existing...)
	dnsSection["rules"] = prefixed
}

func injectMeshRouteRule(routeSection map[string]any) {
	existing, _ := routeSection["rules"].([]map[string]any)
	insertIdx := 0
	for i, ruleMap := range existing {
		action, _ := ruleMap["action"].(string)
		if action == C.RuleActionTypeSniff || action == C.RuleActionTypeHijackDNS {
			insertIdx = i + 1
			continue
		}
		break
	}
	meshRule := map[string]any{
		"preferred_by": []string{MeshEndpointTag},
		"outbound":     MeshEndpointTag,
	}
	merged := make([]map[string]any, 0, len(existing)+1)
	merged = append(merged, existing[:insertIdx]...)
	merged = append(merged, meshRule)
	merged = append(merged, existing[insertIdx:]...)
	routeSection["rules"] = merged
}

func validateAndBuildLANConfig(req AppProfileRequest) ([]map[string]string, []string, bool, error) {
	var users []map[string]string
	seenNames := make(map[string]struct{}, len(req.LANDevices))
	for i, dev := range req.LANDevices {
		if !dev.isEnabled() {
			continue
		}
		name := strings.TrimSpace(dev.Name)
		if name == "" {
			return nil, nil, false, fmt.Errorf("lan_devices[%d]: name must not be empty", i)
		}
		for _, r := range name {
			if unicode.IsControl(r) {
				return nil, nil, false, fmt.Errorf("lan_devices[%d]: name must not contain control characters", i)
			}
		}
		lowerName := strings.ToLower(name)
		if _, dup := seenNames[lowerName]; dup {
			return nil, nil, false, fmt.Errorf("lan_devices[%d]: duplicate enabled device name %q", i, name)
		}
		seenNames[lowerName] = struct{}{}

		key := strings.TrimSpace(dev.Key)
		if len(key) < minLANDeviceKeyLength {
			return nil, nil, false, fmt.Errorf("lan_devices[%d] (%s): key must be at least %d characters", i, name, minLANDeviceKeyLength)
		}
		for _, r := range key {
			if unicode.IsControl(r) || unicode.IsSpace(r) {
				return nil, nil, false, fmt.Errorf("lan_devices[%d] (%s): key must not contain whitespace or control characters", i, name)
			}
		}
		users = append(users, map[string]string{
			"username": name,
			"password": key,
		})
	}

	allowed := slices.Clone(defaultLANPrivateSourceCIDRs)
	seenCIDR := make(map[string]struct{}, len(allowed)+len(req.LANAllowCIDRs)+len(req.LANNoKeyCIDRs))
	for _, c := range allowed {
		seenCIDR[c] = struct{}{}
	}
	appendValidatedCIDRs := func(field string, rawList []string) error {
		for i, raw := range rawList {
			trimmed := strings.TrimSpace(raw)
			if trimmed == "" {
				continue
			}
			pfx, err := netip.ParsePrefix(trimmed)
			if err != nil {
				return fmt.Errorf("%s[%d]: invalid CIDR %q", field, i, raw)
			}
			if pfx.Addr().Zone() != "" {
				return fmt.Errorf("%s[%d]: IPv6 zone is not allowed in %q", field, i, raw)
			}
			canonical := pfx.Masked().String()
			if _, exists := seenCIDR[canonical]; !exists {
				seenCIDR[canonical] = struct{}{}
				allowed = append(allowed, canonical)
			}
		}
		return nil
	}
	if err := appendValidatedCIDRs("lan_allow_cidrs", req.LANAllowCIDRs); err != nil {
		return nil, nil, false, err
	}
	hasNoKeyCIDR := false
	for _, raw := range req.LANNoKeyCIDRs {
		if strings.TrimSpace(raw) != "" {
			hasNoKeyCIDR = true
			break
		}
	}
	if err := appendValidatedCIDRs("lan_no_key_cidrs", req.LANNoKeyCIDRs); err != nil {
		return nil, nil, false, err
	}
	if len(users) > 0 && hasNoKeyCIDR {
		return nil, nil, false, fmt.Errorf("lan_no_key_cidrs cannot be combined with enabled lan_devices: sing-box mixed-in enforces uniform key authentication on a single listener")
	}

	hasControlled := len(users) > 0 || len(req.LANAllowCIDRs) > 0 || hasNoKeyCIDR
	return users, allowed, hasControlled, nil
}

func injectLANSourceProtectionRule(routeSection map[string]any, allowedCIDRs []string) {
	existing, _ := routeSection["rules"].([]map[string]any)
	// Reject non-LAN public sources hitting mixed-in before sniff/hijack-dns to prevent open-proxy abuse.
	protectRule := map[string]any{
		"type": C.RuleTypeLogical,
		"mode": C.LogicalTypeAnd,
		"rules": []map[string]any{
			{
				"inbound": []string{"mixed-in"},
			},
			{
				"source_ip_cidr": allowedCIDRs,
				"invert":         true,
			},
		},
		"action": C.RuleActionTypeReject,
	}
	prefixed := make([]map[string]any, 0, len(existing)+1)
	prefixed = append(prefixed, protectRule)
	prefixed = append(prefixed, existing...)
	routeSection["rules"] = prefixed
}

func reservedOutboundTagSet() map[string]struct{} {
	return map[string]struct{}{
		OutboundDirect: {},
		OutboundBlock:  {},
		GroupDefault:   {},
		GroupAI:        {},
		GroupDirectCN:  {},
		GroupAuto:      {},
		GroupFallback:  {},
	}
}

func isReservedTag(tag string, reserved map[string]struct{}) bool {
	_, ok := reserved[tag]
	return ok
}

func selectedOrFallback(candidate string, members []string, fallback string) string {
	if candidate != "" && slices.Contains(members, candidate) {
		return candidate
	}
	return fallback
}

func extractHostOnly(rawServer string) string {
	trimmed := strings.TrimSpace(rawServer)
	if trimmed == "" {
		return ""
	}
	if host, _, err := net.SplitHostPort(trimmed); err == nil {
		return strings.Trim(host, "[]")
	}
	if strings.HasPrefix(trimmed, "[") {
		if end := strings.Index(trimmed, "]"); end > 1 {
			return trimmed[1:end]
		}
	}
	if idx := strings.LastIndex(trimmed, ":"); idx > 0 {
		return trimmed[:idx]
	}
	return trimmed
}
