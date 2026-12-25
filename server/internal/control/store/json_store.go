package store

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	"github.com/shiyang1026/TsubasaX/server/internal/node/system"
)

type Store interface {
	Snapshot() model.State
	Mutate(fn func(*model.State) error) error
	Ping() error
}

type JSONStore struct {
	path     string
	lockPath string
	now      func() time.Time

	mu          sync.RWMutex
	state       model.State
	lastModTime time.Time
	lastSize    int64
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
		s.state = initial
		s.recordFileStatLocked()
		return nil
	}
	s.state = loaded
	s.recordFileStatLocked()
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

func (s *JSONStore) recordFileStatLocked() {
	if info, err := os.Stat(s.path); err == nil {
		s.lastModTime = info.ModTime()
		s.lastSize = info.Size()
	}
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

// Snapshot reloads state.json when external processes (such as `tsubasax-control token revoke`)
// update the file on disk, ensuring revoked tokens take effect immediately.
func (s *JSONStore) Snapshot() model.State {
	s.mu.RLock()
	needReload := false
	if info, err := os.Stat(s.path); err == nil {
		if !info.ModTime().Equal(s.lastModTime) || info.Size() != s.lastSize {
			needReload = true
		}
	}
	if !needReload {
		snap := s.state.Clone()
		s.mu.RUnlock()
		return snap
	}
	s.mu.RUnlock()

	s.mu.Lock()
	defer s.mu.Unlock()
	unlock, err := system.LockFile(s.lockPath)
	if err == nil {
		defer func() { _ = unlock() }()
		if loaded, exists, rerr := s.readFromDiskLocked(); rerr == nil && exists {
			s.state = loaded
			s.recordFileStatLocked()
		}
	}
	return s.state.Clone()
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
	base := s.state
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
	s.state = candidate
	s.recordFileStatLocked()
	return nil
}

func (s *JSONStore) Ping() error {
	s.mu.RLock()
	defer s.mu.RUnlock()
	info, err := os.Stat(s.path)
	if err != nil {
		return fmt.Errorf("stat state store: %w", err)
	}
	if info.IsDir() {
		return fmt.Errorf("state store path %s is a directory", s.path)
	}
	return nil
}
