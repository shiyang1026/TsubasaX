//go:build !darwin && !linux

package engine

import "time"

var fallbackClockOrigin = time.Now()

func sleepAwareMonotonicSeconds() int64 {
	elapsed := time.Since(fallbackClockOrigin)
	if elapsed < 0 {
		return 0
	}
	return int64(elapsed / time.Second)
}
