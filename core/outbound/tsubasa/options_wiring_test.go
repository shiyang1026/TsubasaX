package tsubasa

import (
	"encoding/hex"
	"net/netip"
	"testing"

	"github.com/AFK-in-RL/tsubasa/crypto"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestResolveOptionsWiresV312RelayCapabilities(t *testing.T) {
	pskBytes := make([]byte, crypto.PSKSize)
	for i := range pskBytes {
		pskBytes[i] = byte(i + 7)
	}
	pskHex := hex.EncodeToString(pskBytes)

	t.Run("wires also, max_rate, rests default on look=quic, and http3_downgrade default true", func(t *testing.T) {
		lowMemoryTestOverride.Store(-1)
		defer lowMemoryTestOverride.Store(0)

		rc, warnings, err := resolveOptions(Options{
			Server:  "198.51.100.10:443",
			PSK:     pskHex,
			Also:    []string{"2001:db8::10", "198.51.100.11:15320"},
			MaxRate: "30M",
			Look:    "quic",
			SNI:     "www.example.com",
		})
		require.NoError(t, err)
		assert.Empty(t, warnings)
		assert.True(t, rc.rests)
		assert.True(t, rc.http3Downgrade)
		assert.Equal(t, int64(30_000_000), rc.maxRate)
		assert.Equal(t, []netip.AddrPort{
			netip.MustParseAddrPort("[2001:db8::10]:0"),
			netip.MustParseAddrPort("198.51.100.11:15320"),
		}, rc.also)

		relayCfg := rc.buildRelayConfig(pskBytes, rc.relayTransport(), nil)
		assert.Equal(t, rc.also, relayCfg.Also)
		assert.Equal(t, int64(30_000_000), relayCfg.MaxRate)
		assert.True(t, relayCfg.Rests)
	})

	t.Run("rests defaults false when streams_tcp=false or without look=quic or with via", func(t *testing.T) {
		lowMemoryTestOverride.Store(-1)
		defer lowMemoryTestOverride.Store(0)

		falseVal := false
		rcNoStreams, _, err := resolveOptions(Options{
			Server:     "198.51.100.10:443",
			PSK:        pskHex,
			Look:       "quic",
			SNI:        "www.example.com",
			StreamsTCP: &falseVal,
		})
		require.NoError(t, err)
		assert.False(t, rcNoStreams.rests)

		rcPlain, _, err := resolveOptions(Options{
			Server: "198.51.100.10:15300",
			PSK:    pskHex,
		})
		require.NoError(t, err)
		assert.False(t, rcPlain.rests)

		rcVia, _, err := resolveOptions(Options{
			Server: "198.51.100.10:443",
			PSK:    pskHex,
			ViaPSK: pskHex,
			Look:   "quic",
			SNI:    "www.example.com",
		})
		require.NoError(t, err)
		assert.False(t, rcVia.rests)
	})

	t.Run("low-memory mode keeps existing clamps and bounds also entries", func(t *testing.T) {
		lowMemoryTestOverride.Store(1)
		defer lowMemoryTestOverride.Store(0)

		rc, warnings, err := resolveOptions(Options{
			Server: "198.51.100.10:443",
			PSK:    pskHex,
			Also: []string{
				"2001:db8::10",
				"2001:db8::10", // duplicate must be deduplicated before clamping
				"198.51.100.11:15320",
				"198.51.100.12",
				"198.51.100.13",
				"198.51.100.14",
			},
			MaxRate: "15M",
			Look:    "quic",
			SNI:     "www.example.com",
			Paths:   8,
		})
		require.NoError(t, err)
		assert.NotEmpty(t, warnings)
		assert.Equal(t, lowMemMaxPaths, rc.paths)
		assert.Equal(t, lowMemDefaultStreamWindow, rc.streamWindow)
		assert.Equal(t, lowMemDefaultConnWindow, rc.connWindow)
		assert.Equal(t, lowMemDefaultStreamSendBuffer, rc.streamSendBuffer)
		assert.True(t, rc.rests)
		assert.True(t, rc.http3Downgrade)
		assert.Equal(t, int64(15_000_000), rc.maxRate)
		assert.Equal(t, []netip.AddrPort{
			netip.MustParseAddrPort("[2001:db8::10]:0"),
			netip.MustParseAddrPort("198.51.100.11:15320"),
			netip.MustParseAddrPort("198.51.100.12:0"),
		}, rc.also)

		var sawAlsoClamp bool
		for _, w := range warnings {
			if w.Field == "also" {
				sawAlsoClamp = true
				assert.Equal(t, 5, w.Requested)
				assert.Equal(t, lowMemMaxAlso, w.Applied)
			}
		}
		assert.True(t, sawAlsoClamp, "expected clampWarning for also in low-memory mode")
	})
}
