//go:build linux

package libtsubasax

import (
	"fmt"
	"unsafe"

	"golang.org/x/sys/unix"
)

const ifReqSize = unix.IFNAMSIZ + 64

func GetTunnelFileDescriptor() int32 {
	return -1
}

func getTunnelName(fd int32) (string, error) {
	var ifr [ifReqSize]byte
	//nolint:gosec // standard Linux TUNGETIFF ioctl requires pointer to ifreq buffer
	_, _, errno := unix.Syscall(
		unix.SYS_IOCTL,
		uintptr(fd),
		uintptr(unix.TUNGETIFF),
		uintptr(unsafe.Pointer(&ifr[0])),
	)
	if errno != 0 {
		return "", fmt.Errorf("failed to get TUN device name: %w", errno)
	}
	return unix.ByteSliceToString(ifr[:]), nil
}
