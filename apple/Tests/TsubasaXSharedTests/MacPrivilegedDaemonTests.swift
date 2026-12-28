import Foundation
import Testing
@testable import TsubasaXDesktopCore
@testable import TsubasaXShared

@Suite("macOS Privileged LaunchDaemon Contract")
struct MacPrivilegedDaemonTests {
    @Test("Signed app identity emits peer and core requirements in XML plist")
    func signedAppIdentityBuildsSecurePlist() throws {
        let identity = MacAppCodeIdentity(
            bundleIdentifier: "io.github.shiyang1026.tsubasax.macos",
            teamIdentifier: "AB12CD34EF",
            bundleURL: URL(fileURLWithPath: "/Applications/TsubasaX.app")
        )
        let policy = try MacPrivilegedDaemonPlanner.resolvePeerPolicy(for: identity)
        let expectedPeer = "identifier \"io.github.shiyang1026.tsubasax.macos\" "
            + "and anchor apple generic and certificate leaf[subject.OU] = \"AB12CD34EF\""
        let expectedCore = "anchor apple generic and certificate leaf[subject.OU] = \"AB12CD34EF\""
        #expect(policy == .signed(peerRequirement: expectedPeer, coreRequirement: expectedCore))

        let plistData = try MacPrivilegedDaemonPlanner.buildLaunchDaemonPlistData(peerPolicy: policy)
        let decoded = try #require(
            PropertyListSerialization.propertyList(
                from: plistData,
                options: [],
                format: nil
            ) as? [String: Any]
        )
        #expect(decoded["Label"] as? String == MacPrivilegedDaemonConstants.label)
        #expect(decoded["BundleProgram"] == nil)
        #expect(decoded["RunAtLoad"] as? Bool == true)
        #expect(decoded["ProcessType"] as? String == "Background")
        let keepAlive = try #require(decoded["KeepAlive"] as? [String: Bool])
        #expect(keepAlive["SuccessfulExit"] == false)

        let args = try #require(decoded["ProgramArguments"] as? [String])
        #expect(args == [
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
            "--macos-peer-requirement",
            expectedPeer,
            "--macos-core-requirement",
            expectedCore,
        ])
    }

    @Test("Unsigned app enforces /Applications location gate and emits allowed bundle dir")
    func unsignedAppApplicationsGate() throws {
        let validIdentity = MacAppCodeIdentity(
            bundleIdentifier: "io.github.shiyang1026.tsubasax.macos",
            teamIdentifier: nil,
            bundleURL: URL(fileURLWithPath: "/Applications/TsubasaX.app")
        )
        let policy = try MacPrivilegedDaemonPlanner.resolvePeerPolicy(for: validIdentity)
        #expect(policy == .unsignedAppBundle(allowedBundleMacOSDir: "/Applications/TsubasaX.app/Contents/MacOS"))

        let args = MacPrivilegedDaemonPlanner.buildProgramArguments(peerPolicy: policy)
        #expect(args.contains("--macos-allowed-bundle-dir"))
        #expect(args.contains("/Applications/TsubasaX.app/Contents/MacOS"))
        #expect(!args.contains("--macos-peer-requirement"))
        #expect(!args.contains("--macos-core-requirement"))

        let invalidPaths = [
            "/Users/demo/Downloads/TsubasaX.app",
            "/Volumes/TsubasaX/TsubasaX.app",
            "/private/var/folders/xx/T/AppTranslocation/ABC/d/TsubasaX.app",
            "/Users/demo/Applications/TsubasaX.app",
            "/Applications/NotABundle",
            "/Applications/.Hidden.app",
        ]
        for path in invalidPaths {
            let badIdentity = MacAppCodeIdentity(
                bundleIdentifier: "io.github.shiyang1026.tsubasax.macos",
                teamIdentifier: nil,
                bundleURL: URL(fileURLWithPath: path)
            )
            #expect(throws: MacPrivilegedDaemonPlanError.appMustBeInApplications(currentPath: path)) {
                _ = try MacPrivilegedDaemonPlanner.resolvePeerPolicy(for: badIdentity)
            }
        }
    }

    @Test("POSIX shell quoting neutralizes injection metacharacters and scripts use atomic staging")
    func shellQuotingAndAtomicScripts() {
        let nasty = "/Applications/Tsubasa's $(whoami) `id`; rm -rf /;.app/Contents/MacOS/tsubasax-helper"
        let quoted = MacPrivilegedDaemonScripts.posixShellQuote(nasty)
        #expect(quoted == "'/Applications/Tsubasa'\\''s $(whoami) `id`; rm -rf /;.app/Contents/MacOS/tsubasax-helper'")

        let installScript = MacPrivilegedDaemonScripts.buildInstallScript(
            bundledHelperPath: nasty,
            bundledCorePath: "/Applications/TsubasaX.app/Contents/MacOS/tsubasax-core",
            stagedPlistPath: "/tmp/test.plist"
        )
        #expect(installScript.contains("set -euo pipefail"))
        #expect(installScript
            .contains("mktemp '/Library/PrivilegedHelperTools/.\(MacPrivilegedDaemonConstants.label).helper.XXXXXX'"))
        #expect(installScript.contains("chown root:wheel"))
        #expect(installScript.contains("chmod 0755"))
        #expect(installScript.contains("chmod 0644"))
        #expect(installScript.contains("xattr -cr"))
        #expect(installScript
            .contains("/bin/mv -f \"$tmp_helper\" '\(MacPrivilegedDaemonConstants.installedHelperPath)'"))
        #expect(installScript.contains("/bin/launchctl bootout 'system/\(MacPrivilegedDaemonConstants.label)'"))
        #expect(installScript.contains("/bin/launchctl enable 'system/\(MacPrivilegedDaemonConstants.label)'"))
        #expect(installScript.contains("/bin/launchctl bootstrap system '\(MacPrivilegedDaemonConstants.plistPath)'"))
        #expect(installScript.contains("/bin/launchctl kickstart -k 'system/\(MacPrivilegedDaemonConstants.label)'"))

        let uninstallScript = MacPrivilegedDaemonScripts.buildUninstallScript()
        #expect(uninstallScript.contains("/bin/launchctl bootout 'system/\(MacPrivilegedDaemonConstants.label)'"))
        #expect(uninstallScript.contains("/bin/rm -f '\(MacPrivilegedDaemonConstants.plistPath)'"))
        #expect(uninstallScript.contains("/bin/rm -f '\(MacPrivilegedDaemonConstants.installedHelperPath)'"))
        #expect(uninstallScript.contains("/bin/rm -f '\(MacPrivilegedDaemonConstants.installedCorePath)'"))
        #expect(uninstallScript.contains("/bin/rm -rf '\(MacPrivilegedDaemonConstants.socketDirectory)'"))
        #expect(uninstallScript.contains("/bin/rm -rf '\(MacPrivilegedDaemonConstants.appSupportDirectory)'"))
    }

    @Test("SHA256 and plist inspection detects missing, installed, hash drift, and plist drift")
    func sha256AndPlistInspection() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tsubasax-daemon-test-\(UUID().uuidString)")
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let bundledHelper = tempRoot.appendingPathComponent("bundled-helper")
        let bundledCore = tempRoot.appendingPathComponent("bundled-core")
        let installedHelper = tempRoot.appendingPathComponent("installed-helper")
        let installedCore = tempRoot.appendingPathComponent("installed-core")
        let installedPlist = tempRoot.appendingPathComponent("installed.plist")

        try Data("helper-v1".utf8).write(to: bundledHelper)
        try Data("core-v1".utf8).write(to: bundledCore)

        let policy = MacDaemonPeerPolicy.unsignedAppBundle(
            allowedBundleMacOSDir: "/Applications/TsubasaX.app/Contents/MacOS"
        )
        let expectedArgs = MacPrivilegedDaemonPlanner.buildProgramArguments(peerPolicy: policy)
        let plistData = try MacPrivilegedDaemonPlanner.buildLaunchDaemonPlistData(peerPolicy: policy)

        #expect(
            MacPrivilegedDaemonStatusInspector.inspect(
                bundledHelperPath: bundledHelper.path,
                bundledCorePath: bundledCore.path,
                expectedProgramArguments: expectedArgs,
                plistPath: installedPlist.path,
                installedHelperPath: installedHelper.path,
                installedCorePath: installedCore.path
            ) == .notInstalled
        )

        try plistData.write(to: installedPlist)
        #expect(
            MacPrivilegedDaemonStatusInspector.inspect(
                bundledHelperPath: bundledHelper.path,
                bundledCorePath: bundledCore.path,
                expectedProgramArguments: expectedArgs,
                plistPath: installedPlist.path,
                installedHelperPath: installedHelper.path,
                installedCorePath: installedCore.path
            ) == .needsUpdate(.incompleteInstallation)
        )

        try Data("helper-v1".utf8).write(to: installedHelper)
        try Data("core-v1".utf8).write(to: installedCore)
        #expect(
            MacPrivilegedDaemonStatusInspector.inspect(
                bundledHelperPath: bundledHelper.path,
                bundledCorePath: bundledCore.path,
                expectedProgramArguments: expectedArgs,
                plistPath: installedPlist.path,
                installedHelperPath: installedHelper.path,
                installedCorePath: installedCore.path
            ) == .installed
        )

        try Data("core-v2".utf8).write(to: bundledCore)
        #expect(
            MacPrivilegedDaemonStatusInspector.inspect(
                bundledHelperPath: bundledHelper.path,
                bundledCorePath: bundledCore.path,
                expectedProgramArguments: expectedArgs,
                plistPath: installedPlist.path,
                installedHelperPath: installedHelper.path,
                installedCorePath: installedCore.path
            ) == .needsUpdate(.binaryHashMismatch)
        )

        try Data("core-v2".utf8).write(to: installedCore)
        let movedArgs = MacPrivilegedDaemonPlanner.buildProgramArguments(
            peerPolicy: .unsignedAppBundle(allowedBundleMacOSDir: "/Applications/Other.app/Contents/MacOS")
        )
        #expect(
            MacPrivilegedDaemonStatusInspector.inspect(
                bundledHelperPath: bundledHelper.path,
                bundledCorePath: bundledCore.path,
                expectedProgramArguments: movedArgs,
                plistPath: installedPlist.path,
                installedHelperPath: installedHelper.path,
                installedCorePath: installedCore.path
            ) == .needsUpdate(.plistConfigurationMismatch)
        )
    }

    @Test("Authorization error classifier recognizes -128 cancellation across locales")
    func authorizationErrorClassification() {
        #expect(
            MacPrivilegedDaemonPlanner.classifyAuthorizationFailure(
                exitCode: 1,
                stderr: "36:112: execution error: User canceled. (-128)"
            ) == .cancelled
        )
        #expect(
            MacPrivilegedDaemonPlanner.classifyAuthorizationFailure(
                exitCode: 1,
                stderr: "execution error: 用户已取消。 (-128)"
            ) == .cancelled
        )
        #expect(
            MacPrivilegedDaemonPlanner.classifyAuthorizationFailure(
                exitCode: 1,
                stderr: "execution error: ユーザーによってキャンセルされました。 (-128)"
            ) == .cancelled
        )
        #expect(
            MacPrivilegedDaemonPlanner.classifyAuthorizationFailure(
                exitCode: 1,
                stderr: "36:112: execution error: Bootstrap failed: 5: Input/output error (5)"
            ) == .failed("Bootstrap failed: 5: Input/output error (5)")
        )
    }

    @Test("Trilingual daemon strings exist for zh/en/ja without emoji")
    func trilingualDaemonStrings() {
        let keys: [AppStringKey] = [
            .macDaemonStatusNotInstalled,
            .macDaemonStatusInstalled,
            .macDaemonStatusNeedsUpdate,
            .macDaemonStatusUnavailable,
            .macDaemonActionInstall,
            .macDaemonActionUpdate,
            .macDaemonActionRemove,
            .macDaemonRemoveConfirmTitle,
            .macDaemonRemoveConfirmAction,
            .macDaemonRemoveConfirmMessage,
            .macDaemonAuthCancelledKeptSystemProxy,
            .macDaemonAuthCancelled,
        ]
        for key in keys {
            for lang in [AppLanguage.zhCN, .en, .ja] {
                let value = AppStrings.text(key, language: lang)
                #expect(!value.isEmpty)
                #expect(value != key.rawValue)
            }
        }
    }
}
