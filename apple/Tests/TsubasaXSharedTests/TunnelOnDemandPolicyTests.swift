import Foundation
import TsubasaXShared
import XCTest

final class TunnelOnDemandPolicyTests: XCTestCase {
    func testMobileNetworkSettingsDefaultsAndLegacyDecoding() throws {
        let defaults = MobileNetworkSettings()
        XCTAssertFalse(defaults.onDemandEnabled)
        XCTAssertEqual(defaults.tunStack, .system)

        let emptyJSON = Data("{}".utf8)
        let decoded = try JSONDecoder().decode(MobileNetworkSettings.self, from: emptyJSON)
        XCTAssertFalse(decoded.onDemandEnabled)
        XCTAssertTrue(decoded.excludeLocalNetworks)
        XCTAssertTrue(decoded.excludeAPNs)
        XCTAssertTrue(decoded.excludeCellularServices)
        XCTAssertEqual(decoded.tunIPv4Address, TsubasaXConstants.defaultTunIPv4)

        let explicitOnJSON = Data(#"{"onDemandEnabled":true,"conservativeMTU":true}"#.utf8)
        let explicit = try JSONDecoder().decode(MobileNetworkSettings.self, from: explicitOnJSON)
        XCTAssertTrue(explicit.onDemandEnabled)
        XCTAssertTrue(explicit.conservativeMTU)
    }

    func testOnDemandCoordinatorDisarmsOnCrashMismatchAndExternalStop() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let userStopSentinel = ExtensionSentinel(
            pid: 42,
            startedAt: now.addingTimeInterval(-60),
            lastFootprintBytes: 20_000_000,
            cleanShutdown: true,
            stopReason: TunnelProviderStopReason.userInitiated.rawValue,
            lastCleanStopReason: TunnelProviderStopReason.userInitiated.rawValue,
            lastCleanStopAt: now.addingTimeInterval(-5)
        )

        XCTAssertNil(
            TunnelOnDemandCoordinator.disarmReason(
                for: TunnelOnDemandEvaluationInput(
                    userPreferenceEnabled: false,
                    systemOnDemandEnabled: false,
                    sentinel: userStopSentinel,
                    crashHistory: CrashHistoryRecord(),
                    isAppInitiatedDisconnect: false,
                    isAppReconnecting: false,
                    now: now
                )
            )
        )

        let trippedHistory = CrashHistoryRecord(
            abnormalExitTimestamps: [now.addingTimeInterval(-10)],
            circuitTrippedUntil: now.addingTimeInterval(60),
            lastSummary: "tripped"
        )
        XCTAssertEqual(
            TunnelOnDemandCoordinator.disarmReason(
                for: TunnelOnDemandEvaluationInput(
                    userPreferenceEnabled: true,
                    systemOnDemandEnabled: true,
                    sentinel: nil,
                    crashHistory: trippedHistory,
                    isAppInitiatedDisconnect: false,
                    isAppReconnecting: false,
                    now: now
                )
            ),
            .crashLoopCircuitTripped
        )

        XCTAssertEqual(
            TunnelOnDemandCoordinator.disarmReason(
                for: TunnelOnDemandEvaluationInput(
                    userPreferenceEnabled: false,
                    systemOnDemandEnabled: true,
                    sentinel: nil,
                    crashHistory: CrashHistoryRecord(),
                    isAppInitiatedDisconnect: false,
                    isAppReconnecting: false,
                    now: now
                )
            ),
            .preferenceDisabledMismatch
        )

        XCTAssertEqual(
            TunnelOnDemandCoordinator.disarmReason(
                for: TunnelOnDemandEvaluationInput(
                    userPreferenceEnabled: true,
                    systemOnDemandEnabled: true,
                    sentinel: userStopSentinel,
                    crashHistory: CrashHistoryRecord(),
                    isAppInitiatedDisconnect: false,
                    isAppReconnecting: false,
                    now: now
                )
            ),
            .externalUserInitiatedStop
        )
    }

    func testOnDemandCoordinatorPreservesAppActionsAndNonUserStops() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let userStopSentinel = ExtensionSentinel(
            pid: 42,
            startedAt: now.addingTimeInterval(-60),
            lastFootprintBytes: 20_000_000,
            cleanShutdown: true,
            stopReason: TunnelProviderStopReason.userInitiated.rawValue
        )

        XCTAssertNil(
            TunnelOnDemandCoordinator.disarmReason(
                for: TunnelOnDemandEvaluationInput(
                    userPreferenceEnabled: true,
                    systemOnDemandEnabled: true,
                    sentinel: userStopSentinel,
                    crashHistory: CrashHistoryRecord(),
                    isAppInitiatedConnect: true,
                    isAppInitiatedDisconnect: false,
                    isAppReconnecting: false,
                    now: now
                )
            )
        )
        XCTAssertNil(
            TunnelOnDemandCoordinator.disarmReason(
                for: TunnelOnDemandEvaluationInput(
                    userPreferenceEnabled: true,
                    systemOnDemandEnabled: true,
                    sentinel: userStopSentinel,
                    crashHistory: CrashHistoryRecord(),
                    isAppInitiatedDisconnect: false,
                    isAppReconnecting: true,
                    now: now
                )
            )
        )
        XCTAssertNil(
            TunnelOnDemandCoordinator.disarmReason(
                for: TunnelOnDemandEvaluationInput(
                    userPreferenceEnabled: true,
                    systemOnDemandEnabled: true,
                    sentinel: userStopSentinel,
                    crashHistory: CrashHistoryRecord(),
                    isAppInitiatedDisconnect: true,
                    isAppReconnecting: false,
                    now: now
                )
            )
        )

        let sleepSentinel = ExtensionSentinel(
            pid: 42,
            startedAt: now.addingTimeInterval(-60),
            lastFootprintBytes: 20_000_000,
            cleanShutdown: true,
            stopReason: TunnelProviderStopReason.sleep.rawValue
        )
        XCTAssertNil(
            TunnelOnDemandCoordinator.disarmReason(
                for: TunnelOnDemandEvaluationInput(
                    userPreferenceEnabled: true,
                    systemOnDemandEnabled: true,
                    sentinel: sleepSentinel,
                    crashHistory: CrashHistoryRecord(),
                    isAppInitiatedDisconnect: false,
                    isAppReconnecting: false,
                    now: now
                )
            )
        )
    }

    func testUserStopSurvivesImmediateOnDemandRestartUntilAppConsumesIt() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("tsubasax-ondemand-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let paths = TsubasaXContainerPaths(sharedRoot: dir, privateRoot: dir, privateCacheRoot: dir)
        let coordinator = TunnelStateCoordinator(paths: paths)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // T=0.0s: Control Center stops tunnel with userInitiated.
        coordinator.markExtensionCleanStop(
            stopReason: TunnelProviderStopReason.userInitiated.rawValue,
            lastFootprintBytes: 18_000_000,
            pid: 100,
            now: t0
        )

        // T=0.5s: iOS On-Demand restarts extension and overwrites running sentinel + footprint.
        let restartDecision = coordinator.evaluateAndMarkExtensionStart(pid: 101, now: t0.addingTimeInterval(0.5))
        XCTAssertFalse(restartDecision.detectedPreviousCrash)
        coordinator.updateRunningFootprint(21_000_000, pid: 101)

        // T=2.0s: User opens app; sentinel still carries userInitiated stop reason despite running state.
        let sentinelAfterRestart = coordinator.readExtensionSentinel()
        XCTAssertEqual(sentinelAfterRestart?.cleanShutdown, false)
        XCTAssertEqual(
            sentinelAfterRestart?.effectiveCleanStopReason,
            TunnelProviderStopReason.userInitiated.rawValue
        )
        XCTAssertEqual(
            TunnelOnDemandCoordinator.disarmReason(
                for: TunnelOnDemandEvaluationInput(
                    userPreferenceEnabled: true,
                    systemOnDemandEnabled: true,
                    sentinel: sentinelAfterRestart,
                    crashHistory: coordinator.readCrashHistory(),
                    isAppInitiatedDisconnect: false,
                    isAppReconnecting: false,
                    now: t0.addingTimeInterval(2.0)
                )
            ),
            .externalUserInitiatedStop
        )

        // App disarms On-Demand and consumes clean-stop marker without wiping unclean sentinel state.
        coordinator.consumeCleanStopMarker()
        let sentinelAfterConsume = coordinator.readExtensionSentinel()
        XCTAssertNotNil(sentinelAfterConsume)
        XCTAssertEqual(sentinelAfterConsume?.cleanShutdown, false)
        XCTAssertNil(sentinelAfterConsume?.effectiveCleanStopReason)

        // Subsequent app reconnect or foreground check no longer falsely disarms.
        XCTAssertNil(
            TunnelOnDemandCoordinator.disarmReason(
                for: TunnelOnDemandEvaluationInput(
                    userPreferenceEnabled: true,
                    systemOnDemandEnabled: true,
                    sentinel: sentinelAfterConsume,
                    crashHistory: coordinator.readCrashHistory(),
                    isAppInitiatedDisconnect: false,
                    isAppReconnecting: false,
                    now: t0.addingTimeInterval(10.0)
                )
            )
        )

        // Unclean sentinel from pid 101 still detects a subsequent Jetsam OOM kill.
        let crashDecision = coordinator.evaluateAndMarkExtensionStart(pid: 102, now: t0.addingTimeInterval(15.0))
        XCTAssertTrue(crashDecision.detectedPreviousCrash)
    }

    func testOnDemandTrilingualCopyNonEmpty() {
        for key in [AppStringKey.settingsOnDemandTitle, .settingsOnDemandFooter] {
            for lang in [AppLanguage.zhCN, .en, .ja] {
                let value = AppStrings.text(key, language: lang)
                XCTAssertFalse(value.isEmpty)
                XCTAssertNotEqual(value, key.rawValue)
            }
        }
    }
}
