//go:build darwin

package engine

import (
	"time"

	"golang.org/x/sys/unix"
)

// sleepAwareMonotonicSeconds returns a monotonic second counter that continues
// advancing across iOS/macOS device sleep while remaining immune to NTP/NITZ wall-clock jumps.
func sleepAwareMonotonicSeconds() int64 {
	var ts unix.Timespec
	if err := unix.ClockGettime(unix.CLOCK_MONOTONIC, &ts); err != nil {
		return time.Now().Unix()
	}
	sec, _ := ts.Unix()
	return sec
}
