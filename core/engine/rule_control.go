package engine

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/netip"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/miekg/dns"
	box "github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/adapter"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/experimental/clashmode"
	"github.com/sagernet/sing-box/option"
	R "github.com/sagernet/sing-box/route/rule"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"

	"github.com/shiyang1026/TsubasaX/core/internal/controlapi"
	"github.com/shiyang1026/TsubasaX/core/internal/registry"
)

const (
	CloseConnectionsByRuleRoutePath = "/tsubasax/connections/close-by-rule"
	RuleTryRoutePath                = "/tsubasax/rules/try"
	DNSDecisionsRoutePath           = "/tsubasax/dns/decisions"

	maxCloseByRuleBodyBytes    int64 = 64 << 10
	defaultDNSDecisionCapacity       = 256
	lowMemDNSDecisionCapacity        = 64
	maxDNSDecisionAnswers            = 8
	maxOutboundChainDepth            = 16
)

var (
	errInvalidRuleMatcher   = errors.New("invalid rule matcher")
	errTrafficMgrUnavail    = errors.New("traffic manager not available")
	errInvalidRuleTryParams = errors.New("invalid rule try parameters")
)

type ConnectionRuleMatcher struct {
	Kind          string   `json:"kind,omitempty"`
	Pattern       string   `json:"pattern,omitempty"`
	Domain        []string `json:"domain,omitempty"`
	DomainSuffix  []string `json:"domain_suffix,omitempty"`
	DomainKeyword []string `json:"domain_keyword,omitempty"`
	DomainRegex   []string `json:"domain_regex,omitempty"`
	IPCIDR        []string `json:"ip_cidr,omitempty"`
	ProcessName   []string `json:"process_name,omitempty"`
}

type CloseConnectionsResult struct {
	Closed    int      `json:"closed"`
	ClosedIDs []string `json:"closed_ids"`
}

type RuleTryRequest struct {
	Domain  string
	IP      string
	Port    uint16
	Network string
	Process string
}

type RuleTryResult struct {
	Domain           string   `json:"domain"`
	IP               string   `json:"ip"`
	Port             uint16   `json:"port"`
	Network          string   `json:"network"`
	Mode             string   `json:"mode"`
	Matched          bool     `json:"matched"`
	RuleIndex        int      `json:"rule_index"`
	Rule             string   `json:"rule"`
	Action           string   `json:"action"`
	Outbound         string   `json:"outbound"`
	ResolvedOutbound string   `json:"resolved_outbound"`
	Chain            []string `json:"chain"`
	DNSServer        string   `json:"dns_server,omitempty"`
	DNSRule          string   `json:"dns_rule,omitempty"`
	DNSAction        string   `json:"dns_action,omitempty"`
}

type DNSDecisionRecord struct {
	ID               uint64   `json:"id"`
	Timestamp        string   `json:"timestamp"`
	Domain           string   `json:"domain"`
	QueryType        string   `json:"query_type"`
	Server           string   `json:"server"`
	ServerType       string   `json:"server_type"`
	Rcode            string   `json:"rcode"`
	Answers          []string `json:"answers"`
	IsFakeIP         bool     `json:"is_fakeip"`
	LatencyMS        int64    `json:"latency_ms"`
	Error            string   `json:"error,omitempty"`
	MatchedRule      string   `json:"matched_rule"`
	Action           string   `json:"action"`
	Outbound         string   `json:"outbound"`
	ResolvedOutbound string   `json:"resolved_outbound"`
}

type DNSDecisionsSnapshot struct {
	Capacity  int                 `json:"capacity"`
	Count     int                 `json:"count"`
	LowMemory bool                `json:"low_memory"`
	Decisions []DNSDecisionRecord `json:"decisions"`
}

func buildConnectionMatcherRule(ctx context.Context, req ConnectionRuleMatcher) (adapter.HeadlessRule, error) {
	domains := compactTrimmed(req.Domain)
	suffixes := compactTrimmed(req.DomainSuffix)
	keywords := compactTrimmed(req.DomainKeyword)
	regexes := compactTrimmed(req.DomainRegex)
	cidrs := compactTrimmed(req.IPCIDR)
	processes := compactTrimmed(req.ProcessName)

	if kind := strings.ToUpper(strings.TrimSpace(req.Kind)); kind != "" {
		pattern := strings.TrimSpace(req.Pattern)
		if pattern == "" {
			return nil, fmt.Errorf("%w: pattern must not be empty when kind is set", errInvalidRuleMatcher)
		}
		switch kind {
		case "DOMAIN":
			domains = append(domains, pattern)
		case "DOMAIN-SUFFIX":
			suffixes = append(suffixes, pattern)
		case "DOMAIN-KEYWORD":
			keywords = append(keywords, pattern)
		case "DOMAIN-REGEX":
			regexes = append(regexes, pattern)
		case "IP-CIDR":
			cidrs = append(cidrs, pattern)
		case "PROCESS-NAME":
			processes = append(processes, pattern)
		default:
			return nil, fmt.Errorf("%w: unsupported kind %q", errInvalidRuleMatcher, req.Kind)
		}
	}

	if len(domains) == 0 && len(suffixes) == 0 && len(keywords) == 0 &&
		len(regexes) == 0 && len(cidrs) == 0 && len(processes) == 0 {
		return nil, fmt.Errorf("%w: at least one matcher must be specified", errInvalidRuleMatcher)
	}

	hr := option.HeadlessRule{
		Type: C.RuleTypeDefault,
		DefaultOptions: option.DefaultHeadlessRule{
			Domain:        domains,
			DomainSuffix:  suffixes,
			DomainKeyword: keywords,
			DomainRegex:   regexes,
			IPCIDR:        cidrs,
			ProcessName:   processes,
		},
	}
	compiled, err := R.NewHeadlessRule(ctx, hr)
	if err != nil {
		return nil, fmt.Errorf("%w: %w", errInvalidRuleMatcher, err)
	}
	return compiled, nil
}

func compactTrimmed(items []string) []string {
	if len(items) == 0 {
		return nil
	}
	out := make([]string, 0, len(items))
	for _, s := range items {
		if trimmed := strings.TrimSpace(s); trimmed != "" {
			out = append(out, trimmed)
		}
	}
	return out
}

func (i *Instance) CloseConnectionsByRule(ctx context.Context, matcher ConnectionRuleMatcher) (CloseConnectionsResult, error) {
	if err := ctx.Err(); err != nil {
		return CloseConnectionsResult{}, err
	}
	_, _, release, err := i.activeContextAndBox()
	if err != nil {
		return CloseConnectionsResult{}, err
	}
	defer release()

	rule, err := buildConnectionMatcherRule(ctx, matcher)
	if err != nil {
		return CloseConnectionsResult{}, err
	}
	tm := i.trafficMgr
	if tm == nil {
		return CloseConnectionsResult{}, errTrafficMgrUnavail
	}

	closedIDs := make([]string, 0)
	for _, meta := range tm.Connections() {
		if meta == nil || meta.OutboundType == C.TypeDNS {
			continue
		}
		ic := meta.Metadata
		ic.ResetRuleCache()
		if !rule.Match(&ic) {
			continue
		}
		if tracker := tm.Connection(meta.ID); tracker != nil {
			_ = tracker.Close()
			closedIDs = append(closedIDs, meta.ID.String())
		}
	}
	return CloseConnectionsResult{
		Closed:    len(closedIDs),
		ClosedIDs: closedIDs,
	}, nil
}

func (i *Instance) TryRule(ctx context.Context, req RuleTryRequest) (RuleTryResult, error) {
	if ctx != nil {
		if err := ctx.Err(); err != nil {
			return RuleTryResult{}, err
		}
	}
	_, b, release, err := i.activeContextAndBox()
	if err != nil {
		return RuleTryResult{}, err
	}
	defer release()

	mode := ""
	if i.clashMode != nil {
		mode = i.clashMode.Mode()
	}

	res, err := evaluateRouteRules(b, mode, req)
	if err != nil {
		return RuleTryResult{}, err
	}
	if res.Domain != "" {
		//nolint:contextcheck // DNS dry-run rules are bound to instance lifecycle runCtx, not a single TryRule request
		i.evaluateDNSDryRun(&res, req.Process)
	}
	return res, nil
}

func evaluateRouteRules(b *box.Box, mode string, req RuleTryRequest) (RuleTryResult, error) {
	domain := normalizeRuleDomain(req.Domain)
	rawIP := strings.TrimSpace(req.IP)
	var parsedIP netip.Addr
	if rawIP != "" {
		var parseErr error
		parsedIP, parseErr = netip.ParseAddr(rawIP)
		if parseErr != nil {
			return RuleTryResult{}, fmt.Errorf("%w: invalid ip %q: %w", errInvalidRuleTryParams, rawIP, parseErr)
		}
	}
	if domain == "" && !parsedIP.IsValid() {
		return RuleTryResult{}, fmt.Errorf("%w: domain or ip is required", errInvalidRuleTryParams)
	}

	port := req.Port
	if port == 0 {
		port = 443
	}
	network := strings.ToLower(strings.TrimSpace(req.Network))
	if network == "" {
		network = N.NetworkTCP
	}
	if network != N.NetworkTCP && network != N.NetworkUDP {
		return RuleTryResult{}, fmt.Errorf("%w: unsupported network %q (expected tcp or udp)", errInvalidRuleTryParams, req.Network)
	}

	ic := adapter.InboundContext{
		Network: network,
		Domain:  domain,
	}
	if parsedIP.IsValid() {
		ic.Destination = M.SocksaddrFrom(parsedIP, port)
		ic.DestinationAddresses = []netip.Addr{parsedIP}
		if parsedIP.Is4() {
			ic.IPVersion = 4
		} else {
			ic.IPVersion = 6
		}
	} else {
		ic.Destination = M.Socksaddr{Fqdn: domain, Port: port}
	}
	if proc := strings.TrimSpace(req.Process); proc != "" {
		ic.ProcessInfo = &adapter.ConnectionOwner{ProcessPath: proc}
	}

	res := RuleTryResult{
		Domain:    domain,
		IP:        rawIP,
		Port:      port,
		Network:   network,
		Mode:      mode,
		RuleIndex: -1,
		Rule:      "final",
		Action:    C.RuleActionTypeRoute,
		Chain:     []string{},
	}

	router := b.Router()
	for idx, currentRule := range router.Rules() {
		action := currentRule.Action()
		if action == nil {
			continue
		}
		var (
			isFinal  bool
			outbound string
		)
		switch typed := action.(type) {
		case *R.RuleActionRoute:
			isFinal = true
			outbound = typed.Outbound
		case *R.RuleActionReject:
			isFinal = true
		case *R.RuleActionBypass:
			if typed.Outbound != "" {
				isFinal = true
				outbound = typed.Outbound
			}
		}
		if !isFinal {
			continue
		}
		ic.ResetRuleCache()
		if !currentRule.Match(&ic) {
			continue
		}
		res.Matched = true
		res.RuleIndex = idx
		res.Rule = currentRule.String()
		res.Action = action.Type()
		res.Outbound = outbound
		break
	}

	outbounds := b.Outbound()
	if !res.Matched {
		if def := outbounds.Default(); def != nil {
			res.Outbound = def.Tag()
		}
	}

	if res.Outbound != "" {
		chain, resolved := resolveLogicalOutboundChain(outbounds, res.Outbound, network)
		res.Chain = chain
		res.ResolvedOutbound = resolved
	}
	return res, nil
}

func resolveLogicalOutboundChain(mgr adapter.OutboundManager, startTag, network string) ([]string, string) {
	if mgr == nil || startTag == "" {
		return []string{}, ""
	}
	ob, loaded := mgr.Outbound(startTag)
	if !loaded || ob == nil {
		return []string{startTag}, startTag
	}
	chain := make([]string, 0, 4)
	visited := make(map[string]struct{}, 4)
	for depth := 0; depth < maxOutboundChainDepth && ob != nil; depth++ {
		tag := ob.Tag()
		if _, seen := visited[tag]; seen {
			break
		}
		visited[tag] = struct{}{}
		chain = append(chain, tag)
		if controlapi.IsInternalNodeFallbackGroup(ob) {
			// Logical node ends at the internal fallback wrapper tag; do not expose ::tsubasa / ::anytls leaves.
			break
		}
		grp, isGroup := ob.(adapter.OutboundGroup)
		if !isGroup {
			break
		}
		next := grp.Selected(network)
		if next == nil {
			break
		}
		ob = next
	}
	if len(chain) == 0 {
		return []string{}, ""
	}
	return chain, chain[len(chain)-1]
}

func (i *Instance) initDNSDryRunRules() {
	runCtx, b, release, err := i.activeContextAndBox()
	if err != nil {
		return
	}
	defer release()

	i.dnsTryMu.Lock()
	defer i.dnsTryMu.Unlock()
	if i.dnsTryClosed || i.dnsTryReady {
		return
	}
	logger := b.LogFactory().NewLogger("dns-try")
	compiled := make([]adapter.DNSRule, 0, len(i.dnsRuleOpts))
	for _, optRule := range i.dnsRuleOpts {
		dr, newErr := R.NewDNSRule(runCtx, logger, optRule, false, false)
		if newErr != nil {
			continue
		}
		if startErr := dr.Start(); startErr != nil {
			_ = dr.Close()
			continue
		}
		compiled = append(compiled, dr)
	}
	i.dnsTryRules = compiled
	i.dnsTryReady = true
}

func (i *Instance) snapshotDNSDryRunRules() []adapter.DNSRule {
	i.dnsTryMu.Lock()
	ready := i.dnsTryReady
	closed := i.dnsTryClosed
	rules := slices.Clone(i.dnsTryRules)
	i.dnsTryMu.Unlock()
	if !ready && !closed {
		i.initDNSDryRunRules()
		i.dnsTryMu.Lock()
		rules = slices.Clone(i.dnsTryRules)
		i.dnsTryMu.Unlock()
	}
	return rules
}

func (i *Instance) releaseDNSDryRunRules() {
	i.dnsTryMu.Lock()
	rules := i.dnsTryRules
	i.dnsTryRules = nil
	i.dnsTryReady = false
	i.dnsTryMu.Unlock()
	for _, dr := range rules {
		_ = dr.Close()
	}
}

func (i *Instance) closeDNSDryRunRules() {
	i.dnsTryMu.Lock()
	rules := i.dnsTryRules
	i.dnsTryRules = nil
	i.dnsTryReady = false
	i.dnsTryClosed = true
	i.dnsTryMu.Unlock()
	for _, dr := range rules {
		_ = dr.Close()
	}
}

func (i *Instance) evaluateDNSDryRun(res *RuleTryResult, process string) {
	dnsRules := i.snapshotDNSDryRunRules()
	ic := adapter.InboundContext{
		Domain:    res.Domain,
		QueryType: dns.TypeA,
	}
	if proc := strings.TrimSpace(process); proc != "" {
		ic.ProcessInfo = &adapter.ConnectionOwner{ProcessPath: proc}
	}

	for _, dr := range dnsRules {
		ic.ResetRuleCache()
		if !dr.Match(&ic) {
			continue
		}
		switch action := dr.Action().(type) {
		case *R.RuleActionDNSRoute:
			res.DNSServer = action.Server
			res.DNSRule = dr.String()
			res.DNSAction = action.Type()
			return
		case *R.RuleActionReject:
			res.DNSRule = dr.String()
			res.DNSAction = action.Type()
			return
		case *R.RuleActionPredefined:
			res.DNSRule = dr.String()
			res.DNSAction = action.Type()
			return
		}
	}
	res.DNSServer = i.dnsFinalServer
	res.DNSRule = "final"
	res.DNSAction = C.RuleActionTypeRoute
}

func normalizeRuleDomain(raw string) string {
	trimmed := strings.TrimSpace(raw)
	trimmed = strings.TrimSuffix(trimmed, ".")
	return strings.ToLower(trimmed)
}

type dnsDecisionEntry struct {
	rec            DNSDecisionRecord
	firstRealIP    string
	routeEvaluated bool
}

type dnsDecisionRing struct {
	mu       sync.Mutex
	capacity int
	lowMem   bool
	items    []dnsDecisionEntry
	head     int
	count    int
	nextID   uint64

	refMu sync.RWMutex
	box   *box.Box
	mode  *clashmode.Manager
}

func newDNSDecisionRing(lowMem bool) *dnsDecisionRing {
	capSize := defaultDNSDecisionCapacity
	if lowMem {
		capSize = lowMemDNSDecisionCapacity
	}
	return &dnsDecisionRing{
		capacity: capSize,
		lowMem:   lowMem,
		items:    make([]dnsDecisionEntry, capSize),
	}
}

func (r *dnsDecisionRing) attach(b *box.Box, cm *clashmode.Manager) {
	r.refMu.Lock()
	r.box = b
	r.mode = cm
	r.refMu.Unlock()
}

func (r *dnsDecisionRing) detach() {
	r.refMu.Lock()
	r.box = nil
	r.mode = nil
	r.refMu.Unlock()
}

func (r *dnsDecisionRing) Clear() {
	r.mu.Lock()
	clear(r.items)
	r.head = 0
	r.count = 0
	r.mu.Unlock()
}

func (r *dnsDecisionRing) Observe(ev registry.DNSExchangeEvent) {
	if ev.Request == nil || len(ev.Request.Question) == 0 {
		return
	}
	q := ev.Request.Question[0]
	domain := normalizeRuleDomain(q.Name)
	if domain == "" {
		return
	}
	qType := dns.TypeToString[q.Qtype]
	if qType == "" {
		qType = strconv.Itoa(int(q.Qtype))
	}

	isFakeIP := ev.ServerType == C.DNSTypeFakeIP
	answers := make([]string, 0, 2)
	var firstRealIP string
	if ev.Response != nil {
		addrs := adapter.DNSResponseAddresses(ev.Response)
		for _, addr := range addrs {
			if len(answers) >= maxDNSDecisionAnswers {
				break
			}
			s := addr.String()
			answers = append(answers, s)
			if firstRealIP == "" && !isFakeIP {
				firstRealIP = s
			}
		}
	}

	rcode := ""
	if ev.Response != nil {
		rcode = dns.RcodeToString[ev.Response.Rcode]
		if rcode == "" {
			rcode = strconv.Itoa(ev.Response.Rcode)
		}
	} else if ev.Err != nil {
		rcode = "ERROR"
	}

	errText := ""
	if ev.Err != nil {
		errText = ev.Err.Error()
	}

	rec := DNSDecisionRecord{
		Timestamp:  ev.Timestamp.UTC().Format(time.RFC3339),
		Domain:     domain,
		QueryType:  qType,
		Server:     ev.ServerTag,
		ServerType: ev.ServerType,
		Rcode:      rcode,
		Answers:    answers,
		IsFakeIP:   isFakeIP,
		LatencyMS:  ev.Latency.Milliseconds(),
		Error:      errText,
	}

	entry := dnsDecisionEntry{
		rec:         rec,
		firstRealIP: firstRealIP,
	}

	// Defer per-query route evaluation off the DNS hot path in low-memory mode; Snapshot()
	// computes routing metadata lazily only when diagnostics are explicitly inspected.
	if !r.lowMem {
		r.refMu.RLock()
		if r.box != nil {
			mode := ""
			if r.mode != nil {
				mode = r.mode.Mode()
			}
			if evaluated, err := evaluateRouteRules(r.box, mode, RuleTryRequest{
				Domain:  domain,
				IP:      firstRealIP,
				Port:    443,
				Network: N.NetworkTCP,
			}); err == nil {
				entry.rec.MatchedRule = evaluated.Rule
				entry.rec.Action = evaluated.Action
				entry.rec.Outbound = evaluated.Outbound
				entry.rec.ResolvedOutbound = evaluated.ResolvedOutbound
				entry.routeEvaluated = true
			}
		}
		r.refMu.RUnlock()
	}

	r.mu.Lock()
	r.nextID++
	entry.rec.ID = r.nextID
	r.items[r.head] = entry
	r.head = (r.head + 1) % r.capacity
	if r.count < r.capacity {
		r.count++
	}
	r.mu.Unlock()
}

func (r *dnsDecisionRing) Snapshot(limit int, query string) DNSDecisionsSnapshot {
	filter := strings.ToLower(strings.TrimSpace(query))

	r.mu.Lock()
	if limit <= 0 || limit > r.capacity {
		limit = r.capacity
	}
	entries := make([]dnsDecisionEntry, 0, min(r.count, limit))
	for i := 0; i < r.count && len(entries) < limit; i++ {
		idx := (r.head - 1 - i + r.capacity) % r.capacity
		entry := r.items[idx]
		if filter != "" && !strings.Contains(entry.rec.Domain, filter) {
			continue
		}
		entry.rec.Answers = slices.Clone(entry.rec.Answers)
		entries = append(entries, entry)
	}
	r.mu.Unlock()

	r.refMu.RLock()
	b := r.box
	mode := ""
	if r.mode != nil {
		mode = r.mode.Mode()
	}
	out := make([]DNSDecisionRecord, 0, len(entries))
	for _, entry := range entries {
		if !entry.routeEvaluated && b != nil {
			if evaluated, err := evaluateRouteRules(b, mode, RuleTryRequest{
				Domain:  entry.rec.Domain,
				IP:      entry.firstRealIP,
				Port:    443,
				Network: N.NetworkTCP,
			}); err == nil {
				entry.rec.MatchedRule = evaluated.Rule
				entry.rec.Action = evaluated.Action
				entry.rec.Outbound = evaluated.Outbound
				entry.rec.ResolvedOutbound = evaluated.ResolvedOutbound
			}
		}
		out = append(out, entry.rec)
	}
	r.refMu.RUnlock()

	return DNSDecisionsSnapshot{
		Capacity:  r.capacity,
		Count:     len(out),
		LowMemory: r.lowMem,
		Decisions: out,
	}
}

func (i *Instance) DNSDecisions(limit int, query string) (DNSDecisionsSnapshot, error) {
	_, _, release, err := i.activeContextAndBox()
	if err != nil {
		return DNSDecisionsSnapshot{}, err
	}
	defer release()
	if i.dnsDecisions == nil {
		return DNSDecisionsSnapshot{Decisions: []DNSDecisionRecord{}}, nil
	}
	return i.dnsDecisions.Snapshot(limit, query), nil
}

func (i *Instance) ClearDNSDecisions() error {
	_, _, release, err := i.activeContextAndBox()
	if err != nil {
		return err
	}
	defer release()
	if i.dnsDecisions != nil {
		i.dnsDecisions.Clear()
	}
	return nil
}

type instanceRouteRef struct {
	ptr atomic.Pointer[Instance]
}

func (ref *instanceRouteRef) provider() controlapi.RouteProvider {
	return func(adapter.OutboundManager) map[string]http.Handler {
		return map[string]http.Handler{
			CloseConnectionsByRuleRoutePath: http.HandlerFunc(ref.handleCloseByRule),
			RuleTryRoutePath:                http.HandlerFunc(ref.handleRuleTry),
			DNSDecisionsRoutePath:           http.HandlerFunc(ref.handleDNSDecisions),
		}
	}
}

func (ref *instanceRouteRef) handleCloseByRule(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		writeControlJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	inst := ref.ptr.Load()
	if inst == nil {
		writeControlJSONError(w, http.StatusServiceUnavailable, "core instance not ready")
		return
	}
	limited := io.LimitReader(r.Body, maxCloseByRuleBodyBytes+1)
	raw, err := io.ReadAll(limited)
	if err != nil {
		writeControlJSONError(w, http.StatusBadRequest, "read request body: "+err.Error())
		return
	}
	if int64(len(raw)) > maxCloseByRuleBodyBytes {
		writeControlJSONError(w, http.StatusBadRequest, "request body exceeds maximum allowed size")
		return
	}
	var req ConnectionRuleMatcher
	if unmarshalErr := json.Unmarshal(raw, &req); unmarshalErr != nil {
		writeControlJSONError(w, http.StatusBadRequest, "invalid json body: "+unmarshalErr.Error())
		return
	}
	res, err := inst.CloseConnectionsByRule(r.Context(), req)
	if err != nil {
		switch {
		case errors.Is(err, errInvalidRuleMatcher):
			writeControlJSONError(w, http.StatusBadRequest, err.Error())
		case errors.Is(err, errTrafficMgrUnavail):
			writeControlJSONError(w, http.StatusServiceUnavailable, err.Error())
		default:
			writeControlJSONError(w, http.StatusServiceUnavailable, err.Error())
		}
		return
	}
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	_ = json.NewEncoder(w).Encode(res)
}

func (ref *instanceRouteRef) handleRuleTry(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", http.MethodGet)
		writeControlJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	inst := ref.ptr.Load()
	if inst == nil {
		writeControlJSONError(w, http.StatusServiceUnavailable, "core instance not ready")
		return
	}
	q := r.URL.Query()
	var port uint16
	if rawPort := strings.TrimSpace(q.Get("port")); rawPort != "" {
		parsedPort, parseErr := strconv.ParseUint(rawPort, 10, 16)
		if parseErr != nil || parsedPort == 0 {
			writeControlJSONError(w, http.StatusBadRequest, "invalid port parameter (expected 1-65535)")
			return
		}
		port = uint16(parsedPort)
	}
	res, err := inst.TryRule(r.Context(), RuleTryRequest{
		Domain:  q.Get("domain"),
		IP:      q.Get("ip"),
		Port:    port,
		Network: q.Get("network"),
		Process: q.Get("process"),
	})
	if err != nil {
		if errors.Is(err, errInvalidRuleTryParams) {
			writeControlJSONError(w, http.StatusBadRequest, err.Error())
			return
		}
		writeControlJSONError(w, http.StatusServiceUnavailable, err.Error())
		return
	}
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	_ = json.NewEncoder(w).Encode(res)
}

func (ref *instanceRouteRef) handleDNSDecisions(w http.ResponseWriter, r *http.Request) {
	inst := ref.ptr.Load()
	if inst == nil {
		writeControlJSONError(w, http.StatusServiceUnavailable, "core instance not ready")
		return
	}
	switch r.Method {
	case http.MethodGet:
		limit := 0
		if rawLimit := strings.TrimSpace(r.URL.Query().Get("limit")); rawLimit != "" {
			parsed, parseErr := strconv.Atoi(rawLimit)
			if parseErr != nil || parsed < 0 {
				writeControlJSONError(w, http.StatusBadRequest, "invalid limit parameter")
				return
			}
			limit = parsed
		}
		snap, err := inst.DNSDecisions(limit, r.URL.Query().Get("q"))
		if err != nil {
			writeControlJSONError(w, http.StatusServiceUnavailable, err.Error())
			return
		}
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_ = json.NewEncoder(w).Encode(snap)
	case http.MethodDelete:
		if err := inst.ClearDNSDecisions(); err != nil {
			writeControlJSONError(w, http.StatusServiceUnavailable, err.Error())
			return
		}
		w.WriteHeader(http.StatusNoContent)
	default:
		w.Header().Set("Allow", "GET, DELETE")
		writeControlJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
	}
}

func writeControlJSONError(w http.ResponseWriter, status int, msg string) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]string{"message": msg})
}
