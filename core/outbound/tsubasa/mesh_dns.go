package tsubasa

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"strings"

	mDNS "github.com/miekg/dns"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/dns"
	boxlog "github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing/service"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
)

const meshDNSTTL uint32 = 30

var (
	_ adapter.DNSTransport                    = (*MeshDNSTransport)(nil)
	_ adapter.DNSTransportWithPreferredDomain = (*MeshDNSTransport)(nil)
	_ adapter.Referrer                        = (*MeshDNSTransport)(nil)
)

type MeshDNSTransportOptions struct {
	Endpoint string `json:"endpoint,omitempty"`
}

func RegisterMeshDNSTransport(r *dns.TransportRegistry) {
	dns.RegisterTransport[MeshDNSTransportOptions](r, MeshDNSType, NewMeshDNSTransport)
}

type MeshDNSTransport struct {
	dns.TransportAdapter
	endpointTag     string
	endpointManager adapter.EndpointManager
	endpoint        *MeshEndpoint
	boxLogger       boxlog.ContextLogger
	slogLogger      *slog.Logger
}

func NewMeshDNSTransport(ctx context.Context, logger boxlog.ContextLogger, tag string, opts MeshDNSTransportOptions) (adapter.DNSTransport, error) {
	epTag := strings.TrimSpace(opts.Endpoint)
	if epTag == "" {
		return nil, errors.New("tsubasa-mesh dns transport requires endpoint tag")
	}
	return &MeshDNSTransport{
		TransportAdapter: dns.NewTransportAdapter(MeshDNSType, tag, nil),
		endpointTag:      epTag,
		endpointManager:  service.FromContext[adapter.EndpointManager](ctx),
		boxLogger:        logger,
		slogLogger:       slog.Default().With(logging.KeyComponent, "dns/tsubasa-mesh", "tag", tag),
	}, nil
}

func (t *MeshDNSTransport) Start(stage adapter.StartStage, _ *adapter.Scope) error {
	if stage != adapter.StartStateInitialize {
		return nil
	}
	if t.endpointManager == nil {
		return errors.New("tsubasa-mesh dns transport: endpoint manager unavailable")
	}
	raw, loaded := t.endpointManager.Get(t.endpointTag)
	if !loaded {
		return fmt.Errorf("tsubasa-mesh dns transport: endpoint %q not found", t.endpointTag)
	}
	ep, ok := raw.(*MeshEndpoint)
	if !ok {
		return fmt.Errorf("tsubasa-mesh dns transport: endpoint %q is not %s", t.endpointTag, MeshEndpointType)
	}
	t.endpoint = ep
	t.logInfo("mesh dns transport bound to endpoint",
		logging.KeyEvent, "mesh_dns_started",
		"endpoint", t.endpointTag,
	)
	return nil
}

func (t *MeshDNSTransport) References() ([]string, []string) {
	return []string{t.endpointTag}, nil
}

func (t *MeshDNSTransport) PreferredDomain(domain string) bool {
	if t.endpoint == nil {
		return false
	}
	return t.endpoint.HasDNSDomain(domain)
}

func (t *MeshDNSTransport) Reset() {}

func (t *MeshDNSTransport) Exchange(_ context.Context, message *mDNS.Msg) (*mDNS.Msg, error) {
	resp := new(mDNS.Msg)
	resp.SetReply(message)
	resp.Authoritative = true
	resp.RecursionAvailable = true

	if len(message.Question) == 0 {
		return resp, nil
	}
	q := message.Question[0]
	if t.endpoint == nil {
		resp.Rcode = mDNS.RcodeNameError
		return resp, nil
	}

	ip, found := t.endpoint.LookupDomainIP(q.Name)
	if !found {
		t.logDebug("mesh dns name not found",
			logging.KeyEvent, "mesh_dns_query_miss",
			"qname", q.Name,
			"qtype", mDNS.TypeToString[q.Qtype],
		)
		resp.Rcode = mDNS.RcodeNameError
		return resp, nil
	}

	switch q.Qtype {
	case mDNS.TypeA, mDNS.TypeANY:
		resp.Answer = append(resp.Answer, &mDNS.A{
			Hdr: mDNS.RR_Header{
				Name:   q.Name,
				Rrtype: mDNS.TypeA,
				Class:  mDNS.ClassINET,
				Ttl:    meshDNSTTL,
			},
			A: ip.AsSlice(),
		})
		resp.Rcode = mDNS.RcodeSuccess
	default:
		// Return empty NOERROR for AAAA and other record types so dual-stack clients immediately use IPv4.
		resp.Rcode = mDNS.RcodeSuccess
	}
	return resp, nil
}

func (t *MeshDNSTransport) ExchangeAsync(ctx context.Context, message *mDNS.Msg, callback func(response *mDNS.Msg, err error)) {
	resp, err := t.Exchange(ctx, message)
	if callback != nil {
		callback(resp, err)
	}
}

func (t *MeshDNSTransport) logInfo(msg string, args ...any) {
	if t.boxLogger != nil {
		t.boxLogger.Info(formatBoxLogMessage(msg, args))
		return
	}
	if t.slogLogger != nil {
		t.slogLogger.Info(msg, args...)
	}
}

func (t *MeshDNSTransport) logDebug(msg string, args ...any) {
	if t.boxLogger != nil {
		t.boxLogger.Debug(formatBoxLogMessage(msg, args))
		return
	}
	if t.slogLogger != nil {
		t.slogLogger.Debug(msg, args...)
	}
}
