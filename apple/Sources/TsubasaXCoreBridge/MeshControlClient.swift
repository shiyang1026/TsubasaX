import Foundation
import OSLog
import TsubasaXShared

public protocol MeshControlTransport: Sendable {
    func sendMeshControl(method: String, path: String, body: Data?) async throws -> Data
}

public enum MeshControlClientError: LocalizedError, Sendable, Equatable {
    case invalidPath
    case remoteManageDisabled
    case remoteRouteNotFound
    case remoteSwitchAutoRollback
    case apiError(code: String, message: String, suggestion: String?, statusCode: Int? = nil)
    case transport(String)
    case decoding(String)

    public var suggestedNodeName: String? {
        if case let .apiError(_, _, suggestion, _) = self,
           let suggestion, !suggestion.isEmpty
        {
            return suggestion
        }
        return nil
    }

    public var apiCode: String? {
        if case let .apiError(code, _, _, _) = self, !code.isEmpty {
            return code
        }
        return nil
    }

    public var errorDescription: String? {
        switch self {
        case .invalidPath:
            return "组网控制路径无效"
        case .remoteManageDisabled:
            return "对方未开启远程管理"
        case .remoteRouteNotFound:
            return "远端节点不支持该观测路由"
        case .remoteSwitchAutoRollback:
            return "远端切换后失联，对端将在 1 分钟内自动回滚"
        case let .apiError(code, message, suggestion, _):
            return MeshControlErrorParser.friendlyDescription(code: code, message: message, suggestion: suggestion)
        case let .transport(message):
            return TsubasaXLogging.redactText(message)
        case let .decoding(message):
            return "组网状态解析失败：\(TsubasaXLogging.redactText(message))"
        }
    }
}

public struct MeshControlClient: Sendable {
    private static let logger = TsubasaXLogging.logger(category: "MeshControlClient")
    private let transport: any MeshControlTransport

    public init(transport: any MeshControlTransport) {
        self.transport = transport
    }

    public func fetchStatus(endpoint: String? = nil) async throws -> MeshControlStatus {
        let path = if let endpoint, !endpoint.isEmpty, let encoded = encodeQueryValue(endpoint) {
            "/tsubasax/mesh/status?endpoint=\(encoded)"
        } else {
            "/tsubasax/mesh/status"
        }
        let data = try await send(method: "GET", path: path, body: nil)
        return try decode(MeshControlStatus.self, from: data)
    }

    public func createNetwork(_ request: MeshCreateRequest) async throws -> MeshCreateResponse {
        let body = try encode(request)
        let data = try await send(method: "POST", path: "/tsubasax/mesh/create", body: body)
        return try decode(MeshCreateResponse.self, from: data)
    }

    public func join(_ request: MeshJoinRequest) async throws -> MeshJoinResponse {
        let body = try encode(request)
        let data = try await send(method: "POST", path: "/tsubasax/mesh/join", body: body)
        return try decode(MeshJoinResponse.self, from: data)
    }

    public func createInvite(_ request: MeshInviteRequest) async throws -> MeshLineResponse {
        let body = try encode(request)
        let data = try await send(method: "POST", path: "/tsubasax/mesh/invite", body: body)
        return try decode(MeshLineResponse.self, from: data)
    }

    public func createShare(_ request: MeshShareRequest) async throws -> MeshLineResponse {
        let body = try encode(request)
        let data = try await send(method: "POST", path: "/tsubasax/mesh/share", body: body)
        return try decode(MeshLineResponse.self, from: data)
    }

    public func changeNode(_ request: MeshChangeRequest) async throws {
        let body = try encode(request)
        _ = try await send(method: "POST", path: "/tsubasax/mesh/change", body: body)
    }

    public func revoke(_ request: MeshRevokeRequest) async throws -> MeshRevokeResponse {
        let body = try encode(request)
        let data = try await send(method: "POST", path: "/tsubasax/mesh/revoke", body: body)
        return try decode(MeshRevokeResponse.self, from: data)
    }

    public func leave(_ request: MeshLeaveRequest = MeshLeaveRequest()) async throws -> MeshLeaveResponse {
        let body = try encode(request)
        let data = try await send(method: "POST", path: "/tsubasax/mesh/leave", body: body)
        return try decode(MeshLeaveResponse.self, from: data)
    }

    public func fetchNodeThings(nodeName: String, network: String? = nil) async throws -> MeshNodeThingsResponse {
        let encodedName = try encodeNodeSegment(nodeName)
        var path = "/tsubasax/mesh/nodes/\(encodedName)/things"
        if let network, !network.isEmpty, let encodedNet = encodeQueryValue(network) {
            path += "?network=\(encodedNet)"
        }
        let data = try await send(method: "GET", path: path, body: nil)
        return try decode(MeshNodeThingsResponse.self, from: data)
    }

    public func fetchRemoteStatus(nodeName: String) async throws -> MeshRemoteStatusResponse {
        let encodedName = try encodeNodeSegment(nodeName)
        let data = try await sendRemote(method: "GET", path: "/tsubasax/mesh/remote/\(encodedName)/status", body: nil)
        return try decode(MeshRemoteStatusResponse.self, from: data)
    }

    public func fetchRemoteProxies(nodeName: String) async throws -> MeshRemoteProxiesResponse {
        let encodedName = try encodeNodeSegment(nodeName)
        let data = try await sendRemote(method: "GET", path: "/tsubasax/mesh/remote/\(encodedName)/proxies", body: nil)
        return try decode(MeshRemoteProxiesResponse.self, from: data)
    }

    public func fetchRemoteConnections(nodeName: String) async throws -> MeshRemoteConnectionsResponse {
        let encodedName = try encodeNodeSegment(nodeName)
        let path = "/tsubasax/mesh/remote/\(encodedName)/connections"
        let data = try await sendRemote(method: "GET", path: path, body: nil)
        return try decode(MeshRemoteConnectionsResponse.self, from: data)
    }

    public func fetchRemoteServerObservation(nodeName: String) async throws -> MeshRemoteServerObservation {
        let encodedName = try encodeNodeSegment(nodeName)
        let usersData = try await sendRemote(
            method: "GET",
            path: "/tsubasax/mesh/remote/\(encodedName)/v1/users",
            body: nil
        )
        let flowsData = try? await sendRemote(
            method: "GET",
            path: "/tsubasax/mesh/remote/\(encodedName)/v1/flows",
            body: nil
        )
        let usersCount = Self.countJSONItems(in: usersData, arrayKey: "users")
        let flowsCount = flowsData.map { Self.countJSONItems(in: $0, arrayKey: "flows") } ?? 0
        return MeshRemoteServerObservation(usersCount: usersCount, flowsCount: flowsCount)
    }

    public func switchRemoteOutbound(
        nodeName: String,
        request: MeshRemoteSwitchRequest
    ) async throws -> MeshRemoteSwitchResponse {
        let encodedName = try encodeNodeSegment(nodeName)
        let body = try encode(request)
        let path = "/tsubasax/mesh/remote/\(encodedName)/switch"
        do {
            let data = try await sendRemote(method: "POST", path: path, body: body)
            return try decode(MeshRemoteSwitchResponse.self, from: data)
        } catch let err as MeshControlClientError {
            if Self.looksLikeAutoRollback(err.localizedDescription) {
                throw MeshControlClientError.remoteSwitchAutoRollback
            }
            throw err
        } catch {
            if Self.looksLikeAutoRollback(error.localizedDescription) {
                throw MeshControlClientError.remoteSwitchAutoRollback
            }
            throw error
        }
    }

    private func encodeNodeSegment(_ nodeName: String) throws -> String {
        let trimmed = nodeName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: Self.pathSegmentAllowed)
        else {
            throw MeshControlClientError.invalidPath
        }
        return encoded
    }

    private func sendRemote(method: String, path: String, body: Data?) async throws -> Data {
        do {
            return try await send(method: method, path: path, body: body)
        } catch let err as MeshControlClientError {
            throw Self.classifyRemoteError(err.localizedDescription, original: err)
        } catch {
            throw Self.classifyRemoteError(error.localizedDescription, original: error)
        }
    }

    private static func classifyRemoteError(_ message: String, original: any Error) -> any Error {
        if case let MeshControlClientError.apiError(_, rawMessage, _, statusCode) = original {
            if statusCode == 403 {
                return MeshControlClientError.remoteManageDisabled
            }
            if statusCode == 404 {
                return MeshControlClientError.remoteRouteNotFound
            }
            let rawLower = rawMessage.lowercased()
            if rawLower.contains("forbidden") || rawLower.contains("remote_manage") || rawLower
                .contains("remote manage")
            {
                return MeshControlClientError.remoteManageDisabled
            }
            if rawLower.contains("not found") {
                return MeshControlClientError.remoteRouteNotFound
            }
        }
        let lower = message.lowercased()
        if lower.contains("403")
            || lower.contains("forbidden")
            || lower.contains("remote_manage")
            || lower.contains("remote manage")
            || lower.contains("未开启远程管理")
        {
            return MeshControlClientError.remoteManageDisabled
        }
        if lower.contains("404") || lower.contains("not found") {
            return MeshControlClientError.remoteRouteNotFound
        }
        return original
    }

    private static func looksLikeAutoRollback(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("automatic rollback") || lower.contains("auto-rollback") || lower.contains("自动回滚")
    }

    private static func countJSONItems(in data: Data, arrayKey: String) -> Int {
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { return 0 }
        if let arr = obj as? [Any] {
            return arr.count
        }
        if let dict = obj as? [String: Any], let arr = dict[arrayKey] as? [Any] {
            return arr.count
        }
        return 0
    }

    private func send(method: String, path: String, body: Data?) async throws -> Data {
        let safePath = TsubasaXLogging.redactText(path)
        do {
            let data = try await transport.sendMeshControl(method: method, path: path, body: body)
            if method != "GET" {
                Self.logger.info(
                    "event=mesh_control_succeeded method=\(method, privacy: .public) path=\(safePath, privacy: .public)"
                )
            }
            return data
        } catch let err as MeshControlClientError {
            let safeErr = TsubasaXLogging.redactText(err.localizedDescription)
            let detail = "method=\(method) path=\(safePath) err=\(safeErr)"
            Self.logger.error("event=mesh_control_failed \(detail, privacy: .public)")
            throw err
        } catch {
            let classified = MeshControlErrorParser.classify(error)
            let safeErr = TsubasaXLogging.redactText(classified.localizedDescription)
            let detail = "method=\(method) path=\(safePath) err=\(safeErr)"
            Self.logger.error("event=mesh_control_failed \(detail, privacy: .public)")
            throw classified
        }
    }

    private func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw MeshControlClientError.decoding(error.localizedDescription)
        }
    }

    private static let pathSegmentAllowed: CharacterSet = {
        var set = CharacterSet.urlPathAllowed
        set.remove(charactersIn: "/?#")
        return set
    }()

    private static let queryValueAllowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.remove(charactersIn: "&=+#")
        return set
    }()

    private func encodeQueryValue(_ value: String) -> String? {
        value.addingPercentEncoding(withAllowedCharacters: Self.queryValueAllowed)
    }
}
