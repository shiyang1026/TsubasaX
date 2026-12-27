package registry

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"slices"
	"strings"
	"sync"

	box "github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/certificate"
	"github.com/sagernet/sing-box/adapter/endpoint"
	"github.com/sagernet/sing-box/adapter/inbound"
	"github.com/sagernet/sing-box/adapter/outbound"
	"github.com/sagernet/sing-box/adapter/service"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/dns"
	"github.com/sagernet/sing-box/dns/transport"
	"github.com/sagernet/sing-box/dns/transport/fakeip"
	"github.com/sagernet/sing-box/dns/transport/hosts"
	"github.com/sagernet/sing-box/dns/transport/local"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing-box/protocol/anytls"
	"github.com/sagernet/sing-box/protocol/block"
	"github.com/sagernet/sing-box/protocol/direct"
	"github.com/sagernet/sing-box/protocol/mixed"
	"github.com/sagernet/sing-box/protocol/tun"
	"github.com/sagernet/sing-box/service/oomkiller"

	"github.com/shiyang1026/TsubasaX/core/internal/controlapi"
	tsubasaxgroup "github.com/shiyang1026/TsubasaX/core/internal/group"
)

type MemoryPressureLevel uint8

const (
	MemoryPressureNormal MemoryPressureLevel = iota
	MemoryPressureWarning
	MemoryPressureCritical
)

type ControlDeps = controlapi.RouteDeps

type OutboundPlugin struct {
	Name                 string
	Register             func(r *outbound.Registry)
	RegisterEndpoint     func(r *endpoint.Registry)
	RegisterDNSTransport func(r *dns.TransportRegistry)
	ControlRoutes        func(outbounds adapter.OutboundManager) map[string]http.Handler
	ControlRoutesWith    func(deps ControlDeps) map[string]http.Handler
	MetricsProvider      controlapi.MetricsProvider
	TelemetryPath        string
	OnMemoryPressure     func(level MemoryPressureLevel)
	EndpointTypes        []string
	DNSTransportTypes    []string
}

type Options struct {
	ExtraOutboundPlugins []OutboundPlugin
	ExtraControlRoutes   []controlapi.RouteProvider
	LocalDNSTransport    dns.TransportConstructorFunc[option.LocalDNSServerOptions]
	DNSObserver          DNSObserver
}

type Capabilities struct {
	Inbounds      []string
	Outbounds     []string
	Endpoints     []string
	DNSTransports []string
	Services      []string
	BuildTags     []string
	Plugins       []string
	ClashAPI      bool
	LowMemory     bool
}

var (
	pluginMu          sync.RWMutex
	registeredPlugins []OutboundPlugin
)

func RegisterPlugin(plugin OutboundPlugin) error {
	name := strings.TrimSpace(plugin.Name)
	if name == "" {
		return errors.New("outbound plugin name must not be empty")
	}
	if plugin.Register == nil {
		return fmt.Errorf("outbound plugin %q register callback must not be nil", name)
	}

	pluginMu.Lock()
	defer pluginMu.Unlock()

	for _, existing := range registeredPlugins {
		if existing.Name == name {
			return fmt.Errorf("outbound plugin %q already registered", name)
		}
	}
	registeredPlugins = append(registeredPlugins, cloneOutboundPlugin(plugin, name))
	return nil
}

func IsLowMemory() bool {
	return lowMemoryEnabled || C.IsIos
}

func NotifyMemoryPressure(level MemoryPressureLevel, extra ...OutboundPlugin) {
	seen := make(map[string]struct{}, len(extra)+4)
	for _, p := range RegisteredPlugins() {
		seen[p.Name] = struct{}{}
		if p.OnMemoryPressure != nil {
			p.OnMemoryPressure(level)
		}
	}
	for _, p := range extra {
		if _, done := seen[p.Name]; done {
			continue
		}
		seen[p.Name] = struct{}{}
		if p.OnMemoryPressure != nil {
			p.OnMemoryPressure(level)
		}
	}
}

func RegisteredPlugins() []OutboundPlugin {
	pluginMu.RLock()
	defer pluginMu.RUnlock()
	return slices.Clone(registeredPlugins)
}

func mergePlugins(extra []OutboundPlugin) ([]OutboundPlugin, error) {
	base := RegisteredPlugins()
	seen := make(map[string]struct{}, len(base)+len(extra))
	merged := make([]OutboundPlugin, 0, len(base)+len(extra))

	for _, p := range base {
		seen[p.Name] = struct{}{}
		merged = append(merged, p)
	}
	for _, p := range extra {
		name := strings.TrimSpace(p.Name)
		if name == "" {
			return nil, errors.New("outbound plugin name must not be empty")
		}
		if p.Register == nil {
			return nil, fmt.Errorf("outbound plugin %q register callback must not be nil", name)
		}
		if _, dup := seen[name]; dup {
			return nil, fmt.Errorf("duplicate outbound plugin %q", name)
		}
		seen[name] = struct{}{}
		merged = append(merged, cloneOutboundPlugin(p, name))
	}
	return merged, nil
}

func cloneOutboundPlugin(p OutboundPlugin, name string) OutboundPlugin {
	return OutboundPlugin{
		Name:                 name,
		Register:             p.Register,
		RegisterEndpoint:     p.RegisterEndpoint,
		RegisterDNSTransport: p.RegisterDNSTransport,
		ControlRoutes:        p.ControlRoutes,
		ControlRoutesWith:    p.ControlRoutesWith,
		MetricsProvider:      p.MetricsProvider,
		TelemetryPath:        strings.TrimSpace(p.TelemetryPath),
		OnMemoryPressure:     p.OnMemoryPressure,
		EndpointTypes:        slices.Clone(p.EndpointTypes),
		DNSTransportTypes:    slices.Clone(p.DNSTransportTypes),
	}
}

func Context(ctx context.Context, opts Options) (context.Context, error) {
	if ctx == nil {
		ctx = context.Background()
	}

	plugins, err := mergePlugins(opts.ExtraOutboundPlugins)
	if err != nil {
		return nil, err
	}

	providers := make([]controlapi.RouteProvider, 0, len(plugins)+len(opts.ExtraControlRoutes))
	depProviders := make([]controlapi.RouteProviderWithDeps, 0, len(plugins))
	metricsProviders := make([]controlapi.MetricsProvider, 0, len(plugins))
	for _, plugin := range plugins {
		if plugin.ControlRoutes != nil {
			providers = append(providers, plugin.ControlRoutes)
		}
		if plugin.ControlRoutesWith != nil {
			depProviders = append(depProviders, plugin.ControlRoutesWith)
		}
		if plugin.MetricsProvider != nil {
			metricsProviders = append(metricsProviders, plugin.MetricsProvider)
		}
	}
	for _, provider := range opts.ExtraControlRoutes {
		if provider != nil {
			providers = append(providers, provider)
		}
	}
	ctx = controlapi.WithRouteProviders(ctx, providers)
	ctx = controlapi.WithRouteProvidersWithDeps(ctx, depProviders)
	ctx = controlapi.WithMetricsProviders(ctx, metricsProviders)

	return box.Context(
		ctx,
		InboundRegistry(),
		OutboundRegistry(plugins...),
		EndpointRegistry(plugins...),
		wrapDNSTransportRegistry(DNSTransportRegistry(opts.LocalDNSTransport, plugins...), opts.DNSObserver),
		ServiceRegistry(),
		CertificateProviderRegistry(),
	), nil
}

func InboundRegistry() *inbound.Registry {
	r := inbound.NewRegistry()
	tun.RegisterInbound(r)
	mixed.RegisterInbound(r)
	return r
}

func OutboundRegistry(plugins ...OutboundPlugin) *outbound.Registry {
	r := outbound.NewRegistry()
	direct.RegisterOutbound(r)
	block.RegisterOutbound(r)
	anytls.RegisterOutbound(r)
	tsubasaxgroup.RegisterSelector(r)
	tsubasaxgroup.RegisterURLTest(r)
	tsubasaxgroup.RegisterFallback(r)
	tsubasaxgroup.RegisterLoadBalance(r)
	for _, plugin := range plugins {
		if plugin.Register != nil {
			plugin.Register(r)
		}
	}
	return r
}

func EndpointRegistry(plugins ...OutboundPlugin) *endpoint.Registry {
	r := endpoint.NewRegistry()
	registerWireGuardEndpoint(r)
	for _, plugin := range plugins {
		if plugin.RegisterEndpoint != nil {
			plugin.RegisterEndpoint(r)
		}
	}
	return r
}

func DNSTransportRegistry(localOverride dns.TransportConstructorFunc[option.LocalDNSServerOptions], plugins ...OutboundPlugin) *dns.TransportRegistry {
	r := dns.NewTransportRegistry()
	transport.RegisterTCP(r)
	transport.RegisterUDP(r)
	transport.RegisterTLS(r)
	transport.RegisterHTTPS(r)
	hosts.RegisterTransport(r)
	if localOverride != nil {
		dns.RegisterTransport(r, C.DNSTypeLocal, localOverride)
	} else {
		local.RegisterTransport(r)
	}
	fakeip.RegisterTransport(r)
	registerQUICDNSTransports(r)
	for _, plugin := range plugins {
		if plugin.RegisterDNSTransport != nil {
			plugin.RegisterDNSTransport(r)
		}
	}
	return r
}

func ServiceRegistry() *service.Registry {
	r := service.NewRegistry()
	oomkiller.RegisterService(r)
	return r
}

func CertificateProviderRegistry() *certificate.Registry {
	return certificate.NewRegistry()
}

func InspectCapabilities(extraPlugins ...OutboundPlugin) Capabilities {
	inbounds := []string{C.TypeTun, C.TypeMixed}
	outbounds := []string{
		C.TypeDirect,
		C.TypeBlock,
		C.TypeAnyTLS,
		C.TypeSelector,
		C.TypeURLTest,
		tsubasaxgroup.TypeFallback,
		tsubasaxgroup.TypeLoadBalance,
	}

	var endpoints []string
	if wireGuardEnabled {
		endpoints = append(endpoints, C.TypeWireGuard)
	}

	dnsTransports := []string{
		C.DNSTypeTCP,
		C.DNSTypeUDP,
		C.DNSTypeTLS,
		C.DNSTypeHTTPS,
		C.DNSTypeHosts,
		C.DNSTypeLocal,
		C.DNSTypeFakeIP,
	}
	if quicEnabled {
		dnsTransports = append(dnsTransports, C.DNSTypeQUIC, C.DNSTypeHTTP3)
	}

	services := []string{C.TypeOOMKiller}

	var tags []string
	if gvisorEnabled {
		tags = append(tags, "with_gvisor")
	}
	if quicEnabled {
		tags = append(tags, "with_quic")
	}
	if wireGuardEnabled {
		tags = append(tags, "with_wireguard")
	}
	if clashAPIEnabled {
		tags = append(tags, "with_clash_api")
	}
	if http2LegacyEnabled {
		tags = append(tags, "http2legacy")
	}
	if lowMemoryEnabled {
		tags = append(tags, "with_low_memory")
	}

	base := RegisteredPlugins()
	pluginNames := make([]string, 0, len(base)+len(extraPlugins))
	appendPluginMeta := func(p OutboundPlugin) {
		if name := strings.TrimSpace(p.Name); name != "" && !slices.Contains(pluginNames, name) {
			pluginNames = append(pluginNames, name)
		}
		for _, ep := range p.EndpointTypes {
			if ep = strings.TrimSpace(ep); ep != "" && !slices.Contains(endpoints, ep) {
				endpoints = append(endpoints, ep)
			}
		}
		for _, dt := range p.DNSTransportTypes {
			if dt = strings.TrimSpace(dt); dt != "" && !slices.Contains(dnsTransports, dt) {
				dnsTransports = append(dnsTransports, dt)
			}
		}
	}
	for _, p := range base {
		appendPluginMeta(p)
	}
	for _, p := range extraPlugins {
		appendPluginMeta(p)
	}

	return Capabilities{
		Inbounds:      inbounds,
		Outbounds:     outbounds,
		Endpoints:     endpoints,
		DNSTransports: dnsTransports,
		Services:      services,
		BuildTags:     tags,
		Plugins:       pluginNames,
		ClashAPI:      clashAPIEnabled,
		LowMemory:     IsLowMemory(),
	}
}

var _ adapter.InboundRegistry = (*inbound.Registry)(nil)
