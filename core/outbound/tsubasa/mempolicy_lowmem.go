//go:build with_low_memory

package tsubasa

const (
	defaultStreamWindow     uint64 = 1 << 20
	defaultConnWindow       uint64 = 4 << 20
	defaultStreamSendBuffer int    = 1 << 20
)
