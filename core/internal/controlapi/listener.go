package controlapi

import (
	"errors"
	"fmt"
	"net"
	"net/netip"
	"strings"
)

type TransportKind string

const (
	TransportNone      TransportKind = ""
	TransportTCP       TransportKind = "tcp"
	TransportUnix      TransportKind = "unix"
	TransportNamedPipe TransportKind = "npipe"
)

const (
	unixSchemePrefix  = "unix://"
	npipeSchemePrefix = "npipe://"
	winPipePrefix     = `\\.\pipe\`
)

func ParseControllerAddr(raw string) (TransportKind, string, error) {
	addr := strings.TrimSpace(raw)
	if addr == "" {
		return TransportNone, "", nil
	}

	if rawSock, ok := strings.CutPrefix(addr, unixSchemePrefix); ok {
		sockPath := strings.TrimSpace(rawSock)
		if sockPath == "" {
			return TransportNone, "", errors.New("unix controller socket path must not be empty")
		}
		return TransportUnix, sockPath, nil
	}

	if strings.HasPrefix(addr, "/") {
		return TransportUnix, addr, nil
	}

	if rawPipe, ok := strings.CutPrefix(addr, npipeSchemePrefix); ok {
		pipePath := strings.TrimSpace(rawPipe)
		pipePath = strings.ReplaceAll(pipePath, "/", `\`)
		if !strings.HasPrefix(strings.ToLower(pipePath), winPipePrefix) || len(pipePath) <= len(winPipePrefix) {
			return TransportNone, "", fmt.Errorf("invalid named pipe path %q (expected %s<name>)", raw, winPipePrefix)
		}
		return TransportNamedPipe, pipePath, nil
	}

	if strings.HasPrefix(strings.ToLower(addr), winPipePrefix) {
		if len(addr) <= len(winPipePrefix) {
			return TransportNone, "", fmt.Errorf("invalid named pipe path %q (expected %s<name>)", raw, winPipePrefix)
		}
		return TransportNamedPipe, addr, nil
	}

	host, port, err := net.SplitHostPort(addr)
	if err != nil {
		return TransportNone, "", fmt.Errorf("invalid control api listen address %q: %w", raw, err)
	}
	if port == "" {
		return TransportNone, "", fmt.Errorf("control api listen address %q missing port", raw)
	}
	if !isLoopbackHost(host) {
		return TransportNone, "", fmt.Errorf("control api TCP listener must bind a loopback address only, got %q", raw)
	}
	return TransportTCP, addr, nil
}

func ValidateControllerAddr(raw string) error {
	kind, target, err := ParseControllerAddr(raw)
	if err != nil {
		return err
	}
	if kind == TransportNone {
		return nil
	}
	return validatePlatformTransport(kind, target)
}

func isLoopbackHost(host string) bool {
	trimmed := strings.TrimSpace(host)
	if trimmed == "" {
		return false
	}
	if strings.EqualFold(trimmed, "localhost") {
		return true
	}
	if addr, err := netip.ParseAddr(trimmed); err == nil {
		return addr.IsLoopback()
	}
	return false
}
