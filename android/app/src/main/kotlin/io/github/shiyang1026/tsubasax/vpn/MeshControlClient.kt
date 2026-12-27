package io.github.shiyang1026.tsubasax.vpn

import io.github.shiyang1026.tsubasax.logging.TsubasaXLogging
import io.github.shiyang1026.tsubasax.model.ConnectionsSnapshot
import io.github.shiyang1026.tsubasax.model.GroupsSnapshot
import io.github.shiyang1026.tsubasax.model.MeshChangeRequest
import io.github.shiyang1026.tsubasax.model.MeshControlErrorResponse
import io.github.shiyang1026.tsubasax.model.MeshCreateRequest
import io.github.shiyang1026.tsubasax.model.MeshCreateResponse
import io.github.shiyang1026.tsubasax.model.MeshInviteRequest
import io.github.shiyang1026.tsubasax.model.MeshInviteResponse
import io.github.shiyang1026.tsubasax.model.MeshJoinRequest
import io.github.shiyang1026.tsubasax.model.MeshJoinResponse
import io.github.shiyang1026.tsubasax.model.MeshLeaveRequest
import io.github.shiyang1026.tsubasax.model.MeshLeaveResponse
import io.github.shiyang1026.tsubasax.model.MeshNodeThingsResponse
import io.github.shiyang1026.tsubasax.model.MeshRemoteServerFlow
import io.github.shiyang1026.tsubasax.model.MeshRemoteServerObservation
import io.github.shiyang1026.tsubasax.model.MeshRemoteServerUser
import io.github.shiyang1026.tsubasax.model.MeshRemoteStatus
import io.github.shiyang1026.tsubasax.model.MeshRemoteSwitchRequest
import io.github.shiyang1026.tsubasax.model.MeshRemoteSwitchResult
import io.github.shiyang1026.tsubasax.model.MeshRevokeRequest
import io.github.shiyang1026.tsubasax.model.MeshRevokeResponse
import io.github.shiyang1026.tsubasax.model.MeshShareRequest
import io.github.shiyang1026.tsubasax.model.MeshShareResponse
import io.github.shiyang1026.tsubasax.model.MeshStatusResponse
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.model.TsubasaJson
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.SerializationException
import kotlinx.serialization.encodeToString
import timber.log.Timber
import java.net.URLEncoder
import java.nio.charset.StandardCharsets

class MeshRemoteManageDisabledException(
    message: String = DEFAULT_MESSAGE,
) : IllegalStateException(message) {
    companion object {
        const val DEFAULT_MESSAGE = "对方未开启远程管理"
    }
}

class MeshRemoteNotFoundException(
    message: String = DEFAULT_MESSAGE,
) : IllegalStateException(message) {
    companion object {
        const val DEFAULT_MESSAGE = "远端不支持该接口"
    }
}

class MeshRemoteSwitchRolledBackException(
    message: String = DEFAULT_MESSAGE,
) : IllegalStateException(message) {
    companion object {
        const val DEFAULT_MESSAGE = "远端切换未确认，对端已触发自动回滚"
    }
}

class MeshControlClient(
    private val invokeRoute: suspend (method: String, pathAndQuery: String, bodyJson: String) -> String,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) : MeshControlGateway {
    override suspend fun fetchStatus(): Result<MeshStatusResponse> =
        callAndDecode(
            method = METHOD_GET,
            pathAndQuery = "${TsubasaConstants.MESH_CONTROL_PREFIX}/status",
            bodyJson = "",
        )

    override suspend fun createNetwork(request: MeshCreateRequest): Result<MeshCreateResponse> =
        callAndDecode(
            method = METHOD_POST,
            pathAndQuery = "${TsubasaConstants.MESH_CONTROL_PREFIX}/create",
            bodyJson = TsubasaJson.codec.encodeToString(request),
        )

    override suspend fun join(request: MeshJoinRequest): Result<MeshJoinResponse> =
        callAndDecode(
            method = METHOD_POST,
            pathAndQuery = "${TsubasaConstants.MESH_CONTROL_PREFIX}/join",
            bodyJson = TsubasaJson.codec.encodeToString(request),
        )

    override suspend fun invite(request: MeshInviteRequest): Result<MeshInviteResponse> =
        callAndDecode(
            method = METHOD_POST,
            pathAndQuery = "${TsubasaConstants.MESH_CONTROL_PREFIX}/invite",
            bodyJson = TsubasaJson.codec.encodeToString(request),
        )

    override suspend fun share(request: MeshShareRequest): Result<MeshShareResponse> =
        callAndDecode(
            method = METHOD_POST,
            pathAndQuery = "${TsubasaConstants.MESH_CONTROL_PREFIX}/share",
            bodyJson = TsubasaJson.codec.encodeToString(request),
        )

    override suspend fun changeNode(request: MeshChangeRequest): Result<Unit> =
        withContext(ioDispatcher) {
            runRedacted("${TsubasaConstants.MESH_CONTROL_PREFIX}/change") {
                val body = TsubasaJson.codec.encodeToString(request)
                val raw = invokeRoute(METHOD_POST, "${TsubasaConstants.MESH_CONTROL_PREFIX}/change", body)
                throwIfApiError(raw)
                Timber.tag(LOG_TAG).i("event=mesh_api_ok route=/change target=%s", request.who)
            }
        }

    override suspend fun revoke(request: MeshRevokeRequest): Result<MeshRevokeResponse> =
        callAndDecode(
            method = METHOD_POST,
            pathAndQuery = "${TsubasaConstants.MESH_CONTROL_PREFIX}/revoke",
            bodyJson = TsubasaJson.codec.encodeToString(request),
        )

    override suspend fun leave(request: MeshLeaveRequest): Result<MeshLeaveResponse> =
        callAndDecode(
            method = METHOD_POST,
            pathAndQuery = "${TsubasaConstants.MESH_CONTROL_PREFIX}/leave",
            bodyJson = TsubasaJson.codec.encodeToString(request),
        )

    override suspend fun fetchNodeThings(
        nodeName: String,
        networkId: String?,
    ): Result<MeshNodeThingsResponse> {
        val encodedNode = URLEncoder.encode(nodeName.trim(), StandardCharsets.UTF_8.name()).replace("+", "%20")
        val query =
            networkId
                ?.trim()
                ?.takeIf { it.isNotEmpty() }
                ?.let { "?network=${URLEncoder.encode(it, StandardCharsets.UTF_8.name())}" }
                .orEmpty()
        return callAndDecode(
            method = METHOD_GET,
            pathAndQuery = "${TsubasaConstants.MESH_CONTROL_PREFIX}/nodes/$encodedNode/things$query",
            bodyJson = "",
        )
    }

    override suspend fun getRemoteStatus(
        nodeName: String,
        networkId: String?,
    ): Result<MeshRemoteStatus> = callRemoteQuery(nodeName, "status", networkId)

    override suspend fun getRemoteProxies(
        nodeName: String,
        networkId: String?,
    ): Result<GroupsSnapshot> = callRemoteQuery(nodeName, "proxies", networkId)

    override suspend fun getRemoteConnections(
        nodeName: String,
        networkId: String?,
    ): Result<ConnectionsSnapshot> = callRemoteQuery(nodeName, "connections", networkId)

    override suspend fun getRemoteServerObservation(
        nodeName: String,
        networkId: String?,
    ): Result<MeshRemoteServerObservation> =
        withContext(ioDispatcher) {
            val usersRes = callRemoteList<MeshRemoteServerUser>(nodeName, "v1/users", networkId)
            val users = usersRes.getOrElse { return@withContext Result.failure(it) }
            val flowsRes = callRemoteList<MeshRemoteServerFlow>(nodeName, "v1/flows", networkId)
            val flowsSupported = flowsRes.isSuccess
            val flows =
                flowsRes.getOrElse { err ->
                    if (err is MeshRemoteNotFoundException) {
                        emptyList()
                    } else {
                        return@withContext Result.failure(err)
                    }
                }
            Result.success(
                MeshRemoteServerObservation(
                    users = users,
                    flows = flows,
                    flowsSupported = flowsSupported,
                ),
            )
        }

    override suspend fun switchRemoteOutbound(
        nodeName: String,
        group: String,
        target: String,
        networkId: String?,
        prewarm: Boolean,
        force: Boolean,
    ): Result<MeshRemoteSwitchResult> =
        withContext(ioDispatcher) {
            val cleanNode = nodeName.trim()
            val cleanGroup = group.trim()
            val cleanTarget = target.trim()
            if (cleanNode.isEmpty() || cleanGroup.isEmpty() || cleanTarget.isEmpty()) {
                return@withContext Result.failure(IllegalArgumentException("设备名称、策略组与目标出口不能为空"))
            }
            val path = buildRemotePath(cleanNode, "switch", networkId)
            val body =
                TsubasaJson.codec.encodeToString(
                    MeshRemoteSwitchRequest(
                        group = cleanGroup,
                        target = cleanTarget,
                        prewarm = prewarm,
                        force = force,
                    ),
                )
            try {
                val raw = invokeRoute(METHOD_POST, path, body)
                throwIfApiError(raw)
                val decoded = TsubasaJson.codec.decodeFromString<MeshRemoteSwitchResult>(raw)
                if (decoded.switched && decoded.confirmed) {
                    Timber.tag(LOG_TAG).i(
                        "event=mesh_remote_switch_succeeded node=%s group=%s previous=%s target=%s commit_id=%s",
                        cleanNode,
                        decoded.group.ifBlank { cleanGroup },
                        decoded.previous,
                        decoded.target.ifBlank { cleanTarget },
                        decoded.commitId,
                    )
                } else {
                    val safeReason = TsubasaXLogging.redactUri(decoded.reason.ifBlank { "not_confirmed" })
                    Timber.tag(LOG_TAG).w(
                        "event=mesh_remote_switch_failed node=%s group=%s target=%s rolled_back=%s err=%s",
                        cleanNode,
                        cleanGroup,
                        cleanTarget,
                        decoded.rolledBack,
                        safeReason,
                    )
                }
                Result.success(decoded)
            } catch (ex: CancellationException) {
                throw ex
            } catch (ex: Exception) {
                Result.failure(handleRemoteSwitchFailure(cleanNode, cleanGroup, cleanTarget, ex))
            }
        }

    private suspend inline fun <reified T> callRemoteQuery(
        nodeName: String,
        resource: String,
        networkId: String?,
    ): Result<T> =
        withContext(ioDispatcher) {
            val cleanNode = nodeName.trim()
            if (cleanNode.isEmpty()) {
                return@withContext Result.failure(IllegalArgumentException("目标设备名称不能为空"))
            }
            val path = buildRemotePath(cleanNode, resource, networkId)
            try {
                val raw = invokeRoute(METHOD_GET, path, "")
                throwIfApiError(raw)
                val decoded = TsubasaJson.codec.decodeFromString<T>(raw)
                Timber.tag(LOG_TAG).i(
                    "event=mesh_remote_queried node=%s resource=%s",
                    cleanNode,
                    resource,
                )
                Result.success(decoded)
            } catch (ex: CancellationException) {
                throw ex
            } catch (ex: Exception) {
                Result.failure(mapRemoteQueryFailure(cleanNode, resource, ex))
            }
        }

    private suspend inline fun <reified T> callRemoteList(
        nodeName: String,
        resource: String,
        networkId: String?,
    ): Result<List<T>> =
        withContext(ioDispatcher) {
            val cleanNode = nodeName.trim()
            if (cleanNode.isEmpty()) {
                return@withContext Result.failure(IllegalArgumentException("目标设备名称不能为空"))
            }
            val path = buildRemotePath(cleanNode, resource, networkId)
            try {
                val raw = invokeRoute(METHOD_GET, path, "")
                throwIfApiError(raw)
                val trimmed = raw.trim()
                val decoded =
                    if (trimmed.isEmpty() || trimmed == "null") {
                        emptyList()
                    } else {
                        TsubasaJson.codec.decodeFromString<List<T>>(trimmed)
                    }
                Timber.tag(LOG_TAG).i(
                    "event=mesh_remote_queried node=%s resource=%s count=%d",
                    cleanNode,
                    resource,
                    decoded.size,
                )
                Result.success(decoded)
            } catch (ex: CancellationException) {
                throw ex
            } catch (ex: Exception) {
                Result.failure(mapRemoteQueryFailure(cleanNode, resource, ex))
            }
        }

    private fun mapRemoteQueryFailure(
        cleanNode: String,
        resource: String,
        ex: Exception,
    ): Exception {
        val rawErr = ex.message.orEmpty()
        val forbidden = isRemoteManageForbidden(rawErr)
        val notFound = !forbidden && isRemoteNotFound(rawErr)
        val safeErr = TsubasaXLogging.redactUri(rawErr.ifBlank { "远端状态查询失败" })
        Timber.tag(LOG_TAG).w(
            "event=mesh_remote_query_failed node=%s resource=%s forbidden=%s not_found=%s err=%s",
            cleanNode,
            resource,
            forbidden,
            notFound,
            safeErr,
        )
        return when {
            forbidden -> MeshRemoteManageDisabledException()
            notFound -> MeshRemoteNotFoundException(safeErr)
            else -> IllegalStateException(safeErr)
        }
    }

    private fun handleRemoteSwitchFailure(
        nodeName: String,
        group: String,
        target: String,
        ex: Exception,
    ): Exception {
        val rawErr = ex.message.orEmpty()
        val forbidden = isRemoteManageForbidden(rawErr)
        val rolledBack =
            ex is MeshRemoteSwitchRolledBackException ||
                rawErr.contains("\"rolled_back\":true", ignoreCase = true) ||
                rawErr.contains("\"rolled_back\": true", ignoreCase = true)
        val safeErr = TsubasaXLogging.redactUri(rawErr.ifBlank { "远端出口切换失败" })
        Timber.tag(LOG_TAG).w(
            "event=mesh_remote_switch_failed node=%s group=%s target=%s forbidden=%s rolled_back=%s err=%s",
            nodeName,
            group,
            target,
            forbidden,
            rolledBack,
            safeErr,
        )
        return when {
            forbidden -> MeshRemoteManageDisabledException()
            rolledBack -> MeshRemoteSwitchRolledBackException(safeErr)
            else -> IllegalStateException(safeErr)
        }
    }

    private suspend inline fun <reified T> callAndDecode(
        method: String,
        pathAndQuery: String,
        bodyJson: String,
    ): Result<T> =
        withContext(ioDispatcher) {
            runRedacted(pathAndQuery) {
                val raw = invokeRoute(method, pathAndQuery, bodyJson)
                throwIfApiError(raw)
                val decoded = TsubasaJson.codec.decodeFromString<T>(raw)
                if (method != METHOD_GET) {
                    Timber.tag(LOG_TAG).i(
                        "event=mesh_api_ok method=%s route=%s",
                        method,
                        TsubasaXLogging.redactUri(pathAndQuery),
                    )
                }
                decoded
            }
        }

    private inline fun <T> runRedacted(
        route: String,
        block: () -> T,
    ): Result<T> =
        try {
            Result.success(block())
        } catch (ex: CancellationException) {
            throw ex
        } catch (ex: Exception) {
            val safeMessage = TsubasaXLogging.redactUri(ex.message ?: "组网控制请求失败")
            Timber.tag(LOG_TAG).w(
                "event=mesh_api_err route=%s err=%s",
                TsubasaXLogging.redactUri(route),
                safeMessage,
            )
            Result.failure(IllegalStateException(safeMessage))
        }

    private fun throwIfApiError(raw: String) {
        if (raw.isBlank()) return
        val err =
            try {
                TsubasaJson.codec.decodeFromString<MeshControlErrorResponse>(raw)
            } catch (_: SerializationException) {
                null
            }
        val msg = err?.error?.trim()?.ifEmpty { null } ?: err?.message?.trim()?.ifEmpty { null }
        if (err?.rolledBack == true) {
            val safe = TsubasaXLogging.redactUri(msg ?: MeshRemoteSwitchRolledBackException.DEFAULT_MESSAGE)
            throw MeshRemoteSwitchRolledBackException(safe)
        }
        if (msg != null) {
            throw IllegalStateException(TsubasaXLogging.redactUri(msg))
        }
    }

    private fun buildRemotePath(
        nodeName: String,
        action: String,
        networkId: String?,
    ): String {
        val encodedNode = URLEncoder.encode(nodeName, StandardCharsets.UTF_8.name()).replace("+", "%20")
        val query =
            networkId
                ?.trim()
                ?.takeIf { it.isNotEmpty() }
                ?.let { "?network=${URLEncoder.encode(it, StandardCharsets.UTF_8.name())}" }
                .orEmpty()
        return "${TsubasaConstants.MESH_CONTROL_PREFIX}/remote/$encodedNode/$action$query"
    }

    companion object {
        private const val LOG_TAG = "MeshControlClient"
        private const val METHOD_GET = "GET"
        private const val METHOD_POST = "POST"

        internal fun isRemoteManageForbidden(rawMessage: String): Boolean =
            rawMessage.contains("status 403", ignoreCase = true) ||
                rawMessage.contains("403 forbidden", ignoreCase = true) ||
                rawMessage.contains("remote management is disabled", ignoreCase = true) ||
                rawMessage.contains("remote_manage_disabled", ignoreCase = true)

        internal fun isRemoteNotFound(rawMessage: String): Boolean =
            rawMessage.contains("status 404", ignoreCase = true) ||
                rawMessage.contains("404 not found", ignoreCase = true) ||
                rawMessage.contains("404 page not found", ignoreCase = true) ||
                rawMessage.contains("unknown remote management endpoint", ignoreCase = true)
    }
}
