package io.github.shiyang1026.tsubasax.vpn

import io.github.shiyang1026.tsubasax.logging.TsubasaXLogging
import io.github.shiyang1026.tsubasax.model.MeshControlErrorResponse
import io.github.shiyang1026.tsubasax.model.MeshNodeNameValidator
import io.github.shiyang1026.tsubasax.model.TsubasaJson
import kotlinx.serialization.SerializationException
import java.util.Locale

enum class MeshApiErrorCode {
    INVALID_NODE_NAME,
    NAME_CONFLICT,
    ALREADY_JOINED,
    NOT_JOINED,
    NETWORK_NOT_FOUND,
    INVALID_JOIN_LINE,
    MESH_NOT_CONFIGURED,
    OWNER_KEY_REQUIRED,
    INVALID_REQUEST,
    IO_ERROR,
    SERVICE_NOT_RUNNING,
    BIND_TIMEOUT,
    UNKNOWN,
}

class MeshApiException(
    val code: MeshApiErrorCode,
    val detail: String = "",
    val suggestion: String? = null,
    val httpStatus: Int? = null,
    userMessage: String,
) : IllegalStateException(userMessage)

internal object MeshErrorParser {
    private val CONTROL_ROUTE_PATTERN =
        Regex("""control route [A-Z]+ "[^"]*" failed with status (\d{3})(?::\s*(.*))?""", RegexOption.DOT_MATCHES_ALL)
    private val INTERNAL_WRAPPER_PREFIX =
        Regex("""^(?:VPN IPC call failed|Go core call [A-Za-z0-9_$.]+ failed|Failed to bind [A-Za-z0-9_$.]+):\s*""")
    private val QUOTED_VALUE_PATTERN = Regex(""""([^"]+)"""")

    fun parsePayloadIfError(rawBody: String): Throwable? {
        if (rawBody.isBlank()) return null
        val payload = decodeErrorPayload(rawBody) ?: return null
        val rawMsg =
            payload.message?.trim()?.ifEmpty { null }
                ?: payload.error?.trim()?.ifEmpty { null }
        val rawCode = payload.code?.trim()?.ifEmpty { null }
        if (payload.rolledBack == true) {
            val safe = TsubasaXLogging.redactUri(rawMsg ?: MeshRemoteSwitchRolledBackException.DEFAULT_MESSAGE)
            return MeshRemoteSwitchRolledBackException(safe)
        }
        if (rawCode == null && rawMsg == null) return null
        return buildStructuredException(
            rawCode = rawCode,
            rawDetail = rawMsg.orEmpty(),
            rawSuggestion = payload.suggestion,
            httpStatus = null,
        )
    }

    fun parseException(ex: Exception): Throwable {
        if (ex is MeshApiException ||
            ex is MeshRemoteManageDisabledException ||
            ex is MeshRemoteNotFoundException ||
            ex is MeshRemoteSwitchRolledBackException
        ) {
            return ex
        }
        val redacted = TsubasaXLogging.redactUri(ex.message.orEmpty()).trim()
        if (redacted.isEmpty()) {
            return MeshApiException(
                code = MeshApiErrorCode.UNKNOWN,
                userMessage = defaultMessageFor(MeshApiErrorCode.UNKNOWN, "", null),
            )
        }
        val routeMatch = CONTROL_ROUTE_PATTERN.find(redacted)
        val httpStatus = routeMatch?.groupValues?.getOrNull(1)?.toIntOrNull()
        val inner = stripInternalPrefixes(routeMatch?.groupValues?.getOrNull(2)?.trim() ?: redacted)
        val jsonPayload = decodeErrorPayload(inner)
        if (jsonPayload != null) {
            val rawMsg =
                jsonPayload.message?.trim()?.ifEmpty { null }
                    ?: jsonPayload.error?.trim()?.ifEmpty { null }
                    ?: ""
            if (jsonPayload.rolledBack == true) {
                return MeshRemoteSwitchRolledBackException(
                    TsubasaXLogging.redactUri(rawMsg.ifBlank { MeshRemoteSwitchRolledBackException.DEFAULT_MESSAGE }),
                )
            }
            return buildStructuredException(
                rawCode = jsonPayload.code,
                rawDetail = rawMsg,
                rawSuggestion = jsonPayload.suggestion,
                httpStatus = httpStatus,
            )
        }
        return buildStructuredException(
            rawCode = null,
            rawDetail = inner,
            rawSuggestion = null,
            httpStatus = httpStatus,
        )
    }

    private fun stripInternalPrefixes(raw: String): String {
        var current = raw.trim()
        while (true) {
            val stripped = INTERNAL_WRAPPER_PREFIX.replaceFirst(current, "").trim()
            if (stripped == current) break
            current = stripped
        }
        return current
    }

    private fun buildStructuredException(
        rawCode: String?,
        rawDetail: String,
        rawSuggestion: String?,
        httpStatus: Int?,
    ): MeshApiException {
        val safeDetail = TsubasaXLogging.redactUri(rawDetail).trim()
        val code = resolveCode(rawCode = rawCode, detail = safeDetail, httpStatus = httpStatus)
        val suggestion =
            rawSuggestion
                ?.trim()
                ?.takeIf { it.isNotEmpty() && MeshNodeNameValidator.isValid(it) }
                ?: inferSuggestionIfInvalidName(code = code, detail = safeDetail)
        return MeshApiException(
            code = code,
            detail = safeDetail,
            suggestion = suggestion,
            httpStatus = httpStatus,
            userMessage = defaultMessageFor(code = code, detail = safeDetail, suggestion = suggestion),
        )
    }

    private fun decodeErrorPayload(raw: String): MeshControlErrorResponse? {
        val trimmed = raw.trim()
        val jsonSlice =
            when {
                trimmed.startsWith("{") -> trimmed
                else -> {
                    val start = trimmed.indexOf('{')
                    val end = trimmed.lastIndexOf('}')
                    if (start >= 0 && end > start) trimmed.substring(start, end + 1) else return null
                }
            }
        return try {
            TsubasaJson.codec.decodeFromString<MeshControlErrorResponse>(jsonSlice)
        } catch (_: SerializationException) {
            null
        }
    }

    private val DETAIL_KEYWORD_RULES: List<Pair<List<String>, MeshApiErrorCode>> =
        listOf(
            listOf("invalid mesh node name", "is no name for a machine") to MeshApiErrorCode.INVALID_NODE_NAME,
            listOf("already joined") to MeshApiErrorCode.ALREADY_JOINED,
            listOf("already exists") to MeshApiErrorCode.NAME_CONFLICT,
            listOf("not joined") to MeshApiErrorCode.NOT_JOINED,
            listOf("network not found", "no such network") to MeshApiErrorCode.NETWORK_NOT_FOUND,
            listOf("invalid mesh invitation", "invalid mesh share", "join line") to MeshApiErrorCode.INVALID_JOIN_LINE,
            listOf("tsubasa-mesh endpoint is not configured", "mesh endpoint is not configured") to
                MeshApiErrorCode.MESH_NOT_CONFIGURED,
            listOf("vpn core service is not running", "service not initialized") to
                MeshApiErrorCode.SERVICE_NOT_RUNNING,
            listOf("timed out binding", "unable to bind") to MeshApiErrorCode.BIND_TIMEOUT,
        )

    private fun resolveCode(
        rawCode: String?,
        detail: String,
        httpStatus: Int?,
    ): MeshApiErrorCode {
        mapMachineCode(rawCode)?.let { return it }
        val lower = detail.lowercase(Locale.ROOT)
        DETAIL_KEYWORD_RULES
            .firstOrNull { (needles, _) ->
                needles.any { lower.contains(it) }
            }?.let { return it.second }
        if (httpStatus == 409 && lower.contains("name")) return MeshApiErrorCode.NAME_CONFLICT
        if (isOwnerKeyDetail(lower)) return MeshApiErrorCode.OWNER_KEY_REQUIRED
        if (httpStatus == 500) return MeshApiErrorCode.IO_ERROR
        return MeshApiErrorCode.UNKNOWN
    }

    private fun isOwnerKeyDetail(lower: String): Boolean =
        lower.contains("owner") && (lower.contains("key") || lower.contains("permission") || lower.contains("denied"))

    private fun mapMachineCode(rawCode: String?): MeshApiErrorCode? =
        when (rawCode?.trim()?.lowercase(Locale.ROOT)) {
            "invalid_node_name" -> MeshApiErrorCode.INVALID_NODE_NAME
            "name_conflict" -> MeshApiErrorCode.NAME_CONFLICT
            "already_joined" -> MeshApiErrorCode.ALREADY_JOINED
            "not_joined" -> MeshApiErrorCode.NOT_JOINED
            "network_not_found" -> MeshApiErrorCode.NETWORK_NOT_FOUND
            "invalid_join_line" -> MeshApiErrorCode.INVALID_JOIN_LINE
            "mesh_not_configured" -> MeshApiErrorCode.MESH_NOT_CONFIGURED
            "owner_key_required" -> MeshApiErrorCode.OWNER_KEY_REQUIRED
            "invalid_request" -> MeshApiErrorCode.INVALID_REQUEST
            "io_error" -> MeshApiErrorCode.IO_ERROR
            else -> null
        }

    private fun inferSuggestionIfInvalidName(
        code: MeshApiErrorCode,
        detail: String,
    ): String? {
        if (code != MeshApiErrorCode.INVALID_NODE_NAME) return null
        val quoted = QUOTED_VALUE_PATTERN.find(detail)?.groupValues?.getOrNull(1) ?: return null
        return MeshNodeNameValidator.normalize(raw = quoted, fallback = MeshNodeNameValidator.DEFAULT_ANDROID_FALLBACK)
    }

    internal fun defaultMessageFor(
        code: MeshApiErrorCode,
        detail: String,
        suggestion: String?,
    ): String =
        when (code) {
            MeshApiErrorCode.INVALID_NODE_NAME ->
                if (suggestion != null) {
                    "设备名称格式不合法（仅支持小写字母、数字和 -，首尾不能为 -），建议使用：$suggestion"
                } else {
                    "设备名称格式不合法，仅支持小写字母、数字和连字符 -，首尾不能为 -（最多 63 字符）"
                }
            MeshApiErrorCode.NAME_CONFLICT -> "该设备名称已被网络中其他设备使用，请更换名称"
            MeshApiErrorCode.ALREADY_JOINED -> "当前设备已加入主网络，请先退出后再重新创建或加入"
            MeshApiErrorCode.NOT_JOINED -> "当前尚未加入设备网络"
            MeshApiErrorCode.NETWORK_NOT_FOUND -> "未找到对应的设备网络或临时分享"
            MeshApiErrorCode.INVALID_JOIN_LINE -> "邀请码或分享码无效，请核对后重试"
            MeshApiErrorCode.MESH_NOT_CONFIGURED -> "设备组网模块尚未就绪，请重新连接隧道后重试"
            MeshApiErrorCode.OWNER_KEY_REQUIRED -> "当前设备无管理权限，请填写网络根密钥后重试"
            MeshApiErrorCode.INVALID_REQUEST -> "请求参数不合法，请检查输入内容"
            MeshApiErrorCode.IO_ERROR -> "本地组网状态读写失败，请检查存储空间后重试"
            MeshApiErrorCode.SERVICE_NOT_RUNNING -> "VPN 隧道尚未就绪，请先建立连接后再操作"
            MeshApiErrorCode.BIND_TIMEOUT -> "连接后台 VPN 服务超时，请稍后重试"
            MeshApiErrorCode.UNKNOWN -> detail.ifBlank { "组网控制请求失败" }
        }
}
