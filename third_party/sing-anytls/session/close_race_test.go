package session

import (
	"context"
	"io"
	"net"
	"sync"
	"testing"
	"time"

	"github.com/anytls/sing-anytls/padding"
	"github.com/sagernet/sing/common/atomic"
	"github.com/sagernet/sing/common/logger"
)

func TestStreamWriteDuringSessionClose(t *testing.T) {
	for range 30 {
		cli, srv := chanPipe()
		pad := newTestPad()
		serverSess := NewServerSession(srv, func(stream *Stream) {
			go func() {
				_, _ = io.Copy(io.Discard, stream)
			}()
		}, pad, logger.NOP())
		go serverSess.Run()

		clientSess := NewClient(context.Background(), logger.NOP(), func(ctx context.Context) (net.Conn, error) {
			return cli, nil
		}, pad, 0, 0, 0)
		stream, err := clientSess.CreateStream(context.Background())
		if err != nil {
			t.Fatalf("CreateStream: %v", err)
		}
		writeDone := make(chan struct{})
		readDone := make(chan struct{})
		go func() {
			defer close(writeDone)
			buf := make([]byte, 512)
			for {
				if _, err := stream.Write(buf); err != nil {
					return
				}
			}
		}()
		go func() {
			defer close(readDone)
			buf := make([]byte, 64)
			for {
				if _, err := stream.Read(buf); err != nil {
					return
				}
			}
		}()
		time.Sleep(time.Millisecond)
		_ = srv.Close()
		select {
		case <-writeDone:
		case <-time.After(5 * time.Second):
			t.Fatal("writer did not observe the closed session")
		}
		select {
		case <-readDone:
		case <-time.After(5 * time.Second):
			t.Fatal("reader did not observe the closed session")
		}
		_ = clientSess.Close()
		_ = serverSess.Close()
	}
}

func TestStreamWriteDuringRemoteFIN(t *testing.T) {
	for range 30 {
		cli, srv := chanPipe()
		pad := newTestPad()
		writerDone := make(chan struct{})
		serverSess := NewServerSession(srv, func(stream *Stream) {
			if stream.id != 1 {
				_ = stream.HandshakeSuccess()
				_, _ = io.Copy(io.Discard, stream)
				return
			}
			defer close(writerDone)
			var trigger [2]byte
			if _, err := io.ReadFull(stream, trigger[:]); err != nil {
				return
			}
			_ = stream.HandshakeSuccess()
			buf := make([]byte, 256)
			for {
				if _, err := stream.Write(buf); err != nil {
					return
				}
			}
		}, pad, logger.NOP())
		go serverSess.Run()

		clientSess := NewClient(context.Background(), logger.NOP(), func(ctx context.Context) (net.Conn, error) {
			return cli, nil
		}, pad, 0, 0, 0)
		stream, err := clientSess.CreateStream(context.Background())
		if err != nil {
			t.Fatalf("CreateStream: %v", err)
		}
		// Flush Session's initial buffered cmdSettings + cmdSYN frame.
		if _, err = stream.Write([]byte("go")); err != nil {
			t.Fatalf("stream.Write: %v", err)
		}
		first := make([]byte, 16)
		if _, err = io.ReadFull(stream, first); err != nil {
			t.Fatalf("io.ReadFull: %v", err)
		}
		// Close while server handler is actively writing in a loop so server recvLoop
		// processes cmdFIN -> closeLocally concurrently with Stream.Write.
		_ = stream.Close()
		select {
		case <-writerDone:
		case <-time.After(5 * time.Second):
			t.Fatal("server writer did not observe remote FIN")
		}
		// Open a second stream on the pooled session to exercise sid >= 2 peerVersion sync.
		stream2, err := clientSess.CreateStream(context.Background())
		if err == nil {
			_ = stream2.Close()
		}
		_ = clientSess.Close()
		_ = serverSess.Close()
	}
}

func TestCreateStreamDuringSessionClose(t *testing.T) {
	for range 30 {
		pad := newTestPad()
		var (
			mu       sync.Mutex
			servers  []*Session
			srvConns []*chanConn
		)
		clientSess := NewClient(context.Background(), logger.NOP(), func(ctx context.Context) (net.Conn, error) {
			cli, srv := chanPipe()
			serverSess := NewServerSession(srv, func(stream *Stream) {
				go func() {
					_, _ = io.Copy(io.Discard, stream)
				}()
			}, pad, logger.NOP())
			mu.Lock()
			servers = append(servers, serverSess)
			srvConns = append(srvConns, srv)
			mu.Unlock()
			go serverSess.Run()
			return cli, nil
		}, pad, 0, 0, 0)

		var wg sync.WaitGroup
		for range 4 {
			wg.Add(1)
			go func() {
				defer wg.Done()
				if st, err := clientSess.CreateStream(context.Background()); err == nil {
					_ = st.Close()
				}
			}()
		}
		time.Sleep(time.Millisecond)
		mu.Lock()
		connsSnapshot := append([]*chanConn(nil), srvConns...)
		mu.Unlock()
		for _, srv := range connsSnapshot {
			_ = srv.Close()
		}
		_ = clientSess.Close()
		wg.Wait()

		mu.Lock()
		serversSnapshot := append([]*Session(nil), servers...)
		connsSnapshot = append([]*chanConn(nil), srvConns...)
		mu.Unlock()
		for _, srv := range connsSnapshot {
			_ = srv.Close()
		}
		for _, s := range serversSnapshot {
			_ = s.Close()
		}
	}
}

func newTestPad() *atomic.TypedValue[*padding.PaddingFactory] {
	var pad atomic.TypedValue[*padding.PaddingFactory]
	padding.UpdatePaddingScheme(padding.DefaultPaddingScheme, &pad)
	return &pad
}

type chanConn struct {
	readMu    sync.Mutex
	in, out   chan []byte
	pending   []byte
	closed    chan struct{}
	peer      *chanConn
	closeOnce sync.Once
}

func chanPipe() (*chanConn, *chanConn) {
	a2b, b2a := make(chan []byte, 1024), make(chan []byte, 1024)
	a := &chanConn{in: b2a, out: a2b, closed: make(chan struct{})}
	b := &chanConn{in: a2b, out: b2a, closed: make(chan struct{})}
	a.peer, b.peer = b, a
	return a, b
}

func (c *chanConn) Read(p []byte) (int, error) {
	c.readMu.Lock()
	defer c.readMu.Unlock()
	if len(c.pending) == 0 {
		select {
		case b := <-c.in:
			c.pending = b
		case <-c.closed:
			return 0, io.EOF
		case <-c.peer.closed:
			return 0, io.EOF
		}
	}
	n := copy(p, c.pending)
	c.pending = c.pending[n:]
	return n, nil
}

func (c *chanConn) Write(p []byte) (int, error) {
	select {
	case <-c.closed:
		return 0, io.ErrClosedPipe
	case <-c.peer.closed:
		return 0, io.ErrClosedPipe
	case c.out <- append([]byte(nil), p...):
		return len(p), nil
	}
}

func (c *chanConn) Close() error                       { c.closeOnce.Do(func() { close(c.closed) }); return nil }
func (c *chanConn) LocalAddr() net.Addr                { return &net.TCPAddr{} }
func (c *chanConn) RemoteAddr() net.Addr               { return &net.TCPAddr{} }
func (c *chanConn) SetDeadline(t time.Time) error      { return nil }
func (c *chanConn) SetReadDeadline(t time.Time) error  { return nil }
func (c *chanConn) SetWriteDeadline(t time.Time) error { return nil }
