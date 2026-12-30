package syncer

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"log/slog"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	"github.com/shiyang1026/TsubasaX/server/internal/control/sshops"
	nodeapp "github.com/shiyang1026/TsubasaX/server/internal/node/app"
	nodeconfig "github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
)

const (
	DefaultNodeTimeout = 45 * time.Second
)

type NodeOperator interface {
	FetchSnapshot(ctx context.Context, node model.Node) (sshops.NodeSnapshot, error)
	SyncPeersAtomic(ctx context.Context, node model.Node, desiredPeers []byte, reload bool) (prevSnapshot []byte, hadPrev bool, err error)
	RestorePeers(ctx context.Context, node model.Node, snapshot []byte, existed bool, reload bool) error
	EnsureNodeInstalled(ctx context.Context, node model.Node) (nodeconfig.NodeConfig, bool, error)
}

type singleSessionOperator interface {
	SyncPeersWithBuilder(
		ctx context.Context,
		node model.Node,
		ensureInstalled bool,
		syncNodeConfig bool,
		reload bool,
		buildFn func(snap sshops.NodeSnapshot) ([]byte, error),
	) (prevSnapshot []byte, hadPrev bool, err error)
}

type usageFetcherOperator interface {
	FetchUserUsage(ctx context.Context, node model.Node) ([]nodeapp.ControlUserUsage, error)
}

type SyncOptions struct {
	Action            string
	ActorTokenID      string
	TargetUser        string
	NodeIDs           []string
	Concurrency       int
	NodeTimeout       time.Duration
	DryRun            bool
	NoReload          bool
	RollbackOnFailure bool
	EnsureInstalled   bool
	SyncNodeConfig    bool
	OnNodeUsage       func(nodeID string, samples []model.NodeUserUsageSample)
}

type Syncer struct {
	Operator NodeOperator
	Logger   *slog.Logger
	Now      func() time.Time
}

func New(op NodeOperator, logger *slog.Logger) *Syncer {
	if op == nil {
		op = sshops.NewOperator(nil)
	}
	if logger == nil {
		logger = slog.Default()
	}
	return &Syncer{
		Operator: op,
		Logger:   logger,
		Now:      func() time.Time { return time.Now().UTC() },
	}
}

func (s *Syncer) now() time.Time {
	if s.Now != nil {
		return s.Now().UTC()
	}
	return time.Now().UTC()
}

// BuildNodePeers renders a deterministic peers.toml for the target node using a
// three-pass IP allocator: explicit user IPs first, then valid existing peer IPs
// (so adding a lexicographically earlier user never steals an existing user's IP),
// then auto-allocation for remaining new users.
func BuildNodePeers(node model.Node, users []model.User, existing []peers.Peer, tunCIDR, tunCIDR6 string) ([]peers.Peer, []byte, string, error) {
	if strings.TrimSpace(tunCIDR) == "" {
		tunCIDR = node.EffectiveTunCIDR()
	}
	if strings.TrimSpace(tunCIDR6) == "" {
		tunCIDR6 = node.TunCIDR6
	}

	matched := make([]model.User, 0, len(users))
	for _, u := range users {
		if u.MatchesNode(node) {
			matched = append(matched, u)
		}
	}
	slices.SortFunc(matched, func(a, b model.User) int {
		return strings.Compare(a.Name, b.Name)
	})
	if len(matched) == 0 {
		return nil, nil, "", fmt.Errorf("%w: node %q", sshops.ErrNoPeersForNode, node.ID)
	}
	if len(matched) > peers.MaxPeers {
		return nil, nil, "", fmt.Errorf("%w: node %q has %d matched users (max %d)", model.ErrPeerLimit, node.ID, len(matched), peers.MaxPeers)
	}
	if node.CarryPassword != "" {
		for _, u := range matched {
			if u.Password == node.CarryPassword {
				return nil, nil, "", fmt.Errorf("%w: node %q carry_password must not match user %q password", model.ErrConflict, node.ID, u.Name)
			}
		}
	}

	existingByName := make(map[string]peers.Peer, len(existing))
	for _, ep := range existing {
		existingByName[ep.Name] = ep
	}

	serverCIDRs := tunCIDR
	if tunCIDR6 != "" {
		serverCIDRs += "," + tunCIDR6
	}

	var claimed []netip.Prefix
	claimIPs := func(ips []string) error {
		for _, raw := range ips {
			pfx, _, err := peers.ParseIPOrPrefix(raw)
			if err != nil {
				return err
			}
			for _, c := range claimed {
				if c.Overlaps(pfx) {
					return fmt.Errorf("ip %s overlaps %s", raw, c)
				}
			}
			claimed = append(claimed, pfx)
		}
		return nil
	}

	assigned := make([][]string, len(matched))

	// Pass 1: Reserve explicit user IPs.
	for i, u := range matched {
		if u.To != "" || u.StreamsOnly {
			continue
		}
		if len(u.IPs) > 0 {
			if err := claimIPs(u.IPs); err != nil {
				return nil, nil, "", fmt.Errorf("node %s user %s explicit ip conflict: %w", node.ID, u.Name, err)
			}
			assigned[i] = slices.Clone(u.IPs)
		}
	}

	// Pass 2: Preserve valid, non-overlapping IPs already assigned on the remote node.
	for i, u := range matched {
		if u.To != "" || u.StreamsOnly || len(assigned[i]) > 0 {
			continue
		}
		if ep, ok := existingByName[u.Name]; ok && ep.To == "" && !ep.StreamsOnly && len(ep.IPs) > 0 && validIPsInSubnets(ep.IPs, tunCIDR, tunCIDR6, claimed) {
			if err := claimIPs(ep.IPs); err == nil {
				assigned[i] = slices.Clone(ep.IPs)
			}
		}
	}

	// Pass 3: Allocate conflict-free IPs for new users (skipping relay and streams-only peers).
	out := make([]peers.Peer, 0, len(matched))
	for i, u := range matched {
		var ips []string
		if u.To == "" && !u.StreamsOnly {
			ips = assigned[i]
			if len(ips) == 0 {
				allocated, err := allocateHostIPs(tunCIDR, tunCIDR6, claimed)
				if err != nil {
					return nil, nil, "", fmt.Errorf("node %s user %s allocate ip: %w", node.ID, u.Name, err)
				}
				if err := claimIPs(allocated); err != nil {
					return nil, nil, "", err
				}
				ips = allocated
			}
		}

		refuse := ""
		if !u.Enabled {
			refuse = strings.TrimSpace(u.RefuseReason)
			if refuse == "" {
				refuse = "disabled"
			}
		}
		out = append(out, peers.Peer{
			Name:        u.Name,
			Password:    u.Password,
			IPs:         ips,
			StreamsOnly: u.StreamsOnly,
			To:          u.To,
			Refuse:      refuse,
		})
	}

	if err := peers.ValidateList(out, serverCIDRs); err != nil {
		return nil, nil, "", fmt.Errorf("validate rendered peers for node %s: %w", node.ID, err)
	}
	raw, err := peers.Render(out)
	if err != nil {
		return nil, nil, "", fmt.Errorf("render peers.toml for node %s: %w", node.ID, err)
	}
	sum := sha256.Sum256(raw)
	return out, raw, hex.EncodeToString(sum[:16]), nil
}

func (s *Syncer) SyncFleet(ctx context.Context, nodes []model.Node, users []model.User, opts SyncOptions) (model.SyncRecord, error) {
	return s.SyncFleetWithCommit(ctx, nodes, users, opts, nil)
}

// SyncFleetWithCommit syncs peers.toml across target nodes and optionally invokes commitFn
// after all target nodes verify healthy. If any node fails OR commitFn returns an error,
// all already-updated nodes are rolled back to their pre-sync snapshots when RollbackOnFailure is true.
func (s *Syncer) SyncFleetWithCommit(
	ctx context.Context,
	nodes []model.Node,
	users []model.User,
	opts SyncOptions,
	commitFn func(rec model.SyncRecord) error,
) (model.SyncRecord, error) {
	started := s.now()
	action := opts.Action
	if action == "" {
		action = "sync"
	}
	rec := model.SyncRecord{
		ID:           newRecordID(),
		Action:       action,
		ActorTokenID: opts.ActorTokenID,
		TargetUser:   opts.TargetUser,
		DryRun:       opts.DryRun,
		StartedAt:    started,
	}

	targets, selErr := selectTargetNodes(nodes, opts.NodeIDs)
	if selErr != nil {
		rec.Status = model.SyncFailed
		rec.FinishedAt = s.now()
		return rec, selErr
	}
	if len(targets) == 0 {
		rec.Status = model.SyncSucceeded
		rec.FinishedAt = s.now()
		if commitFn != nil && !opts.DryRun {
			if cerr := commitFn(rec); cerr != nil {
				rec.Status = model.SyncFailed
				return rec, cerr
			}
		}
		return rec, nil
	}

	concurrency := opts.Concurrency
	if concurrency <= 0 {
		concurrency = model.DefaultConcurrency
	}
	nodeTimeout := opts.NodeTimeout
	if nodeTimeout <= 0 {
		nodeTimeout = DefaultNodeTimeout
	}

	type appliedUndo struct {
		node     model.Node
		snapshot []byte
		hadPrev  bool
	}

	results := make([]model.NodeSyncResult, len(targets))
	undos := make([]*appliedUndo, len(targets))
	sem := make(chan struct{}, concurrency)

	singleSessOp, hasSingleSess := s.Operator.(singleSessionOperator)
	usageOp, hasUsageOp := s.Operator.(usageFetcherOperator)
	emitUsage := func(nodeID string, raw []nodeapp.ControlUserUsage) {
		if opts.OnNodeUsage == nil || len(raw) == 0 {
			return
		}
		samples := make([]model.NodeUserUsageSample, 0, len(raw))
		for _, u := range raw {
			samples = append(samples, model.NodeUserUsageSample{
				Name:            u.Name,
				BytesFromClient: u.BytesFromClient,
				BytesToClient:   u.BytesToClient,
				Since:           u.Since,
			})
		}
		opts.OnNodeUsage(nodeID, samples)
	}

	var wg sync.WaitGroup
	for i, n := range targets {
		wg.Go(func() {
			sem <- struct{}{}
			defer func() { <-sem }()

			nodeStart := time.Now()
			nCtx, cancel := context.WithTimeout(ctx, nodeTimeout)
			defer cancel()

			res := model.NodeSyncResult{
				NodeID:   n.ID,
				NodeName: n.Name,
				DryRun:   opts.DryRun,
			}

			if !n.SSH.Configured() {
				res.Skipped = true
				res.Success = true
				res.DurationMS = time.Since(nodeStart).Milliseconds()
				results[i] = res
				return
			}

			if opts.DryRun {
				peerList, _, hash, berr := BuildNodePeers(n, users, nil, n.EffectiveTunCIDR(), n.TunCIDR6)
				res.DurationMS = time.Since(nodeStart).Milliseconds()
				if berr != nil {
					res.Error = berr.Error()
					results[i] = res
					return
				}
				res.PeerCount = len(peerList)
				res.PeersHash = hash
				res.Success = true
				results[i] = res
				return
			}

			var (
				prev    []byte
				hadPrev bool
				serr    error
			)

			if hasSingleSess {
				prev, hadPrev, serr = singleSessOp.SyncPeersWithBuilder(
					nCtx,
					n,
					opts.EnsureInstalled,
					opts.SyncNodeConfig,
					!opts.NoReload,
					func(snap sshops.NodeSnapshot) ([]byte, error) {
						emitUsage(n.ID, snap.UserUsage)
						tunCIDR := n.EffectiveTunCIDR()
						tunCIDR6 := n.TunCIDR6
						if snap.HasNodeConfig && snap.NodeConfig.TunCIDR != "" {
							tunCIDR = snap.NodeConfig.TunCIDR
							tunCIDR6 = snap.NodeConfig.TunCIDR6
						}
						peerList, rendered, hash, berr := BuildNodePeers(n, users, snap.Peers, tunCIDR, tunCIDR6)
						if berr != nil {
							return nil, berr
						}
						res.PeerCount = len(peerList)
						res.PeersHash = hash
						return rendered, nil
					},
				)
			} else {
				tunCIDR := n.EffectiveTunCIDR()
				tunCIDR6 := n.TunCIDR6
				if opts.EnsureInstalled {
					if installedCfg, _, ierr := s.Operator.EnsureNodeInstalled(nCtx, n); ierr != nil {
						res.Error = ierr.Error()
						res.DurationMS = time.Since(nodeStart).Milliseconds()
						results[i] = res
						return
					} else if installedCfg.TunCIDR != "" {
						tunCIDR = installedCfg.TunCIDR
						tunCIDR6 = installedCfg.TunCIDR6
					}
				}
				snap, ferr := s.Operator.FetchSnapshot(nCtx, n)
				if ferr != nil {
					res.Error = fmt.Errorf("fetch snapshot: %w", ferr).Error()
					res.DurationMS = time.Since(nodeStart).Milliseconds()
					results[i] = res
					return
				}
				if len(snap.UserUsage) > 0 {
					emitUsage(n.ID, snap.UserUsage)
				} else if hasUsageOp && opts.OnNodeUsage != nil {
					if usage, uerr := usageOp.FetchUserUsage(nCtx, n); uerr == nil && len(usage) > 0 {
						emitUsage(n.ID, usage)
					}
				}
				if !opts.EnsureInstalled && opts.SyncNodeConfig && snap.HasNodeConfig && !sshops.NodeConfigMatchesDesired(n, snap.NodeConfig) {
					installedCfg, _, ierr := s.Operator.EnsureNodeInstalled(nCtx, n)
					if ierr != nil {
						res.Error = ierr.Error()
						res.DurationMS = time.Since(nodeStart).Milliseconds()
						results[i] = res
						return
					}
					snap.NodeConfig = installedCfg
				}
				if snap.HasNodeConfig && snap.NodeConfig.TunCIDR != "" {
					tunCIDR = snap.NodeConfig.TunCIDR
					tunCIDR6 = snap.NodeConfig.TunCIDR6
				}
				peerList, rendered, hash, berr := BuildNodePeers(n, users, snap.Peers, tunCIDR, tunCIDR6)
				if berr != nil {
					res.Error = berr.Error()
					res.DurationMS = time.Since(nodeStart).Milliseconds()
					results[i] = res
					return
				}
				res.PeerCount = len(peerList)
				res.PeersHash = hash
				prev, hadPrev, serr = s.Operator.SyncPeersAtomic(nCtx, n, rendered, !opts.NoReload)
			}

			res.DurationMS = time.Since(nodeStart).Milliseconds()
			if serr != nil {
				res.Error = serr.Error()
				results[i] = res
				return
			}

			res.Success = true
			results[i] = res
			undos[i] = &appliedUndo{
				node:     n,
				snapshot: prev,
				hadPrev:  hadPrev,
			}
		})
	}
	wg.Wait()

	rollbackAll := func(reason string) model.SyncStatus {
		s.Logger.Warn("executing fleet compensating rollback on succeeded nodes",
			logging.KeyEvent, "fleet_sync_rollback_start",
			"action", action,
			"reason", reason,
		)
		var rbWG sync.WaitGroup
		rbErrCount := 0
		var rbMu sync.Mutex
		for i, u := range undos {
			if u == nil {
				continue
			}
			rbWG.Go(func() {
				sem <- struct{}{}
				defer func() { <-sem }()

				rbCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), nodeTimeout)
				defer cancel()
				if rerr := s.Operator.RestorePeers(rbCtx, u.node, u.snapshot, u.hadPrev, !opts.NoReload); rerr != nil {
					rbMu.Lock()
					results[i].RollbackErr = rerr.Error()
					results[i].Success = false
					rbErrCount++
					rbMu.Unlock()
					s.Logger.Error("fleet rollback failed on node",
						logging.KeyEvent, "fleet_rollback_node_failed",
						logging.KeyNodeID, u.node.ID,
						logging.KeyErr, rerr,
					)
					return
				}
				rbMu.Lock()
				results[i].RolledBack = true
				results[i].Success = false
				rbMu.Unlock()
			})
		}
		rbWG.Wait()
		if rbErrCount == 0 {
			return model.SyncRolledBack
		}
		return model.SyncFailed
	}

	failedCount := 0
	var failedNodes []string
	for _, r := range results {
		if !r.Success {
			failedCount++
			failedNodes = append(failedNodes, fmt.Sprintf("%s: %s", r.NodeID, r.Error))
		}
	}

	if failedCount > 0 {
		if opts.RollbackOnFailure && !opts.DryRun {
			rec.Status = rollbackAll("node_sync_failed")
		} else {
			rec.Status = model.SyncFailed
		}
		rec.Nodes = results
		rec.FinishedAt = s.now()
		return rec, fmt.Errorf("sync failed on %d node(s): %s", failedCount, strings.Join(failedNodes, "; "))
	}

	rec.Status = model.SyncSucceeded
	rec.Nodes = results
	rec.FinishedAt = s.now()

	if commitFn != nil && !opts.DryRun {
		if cerr := commitFn(rec); cerr != nil {
			if opts.RollbackOnFailure {
				rec.Status = rollbackAll("commit_failed")
			} else {
				rec.Status = model.SyncFailed
			}
			rec.Nodes = results
			rec.FinishedAt = s.now()
			return rec, cerr
		}
	}

	return rec, nil
}

func selectTargetNodes(nodes []model.Node, filterIDs []string) ([]model.Node, error) {
	byID := make(map[string]model.Node, len(nodes))
	for _, n := range nodes {
		byID[n.ID] = n
	}

	filter := make(map[string]struct{}, len(filterIDs))
	for _, id := range filterIDs {
		trimmed := strings.TrimSpace(id)
		if trimmed == "" {
			continue
		}
		if _, exists := byID[trimmed]; !exists {
			return nil, fmt.Errorf("%w: node %q", model.ErrNotFound, trimmed)
		}
		filter[trimmed] = struct{}{}
	}

	out := make([]model.Node, 0, len(nodes))
	for _, n := range nodes {
		if !n.Enabled {
			continue
		}
		if len(filter) > 0 {
			if _, ok := filter[n.ID]; !ok {
				continue
			}
		}
		out = append(out, n)
	}
	slices.SortFunc(out, func(a, b model.Node) int {
		return strings.Compare(a.ID, b.ID)
	})
	return out, nil
}

func validIPsInSubnets(ips []string, tunCIDR, tunCIDR6 string, claimed []netip.Prefix) bool {
	srv4, err := netip.ParsePrefix(strings.TrimSpace(tunCIDR))
	if err != nil {
		return false
	}
	net4 := srv4.Masked()
	srv4Addr := srv4.Addr().Unmap()
	bcast4 := lastIPv4InPrefix(net4)

	var net6 netip.Prefix
	var srv6Addr netip.Addr
	has6 := strings.TrimSpace(tunCIDR6) != ""
	if has6 {
		srv6, err6 := netip.ParsePrefix(strings.TrimSpace(tunCIDR6))
		if err6 != nil {
			return false
		}
		net6 = srv6.Masked()
		srv6Addr = srv6.Addr().Unmap()
	}

	seen4 := false
	for _, raw := range ips {
		pfx, _, err := peers.ParseIPOrPrefix(raw)
		if err != nil {
			return false
		}
		for _, c := range claimed {
			if c.Overlaps(pfx) {
				return false
			}
		}
		addr := pfx.Addr().Unmap()
		if addr.Is4() {
			if !net4.Contains(addr) || addr == srv4Addr || addr == net4.Addr() || addr == bcast4 {
				return false
			}
			seen4 = true
		} else if !has6 || !net6.Contains(addr) || addr == srv6Addr || addr == net6.Addr() {
			return false
		}
	}
	return seen4
}

func allocateHostIPs(tunCIDR, tunCIDR6 string, claimed []netip.Prefix) ([]string, error) {
	v4, err := nextFreeHost(tunCIDR, claimed)
	if err != nil {
		return nil, err
	}
	out := []string{v4.String()}
	if strings.TrimSpace(tunCIDR6) != "" {
		v6, err := nextFreeHost(tunCIDR6, claimed)
		if err != nil {
			return nil, err
		}
		out = append(out, v6.String())
	}
	return out, nil
}

func nextFreeHost(cidr string, claimed []netip.Prefix) (netip.Addr, error) {
	srvPfx, err := netip.ParsePrefix(strings.TrimSpace(cidr))
	if err != nil {
		return netip.Addr{}, err
	}
	netPfx := srvPfx.Masked()
	srvAddr := srvPfx.Addr().Unmap()
	netAddr := netPfx.Addr().Unmap()

	var bcast netip.Addr
	if netAddr.Is4() {
		bcast = lastIPv4InPrefix(netPfx)
	}

	cand := netAddr.Next()
	for attempts := 0; attempts < 65536 && netPfx.Contains(cand); attempts++ {
		if cand != srvAddr && cand != netAddr && (!bcast.IsValid() || cand != bcast) {
			taken := false
			for _, pfx := range claimed {
				if pfx.Contains(cand) {
					taken = true
					break
				}
			}
			if !taken {
				return cand, nil
			}
		}
		next := cand.Next()
		if !next.IsValid() || next == cand {
			break
		}
		cand = next
	}
	return netip.Addr{}, errors.New("no free host address available in TUN subnet")
}

func lastIPv4InPrefix(pfx netip.Prefix) netip.Addr {
	a := pfx.Masked().Addr().As4()
	hostBits := 32 - pfx.Bits()
	if hostBits <= 0 {
		return pfx.Addr()
	}
	var mask uint32 = (1 << uint(hostBits)) - 1
	ip := binary.BigEndian.Uint32(a[:]) | mask
	var out [4]byte
	binary.BigEndian.PutUint32(out[:], ip)
	return netip.AddrFrom4(out)
}

func newRecordID() string {
	buf := make([]byte, 8)
	_, _ = rand.Read(buf)
	return hex.EncodeToString(buf)
}
