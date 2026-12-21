//go:build !windows

package controlapi

import (
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"syscall"
	"time"

	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
)

func validatePlatformTransport(kind TransportKind, _ string) error {
	if kind == TransportNamedPipe {
		return errors.New("windows named pipe control api is not supported on this platform")
	}
	return nil
}

func listenController(raw string) (net.Listener, TransportKind, func() error, error) {
	kind, target, err := ParseControllerAddr(raw)
	if err != nil {
		return nil, TransportNone, nil, err
	}
	if err := validatePlatformTransport(kind, target); err != nil {
		return nil, TransportNone, nil, err
	}

	switch kind {
	case TransportUnix:
		ln, cleanup, listenErr := listenUnixSocket(target)
		if listenErr != nil {
			return nil, TransportNone, nil, listenErr
		}
		return ln, TransportUnix, cleanup, nil
	case TransportTCP:
		ln, listenErr := listenLoopbackTCP(target)
		if listenErr != nil {
			return nil, TransportNone, nil, listenErr
		}
		return ln, TransportTCP, nil, nil
	default:
		return nil, TransportNone, nil, fmt.Errorf("unsupported control api transport %q", kind)
	}
}

func listenUnixSocket(sockPath string) (net.Listener, func() error, error) {
	parent := filepath.Dir(sockPath)
	if err := os.MkdirAll(parent, 0o700); err != nil {
		return nil, nil, fmt.Errorf("create control api socket directory: %w", err)
	}
	parentInfo, err := os.Lstat(parent)
	if err != nil {
		return nil, nil, fmt.Errorf("stat control api socket directory: %w", err)
	}
	if !parentInfo.IsDir() || parentInfo.Mode()&os.ModeSymlink != 0 {
		return nil, nil, fmt.Errorf("control api socket directory %q must be a real directory", parent)
	}
	if parentInfo.Mode().Perm()&0o002 != 0 {
		return nil, nil, fmt.Errorf("control api socket directory %q must not be world-writable", parent)
	}

	if info, statErr := os.Lstat(sockPath); statErr == nil {
		if info.Mode()&os.ModeSocket == 0 {
			return nil, nil, fmt.Errorf("control api path %q exists and is not a unix socket", sockPath)
		}
		conn, dialErr := net.DialTimeout("unix", sockPath, 200*time.Millisecond)
		if dialErr == nil {
			_ = conn.Close()
			return nil, nil, fmt.Errorf("control api unix socket %q is already in use", sockPath)
		}
		if !errors.Is(dialErr, syscall.ECONNREFUSED) {
			return nil, nil, fmt.Errorf("probe existing control api unix socket %q: %w", sockPath, dialErr)
		}
		if rmErr := os.Remove(sockPath); rmErr != nil && !errors.Is(rmErr, os.ErrNotExist) {
			return nil, nil, fmt.Errorf("remove stale control api unix socket: %w", rmErr)
		}
	} else if !errors.Is(statErr, os.ErrNotExist) {
		return nil, nil, fmt.Errorf("stat control api unix socket: %w", statErr)
	}

	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		return nil, nil, fmt.Errorf("listen control api unix socket: %w", err)
	}
	if unixLn, ok := ln.(*net.UnixListener); ok {
		unixLn.SetUnlinkOnClose(false)
	}
	if chmodErr := os.Chmod(sockPath, 0o600); chmodErr != nil {
		_ = ln.Close()
		_ = os.Remove(sockPath)
		return nil, nil, fmt.Errorf("restrict control api unix socket permissions: %w", chmodErr)
	}
	origInfo, err := os.Lstat(sockPath)
	if err != nil {
		_ = ln.Close()
		_ = os.Remove(sockPath)
		return nil, nil, fmt.Errorf("stat created control api unix socket: %w", err)
	}

	cleanup := func() error {
		curInfo, curErr := os.Lstat(sockPath)
		if curErr != nil {
			if errors.Is(curErr, os.ErrNotExist) {
				return nil
			}
			return curErr
		}
		// Unlink only if path still refers to the exact inode created by this listener.
		if !os.SameFile(origInfo, curInfo) {
			return nil
		}
		if rmErr := os.Remove(sockPath); rmErr != nil && !errors.Is(rmErr, os.ErrNotExist) {
			return rmErr
		}
		return nil
	}
	return ln, cleanup, nil
}

func listenLoopbackTCP(addr string) (net.Listener, error) {
	network := M.NetworkFromNetAddr(N.NetworkTCP, M.ParseSocksaddr(addr).Addr)
	var (
		listener net.Listener
		err      error
	)
	for range 3 {
		listener, err = net.Listen(network, addr)
		if runtime.GOOS == "android" && errors.Is(err, syscall.EADDRINUSE) {
			time.Sleep(100 * time.Millisecond)
			continue
		}
		break
	}
	if err != nil {
		return nil, err
	}
	if tcpAddr, ok := listener.Addr().(*net.TCPAddr); !ok || !tcpAddr.IP.IsLoopback() {
		_ = listener.Close()
		return nil, fmt.Errorf("control api TCP listener resolved to non-loopback address %q", listener.Addr())
	}
	return listener, nil
}
