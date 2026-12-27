package profile

import (
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"math"
	"net/netip"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"

	C "github.com/sagernet/sing-box/constant"

	tsubasaxgroup "github.com/shiyang1026/TsubasaX/core/internal/group"
	"github.com/shiyang1026/TsubasaX/core/ruleset"
)

const (
	CurrentBackupSchemaVersion = 1

	BackupExportModeRedacted        = "redacted"
	BackupExportModeWithCredentials = "with_credentials"

	redactedPlaceholder = "REDACTED"
)

var sensitiveSubscriptionQueryKeys = map[string]struct{}{
	"token":        {},
	"key":          {},
	"secret":       {},
	"auth":         {},
	"password":     {},
	"pass":         {},
	"sig":          {},
	"signature":    {},
	"access_token": {},
	"api_key":      {},
	"apikey":       {},
	"credential":   {},
	"credentials":  {},
}

type BackupSubscription struct {
	Name    string `json:"name"`
	URL     string `json:"url"`
	Cadence string `json:"cadence,omitempty"`
	Enabled *bool  `json:"enabled,omitempty"`
}

type BackupUserRule struct {
	AppUserRule
	Note string `json:"note,omitempty"`
}

type BackupCoreSettings struct {
	OutboundMode     string              `json:"outbound_mode,omitempty"`
	RulesetCadence   string              `json:"ruleset_cadence,omitempty"`
	URLTestURL       string              `json:"url_test_url,omitempty"`
	LogLevel         string              `json:"log_level,omitempty"`
	MixedPort        uint16              `json:"mixed_port,omitempty"`
	AllowLAN         bool                `json:"allow_lan,omitempty"`
	DNS              AppDNSInput         `json:"dns,omitzero"`
	ProtocolDefaults *AppProtocolOptions `json:"protocol_defaults,omitempty"`
}

type ConfigBackup struct {
	SchemaVersion   int                  `json:"schema_version"`
	ExportedAt      string               `json:"exported_at"`
	SourcePlatform  string               `json:"source_platform,omitempty"`
	AppVersion      string               `json:"app_version,omitempty"`
	Redacted        bool                 `json:"redacted"`
	ManualNodes     []AppNodeInput       `json:"manual_nodes"`
	Subscriptions   []BackupSubscription `json:"subscriptions"`
	UserRules       []BackupUserRule     `json:"user_rules"`
	CustomGroups    []AppCustomGroup     `json:"custom_groups"`
	CustomRuleSets  []AppCustomRuleSet   `json:"custom_rule_sets"`
	SelectedMembers map[string]string    `json:"selected_members,omitempty"`
	Settings        BackupCoreSettings   `json:"settings"`
}

type ExportBackupRequest struct {
	Mode   string       `json:"mode,omitempty"`
	Backup ConfigBackup `json:"backup"`
}

type BackupSummary struct {
	ManualNodeCount         int `json:"manual_node_count"`
	NodesMissingCredentials int `json:"nodes_missing_credentials"`
	SubscriptionCount       int `json:"subscription_count"`
	SubscriptionsRedacted   int `json:"subscriptions_redacted"`
	UserRuleCount           int `json:"user_rule_count"`
	CustomGroupCount        int `json:"custom_group_count"`
	CustomRuleSetCount      int `json:"custom_rule_set_count"`
}

type BackupValidationResult struct {
	Valid                 bool          `json:"valid"`
	SchemaVersion         int           `json:"schema_version"`
	OriginalSchemaVersion int           `json:"original_schema_version"`
	Migrated              bool          `json:"migrated"`
	Redacted              bool          `json:"redacted"`
	Summary               BackupSummary `json:"summary"`
	Warnings              []string      `json:"warnings,omitempty"`
	Backup                ConfigBackup  `json:"backup"`
}

func ExportConfigBackupJSON(reqJSON []byte) ([]byte, error) {
	var req ExportBackupRequest
	if err := json.Unmarshal(reqJSON, &req); err != nil {
		return nil, fmt.Errorf("decode export backup request: %w", err)
	}
	out, err := ExportConfigBackup(req)
	if err != nil {
		return nil, err
	}
	return json.MarshalIndent(out, "", "  ")
}

func ExportConfigBackup(req ExportBackupRequest) (ConfigBackup, error) {
	mode := strings.ToLower(strings.TrimSpace(req.Mode))
	if mode == "" {
		mode = BackupExportModeRedacted
	}
	switch mode {
	case BackupExportModeRedacted, BackupExportModeWithCredentials:
	default:
		return ConfigBackup{}, fmt.Errorf("unsupported backup export mode %q (expected %q or %q)", req.Mode, BackupExportModeRedacted, BackupExportModeWithCredentials)
	}

	b := cloneBackup(req.Backup)
	if b.SchemaVersion == 0 {
		b.SchemaVersion = CurrentBackupSchemaVersion
	}
	if strings.TrimSpace(b.ExportedAt) == "" {
		b.ExportedAt = time.Now().UTC().Format(time.RFC3339)
	}

	if mode == BackupExportModeRedacted {
		b.Redacted = true
		for i := range b.ManualNodes {
			b.ManualNodes[i].Password = ""
			b.ManualNodes[i].PSK = ""
			b.ManualNodes[i].ViaPassword = ""
			b.ManualNodes[i].ViaPSK = ""
		}
		for i := range b.Subscriptions {
			redactedURL, err := redactSubscriptionURL(b.Subscriptions[i].URL)
			if err != nil {
				return ConfigBackup{}, fmt.Errorf("subscriptions[%d]: %w", i, err)
			}
			b.Subscriptions[i].URL = redactedURL
		}
	} else {
		b.Redacted = false
	}

	validated, err := ValidateConfigBackup(b)
	if err != nil {
		return ConfigBackup{}, err
	}
	return validated.Backup, nil
}

func ValidateConfigBackupJSON(rawJSON []byte) ([]byte, error) {
	var b ConfigBackup
	if err := json.Unmarshal(rawJSON, &b); err != nil {
		return nil, fmt.Errorf("decode config backup: %w", err)
	}
	res, err := ValidateConfigBackup(b)
	if err != nil {
		return nil, err
	}
	return json.Marshal(res)
}

func ValidateConfigBackup(raw ConfigBackup) (BackupValidationResult, error) {
	if raw.SchemaVersion <= 0 {
		return BackupValidationResult{}, errors.New("missing or invalid backup schema_version")
	}
	if raw.SchemaVersion > CurrentBackupSchemaVersion {
		return BackupValidationResult{}, fmt.Errorf(
			"unsupported backup schema_version %d (max supported: %d)",
			raw.SchemaVersion,
			CurrentBackupSchemaVersion,
		)
	}

	originalVersion := raw.SchemaVersion
	b := cloneBackup(raw)
	migrated := migrateConfigBackup(&b)

	if p := strings.TrimSpace(b.SourcePlatform); p != "" {
		normPlatform, _, err := normalizeAppPlatform(p)
		if err != nil {
			return BackupValidationResult{}, fmt.Errorf("source_platform: %w", err)
		}
		b.SourcePlatform = normPlatform
	}

	if b.ExportedAt != "" {
		if _, err := time.Parse(time.RFC3339, strings.TrimSpace(b.ExportedAt)); err != nil {
			return BackupValidationResult{}, fmt.Errorf("invalid exported_at %q (expected RFC3339): %w", b.ExportedAt, err)
		}
	}

	if err := validateBackupSettings(&b.Settings); err != nil {
		return BackupValidationResult{}, fmt.Errorf("settings: %w", err)
	}

	var (
		warnings []string
		summary  BackupSummary
	)

	reserved := reservedOutboundTagSet()
	seenNodes := make(map[string]struct{}, len(b.ManualNodes))
	for i := range b.ManualNodes {
		node := &b.ManualNodes[i]
		name := strings.TrimSpace(node.Name)
		if name == "" {
			return BackupValidationResult{}, fmt.Errorf("manual_nodes[%d]: name must not be empty", i)
		}
		if isReservedTag(name, reserved) {
			return BackupValidationResult{}, fmt.Errorf("manual_nodes[%d]: name %q conflicts with reserved outbound tag", i, name)
		}
		if _, dup := seenNodes[name]; dup {
			return BackupValidationResult{}, fmt.Errorf("manual_nodes[%d]: duplicate node name %q", i, name)
		}
		seenNodes[name] = struct{}{}
		node.Name = name

		node.Server = strings.TrimSpace(node.Server)
		if node.Server == "" {
			return BackupValidationResult{}, fmt.Errorf("manual_nodes[%d] (%s): server must not be empty", i, name)
		}

		transport := strings.ToLower(strings.TrimSpace(node.Transport))
		if transport == "" {
			transport = "udp"
		}
		switch transport {
		case "udp", "tcp", "auto", "faketcp", "faketcp-auto":
		default:
			return BackupValidationResult{}, fmt.Errorf("manual_nodes[%d] (%s): unsupported transport %q", i, name, node.Transport)
		}
		node.Transport = transport

		obfsPrefix := strings.ToLower(strings.TrimSpace(node.ObfsPrefix))
		switch obfsPrefix {
		case "", "none", "tls":
		default:
			return BackupValidationResult{}, fmt.Errorf("manual_nodes[%d] (%s): unsupported obfs_prefix %q", i, name, node.ObfsPrefix)
		}
		if !node.Obfs {
			obfsPrefix = ""
		}
		node.ObfsPrefix = obfsPrefix

		hello := strings.ToLower(strings.TrimSpace(node.Hello))
		switch hello {
		case "", "browser":
		default:
			return BackupValidationResult{}, fmt.Errorf("manual_nodes[%d] (%s): unsupported hello %q", i, name, node.Hello)
		}
		if strings.TrimSpace(node.Look) == "" {
			hello = ""
		}
		node.Hello = hello
		if node.IP != "" {
			canonicalIP, ipErr := normalizeAppNodeIP(node.IP)
			if ipErr != nil {
				return BackupValidationResult{}, fmt.Errorf("manual_nodes[%d] (%s): invalid ip: %w", i, name, ipErr)
			}
			node.IP = canonicalIP
		}

		hasVia := strings.TrimSpace(node.ViaPassword) != "" || strings.TrimSpace(node.ViaPSK) != ""
		if also := normalizeAlsoList(node.Also); len(also) > 0 {
			if transport != "udp" && transport != "faketcp-auto" {
				return BackupValidationResult{}, fmt.Errorf("manual_nodes[%d] (%s): also requires transport udp or faketcp-auto, not %q", i, name, transport)
			}
			if hasVia {
				return BackupValidationResult{}, fmt.Errorf("manual_nodes[%d] (%s): also cannot be combined with via", i, name)
			}
			for _, entry := range also {
				if err := validateBackupAlsoEntry(entry); err != nil {
					return BackupValidationResult{}, fmt.Errorf("manual_nodes[%d] (%s): %w", i, name, err)
				}
			}
			node.Also = also
		}
		if node.Protocol != nil {
			if err := validateProtocolOptions(node.Protocol, strings.ToLower(strings.TrimSpace(node.Look)), hasVia, true); err != nil {
				return BackupValidationResult{}, fmt.Errorf("manual_nodes[%d] (%s): protocol: %w", i, name, err)
			}
		}

		missingCred := false
		if transport == "tcp" {
			missingCred = strings.TrimSpace(node.Password) == ""
		} else {
			missingCred = strings.TrimSpace(node.Password) == "" && strings.TrimSpace(node.PSK) == ""
		}
		if missingCred {
			summary.NodesMissingCredentials++
		}
	}
	summary.ManualNodeCount = len(b.ManualNodes)

	seenSubURLs := make(map[string]struct{}, len(b.Subscriptions))
	for i := range b.Subscriptions {
		sub := &b.Subscriptions[i]
		sub.Name = strings.TrimSpace(sub.Name)
		if sub.Name == "" {
			return BackupValidationResult{}, fmt.Errorf("subscriptions[%d]: name must not be empty", i)
		}
		sub.URL = strings.TrimSpace(sub.URL)
		parsedURL, err := validateHTTPURL(sub.URL)
		if err != nil {
			return BackupValidationResult{}, fmt.Errorf("subscriptions[%d] (%s): %w", i, sub.Name, err)
		}
		sub.Cadence = strings.ToLower(strings.TrimSpace(sub.Cadence))
		if sub.Cadence == "" {
			sub.Cadence = "daily"
		}
		switch sub.Cadence {
		case "manual", "every_6_hours", "daily", "weekly":
		default:
			return BackupValidationResult{}, fmt.Errorf("subscriptions[%d] (%s): unsupported cadence %q", i, sub.Name, sub.Cadence)
		}
		if isSubscriptionURLRedacted(parsedURL) {
			summary.SubscriptionsRedacted++
		}
		if _, dup := seenSubURLs[sub.URL]; dup {
			warnings = append(warnings, fmt.Sprintf("duplicate subscription url for %q", sub.Name))
		}
		seenSubURLs[sub.URL] = struct{}{}
	}
	summary.SubscriptionCount = len(b.Subscriptions)

	seenGroups := make(map[string]struct{}, len(b.CustomGroups))
	for i := range b.CustomGroups {
		cg := &b.CustomGroups[i]
		tag := strings.TrimSpace(cg.Tag)
		if tag == "" {
			return BackupValidationResult{}, fmt.Errorf("custom_groups[%d]: tag must not be empty", i)
		}
		if isReservedTag(tag, reserved) {
			return BackupValidationResult{}, fmt.Errorf("custom_groups[%d]: tag %q conflicts with reserved outbound tag", i, tag)
		}
		if _, dup := seenGroups[tag]; dup {
			return BackupValidationResult{}, fmt.Errorf("custom_groups[%d]: duplicate custom group tag %q", i, tag)
		}
		seenGroups[tag] = struct{}{}
		cg.Tag = tag

		cleanedMembers := make([]string, 0, len(cg.Outbounds))
		for _, m := range cg.Outbounds {
			if trimmed := strings.TrimSpace(m); trimmed != "" && trimmed != tag {
				cleanedMembers = append(cleanedMembers, trimmed)
			}
		}
		if len(cleanedMembers) == 0 {
			return BackupValidationResult{}, fmt.Errorf("custom_groups[%d] (%s): outbounds must not be empty", i, tag)
		}
		cg.Outbounds = cleanedMembers

		groupType := strings.ToLower(strings.TrimSpace(cg.Type))
		switch groupType {
		case C.TypeSelector, C.TypeURLTest, tsubasaxgroup.TypeFallback, tsubasaxgroup.TypeLoadBalance:
		default:
			return BackupValidationResult{}, fmt.Errorf("custom_groups[%d] (%s): unsupported type %q", i, tag, cg.Type)
		}
		cg.Type = groupType
		if groupType == tsubasaxgroup.TypeLoadBalance && strings.TrimSpace(cg.Strategy) != "" {
			strategy := strings.ToLower(strings.TrimSpace(cg.Strategy))
			if strategy != tsubasaxgroup.StrategyRoundRobin && strategy != tsubasaxgroup.StrategyConsistentHashing {
				return BackupValidationResult{}, fmt.Errorf("custom_groups[%d] (%s): unsupported strategy %q", i, tag, cg.Strategy)
			}
			cg.Strategy = strategy
		}
		if strings.TrimSpace(cg.Interval) != "" {
			if d, err := time.ParseDuration(strings.TrimSpace(cg.Interval)); err != nil || d <= 0 {
				return BackupValidationResult{}, fmt.Errorf("custom_groups[%d] (%s): invalid interval %q", i, tag, cg.Interval)
			}
		}
		if strings.TrimSpace(cg.IdleTimeout) != "" {
			if d, err := time.ParseDuration(strings.TrimSpace(cg.IdleTimeout)); err != nil || d <= 0 {
				return BackupValidationResult{}, fmt.Errorf("custom_groups[%d] (%s): invalid idle_timeout %q", i, tag, cg.IdleTimeout)
			}
		}
	}
	summary.CustomGroupCount = len(b.CustomGroups)

	for i, ur := range b.UserRules {
		converted, err := convertAppUserRules([]AppUserRule{ur.AppUserRule})
		if err != nil {
			return BackupValidationResult{}, fmt.Errorf("user_rules[%d]: %w", i, err)
		}
		if len(converted) == 0 {
			continue
		}
		rule := converted[0]
		hasMatcher := len(rule.Domain) > 0 ||
			len(rule.DomainSuffix) > 0 ||
			len(rule.DomainKeyword) > 0 ||
			len(rule.DomainRegex) > 0 ||
			len(rule.IPCIDR) > 0 ||
			len(rule.ProcessName) > 0
		if !hasMatcher {
			return BackupValidationResult{}, fmt.Errorf("user_rules[%d]: at least one matcher must be specified", i)
		}
		for _, reExpr := range rule.DomainRegex {
			if _, err := regexp.Compile(reExpr); err != nil {
				return BackupValidationResult{}, fmt.Errorf("user_rules[%d]: invalid domain_regex %q: %w", i, reExpr, err)
			}
		}
		for _, cidr := range rule.IPCIDR {
			if _, err := netip.ParsePrefix(cidr); err != nil {
				if _, ipErr := netip.ParseAddr(cidr); ipErr != nil {
					return BackupValidationResult{}, fmt.Errorf("user_rules[%d]: invalid ip_cidr %q", i, cidr)
				}
			}
		}
		if !rule.Reject && strings.TrimSpace(rule.Outbound) == "" {
			return BackupValidationResult{}, fmt.Errorf("user_rules[%d]: outbound is required when reject is false", i)
		}
	}
	summary.UserRuleCount = len(b.UserRules)

	seenRuleSets := make(map[string]struct{}, len(b.CustomRuleSets))
	for i := range b.CustomRuleSets {
		rs := &b.CustomRuleSets[i]
		tag := strings.TrimSpace(rs.Tag)
		if err := ruleset.ValidateTag(tag); err != nil {
			return BackupValidationResult{}, fmt.Errorf("custom_rule_sets[%d]: %w", i, err)
		}
		if ruleset.IsBuiltinTag(tag) {
			return BackupValidationResult{}, fmt.Errorf("custom_rule_sets[%d]: tag %q conflicts with builtin ruleset", i, tag)
		}
		if _, dup := seenRuleSets[tag]; dup {
			return BackupValidationResult{}, fmt.Errorf("custom_rule_sets[%d]: duplicate ruleset tag %q", i, tag)
		}
		seenRuleSets[tag] = struct{}{}
		rs.Tag = tag

		rs.URL = strings.TrimSpace(rs.URL)
		if _, err := validateHTTPURL(rs.URL); err != nil {
			return BackupValidationResult{}, fmt.Errorf("custom_rule_sets[%d] (%s): %w", i, tag, err)
		}
		normFmt, err := ruleset.NormalizeFormat(rs.Format)
		if err != nil {
			return BackupValidationResult{}, fmt.Errorf("custom_rule_sets[%d] (%s): %w", i, tag, err)
		}
		rs.Format = normFmt
		rs.Outbound = strings.TrimSpace(rs.Outbound)
		if !rs.Reject && rs.Outbound == "" {
			return BackupValidationResult{}, fmt.Errorf("custom_rule_sets[%d] (%s): outbound is required when reject is false", i, tag)
		}
	}
	summary.CustomRuleSetCount = len(b.CustomRuleSets)

	if b.Redacted {
		if summary.NodesMissingCredentials > 0 {
			warnings = append(warnings, fmt.Sprintf("backup is redacted: %d manual node(s) require credentials before connecting", summary.NodesMissingCredentials))
		}
		if summary.SubscriptionsRedacted > 0 {
			warnings = append(warnings, fmt.Sprintf("backup is redacted: %d subscription URL(s) contain redacted tokens", summary.SubscriptionsRedacted))
		}
	} else if summary.NodesMissingCredentials > 0 {
		warnings = append(warnings, fmt.Sprintf("%d manual node(s) have empty credentials", summary.NodesMissingCredentials))
	}

	return BackupValidationResult{
		Valid:                 true,
		SchemaVersion:         b.SchemaVersion,
		OriginalSchemaVersion: originalVersion,
		Migrated:              migrated,
		Redacted:              b.Redacted,
		Summary:               summary,
		Warnings:              warnings,
		Backup:                b,
	}, nil
}

func migrateConfigBackup(b *ConfigBackup) bool {
	if b.SchemaVersion >= CurrentBackupSchemaVersion {
		return false
	}
	// Future sequential migrations from older schema versions belong here.
	b.SchemaVersion = CurrentBackupSchemaVersion
	return true
}

func cloneBackup(src ConfigBackup) ConfigBackup {
	dst := src
	dst.ManualNodes = make([]AppNodeInput, len(src.ManualNodes))
	for i, n := range src.ManualNodes {
		copied := n
		copied.Also = slices.Clone(n.Also)
		if n.Protocol != nil {
			p := *n.Protocol
			copied.Protocol = &p
		}
		dst.ManualNodes[i] = copied
	}
	dst.Subscriptions = slices.Clone(src.Subscriptions)
	if dst.Subscriptions == nil {
		dst.Subscriptions = []BackupSubscription{}
	}
	dst.UserRules = make([]BackupUserRule, len(src.UserRules))
	for i, r := range src.UserRules {
		copied := r
		copied.Domain = slices.Clone(r.Domain)
		copied.DomainSuffix = slices.Clone(r.DomainSuffix)
		copied.DomainKeyword = slices.Clone(r.DomainKeyword)
		copied.DomainRegex = slices.Clone(r.DomainRegex)
		copied.IPCIDR = slices.Clone(r.IPCIDR)
		copied.ProcessName = slices.Clone(r.ProcessName)
		dst.UserRules[i] = copied
	}
	dst.CustomGroups = make([]AppCustomGroup, len(src.CustomGroups))
	for i, cg := range src.CustomGroups {
		copied := cg
		copied.Outbounds = slices.Clone(cg.Outbounds)
		dst.CustomGroups[i] = copied
	}
	dst.CustomRuleSets = slices.Clone(src.CustomRuleSets)
	if dst.CustomRuleSets == nil {
		dst.CustomRuleSets = []AppCustomRuleSet{}
	}
	if len(src.SelectedMembers) > 0 {
		dst.SelectedMembers = make(map[string]string, len(src.SelectedMembers))
		maps.Copy(dst.SelectedMembers, src.SelectedMembers)
	}
	if src.Settings.ProtocolDefaults != nil {
		p := *src.Settings.ProtocolDefaults
		dst.Settings.ProtocolDefaults = &p
	}
	return dst
}

func validateBackupSettings(s *BackupCoreSettings) error {
	if s.OutboundMode != "" {
		if _, err := normalizeAppOutboundMode(s.OutboundMode); err != nil {
			return err
		}
		s.OutboundMode = strings.ToLower(strings.TrimSpace(s.OutboundMode))
	}
	if s.RulesetCadence != "" {
		c, err := ruleset.ParseCadence(s.RulesetCadence)
		if err != nil {
			return err
		}
		s.RulesetCadence = string(c)
	}
	if lvl := strings.ToLower(strings.TrimSpace(s.LogLevel)); lvl != "" {
		switch lvl {
		case "trace", "debug", "info", "warn", "error", "fatal", "panic":
			s.LogLevel = lvl
		default:
			return fmt.Errorf("unsupported log_level %q", s.LogLevel)
		}
	}
	if u := strings.TrimSpace(s.URLTestURL); u != "" {
		if _, err := validateHTTPURL(u); err != nil {
			return fmt.Errorf("url_test_url: %w", err)
		}
		s.URLTestURL = u
	}
	dnsCfg := convertAppDNS(s.DNS)
	if _, err := buildDirectDNSServer(dnsCfg); err != nil {
		return fmt.Errorf("dns: %w", err)
	}
	if _, err := buildRemoteDNSServer(dnsCfg); err != nil {
		return fmt.Errorf("dns: %w", err)
	}
	if bs := strings.TrimSpace(s.DNS.BootstrapServer); bs != "" {
		if _, err := netip.ParseAddr(bs); err != nil {
			return fmt.Errorf("dns bootstrap_server %q must be an IP address", bs)
		}
	}
	if v4 := strings.TrimSpace(s.DNS.FakeIPv4Range); v4 != "" {
		if _, err := netip.ParsePrefix(v4); err != nil {
			return fmt.Errorf("dns fakeip_v4_range %q: %w", v4, err)
		}
	}
	if v6 := strings.TrimSpace(s.DNS.FakeIPv6Range); v6 != "" {
		if _, err := netip.ParsePrefix(v6); err != nil {
			return fmt.Errorf("dns fakeip_v6_range %q: %w", v6, err)
		}
	}
	if s.ProtocolDefaults != nil {
		if err := validateProtocolOptions(s.ProtocolDefaults, "", false, false); err != nil {
			return fmt.Errorf("protocol_defaults: %w", err)
		}
	}
	return nil
}

func validateProtocolOptions(opts *AppProtocolOptions, nodeLook string, hasVia, forNode bool) error {
	if opts == nil {
		return nil
	}
	if opts.Paths != nil && *opts.Paths < 0 {
		return errors.New("paths must be non-negative")
	}
	if hop := strings.TrimSpace(opts.Hop); hop != "" {
		if d, err := time.ParseDuration(hop); err != nil || d < 0 {
			return fmt.Errorf("invalid hop duration %q", opts.Hop)
		}
	}
	if opts.FECMinRedundancy != nil && *opts.FECMinRedundancy < 0 {
		return errors.New("fec_min_redundancy must be non-negative")
	}
	if opts.FECResidualTarget != nil {
		target := *opts.FECResidualTarget
		if math.IsNaN(target) || math.IsInf(target, 0) || target < 0 || target >= 1 {
			return errors.New("fec_residual_target must be in [0, 1)")
		}
	}
	if err := validateBackupMaxRate(opts.MaxRate); err != nil {
		return err
	}
	if opts.MTU != nil && *opts.MTU < 0 {
		return errors.New("mtu must be non-negative")
	}
	if fb := strings.TrimSpace(opts.FallbackTimeout); fb != "" {
		if d, err := time.ParseDuration(fb); err != nil || d < 0 {
			return fmt.Errorf("invalid fallback_timeout duration %q", opts.FallbackTimeout)
		}
	}
	if at := strings.TrimSpace(opts.Autotune); at != "" {
		if d, err := time.ParseDuration(at); err != nil || d < 0 {
			return fmt.Errorf("invalid autotune duration %q", opts.Autotune)
		}
	}
	if forNode && opts.Rests != nil && *opts.Rests {
		if nodeLook != "quic" {
			return errors.New("rests requires look=quic")
		}
		if hasVia {
			return errors.New("rests cannot be combined with via")
		}
	}
	return nil
}

const maxBackupRateBitsPerSec = float64(math.MaxInt64 / 2)

func backupRateUnitMultiplier(unit byte) (float64, bool) {
	switch strings.ToLower(string(unit)) {
	case "k":
		return 1e3, true
	case "m":
		return 1e6, true
	case "g":
		return 1e9, true
	default:
		return 0, false
	}
}

func validateBackupMaxRate(raw string) error {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || trimmed == "0" || trimmed == "none" {
		return nil
	}
	if len(trimmed) < 2 {
		return fmt.Errorf("invalid max_rate %q: expected 0, none, or a positive number with k/M/G suffix (e.g. 100M)", raw)
	}
	scale, ok := backupRateUnitMultiplier(trimmed[len(trimmed)-1])
	if !ok {
		return fmt.Errorf("invalid max_rate %q: unsupported unit suffix; expected k, M, or G (e.g. 100M)", raw)
	}
	magnitude, err := strconv.ParseFloat(trimmed[:len(trimmed)-1], 64)
	if err != nil || math.IsNaN(magnitude) || math.IsInf(magnitude, 0) || magnitude <= 0 {
		return fmt.Errorf("invalid max_rate %q: expected a positive number before unit suffix", raw)
	}
	if magnitude > maxBackupRateBitsPerSec/scale {
		return fmt.Errorf("invalid max_rate %q: exceeds supported upper bound", raw)
	}
	return nil
}

func validateBackupAlsoEntry(raw string) error {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return errors.New("also entry must not be empty")
	}
	if ap, err := netip.ParseAddrPort(trimmed); err == nil {
		if ap.Addr().Zone() != "" {
			return fmt.Errorf("invalid also entry %q: IPv6 zone is not allowed", raw)
		}
		if ap.Port() == 0 {
			return fmt.Errorf("invalid also entry %q: port must be 1-65535", raw)
		}
		return nil
	}
	if addr, err := netip.ParseAddr(strings.Trim(trimmed, "[]")); err == nil {
		if addr.Zone() != "" {
			return fmt.Errorf("invalid also entry %q: IPv6 zone is not allowed", raw)
		}
		return nil
	}
	return fmt.Errorf("invalid also entry %q: expected IP or IP:port", raw)
}

func validateHTTPURL(raw string) (*url.URL, error) {
	if raw == "" {
		return nil, errors.New("url must not be empty")
	}
	u, err := url.Parse(raw)
	if err != nil {
		return nil, errors.New("invalid url syntax")
	}
	if !strings.Contains(raw, "://") {
		return nil, errors.New("unsupported url scheme")
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "https" && scheme != "http" {
		return nil, fmt.Errorf("unsupported url scheme %q", u.Scheme)
	}
	if u.Host == "" {
		return nil, errors.New("url missing host")
	}
	return u, nil
}

func redactSubscriptionURL(raw string) (string, error) {
	u, err := validateHTTPURL(strings.TrimSpace(raw))
	if err != nil {
		return "", err
	}
	u.User = nil

	if u.RawQuery != "" {
		q := u.Query()
		for k := range q {
			if _, sensitive := sensitiveSubscriptionQueryKeys[strings.ToLower(k)]; sensitive {
				q.Set(k, redactedPlaceholder)
			}
		}
		u.RawQuery = q.Encode()
	}

	if u.Path != "" {
		segments := strings.Split(u.Path, "/")
		for i := 0; i+1 < len(segments); i++ {
			seg := strings.ToLower(segments[i])
			if (seg == "sub" || seg == "subscribe" || seg == "subscription") && segments[i+1] != "" {
				segments[i+1] = redactedPlaceholder
			}
		}
		u.Path = strings.Join(segments, "/")
		u.RawPath = ""
	}
	return u.String(), nil
}

func isSubscriptionURLRedacted(u *url.URL) bool {
	if u == nil {
		return false
	}
	for _, vals := range u.Query() {
		if slices.Contains(vals, redactedPlaceholder) {
			return true
		}
	}
	for seg := range strings.SplitSeq(u.Path, "/") {
		if seg == redactedPlaceholder {
			return true
		}
	}
	return false
}
