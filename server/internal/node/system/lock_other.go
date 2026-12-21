//go:build !unix

package system

import (
	"fmt"
	"os"
	"path/filepath"
	"sync"
)

var (
	inProcessLocksMu sync.Mutex
	inProcessLocks   = make(map[string]*sync.Mutex)
)

func LockFile(path string) (func() error, error) {
	cleanPath, err := filepath.Abs(path)
	if err != nil {
		cleanPath = filepath.Clean(path)
	}
	if err := os.MkdirAll(filepath.Dir(cleanPath), 0o750); err != nil {
		return nil, fmt.Errorf("create lock directory for %s: %w", cleanPath, err)
	}

	inProcessLocksMu.Lock()
	mu, ok := inProcessLocks[cleanPath]
	if !ok {
		mu = &sync.Mutex{}
		inProcessLocks[cleanPath] = mu
	}
	inProcessLocksMu.Unlock()

	mu.Lock()
	return func() error {
		mu.Unlock()
		return nil
	}, nil
}
