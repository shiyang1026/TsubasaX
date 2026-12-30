package tsubasa

import (
	"encoding/hex"
	"net/netip"
	"testing"
	"time"

	"github.com/AFK-in-RL/tsubasa/crypto"
	"github.com/sagernet/sing/common/json/badoption"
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
		assert.Empty(t, rc.also)
		assert.Equal(t, time.Duration(-1), rc.buildRelayConfig(pskBytes, rc.relayTransport(), nil).Hop)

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

	t.Run("wires hello=browser to TwoKeys, shares Hellos, preserves auto obfs_prefix, and aligns desktop idle timeout", func(t *testing.T) {
		lowMemoryTestOverride.Store(-1)
		defer lowMemoryTestOverride.Store(0)

		rcBrowser, _, err := resolveOptions(Options{
			Server: "198.51.100.10:443",
			PSK:    pskHex,
			Look:   "quic",
			SNI:    "www.example.com",
			Hello:  "browser",
		})
		require.NoError(t, err)
		assert.Equal(t, defaultIdleTimeout, rcBrowser.idleTimeout)
		assert.Equal(t, 24*time.Hour, rcBrowser.idleTimeout)

		cfgBrowser := rcBrowser.buildRelayConfig(pskBytes, rcBrowser.relayTransport(), nil)
		assert.True(t, cfgBrowser.TwoKeys)
		assert.Same(t, sharedRelayHellos, cfgBrowser.Hellos)

		obfsOn := true
		rcAutoObfs, _, err := resolveOptions(Options{
			Server:      "198.51.100.11:15300",
			PSK:         pskHex,
			Obfs:        &obfsOn,
			ObfsPrefix:  "",
			IdleTimeout: badoption.Duration(90 * time.Second),
		})
		require.NoError(t, err)
		assert.Equal(t, 90*time.Second, rcAutoObfs.idleTimeout)

		cfgAutoObfs := rcAutoObfs.buildRelayConfig(pskBytes, rcAutoObfs.relayTransport(), nil)
		assert.True(t, cfgAutoObfs.Obfs)
		assert.Empty(t, cfgAutoObfs.ObfsPrefix)
		assert.False(t, cfgAutoObfs.TwoKeys)
		assert.Same(t, sharedRelayHellos, cfgAutoObfs.Hellos)
	})

	t.Run("wires ip, no_tail_repair, and autotune with Measure linkage and low-memory clamps", func(t *testing.T) {
		lowMemoryTestOverride.Store(-1)
		defer lowMemoryTestOverride.Store(0)

		obfsOn := true
		noTailRepair := true
		rc, warnings, err := resolveOptions(Options{
			Server:       "198.51.100.12:15300",
			PSK:          pskHex,
			Obfs:         &obfsOn,
			IP:           "10.9.0.5/24,fd09::5/64",
			NoTailRepair: &noTailRepair,
			Autotune:     badoption.Duration(30 * time.Minute),
		})
		require.NoError(t, err)
		assert.Empty(t, warnings)
		assert.Equal(t, "10.9.0.5/24,fd09::5/64", rc.ip)
		assert.Equal(t, netip.MustParseAddr("10.9.0.5"), rc.tunAddr)
		assert.Equal(t, netip.MustParseAddr("fd09::5"), rc.tunAddr6)
		assert.True(t, rc.noTailRepair)
		assert.Equal(t, 30*time.Minute, rc.autotune)

		cfg := rc.buildRelayConfig(pskBytes, rc.relayTransport(), nil)
		assert.True(t, cfg.NoTailRepair)
		assert.Equal(t, 30*time.Minute, cfg.Autotune)
		assert.True(t, cfg.Measure, "autotune > 0 must enable relay Measure")

		// Explicit TunAddr/TunAddr6 override values extracted from IP.
		rcOverride, _, err := resolveOptions(Options{
			Server:   "198.51.100.12:15300",
			PSK:      pskHex,
			IP:       "10.9.0.5/24,fd09::5/64",
			TunAddr:  "10.9.0.9",
			TunAddr6: "fd09::9",
		})
		require.NoError(t, err)
		assert.Equal(t, netip.MustParseAddr("10.9.0.9"), rcOverride.tunAddr)
		assert.Equal(t, netip.MustParseAddr("fd09::9"), rcOverride.tunAddr6)

		// Autotune is disabled with clamp warning when obfs is off or look is active.
		rcNoObfs, noObfsWarnings, err := resolveOptions(Options{
			Server:   "198.51.100.12:443",
			PSK:      pskHex,
			Look:     "quic",
			SNI:      "www.example.com",
			Autotune: badoption.Duration(10 * time.Minute),
		})
		require.NoError(t, err)
		assert.Zero(t, rcNoObfs.autotune)
		require.NotEmpty(t, noObfsWarnings)
		assert.Equal(t, "autotune", noObfsWarnings[0].Field)
		assert.Equal(t, "0s", noObfsWarnings[0].Applied)

		// Low-memory mode clamps aggressive autotune intervals to >= 5m.
		lowMemoryTestOverride.Store(1)
		rcLowMem, lowMemWarnings, err := resolveOptions(Options{
			Server:   "198.51.100.12:15300",
			PSK:      pskHex,
			Obfs:     &obfsOn,
			Autotune: badoption.Duration(30 * time.Second),
		})
		require.NoError(t, err)
		assert.Equal(t, lowMemMinAutotune, rcLowMem.autotune)
		var sawAutotuneClamp bool
		for _, w := range lowMemWarnings {
			if w.Field == "autotune" {
				sawAutotuneClamp = true
				assert.Equal(t, lowMemMinAutotune.String(), w.Applied)
			}
		}
		assert.True(t, sawAutotuneClamp, "expected clampWarning for autotune in low-memory mode")

		// Invalid IP and negative autotune are rejected.
		_, _, err = resolveOptions(Options{Server: "198.51.100.12:15300", PSK: pskHex, IP: "10.9.0.5/24 "})
		require.Error(t, err)
		_, _, err = resolveOptions(Options{Server: "198.51.100.12:15300", PSK: pskHex, Autotune: badoption.Duration(-time.Second)})
		require.Error(t, err)
	})

	t.Run("wires sharedRelaySites and allows empty sni for look=quic and look=tls", func(t *testing.T) {
		lowMemoryTestOverride.Store(-1)
		defer lowMemoryTestOverride.Store(0)

		rcQuic, warnings, err := resolveOptions(Options{
			Server: "198.51.100.10:443",
			PSK:    pskHex,
			Look:   "quic",
			Hello:  "browser",
		})
		require.NoError(t, err)
		assert.Empty(t, warnings)
		assert.Empty(t, rcQuic.sni)
		assert.True(t, rcQuic.rests)

		cfgQuic := rcQuic.buildRelayConfig(pskBytes, rcQuic.relayTransport(), nil)
		assert.Equal(t, "quic", cfgQuic.Look)
		assert.Empty(t, cfgQuic.LookName)
		assert.True(t, cfgQuic.TwoKeys)
		assert.Same(t, sharedRelaySites, cfgQuic.Sites)
		assert.Same(t, sharedRelayHellos, cfgQuic.Hellos)

		rcTLS, _, err := resolveOptions(Options{
			Server:    "198.51.100.10:443",
			PSK:       pskHex,
			Transport: TransportFakeTCP,
			Look:      "tls",
		})
		require.NoError(t, err)
		cfgTLS := rcTLS.buildRelayConfig(pskBytes, rcTLS.relayTransport(), nil)
		assert.Equal(t, "tls", cfgTLS.Look)
		assert.Empty(t, cfgTLS.LookName)
		assert.Same(t, sharedRelaySites, cfgTLS.Sites)
		assert.False(t, cfgTLS.NoRenew)

		renewOff := false
		rcMulti, _, err := resolveOptions(Options{
			Server:     "198.51.100.10:443",
			PSK:        pskHex,
			Look:       "quic",
			SNI:        "a.example.org, b.example.org",
			RenewFlows: &renewOff,
		})
		require.NoError(t, err)
		cfgMulti := rcMulti.buildRelayConfig(pskBytes, rcMulti.relayTransport(), nil)
		assert.Equal(t, "a.example.org, b.example.org", cfgMulti.LookName)
		assert.True(t, cfgMulti.NoRenew)
		if isLowMemoryMode() {
			assert.NotNil(t, cfgMulti.StreamRoom)
		} else {
			assert.Nil(t, cfgMulti.StreamRoom)
		}
	})
}
