package netops

import (
	"context"
	"fmt"
	"net"
	"net/netip"
	"strings"
	"time"
)

const defaultResolveTimeout = 5 * time.Second

type SharedCDNMatch struct {
	Provider string
	Addr     netip.Addr
	Prefix   netip.Prefix
}

type sharedCDNRange struct {
	provider string
	prefix   netip.Prefix
}

// Official Cloudflare public edge CIDR blocks from https://www.cloudflare.com/ips-v4
// and https://www.cloudflare.com/ips-v6.
var sharedCDNRanges = []sharedCDNRange{
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("173.245.48.0/20")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("103.21.244.0/22")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("103.22.200.0/22")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("103.31.4.0/22")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("141.101.64.0/18")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("108.162.192.0/18")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("190.93.240.0/20")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("188.114.96.0/20")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("197.234.240.0/22")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("198.41.128.0/17")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("162.158.0.0/15")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("104.16.0.0/13")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("104.24.0.0/14")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("172.64.0.0/13")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("131.0.72.0/22")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("2400:cb00::/32")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("2606:4700::/32")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("2803:f800::/32")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("2405:b500::/32")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("2405:8100::/32")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("2a06:98c0::/29")},
	{provider: "Cloudflare", prefix: netip.MustParsePrefix("2c0f:f248::/32")},
}

func MatchSharedCDN(addr netip.Addr) (SharedCDNMatch, bool) {
	if !addr.IsValid() {
		return SharedCDNMatch{}, false
	}
	normalized := addr.Unmap().WithZone("")
	for _, entry := range sharedCDNRanges {
		if entry.prefix.Contains(normalized) {
			return SharedCDNMatch{
				Provider: entry.provider,
				Addr:     normalized,
				Prefix:   entry.prefix,
			}, true
		}
	}
	return SharedCDNMatch{}, false
}

func FindSharedCDN(addrs []netip.Addr) (SharedCDNMatch, bool) {
	for _, addr := range addrs {
		if match, ok := MatchSharedCDN(addr); ok {
			return match, true
		}
	}
	return SharedCDNMatch{}, false
}

func ResolveHostIPs(ctx context.Context, host string) ([]netip.Addr, error) {
	h := strings.TrimSpace(host)
	if strings.HasPrefix(h, "[") && strings.HasSuffix(h, "]") {
		h = h[1 : len(h)-1]
	}
	if addr, err := netip.ParseAddr(h); err == nil {
		return []netip.Addr{addr.Unmap().WithZone("")}, nil
	}
	resolveCtx, cancel := context.WithTimeout(ctx, defaultResolveTimeout)
	defer cancel()
	addrs, err := net.DefaultResolver.LookupNetIP(resolveCtx, "ip", h)
	if err != nil {
		return nil, err
	}
	out := make([]netip.Addr, 0, len(addrs))
	for _, addr := range addrs {
		if addr.IsValid() {
			out = append(out, addr.Unmap().WithZone(""))
		}
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("no IP addresses resolved for host %q", h)
	}
	return out, nil
}
