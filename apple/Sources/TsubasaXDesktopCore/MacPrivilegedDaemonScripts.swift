import CryptoKit
import Foundation

public enum MacDaemonUpdateReason: Sendable, Equatable {
    case incompleteInstallation
    case binaryHashMismatch
    case plistConfigurationMismatch
}

public enum MacPrivilegedDaemonInstallStatus: Sendable, Equatable {
    case notInstalled
    case installed
    case needsUpdate(MacDaemonUpdateReason)
}

public enum MacPrivilegedDaemonScripts {
    public static func posixShellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func buildInstallScript(
        bundledHelperPath: String,
        bundledCorePath: String,
        stagedPlistPath: String
    ) -> String {
        let label = MacPrivilegedDaemonConstants.label
        let helperToolsDir = posixShellQuote(MacPrivilegedDaemonConstants.helperToolsDirectory)
        let launchDaemonsDir = posixShellQuote("/Library/LaunchDaemons")
        let socketDir = posixShellQuote(MacPrivilegedDaemonConstants.socketDirectory)
        let appSupportDir = posixShellQuote(MacPrivilegedDaemonConstants.appSupportDirectory)
        let stateDir = posixShellQuote(MacPrivilegedDaemonConstants.stateDirectory)
        let dstHelper = posixShellQuote(MacPrivilegedDaemonConstants.installedHelperPath)
        let dstCore = posixShellQuote(MacPrivilegedDaemonConstants.installedCorePath)
        let dstPlist = posixShellQuote(MacPrivilegedDaemonConstants.plistPath)
        let srcHelper = posixShellQuote(bundledHelperPath)
        let srcCore = posixShellQuote(bundledCorePath)
        let srcPlist = posixShellQuote(stagedPlistPath)
        let serviceTarget = posixShellQuote("system/\(label)")
        let tmpHelperTemplate = posixShellQuote(
            "\(MacPrivilegedDaemonConstants.helperToolsDirectory)/.\(label).helper.XXXXXX"
        )
        let tmpCoreTemplate = posixShellQuote(
            "\(MacPrivilegedDaemonConstants.helperToolsDirectory)/.\(label).core.XXXXXX"
        )
        let tmpPlistTemplate = posixShellQuote(
            "/Library/LaunchDaemons/.\(MacPrivilegedDaemonConstants.plistFileName).XXXXXX"
        )

        return [
            "set -euo pipefail",
            "umask 022",
            "/usr/bin/install -d -o root -g wheel -m 0755 \(helperToolsDir) \(launchDaemonsDir) \(socketDir)",
            "/usr/bin/install -d -o root -g wheel -m 0755 \(appSupportDir)",
            "/usr/bin/install -d -o root -g wheel -m 0700 \(stateDir)",
            "tmp_helper=\"$(/usr/bin/mktemp \(tmpHelperTemplate))\"",
            "tmp_core=\"$(/usr/bin/mktemp \(tmpCoreTemplate))\"",
            "tmp_plist=\"$(/usr/bin/mktemp \(tmpPlistTemplate))\"",
            "cleanup() {",
            "  /bin/rm -f \"$tmp_helper\" \"$tmp_core\" \"$tmp_plist\"",
            "}",
            "trap cleanup EXIT",
            "/bin/cp -f \(srcHelper) \"$tmp_helper\"",
            "/usr/sbin/chown root:wheel \"$tmp_helper\"",
            "/bin/chmod 0755 \"$tmp_helper\"",
            "/usr/bin/xattr -cr \"$tmp_helper\" 2>/dev/null || true",
            "/bin/cp -f \(srcCore) \"$tmp_core\"",
            "/usr/sbin/chown root:wheel \"$tmp_core\"",
            "/bin/chmod 0755 \"$tmp_core\"",
            "/usr/bin/xattr -cr \"$tmp_core\" 2>/dev/null || true",
            "/bin/cp -f \(srcPlist) \"$tmp_plist\"",
            "/usr/sbin/chown root:wheel \"$tmp_plist\"",
            "/bin/chmod 0644 \"$tmp_plist\"",
            "/usr/bin/xattr -cr \"$tmp_plist\" 2>/dev/null || true",
            "/bin/mv -f \"$tmp_helper\" \(dstHelper)",
            "/bin/mv -f \"$tmp_core\" \(dstCore)",
            "/bin/mv -f \"$tmp_plist\" \(dstPlist)",
            "/bin/launchctl bootout \(serviceTarget) 2>/dev/null || true",
            "for _ in 1 2 3 4 5 6 7 8 9 10; do",
            "  if ! /bin/launchctl print \(serviceTarget) >/dev/null 2>&1; then",
            "    break",
            "  fi",
            "  /bin/sleep 0.15",
            "done",
            "/bin/launchctl enable \(serviceTarget)",
            "/bin/launchctl bootstrap system \(dstPlist)",
            "/bin/launchctl kickstart -k \(serviceTarget)",
            "",
        ].joined(separator: "\n")
    }

    public static func buildUninstallScript() -> String {
        let serviceTarget = posixShellQuote("system/\(MacPrivilegedDaemonConstants.label)")
        let dstPlist = posixShellQuote(MacPrivilegedDaemonConstants.plistPath)
        let dstHelper = posixShellQuote(MacPrivilegedDaemonConstants.installedHelperPath)
        let dstCore = posixShellQuote(MacPrivilegedDaemonConstants.installedCorePath)
        let socketDir = posixShellQuote(MacPrivilegedDaemonConstants.socketDirectory)
        let appSupportDir = posixShellQuote(MacPrivilegedDaemonConstants.appSupportDirectory)

        return [
            "set -euo pipefail",
            "/bin/launchctl bootout \(serviceTarget) 2>/dev/null || true",
            "/bin/rm -f \(dstPlist)",
            "/bin/rm -f \(dstHelper)",
            "/bin/rm -f \(dstCore)",
            "/bin/rm -rf \(socketDir)",
            "/bin/rm -rf \(appSupportDir)",
            "",
        ].joined(separator: "\n")
    }
}

public enum MacPrivilegedDaemonStatusInspector {
    public static func inspect(
        bundledHelperPath: String,
        bundledCorePath: String,
        expectedProgramArguments: [String]? = nil,
        plistPath: String = MacPrivilegedDaemonConstants.plistPath,
        installedHelperPath: String = MacPrivilegedDaemonConstants.installedHelperPath,
        installedCorePath: String = MacPrivilegedDaemonConstants.installedCorePath,
        fileManager: FileManager = .default
    ) -> MacPrivilegedDaemonInstallStatus {
        let hasPlist = fileManager.fileExists(atPath: plistPath)
        let hasHelper = fileManager.fileExists(atPath: installedHelperPath)
        let hasCore = fileManager.fileExists(atPath: installedCorePath)

        if !hasPlist, !hasHelper, !hasCore {
            return .notInstalled
        }
        guard hasPlist, hasHelper, hasCore else {
            return .needsUpdate(.incompleteInstallation)
        }

        guard let bundledHelperHash = sha256Hex(ofFileAtPath: bundledHelperPath),
              let installedHelperHash = sha256Hex(ofFileAtPath: installedHelperPath),
              bundledHelperHash == installedHelperHash,
              let bundledCoreHash = sha256Hex(ofFileAtPath: bundledCorePath),
              let installedCoreHash = sha256Hex(ofFileAtPath: installedCorePath),
              bundledCoreHash == installedCoreHash
        else {
            return .needsUpdate(.binaryHashMismatch)
        }

        if let expectedProgramArguments {
            guard matchesInstalledPlist(
                atPath: plistPath,
                expectedLabel: MacPrivilegedDaemonConstants.label,
                expectedProgramArguments: expectedProgramArguments
            ) else {
                return .needsUpdate(.plistConfigurationMismatch)
            }
        }
        return .installed
    }

    public static func hasAnySystemArtifacts(
        plistPath: String = MacPrivilegedDaemonConstants.plistPath,
        installedHelperPath: String = MacPrivilegedDaemonConstants.installedHelperPath,
        installedCorePath: String = MacPrivilegedDaemonConstants.installedCorePath,
        socketDirectory: String = MacPrivilegedDaemonConstants.socketDirectory,
        appSupportDirectory: String = MacPrivilegedDaemonConstants.appSupportDirectory,
        fileManager: FileManager = .default
    ) -> Bool {
        [plistPath, installedHelperPath, installedCorePath, socketDirectory, appSupportDirectory]
            .contains { fileManager.fileExists(atPath: $0) }
    }

    public static func sha256Hex(ofFileAtPath path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else {
            return nil
        }
        defer { try? handle.close() }

        var hasher = SHA256()
        let chunkSize = 64 * 1024
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: chunkSize)
            } catch {
                return nil
            }
            guard let chunk, !chunk.isEmpty else {
                break
            }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func matchesInstalledPlist(
        atPath path: String,
        expectedLabel: String,
        expectedProgramArguments: [String]
    ) -> Bool {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data,
                  options: [],
                  format: nil
              ) as? [String: Any],
              let label = plist["Label"] as? String,
              label == expectedLabel,
              let programArgs = plist["ProgramArguments"] as? [String]
        else {
            return false
        }
        return programArgs == expectedProgramArguments
    }
}
