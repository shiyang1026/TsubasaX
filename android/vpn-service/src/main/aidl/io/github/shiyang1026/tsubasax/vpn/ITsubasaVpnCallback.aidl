package io.github.shiyang1026.tsubasax.vpn;

interface ITsubasaVpnCallback {
    oneway void onStateChanged(
        int stateCode,
        String activeNodeName,
        String outboundMode,
        long connectedSinceEpochMs,
        String lastError
    );

    oneway void onTelemetryUpdated(
        String statusSnapshotJson,
        long uploadSpeedBps,
        long downloadSpeedBps
    );

    oneway void onVpnRevoked();
}
