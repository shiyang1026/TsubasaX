import Darwin
import Foundation
import TsubasaXDesktopCore

struct MacAppPaths {
    let appSupportRoot: URL
    let cachesRoot: URL
    let userHelperSocketPath: String

    static func resolve(fileManager: FileManager = .default) -> MacAppPaths {
        let appSupportBase = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let cachesBase = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory

        let appSupportRoot = appSupportBase.appendingPathComponent("TsubasaX", isDirectory: true)
        let cachesRoot = cachesBase.appendingPathComponent("TsubasaX", isDirectory: true)
        let socketPath = resolveShortUserSocketPath(appSupportRoot: appSupportRoot, fileManager: fileManager)
        return MacAppPaths(
            appSupportRoot: appSupportRoot,
            cachesRoot: cachesRoot,
            userHelperSocketPath: socketPath
        )
    }

    var configURL: URL {
        appSupportRoot.appendingPathComponent("config.json")
    }

    var secretsURL: URL {
        appSupportRoot.appendingPathComponent("secrets.json")
    }

    var lastGoodConfigURL: URL {
        appSupportRoot.appendingPathComponent("config.last-good.json")
    }

    var runtimeDirectory: URL {
        appSupportRoot.appendingPathComponent("runtime", isDirectory: true)
    }

    var meshStateDirectory: URL {
        appSupportRoot.appendingPathComponent("mesh", isDirectory: true)
    }

    var coreBaseConfigURL: URL {
        runtimeDirectory.appendingPathComponent("core-base.json")
    }

    var userWorkDirectory: URL {
        cachesRoot.appendingPathComponent("user-workdir", isDirectory: true)
    }

    var userTempDirectory: URL {
        cachesRoot.appendingPathComponent("user-tmp", isDirectory: true)
    }

    var userCacheDBURL: URL {
        cachesRoot.appendingPathComponent("cache-user.db")
    }

    var rulesetsDirectory: URL {
        userWorkDirectory.appendingPathComponent("rulesets", isDirectory: true)
    }

    var tempDirectory: URL {
        userTempDirectory
    }

    var logsDirectory: URL {
        cachesRoot.appendingPathComponent("logs", isDirectory: true)
    }

    var userHelperStateDirectory: URL {
        cachesRoot.appendingPathComponent("helper-state", isDirectory: true)
    }

    var bundledHelperURL: URL {
        Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/tsubasax-helper")
    }

    var bundledCoreURL: URL {
        Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/tsubasax-core")
    }

    func ensureDirectoriesExist(fileManager: FileManager = .default) {
        let dirs = [
            appSupportRoot,
            runtimeDirectory,
            meshStateDirectory,
            userWorkDirectory,
            rulesetsDirectory,
            cachesRoot,
            userTempDirectory,
            logsDirectory,
            userHelperStateDirectory,
        ]
        for dir in dirs {
            try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try? fileManager.setAttributes(
            [.posixPermissions: NSNumber(value: 0o700)],
            ofItemAtPath: appSupportRoot.path
        )
        try? fileManager.setAttributes(
            [.posixPermissions: NSNumber(value: 0o700)],
            ofItemAtPath: runtimeDirectory.path
        )
        try? fileManager.setAttributes(
            [.posixPermissions: NSNumber(value: 0o700)],
            ofItemAtPath: meshStateDirectory.path
        )
    }

    private static func resolveShortUserSocketPath(
        appSupportRoot: URL,
        fileManager: FileManager
    ) -> String {
        let uid = geteuid()
        // Prefer Apple's private per-user $TMPDIR when within the 103-byte sun_path budget.
        let tempCandidate = fileManager.temporaryDirectory
            .appendingPathComponent("tsubasax-h-\(uid).sock").path
        if tempCandidate.utf8.count <= TsubasaXIPCConstants.maxUnixSocketPathBytes {
            return tempCandidate
        }
        let appSupportCandidate = appSupportRoot
            .appendingPathComponent("run/h.sock").path
        if appSupportCandidate.utf8.count <= TsubasaXIPCConstants.maxUnixSocketPathBytes {
            return appSupportCandidate
        }
        return "/tmp/tsubasax-u\(uid)/h.sock"
    }
}
