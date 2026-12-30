package service

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
	"github.com/shiyang1026/TsubasaX/server/internal/control/auth"
	"github.com/shiyang1026/TsubasaX/server/internal/control/health"
	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	"github.com/shiyang1026/TsubasaX/server/internal/control/store"
	"github.com/shiyang1026/TsubasaX/server/internal/control/sub"
	"github.com/shiyang1026/TsubasaX/server/internal/control/syncer"
	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
)

type Options struct {
	Store                       store.Store
	Syncer                      *syncer.Syncer
	Health                      *health.Aggregator
	Sessions                    *auth.SessionManager
	BootstrapToken              string
	DisableSubscriptionUserInfo bool
	Logger                      *slog.Logger
	Now                         func() time.Time
}

type subCacheKey struct {
	tokenID string
	base64  bool
}

const maxSubCacheEntries = 1024

type Service struct {
	store              store.Store
	viewStore          store.ViewStore
	syncer             *syncer.Syncer
	health             *health.Aggregator
	sessions           *auth.SessionManager
	bootstrapHash      string
	disableSubUserInfo bool
	logger             *slog.Logger
	now                func() time.Time

	syncMu sync.Mutex
	ready  atomic.Bool

	subCacheMu  sync.RWMutex
	subCacheRev uint64
	subCache    map[subCacheKey]sub.RenderedSubscription
}

func New(opts Options) (*Service, error) {
	if opts.Store == nil {
		return nil, fmt.Errorf("%w: store must not be nil", model.ErrInvalidInput)
	}
	logger := opts.Logger
	if logger == nil {
		logger = slog.Default()
	}
	nowFn := opts.Now
	if nowFn == nil {
		nowFn = func() time.Time { return time.Now().UTC() }
	}
	syn := opts.Syncer
	if syn == nil {
		syn = syncer.New(nil, logger)
	}
	agg := opts.Health
	if agg == nil {
		agg = health.NewAggregator(opts.Store.Snapshot, nil, health.DefaultProbeInterval, logger)
	}
	sess := opts.Sessions
	if sess == nil {
		sess = auth.NewSessionManager(auth.DefaultSessionTTL, nowFn)
	}

	svc := &Service{
		store:              opts.Store,
		syncer:             syn,
		health:             agg,
		sessions:           sess,
		disableSubUserInfo: opts.DisableSubscriptionUserInfo,
		logger:             logger,
		now:                nowFn,
	}
	if vs, ok := opts.Store.(store.ViewStore); ok {
		svc.viewStore = vs
	}
	if bt := strings.TrimSpace(opts.BootstrapToken); bt != "" {
		svc.bootstrapHash = auth.HashSecret(bt)
	}
	svc.ready.Store(true)
	return svc, nil
}

func (s *Service) SetReady(ready bool) {
	s.ready.Store(ready)
}

func (s *Service) Ready() error {
	if !s.ready.Load() {
		return errors.New("service is shutting down")
	}
	return s.store.Ping()
}

func (s *Service) Sessions() *auth.SessionManager {
	return s.sessions
}

func (s *Service) HealthAggregator() *health.Aggregator {
	return s.health
}

func (s *Service) view() *store.SnapshotView {
	if s.viewStore != nil {
		return s.viewStore.View()
	}
	return store.NewSnapshotView(s.store.Snapshot())
}

func (s *Service) AuthenticateAPI(rawToken string) (auth.Principal, error) {
	raw := strings.TrimSpace(rawToken)
	if raw == "" {
		return auth.Principal{}, model.ErrUnauthorized
	}

	if s.bootstrapHash != "" && auth.ConstantTimeHashEqual(raw, s.bootstrapHash) {
		return auth.Principal{
			TokenID:   "bootstrap",
			TokenName: "bootstrap-admin",
			Role:      model.RoleAdmin,
			Bootstrap: true,
		}, nil
	}

	parsed, ok := auth.ParseToken(raw)
	if !ok {
		return auth.Principal{}, model.ErrUnauthorized
	}
	if parsed.Kind != auth.TokenKindAPIAdmin && parsed.Kind != auth.TokenKindAPIReadOnly {
		return auth.Principal{}, model.ErrUnauthorized
	}

	v := s.view()
	t, exists := v.APITokensByID[parsed.ID]
	if !exists || t.Revoked {
		return auth.Principal{}, model.ErrUnauthorized
	}
	now := s.now().UTC()
	if !t.ExpiresAt.IsZero() && !now.Before(t.ExpiresAt) {
		return auth.Principal{}, model.ErrUnauthorized
	}
	if parsed.Kind == auth.TokenKindAPIAdmin && t.Role != model.RoleAdmin {
		return auth.Principal{}, model.ErrUnauthorized
	}
	if parsed.Kind == auth.TokenKindAPIReadOnly && t.Role != model.RoleReadOnly {
		return auth.Principal{}, model.ErrUnauthorized
	}
	if !auth.ConstantTimeHashEqual(parsed.Secret, t.SecretHash) {
		return auth.Principal{}, model.ErrUnauthorized
	}
	return auth.Principal{
		TokenID:   t.ID,
		TokenName: t.Name,
		Role:      t.Role,
		ExpiresAt: t.ExpiresAt,
	}, nil
}

// AuthenticateSession validates a Web UI session cookie and re-checks the backing
// API token against the latest on-disk state so CLI revocations and expirations take effect immediately.
func (s *Service) AuthenticateSession(rawSessionID string) (auth.Principal, error) {
	principal, ok := s.sessions.Lookup(rawSessionID)
	if !ok {
		return auth.Principal{}, model.ErrUnauthorized
	}
	if principal.Bootstrap {
		return principal, nil
	}
	v := s.view()
	t, exists := v.APITokensByID[principal.TokenID]
	if !exists {
		s.sessions.RevokeByTokenID(principal.TokenID)
		return auth.Principal{}, model.ErrUnauthorized
	}
	now := s.now().UTC()
	if t.Revoked || (!t.ExpiresAt.IsZero() && !now.Before(t.ExpiresAt)) {
		s.sessions.RevokeByTokenID(t.ID)
		return auth.Principal{}, model.ErrUnauthorized
	}
	principal.Role = t.Role
	principal.ExpiresAt = t.ExpiresAt
	return principal, nil
}

func (s *Service) ListNodes() []model.NodeView {
	st := s.view().State
	out := make([]model.NodeView, 0, len(st.Nodes))
	for _, n := range st.Nodes {
		out = append(out, n.View())
	}
	slices.SortFunc(out, func(a, b model.NodeView) int {
		return strings.Compare(a.ID, b.ID)
	})
	return out
}

func (s *Service) GetNode(id string) (model.NodeView, error) {
	n, ok := s.view().NodesByID[id]
	if !ok {
		return model.NodeView{}, fmt.Errorf("%w: node %q", model.ErrNotFound, id)
	}
	return n.View(), nil
}

func (s *Service) CreateNode(n model.Node) (model.NodeView, error) {
	now := s.now().UTC()
	n.CreatedAt = now
	n.UpdatedAt = now
	if err := n.NormalizeAndValidate(); err != nil {
		return model.NodeView{}, err
	}

	err := s.store.Mutate(func(st *model.State) error {
		for _, existing := range st.Nodes {
			if existing.ID == n.ID {
				return fmt.Errorf("%w: node %q", model.ErrAlreadyExists, n.ID)
			}
		}
		st.Nodes = append(st.Nodes, n)
		return nil
	})
	if err != nil {
		return model.NodeView{}, err
	}
	s.logger.Info("created node", logging.KeyEvent, "node_created", logging.KeyNodeID, n.ID)
	return n.View(), nil
}

func (s *Service) UpdateNode(id string, updated model.Node) (model.NodeView, error) {
	updated.ID = id
	now := s.now().UTC()
	var saved model.Node

	err := s.store.Mutate(func(st *model.State) error {
		idx := slices.IndexFunc(st.Nodes, func(n model.Node) bool { return n.ID == id })
		if idx < 0 {
			return fmt.Errorf("%w: node %q", model.ErrNotFound, id)
		}
		prev := st.Nodes[idx]
		updated.CreatedAt = prev.CreatedAt
		updated.UpdatedAt = now
		updated.LastSyncedAt = prev.LastSyncedAt
		updated.LastSyncHash = prev.LastSyncHash
		updated.LastSyncError = prev.LastSyncError
		if updated.Via == "" {
			updated.Via = prev.Via
		}
		if updated.CarryListen != "" && updated.CarryPassword == "" {
			updated.CarryPassword = prev.CarryPassword
		}
		if !updated.SSH.Configured() && prev.SSH.Configured() {
			updated.SSH = prev.SSH
		} else if updated.SSH.Configured() && updated.SSH.Host == prev.SSH.Host {
			if updated.SSH.KeyPath == "" {
				updated.SSH.KeyPath = prev.SSH.KeyPath
			}
			if updated.SSH.PassphraseEnv == "" {
				updated.SSH.PassphraseEnv = prev.SSH.PassphraseEnv
			}
			if updated.SSH.KnownHostsPath == "" {
				updated.SSH.KnownHostsPath = prev.SSH.KnownHostsPath
			}
			if updated.SSH.HostKeySHA256 == "" {
				updated.SSH.HostKeySHA256 = prev.SSH.HostKeySHA256
			}
		}
		if err := updated.NormalizeAndValidate(); err != nil {
			return err
		}
		st.Nodes[idx] = updated
		saved = updated
		return nil
	})
	if err != nil {
		return model.NodeView{}, err
	}
	s.logger.Info("updated node", logging.KeyEvent, "node_updated", logging.KeyNodeID, id)
	return saved.View(), nil
}

func (s *Service) DeleteNode(id string) error {
	err := s.store.Mutate(func(st *model.State) error {
		idx := slices.IndexFunc(st.Nodes, func(n model.Node) bool { return n.ID == id })
		if idx < 0 {
			return fmt.Errorf("%w: node %q", model.ErrNotFound, id)
		}
		st.Nodes = slices.Delete(st.Nodes, idx, idx+1)
		delete(st.TrafficCursors, id)
		return nil
	})
	if err != nil {
		return err
	}
	s.logger.Info("deleted node", logging.KeyEvent, "node_deleted", logging.KeyNodeID, id)
	return nil
}

func (s *Service) ProbeNode(ctx context.Context, id string) (model.NodeHealth, error) {
	n, ok := s.view().NodesByID[id]
	if !ok {
		return model.NodeHealth{}, fmt.Errorf("%w: node %q", model.ErrNotFound, id)
	}
	return s.health.ProbeNodeNow(ctx, n.Clone()), nil
}

func (s *Service) ListUsers() []model.UserView {
	st := s.view().State
	out := make([]model.UserView, 0, len(st.Users))
	for _, u := range st.Users {
		out = append(out, u.View())
	}
	slices.SortFunc(out, func(a, b model.UserView) int {
		return strings.Compare(a.Name, b.Name)
	})
	return out
}

func (s *Service) GetUser(name string) (model.UserView, error) {
	u, ok := s.view().UsersByName[name]
	if !ok {
		return model.UserView{}, fmt.Errorf("%w: user %q", model.ErrNotFound, name)
	}
	return u.View(), nil
}

type CreateUserRequest struct {
	Name              string    `json:"name"`
	Password          string    `json:"password,omitempty"`
	IPs               []string  `json:"ips,omitempty"`
	StreamsOnly       bool      `json:"streams_only,omitempty"`
	To                string    `json:"to,omitempty"`
	Enabled           *bool     `json:"enabled,omitempty"`
	RefuseReason      string    `json:"refuse_reason,omitempty"`
	NodeTags          []string  `json:"node_tags,omitempty"`
	TrafficQuotaBytes uint64    `json:"traffic_quota_bytes,omitempty"`
	ExpiresAt         time.Time `json:"expires_at,omitzero"`
}

func (s *Service) CreateUser(req CreateUserRequest) (model.UserView, error) {
	pw := req.Password
	if pw == "" {
		var err error
		pw, err = peers.GeneratePassword()
		if err != nil {
			return model.UserView{}, err
		}
	}
	enabled := true
	if req.Enabled != nil {
		enabled = *req.Enabled
	}
	now := s.now().UTC()
	var expiresAt time.Time
	if !req.ExpiresAt.IsZero() {
		expiresAt = req.ExpiresAt.UTC()
	}
	u := model.User{
		Name:              req.Name,
		Password:          pw,
		IPs:               req.IPs,
		StreamsOnly:       req.StreamsOnly,
		To:                req.To,
		Enabled:           enabled,
		RefuseReason:      req.RefuseReason,
		NodeTags:          req.NodeTags,
		TrafficQuotaBytes: req.TrafficQuotaBytes,
		ExpiresAt:         expiresAt,
		CreatedAt:         now,
		UpdatedAt:         now,
	}
	if err := u.NormalizeAndValidate(); err != nil {
		return model.UserView{}, err
	}

	err := s.store.Mutate(func(st *model.State) error {
		for _, existing := range st.Users {
			if existing.Name == u.Name {
				return fmt.Errorf("%w: user %q", model.ErrAlreadyExists, u.Name)
			}
		}
		st.Users = append(st.Users, u)
		return nil
	})
	if err != nil {
		return model.UserView{}, err
	}
	s.logger.Info("created user", logging.KeyEvent, "user_created", "user", u.Name)
	return u.View(), nil
}

type UpdateUserRequest struct {
	IPs               []string   `json:"ips,omitempty"`
	StreamsOnly       *bool      `json:"streams_only,omitempty"`
	To                *string    `json:"to,omitempty"`
	Enabled           *bool      `json:"enabled,omitempty"`
	RefuseReason      *string    `json:"refuse_reason,omitempty"`
	NodeTags          []string   `json:"node_tags,omitempty"`
	TrafficQuotaBytes *uint64    `json:"traffic_quota_bytes,omitempty"`
	ExpiresAt         *time.Time `json:"expires_at,omitempty"`
	ClearExpiresAt    bool       `json:"-"`
	ResetTraffic      bool       `json:"reset_traffic,omitempty"`
	HasIPs            bool       `json:"-"`
	HasNodeTags       bool       `json:"-"`
}

func (s *Service) UpdateUser(name string, req UpdateUserRequest) (model.UserView, error) {
	now := s.now().UTC()
	var saved model.User
	err := s.store.Mutate(func(st *model.State) error {
		idx := slices.IndexFunc(st.Users, func(u model.User) bool { return u.Name == name })
		if idx < 0 {
			return fmt.Errorf("%w: user %q", model.ErrNotFound, name)
		}
		u := st.Users[idx]
		if req.Enabled != nil {
			u.Enabled = *req.Enabled
			if u.Enabled && req.RefuseReason == nil {
				u.RefuseReason = ""
			}
		}
		if req.RefuseReason != nil {
			u.RefuseReason = *req.RefuseReason
		}
		if req.HasIPs {
			u.IPs = req.IPs
		}
		if req.StreamsOnly != nil {
			u.StreamsOnly = *req.StreamsOnly
		}
		if req.To != nil {
			u.To = *req.To
		}
		if req.HasNodeTags {
			u.NodeTags = req.NodeTags
		}
		if req.TrafficQuotaBytes != nil {
			u.TrafficQuotaBytes = *req.TrafficQuotaBytes
		}
		if req.ClearExpiresAt {
			u.ExpiresAt = time.Time{}
		} else if req.ExpiresAt != nil {
			if req.ExpiresAt.IsZero() {
				u.ExpiresAt = time.Time{}
			} else {
				u.ExpiresAt = req.ExpiresAt.UTC()
			}
		}
		if req.ResetTraffic {
			u.TrafficUpload = 0
			u.TrafficDownload = 0
		}
		u.UpdatedAt = now
		if err := u.NormalizeAndValidate(); err != nil {
			return err
		}
		st.Users[idx] = u
		saved = u
		return nil
	})
	if err != nil {
		return model.UserView{}, err
	}
	s.logger.Info("updated user", logging.KeyEvent, "user_updated", "user", name, "enabled", saved.Enabled)
	return saved.View(), nil
}

func (s *Service) DeleteUser(name string) error {
	err := s.store.Mutate(func(st *model.State) error {
		idx := slices.IndexFunc(st.Users, func(u model.User) bool { return u.Name == name })
		if idx < 0 {
			return fmt.Errorf("%w: user %q", model.ErrNotFound, name)
		}
		st.Users = slices.Delete(st.Users, idx, idx+1)
		// Cascade delete subscription tokens tied to the removed user so state stays consistent.
		st.SubTokens = slices.DeleteFunc(st.SubTokens, func(t model.SubToken) bool {
			return t.UserName == name
		})
		for _, perUser := range st.TrafficCursors {
			delete(perUser, name)
		}
		return nil
	})
	if err != nil {
		return err
	}
	s.logger.Info("deleted user", logging.KeyEvent, "user_deleted", "user", name)
	return nil
}

func (s *Service) UserLinks(name, transportOverride string) ([]sub.RenderedLink, error) {
	v := s.view()
	u, ok := v.UsersByName[name]
	if !ok {
		return nil, fmt.Errorf("%w: user %q", model.ErrNotFound, name)
	}
	rendered, err := sub.Render(v.State.Nodes, u, sub.RenderOptions{
		TransportOverride: transportOverride,
		Logger:            s.logger,
	})
	if err != nil {
		return nil, err
	}
	return rendered.Links, nil
}

type RotateUserRequest struct {
	NewPassword string   `json:"new_password,omitempty"`
	NodeIDs     []string `json:"node_ids,omitempty"`
	NoSync      bool     `json:"no_sync,omitempty"`
	NoReload    bool     `json:"no_reload,omitempty"`
	Concurrency int      `json:"concurrency,omitempty"`
}

type RotateUserResult struct {
	User      model.UserView    `json:"user"`
	Committed bool              `json:"committed"`
	Sync      *model.SyncRecord `json:"sync,omitempty"`
}

// RotateUserPassword implements Commit-After-Sync two-phase key rotation:
// 1. Prepare candidate state with the new password without mutating committed subscriptions.
// 2. Push and verify peers.toml across all affected nodes with automatic rollback on failure.
// 3. Atomically commit the new password only after every target node succeeds.
func (s *Service) RotateUserPassword(ctx context.Context, userName, actorTokenID string, req RotateUserRequest) (RotateUserResult, error) {
	s.syncMu.Lock()
	defer s.syncMu.Unlock()

	newPW := req.NewPassword
	if newPW == "" {
		var err error
		newPW, err = peers.GeneratePassword()
		if err != nil {
			return RotateUserResult{}, err
		}
	}

	snap := s.store.Snapshot()
	baseRevision := snap.Revision
	userIdx := slices.IndexFunc(snap.Users, func(u model.User) bool { return u.Name == userName })
	if userIdx < 0 {
		return RotateUserResult{}, fmt.Errorf("%w: user %q", model.ErrNotFound, userName)
	}

	candidate := snap.Clone()
	now := s.now().UTC()
	candidate.Users[userIdx].Password = newPW
	candidate.Users[userIdx].UpdatedAt = now
	candidate.Users[userIdx].RotatedAt = now
	if err := candidate.Validate(); err != nil {
		return RotateUserResult{}, err
	}

	if req.NoSync {
		var saved model.User
		if err := s.store.Mutate(func(st *model.State) error {
			if st.Revision != baseRevision {
				return fmt.Errorf("%w: concurrent state modification detected during offline rotation", model.ErrConflict)
			}
			idx := slices.IndexFunc(st.Users, func(u model.User) bool { return u.Name == userName })
			if idx < 0 {
				return fmt.Errorf("%w: user %q", model.ErrNotFound, userName)
			}
			st.Users[idx].Password = newPW
			st.Users[idx].UpdatedAt = now
			st.Users[idx].RotatedAt = now
			saved = st.Users[idx]
			return nil
		}); err != nil {
			return RotateUserResult{}, err
		}
		s.logger.Info("rotated user password without node sync",
			logging.KeyEvent, "user_password_rotated_offline",
			"user", userName,
			"actor", actorTokenID,
		)
		return RotateUserResult{User: saved.View(), Committed: true}, nil
	}

	var expectedNodeIDs []string
	allNodeIDs := make(map[string]struct{}, len(candidate.Nodes))
	for _, n := range candidate.Nodes {
		allNodeIDs[n.ID] = struct{}{}
		if n.Enabled && candidate.Users[userIdx].MatchesNode(n) {
			expectedNodeIDs = append(expectedNodeIDs, n.ID)
		}
	}

	targetNodeIDs := expectedNodeIDs
	if len(req.NodeIDs) > 0 {
		requested := make(map[string]struct{}, len(req.NodeIDs))
		for _, id := range req.NodeIDs {
			trimmed := strings.TrimSpace(id)
			if trimmed == "" {
				continue
			}
			if _, ok := allNodeIDs[trimmed]; !ok {
				return RotateUserResult{}, fmt.Errorf("%w: node %q", model.ErrNotFound, trimmed)
			}
			requested[trimmed] = struct{}{}
		}
		for _, expID := range expectedNodeIDs {
			if _, ok := requested[expID]; !ok {
				return RotateUserResult{}, fmt.Errorf("%w: rotation node_ids must cover all authorized enabled nodes (missing %q)", model.ErrInvalidInput, expID)
			}
		}
		targetNodeIDs = expectedNodeIDs
	}

	// If no enabled node matches this user, commit immediately without invoking fleet sync.
	if len(targetNodeIDs) == 0 {
		var saved model.User
		if err := s.store.Mutate(func(st *model.State) error {
			if st.Revision != baseRevision {
				return fmt.Errorf("%w: concurrent state modification detected during rotation", model.ErrConflict)
			}
			idx := slices.IndexFunc(st.Users, func(u model.User) bool { return u.Name == userName })
			if idx < 0 {
				return fmt.Errorf("%w: user %q", model.ErrNotFound, userName)
			}
			st.Users[idx].Password = newPW
			st.Users[idx].UpdatedAt = s.now().UTC()
			st.Users[idx].RotatedAt = st.Users[idx].UpdatedAt
			saved = st.Users[idx]
			return nil
		}); err != nil {
			return RotateUserResult{}, err
		}
		return RotateUserResult{User: saved.View(), Committed: true}, nil
	}

	var saved model.User
	rec, syncErr := s.syncer.SyncFleetWithCommit(ctx, candidate.Nodes, candidate.Users, syncer.SyncOptions{
		Action:            "rotate",
		ActorTokenID:      actorTokenID,
		TargetUser:        userName,
		NodeIDs:           targetNodeIDs,
		Concurrency:       req.Concurrency,
		NoReload:          req.NoReload,
		RollbackOnFailure: true,
	}, func(committedRec model.SyncRecord) error {
		return s.store.Mutate(func(st *model.State) error {
			if st.Revision != baseRevision {
				return fmt.Errorf("%w: concurrent state modification detected during rotation; rolling back nodes", model.ErrConflict)
			}
			idx := slices.IndexFunc(st.Users, func(u model.User) bool { return u.Name == userName })
			if idx < 0 {
				return fmt.Errorf("%w: user %q", model.ErrNotFound, userName)
			}
			st.Users[idx].Password = newPW
			st.Users[idx].UpdatedAt = s.now().UTC()
			st.Users[idx].RotatedAt = st.Users[idx].UpdatedAt
			saved = st.Users[idx]
			applySyncRecordLocked(st, committedRec)
			return nil
		})
	})
	s.health.RecordSyncResult(rec.Status)

	if syncErr != nil {
		_ = s.recordSyncMetadata(rec)
		s.logger.Warn("two-phase password rotation aborted and rolled back",
			logging.KeyEvent, "user_password_rotate_aborted",
			"user", userName,
			"status", rec.Status,
			logging.KeyErr, syncErr,
		)
		return RotateUserResult{
			User:      snap.Users[userIdx].View(),
			Committed: false,
			Sync:      &rec,
		}, syncErr
	}

	s.logger.Info("two-phase password rotation committed",
		logging.KeyEvent, "user_password_rotated",
		"user", userName,
		"actor", actorTokenID,
		"synced_nodes", len(rec.Nodes),
	)
	return RotateUserResult{
		User:      saved.View(),
		Committed: true,
		Sync:      &rec,
	}, nil
}

type SyncRequest struct {
	NodeIDs           []string `json:"node_ids,omitempty"`
	DryRun            bool     `json:"dry_run,omitempty"`
	NoReload          bool     `json:"no_reload,omitempty"`
	EnsureInstalled   bool     `json:"ensure_installed,omitempty"`
	SyncNodeConfig    *bool    `json:"sync_node_config,omitempty"`
	RollbackOnFailure *bool    `json:"rollback_on_failure,omitempty"`
	Concurrency       int      `json:"concurrency,omitempty"`
}

func (s *Service) SyncFleet(ctx context.Context, actorTokenID string, req SyncRequest) (model.SyncRecord, error) {
	s.syncMu.Lock()
	defer s.syncMu.Unlock()

	snap := s.store.Snapshot()
	rollback := true
	if req.RollbackOnFailure != nil {
		rollback = *req.RollbackOnFailure
	}
	syncNodeConfig := true
	if req.SyncNodeConfig != nil {
		syncNodeConfig = *req.SyncNodeConfig
	}

	var (
		usageMu        sync.Mutex
		collectedUsage = make(map[string][]model.NodeUserUsageSample)
	)
	rec, err := s.syncer.SyncFleet(ctx, snap.Nodes, snap.Users, syncer.SyncOptions{
		Action:            "sync",
		ActorTokenID:      actorTokenID,
		NodeIDs:           req.NodeIDs,
		Concurrency:       req.Concurrency,
		DryRun:            req.DryRun,
		NoReload:          req.NoReload,
		RollbackOnFailure: rollback,
		EnsureInstalled:   req.EnsureInstalled,
		SyncNodeConfig:    syncNodeConfig,
		OnNodeUsage: func(nodeID string, samples []model.NodeUserUsageSample) {
			if len(samples) == 0 {
				return
			}
			usageMu.Lock()
			collectedUsage[nodeID] = slices.Clone(samples)
			usageMu.Unlock()
		},
	})
	if !req.DryRun {
		s.health.RecordSyncResult(rec.Status)
		_ = s.recordSyncMetadataAndUsage(rec, collectedUsage)
	}
	s.logger.Info("fleet sync completed",
		logging.KeyEvent, "fleet_sync_completed",
		"status", rec.Status,
		"dry_run", req.DryRun,
		"nodes", len(rec.Nodes),
	)
	return rec, err
}

func (s *Service) recordSyncMetadata(rec model.SyncRecord) error {
	return s.recordSyncMetadataAndUsage(rec, nil)
}

func (s *Service) recordSyncMetadataAndUsage(rec model.SyncRecord, usageByNode map[string][]model.NodeUserUsageSample) error {
	now := s.now().UTC()
	return s.store.Mutate(func(st *model.State) error {
		applySyncRecordLocked(st, rec)
		for nodeID, samples := range usageByNode {
			st.ApplyNodeUsage(nodeID, samples, now)
		}
		return nil
	})
}

// RecordNodeUsage aggregates incremental byte counters observed from a single node's
// GET /v1/users endpoint. Persists state only when counters or cursors actually change.
func (s *Service) RecordNodeUsage(nodeID string, samples []model.NodeUserUsageSample) (bool, error) {
	if nodeID == "" || len(samples) == 0 {
		return false, nil
	}
	v := s.view()
	if !hasUsageDelta(v.State, nodeID, samples) {
		return false, nil
	}
	now := s.now().UTC()
	updated := false
	err := s.store.Mutate(func(st *model.State) error {
		if st.ApplyNodeUsage(nodeID, samples, now) {
			updated = true
		}
		return nil
	})
	return updated, err
}

func hasUsageDelta(st model.State, nodeID string, samples []model.NodeUserUsageSample) bool {
	knownUsers := make(map[string]struct{}, len(st.Users))
	for _, u := range st.Users {
		knownUsers[u.Name] = struct{}{}
	}
	nodeCursors := st.TrafficCursors[nodeID]
	for _, sample := range samples {
		if _, ok := knownUsers[sample.Name]; !ok {
			continue
		}
		prev, existed := nodeCursors[sample.Name]
		if !existed {
			return true
		}
		sinceUTC := sample.Since.UTC()
		if sample.Since.IsZero() {
			sinceUTC = time.Time{}
		}
		if !prev.Since.IsZero() && !sinceUTC.IsZero() && !sinceUTC.Equal(prev.Since) {
			return true
		}
		if sample.BytesFromClient != prev.UploadBytes || sample.BytesToClient != prev.DownloadBytes {
			return true
		}
	}
	return false
}

func applySyncRecordLocked(st *model.State, rec model.SyncRecord) {
	st.SyncHistory = append(st.SyncHistory, rec)
	byID := make(map[string]model.NodeSyncResult, len(rec.Nodes))
	for _, nr := range rec.Nodes {
		byID[nr.NodeID] = nr
	}
	for i := range st.Nodes {
		nr, ok := byID[st.Nodes[i].ID]
		if !ok || nr.Skipped || nr.DryRun {
			continue
		}
		if nr.Success {
			st.Nodes[i].LastSyncedAt = rec.FinishedAt
			st.Nodes[i].LastSyncHash = nr.PeersHash
			st.Nodes[i].LastSyncError = ""
		} else if nr.Error != "" {
			st.Nodes[i].LastSyncError = nr.Error
		}
	}
}

func (s *Service) SyncHistory() []model.SyncRecord {
	st := s.view().State
	out := make([]model.SyncRecord, len(st.SyncHistory))
	for i := range st.SyncHistory {
		out[len(st.SyncHistory)-1-i] = st.SyncHistory[i].Clone()
	}
	return out
}

type CreateAPITokenRequest struct {
	Name      string     `json:"name"`
	Role      model.Role `json:"role"`
	ExpiresAt time.Time  `json:"expires_at,omitzero"`
}

type CreatedAPIToken struct {
	Token     model.APITokenView `json:"token"`
	Plaintext string             `json:"plaintext"`
}

func (s *Service) ListAPITokens() []model.APITokenView {
	st := s.view().State
	out := make([]model.APITokenView, 0, len(st.APITokens))
	for _, t := range st.APITokens {
		out = append(out, t.View())
	}
	return out
}

func (s *Service) CreateAPIToken(req CreateAPITokenRequest) (CreatedAPIToken, error) {
	if err := model.ValidateTokenName(req.Name); err != nil {
		return CreatedAPIToken{}, err
	}
	if err := model.ValidateRole(req.Role); err != nil {
		return CreatedAPIToken{}, err
	}
	id, raw, hash, err := auth.GenerateAPIToken(req.Role)
	if err != nil {
		return CreatedAPIToken{}, err
	}
	tok := model.APIToken{
		ID:         id,
		Name:       strings.TrimSpace(req.Name),
		Role:       req.Role,
		SecretHash: hash,
		ExpiresAt:  req.ExpiresAt.UTC(),
		CreatedAt:  s.now().UTC(),
	}
	if err := s.store.Mutate(func(st *model.State) error {
		st.APITokens = append(st.APITokens, tok)
		return nil
	}); err != nil {
		return CreatedAPIToken{}, err
	}
	s.logger.Info("issued api token", logging.KeyEvent, "api_token_created", "token_id", tok.ID, "role", tok.Role)
	return CreatedAPIToken{Token: tok.View(), Plaintext: raw}, nil
}

func (s *Service) RevokeAPIToken(id string) error {
	err := s.store.Mutate(func(st *model.State) error {
		idx := slices.IndexFunc(st.APITokens, func(t model.APIToken) bool { return t.ID == id })
		if idx < 0 {
			return fmt.Errorf("%w: api token %q", model.ErrNotFound, id)
		}
		st.APITokens[idx].Revoked = true
		return nil
	})
	if err != nil {
		return err
	}
	s.sessions.RevokeByTokenID(id)
	s.logger.Info("revoked api token", logging.KeyEvent, "api_token_revoked", "token_id", id)
	return nil
}

type CreateSubTokenRequest struct {
	Name              string    `json:"name"`
	UserName          string    `json:"user_name"`
	NodeTags          []string  `json:"node_tags,omitempty"`
	TransportOverride string    `json:"transport_override,omitempty"`
	ExpiresAt         time.Time `json:"expires_at,omitzero"`
}

type CreatedSubToken struct {
	Token     model.SubTokenView `json:"token"`
	Plaintext string             `json:"plaintext"`
	Path      string             `json:"path"`
}

func (s *Service) ListSubTokens() []model.SubTokenView {
	st := s.view().State
	out := make([]model.SubTokenView, 0, len(st.SubTokens))
	for _, t := range st.SubTokens {
		out = append(out, t.View())
	}
	return out
}

func (s *Service) CreateSubToken(req CreateSubTokenRequest) (CreatedSubToken, error) {
	if err := model.ValidateTokenName(req.Name); err != nil {
		return CreatedSubToken{}, err
	}
	if err := model.ValidateTransport(req.TransportOverride, true); err != nil {
		return CreatedSubToken{}, err
	}
	tags, err := model.NormalizeTags(req.NodeTags)
	if err != nil {
		return CreatedSubToken{}, err
	}
	id, raw, hash, err := auth.GenerateSubToken()
	if err != nil {
		return CreatedSubToken{}, err
	}
	tok := model.SubToken{
		ID:                id,
		Name:              strings.TrimSpace(req.Name),
		UserName:          strings.TrimSpace(req.UserName),
		NodeTags:          tags,
		TransportOverride: strings.ToLower(strings.TrimSpace(req.TransportOverride)),
		SecretHash:        hash,
		ExpiresAt:         req.ExpiresAt.UTC(),
		CreatedAt:         s.now().UTC(),
	}
	if err := s.store.Mutate(func(st *model.State) error {
		if !slices.ContainsFunc(st.Users, func(u model.User) bool { return u.Name == tok.UserName }) {
			return fmt.Errorf("%w: user %q", model.ErrNotFound, tok.UserName)
		}
		st.SubTokens = append(st.SubTokens, tok)
		return nil
	}); err != nil {
		return CreatedSubToken{}, err
	}
	s.logger.Info("issued subscription token",
		logging.KeyEvent, "sub_token_created",
		"token_id", tok.ID,
		"user", tok.UserName,
	)
	return CreatedSubToken{
		Token:     tok.View(),
		Plaintext: raw,
		Path:      "/sub/" + raw,
	}, nil
}

func (s *Service) RevokeSubToken(id string) error {
	err := s.store.Mutate(func(st *model.State) error {
		idx := slices.IndexFunc(st.SubTokens, func(t model.SubToken) bool { return t.ID == id })
		if idx < 0 {
			return fmt.Errorf("%w: subscription token %q", model.ErrNotFound, id)
		}
		st.SubTokens[idx].Revoked = true
		return nil
	})
	if err != nil {
		return err
	}
	s.logger.Info("revoked subscription token", logging.KeyEvent, "sub_token_revoked", "token_id", id)
	return nil
}

func (s *Service) RotateSubToken(id string) (CreatedSubToken, error) {
	newID, raw, hash, err := auth.GenerateSubToken()
	if err != nil {
		return CreatedSubToken{}, err
	}
	var replacement model.SubToken
	err = s.store.Mutate(func(st *model.State) error {
		idx := slices.IndexFunc(st.SubTokens, func(t model.SubToken) bool { return t.ID == id })
		if idx < 0 {
			return fmt.Errorf("%w: subscription token %q", model.ErrNotFound, id)
		}
		old := st.SubTokens[idx]
		st.SubTokens[idx].Revoked = true
		replacement = model.SubToken{
			ID:                newID,
			Name:              old.Name,
			UserName:          old.UserName,
			NodeTags:          slices.Clone(old.NodeTags),
			TransportOverride: old.TransportOverride,
			SecretHash:        hash,
			ExpiresAt:         old.ExpiresAt,
			CreatedAt:         s.now().UTC(),
		}
		st.SubTokens = append(st.SubTokens, replacement)
		return nil
	})
	if err != nil {
		return CreatedSubToken{}, err
	}
	s.logger.Info("rotated subscription token",
		logging.KeyEvent, "sub_token_rotated",
		"old_token_id", id,
		"new_token_id", replacement.ID,
		"user", replacement.UserName,
	)
	return CreatedSubToken{
		Token:     replacement.View(),
		Plaintext: raw,
		Path:      "/sub/" + raw,
	}, nil
}

// ResolveSubscription validates the subscription token in constant time and renders
// the user's tsubasa:// node list, caching rendered payloads per state revision.
func (s *Service) ResolveSubscription(rawToken string, asBase64 bool) (sub.RenderedSubscription, string, error) {
	parsed, ok := auth.ParseToken(rawToken)
	if !ok || parsed.Kind != auth.TokenKindSub {
		return sub.RenderedSubscription{}, "", model.ErrUnauthorized
	}

	v := s.view()
	t, exists := v.SubTokensByID[parsed.ID]
	if !exists || t.Revoked {
		return sub.RenderedSubscription{}, parsed.ID, model.ErrUnauthorized
	}
	now := s.now().UTC()
	if !t.ExpiresAt.IsZero() && !now.Before(t.ExpiresAt) {
		return sub.RenderedSubscription{}, parsed.ID, model.ErrUnauthorized
	}
	if !auth.ConstantTimeHashEqual(parsed.Secret, t.SecretHash) {
		return sub.RenderedSubscription{}, parsed.ID, model.ErrUnauthorized
	}

	user, userExists := v.UsersByName[t.UserName]
	if !userExists {
		return sub.RenderedSubscription{}, t.ID, model.ErrUnauthorized
	}
	if !user.Enabled {
		return sub.RenderedSubscription{}, t.ID, fmt.Errorf("%w: user disabled", model.ErrForbidden)
	}

	rev := v.State.Revision
	cacheKey := subCacheKey{tokenID: t.ID, base64: asBase64}
	if rev > 0 {
		if cached, hit := s.lookupSubCache(rev, cacheKey); hit {
			return cached, t.ID, nil
		}
	}

	rendered, err := sub.Render(v.State.Nodes, user, sub.RenderOptions{
		NodeTags:          t.NodeTags,
		TransportOverride: t.TransportOverride,
		Base64:            asBase64,
		DisableUserInfo:   s.disableSubUserInfo,
		Logger:            s.logger,
	})
	if err != nil {
		return sub.RenderedSubscription{}, t.ID, err
	}
	if rev > 0 {
		s.storeSubCache(rev, cacheKey, rendered)
	}
	return cloneRenderedSubscription(rendered), t.ID, nil
}

func (s *Service) lookupSubCache(rev uint64, key subCacheKey) (sub.RenderedSubscription, bool) {
	s.subCacheMu.RLock()
	defer s.subCacheMu.RUnlock()
	if s.subCache == nil || s.subCacheRev != rev {
		return sub.RenderedSubscription{}, false
	}
	entry, ok := s.subCache[key]
	if !ok {
		return sub.RenderedSubscription{}, false
	}
	return cloneRenderedSubscription(entry), true
}

func (s *Service) storeSubCache(rev uint64, key subCacheKey, rendered sub.RenderedSubscription) {
	s.subCacheMu.Lock()
	defer s.subCacheMu.Unlock()
	if s.subCache != nil && rev < s.subCacheRev {
		return
	}
	if s.subCache == nil || rev > s.subCacheRev {
		s.subCache = make(map[subCacheKey]sub.RenderedSubscription)
		s.subCacheRev = rev
	}
	if len(s.subCache) >= maxSubCacheEntries {
		clear(s.subCache)
	}
	s.subCache[key] = cloneRenderedSubscription(rendered)
}

func cloneRenderedSubscription(in sub.RenderedSubscription) sub.RenderedSubscription {
	out := in
	out.Links = slices.Clone(in.Links)
	out.Body = bytes.Clone(in.Body)
	return out
}
