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
	owners, _, _ := InspectListeningOwners(ctx, runner, proto, port)
	return owners
}

func InspectListeningOwners(ctx context.Context, runner system.Runner, proto string, port uint16) ([]PortOwner, bool, error) {
	byPort, supported, err := InspectListeningOwnersRange(ctx, runner, proto, port, port)
	if err != nil || !supported {
		return nil, supported, err
	}
	return byPort[port], true, nil
}

func InspectListeningOwnersRange(ctx context.Context, runner system.Runner, proto string, startPort, endPort uint16) (map[uint16][]PortOwner, bool, error) {
	if runner == nil {
		return nil, false, nil
	}
	if ssPath, _ := runner.LookPath("ss"); ssPath == "" {
		return nil, false, nil
	}
	if endPort < startPort {
		endPort = startPort
	}
	flag := "-ulnp"
	if proto == "tcp" {
		flag = "-tlnp"
	}
	filter := fmt.Sprintf("sport = :%d", startPort)
	if endPort > startPort {
		filter = fmt.Sprintf("sport >= :%d and sport <= :%d", startPort, endPort)
	}
	res, err := runner.Run(ctx, "ss", "-H", flag, filter)
	if err != nil {
		return nil, true, err
	}
	if startPort == endPort {
		owners := ParseSSListeningOwners(res.Stdout)
		if len(owners) == 0 {
			return map[uint16][]PortOwner{}, true, nil
		}
		return map[uint16][]PortOwner{startPort: owners}, true, nil
	}
	return ParseSSListeningOwnersByPort(res.Stdout, startPort, endPort), true, nil
}

// Any non-empty row without a parseable `users:(...)` block contributes an anonymous
// PortOwner{} so allowedPID matching never approves an unknown or kernel listener.
func ParseSSListeningOwners(output string) []PortOwner {
	seen := make(map[PortOwner]struct{})
	var owners []PortOwner
	for rawLine := range strings.SplitSeq(output, "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" {
			continue
		}
		for _, owner := range parseSSLineOwners(line) {
			if _, ok := seen[owner]; ok {
				continue
			}
			seen[owner] = struct{}{}
			owners = append(owners, owner)
		}
	}
	return owners
}

func ParseSSListeningOwnersByPort(output string, startPort, endPort uint16) map[uint16][]PortOwner {
	if endPort < startPort {
		endPort = startPort
	}
	byPort := make(map[uint16][]PortOwner)
	seen := make(map[uint16]map[PortOwner]struct{})
	for rawLine := range strings.SplitSeq(output, "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" {
			continue
		}
		port, ok := parseSSLocalPort(line)
		if !ok {
			if startPort != endPort {
				continue
			}
			port = startPort
		} else if port < startPort || port > endPort {
			continue
		}
		portSeen := seen[port]
		if portSeen == nil {
			portSeen = make(map[PortOwner]struct{})
			seen[port] = portSeen
		}
		for _, owner := range parseSSLineOwners(line) {
			if _, dup := portSeen[owner]; dup {
				continue
			}
			portSeen[owner] = struct{}{}
			byPort[port] = append(byPort[port], owner)
		}
	}
	return byPort
}

func parseSSLocalPort(line string) (uint16, bool) {
	fields := strings.Fields(line)
	if len(fields) < 4 {
		return 0, false
	}
	localAddr := fields[3]
	colon := strings.LastIndexByte(localAddr, ':')
	if colon < 0 || colon+1 >= len(localAddr) {
		return 0, false
	}
	n, err := strconv.ParseUint(localAddr[colon+1:], 10, 16)
	if err != nil {
		return 0, false
	}
	return uint16(n), true
}

func parseSSLineOwners(line string) []PortOwner {
	block, ok := extractUsersBlock(line)
	if !ok {
		return []PortOwner{{}}
	}
	var owners []PortOwner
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
		owners = append(owners, owner)
	}
	if len(owners) == 0 {
		return []PortOwner{{}}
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
