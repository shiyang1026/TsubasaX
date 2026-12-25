//go:build !unix

package fallback

import "os"

func ReloadSignals() []os.Signal {
	return nil
}
