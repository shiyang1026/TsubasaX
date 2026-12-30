import Foundation
import TsubasaXShared
import XCTest

final class ExtensionMemoryAndCrashDiagnosticsTests: XCTestCase {
    private func makeTempPaths() throws -> (URL, TsubasaXContainerPaths) {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("tsubasax-mem-crash-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let paths = TsubasaXContainerPaths(sharedRoot: dir, privateRoot: dir, privateCacheRoot: dir)
        return (dir, paths)
    }

    func testExtensionSentinelLegacyJSONDecodingAndRoundTrip() throws {
        let decoder = AtomicFileStore.makeDefaultDecoder()
        let legacyJSON = Data(
            #"{"pid":42,"startedAt":"2026-01-01T00:00:00Z","lastFootprintBytes":16777216,"cleanShutdown":false}"#.utf8
        )
        let legacy = try decoder.decode(ExtensionSentinel.self, from: legacyJSON)
        XCTAssertEqual(legacy.pid, 42)
        XCTAssertEqual(legacy.lastFootprintBytes, 16_777_216)
        XCTAssertFalse(legacy.cleanShutdown)
        XCTAssertNil(legacy.minAvailableMemoryBytes)
        XCTAssertNil(legacy.heldAtMinAvailableBytes)

        let modern = ExtensionSentinel(
            pid: 99,
            startedAt: Date(timeIntervalSince1970: 1_767_225_600),
            lastFootprintBytes: 24 * 1024 * 1024,
            cleanShutdown: false,
            minAvailableMemoryBytes: 12 * 1024 * 1024,
            heldAtMinAvailableBytes: 23 * 1024 * 1024
        )
        let encoded = try AtomicFileStore.makeDefaultEncoder().encode(modern)
        let decoded = try decoder.decode(ExtensionSentinel.self, from: encoded)
        XCTAssertEqual(decoded, modern)
    }

    func testUpdateRunningMemorySampleEnforcesOneMiBStepAndPreservesWatermark() throws {
        let (dir, paths) = try makeTempPaths()
        defer { try? FileManager.default.removeItem(at: dir) }

        let coordinator = TunnelStateCoordinator(paths: paths)
        let mib: UInt64 = 1024 * 1024
        let t0 = Date(timeIntervalSince1970: 1_767_225_600)
        _ = coordinator.evaluateAndMarkExtensionStart(pid: 100, now: t0)

        // First sample with available memory > 0 persists immediately.
        coordinator.updateRunningMemorySample(
            footprintBytes: 20 * mib,
            availableMemoryBytes: 18 * mib,
            pid: 100
        )
        let initial = try XCTUnwrap(coordinator.readExtensionSentinel())
        XCTAssertEqual(initial.lastFootprintBytes, 20 * mib)
        XCTAssertEqual(initial.minAvailableMemoryBytes, 18 * mib)
        XCTAssertEqual(initial.heldAtMinAvailableBytes, 20 * mib)

        let rawAfterInitial = try Data(contentsOf: paths.sharedSentinelURL)

        // Sub-1 MiB drop and sub-1 MiB footprint jitter must not rewrite the sentinel file.
        coordinator.updateRunningMemorySample(
            footprintBytes: 20 * mib + 256 * 1024,
            availableMemoryBytes: 18 * mib - 512 * 1024,
            pid: 100
        )
        let rawAfterJitter = try Data(contentsOf: paths.sharedSentinelURL)
        XCTAssertEqual(rawAfterJitter, rawAfterInitial)

        // Drop >= 1 MiB updates both minAvailableMemoryBytes and heldAtMinAvailableBytes.
        coordinator.updateRunningMemorySample(
            footprintBytes: 26 * mib,
            availableMemoryBytes: 16 * mib,
            pid: 100
        )
        let lowered = try XCTUnwrap(coordinator.readExtensionSentinel())
        XCTAssertEqual(lowered.lastFootprintBytes, 26 * mib)
        XCTAssertEqual(lowered.minAvailableMemoryBytes, 16 * mib)
        XCTAssertEqual(lowered.heldAtMinAvailableBytes, 26 * mib)

        // Footprint change >= 1 MiB with higher available memory keeps the lower watermark intact.
        coordinator.updateRunningMemorySample(
            footprintBytes: 22 * mib,
            availableMemoryBytes: 21 * mib,
            pid: 100
        )
        let recovered = try XCTUnwrap(coordinator.readExtensionSentinel())
        XCTAssertEqual(recovered.lastFootprintBytes, 22 * mib)
        XCTAssertEqual(recovered.minAvailableMemoryBytes, 16 * mib)
        XCTAssertEqual(recovered.heldAtMinAvailableBytes, 26 * mib)

        // Zero available memory never overwrites a recorded positive watermark.
        coordinator.updateRunningMemorySample(
            footprintBytes: 25 * mib,
            availableMemoryBytes: 0,
            pid: 100
        )
        let zeroAvail = try XCTUnwrap(coordinator.readExtensionSentinel())
        XCTAssertEqual(zeroAvail.lastFootprintBytes, 25 * mib)
        XCTAssertEqual(zeroAvail.minAvailableMemoryBytes, 16 * mib)
        XCTAssertEqual(zeroAvail.heldAtMinAvailableBytes, 26 * mib)
    }

    func testAbnormalRestartMergesLowWatermarkAndRedactedTruncatedGoCrashSummary() throws {
        let (dir, paths) = try makeTempPaths()
        defer { try? FileManager.default.removeItem(at: dir) }

        let coordinator = TunnelStateCoordinator(paths: paths)
        let mib: UInt64 = 1024 * 1024
        let t0 = Date(timeIntervalSince1970: 1_767_225_600)

        _ = coordinator.evaluateAndMarkExtensionStart(pid: 201, now: t0)
        coordinator.updateRunningMemorySample(
            footprintBytes: 31 * mib,
            availableMemoryBytes: 9 * mib,
            pid: 201
        )
        coordinator.updateRunningMemorySample(
            footprintBytes: 34 * mib,
            availableMemoryBytes: 11 * mib,
            pid: 201
        )

        let longStack = String(repeating: "goroutine 1 [running]: github.com/example/pkg.fn()\n", count: 35)
        let rawCrash = """
        fatal error: runtime: out of memory
        uri=tsubasa://secretpass@198.51.100.1:443?via=relaysecret
        password=topsecretvalue psk=psksecret999
        \(longStack)
        """
        try Data(rawCrash.utf8).write(to: paths.sharedGoCrashLogURL, options: .atomic)

        let decision = coordinator.evaluateAndMarkExtensionStart(pid: 202, now: t0.addingTimeInterval(10))
        XCTAssertTrue(decision.detectedPreviousCrash)
        XCTAssertFalse(decision.circuitTripped)

        let summary = try XCTUnwrap(decision.summary)
        let history = coordinator.readCrashHistory()
        XCTAssertEqual(history.lastSummary, summary)

        XCTAssertTrue(summary.contains(ByteRateFormatter.formatBytes(34 * mib)))
        XCTAssertTrue(summary.contains(ByteRateFormatter.formatBytes(9 * mib)))
        XCTAssertTrue(summary.contains(ByteRateFormatter.formatBytes(31 * mib)))
        XCTAssertTrue(summary.contains("Go Crash 摘要："))
        XCTAssertTrue(summary.contains("fatal error: runtime: out of memory"))
        XCTAssertFalse(summary.contains("secretpass"))
        XCTAssertFalse(summary.contains("relaysecret"))
        XCTAssertFalse(summary.contains("topsecretvalue"))
        XCTAssertFalse(summary.contains("psksecret999"))
        XCTAssertTrue(summary.hasSuffix("..."))

        if let markerRange = summary.range(of: "Go Crash 摘要：") {
            let crashSnippet = String(summary[markerRange.upperBound...])
            XCTAssertLessThanOrEqual(crashSnippet.count, 1000)
        } else {
            XCTFail("Expected Go Crash summary marker")
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.sharedGoCrashLogURL.path))
        XCTAssertTrue(DiagnosticBundleBuilder.shouldExcludeFromDiagnostics(relativePath: "tsubasax-go-crash.log"))
        XCTAssertTrue(
            DiagnosticBundleBuilder.shouldExcludeFromDiagnostics(relativePath: "Shared/tsubasax-go-crash.log")
        )
    }

    func testCleanStopResetAndConsumeMarkerBehavior() throws {
        let (dir, paths) = try makeTempPaths()
        defer { try? FileManager.default.removeItem(at: dir) }

        let coordinator = TunnelStateCoordinator(paths: paths)
        let mib: UInt64 = 1024 * 1024
        let t0 = Date(timeIntervalSince1970: 1_767_225_600)

        coordinator.markExtensionCleanStop(
            stopReason: TunnelProviderStopReason.userInitiated.rawValue,
            lastFootprintBytes: 19 * mib,
            pid: 301,
            now: t0
        )
        _ = coordinator.evaluateAndMarkExtensionStart(pid: 302, now: t0.addingTimeInterval(1))
        coordinator.updateRunningMemorySample(
            footprintBytes: 22 * mib,
            availableMemoryBytes: 14 * mib,
            pid: 302
        )

        // Consuming clean-stop marker preserves running memory watermarks.
        coordinator.consumeCleanStopMarker()
        let afterConsume = try XCTUnwrap(coordinator.readExtensionSentinel())
        XCTAssertEqual(afterConsume.minAvailableMemoryBytes, 14 * mib)
        XCTAssertEqual(afterConsume.heldAtMinAvailableBytes, 22 * mib)

        // Clean stop removes sharedGoCrashLogURL.
        try Data("stale crash".utf8).write(to: paths.sharedGoCrashLogURL, options: .atomic)
        coordinator.markExtensionCleanStop(
            stopReason: TunnelProviderStopReason.userInitiated.rawValue,
            lastFootprintBytes: 21 * mib,
            pid: 302,
            now: t0.addingTimeInterval(5)
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.sharedGoCrashLogURL.path))

        // Resetting crash history also removes sharedGoCrashLogURL.
        try Data("stale crash 2".utf8).write(to: paths.sharedGoCrashLogURL, options: .atomic)
        coordinator.resetCrashHistory()
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.sharedGoCrashLogURL.path))
    }
}
