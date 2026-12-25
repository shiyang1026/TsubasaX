//go:build !(darwin || linux)

package libtsubasax

import "os"

func GetTunnelFileDescriptor() int32 {
	return -1
}

func getTunnelName(int32) (string, error) {
	return "", os.ErrInvalid
}
