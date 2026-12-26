package io.github.shiyang1026.tsubasax.qr

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

class QrCodeCodecTest {
    @Test
    fun encodeAndDecodeMatrixRoundTripsTsubasaUri() {
        val uri = "tsubasa://secret-pass@example.com:443?sni=example.com&obfs=1#Tokyo-01"
        val matrix = QrCodeCodec.encodeMatrix(uri, sizePx = 256)
        val decoded = QrCodeCodec.decodeMatrix(matrix)
        assertNotNull(decoded)
        assertEquals(uri, decoded)
    }

    @Test(expected = IllegalArgumentException::class)
    fun encodeMatrixRejectsBlankInput() {
        QrCodeCodec.encodeMatrix("   ")
    }

    @Test
    fun decodeYuvPlaneRejectsInvalidDimensions() {
        assertNull(QrCodeCodec.decodeYuvPlane(ByteArray(10), width = 0, height = 10))
        assertNull(QrCodeCodec.decodeYuvPlane(ByteArray(10), width = 10, height = 10))
        assertNull(QrCodeCodec.decodeYuvPlane(ByteArray(100), width = 10, height = 10, rowStride = 8))
    }

    @Test
    fun decodeYuvPlaneHandlesRowStridePadding() {
        val uri = "tsubasa://pass@jp.example:443#JP-Stride"
        val matrix = QrCodeCodec.encodeMatrix(uri, sizePx = 256)
        val width = matrix.width
        val height = matrix.height
        val rowStride = width + 32
        val padded = ByteArray(rowStride * height) { 0x7F.toByte() }
        for (y in 0 until height) {
            val rowStart = y * rowStride
            for (x in 0 until width) {
                padded[rowStart + x] = if (matrix[x, y]) 0x00.toByte() else 0xFF.toByte()
            }
        }
        val decoded = QrCodeCodec.decodeYuvPlane(padded, width = width, height = height, rowStride = rowStride)
        assertEquals(uri, decoded)
    }

    @Test
    fun extractTsubasaUrisFiltersValidLinesOnly() {
        val text =
            """
            # comment line
            tsubasa://pass@node1.example:443#Node1
            https://example.com/sub
            TSUBASA://pass2@node2.example:8443#Node2
            """.trimIndent()

        val extracted = QrCodeCodec.extractTsubasaUris(text)
        assertEquals(
            listOf(
                "tsubasa://pass@node1.example:443#Node1",
                "TSUBASA://pass2@node2.example:8443#Node2",
            ),
            extracted,
        )
    }
}
