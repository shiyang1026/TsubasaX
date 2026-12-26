package tsubasa

import (
	"encoding/binary"
	"errors"
	"net"
	"os"
	"sync"
	"time"

	M "github.com/sagernet/sing/common/metadata"
)

const (
	quicHTTP3Port          = 443
	quicMinInitialSize     = 1200
	quicMinClientDCIDLen   = 8
	quicMaxCIDLen          = 20
	quicReservedVersionA   = uint32(0x1a2a3a4a)
	quicReservedVersionB   = uint32(0x5a6a7a8a)
	defaultHTTP3SynthQueue = 16
	lowMemHTTP3SynthQueue  = 4
)

// buildQUICVersionNegotiation inspects a UDP payload destined to port 443 and
// synthesizes an RFC 9000 Section 17.2.1 Version Negotiation packet with a single
// reserved version (0x?a?a?a?a != client version) so browsers immediately fall
// back from HTTP/3 to TCP without waiting for a UDP timeout.
func buildQUICVersionNegotiation(payload []byte) ([]byte, bool) {
	if len(payload) < quicMinInitialSize {
		return nil, false
	}
	if payload[0]&0xc0 != 0xc0 {
		return nil, false
	}
	clientVersion := binary.BigEndian.Uint32(payload[1:5])
	if clientVersion == 0 {
		return nil, false
	}
	dcidLenByte := payload[5]
	dcidLen := int(dcidLenByte)
	if dcidLen < quicMinClientDCIDLen || dcidLen > quicMaxCIDLen {
		return nil, false
	}
	dcid := payload[6 : 6+dcidLen]
	scidLenOffset := 6 + dcidLen
	scidLenByte := payload[scidLenOffset]
	scidLen := int(scidLenByte)
	if scidLen > quicMaxCIDLen {
		return nil, false
	}
	scid := payload[scidLenOffset+1 : scidLenOffset+1+scidLen]

	reservedVersion := quicReservedVersionA
	if clientVersion == reservedVersion {
		reservedVersion = quicReservedVersionB
	}

	out := make([]byte, 0, 1+4+1+len(scid)+1+len(dcid)+4)
	out = append(out, 0xc0, 0, 0, 0, 0, scidLenByte)
	out = append(out, scid...)
	out = append(out, dcidLenByte)
	out = append(out, dcid...)
	out = binary.BigEndian.AppendUint32(out, reservedVersion)
	return out, true
}

type http3DowngradePacketConn struct {
	pc          net.PacketConn
	active      func() bool
	onDowngrade func()
	synthCh     chan datagramPacket

	dlMu         sync.Mutex
	readDeadline time.Time
	kicked       bool
	closed       bool
	closeOnce    sync.Once
}

func newHTTP3DowngradePacketConn(pc net.PacketConn, queueSize int, active func() bool, onDowngrade func()) *http3DowngradePacketConn {
	if queueSize <= 0 {
		queueSize = defaultHTTP3SynthQueue
	}
	return &http3DowngradePacketConn{
		pc:          pc,
		active:      active,
		onDowngrade: onDowngrade,
		synthCh:     make(chan datagramPacket, queueSize),
	}
}

type synthEnqueueResult uint8

const (
	synthEnqueued synthEnqueueResult = iota
	synthQueueFull
	synthClosed
)

func (c *http3DowngradePacketConn) enqueueSynthetic(pkt datagramPacket) synthEnqueueResult {
	c.dlMu.Lock()
	defer c.dlMu.Unlock()
	if c.closed {
		return synthClosed
	}
	select {
	case c.synthCh <- pkt:
		c.kicked = true
		_ = c.pc.SetReadDeadline(time.Unix(1, 0))
		return synthEnqueued
	default:
		return synthQueueFull
	}
}

func (c *http3DowngradePacketConn) dequeueSynthetic() (datagramPacket, bool) {
	c.dlMu.Lock()
	defer c.dlMu.Unlock()
	select {
	case pkt := <-c.synthCh:
		if len(c.synthCh) == 0 && c.kicked && !c.closed {
			c.kicked = false
			_ = c.pc.SetReadDeadline(c.readDeadline)
		}
		return pkt, true
	default:
		return datagramPacket{}, false
	}
}

func (c *http3DowngradePacketConn) clearSpuriousKick() bool {
	c.dlMu.Lock()
	defer c.dlMu.Unlock()
	if c.closed || !c.kicked {
		return false
	}
	if len(c.synthCh) > 0 {
		return true
	}
	c.kicked = false
	_ = c.pc.SetReadDeadline(c.readDeadline)
	return c.readDeadline.IsZero() || time.Now().Before(c.readDeadline)
}

func (c *http3DowngradePacketConn) WriteTo(p []byte, addr net.Addr) (int, error) {
	if c.active != nil && c.active() {
		dest := M.SocksaddrFromNet(addr)
		if dest.Port == quicHTTP3Port {
			if reply, ok := buildQUICVersionNegotiation(p); ok {
				switch c.enqueueSynthetic(datagramPacket{
					data: reply,
					from: cloneRemoteAddr(addr, dest),
				}) {
				case synthClosed:
					return 0, net.ErrClosed
				case synthEnqueued:
					if c.onDowngrade != nil {
						c.onDowngrade()
					}
				case synthQueueFull:
				}
				return len(p), nil
			}
		}
	}
	return c.pc.WriteTo(p, addr)
}

func (c *http3DowngradePacketConn) ReadFrom(p []byte) (int, net.Addr, error) {
	for {
		if pkt, ok := c.dequeueSynthetic(); ok {
			return copy(p, pkt.data), pkt.from, nil
		}
		n, addr, err := c.pc.ReadFrom(p)
		if err == nil {
			return n, addr, nil
		}
		if pkt, ok := c.dequeueSynthetic(); ok {
			return copy(p, pkt.data), pkt.from, nil
		}
		if isNetTimeout(err) && c.clearSpuriousKick() {
			continue
		}
		return n, addr, err
	}
}

func (c *http3DowngradePacketConn) LocalAddr() net.Addr {
	return c.pc.LocalAddr()
}

func (c *http3DowngradePacketConn) SetDeadline(t time.Time) error {
	if err := c.SetReadDeadline(t); err != nil {
		return err
	}
	return c.pc.SetWriteDeadline(t)
}

func (c *http3DowngradePacketConn) SetReadDeadline(t time.Time) error {
	c.dlMu.Lock()
	defer c.dlMu.Unlock()
	c.readDeadline = t
	if c.closed {
		return net.ErrClosed
	}
	if c.kicked || len(c.synthCh) > 0 {
		return nil
	}
	return c.pc.SetReadDeadline(t)
}

func (c *http3DowngradePacketConn) SetWriteDeadline(t time.Time) error {
	return c.pc.SetWriteDeadline(t)
}

func (c *http3DowngradePacketConn) Close() error {
	var closeErr error
	c.closeOnce.Do(func() {
		c.dlMu.Lock()
		c.closed = true
		c.kicked = false
		for {
			select {
			case <-c.synthCh:
			default:
				goto drained
			}
		}
	drained:
		c.dlMu.Unlock()
		closeErr = c.pc.Close()
	})
	return closeErr
}

func isNetTimeout(err error) bool {
	if errors.Is(err, os.ErrDeadlineExceeded) {
		return true
	}
	var netErr net.Error
	return errors.As(err, &netErr) && netErr.Timeout()
}
