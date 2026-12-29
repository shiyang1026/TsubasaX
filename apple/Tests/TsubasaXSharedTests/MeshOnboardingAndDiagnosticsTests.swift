import Foundation
import TsubasaXShared
import XCTest

final class MeshOnboardingAndDiagnosticsTests: XCTestCase {
    func testMeshInstanceViewDecodesDiagnosticFieldsAndLegacyFallbacks() throws {
        let fullJSON = """
        {
          "id": "primary",
          "self": "self-1",
          "self_name": "mac",
          "in": false,
          "has_public_anchor": true,
          "can_manage": true,
          "pending_peer_count": 2,
          "nodes": [
            {"id": "self-1", "name": "mac", "can": "open", "inside": "10.0.0.1"}
          ]
        }
        """
        let full = try JSONDecoder().decode(MeshInstanceView.self, from: Data(fullJSON.utf8))
        XCTAssertFalse(full.inNetwork)
        XCTAssertFalse(full.isInNetwork)
        XCTAssertTrue(full.hasPublicAnchor)
        XCTAssertTrue(full.canManage)
        XCTAssertEqual(full.pendingPeerCount, 2)

        let legacyJSON = """
        {
          "id": "primary",
          "self": "self-1",
          "self_name": "mac",
          "nodes": [
            {"id": "self-1", "name": "mac", "can": "own,relay", "inside": "10.0.0.1"},
            {"id": "vps-1", "name": "tokyo", "can": "exit,relay", "at": ["203.0.113.10:4433"], "inside": "10.0.0.2"}
          ]
        }
        """
        let legacy = try JSONDecoder().decode(MeshInstanceView.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(legacy.inNetwork)
        XCTAssertTrue(legacy.hasPublicAnchor)
        XCTAssertTrue(legacy.canManage)
        XCTAssertEqual(legacy.pendingPeerCount, 0)

        let revokedAnchorJSON = """
        {
          "id": "primary",
          "self": "self-1",
          "nodes": [
            {"id": "self-1", "name": "mac", "can": "open", "inside": "10.0.0.1"},
            {"id": "vps-old", "name": "old", "can": "exit,revoked", "at": ["203.0.113.10:4433"], "inside": "10.0.0.2"}
          ]
        }
        """
        let revokedAnchor = try JSONDecoder().decode(MeshInstanceView.self, from: Data(revokedAnchorJSON.utf8))
        XCTAssertFalse(revokedAnchor.hasPublicAnchor)
        XCTAssertFalse(revokedAnchor.canManage)

        let notInNetworkJSON = """
        {
          "id": "primary",
          "self": "self-1",
          "in": false,
          "nodes": [
            {"id": "self-1", "name": "mac", "can": "admit,relay", "inside": "10.0.0.1"}
          ]
        }
        """
        let notInNetwork = try JSONDecoder().decode(MeshInstanceView.self, from: Data(notInNetworkJSON.utf8))
        XCTAssertFalse(notInNetwork.inNetwork)
        XCTAssertFalse(notInNetwork.canManage)

        let revokedSelfJSON = """
        {
          "id": "primary",
          "self": "self-1",
          "in": true,
          "nodes": [
            {"id": "self-1", "name": "mac", "can": "admit,revoked", "inside": "10.0.0.1"}
          ]
        }
        """
        let revokedSelf = try JSONDecoder().decode(MeshInstanceView.self, from: Data(revokedSelfJSON.utf8))
        XCTAssertFalse(revokedSelf.canManage)
    }

    func testMeshFourStatePresencePendingNameAndDiagnostics() {
        let selfOnline = MeshNodeView(
            id: "self-id",
            name: "macbook",
            can: "admit,relay",
            inside: "10.0.0.1",
            links: [
                MeshLinkView(to: "nas-id", name: "nas", rttMS: 14.2, via: false),
                MeshLinkView(to: "vps-id", name: "tokyo", rttMS: 48.6, via: true, by: "hk"),
            ]
        )
        let nas = MeshNodeView(id: "nas-id", name: "nas", can: "open", inside: "10.0.0.2")
        let tokyo = MeshNodeView(id: "vps-id", name: "tokyo", can: "exit", inside: "10.0.0.3")
        let pendingPeer = MeshNodeView(id: "1412f9539af0b822", name: "1412f9539af0b822", can: "open", inside: "")
        let offlinePeer = MeshNodeView(id: "ipad-id", name: "ipad", can: "open", inside: "10.0.0.5")

        let instance = MeshInstanceView(
            id: "primary",
            selfID: "self-id",
            selfName: "macbook",
            isInNetwork: true,
            nodes: [selfOnline, nas, tokyo, pendingPeer, offlinePeer],
            hasPublicAnchor: false,
            canManage: true,
            pendingPeerCount: 1
        )

        XCTAssertEqual(instance.presenceState(for: selfOnline), .selfDevice)
        XCTAssertEqual(instance.presenceState(for: pendingPeer), .awaitingHandshake)
        XCTAssertEqual(instance.presenceState(for: offlinePeer), .offline)
        XCTAssertEqual(instance.pathSummary(for: selfOnline), "本机")
        XCTAssertEqual(instance.pathSummary(for: pendingPeer), "等待首次握手")
        XCTAssertEqual(instance.pathSummary(for: nas), "直连 · 14 ms")
        XCTAssertEqual(instance.pathSummary(for: tokyo), "经 hk 中转 · 49 ms")
        XCTAssertEqual(instance.pathSummary(for: offlinePeer), "离线")

        XCTAssertFalse(pendingPeer.hasSyncedName)
        XCTAssertEqual(pendingPeer.displayTitle(language: .zhCN), "等待同步设备名 (1412f953)")
        XCTAssertEqual(nas.displayTitle(language: .zhCN), "nas.internal")
        XCTAssertEqual(selfOnline.httpServiceURL(port: 8080), "http://macbook.internal:8080")

        XCTAssertEqual(instance.connectivityDiagnostic(enableDHT: false), .needsDHT)
        XCTAssertEqual(instance.connectivityDiagnostic(enableDHT: true), .suggestPublicAnchor)

        let anchored = MeshInstanceView(
            id: "primary",
            selfID: "self-id",
            selfName: "macbook",
            isInNetwork: true,
            nodes: [selfOnline, offlinePeer],
            hasPublicAnchor: true,
            canManage: true,
            pendingPeerCount: 0
        )
        XCTAssertEqual(anchored.connectivityDiagnostic(enableDHT: false), .healthy)
        XCTAssertEqual(anchored.connectivityDiagnostic(enableDHT: true), .healthy)
    }

    func testDefaultDeviceNameAvoidsLocalhostFallbackAndTrilingualStrings() {
        XCTAssertEqual(
            MeshNodeNameValidator.defaultDeviceName(from: "localhost", fallback: "mac", stripFQDN: true),
            "mac"
        )
        XCTAssertEqual(
            MeshNodeNameValidator.defaultDeviceName(from: "localhost.localdomain", fallback: "mac", stripFQDN: true),
            "mac"
        )
        XCTAssertEqual(
            MeshNodeNameValidator.defaultDeviceName(from: "Sia的 iPhone", fallback: "iphone"),
            "sia-iphone"
        )
        for lang in [AppLanguage.zhCN, .en, .ja] {
            let guide = MeshServerGuideFormatter.setupGuide(inviteLine: "tsubasa-invite:demo", language: lang)
            XCTAssertTrue(guide.contains("tsubasax-node mesh join 'tsubasa-invite:demo' -name <node-name>"))
            XCTAssertTrue(guide.contains("tsubasax-node mesh change <node-name> -at <PUBLIC_IP:4433>"))
            XCTAssertFalse(guide.contains("--line"))
            XCTAssertFalse(guide.contains("--at"))
        }

        let keys: [AppStringKey] = [
            .meshOnboardingStep1,
            .meshOnboardingStep2,
            .meshOnboardingStep3,
            .meshCreateFirstDevice,
            .meshJoinExistingNetwork,
            .meshSaveAndAddDevice,
            .meshAddDevice,
            .meshReceiveShare,
            .meshStatusSelf,
            .meshStatusAwaitingHandshake,
            .meshStatusOffline,
            .meshPendingDeviceName,
            .meshAddressPendingHandshake,
            .meshAddressUnassigned,
            .meshDiagnosticNeedsDHT,
            .meshDiagnosticEnableDHT,
            .meshDiagnosticSuggestAnchor,
            .meshDiagnosticAddServer,
            .meshServerGuideTitle,
            .meshServerGuideHint,
            .meshServerGuideCopy,
            .meshLocalServicesTitle,
            .meshLocalServicesLoopbackHint,
            .meshExitSwitchHint,
        ]
        for key in keys {
            for lang in [AppLanguage.zhCN, .en, .ja] {
                let text = AppStrings.text(key, language: lang)
                XCTAssertFalse(text.isEmpty)
                XCTAssertNotEqual(text, key.rawValue)
            }
        }
    }
}
