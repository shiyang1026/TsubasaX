package tsubasa

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"time"

	"github.com/AFK-in-RL/tsubasa/relay"
	"github.com/sagernet/gvisor/pkg/buffer"
	"github.com/sagernet/gvisor/pkg/tcpip"
	"github.com/sagernet/gvisor/pkg/tcpip/adapters/gonet"
	"github.com/sagernet/gvisor/pkg/tcpip/header"
	"github.com/sagernet/gvisor/pkg/tcpip/link/channel"
	"github.com/sagernet/gvisor/pkg/tcpip/network/ipv4"
	"github.com/sagernet/gvisor/pkg/tcpip/network/ipv6"
	"github.com/sagernet/gvisor/pkg/tcpip/stack"
	"github.com/sagernet/gvisor/pkg/tcpip/transport/tcp"
	"github.com/sagernet/gvisor/pkg/tcpip/transport/udp"
	M "github.com/sagernet/sing/common/metadata"
)

const (
	originatorNICID               tcpip.NICID = 1
	originatorQueueLen                        = 512
	lowMemOriginatorQueueLen                  = 64
	lowMemOriginatorTCPBufDefault             = 32 << 10
	lowMemOriginatorTCPBufMax                 = 128 << 10
	originatorResolveTimeout                  = 5 * time.Second
)

var (
	_                      relay.ReadWaker = (*packetOriginator)(nil)
	errEmptyDestination                    = errors.New("destination address is empty")
	errNoTunnelDNSResolver                 = errors.New("no tunnel dns resolver configured for domain target")
	errNoTunnelARecord                     = errors.New("no A record")
)

type packetOriginator struct {
	mtu         uint32
	localV4     netip.Addr
	localV6     netip.Addr
	dnsResolver netip.Addr
	lowMemory   bool

	mu         sync.RWMutex
	stack      *stack.Stack
	ep         *channel.Endpoint
	notifyHdl  *channel.NotificationHandle
	resolver   *net.Resolver
	dnsAddr    tcpip.FullAddress
	closedFlag bool

	started   atomic.Bool
	startedCh chan struct{}
	notifyCh  chan struct{}
	wakeCh    chan struct{}
	ctxDone   <-chan struct{}
	closed    chan struct{}
	once      sync.Once
}

func newPacketOriginator(ctxDone <-chan struct{}, mtu int, localV4, localV6, dnsResolver netip.Addr, lowMemory bool) (*packetOriginator, error) {
	if mtu < 576 || mtu > 65535 {
		return nil, fmt.Errorf("originator mtu %d out of range", mtu)
	}
	if !localV4.Is4() || localV4.IsUnspecified() || localV4.IsMulticast() {
		return nil, errors.New("originator requires a usable IPv4 address")
	}
	return &packetOriginator{
		mtu:         uint32(mtu),
		localV4:     localV4,
		localV6:     localV6,
		dnsResolver: dnsResolver,
		lowMemory:   lowMemory,
		startedCh:   make(chan struct{}),
		notifyCh:    make(chan struct{}, 1),
		wakeCh:      make(chan struct{}, 1),
		ctxDone:     ctxDone,
		closed:      make(chan struct{}),
	}, nil
}

func (o *packetOriginator) Initialized() bool {
	return o.started.Load()
}

func (o *packetOriginator) WakeRead() {
	select {
	case o.wakeCh <- struct{}{}:
	default:
	}
}

func (o *packetOriginator) WriteNotify() {
	select {
	case o.notifyCh <- struct{}{}:
	default:
	}
}

// ensureStarted lazily builds the inner gVisor netstack on first packet-path dial
// so Streams BBR sessions avoid allocating a redundant TCP/IP stack and packet queue.
func (o *packetOriginator) ensureStarted() error {
	if o.started.Load() {
		o.mu.RLock()
		closed := o.closedFlag
		o.mu.RUnlock()
		if closed {
			return net.ErrClosed
		}
		return nil
	}

	o.mu.Lock()
	defer o.mu.Unlock()
	if o.closedFlag {
		return net.ErrClosed
	}
	if o.started.Load() {
		return nil
	}

	queueLen := originatorQueueLen
	if o.lowMemory {
		queueLen = lowMemOriginatorQueueLen
	}

	s := stack.New(stack.Options{
		NetworkProtocols: []stack.NetworkProtocolFactory{
			ipv4.NewProtocol,
			ipv6.NewProtocol,
		},
		TransportProtocols: []stack.TransportProtocolFactory{
			tcp.NewProtocol,
			udp.NewProtocol,
		},
	})
	ep := channel.New(queueLen, o.mtu, "")

	keep := false
	defer func() {
		if !keep {
			ep.Close()
			s.Destroy()
		}
	}()

	if tcpErr := s.CreateNIC(originatorNICID, ep); tcpErr != nil {
		return fmt.Errorf("create gvisor nic: %s", tcpErr.String())
	}

	v4Bytes := o.localV4.As4()
	if tcpErr := s.AddProtocolAddress(originatorNICID, tcpip.ProtocolAddress{
		Protocol:          ipv4.ProtocolNumber,
		AddressWithPrefix: tcpip.AddrFromSlice(v4Bytes[:]).WithPrefix(),
	}, stack.AddressProperties{}); tcpErr != nil {
		return fmt.Errorf("add gvisor ipv4 address: %s", tcpErr.String())
	}

	if o.localV6.IsValid() && o.localV6.Is6() {
		v6Bytes := o.localV6.As16()
		if tcpErr := s.AddProtocolAddress(originatorNICID, tcpip.ProtocolAddress{
			Protocol:          ipv6.ProtocolNumber,
			AddressWithPrefix: tcpip.AddrFromSlice(v6Bytes[:]).WithPrefix(),
		}, stack.AddressProperties{}); tcpErr != nil {
			return fmt.Errorf("add gvisor ipv6 address: %s", tcpErr.String())
		}
	}

	s.SetRouteTable([]tcpip.Route{
		{Destination: header.IPv4EmptySubnet, NIC: originatorNICID},
		{Destination: header.IPv6EmptySubnet, NIC: originatorNICID},
	})

	if o.lowMemory {
		sOpt := tcpip.TCPSACKEnabled(true)
		_ = s.SetTransportProtocolOption(tcp.ProtocolNumber, &sOpt)
		mOpt := tcpip.TCPModerateReceiveBufferOption(true)
		_ = s.SetTransportProtocolOption(tcp.ProtocolNumber, &mOpt)
		rxOpt := tcpip.TCPReceiveBufferSizeRangeOption{
			Min:     tcp.MinBufferSize,
			Default: lowMemOriginatorTCPBufDefault,
			Max:     lowMemOriginatorTCPBufMax,
		}
		if tcpErr := s.SetTransportProtocolOption(tcp.ProtocolNumber, &rxOpt); tcpErr != nil {
			return fmt.Errorf("configure gvisor tcp receive buffer: %s", tcpErr.String())
		}
		txOpt := tcpip.TCPSendBufferSizeRangeOption{
			Min:     tcp.MinBufferSize,
			Default: lowMemOriginatorTCPBufDefault,
			Max:     lowMemOriginatorTCPBufMax,
		}
		if tcpErr := s.SetTransportProtocolOption(tcp.ProtocolNumber, &txOpt); tcpErr != nil {
			return fmt.Errorf("configure gvisor tcp send buffer: %s", tcpErr.String())
		}
	}

	o.stack = s
	o.ep = ep
	o.notifyHdl = ep.AddNotify(o)
	if o.dnsResolver.Is4() {
		da := o.dnsResolver.As4()
		o.dnsAddr = tcpip.FullAddress{
			NIC:  originatorNICID,
			Addr: tcpip.AddrFromSlice(da[:]),
			Port: 53,
		}
		o.resolver = &net.Resolver{
			PreferGo: true,
			Dial:     o.dialDNS,
		}
	}

	o.started.Store(true)
	close(o.startedCh)
	keep = true
	return nil
}

func (o *packetOriginator) tryReadPacket() ([]byte, bool) {
	o.mu.RLock()
	if o.closedFlag || o.ep == nil {
		o.mu.RUnlock()
		return nil, false
	}
	pkb := o.ep.Read()
	o.mu.RUnlock()
	if pkb == nil {
		return nil, false
	}
	view := pkb.ToBuffer()
	pkt := view.Flatten()
	view.Release()
	pkb.DecRef()
	return pkt, true
}

func (o *packetOriginator) ReadPacket() ([]byte, error) {
	select {
	case <-o.closed:
		return nil, net.ErrClosed
	case <-o.ctxDone:
		return nil, relay.ErrNoPacket
	default:
	}

	if o.started.Load() {
		if pkt, ok := o.tryReadPacket(); ok {
			return pkt, nil
		}
	}

	for {
		if !o.started.Load() {
			select {
			case <-o.closed:
				return nil, net.ErrClosed
			case <-o.ctxDone:
				return nil, relay.ErrNoPacket
			case <-o.wakeCh:
				return nil, relay.ErrNoPacket
			case <-o.startedCh:
			}
		}

		if pkt, ok := o.tryReadPacket(); ok {
			return pkt, nil
		}

		select {
		case <-o.notifyCh:
			if pkt, ok := o.tryReadPacket(); ok {
				return pkt, nil
			}
		case <-o.closed:
			return nil, net.ErrClosed
		case <-o.ctxDone:
			return nil, relay.ErrNoPacket
		case <-o.wakeCh:
			return nil, relay.ErrNoPacket
		}
	}
}

func (o *packetOriginator) WritePacket(pkt []byte) error {
	if len(pkt) == 0 || !o.started.Load() {
		return nil
	}
	var proto tcpip.NetworkProtocolNumber
	switch pkt[0] >> 4 {
	case 4:
		proto = header.IPv4ProtocolNumber
	case 6:
		proto = header.IPv6ProtocolNumber
	default:
		return nil
	}

	// Hold RLock across InjectInbound so Close's write lock waits for all active
	// deliveries to finish before tearing down the channel endpoint and gVisor stack.
	o.mu.RLock()
	defer o.mu.RUnlock()
	if o.closedFlag {
		return net.ErrClosed
	}
	if o.ep == nil {
		return nil
	}

	pkb := stack.NewPacketBuffer(stack.PacketBufferOptions{
		Payload: buffer.MakeWithData(pkt),
	})
	o.ep.InjectInbound(proto, pkb)
	pkb.DecRef()
	return nil
}

func (o *packetOriginator) Close() error {
	o.once.Do(func() {
		o.mu.Lock()
		o.closedFlag = true
		close(o.closed)
		ep := o.ep
		hdl := o.notifyHdl
		s := o.stack
		o.ep = nil
		o.notifyHdl = nil
		o.mu.Unlock()

		if ep != nil {
			if hdl != nil {
				ep.RemoveNotify(hdl)
			}
			ep.Close()
		}
		if s != nil {
			s.Destroy()
		}
	})
	return nil
}

func (o *packetOriginator) resolveAddr(ctx context.Context, dest M.Socksaddr) (netip.Addr, error) {
	if dest.IsIP() {
		return dest.Addr.Unmap(), nil
	}
	if dest.Fqdn == "" {
		return netip.Addr{}, errEmptyDestination
	}
	if err := o.ensureStarted(); err != nil {
		return netip.Addr{}, err
	}
	if o.resolver == nil {
		return netip.Addr{}, errNoTunnelDNSResolver
	}
	ips, err := o.resolver.LookupNetIP(ctx, "ip4", dest.Fqdn)
	if err != nil {
		return netip.Addr{}, fmt.Errorf("resolve %s through tunnel: %w", dest.Fqdn, err)
	}
	if len(ips) == 0 {
		return netip.Addr{}, fmt.Errorf("resolve %s through tunnel: %w", dest.Fqdn, errNoTunnelARecord)
	}
	return ips[0].Unmap(), nil
}

func (o *packetOriginator) DialTCP(ctx context.Context, dest M.Socksaddr) (net.Conn, error) {
	if err := o.ensureStarted(); err != nil {
		return nil, err
	}
	ip, err := o.resolveAddr(ctx, dest)
	if err != nil {
		return nil, err
	}
	proto, full := fullAddress(ip, dest.Port)
	return gonet.DialContextTCP(ctx, o.stack, full, proto)
}

func (o *packetOriginator) DialUDP(ctx context.Context, dest M.Socksaddr) (net.Conn, error) {
	if err := o.ensureStarted(); err != nil {
		return nil, err
	}
	ip, err := o.resolveAddr(ctx, dest)
	if err != nil {
		return nil, err
	}
	proto, full := fullAddress(ip, dest.Port)
	return gonet.DialUDP(o.stack, nil, &full, proto)
}

func (o *packetOriginator) ListenPacket(dest M.Socksaddr) (net.PacketConn, error) {
	if err := o.ensureStarted(); err != nil {
		return nil, err
	}
	proto := ipv4.ProtocolNumber
	localAddr := o.localV4
	if dest.IsIP() && dest.Addr.Unmap().Is6() && o.localV6.IsValid() {
		proto = ipv6.ProtocolNumber
		localAddr = o.localV6
	}
	local := tcpip.FullAddress{
		NIC:  originatorNICID,
		Addr: tcpip.AddrFromSlice(localAddr.AsSlice()),
	}
	conn, err := gonet.DialUDP(o.stack, &local, nil, proto)
	if err != nil {
		return nil, err
	}
	return &originatorPacketConn{
		UDPConn:    conn,
		originator: o,
	}, nil
}

func (o *packetOriginator) dialDNS(ctx context.Context, network, _ string) (net.Conn, error) {
	dst := o.dnsAddr
	switch network {
	case "udp", "udp4":
		return gonet.DialUDP(o.stack, nil, &dst, ipv4.ProtocolNumber)
	case "tcp", "tcp4":
		return gonet.DialContextTCP(ctx, o.stack, dst, ipv4.ProtocolNumber)
	default:
		return nil, fmt.Errorf("unsupported dns network %q", network)
	}
}

func fullAddress(ip netip.Addr, port uint16) (tcpip.NetworkProtocolNumber, tcpip.FullAddress) {
	if ip.Is4() {
		b := ip.As4()
		return ipv4.ProtocolNumber, tcpip.FullAddress{
			NIC:  originatorNICID,
			Addr: tcpip.AddrFromSlice(b[:]),
			Port: port,
		}
	}
	b := ip.As16()
	return ipv6.ProtocolNumber, tcpip.FullAddress{
		NIC:  originatorNICID,
		Addr: tcpip.AddrFromSlice(b[:]),
		Port: port,
	}
}

type originatorPacketConn struct {
	*gonet.UDPConn
	originator *packetOriginator
}

func (c *originatorPacketConn) WriteTo(p []byte, addr net.Addr) (int, error) {
	udpAddr, ok := addr.(*net.UDPAddr)
	if !ok {
		dest := M.SocksaddrFromNet(addr)
		var ip netip.Addr
		if dest.IsIP() {
			ip = dest.Addr.Unmap()
		} else {
			resolveCtx, cancel := context.WithTimeout(context.Background(), originatorResolveTimeout)
			done := make(chan struct{})
			go func() {
				select {
				case <-c.originator.closed:
					cancel()
				case <-done:
				}
			}()
			var err error
			ip, err = c.originator.resolveAddr(resolveCtx, dest)
			close(done)
			cancel()
			if err != nil {
				return 0, err
			}
		}
		udpAddr = &net.UDPAddr{
			IP:   ip.AsSlice(),
			Port: int(dest.Port),
		}
	}
	return c.UDPConn.WriteTo(p, udpAddr)
}
