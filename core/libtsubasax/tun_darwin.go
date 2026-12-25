//go:build darwin

package libtsubasax

import "golang.org/x/sys/unix"

const (
	utunControlName  = "com.apple.net.utun_control"
	sysProtoControl  = 2
	utunOptIfName    = 2
	maxScanTunnelFDs = 1024
)

func GetTunnelFileDescriptor() int32 {
	ctlInfo := &unix.CtlInfo{}
	copy(ctlInfo.Name[:], utunControlName)
	for fd := range maxScanTunnelFDs {
		addr, err := unix.Getpeername(fd)
		if err != nil {
			continue
		}
		addrCTL, ok := addr.(*unix.SockaddrCtl)
		if !ok {
			continue
		}
		if ctlInfo.Id == 0 {
			if err = unix.IoctlCtlInfo(fd, ctlInfo); err != nil {
				continue
			}
		}
		if addrCTL.ID == ctlInfo.Id {
			return clampInt32(fd)
		}
	}
	return -1
}

func getTunnelName(fd int32) (string, error) {
	return unix.GetsockoptString(int(fd), sysProtoControl, utunOptIfName)
}
