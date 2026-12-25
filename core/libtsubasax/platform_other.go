//go:build !unix

package libtsubasax

import (
	"net"
	"os"
)

func dupFD(int) (int, error) {
	return 0, os.ErrInvalid
}

func closeFD(int) {}

func linkFlags(uint32) net.Flags {
	return 0
}
