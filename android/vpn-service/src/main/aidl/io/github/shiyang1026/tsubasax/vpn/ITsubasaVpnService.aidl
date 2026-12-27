package io.github.shiyang1026.tsubasax.vpn;

import io.github.shiyang1026.tsubasax.vpn.ITsubasaVpnCallback;

interface ITsubasaVpnService {
    void registerCallback(ITsubasaVpnCallback callback);
    void unregisterCallback(ITsubasaVpnCallback callback);

    void startTunnelFromFile(
        String configFilePath,
        String activeNodeName,
        String outboundMode,
        boolean allowLan
    );

    void startTunnel(
        String configJson,
        String activeNodeName,
        String outboundMode,
        boolean allowLan
    );

    void stopTunnel();

    int getTunnelState();
    String getActiveNodeName();
    String getOutboundMode();
    long getConnectedSinceEpochMs();
    String getLastError();

    String getStatusSnapshotJson();
    String getGroupsSnapshotJson();
    String getConnectionsSnapshotJson(int limit);

    void setOutboundMode(String mode);
    void selectOutbound(String groupTag, String outboundTag);
    void closeConnection(String connectionId);
    void closeAllConnections();
    String closeMatchingConnectionsJson(String requestJson);

    int urlTestOutbound(String tag, String testUrl, int timeoutMs);
    String urlTestGroupJson(String groupTag, String testUrl, int timeoutMs);
    String tryRuleJson(String domain, String ip, String network, String process, int port);
    String getDnsDecisionsJson(int limit);
    String invokeControlRoute(String method, String pathAndQuery, String bodyJson);

    void resetNetwork();
    long readVpnProcessFootprint();
    String getRecentLogs(int limit);
    void clearLogs();
}
