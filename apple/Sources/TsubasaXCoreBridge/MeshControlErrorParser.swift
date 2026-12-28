import Foundation
import TsubasaXShared

public struct MeshStructuredErrorPayload: Codable, Sendable, Equatable {
    public let code: String?
    public let message: String?
    public let error: String?
    public let suggestion: String?

    public init(
        code: String? = nil,
        message: String? = nil,
        error: String? = nil,
        suggestion: String? = nil
    ) {
        self.code = code
        self.message = message
        self.error = error
        self.suggestion = suggestion
    }
}

public enum MeshControlErrorParser {
    public static func parseHTTPResponse(statusCode: Int, data: Data) -> MeshControlClientError {
        if let payload = decodePayload(from: data) {
            return mapPayload(payload, statusCode: statusCode)
        }
        let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return classifyRawMessage(raw, statusCode: statusCode)
    }

    public static func classify(_ error: any Error) -> MeshControlClientError {
        if let meshErr = error as? MeshControlClientError {
            return meshErr
        }
        return classifyRawMessage(error.localizedDescription, statusCode: nil)
    }

    public static func friendlyDescription(code: String, message: String, suggestion: String?) -> String {
        let normalizedCode = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanSuggestion = suggestion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch normalizedCode {
        case "invalid_node_name":
            if !cleanSuggestion.isEmpty {
                return "设备名称格式不合法（仅支持小写字母、数字与连字符），建议改为「\(cleanSuggestion)」"
            }
            return "设备名称格式不合法，仅支持小写英文字母（a-z）、数字（0-9）与连字符（-）"
        case "name_conflict":
            return "该设备名称在网络中已被占用，请更换其他名称"
        case "already_joined":
            return "当前设备已加入私有网络，请先退出当前网络后再重试"
        case "not_joined", "network_not_found":
            return "当前尚未加入设备网络或目标网络不存在"
        case "invalid_join_line":
            return "邀请码或临时分享码无效，请核对后重新粘贴"
        case "mesh_not_configured":
            return "设备组网模块尚未就绪，请重新连接后重试"
        case "owner_key_required":
            return "该操作需要管理员权限或有效的所有者密钥"
        case "invalid_request":
            return "请求参数无效，请检查输入内容后重试"
        case "io_error":
            return "设备组网状态读写失败，请稍后重试"
        default:
            let cleaned = stripInternalPrefixes(message)
            return cleaned.isEmpty ? "设备组网操作失败，请稍后重试" : TsubasaXLogging.redactText(cleaned)
        }
    }

    static func classifyRawMessage(_ raw: String, statusCode: Int?) -> MeshControlClientError {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveStatus = statusCode ?? extractStatusCode(from: trimmed)
        if let jsonData = extractEmbeddedJSON(from: trimmed),
           let payload = decodePayload(from: jsonData)
        {
            return mapPayload(payload, statusCode: effectiveStatus)
        }

        let stripped = stripInternalPrefixes(trimmed)
        let inferredCode = inferCode(from: stripped, statusCode: effectiveStatus)
        if let inferredCode {
            let suggestion = inferredCode == "invalid_node_name"
                ? extractQuotedName(from: stripped).map { MeshNodeNameValidator.normalize($0, fallback: "machine") }
                : nil
            return .apiError(
                code: inferredCode,
                message: stripped,
                suggestion: suggestion,
                statusCode: effectiveStatus
            )
        }
        if let effectiveStatus {
            return .apiError(code: "", message: stripped, suggestion: nil, statusCode: effectiveStatus)
        }
        let safe = TsubasaXLogging.redactText(stripped)
        return .transport(safe.isEmpty ? "设备组网操作失败，请稍后重试" : safe)
    }

    private static func mapPayload(_ payload: MeshStructuredErrorPayload, statusCode: Int?) -> MeshControlClientError {
        let code = payload.code?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawMsg = firstNonEmpty(payload.message, payload.error) ?? ""
        let cleanSuggestion = payload.suggestion?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveSuggestion = (cleanSuggestion?.isEmpty == false) ? cleanSuggestion : nil

        if !code.isEmpty {
            return .apiError(code: code, message: rawMsg, suggestion: effectiveSuggestion, statusCode: statusCode)
        }
        if let inferred = inferCode(from: rawMsg, statusCode: statusCode) {
            let fallbackSuggestion = effectiveSuggestion ?? (
                inferred == "invalid_node_name"
                    ? extractQuotedName(from: rawMsg).map { MeshNodeNameValidator.normalize($0, fallback: "machine") }
                    : nil
            )
            return .apiError(code: inferred, message: rawMsg, suggestion: fallbackSuggestion, statusCode: statusCode)
        }
        if let statusCode {
            return .apiError(code: "", message: rawMsg, suggestion: effectiveSuggestion, statusCode: statusCode)
        }
        let safe = TsubasaXLogging.redactText(stripInternalPrefixes(rawMsg))
        return .transport(safe.isEmpty ? "设备组网操作失败，请稍后重试" : safe)
    }

    private static func decodePayload(from data: Data) -> MeshStructuredErrorPayload? {
        guard !data.isEmpty,
              let decoded = try? JSONDecoder().decode(MeshStructuredErrorPayload.self, from: data)
        else {
            return nil
        }
        let hasAny = !(decoded.code ?? "").isEmpty
            || !(decoded.message ?? "").isEmpty
            || !(decoded.error ?? "").isEmpty
        return hasAny ? decoded : nil
    }

    private static func extractEmbeddedJSON(from raw: String) -> Data? {
        guard let start = raw.firstIndex(of: "{"),
              let end = raw.lastIndex(of: "}"),
              start < end
        else {
            return nil
        }
        return String(raw[start...end]).data(using: .utf8)
    }

    private static func inferCode(from message: String, statusCode: Int?) -> String? {
        let lower = message.lowercased()
        if lower.contains("invalid mesh node name") || lower.contains("is no name for a machine") {
            return "invalid_node_name"
        }
        if lower.contains("already joined") {
            return "already_joined"
        }
        if lower.contains("name conflict") || lower.contains("already exists") || lower.contains("name taken") {
            return "name_conflict"
        }
        if lower.contains("not configured") || lower.contains("mesh endpoint not found") || statusCode == 503 {
            return "mesh_not_configured"
        }
        if lower.contains("not joined") || lower.contains("network not found") || lower.contains("no primary network") {
            return "not_joined"
        }
        if lower.contains("owner key") || lower.contains("owner_key") {
            return "owner_key_required"
        }
        if lower.contains("join line") || lower.contains("invalid invitation") || lower.contains("invalid share") {
            return "invalid_join_line"
        }
        return nil
    }

    private static func stripInternalPrefixes(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip Go InvokeControlRoute prefix: `control route POST "/tsubasax/..." failed with status 400: <detail>`
        if text.hasPrefix("control route "), let marker = text.range(of: " failed with status ") {
            let afterStatus = text[marker.upperBound...]
            if let colon = afterStatus.firstIndex(of: ":") {
                text = String(afterStatus[afterStatus.index(after: colon)...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        // Strip desktop ControlAPIError prefix: `控制接口返回 HTTP 400：<detail>`
        for prefix in ["控制接口返回 HTTP ", "HTTP "] where text.hasPrefix(prefix) {
            if let colon = text.firstIndex(where: { $0 == "：" || $0 == ":" }) {
                text = String(text[text.index(after: colon)...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return text
    }

    private static func extractStatusCode(from raw: String) -> Int? {
        for marker in [" failed with status ", "控制接口返回 HTTP ", "HTTP "] {
            guard let range = raw.range(of: marker) else { continue }
            let digits = raw[range.upperBound...].prefix { $0.isASCII && $0.isNumber }
            if let code = Int(digits), (100...599).contains(code) {
                return code
            }
        }
        return nil
    }

    private static func extractQuotedName(from message: String) -> String? {
        guard let firstQuote = message.firstIndex(of: "\"") else { return nil }
        let rest = message[message.index(after: firstQuote)...]
        guard let secondQuote = rest.firstIndex(of: "\"") else { return nil }
        let value = String(rest[..<secondQuote]).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func firstNonEmpty(_ candidates: String?...) -> String? {
        for item in candidates {
            if let trimmed = item?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }
}
