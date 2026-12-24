import Foundation
import Observation
#if canImport(Sparkle)
import Sparkle
#endif

@Observable
@MainActor
final class SparkleUpdaterController: NSObject {
    private(set) var isConfigured = false
    private(set) var canCheckForUpdates = false
    private(set) var lastCheckDate: Date?
    var automaticallyChecksForUpdates: Bool {
        didSet { syncAutoCheckPreference() }
    }

    var automaticallyDownloadsUpdates: Bool {
        didSet { syncAutoDownloadPreference() }
    }

    var onBeforeInstallUpdate: (@MainActor () async -> Void)?

    #if canImport(Sparkle)
    private var controller: SPUStandardUpdaterController?
    #endif

    init(
        autoCheck: Bool = true,
        autoDownload: Bool = false
    ) {
        automaticallyChecksForUpdates = autoCheck
        automaticallyDownloadsUpdates = autoDownload
        super.init()
        configureIfSigned()
    }

    func checkForUpdates() {
        #if canImport(Sparkle)
        guard let controller else { return }
        controller.checkForUpdates(nil)
        lastCheckDate = controller.updater.lastUpdateCheckDate
        #endif
    }

    private func configureIfSigned() {
        let publicKey = (Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let feedURL = (Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !publicKey.isEmpty, !feedURL.isEmpty, !publicKey.hasPrefix("$(") else {
            isConfigured = false
            canCheckForUpdates = false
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
        canCheckForUpdates = false
        #endif
    }

    private func syncAutoCheckPreference() {
        #if canImport(Sparkle)
        controller?.updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
        #endif
    }

    private func syncAutoDownloadPreference() {
        #if canImport(Sparkle)
        controller?.updater.automaticallyDownloadsUpdates = automaticallyDownloadsUpdates
        #endif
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
