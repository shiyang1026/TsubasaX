package io.github.shiyang1026.tsubasax.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class MeshRevokedNodesTest {
    @Test
    fun revokedOutAndExplicitFlagNodesAreFilteredAcrossModelsAndDiagnostics() {
        val raw =
            """
            {
              "configured": true,
              "running": true,
              "primary": {
                "id": "primary",
                "self": "n-self",
                "in": true,
                "nodes": [
                  {
                    "id": "n-self",
                    "name": "pixel",
                    "can": "open,leave,manage,admit",
                    "inside": "10.0.0.1",
                    "links": [{"to": "n-peer", "name": "mac", "rtt_ms": 9.0, "via": false}]
                  },
                  {
                    "id": "n-peer",
                    "name": "mac",
                    "can": "open,leave,manage,admit",
                    "inside": "10.0.0.2"
                  },
                  {
                    "id": "n-revoked-out",
                    "name": "localhost",
                    "can": "out",
                    "at": ["198.51.100.2:4433"],
                    "inside": ""
                  },
                  {
                    "id": "n-revoked-flag",
                    "name": "stale",
                    "can": "exit,relay",
                    "revoked": true,
                    "inside": ""
                  }
                ]
              }
            }
            """.trimIndent()
        val status = TsubasaJson.codec.decodeFromString<MeshStatusResponse>(raw)
        val primary = status.primary!!
        assertEquals(listOf("n-self", "n-peer"), primary.activeNodes().map { it.id })
        assertTrue(primary.nodes[2].isRevoked())
        assertTrue(primary.nodes[3].isRevoked())
        assertFalse(primary.nodes[3].isExitEligible())
        assertFalse(primary.effectiveHasPublicAnchor())
        assertEquals(0, primary.effectivePendingPeerCount())
        assertEquals(
            MeshPeerStatus.OFFLINE,
            MeshDiagnostics.resolvePeerStatus(primary.nodes[2], isSelf = false, inNetwork = true, link = null),
        )
        assertEquals(
            MeshConnectivityDiagnostic.HEALTHY,
            MeshDiagnostics.resolveConnectivityDiagnostic(status, enableDht = true),
        )

        val revokedSelfStatus =
            status.copy(
                primary =
                    primary.copy(
                        nodes =
                            listOf(
                                MeshPeerNode(id = "n-self", name = "pixel", can = "out", inside = ""),
                                MeshPeerNode(id = "n-peer", name = "mac", can = "open,admit", inside = "10.0.0.2"),
                            ),
                    ),
            )
        assertFalse(revokedSelfStatus.primary!!.effectiveCanManage())
        assertEquals(
            MeshConnectivityDiagnostic.HEALTHY,
            MeshDiagnostics.resolveConnectivityDiagnostic(revokedSelfStatus, enableDht = false),
        )
        assertEquals(
            MeshConnectivityDiagnostic.HEALTHY,
            MeshDiagnostics.resolveConnectivityDiagnostic(revokedSelfStatus, enableDht = true),
        )
    }
}
