package io.github.shiyang1026.tsubasax.model

enum class MeshPeerStatus {
    SELF,
    AWAITING_HANDSHAKE,
    ONLINE_DIRECT,
    ONLINE_RELAY,
    OFFLINE,
}

enum class MeshConnectivityDiagnostic {
    NEEDS_DHT,
    SUGGEST_PUBLIC_ANCHOR,
    HEALTHY,
}

object MeshDiagnostics {
    fun resolvePeerStatus(
        node: MeshPeerNode,
        isSelf: Boolean,
        inNetwork: Boolean,
        link: MeshPeerLink?,
    ): MeshPeerStatus =
        when {
            node.isRevoked() -> MeshPeerStatus.OFFLINE
            isSelf -> MeshPeerStatus.SELF
            link != null && link.via -> MeshPeerStatus.ONLINE_RELAY
            link != null -> MeshPeerStatus.ONLINE_DIRECT
            !inNetwork || node.isAwaitingSync() -> MeshPeerStatus.AWAITING_HANDSHAKE
            else -> MeshPeerStatus.OFFLINE
        }

    inline fun resolveNodeDisplayTitle(
        node: MeshPeerNode,
        pendingNameFormatter: (shortFingerprint: String) -> String,
    ): String {
        if (node.name.isNotBlank()) return node.internalFqdn()
        return pendingNameFormatter(node.shortFingerprint())
    }

    fun resolveConnectivityDiagnostic(
        status: MeshStatusResponse,
        enableDht: Boolean,
    ): MeshConnectivityDiagnostic {
        val primary = status.primary
        if (primary != null) {
            if (primary.selfNode()?.isRevoked() == true) return MeshConnectivityDiagnostic.HEALTHY
            val hasAnchor = primary.effectiveHasPublicAnchor()
            if (hasAnchor) return MeshConnectivityDiagnostic.HEALTHY
            val activeRemotePeers = primary.nodes.filter { it.id != primary.self && !it.isRevoked() }
            val hasPending = !primary.joined || primary.effectivePendingPeerCount() > 0
            val hasOtherOrPending = activeRemotePeers.isNotEmpty() || hasPending
            if (!enableDht && hasOtherOrPending) {
                return MeshConnectivityDiagnostic.NEEDS_DHT
            }
            val hasOfflineOrPending = hasPending || activeRemotePeers.any { primary.linkFromSelfTo(it.id) == null }
            if (enableDht && hasOfflineOrPending) {
                return MeshConnectivityDiagnostic.SUGGEST_PUBLIC_ANCHOR
            }
            return MeshConnectivityDiagnostic.HEALTHY
        }
        val shareNeedsDht =
            !enableDht &&
                status.shares.any { share ->
                    !share.effectiveHasPublicAnchor() &&
                        (!share.joined || share.nodes.any { it.id != share.self && !it.isRevoked() })
                }
        return if (shareNeedsDht) MeshConnectivityDiagnostic.NEEDS_DHT else MeshConnectivityDiagnostic.HEALTHY
    }
}
