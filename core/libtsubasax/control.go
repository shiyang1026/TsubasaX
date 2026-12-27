package libtsubasax

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/shiyang1026/TsubasaX/core/engine"
)

func (s *BoxService) ResetNetwork() error {
	s.mu.Lock()
	instance := s.instance
	s.mu.Unlock()
	if instance == nil {
		return errors.New("service not initialized")
	}
	return instance.ResetNetwork()
}

func (s *BoxService) StatusSnapshotJSON() ([]byte, error) {
	s.mu.Lock()
	instance := s.instance
	s.mu.Unlock()
	if instance == nil {
		return nil, errors.New("service not initialized")
	}
	snap, err := instance.StatusSnapshot()
	if err != nil {
		return nil, err
	}
	return json.Marshal(snap)
}

func (s *BoxService) GroupsSnapshotJSON() ([]byte, error) {
	s.mu.Lock()
	instance := s.instance
	s.mu.Unlock()
	if instance == nil {
		return nil, errors.New("service not initialized")
	}
	groups, err := instance.GroupsSnapshot()
	if err != nil {
		return nil, err
	}
	return json.Marshal(map[string]any{"groups": groups})
}

func (s *BoxService) ConnectionsSnapshotJSON(limit int32) ([]byte, error) {
	s.mu.Lock()
	instance := s.instance
	s.mu.Unlock()
	if instance == nil {
		return nil, errors.New("service not initialized")
	}
	snap, err := instance.ConnectionsSnapshot(int(limit))
	if err != nil {
		return nil, err
	}
	return json.Marshal(snap)
}

func (s *BoxService) QueryControlRoute(pathAndQuery string) ([]byte, error) {
	s.mu.Lock()
	instance := s.instance
	s.mu.Unlock()
	if instance == nil {
		return nil, errors.New("service not initialized")
	}
	return instance.QueryControlRoute(pathAndQuery)
}

func (s *BoxService) InvokeControlRoute(method, pathAndQuery, bodyJSON string) ([]byte, error) {
	s.mu.Lock()
	instance := s.instance
	s.mu.Unlock()
	if instance == nil {
		return nil, errors.New("service not initialized")
	}
	var body []byte
	if bodyJSON != "" {
		body = []byte(bodyJSON)
	}
	return instance.InvokeControlRoute(method, pathAndQuery, body)
}

func (s *BoxService) SetOutboundMode(mode string) error {
	s.mu.Lock()
	instance := s.instance
	s.mu.Unlock()
	if instance == nil {
		return errors.New("service not initialized")
	}
	return instance.SetOutboundMode(mode)
}

func (s *BoxService) SelectOutbound(groupTag, outboundTag string) error {
	s.mu.Lock()
	instance := s.instance
	s.mu.Unlock()
	if instance == nil {
		return errors.New("service not initialized")
	}
	return instance.SelectOutbound(groupTag, outboundTag)
}

func (s *BoxService) CloseConnection(id string) error {
	s.mu.Lock()
	instance := s.instance
	s.mu.Unlock()
	if instance == nil {
		return errors.New("service not initialized")
	}
	return instance.CloseConnection(id)
}

func (s *BoxService) CloseAllConnections() error {
	s.mu.Lock()
	instance := s.instance
	s.mu.Unlock()
	if instance == nil {
		return errors.New("service not initialized")
	}
	return instance.CloseAllConnections()
}

func (s *BoxService) URLTestOutbound(tag, testURL string, timeoutMS int32) (int32, error) {
	s.mu.Lock()
	instance := s.instance
	s.mu.Unlock()
	if instance == nil {
		return 0, errors.New("service not initialized")
	}
	timeout := time.Duration(timeoutMS) * time.Millisecond
	delay, err := instance.URLTestOutbound(tag, testURL, timeout)
	if err != nil {
		return 0, err
	}
	return int32(delay), nil
}

func (s *BoxService) URLTestGroupJSON(groupTag, testURL string, timeoutMS int32) ([]byte, error) {
	s.mu.Lock()
	instance := s.instance
	s.mu.Unlock()
	if instance == nil {
		return nil, errors.New("service not initialized")
	}
	timeout := time.Duration(timeoutMS) * time.Millisecond
	delays, err := instance.URLTestGroup(groupTag, testURL, timeout)
	if err != nil {
		return nil, err
	}
	return json.Marshal(delays)
}

func (s *BoxService) CloseMatchingConnectionsJSON(requestJSON string) ([]byte, error) {
	s.mu.Lock()
	instance := s.instance
	s.mu.Unlock()
	if instance == nil {
		return nil, errors.New("service not initialized")
	}
	var req engine.ConnectionRuleMatcher
	if err := json.Unmarshal([]byte(requestJSON), &req); err != nil {
		return nil, fmt.Errorf("decode close matching connections request: %w", err)
	}
	res, err := instance.CloseConnectionsByRule(context.Background(), req)
	if err != nil {
		return nil, err
	}
	return json.Marshal(res)
}

func (s *BoxService) TryRuleJSON(domain, ip, network, process string, port int32) ([]byte, error) {
	s.mu.Lock()
	instance := s.instance
	s.mu.Unlock()
	if instance == nil {
		return nil, errors.New("service not initialized")
	}
	if port < 0 || port > 65535 {
		return nil, fmt.Errorf("invalid port %d (expected 0-65535)", port)
	}
	res, err := instance.TryRule(context.Background(), engine.RuleTryRequest{
		Domain:  domain,
		IP:      ip,
		Port:    uint16(port),
		Network: network,
		Process: process,
	})
	if err != nil {
		return nil, err
	}
	return json.Marshal(res)
}

func (s *BoxService) DNSDecisionsJSON(limit int32) ([]byte, error) {
	s.mu.Lock()
	instance := s.instance
	s.mu.Unlock()
	if instance == nil {
		return nil, errors.New("service not initialized")
	}
	snap, err := instance.DNSDecisions(int(limit), "")
	if err != nil {
		return nil, err
	}
	return json.Marshal(snap)
}
