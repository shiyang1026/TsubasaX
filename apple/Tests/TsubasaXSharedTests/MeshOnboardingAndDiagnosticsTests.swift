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

        let upstreamOutRevokedJSON = """
        {
          "id": "primary",
          "self": "self-1",
          "in": true,
          "nodes": [
            {
              "id": "self-1",
              "name": "mac",
              "can": "open,leave,manage,admit",
              "inside": "10.204.174.90",
              "links": [{"to": "peer-1", "name": "iphone", "rtt_ms": 9.0, "via": false}]
            },
            {
              "id": "peer-1",
              "name": "iphone",
              "can": "open,leave,manage,admit",
              "inside": "10.58.249.174"
            },
            {
              "id": "revoked-1",
              "name": "localhost",
              "can": "out",
              "at": ["198.51.100.2:4433"],
              "inside": ""
            },
            {
              "id": "revoked-2",
              "name": "old-device",
              "can": "open",
              "revoked": true,
              "inside": ""
            }
          ]
        }
        """
        let decodedWithOut = try JSONDecoder().decode(MeshInstanceView.self, from: Data(upstreamOutRevokedJSON.utf8))
        XCTAssertEqual(decodedWithOut.activeNodes.map(\.id), ["self-1", "peer-1"])
        XCTAssertTrue(decodedWithOut.nodes[2].isRevoked)
        XCTAssertTrue(decodedWithOut.nodes[3].isRevoked)
        XCTAssertFalse(decodedWithOut.hasPublicAnchor)
        XCTAssertEqual(decodedWithOut.presenceState(for: decodedWithOut.nodes[2]), .offline)
        XCTAssertEqual(decodedWithOut.connectivityDiagnostic(enableDHT: true), .healthy)

        let revokedSelfOut = MeshInstanceView(
            id: "primary",
            selfID: "self-1",
            selfName: "mac",
            isInNetwork: true,
            nodes: [
                MeshNodeView(id: "self-1", name: "mac", can: "out", inside: ""),
                MeshNodeView(id: "peer-1", name: "iphone", can: "open,admit", inside: "10.0.0.2"),
            ]
        )
        XCTAssertFalse(revokedSelfOut.canManage)
        XCTAssertEqual(revokedSelfOut.connectivityDiagnostic(enableDHT: false), .healthy)
        XCTAssertEqual(revokedSelfOut.connectivityDiagnostic(enableDHT: true), .healthy)

        let reusedNameMesh = MeshInstanceView(
            id: "primary",
            selfID: "self-1",
            selfName: "mac",
            isInNetwork: true,
            nodes: [
                MeshNodeView(id: "self-1", name: "mac", can: "open,relay", inside: "10.0.0.1"),
                MeshNodeView(id: "old-tokyo", name: "tokyo", can: "out", inside: ""),
                MeshNodeView(id: "new-tokyo", name: "tokyo", can: "exit,relay", inside: "10.0.0.2"),
                MeshNodeView(id: "hk-relay", name: "hk", can: "relay", inside: "10.0.0.3"),
            ]
        )
        XCTAssertEqual(reusedNameMesh.relayCandidates(for: reusedNameMesh.nodes[1]).map(\.id), ["hk-relay"])
        XCTAssertEqual(reusedNameMesh.relayCandidates(for: reusedNameMesh.nodes[2]).map(\.id), ["hk-relay"])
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

final class MeshServicePresentationTests: XCTestCase {
    func testMeshServicePresentationFormatsPortsWithoutCommasAndClassifiesServices() {
        XCTAssertEqual(MeshServicePresentation.formatPort(48912), ":48912")
        XCTAssertEqual(MeshServicePresentation.formatPort(3010), ":3010")
        XCTAssertEqual(MeshServicePresentation.formatPort(22), ":22")
        XCTAssertFalse(MeshServicePresentation.formatPort(48912).contains(","))
        XCTAssertEqual(
            MeshServicePresentation.formatEndpoint(host: "macbook.internal", port: 48912),
            "macbook.internal:48912"
        )

        let webThing = MeshNodeThing(
            port: 48912,
            program: "python3",
            speaks: "http",
            title: "TsubasaX Mesh 互通测试"
        )
        let sshThing = MeshNodeThing(port: 22, program: "sshd", speaks: "ssh")
        let customSSHThing = MeshNodeThing(port: 2222, program: "sshd", speaks: "ssh")
        let smbThing = MeshNodeThing(port: 445, program: "smbd", speaks: "smb")
        let controlCenter = MeshNodeThing(port: 5000, program: "ControlCenter", speaks: "http")
        let rapportd = MeshNodeThing(port: 49152, program: "rapportd")
        let airplayd = MeshNodeThing(port: 7000, program: "airplayd", speaks: "http")
        let sharingd = MeshNodeThing(port: 8770, program: "sharingd")
        let mdns = MeshNodeThing(port: 5353, program: "/usr/sbin/mDNSResponder")
        let genericThing = MeshNodeThing(port: 5432, program: "postgres", speaks: "tcp")

        let webPres = webThing.presentation(host: "macbook.internal")
        XCTAssertEqual(webPres.category, .web)
        XCTAssertFalse(webPres.isSystemDaemon)
        XCTAssertEqual(webPres.portLabel, ":48912")
        XCTAssertEqual(webPres.endpointAddress, "macbook.internal:48912")
        XCTAssertEqual(webPres.openableURL?.absoluteString, "http://macbook.internal:48912")
        XCTAssertNil(webPres.sshCommand)
        XCTAssertEqual(webPres.displayTitle, "TsubasaX Mesh 互通测试")
        XCTAssertEqual(webPres.subtitle, "HTTP · python3")
        XCTAssertEqual(webPres.symbolName, "globe")

        let sshPres = sshThing.presentation(host: "macbook.internal")
        XCTAssertEqual(sshPres.category, .ssh)
        XCTAssertEqual(sshPres.sshCommand, "ssh macbook.internal")
        XCTAssertNil(sshPres.openableURL)
        XCTAssertEqual(sshPres.symbolName, "terminal")

        let customSSHPres = customSSHThing.presentation(host: "macbook.internal")
        XCTAssertEqual(customSSHPres.category, .ssh)
        XCTAssertEqual(customSSHPres.sshCommand, "ssh -p 2222 macbook.internal")

        let smbPres = smbThing.presentation(host: "macbook.internal")
        XCTAssertEqual(smbPres.category, .fileShare)
        XCTAssertEqual(smbPres.symbolName, "folder")

        let genericPres = genericThing.presentation(host: "macbook.internal")
        XCTAssertEqual(genericPres.category, .generic)
        XCTAssertEqual(genericPres.portLabel, ":5432")
        XCTAssertNil(genericPres.openableURL)
        XCTAssertEqual(genericPres.symbolName, "network")

        for daemon in [controlCenter, rapportd, airplayd, sharingd, mdns] {
            XCTAssertTrue(MeshServicePresentation.isSystemBackgroundDaemon(daemon))
            XCTAssertEqual(MeshServicePresentation.classify(daemon), .systemDaemon)
        }

        let partitioned = MeshServicePresentation.partition(
            [controlCenter, genericThing, rapportd, sshThing, webThing, airplayd, smbThing, sharingd, mdns],
            host: "macbook.internal"
        )
        XCTAssertEqual(partitioned.primary.map(\.thing.port), [48912, 22, 445, 5432])
        XCTAssertEqual(partitioned.systemDaemons.map(\.thing.port), [5000, 5353, 7000, 8770, 49152])
    }

    func testMeshNodeDeviceSymbolInference() {
        XCTAssertEqual(MeshNodeView(id: "1", name: "sia-macbook-pro").deviceSymbolName, "laptopcomputer")
        XCTAssertEqual(MeshNodeView(id: "2", name: "sia-iphone").deviceSymbolName, "iphone")
        XCTAssertEqual(MeshNodeView(id: "3", name: "ipad-pro").deviceSymbolName, "ipad")
        XCTAssertEqual(MeshNodeView(id: "4", name: "mac-mini").deviceSymbolName, "desktopcomputer")
        XCTAssertEqual(
            MeshNodeView(id: "5", name: "tokyo-vps", can: "exit,relay", at: ["203.0.113.1:4433"]).deviceSymbolName,
            "server.rack"
        )
        XCTAssertEqual(MeshNodeView(id: "6", name: "unknown-box").deviceSymbolName, "network")
    }
}
