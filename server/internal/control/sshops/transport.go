package sshops

import (
	"context"
	"strings"

	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
)

type ExecResult struct {
	Stdout   []byte
	Stderr   []byte
	ExitCode int
}

type RemoteSession interface {
	Run(ctx context.Context, command string, stdin []byte) (ExecResult, error)
	Close() error
}

type Dialer interface {
	Dial(ctx context.Context, node model.Node) (RemoteSession, error)
}

// ShellQuote wraps an argument in POSIX single quotes, escaping embedded single quotes.
func ShellQuote(arg string) string {
	return "'" + strings.ReplaceAll(arg, "'", `'\''`) + "'"
}

func BuildCommand(sudo bool, args ...string) string {
	quoted := make([]string, 0, len(args)+1)
	if sudo {
		quoted = append(quoted, "sudo", "-n")
	}
	for _, a := range args {
		quoted = append(quoted, ShellQuote(a))
	}
	return strings.Join(quoted, " ")
}
