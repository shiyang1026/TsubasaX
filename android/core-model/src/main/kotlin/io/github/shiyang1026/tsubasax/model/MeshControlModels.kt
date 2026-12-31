package io.github.shiyang1026.tsubasax.model

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import java.util.Locale

@Serializable
data class MeshStatusResponse(
    @SerialName("configured")
    val configured: Boolean = false,
    @SerialName("endpoint")
    val endpoint: String = "",
    @SerialName("running")
    val running: Boolean = false,
    @SerialName("provider_mode")
    val providerMode: Boolean = false,
    @SerialName("allow_remote_manage")
    val allowRemoteManage: Boolean = false,
    @SerialName("low_memory")
    val lowMemory: Boolean = false,
    @SerialName("enable_dht")
    val enableDht: Boolean = false,
    @SerialName("primary")
    val primary: MeshNetworkView? = null,
    @SerialName("shares")
    val shares: List<MeshNetworkView> = emptyList(),
    @SerialName("exits")
    val exits: List<MeshExitSummary> = emptyList(),
)

@Serializable
data class MeshNetworkView(
    @SerialName("id")
    val id: String = "",
    @SerialName("is_share")
    val isShare: Boolean = false,
    @SerialName("self")
    val self: String = "",
    @SerialName("self_name")
    val selfName: String = "",
    @SerialName("digest")
    val digest: String = "",
    @SerialName("sent")
    val sent: Long = 0L,
    @SerialName("handed_on_bytes")
    val handedOnBytes: Long = 0L,
    @SerialName("in")
    val joined: Boolean = true,
    @SerialName("late")
    val late: Boolean = false,
    @SerialName("has_public_anchor")
    val hasPublicAnchor: Boolean? = null,
    @SerialName("can_manage")
    val canManage: Boolean? = null,
    @SerialName("pending_peer_count")
    val pendingPeerCount: Int? = null,
    @SerialName("inside")
    val inside: List<String> = emptyList(),
    @SerialName("nodes")
    val nodes: List<MeshPeerNode> = emptyList(),
    @SerialName("invitations")
    val invitations: List<MeshInvitation> = emptyList(),
    @SerialName("exits")
    val exits: List<MeshExitSummary> = emptyList(),
) {
    fun activeNodes(): List<MeshPeerNode> = nodes.filterNot { it.isRevoked() }

    fun selfNode(): MeshPeerNode? = nodes.firstOrNull { it.id == self }

    fun linkFromSelfTo(peerId: String): MeshPeerLink? = selfNode()?.links?.firstOrNull { it.to == peerId }

    fun effectiveHasPublicAnchor(): Boolean = hasPublicAnchor ?: nodes.any { it.at.isNotEmpty() && !it.isRevoked() }

    fun effectiveCanManage(): Boolean =
        canManage
            ?: if (!joined) {
                false
            } else {
                selfNode()?.let { node ->
                    !node.isRevoked() &&
                        !node.hasCapability("invited") &&
                        (node.hasCapability("admit") || node.hasCapability("admin") || node.hasCapability("own"))
                } ?: false
            }

    fun effectivePendingPeerCount(): Int =
        pendingPeerCount ?: nodes.count { it.id != self && !it.isRevoked() && it.isAwaitingSync() }

    fun eligibleRelayPeers(target: MeshPeerNode): List<MeshPeerNode> =
        activeNodes().filter { peer ->
            peer.id != self &&
                peer.id != target.id &&
                peer.name.isNotBlank() &&
                peer.name != target.name &&
                !peer.guest &&
                peer.hasCapability("relay")
        }
}

@Serializable
data class MeshPeerNode(
    @SerialName("id")
    val id: String = "",
    @SerialName("name")
    val name: String = "",
    @SerialName("can")
    val can: String = "",
    @SerialName("rank")
    val rank: Long = 0L,
    @SerialName("by")
    val by: String = "",
    @SerialName("inside")
    val inside: String = "",
    @SerialName("behind")
    val behind: List<String> = emptyList(),
    @SerialName("signed_at")
    val signedAt: List<String> = emptyList(),
    @SerialName("at")
    val at: List<String> = emptyList(),
    @SerialName("runs")
    val runs: String = "",
    @SerialName("said")
    val said: Long = 0L,
    @SerialName("links")
    val links: List<MeshPeerLink> = emptyList(),
    @SerialName("guest")
    val guest: Boolean = false,
    @SerialName("revoked")
    val revoked: Boolean = false,
    @SerialName("only")
    val only: List<MeshShareGrant> = emptyList(),
) {
    fun capabilityTokens(): Set<String> =
        can
            .split(',', ' ', '+')
            .map { it.trim().lowercase(Locale.ROOT) }
            .filter { it.isNotEmpty() }
            .toSet()

    fun hasCapability(token: String): Boolean = token.lowercase(Locale.ROOT) in capabilityTokens()

    fun isExitEligible(): Boolean = hasCapability("exit") && !isRevoked() && !hasCapability("invited")

    // Upstream tsubasa/mesh serializes mesh.Revoked as "out".
    fun isRevoked(): Boolean = revoked || hasCapability("out") || hasCapability("revoked")

    fun isAwaitingSync(): Boolean = name.isBlank() || inside.isBlank()

    fun shortFingerprint(): String = id.trim().take(8)

    fun internalFqdn(): String = if (name.isBlank()) id else "$name.internal"
}

@Serializable
data class MeshPeerLink(
    @SerialName("to")
    val to: String = "",
    @SerialName("name")
    val name: String = "",
    @SerialName("rtt_ms")
    val rttMs: Double = 0.0,
    @SerialName("loss")
    val loss: Double = 0.0,
    @SerialName("rate_mbps")
    val rateMbps: Double = 0.0,
    @SerialName("via")
    val via: Boolean = false,
    @SerialName("by")
    val by: String? = null,
)

@Serializable
data class MeshInvitation(
    @SerialName("id")
    val id: String = "",
    @SerialName("can")
    val can: String = "",
    @SerialName("until")
    val until: String = "",
    @SerialName("guest")
    val guest: Boolean = false,
    @SerialName("only")
    val only: List<MeshShareGrant> = emptyList(),
)

@Serializable
data class MeshShareGrant(
    @SerialName("of")
    val of: String = "",
    @SerialName("what")
    val what: String = "",
)

@Serializable
data class MeshExitSummary(
    @SerialName("id")
    val id: String = "",
    @SerialName("name")
    val name: String = "",
    @SerialName("network")
    val network: String = "",
    @SerialName("relay_eligible")
    val relayEligible: Boolean = false,
)

@Serializable
data class MeshCreateRequest(
    @SerialName("name")
    val name: String? = null,
    @SerialName("can")
    val can: String? = null,
)

@Serializable
data class MeshCreateResponse(
    @SerialName("owner_key")
    val ownerKey: String = "",
    @SerialName("network")
    val network: String = "",
    @SerialName("name")
    val name: String = "",
    @SerialName("self")
    val self: String = "",
)

@Serializable
data class MeshJoinRequest(
    @SerialName("line")
    val line: String,
    @SerialName("name")
    val name: String? = null,
)

@Serializable
data class MeshJoinResponse(
    @SerialName("kind")
    val kind: String = "",
    @SerialName("id")
    val id: String = "",
    @SerialName("name")
    val name: String = "",
)

@Serializable
data class MeshInviteRequest(
    @SerialName("can")
    val can: String? = null,
    @SerialName("at")
    val at: List<String> = emptyList(),
    @SerialName("owner_key")
    val ownerKey: String? = null,
)

@Serializable
data class MeshInviteResponse(
    @SerialName("line")
    val line: String = "",
)

@Serializable
data class MeshShareRequest(
    @SerialName("targets")
    val targets: List<String> = emptyList(),
    @SerialName("only")
    val only: List<MeshShareGrant> = emptyList(),
    @SerialName("owner_key")
    val ownerKey: String? = null,
)

@Serializable
data class MeshShareResponse(
    @SerialName("line")
    val line: String = "",
)

@Serializable
data class MeshChangeRequest(
    @SerialName("who")
    val who: String,
    @SerialName("name")
    val name: String? = null,
    @SerialName("can")
    val can: String? = null,
    @SerialName("behind")
    val behind: List<String>? = null,
    @SerialName("at")
    val at: List<String>? = null,
    @SerialName("only")
    val only: List<MeshShareGrant>? = null,
    @SerialName("owner_key")
    val ownerKey: String? = null,
)

@Serializable
data class MeshRevokeRequest(
    @SerialName("who")
    val who: String,
    @SerialName("stay")
    val stay: List<String> = emptyList(),
    @SerialName("owner_key")
    val ownerKey: String? = null,
    @SerialName("dry_run")
    val dryRun: Boolean = false,
)

@Serializable
data class MeshRevokedMachine(
    @SerialName("ID")
    val id: String = "",
    @SerialName("Name")
    val name: String = "",
)

@Serializable
data class MeshRevokeResponse(
    @SerialName("ok")
    val ok: Boolean = false,
    @SerialName("with")
    val with: List<MeshRevokedMachine> = emptyList(),
)

@Serializable
data class MeshLeaveRequest(
    @SerialName("id")
    val id: String? = null,
)

@Serializable
data class MeshLeaveResponse(
    @SerialName("ok")
    val ok: Boolean = false,
    @SerialName("id")
    val id: String = "",
)

@Serializable
data class MeshServiceThing(
    @SerialName("port")
    val port: Int = 0,
    @SerialName("program")
    val program: String = "",
    @SerialName("speaks")
    val speaks: String = "",
    @SerialName("title")
    val title: String = "",
)

@Serializable
data class MeshNodeThingsResponse(
    @SerialName("node")
    val node: String = "",
    @SerialName("things")
    val things: List<MeshServiceThing> = emptyList(),
)

@Serializable
data class MeshControlErrorResponse(
    @SerialName("code")
    val code: String? = null,
    @SerialName("error")
    val error: String? = null,
    @SerialName("message")
    val message: String? = null,
    @SerialName("suggestion")
    val suggestion: String? = null,
    @SerialName("rolled_back")
    val rolledBack: Boolean? = null,
)

@Serializable
data class MeshRemoteGroupSummary(
    @SerialName("tag")
    val tag: String = "",
    @SerialName("now")
    val now: String = "",
)

@Serializable
data class MeshRemoteStatus(
    @SerialName("configured")
    val configured: Boolean = false,
    @SerialName("running")
    val running: Boolean = false,
    @SerialName("allow_remote_manage")
    val allowRemoteManage: Boolean = false,
    @SerialName("provider_mode")
    val providerMode: Boolean = false,
    @SerialName("low_memory")
    val lowMemory: Boolean = false,
    @SerialName("version")
    val version: String = "",
    @SerialName("self_name")
    val selfName: String = "",
    @SerialName("mode")
    val mode: String = "",
    @SerialName("selected_default")
    val selectedDefault: String = "",
    @SerialName("active_connections")
    val activeConnections: Int = 0,
    @SerialName("upload_total")
    val uploadTotal: Long = 0L,
    @SerialName("download_total")
    val downloadTotal: Long = 0L,
    @SerialName("groups")
    val groups: List<MeshRemoteGroupSummary> = emptyList(),
    @SerialName("pending_commit_id")
    val pendingCommitId: String = "",
)

@Serializable
data class MeshRemoteServerUser(
    @SerialName("name")
    val name: String = "",
    @SerialName("sessions")
    val sessions: Int = 0,
    @SerialName("flows")
    val flows: Int = 0,
    @SerialName("bytes_from_client")
    val bytesFromClient: Long = 0L,
    @SerialName("bytes_to_client")
    val bytesToClient: Long = 0L,
    @SerialName("since")
    val since: String = "",
)

@Serializable
data class MeshRemoteServerFlow(
    @SerialName("user")
    val user: String = "",
    @SerialName("kind")
    val kind: String = "",
    @SerialName("to")
    val to: String = "",
    @SerialName("bytes_from_client")
    val bytesFromClient: Long = 0L,
    @SerialName("bytes_to_client")
    val bytesToClient: Long = 0L,
    @SerialName("opened")
    val opened: String = "",
)

data class MeshRemoteServerObservation(
    val users: List<MeshRemoteServerUser> = emptyList(),
    val flows: List<MeshRemoteServerFlow> = emptyList(),
    val flowsSupported: Boolean = true,
) {
    val userCount: Int
        get() = users.size

    val activeFlowCount: Int
        get() = if (flowsSupported) flows.size else users.sumOf { it.flows.coerceAtLeast(0) }

    val totalBytesFromClient: Long
        get() = users.sumOf { it.bytesFromClient.coerceAtLeast(0L) }

    val totalBytesToClient: Long
        get() = users.sumOf { it.bytesToClient.coerceAtLeast(0L) }
}

@Serializable
data class MeshRemoteSwitchRequest(
    @SerialName("group")
    val group: String,
    @SerialName("target")
    val target: String,
    @SerialName("prewarm")
    val prewarm: Boolean = true,
    @SerialName("force")
    val force: Boolean = false,
    @SerialName("timeout_ms")
    val timeoutMs: Int = TsubasaConstants.DEFAULT_SELECTOR_SWITCH_TIMEOUT_MS,
)

@Serializable
data class MeshRemoteSwitchResult(
    @SerialName("switched")
    val switched: Boolean = false,
    @SerialName("confirmed")
    val confirmed: Boolean = false,
    @SerialName("rolled_back")
    val rolledBack: Boolean = false,
    @SerialName("commit_id")
    val commitId: String = "",
    @SerialName("group")
    val group: String = "",
    @SerialName("previous")
    val previous: String = "",
    @SerialName("target")
    val target: String = "",
    @SerialName("prewarmed")
    val prewarmed: Boolean = false,
    @SerialName("forced")
    val forced: Boolean = false,
    @SerialName("reason")
    val reason: String = "",
)
