package netops_test

import (
	"context"
	"net/netip"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/server/internal/node/netops"
)

func TestMatchSharedCDN(t *testing.T) {
	tests := []struct {
		name     string
		addr     netip.Addr
		wantHit  bool
		wantProv string
		wantCIDR string
	}{
		{
			name:     "cloudflare ipv4 104.16/13",
			addr:     netip.MustParseAddr("104.16.132.229"),
			wantHit:  true,
			wantProv: "Cloudflare",
			wantCIDR: "104.16.0.0/13",
		},
		{
			name:     "cloudflare ipv4 172.64/13",
			addr:     netip.MustParseAddr("172.67.182.10"),
			wantHit:  true,
			wantProv: "Cloudflare",
			wantCIDR: "172.64.0.0/13",
		},
		{
			name:     "cloudflare ipv4-mapped ipv6",
			addr:     netip.MustParseAddr("::ffff:104.24.10.5"),
			wantHit:  true,
			wantProv: "Cloudflare",
			wantCIDR: "104.24.0.0/14",
		},
		{
			name:     "cloudflare ipv6 2606:4700::/32",
			addr:     netip.MustParseAddr("2606:4700:3030::6815:1001"),
			wantHit:  true,
			wantProv: "Cloudflare",
			wantCIDR: "2606:4700::/32",
		},
		{
			name:     "cloudflare ipv6 with zone",
			addr:     netip.MustParseAddr("2606:4700::1%eth0"),
			wantHit:  true,
			wantProv: "Cloudflare",
			wantCIDR: "2606:4700::/32",
		},
		{
			name:    "non-cdn public ipv4",
			addr:    netip.MustParseAddr("203.0.113.10"),
			wantHit: false,
		},
		{
			name:    "loopback ipv4",
			addr:    netip.MustParseAddr("127.0.0.1"),
			wantHit: false,
		},
		{
			name:    "non-cdn public ipv6",
			addr:    netip.MustParseAddr("2001:db8::1"),
			wantHit: false,
		},
		{
			name:    "invalid zero addr",
			addr:    netip.Addr{},
			wantHit: false,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			match, ok := netops.MatchSharedCDN(tc.addr)
			assert.Equal(t, tc.wantHit, ok)
			if tc.wantHit {
				assert.Equal(t, tc.wantProv, match.Provider)
				assert.Equal(t, tc.wantCIDR, match.Prefix.String())
				assert.Equal(t, tc.addr.Unmap().WithZone(""), match.Addr)
			}
		})
	}
}

func TestFindSharedCDNAndResolveLiteralHostIPs(t *testing.T) {
	match, ok := netops.FindSharedCDN([]netip.Addr{
		netip.MustParseAddr("203.0.113.10"),
		netip.MustParseAddr("162.159.135.42"),
	})
	require.True(t, ok)
	assert.Equal(t, "Cloudflare", match.Provider)
	assert.Equal(t, "162.159.135.42", match.Addr.String())

	_, ok = netops.FindSharedCDN([]netip.Addr{
		netip.MustParseAddr("203.0.113.10"),
		netip.MustParseAddr("2001:db8::2"),
	})
	assert.False(t, ok)

	addrs, err := netops.ResolveHostIPs(context.Background(), "104.16.1.1")
	require.NoError(t, err)
	assert.Equal(t, []netip.Addr{netip.MustParseAddr("104.16.1.1")}, addrs)

	addrs6, err := netops.ResolveHostIPs(context.Background(), "[2606:4700::1%eth0]")
	require.NoError(t, err)
	assert.Equal(t, []netip.Addr{netip.MustParseAddr("2606:4700::1")}, addrs6)
}
