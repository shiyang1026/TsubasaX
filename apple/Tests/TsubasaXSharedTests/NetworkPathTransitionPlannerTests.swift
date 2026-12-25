import Foundation
import XCTest
@testable import TsubasaXShared

final class NetworkPathTransitionPlannerTests: XCTestCase {
    func testResolveAcceptsSatisfiedAndRequiresConnectionAndSkipsVirtualInterfaces() {
        let cellularWake = NetworkPathSnapshot(
            availability: .requiresConnection,
            interfaces: [
                NetworkInterfaceCandidate(name: "utun6", index: 44, isPhysical: true),
                NetworkInterfaceCandidate(name: "lo0", index: 1, isPhysical: true),
                NetworkInterfaceCandidate(name: "pdp_ip0", index: 6, isPhysical: true),
                NetworkInterfaceCandidate(name: "en0", index: 21, isPhysical: true),
            ],
            isExpensive: true,
            isConstrained: false
        )
        let resolved = NetworkPathTransitionPlanner.resolve(cellularWake) { _ in -1 }
        XCTAssertTrue(resolved.isAvailable)
        XCTAssertEqual(resolved.interfaceName, "pdp_ip0")
        XCTAssertEqual(resolved.interfaceIndex, 6)
        XCTAssertTrue(resolved.isExpensive)

        let unsatisfied = NetworkPathSnapshot(
            availability: .unsatisfied,
            interfaces: [
                NetworkInterfaceCandidate(name: "pdp_ip0", index: 6, isPhysical: true),
            ],
            isExpensive: true,
            isConstrained: false
        )
        XCTAssertEqual(NetworkPathTransitionPlanner.resolve(unsatisfied) { _ in 6 }, .none)

        // Falls back to indexLookup when NWInterface.index is zero and rejects unresolved indexes.
        let zeroIndex = NetworkPathSnapshot(
            availability: .satisfied,
            interfaces: [
                NetworkInterfaceCandidate(name: "en0", index: 0, isPhysical: true),
            ],
            isExpensive: false,
            isConstrained: false
        )
        XCTAssertEqual(NetworkPathTransitionPlanner.resolve(zeroIndex) { _ in 21 }.interfaceIndex, 21)
        XCTAssertEqual(NetworkPathTransitionPlanner.resolve(zeroIndex) { _ in -1 }, .none)
    }

    func testPlannerRecoversImmediatelyFromOfflineAndDebouncesPhysicalHandoffs() {
        var planner = NetworkPathTransitionPlanner(debounceMilliseconds: 400)
        let wifi = ResolvedDefaultInterface(
            interfaceName: "en0",
            interfaceIndex: 21,
            isExpensive: false,
            isConstrained: false
        )
        let wifiConstrained = ResolvedDefaultInterface(
            interfaceName: "en0",
            interfaceIndex: 21,
            isExpensive: false,
            isConstrained: true
        )
        let cellular = ResolvedDefaultInterface(
            interfaceName: "pdp_ip0",
            interfaceIndex: 6,
            isExpensive: true,
            isConstrained: false
        )

        // Initial offline snapshot dispatches immediately, and subsequent recovery to cellular is also 0 ms.
        XCTAssertEqual(planner.planDispatch(for: .none), .immediate)
        XCTAssertTrue(planner.commit(.none))
        XCTAssertEqual(planner.planDispatch(for: .none), .ignore)
        XCTAssertEqual(planner.planDispatch(for: cellular), .immediate)
        XCTAssertTrue(planner.commit(cellular))

        // Physical switch cellular -> wifi and transient drop cellular -> none are debounced.
        XCTAssertEqual(planner.planDispatch(for: wifi), .debounced(milliseconds: 400))
        XCTAssertEqual(planner.planDispatch(for: .none), .debounced(milliseconds: 400))

        // Commit wifi, then verify same-interface attribute change dispatches immediately without churn.
        XCTAssertTrue(planner.commit(wifi))
        XCTAssertEqual(planner.planDispatch(for: wifiConstrained), .immediate)
        XCTAssertTrue(planner.commit(wifiConstrained))
        XCTAssertFalse(planner.commit(wifiConstrained))

        planner.reset()
        XCTAssertEqual(planner.planDispatch(for: wifi), .immediate)

        // Zero debounce dispatches physical handoffs immediately.
        var zeroDebounce = NetworkPathTransitionPlanner(debounceMilliseconds: 0)
        XCTAssertTrue(zeroDebounce.commit(wifi))
        XCTAssertEqual(zeroDebounce.planDispatch(for: cellular), .immediate)
    }

    func testExcludedRouteSanitizersStripLoopbackSupernetsMappedV6AndRejectMalformedCIDRs() throws {
        // Strict CIDR slash validation rejects empty segments and repeated slashes.
        XCTAssertNil(IPv4CIDR.parse("1.2.3.4/"))
        XCTAssertNil(IPv4CIDR.parse("/1.2.3.4"))
        XCTAssertNil(IPv4CIDR.parse("1.2.3.4//24"))
        XCTAssertFalse(IPv4CIDR.isValidCIDR("1.2.3.4/"))
        XCTAssertFalse(IPv4CIDR.isValidCIDR("1.2.3.4//24"))
        XCTAssertFalse(IPv4CIDR.isValidCIDR("::1/"))
        XCTAssertNil(IPv6RouteSpec(address: "::1", prefixLength: 129))
        XCTAssertNil(IPv6RouteSpec(address: "not-an-ip", prefixLength: 64))

        let tun = try XCTUnwrap(IPv4CIDR.parse("172.19.0.1/30"))
        let privateRoutes = IPv4RoutePlanner.excludedPrivateRoutes(excludingTunSubnets: [tun])
        XCTAssertFalse(privateRoutes.contains(where: \.isLoopback))

        let loopbackV4 = try XCTUnwrap(IPv4CIDR.parse("127.0.0.0/8"))
        let loopbackHostV4 = try XCTUnwrap(IPv4CIDR.parse("127.0.0.1/32"))
        let supernetV4 = try XCTUnwrap(IPv4CIDR.parse("126.0.0.0/7"))
        let expectedCarvedV4 = try XCTUnwrap(IPv4CIDR.parse("126.0.0.0/8"))
        let serverV4 = try XCTUnwrap(IPv4CIDR.parse("203.0.113.10/32"))
        let lanV4 = try XCTUnwrap(IPv4CIDR.parse("192.168.1.5/16"))
        let lanV4Dup = try XCTUnwrap(IPv4CIDR.parse("192.168.0.0/16"))
        let sanitizedV4 = IPv4RoutePlanner.sanitizeExcludedRoutes([
            loopbackV4,
            loopbackHostV4,
            supernetV4,
            serverV4,
            lanV4,
            lanV4Dup,
            serverV4,
        ])
        XCTAssertEqual(sanitizedV4, [expectedCarvedV4, serverV4, lanV4Dup])
        XCTAssertFalse(sanitizedV4.contains(where: \.isLoopback))

        let loopbackV6Short = try XCTUnwrap(IPv6RouteSpec(address: "::1", prefixLength: 128))
        let loopbackV6Expanded = try XCTUnwrap(IPv6RouteSpec(address: "0:0:0:0:0:0:0:1", prefixLength: 128))
        let loopbackV6Slash127 = try XCTUnwrap(IPv6RouteSpec(address: "::1", prefixLength: 127))
        let mappedLoopbackHost = try XCTUnwrap(IPv6RouteSpec(address: "::ffff:127.0.0.1", prefixLength: 128))
        let mappedLoopbackNet = try XCTUnwrap(IPv6RouteSpec(address: "::ffff:127.0.0.0", prefixLength: 104))
        let defaultV6 = try XCTUnwrap(IPv6RouteSpec(address: "::", prefixLength: 0))
        let linkLocalMasked = try XCTUnwrap(IPv6RouteSpec(address: "fe80::abcd", prefixLength: 10))
        let linkLocalCanonical = try XCTUnwrap(IPv6RouteSpec(address: "fe80::", prefixLength: 10))
        let serverV6 = try XCTUnwrap(IPv6RouteSpec(address: "2001:db8::1", prefixLength: 128))

        XCTAssertTrue(loopbackV6Short.isLoopback)
        XCTAssertTrue(loopbackV6Expanded.isLoopback)
        XCTAssertTrue(loopbackV6Slash127.isLoopback)
        XCTAssertTrue(mappedLoopbackHost.isLoopback)
        XCTAssertTrue(mappedLoopbackNet.isLoopback)
        XCTAssertFalse(defaultV6.isLoopback)
        XCTAssertEqual(linkLocalMasked, linkLocalCanonical)
        XCTAssertFalse(IPv6RoutePlanner.defaultDisabledIPv6ExcludedRoutes.contains(where: \.isLoopback))

        let sanitizedV6 = IPv6RoutePlanner.sanitizeExcludedRoutes([
            loopbackV6Short,
            loopbackV6Expanded,
            loopbackV6Slash127,
            mappedLoopbackHost,
            mappedLoopbackNet,
            linkLocalMasked,
            linkLocalCanonical,
            serverV6,
            serverV6,
        ])
        XCTAssertEqual(sanitizedV6, [linkLocalCanonical, serverV6])
    }
}
