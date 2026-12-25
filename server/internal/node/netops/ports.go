package netops

import (
	"context"
	"errors"
	"fmt"
	"net"
	"strconv"
	"strings"
	"syscall"

	"github.com/shiyang1026/TsubasaX/server/internal/node/system"
)

type PortOwner struct {
	Process string
	PID     int
}

func (o PortOwner) String() string {
	switch {
	case o.Process != "" && o.PID > 0:
		return fmt.Sprintf("%s (pid %d)", o.Process, o.PID)
	case o.Process != "":
		return o.Process
	case o.PID > 0:
		return fmt.Sprintf("pid %d", o.PID)
	default:
		return "unknown process"
	}
}

func CheckPortAvailable(ctx context.Context, runner system.Runner, proto string, port uint16, allowedPID int) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if port == 0 {
		return nil
	}
	normProto := strings.ToLower(strings.TrimSpace(proto))
	addr := fmt.Sprintf(":%d", port)

	var bindErr error
	switch normProto {
	case "udp":
		conn, err := net.ListenPacket("udp", addr)
		if err == nil {
			_ = conn.Close()
			return nil
		}
		bindErr = err
	case "tcp":
		ln, err := net.Listen("tcp", addr)
		if err == nil {
			_ = ln.Close()
			return nil
		}
		bindErr = err
	default:
		return fmt.Errorf("unsupported protocol %q", proto)
	}

	if !isAddrInUse(bindErr) {
		return fmt.Errorf("probe %s port %d: %w", normProto, port, bindErr)
	}

	owners := inspectListeningOwners(ctx, runner, normProto, port)
	if err := ctx.Err(); err != nil {
		return err
	}
	if allowedPID > 0 && len(owners) > 0 && allOwnedByPID(owners, allowedPID) {
		return nil
	}

	flagHint := "--udp-port"
	if normProto == "tcp" {
		flagHint = "--tcp-port"
	}
	if len(owners) > 0 {
		parts := make([]string, 0, len(owners))
		for _, owner := range owners {
			parts = append(parts, owner.String())
		}
		return fmt.Errorf("%s port %d is already in use by %s; stop the conflicting service or choose another port with %s",
			normProto, port, strings.Join(parts, ", "), flagHint)
	}
	return fmt.Errorf("%s port %d is already in use; stop the conflicting service or choose another port with %s",
		normProto, port, flagHint)
}

func isAddrInUse(err error) bool {
	if errors.Is(err, syscall.EADDRINUSE) {
		return true
	}
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "address already in use") ||
		strings.Contains(msg, "only one usage of each socket address")
}

func allOwnedByPID(owners []PortOwner, pid int) bool {
	for _, owner := range owners {
		if owner.PID != pid {
			return false
		}
	}
	return true
}

func inspectListeningOwners(ctx context.Context, runner system.Runner, proto string, port uint16) []PortOwner {
	if runner == nil {
		return nil
	}
	if _, err := runner.LookPath("ss"); err != nil {
		return nil
	}
	flag := "-ulnp"
	if proto == "tcp" {
		flag = "-tlnp"
	}
	res, err := runner.Run(ctx, "ss", "-H", flag, fmt.Sprintf("sport = :%d", port))
	if err != nil {
		return nil
	}
	return ParseSSListeningOwners(res.Stdout)
}

// Any non-empty row without a parseable `users:(...)` block contributes an anonymous
// PortOwner{} so allowedPID matching never approves an unknown or kernel listener.
func ParseSSListeningOwners(output string) []PortOwner {
	seen := make(map[PortOwner]struct{})
	var owners []PortOwner
	addOwner := func(owner PortOwner) {
		if _, ok := seen[owner]; ok {
			return
		}
		seen[owner] = struct{}{}
		owners = append(owners, owner)
	}

	for rawLine := range strings.SplitSeq(output, "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" {
			continue
		}
		block, ok := extractUsersBlock(line)
		if !ok {
			addOwner(PortOwner{})
			continue
		}
		lineFound := false
		rest := block
		for {
			start := strings.IndexByte(rest, '(')
			if start < 0 {
				break
			}
			end := strings.IndexByte(rest[start+1:], ')')
			if end < 0 {
				break
			}
			entry := rest[start+1 : start+1+end]
			rest = rest[start+1+end+1:]

			owner := parseSSOwnerEntry(entry)
			if owner.Process == "" && owner.PID == 0 {
				continue
			}
			lineFound = true
			addOwner(owner)
		}
		if !lineFound {
			addOwner(PortOwner{})
		}
	}
	return owners
}

func extractUsersBlock(line string) (string, bool) {
	_, rest, ok := strings.Cut(line, "users:(")
	if !ok {
		return "", false
	}
	depth := 1
	for i := 0; i < len(rest); i++ {
		switch rest[i] {
		case '(':
			depth++
		case ')':
			depth--
			if depth == 0 {
				return rest[:i], true
			}
		}
	}
	return "", false
}

func parseSSOwnerEntry(entry string) PortOwner {
	var owner PortOwner
	for token := range strings.SplitSeq(entry, ",") {
		part := strings.TrimSpace(token)
		if strings.HasPrefix(part, `"`) && strings.HasSuffix(part, `"`) && len(part) >= 2 {
			owner.Process = part[1 : len(part)-1]
			continue
		}
		if pidStr, ok := strings.CutPrefix(part, "pid="); ok {
			if pid, err := strconv.Atoi(strings.TrimSpace(pidStr)); err == nil && pid > 0 {
				owner.PID = pid
			}
		}
	}
	return owner
}
