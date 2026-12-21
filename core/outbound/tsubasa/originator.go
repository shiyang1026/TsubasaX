package tsubasa

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"sync"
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
	originatorNICID          tcpip.NICID = 1
	originatorQueueLen                   = 512
	originatorReadWait                   = 500 * time.Millisecond
	originatorResolveTimeout             = 5 * time.Second
)

type packetOriginator struct {
	stack    *stack.Stack
	ep       *channel.Endpoint
	resolver *net.Resolver
	dnsAddr  tcpip.FullAddress
	localV4  netip.Addr
	localV6  netip.Addr

	mu         sync.RWMutex
	closedFlag bool

	outCh  chan []byte
	closed chan struct{}
	once   sync.Once
	wg     sync.WaitGroup
}

func newPacketOriginator(mtu int, localV4, localV6, dnsResolver netip.Addr) (*packetOriginator, error) {
	if mtu < 576 || mtu > 65535 {
		return nil, fmt.Errorf("originator mtu %d out of range", mtu)
	}
	if !localV4.Is4() || localV4.IsUnspecified() || localV4.IsMulticast() {
		return nil, errors.New("originator requires a usable IPv4 address")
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
	ep := channel.New(originatorQueueLen, uint32(mtu), "")

	keep := false
	defer func() {
		if !keep {
			ep.Close()
			s.Destroy()
		}
	}()

	if tcpErr := s.CreateNIC(originatorNICID, ep); tcpErr != nil {
		return nil, fmt.Errorf("create gvisor nic: %s", tcpErr.String())
	}

	v4Bytes := localV4.As4()
	if tcpErr := s.AddProtocolAddress(originatorNICID, tcpip.ProtocolAddress{
		Protocol:          ipv4.ProtocolNumber,
		AddressWithPrefix: tcpip.AddrFromSlice(v4Bytes[:]).WithPrefix(),
	}, stack.AddressProperties{}); tcpErr != nil {
		return nil, fmt.Errorf("add gvisor ipv4 address: %s", tcpErr.String())
	}

	if localV6.IsValid() && localV6.Is6() {
		v6Bytes := localV6.As16()
		if tcpErr := s.AddProtocolAddress(originatorNICID, tcpip.ProtocolAddress{
			Protocol:          ipv6.ProtocolNumber,
			AddressWithPrefix: tcpip.AddrFromSlice(v6Bytes[:]).WithPrefix(),
		}, stack.AddressProperties{}); tcpErr != nil {
			return nil, fmt.Errorf("add gvisor ipv6 address: %s", tcpErr.String())
		}
	}

	s.SetRouteTable([]tcpip.Route{
		{Destination: header.IPv4EmptySubnet, NIC: originatorNICID},
		{Destination: header.IPv6EmptySubnet, NIC: originatorNICID},
	})

	o := &packetOriginator{
		stack:   s,
		ep:      ep,
		localV4: localV4,
		localV6: localV6,
		outCh:   make(chan []byte, originatorQueueLen),
		closed:  make(chan struct{}),
	}
	if dnsResolver.Is4() {
		da := dnsResolver.As4()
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

	keep = true
	return o, nil
}

func (o *packetOriginator) Start(ctx context.Context) {
	o.wg.Go(func() {
		for {
			pkb := o.ep.ReadContext(ctx)
			if pkb == nil {
				return
			}
			view := pkb.ToBuffer()
			pkt := view.Flatten()
			view.Release()
			pkb.DecRef()

			select {
			case o.outCh <- pkt:
			case <-o.closed:
				return
			case <-ctx.Done():
				return
			default:
			}
		}
	})
}

func (o *packetOriginator) ReadPacket() ([]byte, error) {
	select {
	case pkt := <-o.outCh:
		return pkt, nil
	case <-o.closed:
		return nil, net.ErrClosed
	default:
	}

	timer := time.NewTimer(originatorReadWait)
	defer timer.Stop()

	select {
	case pkt := <-o.outCh:
		return pkt, nil
	case <-o.closed:
		return nil, net.ErrClosed
	case <-timer.C:
		return nil, relay.ErrNoPacket
	}
}

func (o *packetOriginator) WritePacket(pkt []byte) error {
	if len(pkt) == 0 {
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
		o.mu.Unlock()

		o.ep.Close()
		o.wg.Wait()
		o.stack.Destroy()
	})
	return nil
}

func (o *packetOriginator) resolveAddr(ctx context.Context, dest M.Socksaddr) (netip.Addr, error) {
	if dest.IsIP() {
		return dest.Addr.Unmap(), nil
	}
	if dest.Fqdn == "" {
		return netip.Addr{}, errors.New("destination address is empty")
	}
	if o.resolver == nil {
		return netip.Addr{}, errors.New("no tunnel dns resolver configured for domain target")
	}
	ips, err := o.resolver.LookupNetIP(ctx, "ip4", dest.Fqdn)
	if err != nil {
		return netip.Addr{}, fmt.Errorf("resolve %s through tunnel: %w", dest.Fqdn, err)
	}
	if len(ips) == 0 {
		return netip.Addr{}, fmt.Errorf("resolve %s through tunnel: no A record", dest.Fqdn)
	}
	return ips[0].Unmap(), nil
}

func (o *packetOriginator) DialTCP(ctx context.Context, dest M.Socksaddr) (net.Conn, error) {
	ip, err := o.resolveAddr(ctx, dest)
	if err != nil {
		return nil, err
	}
	proto, full := fullAddress(ip, dest.Port)
	return gonet.DialContextTCP(ctx, o.stack, full, proto)
}

func (o *packetOriginator) DialUDP(ctx context.Context, dest M.Socksaddr) (net.Conn, error) {
	ip, err := o.resolveAddr(ctx, dest)
	if err != nil {
		return nil, err
	}
	proto, full := fullAddress(ip, dest.Port)
	return gonet.DialUDP(o.stack, nil, &full, proto)
}

func (o *packetOriginator) ListenPacket(dest M.Socksaddr) (net.PacketConn, error) {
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
