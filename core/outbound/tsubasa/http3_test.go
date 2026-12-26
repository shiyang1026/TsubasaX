package tsubasa

import (
	"encoding/binary"
	"net"
	"os"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	M "github.com/sagernet/sing/common/metadata"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func makeQUICInitial(firstByte byte, version uint32, dcid, scid []byte, totalLen int) []byte {
	buf := make([]byte, max(totalLen, 7+len(dcid)+len(scid)))
	buf[0] = firstByte
	binary.BigEndian.PutUint32(buf[1:5], version)
	buf[5] = byte(len(dcid))
	copy(buf[6:], dcid)
	buf[6+len(dcid)] = byte(len(scid))
	copy(buf[7+len(dcid):], scid)
	return buf[:totalLen]
}

func TestBuildQUICVersionNegotiation(t *testing.T) {
	dcid8 := []byte{1, 2, 3, 4, 5, 6, 7, 8}
	scid4 := []byte{0xa1, 0xa2, 0xa3, 0xa4}
	dcid20 := make([]byte, 20)
	scid20 := make([]byte, 20)
	for i := range 20 {
		dcid20[i] = byte(0x10 + i)
		scid20[i] = byte(0x80 + i)
	}

	validCases := []struct {
		name        string
		payload     []byte
		wantDCID    []byte // swapped from client SCID
		wantSCID    []byte // swapped from client DCID
		wantVersion uint32
	}{
		{
			name:        "QUIC v1 initial with 8-byte DCID and empty SCID",
			payload:     makeQUICInitial(0xc0, 0x00000001, dcid8, nil, 1200),
			wantDCID:    nil,
			wantSCID:    dcid8,
			wantVersion: quicReservedVersionA,
		},
		{
			name:        "QUIC v1 initial with 8-byte DCID and 4-byte SCID",
			payload:     makeQUICInitial(0xc3, 0x00000001, dcid8, scid4, 1280),
			wantDCID:    scid4,
			wantSCID:    dcid8,
			wantVersion: quicReservedVersionA,
		},
		{
			name:        "QUIC v2 initial with max 20-byte CIDs",
			payload:     makeQUICInitial(0xd1, 0x6b3343cf, dcid20, scid20, 1200),
			wantDCID:    scid20,
			wantSCID:    dcid20,
			wantVersion: quicReservedVersionA,
		},
		{
			name:        "client using reserved version A receives alternate reserved version B",
			payload:     makeQUICInitial(0xc0, quicReservedVersionA, dcid8, scid4, 1200),
			wantDCID:    scid4,
			wantSCID:    dcid8,
			wantVersion: quicReservedVersionB,
		},
	}

	for _, tc := range validCases {
		t.Run("valid/"+tc.name, func(t *testing.T) {
			reply, ok := buildQUICVersionNegotiation(tc.payload)
			require.True(t, ok)
			require.Equal(t, 11+len(tc.wantDCID)+len(tc.wantSCID), len(reply))

			assert.Equal(t, byte(0xc0), reply[0]&0xc0)
			assert.Equal(t, uint32(0), binary.BigEndian.Uint32(reply[1:5]))

			replyDCIDLen := int(reply[5])
			require.Equal(t, len(tc.wantDCID), replyDCIDLen)
			if len(tc.wantDCID) > 0 {
				assert.Equal(t, tc.wantDCID, reply[6:6+replyDCIDLen])
			}

			scidOff := 6 + replyDCIDLen
			replySCIDLen := int(reply[scidOff])
			require.Equal(t, len(tc.wantSCID), replySCIDLen)
			assert.Equal(t, tc.wantSCID, reply[scidOff+1:scidOff+1+replySCIDLen])

			verOff := scidOff + 1 + replySCIDLen
			ver := binary.BigEndian.Uint32(reply[verOff : verOff+4])
			assert.Equal(t, tc.wantVersion, ver)
			assert.Equal(t, uint32(0x0a0a0a0a), ver&0x0f0f0f0f)
			assert.NotEqual(t, binary.BigEndian.Uint32(tc.payload[1:5]), ver)
		})
	}

	invalidCases := []struct {
		name    string
		payload []byte
	}{
		{name: "empty", payload: nil},
		{name: "too short 1199 bytes", payload: makeQUICInitial(0xc0, 1, dcid8, scid4, 1199)},
		{name: "short header form", payload: makeQUICInitial(0x40, 1, dcid8, scid4, 1200)},
		{name: "fixed bit zero", payload: makeQUICInitial(0x80, 1, dcid8, scid4, 1200)},
		{name: "version zero", payload: makeQUICInitial(0xc0, 0, dcid8, scid4, 1200)},
		{name: "dcid length 7 below minimum", payload: makeQUICInitial(0xc0, 1, make([]byte, 7), scid4, 1200)},
		{name: "dcid length 21 above maximum", payload: makeQUICInitial(0xc0, 1, make([]byte, 21), scid4, 1200)},
		{name: "scid length 21 above maximum", payload: makeQUICInitial(0xc0, 1, dcid8, make([]byte, 21), 1200)},
	}

	for _, tc := range invalidCases {
		t.Run("invalid/"+tc.name, func(t *testing.T) {
			reply, ok := buildQUICVersionNegotiation(tc.payload)
			assert.False(t, ok)
			assert.Nil(t, reply)
		})
	}
}

func FuzzBuildQUICVersionNegotiation(f *testing.F) {
	dcid := []byte{1, 2, 3, 4, 5, 6, 7, 8}
	scid := []byte{9, 10, 11, 12}
	f.Add(makeQUICInitial(0xc0, 0x00000001, dcid, scid, 1200))
	f.Add(makeQUICInitial(0xc0, quicReservedVersionA, dcid, nil, 1200))
	f.Add(makeQUICInitial(0x40, 0x00000001, dcid, scid, 1200))
	f.Add([]byte{0xc0, 0, 0, 0, 1})

	f.Fuzz(func(t *testing.T, payload []byte) {
		reply, ok := buildQUICVersionNegotiation(payload)
		if !ok {
			if reply != nil {
				t.Fatalf("expected nil reply when ok=false, got len=%d", len(reply))
			}
			return
		}
		if len(payload) < quicMinInitialSize {
			t.Fatalf("accepted short payload len=%d", len(payload))
		}
		clientVer := binary.BigEndian.Uint32(payload[1:5])
		dcidLen := int(payload[5])
		scidLen := int(payload[6+dcidLen])
		wantLen := 11 + dcidLen + scidLen
		if len(reply) != wantLen {
			t.Fatalf("reply len=%d, want %d", len(reply), wantLen)
		}
		if reply[0]&0x80 == 0 {
			t.Fatalf("reply missing long header bit: 0x%02x", reply[0])
		}
		if binary.BigEndian.Uint32(reply[1:5]) != 0 {
			t.Fatalf("reply version must be 0")
		}
		if int(reply[5]) != scidLen {
			t.Fatalf("reply DCID len=%d, want client SCID len=%d", reply[5], scidLen)
		}
		replySCIDOff := 6 + scidLen
		if int(reply[replySCIDOff]) != dcidLen {
			t.Fatalf("reply SCID len=%d, want client DCID len=%d", reply[replySCIDOff], dcidLen)
		}
		ver := binary.BigEndian.Uint32(reply[replySCIDOff+1+dcidLen:])
		if ver&0x0f0f0f0f != 0x0a0a0a0a {
			t.Fatalf("reply version 0x%08x is not a reserved 0x?a?a?a?a version", ver)
		}
		if ver == clientVer {
			t.Fatalf("reply version 0x%08x must differ from client version", ver)
		}
	})
}

type http3StubPacketConn struct {
	mu       sync.Mutex
	writes   []datagramPacket
	recvCh   chan datagramPacket
	dlNotify chan struct{}
	deadline time.Time
	closedCh chan struct{}
	closed   bool
}

func newHTTP3StubPacketConn() *http3StubPacketConn {
	return &http3StubPacketConn{
		recvCh:   make(chan datagramPacket, 8),
		dlNotify: make(chan struct{}, 1),
		closedCh: make(chan struct{}),
	}
}

func (s *http3StubPacketConn) ReadFrom(p []byte) (int, net.Addr, error) {
	var timer *time.Timer
	defer func() {
		if timer != nil {
			timer.Stop()
		}
	}()
	for {
		select {
		case pkt := <-s.recvCh:
			return copy(p, pkt.data), pkt.from, nil
		case <-s.closedCh:
			return 0, nil, net.ErrClosed
		default:
		}
		s.mu.Lock()
		dl := s.deadline
		s.mu.Unlock()

		var timeoutCh <-chan time.Time
		if !dl.IsZero() {
			wait := time.Until(dl)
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
		case pkt := <-s.recvCh:
			return copy(p, pkt.data), pkt.from, nil
		case <-s.closedCh:
			return 0, nil, net.ErrClosed
		case <-timeoutCh:
			return 0, nil, os.ErrDeadlineExceeded
		case <-s.dlNotify:
			if timer != nil {
				timer.Stop()
			}
		}
	}
}

func (s *http3StubPacketConn) WriteTo(p []byte, addr net.Addr) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return 0, net.ErrClosed
	}
	s.writes = append(s.writes, datagramPacket{data: append([]byte(nil), p...), from: addr})
	return len(p), nil
}

func (s *http3StubPacketConn) writeCount() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.writes)
}

func (s *http3StubPacketConn) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.closed {
		s.closed = true
		close(s.closedCh)
	}
	return nil
}

func (s *http3StubPacketConn) LocalAddr() net.Addr {
	return &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 50000}
}
func (s *http3StubPacketConn) SetDeadline(t time.Time) error {
	return s.SetReadDeadline(t)
}
func (s *http3StubPacketConn) SetReadDeadline(t time.Time) error {
	s.mu.Lock()
	s.deadline = t
	s.mu.Unlock()
	select {
	case s.dlNotify <- struct{}{}:
	default:
	}
	return nil
}
func (s *http3StubPacketConn) SetWriteDeadline(time.Time) error { return nil }

func TestHTTP3DowngradePacketConnBehavior(t *testing.T) {
	dcid := []byte{1, 2, 3, 4, 5, 6, 7, 8}
	scid := []byte{0xaa, 0xbb, 0xcc, 0xdd}
	initial := makeQUICInitial(0xc0, 0x00000001, dcid, scid, 1200)

	t.Run("wakes blocked ReadFrom with Version Negotiation on UDP 443", func(t *testing.T) {
		base := newHTTP3StubPacketConn()
		var active atomic.Bool
		active.Store(true)
		var count atomic.Uint64

		pc := newHTTP3DowngradePacketConn(base, 4, active.Load, func() { count.Add(1) })
		defer pc.Close()

		type readResult struct {
			data []byte
			from net.Addr
			err  error
		}
		readDone := make(chan readResult, 1)
		go func() {
			buf := make([]byte, 256)
			n, from, err := pc.ReadFrom(buf)
			readDone <- readResult{data: append([]byte(nil), buf[:n]...), from: from, err: err}
		}()

		// Give ReadFrom a moment to block inside base.ReadFrom.
		time.Sleep(15 * time.Millisecond)

		target := &net.UDPAddr{IP: net.IPv4(198, 51, 100, 42), Port: 443}
		n, err := pc.WriteTo(initial, target)
		require.NoError(t, err)
		assert.Equal(t, len(initial), n)
		assert.Equal(t, 0, base.writeCount(), "downgraded QUIC Initial must not be forwarded upstream")
		assert.Equal(t, uint64(1), count.Load())

		select {
		case res := <-readDone:
			require.NoError(t, res.err)
			assert.Equal(t, "198.51.100.42:443", res.from.String())
			assert.Equal(t, uint32(0), binary.BigEndian.Uint32(res.data[1:5]))
			assert.Equal(t, scid, res.data[6:10])
			assert.Equal(t, dcid, res.data[11:19])
		case <-time.After(2 * time.Second):
			t.Fatal("ReadFrom did not wake up for synthetic Version Negotiation reply")
		}

		// Real caller read deadline still works after synthetic packet drains.
		require.NoError(t, pc.SetReadDeadline(time.Now().Add(40*time.Millisecond)))
		buf := make([]byte, 256)
		_, _, err = pc.ReadFrom(buf)
		require.ErrorIs(t, err, os.ErrDeadlineExceeded)
	})

	t.Run("passes through non-443, non-QUIC, and inactive sessions", func(t *testing.T) {
		base := newHTTP3StubPacketConn()
		var active atomic.Bool
		active.Store(true)
		var count atomic.Uint64

		pc := newHTTP3DowngradePacketConn(base, 4, active.Load, func() { count.Add(1) })
		defer pc.Close()

		// Non-443 port passes through.
		_, err := pc.WriteTo(initial, M.ParseSocksaddr("198.51.100.42:8443"))
		require.NoError(t, err)
		// Non-QUIC payload to 443 passes through.
		_, err = pc.WriteTo([]byte("short-udp-payload"), &net.UDPAddr{IP: net.IPv4(198, 51, 100, 42), Port: 443})
		require.NoError(t, err)
		// Inactive (e.g. Streams unavailable) passes through even on 443 QUIC Initial.
		active.Store(false)
		_, err = pc.WriteTo(initial, &net.UDPAddr{IP: net.IPv4(198, 51, 100, 42), Port: 443})
		require.NoError(t, err)

		assert.Equal(t, 3, base.writeCount())
		assert.Equal(t, uint64(0), count.Load())
	})

	t.Run("does not increment downgrade counter when synthetic queue is full", func(t *testing.T) {
		base := newHTTP3StubPacketConn()
		var count atomic.Uint64
		pc := newHTTP3DowngradePacketConn(base, 2, func() bool { return true }, func() { count.Add(1) })
		defer pc.Close()

		target := &net.UDPAddr{IP: net.IPv4(198, 51, 100, 42), Port: 443}
		for range 5 {
			n, err := pc.WriteTo(initial, target)
			require.NoError(t, err)
			assert.Equal(t, len(initial), n)
		}
		assert.Equal(t, uint64(2), count.Load(), "only queued replies may increment downgrade count")
		assert.Equal(t, 0, base.writeCount())
	})

	t.Run("rejects WriteTo after Close", func(t *testing.T) {
		base := newHTTP3StubPacketConn()
		pc := newHTTP3DowngradePacketConn(base, 4, func() bool { return true }, nil)
		require.NoError(t, pc.Close())
		_, err := pc.WriteTo(initial, &net.UDPAddr{IP: net.IPv4(198, 51, 100, 42), Port: 443})
		require.ErrorIs(t, err, net.ErrClosed)
	})
}
