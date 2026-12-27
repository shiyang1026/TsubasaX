package tsubasa

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"

	"github.com/AFK-in-RL/tsubasa/relay"
	"github.com/sagernet/sing/service"
	"github.com/sagernet/sing/service/filemanager"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
)

const (
	hellosFileName = "tsubasa-hellos.txt"
	hellosFileMode = 0o600
	hellosDirMode  = 0o700
)

var (
	// Share learned server CapTwoKeys support across outbound sessions and quiesce/wake cycles.
	// Save is wired once at package initialization to avoid racing with relay.Hellos.changed().
	sharedRelayHellos = &relay.Hellos{
		Save: persistSharedRelayHellos,
	}

	sharedHellosMu     sync.Mutex
	sharedHellosPath   string
	sharedHellosLogger *slog.Logger
)

func configureSharedRelayHellos(ctx context.Context, logger *slog.Logger) {
	if logger == nil {
		logger = slog.Default().With(logging.KeyComponent, "outbound/tsubasa/hellos")
	}
	if ctx == nil || service.FromContext[filemanager.Manager](ctx) == nil {
		logger.Debug("filemanager unavailable; keeping relay hellos cache in memory",
			logging.KeyEvent, "hellos_cache_fallback_memory",
			"reason", "no_working_dir",
		)
		return
	}
	targetPath := strings.TrimSpace(filemanager.BasePath(ctx, hellosFileName))
	if targetPath == "" {
		logger.Debug("empty hellos cache path; keeping relay hellos cache in memory",
			logging.KeyEvent, "hellos_cache_fallback_memory",
			"reason", "empty_path",
		)
		return
	}
	if abs, err := filepath.Abs(targetPath); err == nil {
		targetPath = abs
	}

	sharedHellosMu.Lock()
	if sharedHellosPath == targetPath {
		sharedHellosLogger = logger
		sharedHellosMu.Unlock()
		return
	}
	sharedHellosMu.Unlock()

	if err := ensureHellosDirWritable(filepath.Dir(targetPath)); err != nil {
		logger.Warn("hellos cache directory not writable; falling back to in-memory cache",
			logging.KeyEvent, "hellos_cache_fallback_memory",
			"path", targetPath,
			logging.KeyErr, err,
		)
		return
	}

	takes, err := loadHellosFile(targetPath)
	if err != nil {
		logger.Warn("failed to load persisted hellos cache; continuing with in-memory cache",
			logging.KeyEvent, "hellos_cache_load_failed",
			"path", targetPath,
			logging.KeyErr, err,
		)
	} else if len(takes) > 0 {
		sharedRelayHellos.Know(takes)
		logger.Info("loaded persisted relay hellos cache",
			logging.KeyEvent, "hellos_cache_loaded",
			"path", targetPath,
			"entries", len(takes),
		)
	}

	sharedHellosMu.Lock()
	sharedHellosPath = targetPath
	sharedHellosLogger = logger
	sharedHellosMu.Unlock()
}

func persistSharedRelayHellos(takes map[string]bool) {
	sharedHellosMu.Lock()
	path := sharedHellosPath
	logger := sharedHellosLogger
	sharedHellosMu.Unlock()

	if path == "" {
		return
	}
	if logger == nil {
		logger = slog.Default().With(logging.KeyComponent, "outbound/tsubasa/hellos")
	}
	if err := saveHellosFile(path, takes); err != nil {
		logger.Warn("failed to persist relay hellos cache",
			logging.KeyEvent, "hellos_cache_save_failed",
			"path", path,
			"entries", len(takes),
			logging.KeyErr, err,
		)
		return
	}
	logger.Debug("persisted relay hellos cache",
		logging.KeyEvent, "hellos_cache_saved",
		"path", path,
		"entries", len(takes),
	)
}

func newPersistentHellos(path string) (*relay.Hellos, error) {
	logger := slog.Default().With(logging.KeyComponent, "outbound/tsubasa/hellos")
	cleanPath := strings.TrimSpace(path)
	if cleanPath == "" {
		return new(relay.Hellos), nil
	}
	if err := ensureHellosDirWritable(filepath.Dir(cleanPath)); err != nil {
		logger.Warn("hellos cache directory not writable; falling back to in-memory cache",
			logging.KeyEvent, "hellos_cache_fallback_memory",
			"path", cleanPath,
			logging.KeyErr, err,
		)
		return new(relay.Hellos), err
	}

	h := &relay.Hellos{
		Save: func(takes map[string]bool) {
			if saveErr := saveHellosFile(cleanPath, takes); saveErr != nil {
				logger.Warn("failed to persist relay hellos cache",
					logging.KeyEvent, "hellos_cache_save_failed",
					"path", cleanPath,
					"entries", len(takes),
					logging.KeyErr, saveErr,
				)
				return
			}
			logger.Debug("persisted relay hellos cache",
				logging.KeyEvent, "hellos_cache_saved",
				"path", cleanPath,
				"entries", len(takes),
			)
		},
	}

	takes, err := loadHellosFile(cleanPath)
	if err != nil {
		logger.Warn("failed to load persisted hellos cache",
			logging.KeyEvent, "hellos_cache_load_failed",
			"path", cleanPath,
			logging.KeyErr, err,
		)
		return h, err
	}
	if len(takes) > 0 {
		h.Know(takes)
		logger.Info("loaded persisted relay hellos cache",
			logging.KeyEvent, "hellos_cache_loaded",
			"path", cleanPath,
			"entries", len(takes),
		)
	}
	return h, nil
}

func ensureHellosDirWritable(dir string) error {
	if err := os.MkdirAll(dir, hellosDirMode); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".tsubasa-hellos-probe-*")
	if err != nil {
		return err
	}
	probeName := tmp.Name()
	_ = tmp.Close()
	_ = os.Remove(probeName)
	return nil
}

func loadHellosFile(path string) (map[string]bool, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, err
	}
	return parseHellosLines(string(raw)), nil
}

func parseHellosLines(content string) map[string]bool {
	out := make(map[string]bool)
	for line := range strings.SplitSeq(content, "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		takes := true
		server := line
		if after, neg := strings.CutPrefix(line, "!"); neg {
			takes = false
			server = strings.TrimSpace(after)
		}
		if server == "" || strings.ContainsAny(server, " \t\r\n\x00") {
			continue
		}
		out[server] = takes
	}
	return out
}

func formatHellosLines(takes map[string]bool) []byte {
	if len(takes) == 0 {
		return nil
	}
	servers := make([]string, 0, len(takes))
	for server := range takes {
		trimmed := strings.TrimSpace(server)
		if trimmed == "" || strings.ContainsAny(trimmed, " \t\r\n\x00") {
			continue
		}
		servers = append(servers, trimmed)
	}
	slices.Sort(servers)
	var b strings.Builder
	for _, server := range servers {
		if !takes[server] {
			b.WriteByte('!')
		}
		b.WriteString(server)
		b.WriteByte('\n')
	}
	return []byte(b.String())
}

func saveHellosFile(path string, takes map[string]bool) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, hellosDirMode); err != nil {
		return fmt.Errorf("mkdir hellos dir: %w", err)
	}
	tmp, err := os.CreateTemp(dir, ".tsubasa-hellos-*.tmp")
	if err != nil {
		return fmt.Errorf("create temp hellos file: %w", err)
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()

	if err := tmp.Chmod(hellosFileMode); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("chmod temp hellos file: %w", err)
	}
	if payload := formatHellosLines(takes); len(payload) > 0 {
		if _, err := tmp.Write(payload); err != nil {
			_ = tmp.Close()
			return fmt.Errorf("write temp hellos file: %w", err)
		}
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp hellos file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp hellos file: %w", err)
	}
	if err := os.Rename(tmpPath, path); err != nil {
		return fmt.Errorf("rename temp hellos file: %w", err)
	}
	cleanup = false
	return nil
}
