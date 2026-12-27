package tsubasa

import (
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
)

type SubscriptionNodesResponse struct {
	Nodes []Node `json:"nodes"`
}

type FormatURIResponse struct {
	URI string `json:"uri"`
}

func ValidateNode(node Node) (Node, error) {
	normalizedServer, err := parseHostPortStrict(node.Server)
	if err != nil {
		return Node{}, fmt.Errorf("tsubasa node server: %w", err)
	}
	if node.Password == "" {
		return Node{}, errors.New("tsubasa node missing password")
	}

	transport := strings.ToLower(strings.TrimSpace(node.Transport))
	if transport == "" {
		transport = TransportUDP
	}
	switch transport {
	case TransportUDP, TransportTCP, TransportAuto, TransportFakeTCP, TransportFakeTCPAuto:
	default:
		return Node{}, fmt.Errorf("unsupported transport %q", node.Transport)
	}
	if node.Via != "" && (transport == TransportTCP || transport == TransportAuto) {
		return Node{}, fmt.Errorf("via relay chain is incompatible with transport %q", transport)
	}

	var normalizedAlso string
	if rawAlso := strings.TrimSpace(node.Also); rawAlso != "" {
		_, _, canonicalAlso, alsoErr := parseAlsoString(rawAlso)
		if alsoErr != nil {
			return Node{}, fmt.Errorf("also=%q: %w", rawAlso, alsoErr)
		}
		if transport != TransportUDP && transport != TransportFakeTCPAuto {
			return Node{}, fmt.Errorf("also is only supported with transport udp or faketcp-auto, not %q", transport)
		}
		if node.Via != "" {
			return Node{}, errors.New("also cannot be combined with via relay chain")
		}
		normalizedAlso = canonicalAlso
	}

	obfs := node.Obfs
	obfsPrefix := strings.ToLower(strings.TrimSpace(node.ObfsPrefix))
	if obfs {
		switch obfsPrefix {
		case "", "none", "tls":
		default:
			return Node{}, fmt.Errorf("unsupported obfs_prefix %q", node.ObfsPrefix)
		}
	} else {
		obfsPrefix = ""
	}

	var normalizedPin string
	if rawPin := strings.TrimSpace(node.Pin); rawPin != "" {
		_, pinHex, pinErr := ParseTLSPin(rawPin)
		if pinErr != nil {
			return Node{}, pinErr
		}
		normalizedPin = pinHex
	}

	sni := strings.TrimSpace(node.SNI)
	look := strings.ToLower(strings.TrimSpace(node.Look))
	hello := strings.ToLower(strings.TrimSpace(node.Hello))
	switch hello {
	case "", "browser":
	default:
		return Node{}, fmt.Errorf("unsupported hello %q", node.Hello)
	}
	switch look {
	case "":
		hello = ""
	case "quic", "tls":
		allowed := map[string][]string{
			"quic": {TransportUDP, TransportAuto, TransportFakeTCPAuto},
			"tls":  {TransportFakeTCP},
		}[look]
		if sni == "" {
			return Node{}, fmt.Errorf("look=%s requires sni", look)
		}
		if !slices.Contains(allowed, transport) {
			return Node{}, fmt.Errorf("look=%s is incompatible with transport %q", look, transport)
		}
		if obfs {
			return Node{}, fmt.Errorf("look=%s cannot be combined with obfs", look)
		}
		if normalizedPin != "" {
			return Node{}, fmt.Errorf("look=%s cannot be combined with pin", look)
		}
	default:
		return Node{}, fmt.Errorf("unsupported look %q", node.Look)
	}

	var normalizedIP string
	if node.IP != "" {
		canonicalIP, _, _, ipErr := parseNodeIP(node.IP)
		if ipErr != nil {
			return Node{}, fmt.Errorf("invalid ip: %w", ipErr)
		}
		normalizedIP = canonicalIP
	}

	name := strings.TrimSpace(node.Name)
	if name == "" {
		name = normalizedServer
	}

	return Node{
		Name:       name,
		Server:     normalizedServer,
		Password:   node.Password,
		Transport:  transport,
		Obfs:       obfs,
		ObfsPrefix: obfsPrefix,
		SNI:        sni,
		Pin:        normalizedPin,
		Look:       look,
		Hello:      hello,
		Also:       normalizedAlso,
		Via:        node.Via,
		IP:         normalizedIP,
	}, nil
}

func ParseURIJSON(raw string) ([]byte, error) {
	node, err := ParseURI(raw)
	if err != nil {
		return nil, err
	}
	return json.Marshal(node) //nolint:gosec // G117: local SSOT API intentionally returns parsed node credentials
}

func ParseSubscriptionJSON(raw []byte) ([]byte, error) {
	nodes, err := ParseSubscription(raw)
	if err != nil {
		return nil, err
	}
	return json.Marshal(SubscriptionNodesResponse{Nodes: nodes})
}

func ValidateNodeJSON(nodeJSON []byte) ([]byte, error) {
	var node Node
	if err := json.Unmarshal(nodeJSON, &node); err != nil {
		return nil, fmt.Errorf("decode tsubasa node json: %w", err)
	}
	normalized, err := ValidateNode(node)
	if err != nil {
		return nil, err
	}
	return json.Marshal(normalized) //nolint:gosec // G117: local SSOT API intentionally returns validated node credentials
}

func FormatURIJSON(nodeJSON []byte) ([]byte, error) {
	var node Node
	if err := json.Unmarshal(nodeJSON, &node); err != nil {
		return nil, fmt.Errorf("decode tsubasa node json: %w", err)
	}
	normalized, err := ValidateNode(node)
	if err != nil {
		return nil, err
	}
	return json.Marshal(FormatURIResponse{URI: normalized.URI()})
}
