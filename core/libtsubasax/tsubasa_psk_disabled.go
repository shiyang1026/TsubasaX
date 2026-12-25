//go:build !with_tsubasa

package libtsubasax

import "errors"

func DeriveTsubasaPSK(string) (string, error) {
	return "", errors.New("tsubasa outbound plugin is not enabled in this build")
}
