import AppKit
import Foundation
import Observation
import TsubasaXDesktopCore
#if canImport(Sparkle)
import Sparkle
#endif

enum MacUpdateCheckState: Equatable {
    case idle
    case checking
    case upToDate(currentVersion: String)
    case updateAvailable(MacAppUpdateInfo)
    case downloading(info: MacAppUpdateInfo, receivedBytes: Int64, totalBytes: Int64)
    case readyToInstall(info: MacAppUpdateInfo, downloaded: DownloadedMacDMG)
    case failed(String)
}

@Observable
@MainActor
final class SparkleUpdaterController: NSObject {
    private static let lastCheckDefaultsKey = "tsubasax.macos.updater.lastGitHubCheckTimestamp"
    private static let autoCheckCooldownInterval: TimeInterval = 6 * 3600

    private(set) var isConfigured = false
    private(set) var canCheckForUpdates = true
    private(set) var lastCheckDate: Date?
    private(set) var checkState: MacUpdateCheckState = .idle
    private(set) var isPreparingInstaller = false
    var automaticallyChecksForUpdates: Bool {
        didSet { syncAutoCheckPreference() }
    }

    var automaticallyDownloadsUpdates: Bool {
        didSet { syncAutoDownloadPreference() }
    }

    var onBeforeInstallUpdate: (@MainActor () async -> Void)?
    var onBeforeOpenDMGInstaller: (@MainActor () async -> Void)?

    var isChecking: Bool {
        checkState == .checking
    }

    var isDownloading: Bool {
        if case .downloading = checkState { return true }
        return false
    }

    #if canImport(Sparkle)
    private var controller: SPUStandardUpdaterController?
    #endif
    private var activeCheckTask: Task<Void, Never>?
    private var activeDownloadTask: Task<Void, Never>?
    private var scheduledAutoCheckTask: Task<Void, Never>?

    init(
        autoCheck: Bool = true,
        autoDownload: Bool = false
    ) {
        automaticallyChecksForUpdates = autoCheck
        automaticallyDownloadsUpdates = autoDownload
        super.init()
        configureIfSigned()
        if !isConfigured {
            restoreLastCheckDate()
            scheduleAutomaticGitHubCheckIfNeeded()
        }
    }

    func checkForUpdates() {
        #if canImport(Sparkle)
        if let controller {
            controller.checkForUpdates(nil)
            lastCheckDate = controller.updater.lastUpdateCheckDate
            return
        }
        #endif
        checkGitHubReleases(isAutomatic: false)
    }

    func downloadAvailableDMG() {
        guard !isConfigured,
              activeDownloadTask == nil,
              case let .updateAvailable(info) = checkState
        else {
            return
        }
        guard info.dmgDownloadURL != nil else {
            openDownloadURL(info.htmlURL)
            return
        }

        let totalExpected = info.dmgSizeBytes ?? 0
        checkState = .downloading(info: info, receivedBytes: 0, totalBytes: totalExpected)
        let version = AppBundleVersion.shortVersion()
        let onProgress: @Sendable (Int64, Int64) -> Void = { [weak self] received, total in
            let target = self
            Task { @MainActor in
                guard let target, case .downloading = target.checkState else { return }
                let effectiveTotal = total > 0 ? total : totalExpected
                target.checkState = .downloading(
                    info: info,
                    receivedBytes: received,
                    totalBytes: effectiveTotal
                )
            }
        }
        activeDownloadTask = Task { [weak self] in
            defer { self?.activeDownloadTask = nil }
            let downloader = GitHubDMGDownloader()
            do {
                let downloaded = try await downloader.download(
                    info: info,
                    userAgentVersion: version,
                    onProgress: onProgress
                )
                guard let self, !Task.isCancelled else { return }
                checkState = .readyToInstall(info: info, downloaded: downloaded)
            } catch is CancellationError {
                guard let self else { return }
                checkState = .updateAvailable(info)
            } catch {
                guard let self, !Task.isCancelled else { return }
                checkState = .failed(error.localizedDescription)
            }
        }
    }

    func cancelDownload() {
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        if case let .downloading(info, _, _) = checkState {
            checkState = .updateAvailable(info)
        }
    }

    func stopProxyAndOpenDownloadedDMG() async {
        guard case let .readyToInstall(_, downloaded) = checkState, !isPreparingInstaller else {
            return
        }
        isPreparingInstaller = true
        defer { isPreparingInstaller = false }
        await onBeforeOpenDMGInstaller?()
        NSWorkspace.shared.open(downloaded.fileURL)
    }

    func revealDownloadedDMGInFinder() {
        guard case let .readyToInstall(_, downloaded) = checkState else { return }
        NSWorkspace.shared.activateFileViewerSelecting([downloaded.fileURL])
    }

    func openDownloadURL(_ url: URL) {
        guard GitHubReleaseUpdateSelector.isAllowedGitHubURL(url) else { return }
        NSWorkspace.shared.open(url)
    }

    private func configureIfSigned() {
        let publicKey = (Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let feedURL = (Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !publicKey.isEmpty, !feedURL.isEmpty, !publicKey.hasPrefix("$(") else {
            isConfigured = false
            canCheckForUpdates = true
            return
        }

        #if canImport(Sparkle)
        let updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: nil
        )
        updaterController.updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
        updaterController.updater.automaticallyDownloadsUpdates = automaticallyDownloadsUpdates
        controller = updaterController
        isConfigured = true
        canCheckForUpdates = updaterController.updater.canCheckForUpdates
        lastCheckDate = updaterController.updater.lastUpdateCheckDate
        #else
        isConfigured = false
        canCheckForUpdates = true
        #endif
    }

    private func syncAutoCheckPreference() {
        #if canImport(Sparkle)
        if let controller {
            controller.updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
            return
        }
        #endif
        if automaticallyChecksForUpdates {
            scheduleAutomaticGitHubCheckIfNeeded()
        } else {
            scheduledAutoCheckTask?.cancel()
            scheduledAutoCheckTask = nil
        }
    }

    private func syncAutoDownloadPreference() {
        #if canImport(Sparkle)
        controller?.updater.automaticallyDownloadsUpdates = automaticallyDownloadsUpdates
        #endif
    }

    private func restoreLastCheckDate() {
        let timestamp = UserDefaults.standard.double(forKey: Self.lastCheckDefaultsKey)
        if timestamp > 0 {
            lastCheckDate = Date(timeIntervalSince1970: timestamp)
        }
    }

    private func scheduleAutomaticGitHubCheckIfNeeded() {
        guard !isConfigured, automaticallyChecksForUpdates else { return }
        if let lastCheckDate, Date().timeIntervalSince(lastCheckDate) < Self.autoCheckCooldownInterval {
            return
        }
        scheduledAutoCheckTask?.cancel()
        scheduledAutoCheckTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.checkGitHubReleases(isAutomatic: true)
        }
    }

    private func checkGitHubReleases(isAutomatic: Bool) {
        guard !isConfigured, activeCheckTask == nil, activeDownloadTask == nil else { return }
        let currentVersion = AppBundleVersion.shortVersion()
        if !isAutomatic {
            checkState = .checking
        }
        activeCheckTask = Task { [weak self] in
            defer { self?.activeCheckTask = nil }
            do {
                let client = try GitHubReleaseUpdateClient()
                let result = try await client.checkForUpdates(currentVersion: currentVersion)
                guard let self, !Task.isCancelled else { return }
                let now = Date()
                lastCheckDate = now
                UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.lastCheckDefaultsKey)
                switch result {
                case let .upToDate(version):
                    checkState = .upToDate(currentVersion: version)
                case let .updateAvailable(info):
                    checkState = .updateAvailable(info)
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                if !isAutomatic {
                    checkState = .failed(error.localizedDescription)
                }
            }
        }
    }
}

#if canImport(Sparkle)
extension SparkleUpdaterController: @MainActor SPUUpdaterDelegate {
    func updater(_: SPUUpdater, willInstallUpdate _: SUAppcastItem) {
        let handler = onBeforeInstallUpdate
        Task { @MainActor in
            await handler?()
        }
    }
}
#endif
