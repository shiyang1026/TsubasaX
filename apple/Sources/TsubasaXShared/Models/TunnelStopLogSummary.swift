import Foundation

public extension CoreStatusSnapshot {
    func tunnelStopLogContext(stopReason: Int) -> [String: String] {
        var context: [String: String] = [
            "reason": "\(stopReason)",
            "inner_up": "\(max(0, uploadTotal))",
            "inner_down": "\(max(0, downloadTotal))",
        ]
        if let telemetry = primaryTsubasaTelemetry {
            appendTsubasaSummary(from: telemetry, into: &context)
        }
        return context
    }

    private func appendTsubasaSummary(
        from telemetry: TsubasaOutboundTelemetry,
        into context: inout [String: String]
    ) {
        context["channel_mode"] = telemetry.channelMode
        context["wire_up"] = "\(telemetry.bytesUp)"
        context["wire_down"] = "\(telemetry.bytesDown)"
        if uploadTotal > 0, telemetry.bytesUp > 0 {
            context["up_ratio"] = String(format: "%.2fx", Double(telemetry.bytesUp) / Double(uploadTotal))
        }
        if downloadTotal > 0, telemetry.bytesDown > 0 {
            context["down_ratio"] = String(format: "%.2fx", Double(telemetry.bytesDown) / Double(downloadTotal))
        }
        context["min_rtt_ms"] = String(format: "%.1f", telemetry.minRTTMS)
        context["rtt_ms"] = String(format: "%.1f", telemetry.rttMS)
        context["btlbw_mbps"] = String(format: "%.2f", telemetry.btlBwMbps)
        context["loss_pct"] = String(format: "%.2f%%", telemetry.lossRate * 100)
        context["max_wire"] = "\(telemetry.maxWire)"
        if telemetry.fecEnabled || telemetry.fecDelivered > 0 {
            context["fec_delivered"] = "\(telemetry.fecDelivered)"
            context["fec_recovered"] = "\(telemetry.fecRecovered)"
        }
        if let activePath = telemetry.primaryActivePath {
            appendPathSummary(from: activePath, into: &context)
        }
    }

    private func appendPathSummary(
        from path: TsubasaPathTelemetry,
        into context: inout [String: String]
    ) {
        context["path_sent"] = "\(path.sent)"
        context["path_recv"] = "\(path.received)"
        if let pressed = path.pressed {
            context["path_pressed"] = pressed ? "true" : "false"
        }
        if path.known {
            context["path_loss_out_pct"] = String(format: "%.2f%%", (path.lossRate ?? 0) * 100)
        }
        if path.inKnown == true {
            context["path_loss_in_pct"] = String(format: "%.2f%%", (path.lossInRate ?? 0) * 100)
        }
    }
}
