//go:build windows

package controlapi

import (
	"errors"
	"fmt"
	"net"

	"github.com/Microsoft/go-winio"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"golang.org/x/sys/windows"
)

const pipeBufferSize = 64 * 1024

func validatePlatformTransport(kind TransportKind, _ string) error {
	if kind == TransportUnix {
		return errors.New("unix domain socket control api is not supported on windows; use a named pipe (\\\\.\\pipe\\...) or loopback tcp")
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
	case TransportNamedPipe:
		sddl, sddlErr := currentUserPipeSDDL()
		if sddlErr != nil {
			return nil, TransportNone, nil, fmt.Errorf("build named pipe security descriptor: %w", sddlErr)
		}
		ln, listenErr := winio.ListenPipe(target, &winio.PipeConfig{
			SecurityDescriptor: sddl,
			MessageMode:        false,
			InputBufferSize:    pipeBufferSize,
			OutputBufferSize:   pipeBufferSize,
		})
		if listenErr != nil {
			return nil, TransportNone, nil, fmt.Errorf("listen control api named pipe: %w", listenErr)
		}
		return ln, TransportNamedPipe, nil, nil
	case TransportTCP:
		network := M.NetworkFromNetAddr(N.NetworkTCP, M.ParseSocksaddr(target).Addr)
		ln, listenErr := net.Listen(network, target)
		if listenErr != nil {
			return nil, TransportNone, nil, listenErr
		}
		if tcpAddr, ok := ln.Addr().(*net.TCPAddr); !ok || !tcpAddr.IP.IsLoopback() {
			_ = ln.Close()
			return nil, TransportNone, nil, fmt.Errorf("control api TCP listener resolved to non-loopback address %q", ln.Addr())
		}
		return ln, TransportTCP, nil, nil
	default:
		return nil, TransportNone, nil, fmt.Errorf("unsupported control api transport %q", kind)
	}
}

func currentUserPipeSDDL() (string, error) {
	token := windows.GetCurrentProcessToken()
	user, err := token.GetTokenUser()
	if err != nil {
		return "", err
	}
	if user == nil || user.User.Sid == nil {
		return "", errors.New("current process token user SID is unavailable")
	}
	// Protected DACL restricting access strictly to LocalSystem (SY) and the current process owner SID.
	return fmt.Sprintf("D:P(A;;GA;;;SY)(A;;GA;;;%s)", user.User.Sid.String()), nil
}
