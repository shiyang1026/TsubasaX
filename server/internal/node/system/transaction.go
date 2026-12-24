package system

import (
	"errors"
	"fmt"
	"log/slog"
	"slices"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
)

type rollbackEntry struct {
	name string
	fn   func() error
}

// Transaction tracks compensating rollback actions in LIFO order so a partial
// install or upgrade never leaves half-configured firewall, sysctl, or service state.
type Transaction struct {
	logger    *slog.Logger
	rollbacks []rollbackEntry
	committed bool
}

func NewTransaction(logger *slog.Logger) *Transaction {
	if logger == nil {
		logger = slog.Default()
	}
	return &Transaction{logger: logger}
}

func (t *Transaction) AddRollback(name string, fn func() error) {
	if fn == nil || t.committed {
		return
	}
	t.rollbacks = append(t.rollbacks, rollbackEntry{name: name, fn: fn})
}

func (t *Transaction) Commit() {
	t.committed = true
	t.rollbacks = nil
}

func (t *Transaction) Rollback() error {
	if t.committed || len(t.rollbacks) == 0 {
		return nil
	}
	var errs []error
	for _, entry := range slices.Backward(t.rollbacks) {
		t.logger.Warn("executing rollback step",
			logging.KeyEvent, "rollback_step",
			"step", entry.name,
		)
		if err := entry.fn(); err != nil {
			t.logger.Error("rollback step failed",
				logging.KeyEvent, "rollback_step_failed",
				"step", entry.name,
				logging.KeyErr, err,
			)
			errs = append(errs, fmt.Errorf("rollback %s: %w", entry.name, err))
		}
	}
	t.rollbacks = nil
	return errors.Join(errs...)
}
