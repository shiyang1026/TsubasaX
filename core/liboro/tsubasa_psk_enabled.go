//go:build with_tsubasa

package liboro

import (
	"runtime/debug"

	"github.com/allrealai/oro-proxy/core/outbound/tsubasa"
)

func DeriveTsubasaPSK(password string) (string, error) {
	pskHex, err := tsubasa.DerivePSKHex(password)
	// Argon2id allocates a 64 MiB working set; release spans back to the OS immediately.
	debug.FreeOSMemory()
	return pskHex, err
}
