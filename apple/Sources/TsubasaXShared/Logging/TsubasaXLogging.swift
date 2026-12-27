import Foundation
import OSLog

// Callers invoke os.Logger directly so OSLogMessage privacy annotations and source metadata stay intact.
public enum TsubasaXLogging {
    public static let subsystem = "io.github.shiyang1026.tsubasax"
    public static let redactedPlaceholder = "[REDACTED]"

    public enum Field {
        public static let component = "component"
        public static let event = "event"
        public static let nodeID = "node_id"
        public static let connID = "conn_id"
        public static let inbound = "inbound"
        public static let outbound = "outbound"
        public static let rule = "rule"
        public static let mode = "mode"
        public static let err = "err"
    }

    private static let sensitiveKeyTokens: Set<String> = [
        "password",
        "passwd",
        "pwd",
        "psk",
        "token",
        "secret",
        "authorization",
        "credential",
        "credentials",
        "apikey",
        "privatekey",
        "passphrase",
        "cookie",
        "via",
        "ownerkey",
        "lankey",
        "sockskey",
    ]

    public static func logger(category: String) -> Logger {
        Logger(subsystem: subsystem, category: category)
    }

    public static func isSensitiveKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let tokens = splitIdentifierTokens(trimmed)
        guard !tokens.isEmpty else { return false }

        var joined = ""
        for idx in tokens.indices {
            let tok = tokens[idx]
            if sensitiveKeyTokens.contains(tok) {
                return true
            }
            if idx > 0, sensitiveKeyTokens.contains(tokens[idx - 1] + tok) {
                return true
            }
            joined += tok
        }
        return sensitiveKeyTokens.contains(joined)
    }

    public static func redactURI(_ raw: String) -> String {
        TsubasaXURIRedactor.redactURI(raw)
    }

    public static func redactText(_ raw: String) -> String {
        let uriRedacted = redactURI(raw)
        let subRedacted = redactSubscriptionTokenPaths(uriRedacted)
        return TsubasaXMeshSecretRedactor.redact(subRedacted)
    }

    private static func redactSubscriptionTokenPaths(_ input: String) -> String {
        guard input.contains("/sub/") else { return input }
        var output = ""
        var cursor = input.startIndex
        while let range = input.range(of: "/sub/", range: cursor..<input.endIndex) {
            output.append(contentsOf: input[cursor..<range.upperBound])
            var tokenEnd = range.upperBound
            while tokenEnd < input.endIndex {
                let ch = input[tokenEnd]
                if ch.isWhitespace || ch == "?" || ch == "#" || ch == "/" || ch == "\"" || ch == "'" || ch == ")" {
                    break
                }
                tokenEnd = input.index(after: tokenEnd)
            }
            if tokenEnd > range.upperBound {
                output.append(redactedPlaceholder)
            }
            cursor = tokenEnd
        }
        output.append(contentsOf: input[cursor..<input.endIndex])
        return output
    }

    private static func splitIdentifierTokens(_ raw: String) -> [String] {
        let scalars = Array(raw.unicodeScalars)
        var tokens: [String] = []
        var cur = ""

        func flush() {
            guard !cur.isEmpty else { return }
            tokens.append(cur.lowercased())
            cur.removeAll(keepingCapacity: true)
        }

        for i in scalars.indices {
            let s = scalars[i]
            if isSeparatorScalar(s) {
                flush()
                continue
            }
            if !cur.isEmpty, CharacterSet.uppercaseLetters.contains(s) {
                let prev = scalars[i - 1]
                let nextIsLower = i + 1 < scalars.count && CharacterSet.lowercaseLetters.contains(scalars[i + 1])
                if isCamelBoundary(prev: prev, nextIsLower: nextIsLower) {
                    flush()
                }
            }
            cur.unicodeScalars.append(s)
        }
        flush()
        return tokens
    }

    private static func isSeparatorScalar(_ scalar: UnicodeScalar) -> Bool {
        scalar == "_" || scalar == "-" || scalar == "." || CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    private static func isCamelBoundary(prev: UnicodeScalar, nextIsLower: Bool) -> Bool {
        CharacterSet.lowercaseLetters.contains(prev)
            || CharacterSet.decimalDigits.contains(prev)
            || (CharacterSet.uppercaseLetters.contains(prev) && nextIsLower)
    }
}

private enum TsubasaXURIRedactor {
    static func redactURI(_ raw: String) -> String {
        guard raw.contains("://") else { return raw }
        let bytes = Array(raw.utf8)
        var result: [UInt8] = []
        var changed = false
        var cursor = 0

        while cursor < bytes.count {
            guard let sepPos = findSeparator(in: bytes, from: cursor) else { break }
            let schemeStart = findSchemeStart(in: bytes, sepPos: sepPos)
            if schemeStart < cursor || schemeStart == sepPos {
                cursor = sepPos + 3
                continue
            }

            let uriEnd = findURIEnd(in: bytes, afterSep: sepPos + 3)
            let candidate = String(bytes: bytes[schemeStart..<uriEnd], encoding: .utf8)
            if let candidate, let redacted = redactSingleURI(candidate) {
                if changed {
                    result.append(contentsOf: bytes[cursor..<schemeStart])
                } else {
                    result.reserveCapacity(bytes.count + 16)
                    result.append(contentsOf: bytes[0..<schemeStart])
                    changed = true
                }
                result.append(contentsOf: redacted.utf8)
                cursor = uriEnd
                continue
            }

            if changed {
                result.append(contentsOf: bytes[cursor..<uriEnd])
            }
            cursor = uriEnd
        }

        guard changed else { return raw }
        result.append(contentsOf: bytes[cursor..<bytes.count])
        return String(bytes: result, encoding: .utf8) ?? raw
    }

    private static func findSeparator(in bytes: [UInt8], from start: Int) -> Int? {
        guard start + 2 < bytes.count else { return nil }
        var i = start
        while i + 2 < bytes.count {
            if bytes[i] == 0x3A, bytes[i + 1] == 0x2F, bytes[i + 2] == 0x2F {
                return i
            }
            i += 1
        }
        return nil
    }

    private static func findSchemeStart(in bytes: [UInt8], sepPos: Int) -> Int {
        var start = sepPos
        while start > 0, isSchemeByte(bytes[start - 1]) {
            start -= 1
        }
        while start < sepPos, !isASCIIAlpha(bytes[start]) {
            start += 1
        }
        return start
    }

    private static func findURIEnd(in bytes: [UInt8], afterSep: Int) -> Int {
        var end = afterSep
        while end < bytes.count, !isURIDelimiter(bytes[end]) {
            end += 1
        }
        while end > afterSep {
            switch bytes[end - 1] {
            case 0x2C, 0x2E, 0x29, 0x5D, 0x7D, 0x3B, 0x3A:
                end -= 1
            default:
                return end
            }
        }
        return end
    }

    private static func isURIDelimiter(_ b: UInt8) -> Bool {
        b <= 0x20 || b == 0x7F || b == 0x22 || b == 0x27 || b == 0x3C || b == 0x3E || b == 0x60
    }

    private static func isASCIIAlpha(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }

    private static func isSchemeByte(_ b: UInt8) -> Bool {
        isASCIIAlpha(b) || (b >= 0x30 && b <= 0x39) || b == 0x2B || b == 0x2D || b == 0x2E
    }

    private static func splitAt(_ text: Substring, separator: Character) -> (Substring, Substring?) {
        guard let idx = text.firstIndex(of: separator) else {
            return (text, nil)
        }
        return (text[..<idx], text[idx...])
    }

    private static func redactNested(_ value: String) -> (String, Bool) {
        guard value.contains("://") else { return (value, false) }
        let scrubbed = redactURI(value)
        return (scrubbed, scrubbed != value)
    }
}

extension TsubasaXURIRedactor {
    private static func redactSingleURI(_ uri: String) -> String? {
        guard let sepRange = uri.range(of: "://") else { return nil }
        let schemePrefix = String(uri[..<sepRange.upperBound])
        let rest = uri[sepRange.upperBound...]

        let (withoutFrag, fragPart) = splitAt(rest, separator: "#")
        let (beforeQuery, queryPart) = splitAt(withoutFrag, separator: "?")
        let (authority, pathPart) = splitAt(beforeQuery, separator: "/")

        var changed = false
        var newAuthority = String(authority)
        if let atIdx = authority.lastIndex(of: "@") {
            let hostPart = authority[authority.index(after: atIdx)...]
            newAuthority = "\(TsubasaXLogging.redactedPlaceholder)@\(hostPart)"
            changed = true
        }

        let (newPath, pathChanged) = redactNested(pathPart.map(String.init) ?? "")
        changed = changed || pathChanged

        var newQuery: String?
        if let queryPart {
            let rawQuery = String(queryPart.dropFirst())
            if let scrubbed = redactQueryString(rawQuery) {
                newQuery = scrubbed
                changed = true
            } else {
                newQuery = rawQuery
            }
        }

        let (newFrag, fragChanged) = redactNested(fragPart.map(String.init) ?? "")
        changed = changed || fragChanged

        guard changed else { return nil }
        var out = schemePrefix + newAuthority + newPath
        if let newQuery {
            out += "?" + newQuery
        }
        out += newFrag
        return out
    }

    private static func redactQueryString(_ query: String) -> String? {
        var out = ""
        var changed = false
        var start = query.startIndex

        while start <= query.endIndex {
            var end = start
            while end < query.endIndex, query[end] != "&", query[end] != ";" {
                end = query.index(after: end)
            }
            let pair = query[start..<end]
            if let redacted = redactQueryPair(pair) {
                if !changed {
                    out.append(contentsOf: query[..<start])
                    changed = true
                }
                out += redacted
            } else if changed {
                out.append(contentsOf: pair)
            }

            if end == query.endIndex {
                break
            }
            if changed {
                out.append(query[end])
            }
            start = query.index(after: end)
        }
        return changed ? out : nil
    }

    private static func redactQueryPair(_ pair: Substring) -> String? {
        guard let eqIdx = pair.firstIndex(of: "=") else {
            let rawPair = String(pair)
            let (scrubbed, changed) = redactNested(rawPair)
            return changed ? scrubbed : nil
        }
        let key = String(pair[..<eqIdx])
        if TsubasaXLogging.isSensitiveKey(key) {
            return "\(key)=\(TsubasaXLogging.redactedPlaceholder)"
        }
        let val = String(pair[pair.index(after: eqIdx)...])
        let (scrubbedVal, changed) = redactNested(val)
        return changed ? "\(key)=\(scrubbedVal)" : nil
    }
}

public struct TsubasaXLogEntry: Codable, Sendable, Equatable, Identifiable {
    public let seq: UInt64
    public let timestamp: Date
    public let level: String
    public let component: String
    public let event: String
    public let message: String
    public let context: [String: String]

    public var id: UInt64 {
        seq
    }

    public init(
        seq: UInt64 = 0,
        timestamp: Date = Date(),
        level: String,
        component: String,
        event: String,
        message: String,
        context: [String: String] = [:]
    ) {
        self.seq = seq
        self.timestamp = timestamp
        self.level = level
        self.component = component
        self.event = event
        self.message = Self.truncate(TsubasaXLogging.redactText(message), maxBytes: 512)
        self.context = context.reduce(into: [:]) { acc, pair in
            if TsubasaXLogging.isSensitiveKey(pair.key) {
                acc[pair.key] = TsubasaXLogging.redactedPlaceholder
            } else {
                acc[pair.key] = Self.truncate(TsubasaXLogging.redactText(pair.value), maxBytes: 256)
            }
        }
    }

    private static func truncate(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var end = text.startIndex
        var count = 0
        for idx in text.indices {
            let len = text[idx].utf8.count
            if count + len > maxBytes {
                break
            }
            count += len
            end = text.index(after: idx)
        }
        return String(text[..<end]) + "..."
    }
}

public final class TsubasaXLogRingBuffer: @unchecked Sendable {
    private let capacity: Int
    private let lock = NSLock()
    private var slots: [TsubasaXLogEntry?]
    private var head = 0
    private var count = 0
    private var nextSeq: UInt64 = 1

    public init(capacity: Int) {
        let cap = max(1, capacity)
        self.capacity = cap
        slots = Array(repeating: nil, count: cap)
    }

    @discardableResult
    public func append(
        level: String,
        component: String,
        event: String,
        message: String,
        context: [String: String] = [:]
    ) -> TsubasaXLogEntry {
        lock.lock()
        let seq = nextSeq
        nextSeq += 1
        let entry = TsubasaXLogEntry(
            seq: seq,
            level: level,
            component: component,
            event: event,
            message: message,
            context: context
        )
        let writeIndex = (head + count) % capacity
        slots[writeIndex] = entry
        if count == capacity {
            head = (head + 1) % capacity
        } else {
            count += 1
        }
        lock.unlock()
        return entry
    }

    public func append(_ entry: TsubasaXLogEntry) {
        lock.lock()
        let assignedSeq = entry.seq > 0 ? entry.seq : nextSeq
        if assignedSeq >= nextSeq {
            nextSeq = assignedSeq + 1
        }
        let stored = TsubasaXLogEntry(
            seq: assignedSeq,
            timestamp: entry.timestamp,
            level: entry.level,
            component: entry.component,
            event: entry.event,
            message: entry.message,
            context: entry.context
        )
        let writeIndex = (head + count) % capacity
        slots[writeIndex] = stored
        if count == capacity {
            head = (head + 1) % capacity
        } else {
            count += 1
        }
        lock.unlock()
    }

    public func snapshot(sinceSeq: UInt64 = 0, limit: Int = 200) -> [TsubasaXLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        var out: [TsubasaXLogEntry] = []
        out.reserveCapacity(min(count, max(1, limit)))
        for i in 0..<count {
            guard let entry = slots[(head + i) % capacity] else { continue }
            if entry.seq > sinceSeq {
                out.append(entry)
            }
        }
        if limit > 0, out.count > limit {
            return Array(out.suffix(limit))
        }
        return out
    }

    public func clear() {
        lock.lock()
        slots = Array(repeating: nil, count: capacity)
        head = 0
        count = 0
        lock.unlock()
    }
}
