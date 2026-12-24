import Foundation
import XCTest
@testable import OroShared

final class PresentationLogicTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("oro-presentation-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    func testHomeBannerResolverCrashAndPermissionPriorities() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let trippedHistory = CrashHistoryRecord(
            abnormalExitTimestamps: [now.addingTimeInterval(-10)],
            circuitTrippedUntil: now.addingTimeInterval(85.2),
            lastSummary: "连续异常重启"
        )

        let highest = HomeBannerResolver.resolve(
            HomeBannerInput(
                crashHistory: trippedHistory,
                now: now,
                vpnPermissionDenied: true,
                lastErrorMessage: "连接失败",
                hasPendingConfigChanges: true,
                isTunnelActive: true,
                lifecycleState: .degraded,
                isTCPFallback: true,
                isIPCStale: true,
                bannerMessage: "已导入节点"
            )
        )
        XCTAssertEqual(highest, .circuitBreakerTripped(remainingSeconds: 86, summary: "连续异常重启"))

        let expiredTripHistory = CrashHistoryRecord(
            abnormalExitTimestamps: [now.addingTimeInterval(-10)],
            circuitTrippedUntil: now.addingTimeInterval(-1),
            lastSummary: "上次异常中断"
        )
        XCTAssertNil(HomeBannerResolver.remainingCircuitCooldownSeconds(crashHistory: expiredTripHistory, now: now))
        XCTAssertEqual(
            HomeBannerResolver.resolve(
                HomeBannerInput(crashHistory: expiredTripHistory, now: now, vpnPermissionDenied: true)
            ),
            .crashDetected(summary: "上次异常中断")
        )
        XCTAssertEqual(
            HomeBannerResolver.resolve(
                HomeBannerInput(vpnPermissionDenied: true, lastErrorMessage: "错误")
            ),
            .vpnPermissionDenied
        )
    }

    func testHomeBannerResolverRuntimeAndNoticePriorities() {
        XCTAssertEqual(
            HomeBannerResolver.resolve(
                HomeBannerInput(lastErrorMessage: "配置校验失败", hasPendingConfigChanges: true, isTunnelActive: true)
            ),
            .lastError(message: "配置校验失败")
        )
        XCTAssertEqual(
            HomeBannerResolver.resolve(
                HomeBannerInput(hasPendingConfigChanges: true, isTunnelActive: true, isIPCStale: true)
            ),
            .pendingConfigChanges
        )
        XCTAssertNil(
            HomeBannerResolver.resolve(
                HomeBannerInput(hasPendingConfigChanges: true, isTunnelActive: false, isIPCStale: true)
            )
        )
        XCTAssertEqual(
            HomeBannerResolver.resolve(
                HomeBannerInput(isTunnelActive: true, lifecycleState: .recovering, isIPCStale: true)
            ),
            .ipcStale
        )
        XCTAssertEqual(
            HomeBannerResolver.resolve(
                HomeBannerInput(isTunnelActive: false, lifecycleState: .recovering)
            ),
            .recovering
        )
        XCTAssertEqual(
            HomeBannerResolver.resolve(
                HomeBannerInput(isTunnelActive: true, lifecycleState: .connected, isTCPFallback: true)
            ),
            .degraded(isTCPFallback: true)
        )
        XCTAssertEqual(
            HomeBannerResolver.resolve(
                HomeBannerInput(bannerMessage: "已回滚规则集")
            ),
            .notice(message: "已回滚规则集")
        )
        XCTAssertNil(HomeBannerResolver.resolve(HomeBannerInput()))
    }

    func testNodeQueryPlannerFiltersAndSortsDeterministically() {
        let subA = UUID()
        let subB = UUID()
        let nodes = [
            TsubasaNode(name: "Tokyo-02", server: "203.0.113.2:443", subscriptionID: subA, enabled: true),
            TsubasaNode(name: "HongKong-01", server: "203.0.113.1:443", subscriptionID: subA, enabled: true),
            TsubasaNode(name: "US-Disabled", server: "203.0.113.3:443", subscriptionID: subB, enabled: false),
            TsubasaNode(name: "Singapore-Timeout", server: "203.0.113.4:443", subscriptionID: subB, enabled: true),
        ]
        let delays = [
            "Tokyo-02": 48,
            "Singapore-Timeout": 0,
        ]
        let subNames = [subA: "亚洲专线", subB: "美洲集群"]

        let byLatency = NodeQueryPlanner.filterAndSort(
            nodes: nodes,
            searchText: "",
            filter: .enabledOnly,
            sort: .latencyAscending,
            delays: delays,
            subscriptionNames: subNames
        )
        XCTAssertEqual(byLatency.map(\.name), ["Tokyo-02", "HongKong-01", "Singapore-Timeout"])

        let bySubSearch = NodeQueryPlanner.filterAndSort(
            nodes: nodes,
            searchText: "美洲",
            filter: .all,
            sort: .nameAscending,
            delays: delays,
            subscriptionNames: subNames
        )
        XCTAssertEqual(bySubSearch.map(\.name), ["Singapore-Timeout", "US-Disabled"])
    }

    func testOutboundDisplayNameAndDecimalFormatter() {
        XCTAssertEqual(OutboundDisplayName.displayName(for: OroConstants.outboundDirect), "直连")
        XCTAssertEqual(OutboundDisplayName.displayName(for: OroConstants.outboundBlock), "拦截")
        XCTAssertEqual(OutboundDisplayName.displayName(for: "日本 01"), "日本 01")
        XCTAssertEqual(OutboundDisplayName.ruleActionTitle(reject: true, outbound: "默认出口"), "拦截")
        XCTAssertEqual(OutboundDisplayName.ruleActionTitle(reject: false, outbound: "direct"), "直连")
        XCTAssertEqual(OutboundDisplayName.groupTypeTitle(for: "urltest"), "自动测速")
        XCTAssertEqual(OutboundDisplayName.rulesetOriginTitle(for: "remote"), "在线更新")

        XCTAssertEqual(ByteRateFormatter.formatDecimalBytes(0), "0 B")
        XCTAssertEqual(ByteRateFormatter.formatDecimalBytes(999), "999 B")
        XCTAssertEqual(ByteRateFormatter.formatDecimalBytes(1000), "1.0 KB")
        XCTAssertEqual(ByteRateFormatter.formatDecimalBytes(1_500_000), "1.5 MB")
        XCTAssertEqual(ByteRateFormatter.formatDecimalBytes(186_000_000), "186 MB")
        XCTAssertEqual(ByteRateFormatter.formatDecimalRate(2_500_000), "2.5 MB/s")
        XCTAssertEqual(ByteRateFormatter.formatDecimalRate(65000), "65 KB/s")
    }

    func testRulesetStoreRemoveBackupsKeepsActiveFiles() throws {
        let dir = try makeTempDir()
        let store = RulesetStore(directory: dir, maxBudgetBytes: 256)
        _ = try store.stageAndReplace(
            tag: "geosite-cn",
            url: "https://example.com/a.srs",
            data: Data("v1".utf8),
            etag: "e1"
        ) { _ in }
        _ = try store.stageAndReplace(
            tag: "geosite-cn",
            url: "https://example.com/a.srs",
            data: Data("v2".utf8),
            etag: "e2"
        ) { _ in }

        XCTAssertTrue(store.hasBackup(for: "geosite-cn"))
        store.removeBackups()
        XCTAssertFalse(store.hasBackup(for: "geosite-cn"))
        XCTAssertEqual(try Data(contentsOf: store.fileURL(for: "geosite-cn")), Data("v2".utf8))
    }
}
