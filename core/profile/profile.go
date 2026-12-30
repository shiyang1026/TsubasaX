package profile

import (
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"net"
	"net/netip"
	"slices"
	"strconv"
	"strings"

	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/common/json/badoption"

	tsubasaxgroup "github.com/shiyang1026/TsubasaX/core/internal/group"
	"github.com/shiyang1026/TsubasaX/core/ruleset"
)

type (
	Platform          string
	InboundMode       string
	OutboundMode      string
	RemoteDNSProtocol string
	DirectDNSProtocol string
)

const (
	PlatformDesktop Platform = "desktop"
	PlatformIOS     Platform = "ios"
	PlatformAndroid Platform = "android"

	InboundSystemProxy InboundMode = "system_proxy"
	InboundTUN         InboundMode = "tun"
	InboundBoth        InboundMode = "both"

	ModeRule   OutboundMode = "Rule"
	ModeGlobal OutboundMode = "Global"
	ModeDirect OutboundMode = "Direct"

	DNSProtocolDoH                 RemoteDNSProtocol = "doh"
	DNSProtocolDoT                 RemoteDNSProtocol = "dot"
	DNSProtocolDoQ                 RemoteDNSProtocol = "doq"
	DirectDNSDoH                   DirectDNSProtocol = "doh"
	DirectDNSDoT                   DirectDNSProtocol = "dot"
	DirectDNSUDP                   DirectDNSProtocol = "udp"
	DirectDNSLocal                 DirectDNSProtocol = "local"
	DefaultURLTest                 string            = "http://www.gstatic.com/generate_204"
	DefaultFakeIPv4                string            = "198.18.0.0/15"
	DefaultFakeIPv6                string            = "fc00::/18"
	DefaultFakeIPTTL               uint32            = 60
	DefaultTUNIPv4                 string            = "172.19.0.1/30"
	DefaultTUNIPv6                 string            = "fdfe:dcba:9876::1/126"
	DefaultMixedHost               string            = "127.0.0.1"
	DefaultMixedPort               uint16            = 7890
	DefaultIOSTUNMTU               uint32            = 4064
	DefaultAndroidTUNMTU           uint32            = 1500
	DefaultIOSDNSCacheCapacity     uint32            = 1024
	DefaultAndroidDNSCacheCapacity uint32            = 2048
	ServiceOOMKiller               string            = "oom-killer"
)

const (
	GroupDefault   = "默认出口"
	GroupAI        = "AI 专线"
	GroupDirectCN  = "国内直连"
	GroupAuto      = "自动选择"
	GroupFallback  = "故障转移"
	OutboundDirect = "direct"
	OutboundBlock  = "block"

	DNSServerBootstrap = "dns-bootstrap"
	DNSServerLocal     = "dns-local"
	DNSServerDirect    = "dns-direct"
	DNSServerRemote    = "dns-remote"
	DNSServerFakeIP    = "dns-fakeip"
)

var localDomainSuffixes = []string{
	"localhost",
	"local",
	"lan",
	"home.arpa",
	"internal",
	"localdomain",
	"home",
	"corp",
	"intranet",
	"private",
}

func LocalDomainSuffixes() []string {
	return slices.Clone(localDomainSuffixes)
}

type NodeOutbound struct {
	Tag string
	Raw json.RawMessage
}

type CustomGroup struct {
	Tag                       string
	Type                      string
	Outbounds                 []string
	Default                   string
	URL                       string
	Interval                  string
	Tolerance                 uint16
	IdleTimeout               string
	Strategy                  string
	InterruptExistConnections bool
}

type UserRule struct {
	Domain        []string
	DomainSuffix  []string
	DomainKeyword []string
	DomainRegex   []string
	IPCIDR        []string
	ProcessName   []string
	Outbound      string
	Reject        bool
}

type MixedConfig struct {
	Listen         string
	ListenPort     uint16
	SetSystemProxy bool
}

type TUNConfig struct {
	InterfaceName  string
	MTU            uint32
	Stack          string
	AutoRoute      bool
	StrictRoute    bool
	IPv4Address    string
	IPv6Address    string
	IncludePackage []string
	ExcludePackage []string
}

type DNSConfig struct {
	DisableFakeIP   bool
	FakeIPv4Range   string
	FakeIPv6Range   string
	RemoteProtocol  RemoteDNSProtocol
	RemoteServer    string
	RemotePort      uint16
	RemotePath      string
	DirectProtocol  DirectDNSProtocol
	DirectServer    string
	DirectPort      uint16
	DirectPath      string
	BootstrapServer string
	EnableIPv6      bool
}

type ControlAPIConfig struct {
	Listen         string
	Secret         string
	ExternalUI     string
	AllowedOrigins []string
}

type Config struct {
	Platform      Platform
	InboundMode   InboundMode
	OutboundMode  OutboundMode
	Nodes         []NodeOutbound
	CustomGroups  []CustomGroup
	UserRules     []UserRule
	RuleSets      []option.RuleSet
	Mixed         MixedConfig
	TUN           TUNConfig
	DNS           DNSConfig
	ControlAPI    ControlAPIConfig
	URLTestURL    string
	CacheFilePath string
	LogLevel      string
	LogDisabled   bool
}

func Build(cfg Config) ([]byte, error) {
	platform, err := normalizePlatform(cfg.Platform)
	if err != nil {
		return nil, err
	}
	inboundMode, err := normalizeInboundMode(cfg.InboundMode)
	if err != nil {
		return nil, err
	}
	outboundMode, err := normalizeOutboundMode(cfg.OutboundMode)
	if err != nil {
		return nil, err
	}

	inbounds, err := buildInbounds(platform, inboundMode, cfg)
	if err != nil {
		return nil, err
	}
	outbounds, outboundTags, err := buildOutbounds(platform, cfg)
	if err != nil {
		return nil, err
	}

	ruleSetTags := collectRuleSetTags(cfg.RuleSets)
	dnsSection, localDNSTag, err := buildDNS(platform, cfg, ruleSetTags)
	if err != nil {
		return nil, err
	}
	routeSection, err := buildRoute(platform, cfg, outboundTags, ruleSetTags, localDNSTag)
	if err != nil {
		return nil, err
	}

	doc := map[string]any{
		"log":       buildLog(cfg),
		"dns":       dnsSection,
		"inbounds":  inbounds,
		"outbounds": outbounds,
		"route":     routeSection,
	}
	if services := buildServices(platform); len(services) > 0 {
		doc["services"] = services
	}

	experimental := buildExperimental(cfg, outboundMode)
	if len(experimental) > 0 {
		doc["experimental"] = experimental
	}

	out, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return nil, fmt.Errorf("encode profile config: %w", err)
	}
	return out, nil
}

func normalizePlatform(p Platform) (Platform, error) {
	switch p {
	case "", PlatformDesktop:
		return PlatformDesktop, nil
	case PlatformIOS, PlatformAndroid:
		return p, nil
	default:
		return "", fmt.Errorf("unsupported platform %q", p)
	}
}

func normalizeInboundMode(m InboundMode) (InboundMode, error) {
	switch m {
	case "", InboundSystemProxy:
		return InboundSystemProxy, nil
	case InboundTUN, InboundBoth:
		return m, nil
	default:
		return "", fmt.Errorf("unsupported inbound mode %q", m)
	}
}

func normalizeOutboundMode(m OutboundMode) (OutboundMode, error) {
	switch OutboundMode(strings.TrimSpace(string(m))) {
	case "", ModeRule:
		return ModeRule, nil
	case ModeGlobal:
		return ModeGlobal, nil
	case ModeDirect:
		return ModeDirect, nil
	default:
		return "", fmt.Errorf("unsupported outbound mode %q", m)
	}
}

func buildLog(cfg Config) map[string]any {
	if cfg.LogDisabled {
		return map[string]any{"disabled": true}
	}
	level := strings.TrimSpace(cfg.LogLevel)
	if level == "" {
		level = "info"
	}
	return map[string]any{
		"level":     level,
		"timestamp": true,
	}
}

func buildInbounds(platform Platform, mode InboundMode, cfg Config) ([]map[string]any, error) {
	inbounds := make([]map[string]any, 0, 2)

	if mode == InboundSystemProxy || mode == InboundBoth {
		listen := strings.TrimSpace(cfg.Mixed.Listen)
		if listen == "" {
			listen = DefaultMixedHost
		}
		port := cfg.Mixed.ListenPort
		if port == 0 {
			port = DefaultMixedPort
		}
		mixed := map[string]any{
			"type":        C.TypeMixed,
			"tag":         "mixed-in",
			"listen":      listen,
			"listen_port": port,
		}
		if cfg.Mixed.SetSystemProxy {
			mixed["set_system_proxy"] = true
		}
		inbounds = append(inbounds, mixed)
	}

	if mode == InboundTUN || mode == InboundBoth {
		ipv4 := strings.TrimSpace(cfg.TUN.IPv4Address)
		if ipv4 == "" {
			ipv4 = DefaultTUNIPv4
		}
		if _, err := netip.ParsePrefix(ipv4); err != nil {
			return nil, fmt.Errorf("invalid tun ipv4 address %q: %w", ipv4, err)
		}
		addrs := []string{ipv4}
		if cfg.DNS.EnableIPv6 {
			ipv6 := strings.TrimSpace(cfg.TUN.IPv6Address)
			if ipv6 == "" {
				ipv6 = DefaultTUNIPv6
			}
			if _, err := netip.ParsePrefix(ipv6); err != nil {
				return nil, fmt.Errorf("invalid tun ipv6 address %q: %w", ipv6, err)
			}
			addrs = append(addrs, ipv6)
		}

		stack := strings.TrimSpace(cfg.TUN.Stack)
		if stack == "" {
			switch platform {
			case PlatformDesktop:
				stack = "mixed"
			case PlatformIOS:
				stack = "system"
			default:
				// On Android non-root VpnService, excluding the app's own UID blocks system/mixed TCP
				// SYN-ACK writeback into tun0, while sing-tun GVisor.Start() sets isLocalStack=true
				// (32 KiB default / 128 KiB max TCP buffers).
				stack = "gvisor"
			}
		}
		switch stack {
		case "system", "gvisor", "mixed":
		default:
			return nil, fmt.Errorf("unsupported tun stack %q", stack)
		}

		tunInbound := map[string]any{
			"type":       C.TypeTun,
			"tag":        "tun-in",
			"address":    addrs,
			"dns_mode":   "hijack",
			"auto_route": cfg.TUN.AutoRoute,
			"stack":      stack,
		}
		if cfg.TUN.StrictRoute {
			tunInbound["strict_route"] = true
		}
		if cfg.TUN.InterfaceName != "" {
			tunInbound["interface_name"] = cfg.TUN.InterfaceName
		}
		if cfg.TUN.MTU > 0 {
			tunInbound["mtu"] = cfg.TUN.MTU
		} else if platform == PlatformIOS {
			tunInbound["mtu"] = DefaultIOSTUNMTU
		} else if platform == PlatformAndroid {
			tunInbound["mtu"] = DefaultAndroidTUNMTU
		}
		if len(cfg.TUN.IncludePackage) > 0 {
			tunInbound["include_package"] = cfg.TUN.IncludePackage
		}
		if len(cfg.TUN.ExcludePackage) > 0 {
			tunInbound["exclude_package"] = cfg.TUN.ExcludePackage
		}
		inbounds = append(inbounds, tunInbound)
	}

	return inbounds, nil
}

func buildOutbounds(platform Platform, cfg Config) ([]any, map[string]struct{}, error) {
	reserved := map[string]struct{}{
		OutboundDirect: {},
		OutboundBlock:  {},
		GroupDefault:   {},
		GroupAI:        {},
		GroupDirectCN:  {},
		GroupAuto:      {},
		GroupFallback:  {},
	}

	testURL := strings.TrimSpace(cfg.URLTestURL)
	if testURL == "" {
		testURL = DefaultURLTest
	}

	probeInterval := "3m"
	if platform == PlatformIOS {
		probeInterval = "5m"
	}

	outbounds := make([]any, 0, len(cfg.Nodes)*3+len(cfg.CustomGroups)+7)
	declared := make(map[string]struct{}, len(cfg.Nodes)*3+len(cfg.CustomGroups)+7)
	nodeTags := make([]string, 0, len(cfg.Nodes))

	for i, node := range cfg.Nodes {
		tag := strings.TrimSpace(node.Tag)
		if tag == "" {
			return nil, nil, fmt.Errorf("node[%d] tag must not be empty", i)
		}
		if _, isReserved := reserved[tag]; isReserved {
			return nil, nil, fmt.Errorf("node[%d] tag %q conflicts with reserved outbound tag", i, tag)
		}
		if _, dup := declared[tag]; dup {
			return nil, nil, fmt.Errorf("duplicate node tag %q", tag)
		}

		var obj map[string]any
		if err := json.Unmarshal(node.Raw, &obj); err != nil {
			return nil, nil, fmt.Errorf("decode node %q outbound json: %w", tag, err)
		}
		if obj == nil {
			return nil, nil, fmt.Errorf("node %q outbound json must be a JSON object", tag)
		}
		if existingTag, hasTag := obj["tag"]; hasTag {
			if existingStr, ok := existingTag.(string); !ok || existingStr != tag {
				return nil, nil, fmt.Errorf("node %q outbound json tag mismatch (%v)", tag, existingTag)
			}
		} else {
			obj["tag"] = tag
		}

		expanded, expandErr := expandTsubasaFallbackNode(tag, obj, platform, testURL, probeInterval)
		if expandErr != nil {
			return nil, nil, fmt.Errorf("expand node %q: %w", tag, expandErr)
		}
		for _, item := range expanded {
			itemTag, _ := item["tag"].(string)
			if itemTag != "" && itemTag != tag {
				if _, isReserved := reserved[itemTag]; isReserved {
					return nil, nil, fmt.Errorf("node %q synthetic outbound tag %q conflicts with reserved outbound tag", tag, itemTag)
				}
				if _, dup := declared[itemTag]; dup {
					return nil, nil, fmt.Errorf("node %q synthetic outbound tag %q conflicts with existing outbound tag", tag, itemTag)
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

		outbounds = append(outbounds,
			map[string]any{
				"type":      C.TypeSelector,
				"tag":       GroupDefault,
				"outbounds": defaultMembers,
				"default":   GroupAuto,
			},
			map[string]any{
				"type":      C.TypeSelector,
				"tag":       GroupAI,
				"outbounds": aiMembers,
				"default":   GroupDefault,
			},
			map[string]any{
				"type":      C.TypeSelector,
				"tag":       GroupDirectCN,
				"outbounds": []string{OutboundDirect, GroupDefault},
				"default":   OutboundDirect,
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

	for i, cg := range cfg.CustomGroups {
		tag := strings.TrimSpace(cg.Tag)
		if tag == "" {
			return nil, nil, fmt.Errorf("custom_groups[%d] tag must not be empty", i)
		}
		if _, dup := declared[tag]; dup {
			return nil, nil, fmt.Errorf("duplicate custom group tag %q", tag)
		}
		if len(cg.Outbounds) == 0 {
			return nil, nil, fmt.Errorf("custom group %q outbounds must not be empty", tag)
		}

		groupType := strings.ToLower(strings.TrimSpace(cg.Type))
		entry := map[string]any{
			"type":      groupType,
			"tag":       tag,
			"outbounds": slices.Clone(cg.Outbounds),
		}
		if cg.InterruptExistConnections {
			entry["interrupt_exist_connections"] = true
		}

		switch groupType {
		case C.TypeSelector:
			if cg.Default != "" {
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
					return nil, nil, fmt.Errorf("custom group %q unsupported loadbalance strategy %q", tag, cg.Strategy)
				}
				entry["strategy"] = strategy
			}
		default:
			return nil, nil, fmt.Errorf("custom group %q unsupported type %q", tag, cg.Type)
		}

		declared[tag] = struct{}{}
		outbounds = append(outbounds, entry)
	}

	return outbounds, declared, nil
}

func stripTsubasaPlaintextPasswords(m map[string]any, platform Platform) {
	if strings.TrimSpace(stringField(m, "psk")) != "" || platform == PlatformIOS {
		delete(m, "password")
	}
	if strings.TrimSpace(stringField(m, "via_psk")) != "" || platform == PlatformIOS {
		delete(m, "via_password")
	}
}

func stripTsubasaFallbackFields(m map[string]any, platform Platform) {
	delete(m, "tcp_server")
	delete(m, "tls_pin")
	delete(m, "tls_insecure")
	delete(m, "fallback_timeout")
	stripTsubasaPlaintextPasswords(m, platform)
}

const defaultNodeFallbackTimeout = "8s"

func hasNonEmptyAlso(obj map[string]any) bool {
	raw, ok := obj["also"]
	if !ok || raw == nil {
		return false
	}
	switch v := raw.(type) {
	case string:
		return strings.TrimSpace(v) != ""
	case []string:
		return len(v) > 0
	case []any:
		return len(v) > 0
	default:
		return true
	}
}

func parseFallbackTimeoutField(obj map[string]any) (string, bool, error) {
	rawVal, exists := obj["fallback_timeout"]
	if !exists || rawVal == nil {
		return defaultNodeFallbackTimeout, true, nil
	}
	rawStr, ok := rawVal.(string)
	if !ok {
		return "", false, errors.New("fallback_timeout must be a duration string")
	}
	trimmed := strings.TrimSpace(rawStr)
	if trimmed == "" {
		return defaultNodeFallbackTimeout, true, nil
	}
	encoded, err := json.Marshal(trimmed)
	if err != nil {
		return "", false, fmt.Errorf("invalid fallback_timeout %q: %w", trimmed, err)
	}
	var dur badoption.Duration
	if err := dur.UnmarshalJSON(encoded); err != nil {
		return "", false, fmt.Errorf("invalid fallback_timeout %q: %w", trimmed, err)
	}
	if dur < 0 {
		return "", false, fmt.Errorf("fallback_timeout %q must not be negative", trimmed)
	}
	if dur == 0 {
		return "", false, nil
	}
	return trimmed, true, nil
}

// expandTsubasaFallbackNode maps tsubasa v312+ TCP/Auto transport nodes onto sing-box's
// native AnyTLS outbound (avoiding TCP-over-TCP meltdown) and fallback group while keeping
// the public node tag unchanged for selectors, URLTest, and routing rules.
func expandTsubasaFallbackNode(tag string, obj map[string]any, platform Platform, testURL, probeInterval string) ([]map[string]any, error) {
	typ, _ := obj["type"].(string)
	if !strings.EqualFold(strings.TrimSpace(typ), "tsubasa") {
		return []map[string]any{obj}, nil
	}
	transport := strings.ToLower(strings.TrimSpace(stringField(obj, "transport")))
	if transport != "auto" && transport != "tcp" {
		cleaned := maps.Clone(obj)
		stripTsubasaPlaintextPasswords(cleaned, platform)
		return []map[string]any{cleaned}, nil
	}
	if hasNonEmptyAlso(obj) {
		return nil, fmt.Errorf("tsubasa also multi-entry is incompatible with transport %q", transport)
	}
	if strings.TrimSpace(stringField(obj, "via_password")) != "" || strings.TrimSpace(stringField(obj, "via_psk")) != "" {
		if transport == "tcp" {
			return nil, errors.New("tsubasa relay chain (via) cannot use tcp/anytls transport")
		}
		udpObj := maps.Clone(obj)
		udpObj["transport"] = "udp"
		stripTsubasaFallbackFields(udpObj, platform)
		return []map[string]any{udpObj}, nil
	}
	password := strings.TrimSpace(stringField(obj, "password"))
	if password == "" {
		if transport == "tcp" {
			return nil, errors.New("tsubasa tcp/anytls transport requires plaintext password")
		}
		udpObj := maps.Clone(obj)
		udpObj["transport"] = "udp"
		stripTsubasaFallbackFields(udpObj, platform)
		return []map[string]any{udpObj}, nil
	}

	anytlsAddr := strings.TrimSpace(stringField(obj, "tcp_server"))
	if anytlsAddr == "" {
		anytlsAddr = strings.TrimSpace(stringField(obj, "server"))
	}
	anytlsOutbound, err := buildAnyTLSOutboundFromTsubasa(tag, anytlsAddr, password, obj, platform)
	if err != nil {
		return nil, err
	}
	if transport == "tcp" {
		return []map[string]any{anytlsOutbound}, nil
	}

	fbTimeout, hasFBTimeout, err := parseFallbackTimeoutField(obj)
	if err != nil {
		return nil, err
	}

	primaryTag := tag + "::tsubasa"
	fallbackTag := tag + "::anytls"

	primary := maps.Clone(obj)
	primary["tag"] = primaryTag
	primary["transport"] = "udp"
	stripTsubasaFallbackFields(primary, platform)

	anytlsOutbound["tag"] = fallbackTag

	fbGroup := map[string]any{
		"type":      tsubasaxgroup.TypeFallback,
		"tag":       tag,
		"outbounds": []string{primaryTag, fallbackTag},
		"url":       testURL,
		"interval":  probeInterval,
	}
	if hasFBTimeout {
		fbGroup["fallback_timeout"] = fbTimeout
	}
	return []map[string]any{primary, anytlsOutbound, fbGroup}, nil
}

func buildAnyTLSOutboundFromTsubasa(tag, rawServer, password string, obj map[string]any, platform Platform) (map[string]any, error) {
	trimmed := strings.TrimSpace(rawServer)
	host, portStr, err := net.SplitHostPort(trimmed)
	var port int
	if err != nil {
		sp, ok := numberField(obj, "server_port")
		if !ok || trimmed == "" || sp < 1 || sp > 65535 {
			return nil, fmt.Errorf("parse server %q for anytls: %w", rawServer, err)
		}
		host = strings.Trim(trimmed, "[]")
		port = sp
	} else {
		port, err = strconv.Atoi(portStr)
		if err != nil || port < 1 || port > 65535 {
			return nil, fmt.Errorf("invalid server port %q for anytls", portStr)
		}
	}

	sni := firstCommaToken(stringField(obj, "sni"))
	if sni == "" && net.ParseIP(host) == nil {
		sni = host
	}
	tlsObj := map[string]any{
		"enabled": true,
	}
	if sni != "" {
		tlsObj["server_name"] = sni
	}
	if pinRaw := strings.TrimSpace(stringField(obj, "tls_pin")); pinRaw != "" {
		pinNorm := strings.ToLower(pinRaw)
		if after, ok := strings.CutPrefix(pinNorm, "sha256:"); ok {
			pinNorm = after
		} else if after, ok := strings.CutPrefix(pinNorm, "sha-256:"); ok {
			pinNorm = after
		}
		pinNorm = strings.ReplaceAll(pinNorm, ":", "")
		pinBytes, derr := hex.DecodeString(pinNorm)
		if derr != nil || len(pinBytes) != 32 {
			return nil, fmt.Errorf("invalid tls_pin %q for anytls (expected 64-hex SPKI SHA-256)", pinRaw)
		}
		tlsObj["certificate_public_key_sha256"] = []string{base64.StdEncoding.EncodeToString(pinBytes)}
	} else if insecure, ok := obj["tls_insecure"].(bool); ok && insecure {
		tlsObj["insecure"] = true
	} else if sni == "" {
		tlsObj["server_name"] = "node.tsubasax.local"
	}

	minIdle := 1
	if platform == PlatformIOS || platform == PlatformAndroid {
		minIdle = 0
	}
	return map[string]any{
		"type":                        C.TypeAnyTLS,
		"tag":                         tag,
		"server":                      host,
		"server_port":                 port,
		"password":                    password,
		"idle_session_check_interval": "30s",
		"idle_session_timeout":        "30s",
		"min_idle_session":            minIdle,
		"tls":                         tlsObj,
	}, nil
}

func stringField(obj map[string]any, key string) string {
	v, _ := obj[key].(string)
	return v
}

// firstCommaToken returns the first non-empty entry from a comma-separated host list
// so multi-domain tsubasa look-name values still yield a single valid TLS SNI for AnyTLS fallback.
func firstCommaToken(raw string) string {
	for part := range strings.SplitSeq(raw, ",") {
		if trimmed := strings.TrimSpace(part); trimmed != "" {
			return trimmed
		}
	}
	return ""
}

func numberField(obj map[string]any, key string) (int, bool) {
	switch v := obj[key].(type) {
	case float64:
		return int(v), true
	case int:
		return v, true
	case int64:
		return int(v), true
	default:
		return 0, false
	}
}

func buildDNS(platform Platform, cfg Config, ruleSetTags map[string]struct{}) (map[string]any, string, error) {
	servers := make([]map[string]any, 0, 5)

	bootstrapServer := strings.TrimSpace(cfg.DNS.BootstrapServer)
	if bootstrapServer == "" {
		servers = append(servers, map[string]any{
			"type": C.DNSTypeLocal,
			"tag":  DNSServerBootstrap,
		})
	} else {
		if _, parseErr := netip.ParseAddr(bootstrapServer); parseErr != nil {
			return nil, "", fmt.Errorf("invalid dns bootstrap server %q (must be an IP address): %w", bootstrapServer, parseErr)
		}
		servers = append(servers, map[string]any{
			"type":   C.DNSTypeUDP,
			"tag":    DNSServerBootstrap,
			"server": bootstrapServer,
		})
	}

	directSrv, err := buildDirectDNSServer(cfg.DNS)
	if err != nil {
		return nil, "", err
	}
	servers = append(servers, directSrv)

	localDNSTag := DNSServerBootstrap
	if bootstrapServer != "" {
		if cfg.DNS.DirectProtocol == DirectDNSLocal {
			localDNSTag = DNSServerDirect
		} else {
			// Ensure LAN/mDNS domains still resolve via the OS/local resolver when bootstrap is an explicit IP.
			servers = append(servers, map[string]any{
				"type": C.DNSTypeLocal,
				"tag":  DNSServerLocal,
			})
			localDNSTag = DNSServerLocal
		}
	}

	remoteSrv, err := buildRemoteDNSServer(cfg.DNS)
	if err != nil {
		return nil, "", err
	}
	servers = append(servers, remoteSrv)

	fakeIPEnabled := !cfg.DNS.DisableFakeIP
	if fakeIPEnabled {
		v4 := strings.TrimSpace(cfg.DNS.FakeIPv4Range)
		if v4 == "" {
			v4 = DefaultFakeIPv4
		}
		if _, err := netip.ParsePrefix(v4); err != nil {
			return nil, "", fmt.Errorf("invalid fakeip inet4_range %q: %w", v4, err)
		}
		fakeIPSrv := map[string]any{
			"type":        C.DNSTypeFakeIP,
			"tag":         DNSServerFakeIP,
			"inet4_range": v4,
		}
		if cfg.DNS.EnableIPv6 {
			v6 := strings.TrimSpace(cfg.DNS.FakeIPv6Range)
			if v6 == "" {
				v6 = DefaultFakeIPv6
			}
			if _, err := netip.ParsePrefix(v6); err != nil {
				return nil, "", fmt.Errorf("invalid fakeip inet6_range %q: %w", v6, err)
			}
			fakeIPSrv["inet6_range"] = v6
		}
		servers = append(servers, fakeIPSrv)
	}

	dnsRules := make([]map[string]any, 0, 9+len(cfg.UserRules))
	if localDNSTag != DNSServerDirect {
		dnsRules = append(dnsRules, map[string]any{
			"clash_mode":    string(ModeDirect),
			"domain_suffix": LocalDomainSuffixes(),
			"server":        localDNSTag,
		})
	}
	dnsRules = append(dnsRules, map[string]any{
		"clash_mode": string(ModeDirect),
		"server":     DNSServerDirect,
	})

	// Keep localhost and LAN/mDNS domains local even in Global mode so they never hit remote DNS or FakeIP.
	dnsRules = append(dnsRules, map[string]any{
		"clash_mode":    string(ModeGlobal),
		"domain_suffix": LocalDomainSuffixes(),
		"server":        localDNSTag,
	})

	fakeIPQueryTypes := []string{"A"}
	if cfg.DNS.EnableIPv6 {
		fakeIPQueryTypes = []string{"A", "AAAA"}
	}

	if fakeIPEnabled {
		dnsRules = append(dnsRules,
			map[string]any{
				"clash_mode":  string(ModeGlobal),
				"query_type":  fakeIPQueryTypes,
				"server":      DNSServerFakeIP,
				"rewrite_ttl": DefaultFakeIPTTL,
			},
			// Catch non-A/AAAA records (HTTPS/SVCB/TXT) in Global mode so they never fall through to dns-direct.
			map[string]any{
				"clash_mode": string(ModeGlobal),
				"server":     DNSServerRemote,
			},
		)
	} else {
		dnsRules = append(dnsRules, map[string]any{
			"clash_mode": string(ModeGlobal),
			"server":     DNSServerRemote,
		})
	}

	// Preserve user-defined domain routing intent during DNS resolution before community rule-sets.
	for _, ur := range cfg.UserRules {
		if len(ur.IPCIDR) > 0 {
			continue
		}
		if len(ur.Domain) == 0 && len(ur.DomainSuffix) == 0 && len(ur.DomainKeyword) == 0 && len(ur.DomainRegex) == 0 {
			continue
		}
		buildMatcher := func() map[string]any {
			m := map[string]any{}
			if len(ur.Domain) > 0 {
				m["domain"] = slices.Clone(ur.Domain)
			}
			if len(ur.DomainSuffix) > 0 {
				m["domain_suffix"] = slices.Clone(ur.DomainSuffix)
			}
			if len(ur.DomainKeyword) > 0 {
				m["domain_keyword"] = slices.Clone(ur.DomainKeyword)
			}
			if len(ur.DomainRegex) > 0 {
				m["domain_regex"] = slices.Clone(ur.DomainRegex)
			}
			if len(ur.ProcessName) > 0 {
				m["process_name"] = slices.Clone(ur.ProcessName)
			}
			return m
		}
		switch {
		case ur.Reject:
			dnsRule := buildMatcher()
			dnsRule["action"] = C.RuleActionTypeReject
			dnsRules = append(dnsRules, dnsRule)
		case ur.Outbound == OutboundDirect || ur.Outbound == GroupDirectCN:
			dnsRule := buildMatcher()
			dnsRule["server"] = DNSServerDirect
			dnsRules = append(dnsRules, dnsRule)
		case fakeIPEnabled:
			fakeRule := buildMatcher()
			fakeRule["query_type"] = fakeIPQueryTypes
			fakeRule["server"] = DNSServerFakeIP
			fakeRule["rewrite_ttl"] = DefaultFakeIPTTL
			remoteRule := buildMatcher()
			remoteRule["server"] = DNSServerRemote
			dnsRules = append(dnsRules, fakeRule, remoteRule)
		default:
			dnsRule := buildMatcher()
			dnsRule["server"] = DNSServerRemote
			dnsRules = append(dnsRules, dnsRule)
		}
	}

	// Resolve LAN/mDNS domains via OS/local DNS so they never receive FakeIPs or leak to public resolvers.
	dnsRules = append(dnsRules, map[string]any{
		"domain_suffix": LocalDomainSuffixes(),
		"server":        localDNSTag,
	})

	if _, hasCN := ruleSetTags[ruleset.TagGeositeCN]; hasCN {
		dnsRules = append(dnsRules, map[string]any{
			"rule_set": []string{ruleset.TagGeositeCN},
			"server":   DNSServerDirect,
		})
	}

	if fakeIPEnabled {
		dnsRules = append(dnsRules, map[string]any{
			"query_type":  fakeIPQueryTypes,
			"server":      DNSServerFakeIP,
			"rewrite_ttl": DefaultFakeIPTTL,
		})
	}

	strategy := "ipv4_only"
	if cfg.DNS.EnableIPv6 {
		strategy = "prefer_ipv4"
	}

	dnsDoc := map[string]any{
		"servers":         servers,
		"rules":           dnsRules,
		"final":           DNSServerRemote,
		"strategy":        strategy,
		"reverse_mapping": true,
	}
	switch platform {
	case PlatformIOS:
		dnsDoc["cache_capacity"] = DefaultIOSDNSCacheCapacity
	case PlatformAndroid:
		dnsDoc["cache_capacity"] = DefaultAndroidDNSCacheCapacity
	}
	return dnsDoc, localDNSTag, nil
}

func buildServices(platform Platform) []map[string]any {
	switch platform {
	case PlatformIOS:
		return []map[string]any{
			{
				"type":          C.TypeOOMKiller,
				"tag":           ServiceOOMKiller,
				"memory_limit":  "50MB",
				"safety_margin": "8MB",
			},
		}
	case PlatformAndroid:
		return []map[string]any{
			{
				"type":          C.TypeOOMKiller,
				"tag":           ServiceOOMKiller,
				"memory_limit":  strconv.Itoa(DefaultAndroidOOMMemoryLimitMB) + "MB",
				"safety_margin": strconv.Itoa(DefaultAndroidOOMSafetyMarginMB) + "MB",
			},
		}
	default:
		return nil
	}
}

func buildDirectDNSServer(cfg DNSConfig) (map[string]any, error) {
	proto := cfg.DirectProtocol
	if proto == "" {
		proto = DirectDNSDoH
	}
	server := strings.TrimSpace(cfg.DirectServer)
	switch proto {
	case DirectDNSLocal:
		return map[string]any{
			"type": C.DNSTypeLocal,
			"tag":  DNSServerDirect,
		}, nil
	case DirectDNSUDP:
		if server == "" {
			server = "223.5.5.5"
		}
		srv := map[string]any{
			"type":   C.DNSTypeUDP,
			"tag":    DNSServerDirect,
			"server": server,
		}
		if cfg.DirectPort > 0 {
			srv["server_port"] = cfg.DirectPort
		}
		attachDomainResolverIfNeeded(srv, server)
		return srv, nil
	case DirectDNSDoT:
		if server == "" {
			server = "223.5.5.5"
		}
		srv := map[string]any{
			"type":   C.DNSTypeTLS,
			"tag":    DNSServerDirect,
			"server": server,
		}
		if cfg.DirectPort > 0 {
			srv["server_port"] = cfg.DirectPort
		}
		attachDomainResolverIfNeeded(srv, server)
		return srv, nil
	case DirectDNSDoH:
		if server == "" {
			server = "223.5.5.5"
		}
		path := strings.TrimSpace(cfg.DirectPath)
		if path == "" {
			path = "/dns-query"
		}
		srv := map[string]any{
			"type":   C.DNSTypeHTTPS,
			"tag":    DNSServerDirect,
			"server": server,
			"path":   path,
		}
		if cfg.DirectPort > 0 {
			srv["server_port"] = cfg.DirectPort
		}
		attachDomainResolverIfNeeded(srv, server)
		return srv, nil
	default:
		return nil, fmt.Errorf("unsupported direct dns protocol %q", proto)
	}
}

func buildRemoteDNSServer(cfg DNSConfig) (map[string]any, error) {
	proto := cfg.RemoteProtocol
	if proto == "" {
		proto = DNSProtocolDoH
	}
	server := strings.TrimSpace(cfg.RemoteServer)
	switch proto {
	case DNSProtocolDoH:
		if server == "" {
			server = "1.1.1.1"
		}
		path := strings.TrimSpace(cfg.RemotePath)
		if path == "" {
			path = "/dns-query"
		}
		srv := map[string]any{
			"type":   C.DNSTypeHTTPS,
			"tag":    DNSServerRemote,
			"server": server,
			"path":   path,
			"detour": GroupDefault,
		}
		if cfg.RemotePort > 0 {
			srv["server_port"] = cfg.RemotePort
		}
		attachDomainResolverIfNeeded(srv, server)
		return srv, nil
	case DNSProtocolDoT:
		if server == "" {
			server = "1.1.1.1"
		}
		srv := map[string]any{
			"type":   C.DNSTypeTLS,
			"tag":    DNSServerRemote,
			"server": server,
			"detour": GroupDefault,
		}
		if cfg.RemotePort > 0 {
			srv["server_port"] = cfg.RemotePort
		}
		attachDomainResolverIfNeeded(srv, server)
		return srv, nil
	case DNSProtocolDoQ:
		if server == "" {
			server = "dns.adguard-dns.com"
		}
		srv := map[string]any{
			"type":   C.DNSTypeQUIC,
			"tag":    DNSServerRemote,
			"server": server,
			"detour": GroupDefault,
		}
		if cfg.RemotePort > 0 {
			srv["server_port"] = cfg.RemotePort
		}
		attachDomainResolverIfNeeded(srv, server)
		return srv, nil
	default:
		return nil, fmt.Errorf("unsupported remote dns protocol %q", proto)
	}
}

func attachDomainResolverIfNeeded(srv map[string]any, host string) {
	if _, err := netip.ParseAddr(host); err != nil {
		srv["domain_resolver"] = DNSServerBootstrap
	}
}

func buildRoute(
	platform Platform,
	cfg Config,
	outboundTags map[string]struct{},
	ruleSetTags map[string]struct{},
	localDNSTag string,
) (map[string]any, error) {
	rules := make([]map[string]any, 0, 14+len(cfg.UserRules))

	rules = append(rules,
		map[string]any{
			"action":  C.RuleActionTypeSniff,
			"sniffer": []string{"tls", "http", "quic", "dns"},
		},
		map[string]any{
			"protocol": "dns",
			"action":   C.RuleActionTypeHijackDNS,
		},
		// Resolve local/LAN domain targets (e.g. mixed-in) via localDNSTag so explicit bootstrap IPs never hijack them.
		map[string]any{
			"clash_mode":    string(ModeDirect),
			"domain_suffix": LocalDomainSuffixes(),
			"action":        C.RuleActionTypeResolve,
			"server":        localDNSTag,
		},
		map[string]any{
			"clash_mode": string(ModeDirect),
			"outbound":   OutboundDirect,
		},
		map[string]any{
			"clash_mode":    string(ModeGlobal),
			"ip_is_private": true,
			"outbound":      OutboundDirect,
		},
		map[string]any{
			"clash_mode":    string(ModeGlobal),
			"domain_suffix": LocalDomainSuffixes(),
			"action":        C.RuleActionTypeResolve,
			"server":        localDNSTag,
		},
		map[string]any{
			"clash_mode":    string(ModeGlobal),
			"domain_suffix": LocalDomainSuffixes(),
			"outbound":      OutboundDirect,
		},
		map[string]any{
			"clash_mode": string(ModeGlobal),
			"outbound":   GroupDefault,
		},
	)

	// User custom rules always precede private-IP and community .srs rule-sets.
	for i, ur := range cfg.UserRules {
		if len(ur.ProcessName) > 0 && platform != PlatformDesktop {
			return nil, fmt.Errorf("user_rules[%d]: %w", i, ErrUnsupportedProcessRule)
		}
		hasMatcher := len(ur.Domain) > 0 ||
			len(ur.DomainSuffix) > 0 ||
			len(ur.DomainKeyword) > 0 ||
			len(ur.DomainRegex) > 0 ||
			len(ur.IPCIDR) > 0 ||
			len(ur.ProcessName) > 0
		if !hasMatcher {
			return nil, fmt.Errorf("user_rules[%d]: at least one matcher must be specified", i)
		}
		if !ur.Reject {
			if strings.TrimSpace(ur.Outbound) == "" {
				return nil, fmt.Errorf("user_rules[%d]: outbound is required when reject is false", i)
			}
			if _, ok := outboundTags[ur.Outbound]; !ok {
				return nil, fmt.Errorf("user_rules[%d]: unknown outbound %q", i, ur.Outbound)
			}
		}

		entry := map[string]any{}
		if len(ur.Domain) > 0 {
			entry["domain"] = slices.Clone(ur.Domain)
		}
		if len(ur.DomainSuffix) > 0 {
			entry["domain_suffix"] = slices.Clone(ur.DomainSuffix)
		}
		if len(ur.DomainKeyword) > 0 {
			entry["domain_keyword"] = slices.Clone(ur.DomainKeyword)
		}
		if len(ur.DomainRegex) > 0 {
			entry["domain_regex"] = slices.Clone(ur.DomainRegex)
		}
		if len(ur.IPCIDR) > 0 {
			entry["ip_cidr"] = slices.Clone(ur.IPCIDR)
		}
		if len(ur.ProcessName) > 0 {
			entry["process_name"] = slices.Clone(ur.ProcessName)
		}
		if ur.Reject {
			entry["action"] = C.RuleActionTypeReject
		} else {
			entry["outbound"] = ur.Outbound
		}
		rules = append(rules, entry)
	}

	rules = append(rules,
		map[string]any{
			"ip_is_private": true,
			"outbound":      OutboundDirect,
		},
		map[string]any{
			"domain_suffix": LocalDomainSuffixes(),
			"action":        C.RuleActionTypeResolve,
			"server":        localDNSTag,
		},
		map[string]any{
			"domain_suffix": LocalDomainSuffixes(),
			"outbound":      OutboundDirect,
		},
	)

	if _, hasAI := ruleSetTags[ruleset.TagGeositeAI]; hasAI {
		rules = append(rules, map[string]any{
			"rule_set": []string{ruleset.TagGeositeAI},
			"outbound": GroupAI,
		})
	}

	cnSets := make([]string, 0, 2)
	if _, hasSiteCN := ruleSetTags[ruleset.TagGeositeCN]; hasSiteCN {
		cnSets = append(cnSets, ruleset.TagGeositeCN)
	}
	if _, hasIPCN := ruleSetTags[ruleset.TagGeoIPCN]; hasIPCN {
		cnSets = append(cnSets, ruleset.TagGeoIPCN)
	}
	if len(cnSets) > 0 {
		rules = append(rules, map[string]any{
			"rule_set": cnSets,
			"outbound": GroupDirectCN,
		})
	}

	route := map[string]any{
		"rules":                   rules,
		"final":                   GroupDefault,
		"default_domain_resolver": DNSServerBootstrap,
	}
	switch platform {
	case PlatformDesktop:
		route["find_process"] = true
		route["auto_detect_interface"] = true
	case PlatformAndroid:
		// sing-box DefaultDialer only attaches PlatformInterface.AutoDetectInterfaceControl
		// (Android VpnService.protect) when route.auto_detect_interface is enabled.
		route["auto_detect_interface"] = true
	}
	if len(cfg.RuleSets) > 0 {
		route["rule_set"] = cfg.RuleSets
	}
	return route, nil
}

func buildExperimental(cfg Config, mode OutboundMode) map[string]any {
	exp := make(map[string]any)

	cacheFile := map[string]any{
		"enabled":      true,
		"store_fakeip": !cfg.DNS.DisableFakeIP,
	}
	if strings.TrimSpace(cfg.CacheFilePath) != "" {
		cacheFile["path"] = strings.TrimSpace(cfg.CacheFilePath)
	}
	exp["cache_file"] = cacheFile

	clashAPI := map[string]any{
		"default_mode": string(mode),
	}
	if strings.TrimSpace(cfg.ControlAPI.Listen) != "" {
		clashAPI["external_controller"] = strings.TrimSpace(cfg.ControlAPI.Listen)
	}
	if cfg.ControlAPI.Secret != "" {
		clashAPI["secret"] = cfg.ControlAPI.Secret
	}
	if strings.TrimSpace(cfg.ControlAPI.ExternalUI) != "" {
		clashAPI["external_ui"] = strings.TrimSpace(cfg.ControlAPI.ExternalUI)
	}
	if len(cfg.ControlAPI.AllowedOrigins) > 0 {
		clashAPI["access_control_allow_origin"] = slices.Clone(cfg.ControlAPI.AllowedOrigins)
	}
	exp["clash_api"] = clashAPI

	return exp
}

func collectRuleSetTags(sets []option.RuleSet) map[string]struct{} {
	tags := make(map[string]struct{}, len(sets))
	for _, rs := range sets {
		for _, tag := range rs.Tag {
			if tag != "" {
				tags[tag] = struct{}{}
			}
		}
	}
	return tags
}

var ErrUnsupportedProcessRule = errors.New("process_name rules are only supported on desktop platforms")
