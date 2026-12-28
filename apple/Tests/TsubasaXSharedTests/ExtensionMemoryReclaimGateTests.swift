import Foundation
import TsubasaXShared
import XCTest

final class ExtensionMemoryReclaimGateTests: XCTestCase {
    func testFiltersSystemFalseAlarmsAndRespectsCooldowns() {
        struct GateCase {
            let isCritical: Bool
            let origin: String
            let footprint: UInt64
            let elapsed: TimeInterval
            let expected: Bool
        }
        let crit = UInt64(TsubasaXConstants.extensionMemoryCriticalBytes)
        let mib: UInt64 = 1024 * 1024
        let cases: [GateCase] = [
            GateCase(
                isCritical: true,
                origin: "dispatch_source_critical",
                footprint: 25 * mib,
                elapsed: 60,
                expected: false
            ),
            GateCase(
                isCritical: true,
                origin: "dispatch_source_critical",
                footprint: crit - 1,
                elapsed: 10,
                expected: false
            ),
            GateCase(
                isCritical: true,
                origin: "dispatch_source_critical",
                footprint: crit,
                elapsed: 4,
                expected: false
            ),
            GateCase(isCritical: true, origin: "dispatch_source_critical", footprint: crit, elapsed: 5, expected: true),
            GateCase(isCritical: true, origin: "dispatch_source_critical", footprint: 0, elapsed: 5, expected: true),
            GateCase(
                isCritical: true,
                origin: "footprint_threshold_critical",
                footprint: 25 * mib,
                elapsed: 5,
                expected: true
            ),
            GateCase(
                isCritical: false,
                origin: "dispatch_source_warning",
                footprint: 28 * mib,
                elapsed: 60,
                expected: false
            ),
            GateCase(
                isCritical: false,
                origin: "dispatch_source_warning",
                footprint: 33 * mib,
                elapsed: 9,
                expected: false
            ),
            GateCase(
                isCritical: false,
                origin: "dispatch_source_warning",
                footprint: 33 * mib,
                elapsed: 10,
                expected: true
            ),
        ]
        for tc in cases {
            XCTAssertEqual(
                ExtensionMemoryReclaimGate.shouldReclaim(
                    isCritical: tc.isCritical,
                    origin: tc.origin,
                    footprintBytes: tc.footprint,
                    elapsedSeconds: tc.elapsed
                ),
                tc.expected,
                "origin=\(tc.origin) footprint=\(tc.footprint) elapsed=\(tc.elapsed)"
            )
        }
    }
}
