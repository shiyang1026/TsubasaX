package tsubasa

import (
	"encoding/json"
	"net/http"
	"strings"
	"time"

	"github.com/AFK-in-RL/tsubasa/link"
	"github.com/sagernet/sing-box/adapter"
	C "github.com/sagernet/sing-box/constant"
	N "github.com/sagernet/sing/common/network"

	"github.com/shiyang1026/TsubasaX/core/internal/controlapi"
	tsubasaxgroup "github.com/shiyang1026/TsubasaX/core/internal/group"
)

type PathTelemetry struct {
	ID         uint8   `json:"id"`
	Active     bool    `json:"active"`
	Dead       bool    `json:"dead"`
	RTTms      float64 `json:"rtt_ms"`
	LossRate   float64 `json:"loss_rate,omitempty"`
	Known      bool    `json:"known"`
	LossInRate float64 `json:"loss_in_rate,omitempty"`
	InKnown    bool    `json:"in_known"`
	Pressed    bool    `json:"pressed"`
	Sent       uint64  `json:"sent"`
	Received   uint64  `json:"received"`
}

type HopTelemetry struct {
	Hop       int     `json:"hop"`
	MinRTTms  float64 `json:"min_rtt_ms"`
	LossRate  float64 `json:"loss_rate"`
	BtlBwMbps float64 `json:"btlbw_mbps"`
	WindowLo  int     `json:"window_lo"`
	WindowHi  int     `json:"window_hi"`
}

type OutboundTelemetry struct {
	Tag                 string          `json:"tag"`
	ChannelMode         string          `json:"channel_mode"`
	Transport           string          `json:"transport"`
	ActiveTransport     string          `json:"active_transport"`
	Quiesced            bool            `json:"quiesced"`
	ActiveConnections   int64           `json:"active_connections"`
	OpenStreams         int             `json:"open_streams"`
	StreamsAvailable    bool            `json:"streams_available"`
	DatagramsAvailable  bool            `json:"datagrams_available"`
	RTTms               float64         `json:"rtt_ms"`
	MinRTTms            float64         `json:"min_rtt_ms"`
	BtlBwMbps           float64         `json:"btlbw_mbps"`
	LossRate            float64         `json:"loss_rate"`
	FECEnabled          bool            `json:"fec_enabled"`
	HARQEnabled         bool            `json:"harq_enabled"`
	FECDelivered        uint64          `json:"fec_delivered"`
	FECRecovered        uint64          `json:"fec_recovered"`
	FECRepairRate       float64         `json:"fec_repair_rate"`
	MaxWire             int             `json:"max_wire"`
	WindowLo            int             `json:"window_lo"`
	WindowHi            int             `json:"window_hi"`
	BytesUp             uint64          `json:"bytes_up"`
	BytesDown           uint64          `json:"bytes_down"`
	Secured             bool            `json:"secured"`
	ActiveServer        string          `json:"active_server"`
	QuiesceCount        uint64          `json:"quiesce_count"`
	FallbackCount       uint64          `json:"fallback_count"`
	FallbackActive      bool            `json:"fallback_active"`
	HTTP3DowngradeCount uint64          `json:"http3_downgrade_count"`
	ScorePoints         int             `json:"score_points,omitempty"`
	ScoreAvailable      bool            `json:"score_available"`
	Scorecard           string          `json:"scorecard,omitempty"`
	ScorecardUpdatedAt  string          `json:"scorecard_updated_at,omitempty"`
	LookCutSites        []string        `json:"look_cut_sites,omitempty"`
	Paths               []PathTelemetry `json:"paths,omitempty"`
	Hops                []HopTelemetry  `json:"hops,omitempty"`
}

type TelemetryResponse struct {
	Outbounds []OutboundTelemetry `json:"outbounds"`
}

func (o *Outbound) Telemetry() OutboundTelemetry {
	o.mu.Lock()
	sess := o.session
	o.mu.Unlock()

	snap := OutboundTelemetry{
		Tag:                 o.Tag(),
		ChannelMode:         "idle",
		Transport:           o.cfg.transport,
		ActiveTransport:     "idle",
		Quiesced:            sess == nil,
		ActiveConnections:   o.activeConns.Load(),
		FECEnabled:          o.cfg.fec.Enabled,
		HARQEnabled:         o.cfg.fec.Enabled && o.cfg.fec.HARQ,
		ActiveServer:        o.activeServerAddr(sess),
		QuiesceCount:        o.quiesceCount.Load(),
		HTTP3DowngradeCount: o.http3DowngradeCount.Load(),
	}

	o.scorecardMu.RLock()
	if o.scorecard != "" {
		snap.Scorecard = o.scorecard
		snap.ScorecardUpdatedAt = o.scorecardUpdatedAt.Format(time.RFC3339)
	}
	o.scorecardMu.RUnlock()

	if o.cfg.look != "" {
		snap.LookCutSites = sortedCutSites(sharedRelaySites)
	}

	if sess == nil {
		o.statsMu.Lock()
		snap.BytesUp = o.archivedBytesUp
		snap.BytesDown = o.archivedBytesDn
		o.statsMu.Unlock()
		return snap
	}

	snap.ChannelMode = sess.activeMode
	switch o.cfg.transport {
	case TransportFakeTCP:
		snap.ActiveTransport = TransportFakeTCP
	default:
		snap.ActiveTransport = TransportUDP
	}

	var rawPaths []link.PathStat
	if sess.udpClient != nil {
		snap.StreamsAvailable = sess.udpClient.StreamsAvailable()
		snap.DatagramsAvailable = sess.udpClient.DatagramsAvailable()
		snap.OpenStreams = sess.udpClient.StreamsOpen()
		snap.ChannelMode = o.udpChannelMode(sess.udpClient)
		if points, ok := sess.udpClient.Score(); ok {
			snap.ScoreAvailable = true
			snap.ScorePoints = points
		}

		rawPaths = sess.udpClient.Paths()
		if len(rawPaths) > 0 {
			snap.Paths = make([]PathTelemetry, 0, len(rawPaths))
			for _, p := range rawPaths {
				pt := PathTelemetry{
					ID:       p.ID,
					Active:   p.Active,
					Dead:     p.Dead,
					RTTms:    durationMs(p.MinRTT),
					Known:    p.Known,
					InKnown:  p.InKnown,
					Pressed:  p.Pressed,
					Sent:     p.Sent,
					Received: p.Recv,
				}
				if p.Known {
					pt.LossRate = p.Loss
				}
				if p.InKnown {
					pt.LossInRate = p.LossIn
				}
				snap.Paths = append(snap.Paths, pt)
			}
		}
	}

	if sess.transport != nil {
		st := sess.transport.Stats()
		snap.RTTms = durationMs(st.LastRTT)
		snap.MinRTTms = durationMs(st.MinRTT)
		snap.BtlBwMbps = st.BtlBw * 8 / 1e6
		snap.LossRate = st.Loss
		if snap.LossRate == 0 {
			if loss, ok := aggregateActivePathLoss(rawPaths); ok {
				snap.LossRate = loss
			}
		}
		snap.FECDelivered = st.Delivered
		snap.FECRecovered = st.Recovered
		if st.Delivered > 0 {
			snap.FECRepairRate = float64(st.Recovered) / float64(st.Delivered)
		}
		snap.MaxWire = st.MaxWire
		snap.WindowLo = st.Window.Lo
		snap.WindowHi = st.Window.Hi
		snap.Secured = st.Secured

		o.statsMu.Lock()
		snap.BytesUp = o.archivedBytesUp
		snap.BytesDown = o.archivedBytesDn
		if !sess.archived {
			snap.BytesUp += st.BytesUp
			snap.BytesDown += st.BytesDown
		}
		o.statsMu.Unlock()

		hops := sess.transport.Hops()
		if len(hops) > 0 {
			snap.Hops = make([]HopTelemetry, 0, len(hops))
			for _, h := range hops {
				snap.Hops = append(snap.Hops, HopTelemetry{
					Hop:       h.Hop,
					MinRTTms:  durationMs(h.MinRTT),
					LossRate:  h.Loss,
					BtlBwMbps: h.BtlBw * 8 / 1e6,
					WindowLo:  h.Win.Lo,
					WindowHi:  h.Win.Hi,
				})
			}
		}
	}

	return snap
}

func TelemetryHandler(outbounds adapter.OutboundManager) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			w.Header().Set("Allow", http.MethodGet)
			writeJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
			return
		}

		tagFilter := strings.TrimSpace(r.URL.Query().Get("tag"))
		items := make([]OutboundTelemetry, 0)
		if outbounds != nil {
			for _, ob := range outbounds.Outbounds() {
				if snap, ok := buildTelemetryEntry(ob, outbounds); ok {
					if tagFilter != "" && snap.Tag != tagFilter {
						continue
					}
					items = append(items, snap)
				}
			}
		}
		if tagFilter != "" && len(items) == 0 {
			writeJSONError(w, http.StatusNotFound, "tsubasa outbound not found")
			return
		}

		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_ = json.NewEncoder(w).Encode(TelemetryResponse{Outbounds: items})
	})
}

func buildTelemetryEntry(ob adapter.Outbound, outbounds adapter.OutboundManager) (OutboundTelemetry, bool) {
	if exitOb, ok := ob.(*MeshExitOutbound); ok {
		return exitOb.Telemetry(), true
	}
	if tsOb, ok := ob.(*Outbound); ok {
		if logical, isPrimary := strings.CutSuffix(tsOb.Tag(), "::tsubasa"); isPrimary && logical != "" {
			if parent, loaded := outbounds.Outbound(logical); loaded && controlapi.IsInternalNodeFallbackGroup(parent) {
				var fbCount uint64
				if fbStats, ok := parent.(tsubasaxgroup.FallbackStats); ok {
					fbCount = fbStats.FallbackCount()
				}
				snap := tsOb.Telemetry()
				if grp, isGrp := parent.(adapter.OutboundGroup); isGrp {
					if selected := grp.Selected(N.NetworkTCP); selected != nil && selected.Tag() == logical+"::anytls" {
						return OutboundTelemetry{
							Tag:                 logical,
							ChannelMode:         C.TypeAnyTLS,
							Transport:           TransportAuto,
							ActiveTransport:     C.TypeAnyTLS,
							Quiesced:            false,
							Secured:             true,
							QuiesceCount:        snap.QuiesceCount,
							FallbackCount:       fbCount,
							FallbackActive:      true,
							HTTP3DowngradeCount: snap.HTTP3DowngradeCount,
							LookCutSites:        snap.LookCutSites,
						}, true
					}
				}
				snap.Tag = logical
				snap.Transport = TransportAuto
				snap.FallbackCount = fbCount
				snap.FallbackActive = false
				return snap, true
			}
		}
		return tsOb.Telemetry(), true
	}

	if ob.Type() == C.TypeAnyTLS {
		if strings.HasSuffix(ob.Tag(), "::anytls") {
			return OutboundTelemetry{}, false
		}
		return OutboundTelemetry{
			Tag:             ob.Tag(),
			ChannelMode:     C.TypeAnyTLS,
			Transport:       TransportTCP,
			ActiveTransport: C.TypeAnyTLS,
			Quiesced:        false,
			Secured:         true,
		}, true
	}
	return OutboundTelemetry{}, false
}

func writeJSONError(w http.ResponseWriter, code int, message string) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(map[string]string{"message": message})
}

// aggregateActivePathLoss computes a sent-packet weighted average loss across live active paths
// so a single low-traffic probe path does not trigger false global instability alerts.
func aggregateActivePathLoss(paths []link.PathStat) (float64, bool) {
	var weightedSum float64
	var totalSent uint64
	var unweightedSum float64
	var count int
	for _, p := range paths {
		if !p.Active || p.Dead || !p.Known {
			continue
		}
		unweightedSum += p.Loss
		count++
		if p.Sent > 0 {
			weightedSum += p.Loss * float64(p.Sent)
			totalSent += p.Sent
		}
	}
	if count == 0 {
		return 0, false
	}
	if totalSent > 0 {
		return weightedSum / float64(totalSent), true
	}
	return unweightedSum / float64(count), true
}

func primaryActivePath(paths []link.PathStat) (link.PathStat, bool) {
	var best link.PathStat
	found := false
	for _, p := range paths {
		if !p.Active || p.Dead {
			continue
		}
		if !found || p.Sent > best.Sent {
			best = p
			found = true
		}
	}
	return best, found
}

func durationMs(d time.Duration) float64 {
	return float64(d) / float64(time.Millisecond)
}
