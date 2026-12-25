package libtsubasax

import (
	"math"
	"net"
	"net/netip"

	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/option"
	tun "github.com/sagernet/sing-tun"
)

const (
	InterfaceTypeWIFI     = int32(C.InterfaceTypeWIFI)
	InterfaceTypeCellular = int32(C.InterfaceTypeCellular)
	InterfaceTypeEthernet = int32(C.InterfaceTypeEthernet)
	InterfaceTypeOther    = int32(C.InterfaceTypeOther)
)

type StringIterator interface {
	Len() int32
	HasNext() bool
	Next() string
}

type RoutePrefix struct {
	address netip.Addr
	prefix  int
}

func (p *RoutePrefix) Address() string {
	return p.address.String()
}

func (p *RoutePrefix) Prefix() int32 {
	return clampInt32(p.prefix)
}

func (p *RoutePrefix) Mask() string {
	bits := 32
	if p.address.Is6() {
		bits = 128
	}
	return net.IP(net.CIDRMask(p.prefix, bits)).String()
}

func (p *RoutePrefix) String() string {
	return netip.PrefixFrom(p.address, p.prefix).String()
}

type RoutePrefixIterator interface {
	Len() int32
	HasNext() bool
	Next() *RoutePrefix
}

type TunOptions interface {
	GetInet4Address() RoutePrefixIterator
	GetInet6Address() RoutePrefixIterator
	GetDNSServerAddress() (StringIterator, error)
	GetMTU() int32
	GetAutoRoute() bool
	GetStrictRoute() bool
	GetInet4RouteAddress() RoutePrefixIterator
	GetInet6RouteAddress() RoutePrefixIterator
	GetInet4RouteExcludeAddress() RoutePrefixIterator
	GetInet6RouteExcludeAddress() RoutePrefixIterator
	GetInet4RouteRange() RoutePrefixIterator
	GetInet6RouteRange() RoutePrefixIterator
	GetIncludePackage() StringIterator
	GetExcludePackage() StringIterator
	IsHTTPProxyEnabled() bool
	GetHTTPProxyServer() string
	GetHTTPProxyServerPort() int32
}

type InterfaceUpdateListener interface {
	UpdateDefaultInterface(interfaceName string, interfaceIndex int32, isExpensive bool, isConstrained bool)
}

type NetworkInterface struct {
	Index     int32
	MTU       int32
	Name      string
	Addresses StringIterator
	Flags     int32
	Type      int32
	DNSServer StringIterator
	Gateway   StringIterator
	Metered   bool
}

type NetworkInterfaceIterator interface {
	Next() *NetworkInterface
	HasNext() bool
}

type PlatformInterface interface {
	UsePlatformAutoDetectInterfaceControl() bool
	AutoDetectInterfaceControl(fd int32) error
	OpenTun(options TunOptions) (int32, error)
	StartDefaultInterfaceMonitor(listener InterfaceUpdateListener) error
	CloseDefaultInterfaceMonitor(listener InterfaceUpdateListener) error
	GetInterfaces() (NetworkInterfaceIterator, error)
	UnderNetworkExtension() bool
	IncludeAllNetworks() bool
	ClearDNSCache()
	WriteLog(level int32, message string)
}

type stringSliceIterator struct {
	values []string
	index  int
}

func newStringIterator(values []string) StringIterator {
	return &stringSliceIterator{values: values}
}

func (i *stringSliceIterator) Len() int32 {
	return clampInt32(len(i.values))
}

func (i *stringSliceIterator) HasNext() bool {
	return i.index < len(i.values)
}

func (i *stringSliceIterator) Next() string {
	if i.index >= len(i.values) {
		return ""
	}
	v := i.values[i.index]
	i.index++
	return v
}

type routePrefixSliceIterator struct {
	values []*RoutePrefix
	index  int
}

func newRoutePrefixIterator(prefixes []netip.Prefix) RoutePrefixIterator {
	values := make([]*RoutePrefix, 0, len(prefixes))
	for _, prefix := range prefixes {
		values = append(values, &RoutePrefix{
			address: prefix.Addr(),
			prefix:  prefix.Bits(),
		})
	}
	return &routePrefixSliceIterator{values: values}
}

func (i *routePrefixSliceIterator) Len() int32 {
	return clampInt32(len(i.values))
}

func (i *routePrefixSliceIterator) HasNext() bool {
	return i.index < len(i.values)
}

func (i *routePrefixSliceIterator) Next() *RoutePrefix {
	if i.index >= len(i.values) {
		return nil
	}
	v := i.values[i.index]
	i.index++
	return v
}

func collectStrings(it StringIterator) []string {
	if it == nil {
		return nil
	}
	var out []string
	for it.HasNext() {
		out = append(out, it.Next())
	}
	return out
}

func clampInt32(v int) int32 {
	if v > math.MaxInt32 {
		return math.MaxInt32
	}
	if v < math.MinInt32 {
		return math.MinInt32
	}
	return int32(v)
}

func toInterfaceType(raw int32) C.InterfaceType {
	switch raw {
	case InterfaceTypeWIFI:
		return C.InterfaceTypeWIFI
	case InterfaceTypeCellular:
		return C.InterfaceTypeCellular
	case InterfaceTypeEthernet:
		return C.InterfaceTypeEthernet
	default:
		return C.InterfaceTypeOther
	}
}

func clampUint32ToInt32(v uint32) int32 {
	if v > math.MaxInt32 {
		return math.MaxInt32
	}
	return int32(v)
}

var _ TunOptions = (*tunOptionsWrapper)(nil)

type tunOptionsWrapper struct {
	*tun.Options
	routeRanges []netip.Prefix
	platform    option.TunPlatformOptions
}

func (o *tunOptionsWrapper) GetInet4Address() RoutePrefixIterator {
	return newRoutePrefixIterator(o.Inet4Address)
}

func (o *tunOptionsWrapper) GetInet6Address() RoutePrefixIterator {
	return newRoutePrefixIterator(o.Inet6Address)
}

func (o *tunOptionsWrapper) GetDNSServerAddress() (StringIterator, error) {
	servers, err := o.DNSServerAddress()
	if err != nil {
		return nil, err
	}
	out := make([]string, 0, len(servers))
	for _, s := range servers {
		out = append(out, s.String())
	}
	return newStringIterator(out), nil
}

func (o *tunOptionsWrapper) GetMTU() int32 {
	return clampUint32ToInt32(o.MTU)
}

func (o *tunOptionsWrapper) GetAutoRoute() bool {
	return o.AutoRoute
}

func (o *tunOptionsWrapper) GetStrictRoute() bool {
	return o.StrictRoute
}

func (o *tunOptionsWrapper) GetInet4RouteAddress() RoutePrefixIterator {
	return newRoutePrefixIterator(o.Inet4RouteAddress)
}

func (o *tunOptionsWrapper) GetInet6RouteAddress() RoutePrefixIterator {
	return newRoutePrefixIterator(o.Inet6RouteAddress)
}

func (o *tunOptionsWrapper) GetInet4RouteExcludeAddress() RoutePrefixIterator {
	return newRoutePrefixIterator(o.Inet4RouteExcludeAddress)
}

func (o *tunOptionsWrapper) GetInet6RouteExcludeAddress() RoutePrefixIterator {
	return newRoutePrefixIterator(o.Inet6RouteExcludeAddress)
}

func (o *tunOptionsWrapper) GetInet4RouteRange() RoutePrefixIterator {
	var out []netip.Prefix
	for _, p := range o.routeRanges {
		if p.Addr().Is4() {
			out = append(out, p)
		}
	}
	return newRoutePrefixIterator(out)
}

func (o *tunOptionsWrapper) GetInet6RouteRange() RoutePrefixIterator {
	var out []netip.Prefix
	for _, p := range o.routeRanges {
		if p.Addr().Is6() {
			out = append(out, p)
		}
	}
	return newRoutePrefixIterator(out)
}

func (o *tunOptionsWrapper) GetIncludePackage() StringIterator {
	return newStringIterator(o.IncludePackage)
}

func (o *tunOptionsWrapper) GetExcludePackage() StringIterator {
	return newStringIterator(o.ExcludePackage)
}

func (o *tunOptionsWrapper) IsHTTPProxyEnabled() bool {
	return o.platform.HTTPProxy != nil && o.platform.HTTPProxy.Enabled
}

func (o *tunOptionsWrapper) GetHTTPProxyServer() string {
	if o.platform.HTTPProxy == nil {
		return ""
	}
	return o.platform.HTTPProxy.Server
}

func (o *tunOptionsWrapper) GetHTTPProxyServerPort() int32 {
	if o.platform.HTTPProxy == nil {
		return 0
	}
	return int32(o.platform.HTTPProxy.ServerPort)
}
