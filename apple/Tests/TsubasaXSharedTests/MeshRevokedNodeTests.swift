import Foundation
import TsubasaXShared
import XCTest

final class MeshRevokedNodeTests: XCTestCase {
    func testUpstreamOutAndExplicitRevokedPeersAreFilteredAndDiagnosed() throws {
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
    }

    func testRevokedSelfSuppressesDiagnosticsAndReusedNameExcludesSelfFromRelayCandidates() {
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
}
