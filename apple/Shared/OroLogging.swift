import Foundation
import OSLog

// Callers invoke os.Logger directly so the Swift compiler preserves OSLogMessage privacy annotations and source metadata.
public enum OroLogging {
    public static let subsystem = "ai.allreal.oroproxy"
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
        "password", "passwd", "pwd", "psk", "token", "secret",
        "authorization", "credential", "credentials", "apikey",
        "privatekey", "passphrase", "cookie", "via",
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
            if idx > 0 && sensitiveKeyTokens.contains(tokens[idx - 1] + tok) {
                return true
            }
            joined += tok
        }
        return sensitiveKeyTokens.contains(joined)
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
            if s == "_" || s == "-" || s == "." || CharacterSet.whitespacesAndNewlines.contains(s) {
                flush()
                continue
            }
            if !cur.isEmpty && CharacterSet.uppercaseLetters.contains(s) {
                let prev = scalars[i - 1]
                let nextIsLower = (i + 1 < scalars.count) && CharacterSet.lowercaseLetters.contains(scalars[i + 1])
                if CharacterSet.lowercaseLetters.contains(prev)
                    || CharacterSet.decimalDigits.contains(prev)
                    || (CharacterSet.uppercaseLetters.contains(prev) && nextIsLower)
                {
                    flush()
                }
            }
            cur.unicodeScalars.append(s)
        }
        flush()
        return tokens
    }

    public static func redactURI(_ raw: String) -> String {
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
            let candidate = String(decoding: bytes[schemeStart..<uriEnd], as: UTF8.self)
            if let redacted = redactSingleURI(candidate) {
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
        return String(decoding: result, as: UTF8.self)
    }

    private static func findSeparator(in bytes: [UInt8], from start: Int) -> Int? {
        guard start + 2 < bytes.count else { return nil }
        var i = start
        while i + 2 < bytes.count {
            if bytes[i] == 0x3A && bytes[i + 1] == 0x2F && bytes[i + 2] == 0x2F {
                return i
            }
            i += 1
        }
        return nil
    }

    private static func findSchemeStart(in bytes: [UInt8], sepPos: Int) -> Int {
        var start = sepPos
        while start > 0 && isSchemeByte(bytes[start - 1]) {
            start -= 1
        }
        while start < sepPos && !isASCIIAlpha(bytes[start]) {
            start += 1
        }
        return start
    }

    private static func findURIEnd(in bytes: [UInt8], afterSep: Int) -> Int {
        var end = afterSep
        while end < bytes.count {
            let b = bytes[end]
            if b <= 0x20 || b == 0x7F || b == 0x22 || b == 0x27 || b == 0x3C || b == 0x3E || b == 0x60 {
                break
            }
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

    private static func isASCIIAlpha(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }

    private static func isSchemeByte(_ b: UInt8) -> Bool {
        isASCIIAlpha(b) || (b >= 0x30 && b <= 0x39) || b == 0x2B || b == 0x2D || b == 0x2E
    }

    private static func redactSingleURI(_ uri: String) -> String? {
        guard let sepRange = uri.range(of: "://") else { return nil }
        let schemePrefix = String(uri[..<sepRange.upperBound])
        let rest = uri[sepRange.upperBound...]

        let withoutFrag: Substring
        let frag: String
        if let fIdx = rest.firstIndex(of: "#") {
            withoutFrag = rest[..<fIdx]
            frag = String(rest[fIdx...])
        } else {
            withoutFrag = rest
            frag = ""
        }

        let beforeQuery: Substring
        let query: Substring?
        if let qIdx = withoutFrag.firstIndex(of: "?") {
            beforeQuery = withoutFrag[..<qIdx]
            query = withoutFrag[withoutFrag.index(after: qIdx)...]
        } else {
            beforeQuery = withoutFrag
            query = nil
        }

        let authority: Substring
        let path: String
        if let pIdx = beforeQuery.firstIndex(of: "/") {
            authority = beforeQuery[..<pIdx]
            path = String(beforeQuery[pIdx...])
        } else {
            authority = beforeQuery
            path = ""
        }

        var changed = false
        var newAuthority = String(authority)
        if let atIdx = authority.lastIndex(of: "@") {
            let hostPart = authority[authority.index(after: atIdx)...]
            newAuthority = "\(redactedPlaceholder)@\(hostPart)"
            changed = true
        }

        var newPath = path
        if newPath.contains("://") {
            let scrubbedPath = redactURI(newPath)
            if scrubbedPath != newPath {
                newPath = scrubbedPath
                changed = true
            }
        }

        var newQuery: String?
        if let q = query {
            if let scrubbed = redactQueryString(String(q)) {
                newQuery = scrubbed
                changed = true
            } else {
                newQuery = String(q)
            }
        }

        var newFrag = frag
        if newFrag.contains("://") {
            let scrubbedFrag = redactURI(newFrag)
            if scrubbedFrag != newFrag {
                newFrag = scrubbedFrag
                changed = true
            }
        }

        guard changed else { return nil }
        var out = schemePrefix + newAuthority + newPath
        if let q = newQuery {
            out += "?" + q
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
            while end < query.endIndex && query[end] != "&" && query[end] != ";" {
                end = query.index(after: end)
            }
            let pair = query[start..<end]
            if let eqIdx = pair.firstIndex(of: "=") {
                let key = String(pair[..<eqIdx])
                let val = String(pair[pair.index(after: eqIdx)...])
                if isSensitiveKey(key) {
                    if !changed {
                        out.append(contentsOf: query[..<start])
                        changed = true
                    }
                    out += "\(key)=\(redactedPlaceholder)"
                } else if val.contains("://") {
                    let scrubbedVal = redactURI(val)
                    if scrubbedVal != val {
                        if !changed {
                            out.append(contentsOf: query[..<start])
                            changed = true
                        }
                        out += "\(key)=\(scrubbedVal)"
                    } else if changed {
                        out.append(contentsOf: pair)
                    }
                } else if changed {
                    out.append(contentsOf: pair)
                }
            } else if pair.contains("://") {
                let rawPair = String(pair)
                let scrubbedPair = redactURI(rawPair)
                if scrubbedPair != rawPair {
                    if !changed {
                        out.append(contentsOf: query[..<start])
                        changed = true
                    }
                    out += scrubbedPair
                } else if changed {
                    out.append(contentsOf: pair)
                }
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
}

public struct OroLogEntry: Codable, Sendable, Equatable {
    public let timestamp: Date
    public let level: String
    public let component: String
    public let event: String
    public let message: String
    public let context: [String: String]

    public init(
        timestamp: Date = Date(),
        level: String,
        component: String,
        event: String,
        message: String,
        context: [String: String] = [:]
    ) {
        self.timestamp = timestamp
        self.level = level
        self.component = component
        self.event = event
        self.message = OroLogging.redactURI(message)
        self.context = context.reduce(into: [String: String]()) { acc, pair in
            if OroLogging.isSensitiveKey(pair.key) {
                acc[pair.key] = OroLogging.redactedPlaceholder
            } else {
                acc[pair.key] = OroLogging.redactURI(pair.value)
            }
        }
    }
}

public final class OroLogRingBuffer: @unchecked Sendable {
    private let capacity: Int
    private let lock = NSLock()
    private var slots: [OroLogEntry?]
    private var head = 0
    private var count = 0

    public init(capacity: Int) {
        let cap = max(1, capacity)
        self.capacity = cap
        self.slots = Array(repeating: nil, count: cap)
    }

    public func append(_ entry: OroLogEntry) {
        lock.lock()
        defer { lock.unlock() }
        let writeIndex = (head + count) % capacity
        slots[writeIndex] = entry
        if count == capacity {
            head = (head + 1) % capacity
        } else {
            count += 1
        }
    }

    public func snapshot() -> [OroLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        var out: [OroLogEntry] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            if let entry = slots[(head + i) % capacity] {
                out.append(entry)
            }
        }
        return out
    }
}
