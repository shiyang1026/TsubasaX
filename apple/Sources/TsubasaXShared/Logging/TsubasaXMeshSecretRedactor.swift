import Foundation

enum TsubasaXMeshSecretRedactor {
    // ASCII lowercase prefixes matched directly on UTF-8 bytes without allocating a lowercased String.
    private static let prefixBytes: [[UInt8]] = [
        Array("tsubasa-owner:".utf8),
        Array("tsubasa-join:".utf8),
        Array("tsubasa-share:".utf8),
        Array("txlan_".utf8),
    ]
    private static let placeholderBytes = Array(TsubasaXLogging.redactedPlaceholder.utf8)

    static func redact(_ input: String) -> String {
        let utf8 = Array(input.utf8)
        let count = utf8.count
        guard count >= 6 else { return input }

        var output: [UInt8] = []
        var cursor = 0
        var lastCopied = 0

        while cursor < count {
            // Fast pre-filter: all prefixes begin with ASCII 't' or 'T'.
            let byte = utf8[cursor]
            guard byte == 0x74 || byte == 0x54, let matchedLen = matchedPrefixLength(in: utf8, at: cursor) else {
                cursor += 1
                continue
            }

            let valueStart = cursor + matchedLen
            if matchesExact(placeholderBytes, in: utf8, at: valueStart) {
                cursor = valueStart + placeholderBytes.count
                continue
            }

            var valueEnd = valueStart
            while valueEnd < count, !isASCIIDelimiter(utf8[valueEnd]) {
                valueEnd += 1
            }

            if valueEnd > valueStart {
                if output.isEmpty {
                    output.reserveCapacity(count)
                }
                output.append(contentsOf: utf8[lastCopied..<valueStart])
                output.append(contentsOf: placeholderBytes)
                lastCopied = valueEnd
            }
            cursor = valueEnd
        }

        guard lastCopied > 0 else { return input }
        if lastCopied < count {
            output.append(contentsOf: utf8[lastCopied..<count])
        }
        return String(bytes: output, encoding: .utf8) ?? input
    }

    private static func matchedPrefixLength(in bytes: [UInt8], at index: Int) -> Int? {
        for prefix in prefixBytes where matchesASCIIFolded(prefix, in: bytes, at: index) {
            return prefix.count
        }
        return nil
    }

    private static func matchesASCIIFolded(_ lowerPrefix: [UInt8], in bytes: [UInt8], at start: Int) -> Bool {
        let end = start + lowerPrefix.count
        guard end <= bytes.count else { return false }
        for offset in 0..<lowerPrefix.count {
            var ch = bytes[start + offset]
            if ch >= 0x41, ch <= 0x5A {
                ch += 32
            }
            if ch != lowerPrefix[offset] {
                return false
            }
        }
        return true
    }

    private static func matchesExact(_ pattern: [UInt8], in bytes: [UInt8], at start: Int) -> Bool {
        let end = start + pattern.count
        guard end <= bytes.count else { return false }
        for offset in 0..<pattern.count where bytes[start + offset] != pattern[offset] {
            return false
        }
        return true
    }

    private static func isASCIIDelimiter(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, // ASCII whitespace
             0x22, 0x27, 0x29, 0x2C, 0x3B, 0x5D, 0x7D: // " ' ) , ; ] }
            return true
        default:
            return false
        }
    }
}
