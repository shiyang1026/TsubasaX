package tsubasa

import (
	"fmt"
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/AFK-in-RL/tsubasa/relay"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

type fakeDatagramFlow struct {
	addr          string
	recvCh        chan []byte
	closedCh      chan struct{}
	closeOnce     sync.Once
	closed        atomic.Bool
	deadlineCalls atomic.Int32
}

func newFakeDatagramFlow(addr string) *fakeDatagramFlow {
	return &fakeDatagramFlow{
		addr:     addr,
		recvCh:   make(chan []byte, 16),
		closedCh: make(chan struct{}),
	}
}

func (f *fakeDatagramFlow) SendDatagram(p []byte) error {
	if f.closed.Load() {
		return net.ErrClosed
	}
	cp := append([]byte(nil), p...)
	select {
	case f.recvCh <- cp:
	case <-f.closedCh:
		return net.ErrClosed
	}
	return nil
}

func (f *fakeDatagramFlow) ReadDatagram() ([]byte, error) {
	select {
	case p := <-f.recvCh:
		return p, nil
	case <-f.closedCh:
		return nil, net.ErrClosed
	}
}

func (f *fakeDatagramFlow) SetReadDeadline(t time.Time) error {
	if !t.IsZero() {
		f.deadlineCalls.Add(1)
	}
	return nil
}

func (f *fakeDatagramFlow) Close() error {
	f.closeOnce.Do(func() {
		f.closed.Store(true)
		close(f.closedCh)
	})
	return nil
}

type fakeUDPOpener struct {
	mu    sync.Mutex
	flows map[string]*fakeDatagramFlow
}

func (o *fakeUDPOpener) OpenUDP(addr string) (relay.DatagramFlow, error) {
	f := newFakeDatagramFlow(addr)
	o.mu.Lock()
	if o.flows == nil {
		o.flows = make(map[string]*fakeDatagramFlow)
	}
	o.flows[addr] = f
	o.mu.Unlock()
	return f, nil
}

func TestDatagramPacketConnBoundedFlowsLRUEvictionAndThrottledDeadlines(t *testing.T) {
	opener := &fakeUDPOpener{}
	conn := newDatagramPacketConn(opener, 32, 3, 30*time.Second)
	defer func() { assert.NoError(t, conn.Close()) }()

	dst := func(port int) *net.UDPAddr {
		return &net.UDPAddr{IP: net.IPv4(198, 51, 100, 10), Port: port}
	}

	buf := make([]byte, 64)
	// Open 3 flows in deterministic order (5001 -> 5002 -> 5003) and drain their initial replies
	// so background pumpFlow touches settle before we refresh flow 5001.
	for port := 5001; port <= 5003; port++ {
		_, err := conn.WriteTo([]byte(fmt.Sprintf("p-%d", port)), dst(port))
		require.NoError(t, err)
		require.NoError(t, conn.SetReadDeadline(time.Now().Add(2*time.Second)))
		_, _, err = conn.ReadFrom(buf)
		require.NoError(t, err)
		time.Sleep(2 * time.Millisecond)
	}

	// Touch flow 5001 multiple times so 5002 becomes the LRU victim, and verify SetReadDeadline is throttled.
	for range 10 {
		_, err := conn.WriteTo([]byte("keep-alive"), dst(5001))
		require.NoError(t, err)
		require.NoError(t, conn.SetReadDeadline(time.Now().Add(2*time.Second)))
		_, _, err = conn.ReadFrom(buf)
		require.NoError(t, err)
	}

	// Opening a 4th flow must evict the LRU flow (5002) and keep total flows <= maxFlows.
	_, err := conn.WriteTo([]byte("p-5004"), dst(5004))
	require.NoError(t, err)

	assert.Equal(t, uint64(1), conn.evictions.Load())
	conn.mu.Lock()
	flowCount := len(conn.flows)
	_, has5001 := conn.flows["198.51.100.10:5001"]
	_, has5002 := conn.flows["198.51.100.10:5002"]
	_, has5004 := conn.flows["198.51.100.10:5004"]
	conn.mu.Unlock()
	assert.LessOrEqual(t, flowCount, 3)
	assert.True(t, has5001, "recently used flow 5001 must not be evicted")
	assert.False(t, has5002, "least recently used flow 5002 must be evicted")
	assert.True(t, has5004)

	opener.mu.Lock()
	evictedFlow := opener.flows["198.51.100.10:5002"]
	busyFlow := opener.flows["198.51.100.10:5001"]
	opener.mu.Unlock()
	assert.True(t, evictedFlow.closed.Load(), "evicted flow must be closed")
	assert.LessOrEqual(t, busyFlow.deadlineCalls.Load(), int32(2), "SetReadDeadline must be throttled across burst reads")

	// Low-memory limits must be strictly tighter than desktop limits.
	lowQ, lowMax, lowTO := datagramConnLimits(true)
	deskQ, deskMax, deskTO := datagramConnLimits(false)
	assert.Less(t, lowQ, deskQ)
	assert.Less(t, lowMax, deskMax)
	assert.Less(t, lowTO, deskTO)
}
