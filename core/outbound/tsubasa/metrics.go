package tsubasa

import (
	"fmt"
	"io"

	"github.com/AFK-in-RL/tsubasa/mesh"

	"github.com/shiyang1026/TsubasaX/core/engine"
	"github.com/shiyang1026/TsubasaX/core/internal/controlapi"
)

func WritePrometheusMetrics(w io.Writer, deps engine.ControlDeps) {
	if w == nil {
		return
	}

	type outboundMetricRow struct {
		label string
		snap  OutboundTelemetry
	}
	var items []outboundMetricRow
	if deps.Outbounds != nil {
		for _, ob := range deps.Outbounds.Outbounds() {
			if snap, ok := buildTelemetryEntry(ob, deps.Outbounds); ok {
				items = append(items, outboundMetricRow{
					label: controlapi.EscapePrometheusLabel(snap.Tag),
					snap:  snap,
				})
			}
		}
	}

	if len(items) > 0 {
		_, _ = fmt.Fprintln(w, "# HELP tsubasax_tsubasa_rtt_seconds Current measured RTT in seconds for each tsubasa outbound.")
		_, _ = fmt.Fprintln(w, "# TYPE tsubasax_tsubasa_rtt_seconds gauge")
		for _, row := range items {
			_, _ = fmt.Fprintf(w, "tsubasax_tsubasa_rtt_seconds{tag=\"%s\"} %.6f\n", row.label, row.snap.RTTms/1000.0)
		}

		_, _ = fmt.Fprintln(w, "# HELP tsubasax_tsubasa_loss_ratio Current packet loss ratio (0..1) for each tsubasa outbound.")
		_, _ = fmt.Fprintln(w, "# TYPE tsubasax_tsubasa_loss_ratio gauge")
		for _, row := range items {
			_, _ = fmt.Fprintf(w, "tsubasax_tsubasa_loss_ratio{tag=\"%s\"} %.6f\n", row.label, row.snap.LossRate)
		}

		_, _ = fmt.Fprintln(w, "# HELP tsubasax_tsubasa_btlbw_bps Estimated bottleneck bandwidth in bits per second.")
		_, _ = fmt.Fprintln(w, "# TYPE tsubasax_tsubasa_btlbw_bps gauge")
		for _, row := range items {
			_, _ = fmt.Fprintf(w, "tsubasax_tsubasa_btlbw_bps{tag=\"%s\"} %.2f\n", row.label, row.snap.BtlBwMbps*1e6)
		}

		_, _ = fmt.Fprintln(w, "# HELP tsubasax_tsubasa_fec_recovered_total Total packets recovered by FEC.")
		_, _ = fmt.Fprintln(w, "# TYPE tsubasax_tsubasa_fec_recovered_total counter")
		for _, row := range items {
			_, _ = fmt.Fprintf(w, "tsubasax_tsubasa_fec_recovered_total{tag=\"%s\"} %d\n", row.label, row.snap.FECRecovered)
		}

		_, _ = fmt.Fprintln(w, "# HELP tsubasax_tsubasa_fallback_total Total fallback activations for each logical outbound.")
		_, _ = fmt.Fprintln(w, "# TYPE tsubasax_tsubasa_fallback_total counter")
		for _, row := range items {
			_, _ = fmt.Fprintf(w, "tsubasax_tsubasa_fallback_total{tag=\"%s\"} %d\n", row.label, row.snap.FallbackCount)
		}

		var scored []outboundMetricRow
		for _, row := range items {
			if row.snap.ScoreAvailable {
				scored = append(scored, row)
			}
		}
		if len(scored) > 0 {
			_, _ = fmt.Fprintln(w, "# HELP tsubasax_tsubasa_score_points Two-minute rolling link quality score (0..100).")
			_, _ = fmt.Fprintln(w, "# TYPE tsubasax_tsubasa_score_points gauge")
			for _, row := range scored {
				_, _ = fmt.Fprintf(w, "tsubasax_tsubasa_score_points{tag=\"%s\"} %d\n", row.label, row.snap.ScorePoints)
			}
		}
	}

	if deps.Endpoints == nil {
		return
	}
	type meshMetricRow struct {
		label   string
		running int
		peers   int
		relayed uint64
	}
	var rows []meshMetricRow
	for _, raw := range deps.Endpoints.Endpoints() {
		ep, ok := raw.(*MeshEndpoint)
		if !ok {
			continue
		}
		row := meshMetricRow{label: controlapi.EscapePrometheusLabel(ep.Tag())}
		if snap := ep.routeSnap.Load(); snap != nil && len(snap.instances) > 0 {
			row.running = 1
			for _, inst := range snap.instances {
				st := inst.mesh.State()
				for _, n := range st.Nodes {
					if n.Cert.Can&(mesh.Revoked|mesh.Invited) == 0 {
						row.peers++
					}
				}
				row.relayed += st.Handed
			}
		}
		rows = append(rows, row)
	}
	if len(rows) == 0 {
		return
	}

	_, _ = fmt.Fprintln(w, "# HELP tsubasax_mesh_running Whether the mesh endpoint has at least one active network (0 or 1).")
	_, _ = fmt.Fprintln(w, "# TYPE tsubasax_mesh_running gauge")
	for _, r := range rows {
		_, _ = fmt.Fprintf(w, "tsubasax_mesh_running{tag=\"%s\"} %d\n", r.label, r.running)
	}

	_, _ = fmt.Fprintln(w, "# HELP tsubasax_mesh_peers_total Total peers across active mesh networks.")
	_, _ = fmt.Fprintln(w, "# TYPE tsubasax_mesh_peers_total gauge")
	for _, r := range rows {
		_, _ = fmt.Fprintf(w, "tsubasax_mesh_peers_total{tag=\"%s\"} %d\n", r.label, r.peers)
	}

	_, _ = fmt.Fprintln(w, "# HELP tsubasax_mesh_relayed_bytes_total Total bytes relayed on behalf of other mesh peers.")
	_, _ = fmt.Fprintln(w, "# TYPE tsubasax_mesh_relayed_bytes_total counter")
	for _, r := range rows {
		_, _ = fmt.Fprintf(w, "tsubasax_mesh_relayed_bytes_total{tag=\"%s\"} %d\n", r.label, r.relayed)
	}
}
