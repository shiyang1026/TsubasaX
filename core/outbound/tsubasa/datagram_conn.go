package tsubasa

import (
	"errors"
	"net"
	"os"
	"sync"
	"sync/atomic"
	"time"

	"github.com/AFK-in-RL/tsubasa/relay"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
)

const (
	defaultMaxDatagramFlows         = 512
	lowMemMaxDatagramFlows          = 64
	lowMemDatagramFlowTimeout       = 45 * time.Second
	datagramDeadlineRefreshInterval = 5 * time.Second
)

type udpFlowOpener interface {
	OpenUDP(addr string) (relay.DatagramFlow, error)
}

type datagramAddr string

func (a datagramAddr) Network() string { return N.NetworkUDP }
func (a datagramAddr) String() string  { return string(a) }

type datagramPacket struct {
	data []byte
	from net.Addr
}

type datagramFlowEntry struct {
	flow     relay.DatagramFlow
	lastUsed atomic.Int64
}

func (e *datagramFlowEntry) touch(nowNs int64) {
	e.lastUsed.Store(nowNs)
}

type datagramPacketConn struct {
	opener      udpFlowOpener
	maxFlows    int
	flowTimeout time.Duration

	mu        sync.Mutex
	flows     map[string]*datagramFlowEntry
	deadline  time.Time
	dlNotify  chan struct{}
	closed    bool
	closedCh  chan struct{}
	recvCh    chan datagramPacket
	pumpWG    sync.WaitGroup
	closeOnce sync.Once
	evictions atomic.Uint64
}

func datagramConnLimits(lowMemory bool) (recvQueue, maxFlows int, flowTimeout time.Duration) {
	if lowMemory {
		return lowMemDatagramRecvQueue, lowMemMaxDatagramFlows, lowMemDatagramFlowTimeout
	}
	return defaultDatagramRecvQueue, defaultMaxDatagramFlows, udpDatagramFlowTimeout
}

func newDatagramPacketConn(opener udpFlowOpener, recvQueue, maxFlows int, flowTimeout time.Duration) *datagramPacketConn {
	if recvQueue <= 0 {
		recvQueue = defaultDatagramRecvQueue
	}
	if maxFlows <= 0 {
		maxFlows = defaultMaxDatagramFlows
	}
	if flowTimeout <= 0 {
		flowTimeout = udpDatagramFlowTimeout
	}
	return &datagramPacketConn{
		opener:      opener,
		maxFlows:    maxFlows,
		flowTimeout: flowTimeout,
		flows:       make(map[string]*datagramFlowEntry),
		dlNotify:    make(chan struct{}, 1),
		closedCh:    make(chan struct{}),
		recvCh:      make(chan datagramPacket, recvQueue),
	}
}

func cloneRemoteAddr(addr net.Addr, dest M.Socksaddr) net.Addr {
	if ua, ok := addr.(*net.UDPAddr); ok && ua != nil {
		cp := *ua
		cp.IP = append(net.IP(nil), ua.IP...)
		return &cp
	}
	if dest.IsIP() {
		return &net.UDPAddr{
			IP:   append(net.IP(nil), dest.Addr.Unmap().AsSlice()...),
			Port: int(dest.Port),
		}
	}
	return datagramAddr(dest.String())
}

func (c *datagramPacketConn) WriteTo(p []byte, addr net.Addr) (int, error) {
	dest := M.SocksaddrFromNet(addr).Unwrap()
	key := dest.String()

	c.mu.Lock()
	if c.closed || c.opener == nil {
		c.mu.Unlock()
		return 0, net.ErrClosed
	}
	entry, ok := c.flows[key]
	opener := c.opener
	c.mu.Unlock()

	if !ok {
		opened, err := opener.OpenUDP(key)
		if err != nil {
			return 0, err
		}
		var evicted relay.DatagramFlow
		nowNs := time.Now().UnixNano()
		c.mu.Lock()
		if c.closed {
			c.mu.Unlock()
			_ = opened.Close()
			_ = opened.SetReadDeadline(time.Time{})
			return 0, net.ErrClosed
		}
		if existing, exists := c.flows[key]; exists {
			c.mu.Unlock()
			_ = opened.Close()
			_ = opened.SetReadDeadline(time.Time{})
			entry = existing
		} else {
			if len(c.flows) >= c.maxFlows {
				evicted = c.evictOldestLocked()
			}
			entry = &datagramFlowEntry{flow: opened}
			entry.touch(nowNs)
			c.flows[key] = entry
			c.pumpWG.Add(1)
			c.mu.Unlock()
			go c.pumpFlow(key, cloneRemoteAddr(addr, dest), entry)
		}
		if evicted != nil {
			_ = evicted.Close()
			_ = evicted.SetReadDeadline(time.Time{})
		}
	} else {
		entry.touch(time.Now().UnixNano())
	}

	if err := entry.flow.SendDatagram(p); err != nil && !errors.Is(err, relay.ErrDatagramTooLarge) {
		return 0, err
	}
	return len(p), nil
}

func (c *datagramPacketConn) evictOldestLocked() relay.DatagramFlow {
	var (
		victimKey   string
		victimEntry *datagramFlowEntry
		oldestNs    int64
	)
	for k, e := range c.flows {
		ts := e.lastUsed.Load()
		if victimEntry == nil || ts < oldestNs {
			victimKey = k
			victimEntry = e
			oldestNs = ts
		}
	}
	if victimEntry == nil {
		return nil
	}
	delete(c.flows, victimKey)
	c.evictions.Add(1)
	return victimEntry.flow
}

func (c *datagramPacketConn) pumpFlow(key string, remote net.Addr, entry *datagramFlowEntry) {
	flow := entry.flow
	defer func() {
		_ = flow.Close()
		// Clear the flow deadlineTimer so closed streams cannot pin closed rstream.Conn in Go's timer heap.
		_ = flow.SetReadDeadline(time.Time{})
		c.mu.Lock()
		if c.flows[key] == entry {
			delete(c.flows, key)
		}
		c.mu.Unlock()
		c.pumpWG.Done()
	}()

	var lastDeadlineSet time.Time
	refreshStep := min(datagramDeadlineRefreshInterval, max(c.flowTimeout/4, time.Millisecond))

	for {
		select {
		case <-c.closedCh:
			return
		default:
		}
		now := time.Now()
		if lastDeadlineSet.IsZero() || now.Sub(lastDeadlineSet) >= refreshStep {
			_ = flow.SetReadDeadline(now.Add(c.flowTimeout))
			lastDeadlineSet = now
		}
		data, err := flow.ReadDatagram()
		if err != nil {
			return
		}
		entry.touch(time.Now().UnixNano())
		select {
		case <-c.closedCh:
			return
		default:
		}
		select {
		case c.recvCh <- datagramPacket{data: data, from: remote}:
		case <-c.closedCh:
			return
		}
	}
}

func (c *datagramPacketConn) ReadFrom(p []byte) (int, net.Addr, error) {
	var timer *time.Timer
	defer func() {
		if timer != nil {
			timer.Stop()
		}
	}()

	for {
		select {
		case pkt := <-c.recvCh:
			return copy(p, pkt.data), pkt.from, nil
		case <-c.closedCh:
			return 0, nil, net.ErrClosed
		default:
		}

		c.mu.Lock()
		deadline := c.deadline
		c.mu.Unlock()

		var timeoutCh <-chan time.Time
		if !deadline.IsZero() {
			wait := time.Until(deadline)
			if wait <= 0 {
				return 0, nil, os.ErrDeadlineExceeded
			}
			if timer == nil {
				timer = time.NewTimer(wait)
			} else {
				timer.Reset(wait)
			}
			timeoutCh = timer.C
		} else if timer != nil {
			timer.Stop()
		}

		select {
		case pkt := <-c.recvCh:
			return copy(p, pkt.data), pkt.from, nil
		case <-c.closedCh:
			return 0, nil, net.ErrClosed
		case <-timeoutCh:
			return 0, nil, os.ErrDeadlineExceeded
		case <-c.dlNotify:
			if timer != nil {
				timer.Stop()
			}
		}
	}
}

func (c *datagramPacketConn) Close() error {
	c.closeOnce.Do(func() {
		c.mu.Lock()
		c.closed = true
		c.opener = nil
		close(c.closedCh)
		flows := make([]relay.DatagramFlow, 0, len(c.flows))
		for k, entry := range c.flows {
			flows = append(flows, entry.flow)
			delete(c.flows, k)
		}
		c.mu.Unlock()

		for _, f := range flows {
			_ = f.Close()
			_ = f.SetReadDeadline(time.Time{})
		}
		c.pumpWG.Wait()
		for {
			select {
			case <-c.recvCh:
			default:
				return
			}
		}
	})
	return nil
}

func (c *datagramPacketConn) LocalAddr() net.Addr              { return &net.UDPAddr{IP: net.IPv4zero, Port: 0} }
func (c *datagramPacketConn) SetDeadline(t time.Time) error    { return c.SetReadDeadline(t) }
func (c *datagramPacketConn) SetWriteDeadline(time.Time) error { return nil }

func (c *datagramPacketConn) SetReadDeadline(t time.Time) error {
	c.mu.Lock()
	c.deadline = t
	c.mu.Unlock()
	select {
	case c.dlNotify <- struct{}{}:
	default:
	}
	return nil
}
