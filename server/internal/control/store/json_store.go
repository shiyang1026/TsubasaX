package store

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"time"

	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	"github.com/shiyang1026/TsubasaX/server/internal/node/system"
)

type Store interface {
	Snapshot() model.State
	Mutate(fn func(*model.State) error) error
	Ping() error
}

// ViewStore is an optional zero-copy read extension implemented by stores that
// publish immutable indexed snapshots. Callers must treat the returned view and
// all slices/maps inside it as strictly read-only.
type ViewStore interface {
	View() *SnapshotView
}

// SnapshotView holds an immutable point-in-time state together with O(1) lookup
// indexes built once per mutation or external reload.
type SnapshotView struct {
	State         model.State
	NodesByID     map[string]model.Node
	UsersByName   map[string]model.User
	APITokensByID map[string]model.APIToken
	SubTokensByID map[string]model.SubToken

	fileInfo os.FileInfo
	modTime  time.Time
	size     int64
}

func NewSnapshotView(st model.State) *SnapshotView {
	return newSnapshotView(st, nil)
}

func newSnapshotView(st model.State, info os.FileInfo) *SnapshotView {
	nodesByID := make(map[string]model.Node, len(st.Nodes))
	for _, n := range st.Nodes {
		nodesByID[n.ID] = n
	}
	usersByName := make(map[string]model.User, len(st.Users))
	for _, u := range st.Users {
		usersByName[u.Name] = u
	}
	apiTokensByID := make(map[string]model.APIToken, len(st.APITokens))
	for _, t := range st.APITokens {
		apiTokensByID[t.ID] = t
	}
	subTokensByID := make(map[string]model.SubToken, len(st.SubTokens))
	for _, t := range st.SubTokens {
		subTokensByID[t.ID] = t
	}
	var modTime time.Time
	var size int64
	if info != nil {
		modTime = info.ModTime()
		size = info.Size()
	}
	return &SnapshotView{
		State:         st,
		NodesByID:     nodesByID,
		UsersByName:   usersByName,
		APITokensByID: apiTokensByID,
		SubTokensByID: subTokensByID,
		fileInfo:      info,
		modTime:       modTime,
		size:          size,
	}
}

type JSONStore struct {
	path     string
	lockPath string
	now      func() time.Time

	mu   sync.Mutex
	view atomic.Pointer[SnapshotView]
}

func OpenJSON(path string, now func() time.Time) (*JSONStore, error) {
	if path == "" {
		return nil, fmt.Errorf("%w: store path must not be empty", model.ErrInvalidInput)
	}
	if now == nil {
		now = func() time.Time { return time.Now().UTC() }
	}
	absPath, err := filepath.Abs(path)
	if err != nil {
		return nil, fmt.Errorf("resolve store path %s: %w", path, err)
	}
	s := &JSONStore{
		path:     absPath,
		lockPath: absPath + ".lock",
		now:      now,
	}
	if err := s.loadOrInit(); err != nil {
		return nil, err
	}
	return s, nil
}

func (s *JSONStore) Path() string {
	return s.path
}

func (s *JSONStore) loadOrInit() error {
	unlock, err := system.LockFile(s.lockPath)
	if err != nil {
		return fmt.Errorf("lock state store: %w", err)
	}
	defer func() { _ = unlock() }()

	loaded, exists, err := s.readFromDiskLocked()
	if err != nil {
		return err
	}
	if !exists {
		initial := model.NewState(s.now())
		if err := s.writeLocked(initial); err != nil {
			return err
		}
		s.publishLocked(initial)
		return nil
	}
	s.publishLocked(loaded)
	return nil
}

func (s *JSONStore) readFromDiskLocked() (model.State, bool, error) {
	data, err := os.ReadFile(s.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return model.State{}, false, nil
		}
		return model.State{}, false, fmt.Errorf("read state store %s: %w", s.path, err)
	}
	var loaded model.State
	if err := json.Unmarshal(data, &loaded); err != nil {
		return model.State{}, false, fmt.Errorf("parse state store %s: %w", s.path, err)
	}
	if err := loaded.Validate(); err != nil {
		return model.State{}, false, fmt.Errorf("validate state store %s: %w", s.path, err)
	}
	return loaded, true, nil
}

func (s *JSONStore) publishLocked(st model.State) *SnapshotView {
	info, _ := os.Stat(s.path)
	v := newSnapshotView(st, info)
	s.view.Store(v)
	return v
}

func snapshotMatchesDisk(cur *SnapshotView, info os.FileInfo) bool {
	if cur == nil || cur.fileInfo == nil || info == nil {
		return false
	}
	return os.SameFile(info, cur.fileInfo) && info.ModTime().Equal(cur.modTime) && info.Size() == cur.size
}

func (s *JSONStore) writeLocked(st model.State) error {
	raw, err := json.MarshalIndent(st, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal state store: %w", err)
	}
	raw = append(raw, '\n')
	if err := system.WriteFileAtomic(s.path, raw, 0o600); err != nil {
		return fmt.Errorf("persist state store: %w", err)
	}
	return nil
}

// View returns an immutable, indexed snapshot without cloning on the hot path.
// It still detects external process edits (e.g. CLI token revocations) immediately.
func (s *JSONStore) View() *SnapshotView {
	cur := s.view.Load()
	if cur != nil {
		info, err := os.Stat(s.path)
		if err != nil || snapshotMatchesDisk(cur, info) {
			return cur
		}
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	cur = s.view.Load()
	if cur != nil {
		info, err := os.Stat(s.path)
		if err != nil || snapshotMatchesDisk(cur, info) {
			return cur
		}
	}

	unlock, err := system.LockFile(s.lockPath)
	if err == nil {
		defer func() { _ = unlock() }()
		if loaded, exists, rerr := s.readFromDiskLocked(); rerr == nil && exists {
			return s.publishLocked(loaded)
		}
	}
	if cur != nil {
		return cur
	}
	return NewSnapshotView(model.State{})
}

// Snapshot returns an isolated deep copy of the latest state, reloading from disk
// when external processes update state.json.
func (s *JSONStore) Snapshot() model.State {
	return s.View().State.Clone()
}

func (s *JSONStore) Mutate(fn func(*model.State) error) error {
	if fn == nil {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	unlock, err := system.LockFile(s.lockPath)
	if err != nil {
		return fmt.Errorf("lock state store: %w", err)
	}
	defer func() { _ = unlock() }()

	// Always reload latest on-disk state under flock before mutating so concurrent
	// CLI edits (e.g. token revocations) are never clobbered by stale memory state.
	var base model.State
	if cur := s.view.Load(); cur != nil {
		base = cur.State
	}
	if loaded, exists, rerr := s.readFromDiskLocked(); rerr != nil {
		return rerr
	} else if exists {
		base = loaded
	}

	candidate := base.Clone()
	if err := fn(&candidate); err != nil {
		return err
	}
	if len(candidate.SyncHistory) > model.MaxSyncHistorySize {
		candidate.SyncHistory = candidate.SyncHistory[len(candidate.SyncHistory)-model.MaxSyncHistorySize:]
	}
	candidate.Revision++
	candidate.UpdatedAt = s.now().UTC()
	if err := candidate.Validate(); err != nil {
		return err
	}
	if err := s.writeLocked(candidate); err != nil {
		return err
	}
	s.publishLocked(candidate)
	return nil
}

func (s *JSONStore) Ping() error {
	info, err := os.Stat(s.path)
	if err != nil {
		return fmt.Errorf("stat state store: %w", err)
	}
	if info.IsDir() {
		return fmt.Errorf("state store path %s is a directory", s.path)
	}
	return nil
}
