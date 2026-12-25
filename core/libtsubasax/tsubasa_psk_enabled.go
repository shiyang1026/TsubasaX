//go:build with_tsubasa

package libtsubasax

import (
	"runtime/debug"

	"github.com/shiyang1026/TsubasaX/core/outbound/tsubasa"
)

func DeriveTsubasaPSK(password string) (string, error) {
	pskHex, err := tsubasa.DerivePSKHex(password)
	// Argon2id allocates a 64 MiB working set; release spans back to the OS immediately.
	debug.FreeOSMemory()
	return pskHex, err
}
