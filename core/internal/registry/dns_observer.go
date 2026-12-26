package registry

import (
	"context"
	"time"

	"github.com/miekg/dns"
	"github.com/sagernet/sing-box/adapter"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/log"
)

type DNSExchangeEvent struct {
	Timestamp  time.Time
	ServerTag  string
	ServerType string
	Request    *dns.Msg
	Response   *dns.Msg
	Latency    time.Duration
	Err        error
}

type DNSObserver func(event DNSExchangeEvent)

type observingDNSTransportRegistry struct {
	adapter.DNSTransportRegistry
	observer DNSObserver
}

func wrapDNSTransportRegistry(base adapter.DNSTransportRegistry, observer DNSObserver) adapter.DNSTransportRegistry {
	if observer == nil {
		return base
	}
	return &observingDNSTransportRegistry{
		DNSTransportRegistry: base,
		observer:             observer,
	}
}

func (r *observingDNSTransportRegistry) CreateDNSTransport(
	ctx context.Context,
	logger log.ContextLogger,
	tag string,
	transportType string,
	options any,
) (adapter.DNSTransport, error) {
	inner, err := r.DNSTransportRegistry.CreateDNSTransport(ctx, logger, tag, transportType, options)
	if err != nil {
		return nil, err
	}
	return wrapDNSTransport(inner, r.observer), nil
}

func wrapDNSTransport(inner adapter.DNSTransport, observer DNSObserver) adapter.DNSTransport {
	if inner == nil || observer == nil {
		return inner
	}
	base := baseObservedDNSTransport{
		DNSTransport: inner,
		observer:     observer,
	}
	// Preserve sing-box transport manager and client optional interface assertions.
	if inner.Type() == C.DNSTypeFakeIP {
		if fakeIP, ok := inner.(adapter.FakeIPTransport); ok {
			return &observedFakeIPTransport{
				baseObservedDNSTransport: base,
				fakeIP:                   fakeIP,
			}
		}
	}
	env, hasEnv := inner.(adapter.DNSTransportWithEnvironment)
	pref, hasPref := inner.(adapter.DNSTransportWithPreferredDomain)
	switch {
	case hasEnv && hasPref:
		return &observedEnvPreferredTransport{
			baseObservedDNSTransport: base,
			env:                      env,
			pref:                     pref,
		}
	case hasEnv:
		return &observedEnvTransport{
			baseObservedDNSTransport: base,
			env:                      env,
		}
	case hasPref:
		return &observedPreferredTransport{
			baseObservedDNSTransport: base,
			pref:                     pref,
		}
	default:
		return &base
	}
}

type baseObservedDNSTransport struct {
	adapter.DNSTransport
	observer DNSObserver
}

func (t *baseObservedDNSTransport) Exchange(ctx context.Context, message *dns.Msg) (*dns.Msg, error) {
	start := time.Now()
	resp, err := t.DNSTransport.Exchange(ctx, message)
	t.observer(DNSExchangeEvent{
		Timestamp:  time.Now().UTC(),
		ServerTag:  t.Tag(),
		ServerType: t.Type(),
		Request:    message,
		Response:   resp,
		Latency:    time.Since(start),
		Err:        err,
	})
	return resp, err
}

func (t *baseObservedDNSTransport) ExchangeAsync(ctx context.Context, message *dns.Msg, callback func(response *dns.Msg, err error)) {
	start := time.Now()
	t.DNSTransport.ExchangeAsync(ctx, message, func(response *dns.Msg, err error) {
		t.observer(DNSExchangeEvent{
			Timestamp:  time.Now().UTC(),
			ServerTag:  t.Tag(),
			ServerType: t.Type(),
			Request:    message,
			Response:   response,
			Latency:    time.Since(start),
			Err:        err,
		})
		if callback != nil {
			callback(response, err)
		}
	})
}

type observedFakeIPTransport struct {
	baseObservedDNSTransport
	fakeIP adapter.FakeIPTransport
}

func (t *observedFakeIPTransport) Store() adapter.FakeIPStore {
	return t.fakeIP.Store()
}

type observedEnvTransport struct {
	baseObservedDNSTransport
	env adapter.DNSTransportWithEnvironment
}

func (t *observedEnvTransport) Environment() []string {
	return t.env.Environment()
}

type observedPreferredTransport struct {
	baseObservedDNSTransport
	pref adapter.DNSTransportWithPreferredDomain
}

func (t *observedPreferredTransport) PreferredDomain(domain string) bool {
	return t.pref.PreferredDomain(domain)
}

type observedEnvPreferredTransport struct {
	baseObservedDNSTransport
	env  adapter.DNSTransportWithEnvironment
	pref adapter.DNSTransportWithPreferredDomain
}

func (t *observedEnvPreferredTransport) Environment() []string {
	return t.env.Environment()
}

func (t *observedEnvPreferredTransport) PreferredDomain(domain string) bool {
	return t.pref.PreferredDomain(domain)
}
