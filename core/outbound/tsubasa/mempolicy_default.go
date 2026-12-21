//go:build !with_low_memory

package tsubasa

const (
	defaultStreamWindow     uint64 = 0
	defaultConnWindow       uint64 = 0
	defaultStreamSendBuffer int    = 0
)
