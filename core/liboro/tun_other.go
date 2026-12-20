//go:build !(darwin || linux)

package liboro

import "os"

func GetTunnelFileDescriptor() int32 {
	return -1
}

func getTunnelName(int32) (string, error) {
	return "", os.ErrInvalid
}
