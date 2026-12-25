package libtsubasax

import (
	"encoding/json"
	"errors"
	"time"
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
