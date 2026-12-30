import Foundation

public struct DiagnosticEnvironmentInfo: Codable, Sendable {
    public let appVersion: String
    public let osVersion: String
    public let coreVersion: String
    public let generatedAt: Date

    public init(
        appVersion: String,
        osVersion: String,
        coreVersion: String,
        generatedAt: Date = Date()
    ) {
        self.appVersion = appVersion
        self.osVersion = osVersion
        self.coreVersion = coreVersion
        self.generatedAt = generatedAt
    }
}

public struct DiagnosticBundleInput: Sendable {
    public let config: AppConfig
    public let environment: DiagnosticEnvironmentInfo
    public let statusSnapshot: TunnelSharedStatusSnapshot?
    public let crashHistory: CrashHistoryRecord
    public let appLogStore: TsubasaXRollingLogStore
    public let extensionLogTail: String

    public init(
        config: AppConfig,
        environment: DiagnosticEnvironmentInfo,
        statusSnapshot: TunnelSharedStatusSnapshot?,
        crashHistory: CrashHistoryRecord,
        appLogStore: TsubasaXRollingLogStore,
        extensionLogTail: String
    ) {
        self.config = config
        self.environment = environment
        self.statusSnapshot = statusSnapshot
        self.crashHistory = crashHistory
        self.appLogStore = appLogStore
        self.extensionLogTail = extensionLogTail
    }
}

public enum DiagnosticBundleBuilder {
    public static func buildRedactedBundle(
        input: DiagnosticBundleInput,
        outputDirectory: URL,
        maxBytes: Int = TsubasaXConstants.maxDiagnosticBundleBytes,
        fileManager: FileManager = .default
    ) throws -> URL {
        try fileManager.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let timestamp = Int(Date().timeIntervalSince1970)
        let bundleURL = outputDirectory.appendingPathComponent("tsubasax-diagnostic-\(timestamp).txt")

        let safeLimit = max(4096, min(maxBytes, TsubasaXConstants.maxDiagnosticBundleBytes))
        var sections: [String] = []
        sections.append("=== TSUBASAX REDACTED DIAGNOSTIC BUNDLE ===")
        sections.append("GeneratedAt: \(ISO8601DateFormatter().string(from: input.environment.generatedAt))")
        sections.append("AppVersion: \(input.environment.appVersion)")
        sections.append("OSVersion: \(input.environment.osVersion)")
        sections.append("CoreVersion: \(input.environment.coreVersion)")

        if let statusSnapshot = input.statusSnapshot {
            sections.append("\n=== TUNNEL STATUS SNAPSHOT ===")
            sections.append("State: \(statusSnapshot.state.rawValue)")
            sections.append("Mode: \(statusSnapshot.outboundMode.clashModeName)")
            sections.append("SelectedDefault: \(statusSnapshot.selectedDefault)")
            sections.append("Footprint: \(ByteRateFormatter.formatBytes(statusSnapshot.processFootprintBytes))")
            if let err = statusSnapshot.lastError {
                sections.append("LastError: \(sanitizePathAndSecrets(err))")
            }
        }

        sections.append("\n=== CRASH & OOM HISTORY ===")
        sections.append("RecentAbnormalExits: \(input.crashHistory.abnormalExitTimestamps.count)")
        if let summary = input.crashHistory.lastSummary {
            sections.append("Summary: \(sanitizePathAndSecrets(summary))")
        }

        sections.append("\n=== REDACTED CONFIG SUMMARY ===")
        sections.append(renderRedactedConfigSummary(config: input.config))

        let headerText = sections.joined(separator: "\n") + "\n"
        var finalData = Data(headerText.utf8)

        let remainingBudget = max(0, safeLimit - finalData.count - 128)
        let extBudget = remainingBudget / 2
        let appBudget = remainingBudget - extBudget

        if !input.extensionLogTail.isEmpty, extBudget > 0 {
            let extSection = "\n=== EXTENSION LOGS (REDACTED) ===\n"
                + sanitizePathAndSecrets(tailString(input.extensionLogTail, maxUTF8Bytes: extBudget))
                + "\n"
            finalData.append(Data(extSection.utf8))
        }

        if appBudget > 0 {
            let appLogs = input.appLogStore.readRecentEntries(maxBytes: appBudget).joined(separator: "\n")
            if !appLogs.isEmpty {
                let appSection = "\n=== APP LOGS (REDACTED) ===\n"
                    + sanitizePathAndSecrets(tailString(appLogs, maxUTF8Bytes: appBudget))
                    + "\n"
                finalData.append(Data(appSection.utf8))
            }
        }

        if finalData.count > safeLimit {
            finalData = truncateUTF8DataSafely(finalData, maxBytes: safeLimit)
        }
        try AtomicFileStore.writeAtomic(finalData, to: bundleURL, fileManager: fileManager)
        return bundleURL
    }

    public static func shouldExcludeFromDiagnostics(relativePath: String) -> Bool {
        let normalized = relativePath
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
        let components = normalized.split(separator: "/")
        return components.contains("mesh") || components.last == "tsubasax-go-crash.log"
    }

    public static func sanitizePathAndSecrets(_ text: String) -> String {
        var result = sanitizeLinesStructurally(text)
        result = TsubasaXLogging.redactText(result)
        let homePath = NSHomeDirectory()
        if !homePath.isEmpty, homePath != "/" {
            result = result.replacingOccurrences(of: homePath, with: "[HOME]")
        }
        return result
    }
}

extension DiagnosticBundleBuilder {
    private static func sanitizeLinesStructurally(_ input: String) -> String {
        input
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                let raw = String(line)
                if let scrubbedJSON = scrubJSONLine(raw) {
                    return scrubbedJSON
                }
                return scrubKeyValueTokens(raw)
            }
            .joined(separator: "\n")
    }

    private static func scrubJSONLine(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data)
        else {
            return nil
        }
        let cleaned = scrubJSONValue(obj)
        guard JSONSerialization.isValidJSONObject(cleaned),
              let outData = try? JSONSerialization.data(withJSONObject: cleaned, options: [.sortedKeys]),
              let outStr = String(data: outData, encoding: .utf8)
        else {
            return nil
        }
        return outStr
    }

    private static func scrubJSONValue(_ value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (key, item) in dict {
                if TsubasaXLogging.isSensitiveKey(key) {
                    out[key] = TsubasaXLogging.redactedPlaceholder
                } else {
                    out[key] = scrubJSONValue(item)
                }
            }
            return out
        }
        if let array = value as? [Any] {
            return array.map(scrubJSONValue)
        }
        if let str = value as? String {
            return TsubasaXLogging.redactText(str)
        }
        return value
    }

    private static func scrubKeyValueTokens(_ line: String) -> String {
        var output = ""
        output.reserveCapacity(line.count)
        var changed = false
        var idx = line.startIndex
        var redactNextToken = false

        while idx < line.endIndex {
            if line[idx].isWhitespace {
                output.append(line[idx])
                idx = line.index(after: idx)
                continue
            }
            let tokenStart = idx
            let tokenEnd = advanceTokenEnd(in: line, from: tokenStart)
            let token = String(line[tokenStart..<tokenEnd])
            idx = tokenEnd

            if redactNextToken {
                if token.lowercased() == "bearer" {
                    output.append(token)
                } else {
                    output.append(TsubasaXLogging.redactedPlaceholder)
                    redactNextToken = false
                    changed = true
                }
                continue
            }
            if let scrubbed = scrubSingleToken(token) {
                output.append(scrubbed)
                changed = true
                continue
            }
            let bareKey = token.trimmingCharacters(in: CharacterSet(charactersIn: ":;,()[]{}<>\"'"))
            if token.hasSuffix(":"), TsubasaXLogging.isSensitiveKey(bareKey) {
                output.append(token)
                redactNextToken = true
                continue
            }
            output.append(token)
        }
        return changed ? output : line
    }

    private static func advanceTokenEnd(in line: String, from start: String.Index) -> String.Index {
        var cursor = start
        var quote: Character?
        while cursor < line.endIndex {
            let ch = line[cursor]
            if let activeQuote = quote {
                if ch == activeQuote {
                    quote = nil
                }
            } else if ch.isWhitespace {
                break
            } else if ch == "\"" || ch == "'" {
                quote = ch
            }
            cursor = line.index(after: cursor)
        }
        return cursor
    }

    private static func scrubSingleToken(_ token: String) -> String? {
        guard let sep = token.firstIndex(of: "=") ?? token.firstIndex(of: ":") else {
            return nil
        }
        let rawPrefix = String(token[..<sep])
        let valueStart = token.index(after: sep)
        guard valueStart < token.endIndex else { return nil }
        let keyOnly = rawPrefix.trimmingCharacters(in: CharacterSet(charactersIn: "()[]{}<>,;\"'"))
        guard TsubasaXLogging.isSensitiveKey(keyOnly) else { return nil }
        return "\(rawPrefix)\(token[sep])\(TsubasaXLogging.redactedPlaceholder)"
    }

    private static func renderRedactedConfigSummary(config: AppConfig) -> String {
        var lines: [String] = []
        lines.append("SchemaVersion: \(config.schemaVersion)")
        lines.append("OutboundMode: \(config.settings.outboundMode.clashModeName)")
        lines.append("TUNStack: \(config.settings.mobileNetwork.tunStack.rawValue)")
        lines.append("MTU: \(config.settings.mobileNetwork.effectiveMTU)")
        lines.append("EnableIPv6: \(config.settings.dns.enableIPv6)")
        lines.append("FakeIPEnabled: \(!config.settings.dns.disableFakeIP)")
        lines.append("IncludeAllNetworks: \(config.settings.mobileNetwork.includeAllNetworks)")
        lines.append("ExcludeLocalNetworks: \(config.settings.mobileNetwork.excludeLocalNetworks)")
        lines.append("ExcludeAPNs: \(config.settings.mobileNetwork.excludeAPNs)")
        lines.append("Subscriptions: \(config.subscriptions.count)")
        for sub in config.subscriptions {
            let scrubbedURL = TsubasaXLogging.redactText(sub.url)
            lines.append("  - \(sub.name): \(scrubbedURL) (nodes=\(sub.nodeCount))")
        }
        lines.append("ActiveNodes: \(config.activeNodes.count) / \(config.nodes.count)")
        for node in config.activeNodes {
            lines.append(
                "  - \(node.name): server=\(node.server) transport=\(node.transport) "
                    + "obfs=\(node.obfs) look=\(node.look) psk=\(TsubasaXLogging.redactedPlaceholder)"
            )
        }
        lines.append("MeshEnabled: \(config.settings.mesh.enabled)")
        lines.append("MeshRemoteManage: \(config.settings.mesh.allowRemoteManage)")
        lines.append("MeshExits: \(config.activeMeshExits.count)")
        lines.append("LANDevices: \(config.settings.desktopNetwork.lanDevices.count)")
        lines.append("UserRules: \(config.userRules.count)")
        return lines.joined(separator: "\n")
    }

    private static func tailString(_ text: String, maxUTF8Bytes: Int) -> String {
        let utf8 = Array(text.utf8)
        guard utf8.count > maxUTF8Bytes else { return text }
        var start = utf8.count - maxUTF8Bytes
        // Advance past UTF-8 continuation bytes (10xxxxxx) to preserve valid decoding.
        while start < utf8.count, (utf8[start] & 0xC0) == 0x80 {
            start += 1
        }
        // Drop a partial leading line so JSON lines remain intact for structured redaction.
        if let newlineIdx = utf8[start...].firstIndex(of: 0x0A), newlineIdx + 1 < utf8.count {
            start = newlineIdx + 1
        }
        return String(bytes: utf8[start...], encoding: .utf8) ?? ""
    }

    private static func truncateUTF8DataSafely(_ data: Data, maxBytes: Int) -> Data {
        guard data.count > maxBytes else { return data }
        var end = maxBytes
        while end > 0, (data[data.startIndex + end] & 0xC0) == 0x80 {
            end -= 1
        }
        return data.prefix(end)
    }
}
