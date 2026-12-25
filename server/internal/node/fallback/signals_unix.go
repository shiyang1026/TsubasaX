//go:build unix

package fallback

import (
	"os"
	"syscall"
)

func ReloadSignals() []os.Signal {
	return []os.Signal{syscall.SIGHUP}
}
