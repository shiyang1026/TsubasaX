package tsubasa

import (
	"encoding/json"
	"net/http"
	"strings"
	"time"

	"github.com/AFK-in-RL/tsubasa/link"
	"github.com/sagernet/sing-box/adapter"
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
	Tag                string          `json:"tag"`
	ChannelMode        string          `json:"channel_mode"`
	Transport          string          `json:"transport"`
	ActiveTransport    string          `json:"active_transport"`
	Quiesced           bool            `json:"quiesced"`
	ActiveConnections  int64           `json:"active_connections"`
	OpenStreams        int             `json:"open_streams"`
	StreamsAvailable   bool            `json:"streams_available"`
	DatagramsAvailable bool            `json:"datagrams_available"`
	RTTms              float64         `json:"rtt_ms"`
	MinRTTms           float64         `json:"min_rtt_ms"`
	BtlBwMbps          float64         `json:"btlbw_mbps"`
	LossRate           float64         `json:"loss_rate"`
	FECEnabled         bool            `json:"fec_enabled"`
	HARQEnabled        bool            `json:"harq_enabled"`
	FECDelivered       uint64          `json:"fec_delivered"`
	FECRecovered       uint64          `json:"fec_recovered"`
	FECRepairRate      float64         `json:"fec_repair_rate"`
	MaxWire            int             `json:"max_wire"`
	WindowLo           int             `json:"window_lo"`
	WindowHi           int             `json:"window_hi"`
	BytesUp            uint64          `json:"bytes_up"`
	BytesDown          uint64          `json:"bytes_down"`
	Secured            bool            `json:"secured"`
	ActiveServer       string          `json:"active_server"`
	QuiesceCount       uint64          `json:"quiesce_count"`
	FallbackCount      uint64          `json:"fallback_count"`
	Paths              []PathTelemetry `json:"paths,omitempty"`
	Hops               []HopTelemetry  `json:"hops,omitempty"`
}

type TelemetryResponse struct {
	Outbounds []OutboundTelemetry `json:"outbounds"`
}

func (o *Outbound) Telemetry() OutboundTelemetry {
	o.mu.Lock()
	sess := o.session
	o.mu.Unlock()

	snap := OutboundTelemetry{
		Tag:               o.Tag(),
		ChannelMode:       "idle",
		Transport:         o.cfg.transport,
		ActiveTransport:   "idle",
		Quiesced:          sess == nil,
		ActiveConnections: o.activeConns.Load(),
		FECEnabled:        o.cfg.fec.Enabled,
		HARQEnabled:       o.cfg.fec.Enabled && o.cfg.fec.HARQ,
		ActiveServer:      o.activeServerAddr(sess),
		QuiesceCount:      o.quiesceCount.Load(),
		FallbackCount:     o.fallbackCount.Load(),
	}

	if sess == nil {
		o.statsMu.Lock()
		snap.BytesUp = o.archivedBytesUp
		snap.BytesDown = o.archivedBytesDn
		o.statsMu.Unlock()
		return snap
	}

	snap.ChannelMode = sess.activeMode
	switch {
	case sess.streamClient != nil:
		snap.ActiveTransport = sess.activeMode
		// Upstream StreamClient completes X25519 + ML-KEM-768 upgrade before Start returns.
		snap.Secured = true
	case o.cfg.transport == TransportFakeTCP:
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
			if p, ok := primaryActivePath(rawPaths); ok && p.Known {
				snap.LossRate = p.Loss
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
		if sess.streamClient == nil {
			snap.Secured = st.Secured
		}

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
				tsOb, ok := ob.(*Outbound)
				if !ok {
					continue
				}
				if tagFilter != "" && tsOb.Tag() != tagFilter {
					continue
				}
				items = append(items, tsOb.Telemetry())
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

func writeJSONError(w http.ResponseWriter, code int, message string) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(map[string]string{"message": message})
}

func primaryActivePath(paths []link.PathStat) (link.PathStat, bool) {
	var best link.PathStat
	found := false
	for _, p := range paths {
		if !p.Active {
			continue
		}
		if !found || (p.Known && (!best.Known || p.Loss > best.Loss)) {
			best = p
			found = true
		}
	}
	return best, found
}

func durationMs(d time.Duration) float64 {
	return float64(d) / float64(time.Millisecond)
}
