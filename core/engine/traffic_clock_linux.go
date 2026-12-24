//go:build linux

package engine

import (
	"time"

	"golang.org/x/sys/unix"
)

func sleepAwareMonotonicSeconds() int64 {
	var ts unix.Timespec
	if err := unix.ClockGettime(unix.CLOCK_BOOTTIME, &ts); err != nil {
		return time.Now().Unix()
	}
	sec, _ := ts.Unix()
	return sec
}
