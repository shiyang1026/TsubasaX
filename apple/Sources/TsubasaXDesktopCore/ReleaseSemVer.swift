import Foundation

public enum AppBundleVersion {
    public static func shortVersion(in bundle: Bundle = .main) -> String {
        let raw = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "0.0.0" : raw
    }

    public static func buildNumber(in bundle: Bundle = .main) -> String? {
        let raw = (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? nil : raw
    }

    public static func displayVersion(in bundle: Bundle = .main) -> String {
        let short = shortVersion(in: bundle)
        guard let build = buildNumber(in: bundle) else {
            return short
        }
        return "\(short) (\(build))"
    }
}

public enum ReleasePreReleaseID: Comparable, Sendable, Equatable, CustomStringConvertible {
    case numeric(UInt64)
    case alpha(String)

    public var description: String {
        switch self {
        case let .numeric(value):
            return "\(value)"
        case let .alpha(value):
            return value
        }
    }

    public static func < (lhs: ReleasePreReleaseID, rhs: ReleasePreReleaseID) -> Bool {
        switch (lhs, rhs) {
        case let (.numeric(left), .numeric(right)):
            return left < right
        case (.numeric, .alpha):
            return true
        case (.alpha, .numeric):
            return false
        case let (.alpha(left), .alpha(right)):
            return left < right
        }
    }
}

public struct ReleaseSemVer: Comparable, Sendable, Equatable, CustomStringConvertible {
    public let major: UInt64
    public let minor: UInt64
    public let patch: UInt64
    public let prerelease: [ReleasePreReleaseID]
    public let buildMetadata: String?

    public var isPrerelease: Bool {
        !prerelease.isEmpty
    }

    public var description: String {
        var result = "\(major).\(minor).\(patch)"
        if !prerelease.isEmpty {
            result += "-" + prerelease.map(\.description).joined(separator: ".")
        }
        if let buildMetadata {
            result += "+\(buildMetadata)"
        }
        return result
    }

    public static func == (lhs: ReleaseSemVer, rhs: ReleaseSemVer) -> Bool {
        // SemVer 2.0 Section 11: build metadata is ignored for version precedence equality.
        lhs.major == rhs.major
            && lhs.minor == rhs.minor
            && lhs.patch == rhs.patch
            && lhs.prerelease == rhs.prerelease
    }

    public static func < (lhs: ReleaseSemVer, rhs: ReleaseSemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        switch (lhs.prerelease.isEmpty, rhs.prerelease.isEmpty) {
        case (true, true):
            return false
        case (true, false):
            return false
        case (false, true):
            return true
        case (false, false):
            for (leftID, rightID) in zip(lhs.prerelease, rhs.prerelease) where leftID != rightID {
                return leftID < rightID
            }
            return lhs.prerelease.count < rhs.prerelease.count
        }
    }

    public static func parse(_ raw: String) -> ReleaseSemVer? {
        guard !raw.isEmpty, raw.trimmingCharacters(in: .whitespacesAndNewlines) == raw else {
            return nil
        }

        let withoutBuild: String
        let buildMetadata: String?
        if let plusIdx = raw.firstIndex(of: "+") {
            let buildSlice = String(raw[raw.index(after: plusIdx)...])
            guard isValidBuildMetadata(buildSlice) else { return nil }
            withoutBuild = String(raw[..<plusIdx])
            buildMetadata = buildSlice
        } else {
            withoutBuild = raw
            buildMetadata = nil
        }

        let corePart: String
        let prerelease: [ReleasePreReleaseID]
        if let dashIdx = withoutBuild.firstIndex(of: "-") {
            let preSlice = String(withoutBuild[withoutBuild.index(after: dashIdx)...])
            guard let parsedPre = parsePrerelease(preSlice) else { return nil }
            corePart = String(withoutBuild[..<dashIdx])
            prerelease = parsedPre
        } else {
            corePart = withoutBuild
            prerelease = []
        }

        let segments = corePart.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count == 3,
              let major = parseNumericSegment(String(segments[0])),
              let minor = parseNumericSegment(String(segments[1])),
              let patch = parseNumericSegment(String(segments[2]))
        else {
            return nil
        }

        return ReleaseSemVer(
            major: major,
            minor: minor,
            patch: patch,
            prerelease: prerelease,
            buildMetadata: buildMetadata
        )
    }

    public static func parseReleaseTag(_ tagName: String) -> ReleaseSemVer? {
        if tagName.hasPrefix("v") {
            return parse(String(tagName.dropFirst()))
        }
        if tagName.hasPrefix("macos-v") {
            return parse(String(tagName.dropFirst("macos-v".count)))
        }
        return nil
    }

    private static func parseNumericSegment(_ seg: String) -> UInt64? {
        guard !seg.isEmpty, seg.allSatisfy(\.isASCII), seg.allSatisfy(\.isNumber) else {
            return nil
        }
        if seg.count > 1, seg.hasPrefix("0") {
            return nil
        }
        return UInt64(seg)
    }

    private static func parsePrerelease(_ raw: String) -> [ReleasePreReleaseID]? {
        guard !raw.isEmpty else { return nil }
        var ids: [ReleasePreReleaseID] = []
        for segment in raw.split(separator: ".", omittingEmptySubsequences: false) {
            let text = String(segment)
            guard !text.isEmpty, text.allSatisfy(isValidIdentifierChar) else {
                return nil
            }
            if text.allSatisfy(\.isNumber) {
                guard let number = parseNumericSegment(text) else { return nil }
                ids.append(.numeric(number))
            } else {
                ids.append(.alpha(text))
            }
        }
        return ids
    }

    private static func isValidBuildMetadata(_ raw: String) -> Bool {
        guard !raw.isEmpty else { return false }
        return raw.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { segment in
            !segment.isEmpty && segment.allSatisfy(isValidIdentifierChar)
        }
    }

    private static func isValidIdentifierChar(_ char: Character) -> Bool {
        guard char.isASCII else { return false }
        return char.isLetter || char.isNumber || char == "-"
    }
}
