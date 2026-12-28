import Foundation
#if os(macOS)
import Security
#endif

public enum MacPrivilegedDaemonConstants {
    public static let label = "io.github.shiyang1026.tsubasax.helper"
    public static let plistFileName = "io.github.shiyang1026.tsubasax.helper.plist"
    public static let plistPath = "/Library/LaunchDaemons/io.github.shiyang1026.tsubasax.helper.plist"
    public static let helperToolsDirectory = "/Library/PrivilegedHelperTools"
    public static let installedHelperPath = "/Library/PrivilegedHelperTools/io.github.shiyang1026.tsubasax.helper"
    public static let installedCorePath = "/Library/PrivilegedHelperTools/io.github.shiyang1026.tsubasax.core"
    public static let socketDirectory = "/var/run/tsubasax"
    public static let socketPath = TsubasaXIPCConstants.macOSDaemonSocketPath
    public static let appSupportDirectory = "/Library/Application Support/TsubasaX"
    public static let stateDirectory = "/Library/Application Support/TsubasaX/state"
    public static let uiCrashPolicy = "rollback:15"
    public static let defaultBundleIdentifier = "io.github.shiyang1026.tsubasax.macos"
}

public struct MacAppCodeIdentity: Sendable, Equatable {
    public let bundleIdentifier: String
    public let teamIdentifier: String?
    public let bundleURL: URL

    public init(bundleIdentifier: String, teamIdentifier: String?, bundleURL: URL) {
        self.bundleIdentifier = bundleIdentifier
        self.teamIdentifier = teamIdentifier
        self.bundleURL = bundleURL
    }
}

public enum MacDaemonPeerPolicy: Sendable, Equatable {
    case signed(peerRequirement: String, coreRequirement: String)
    case unsignedAppBundle(allowedBundleMacOSDir: String)
}

public enum MacPrivilegedDaemonPlanError: LocalizedError, Sendable, Equatable {
    case appMustBeInApplications(currentPath: String)
    case invalidBundleIdentifier(String)
    case invalidTeamIdentifier(String)
    case plistSerializationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .appMustBeInApplications:
            return "未签名版本需将 TsubasaX.app 移入「应用程序（/Applications）」文件夹后再启用系统特权服务"
        case let .invalidBundleIdentifier(identifier):
            return "应用标识无效：\(identifier)"
        case let .invalidTeamIdentifier(teamID):
            return "签名团队标识无效：\(teamID)"
        case let .plistSerializationFailed(reason):
            return "生成系统服务配置失败：\(reason)"
        }
    }
}

public enum MacAuthorizationFailureKind: Sendable, Equatable {
    case cancelled
    case failed(String)
}

public enum MacPrivilegedDaemonPlanner {
    public static func detectCurrentAppIdentity(bundle: Bundle = .main) -> MacAppCodeIdentity {
        let fallbackBundleID = bundle.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        #if os(macOS)
        let signingInfo = readCurrentProcessSigningInfo()
        let resolvedBundleID = !fallbackBundleID.isEmpty
            ? fallbackBundleID
            : (signingInfo.identifier ?? MacPrivilegedDaemonConstants.defaultBundleIdentifier)
        return MacAppCodeIdentity(
            bundleIdentifier: resolvedBundleID,
            teamIdentifier: signingInfo.teamIdentifier,
            bundleURL: bundle.bundleURL
        )
        #else
        let resolvedBundleID = fallbackBundleID.isEmpty
            ? MacPrivilegedDaemonConstants.defaultBundleIdentifier
            : fallbackBundleID
        return MacAppCodeIdentity(
            bundleIdentifier: resolvedBundleID,
            teamIdentifier: nil,
            bundleURL: bundle.bundleURL
        )
        #endif
    }

    public static func resolvePeerPolicy(
        for identity: MacAppCodeIdentity
    ) throws -> MacDaemonPeerPolicy {
        if let rawTeam = identity.teamIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTeam.isEmpty
        {
            guard isValidTeamIdentifier(rawTeam) else {
                throw MacPrivilegedDaemonPlanError.invalidTeamIdentifier(rawTeam)
            }
            let bundleID = identity.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidBundleIdentifier(bundleID) else {
                throw MacPrivilegedDaemonPlanError.invalidBundleIdentifier(bundleID)
            }
            let peerRequirement = "identifier \"\(bundleID)\" and anchor apple generic "
                + "and certificate leaf[subject.OU] = \"\(rawTeam)\""
            let coreRequirement = "anchor apple generic "
                + "and certificate leaf[subject.OU] = \"\(rawTeam)\""
            return .signed(peerRequirement: peerRequirement, coreRequirement: coreRequirement)
        }

        let resolvedBundlePath = normalizedAbsolutePath(for: identity.bundleURL)
        guard isEligibleUnsignedApplicationsBundlePath(resolvedBundlePath) else {
            throw MacPrivilegedDaemonPlanError.appMustBeInApplications(currentPath: resolvedBundlePath)
        }
        let macOSDir = URL(fileURLWithPath: resolvedBundlePath, isDirectory: true)
            .appendingPathComponent("Contents/MacOS", isDirectory: true)
            .standardizedFileURL.path
        return .unsignedAppBundle(allowedBundleMacOSDir: macOSDir)
    }

    public static func isEligibleUnsignedApplicationsBundlePath(_ rawPath: String) -> Bool {
        let normalized = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        guard normalized.hasPrefix("/Applications/"),
              normalized.hasSuffix(".app"),
              !normalized.contains("/AppTranslocation/"),
              !normalized.contains("\0"),
              !normalized.contains("\n"),
              !normalized.contains("\r")
        else {
            return false
        }
        let relative = String(normalized.dropFirst("/Applications/".count))
        return !relative.isEmpty && !relative.hasPrefix(".")
    }

    public static func buildProgramArguments(peerPolicy: MacDaemonPeerPolicy) -> [String] {
        var args = [
            MacPrivilegedDaemonConstants.installedHelperPath,
            "--service",
            "--endpoint",
            MacPrivilegedDaemonConstants.socketPath,
            "--core-binary",
            MacPrivilegedDaemonConstants.installedCorePath,
            "--state-dir",
            MacPrivilegedDaemonConstants.stateDirectory,
            "--ui-crash-policy",
            MacPrivilegedDaemonConstants.uiCrashPolicy,
        ]
        switch peerPolicy {
        case let .signed(peerRequirement, coreRequirement):
            args.append(contentsOf: [
                "--macos-peer-requirement",
                peerRequirement,
                "--macos-core-requirement",
                coreRequirement,
            ])
        case let .unsignedAppBundle(allowedBundleMacOSDir):
            args.append(contentsOf: [
                "--macos-allowed-bundle-dir",
                allowedBundleMacOSDir,
            ])
        }
        return args
    }

    public static func buildLaunchDaemonPlistDictionary(
        peerPolicy: MacDaemonPeerPolicy
    ) -> [String: Any] {
        [
            "Label": MacPrivilegedDaemonConstants.label,
            "ProgramArguments": buildProgramArguments(peerPolicy: peerPolicy),
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ProcessType": "Background",
        ]
    }

    public static func buildLaunchDaemonPlistData(
        peerPolicy: MacDaemonPeerPolicy
    ) throws -> Data {
        let dict = buildLaunchDaemonPlistDictionary(peerPolicy: peerPolicy)
        do {
            return try PropertyListSerialization.data(
                fromPropertyList: dict,
                format: .xml,
                options: 0
            )
        } catch {
            throw MacPrivilegedDaemonPlanError.plistSerializationFailed(error.localizedDescription)
        }
    }

    public static func classifyAuthorizationFailure(
        exitCode: Int32,
        stderr: String
    ) -> MacAuthorizationFailureKind {
        let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        let isCancelled = trimmed.contains("(-128)")
            || lowered.contains("erraeusercanceled")
            || lowered.contains("user canceled")
            || lowered.contains("user cancelled")
            || trimmed.contains("用户已取消")
            || trimmed.contains("ユーザーによってキャンセル")
        if isCancelled {
            return .cancelled
        }
        if trimmed.isEmpty {
            return .failed("管理员授权命令执行失败（退出码 \(exitCode)）")
        }
        let cleaned = stripAppleScriptErrorPrefix(trimmed)
        return .failed(cleaned)
    }

    private static func normalizedAbsolutePath(for url: URL) -> String {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        if resolved.hasSuffix("/"), resolved.count > 1 {
            return String(resolved.dropLast())
        }
        return resolved
    }

    private static func isValidTeamIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 32 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
        }
    }

    private static func isValidBundleIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 255 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || scalar == "." || scalar == "-" || scalar == "_"
        }
    }

    private static func stripAppleScriptErrorPrefix(_ text: String) -> String {
        if let range = text.range(of: "execution error:") {
            let suffix = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !suffix.isEmpty {
                return suffix
            }
        }
        return text
    }

    #if os(macOS)
    private static func readCurrentProcessSigningInfo() -> (teamIdentifier: String?, identifier: String?) {
        var secCode: SecCode?
        guard SecCodeCopySelf([], &secCode) == errSecSuccess, let secCode else {
            return (nil, nil)
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(secCode, [], &staticCode) == errSecSuccess, let staticCode else {
            return (nil, nil)
        }
        var infoCF: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any]
        else {
            return (nil, nil)
        }
        let team = (info[kSecCodeInfoTeamIdentifier as String] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let identifier = (info[kSecCodeInfoIdentifier as String] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (
            team?.isEmpty == false ? team : nil,
            identifier?.isEmpty == false ? identifier : nil
        )
    }
    #endif
}
