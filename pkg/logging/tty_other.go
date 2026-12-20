//go:build !windows

package logging

import (
	"io"
	"os"
)

// Avoids extra dependencies before golang.org/x/term is introduced in core.
func IsTerminal(w io.Writer) bool {
	f, ok := w.(*os.File)
	if !ok {
		return false
	}
	info, err := f.Stat()
	if err != nil {
		return false
	}
	if (info.Mode() & os.ModeCharDevice) == 0 {
		return false
	}
	if devNull, nErr := os.Stat(os.DevNull); nErr == nil && os.SameFile(info, devNull) {
		return false
	}
	return true
}
