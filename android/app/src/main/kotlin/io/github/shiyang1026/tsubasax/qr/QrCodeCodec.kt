package io.github.shiyang1026.tsubasax.qr

import android.graphics.Bitmap
import android.graphics.Color
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.EncodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.NotFoundException
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.RGBLuminanceSource
import com.google.zxing.common.BitMatrix
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeWriter
import com.google.zxing.qrcode.decoder.ErrorCorrectionLevel
import java.util.EnumMap

object QrCodeCodec {
    private const val DEFAULT_QR_SIZE_PX = 512

    fun encodeMatrix(
        content: String,
        sizePx: Int = DEFAULT_QR_SIZE_PX,
    ): BitMatrix {
        require(content.isNotBlank()) { "二维码内容不能为空" }
        val safeSize = sizePx.coerceIn(128, 2048)
        val hints = EnumMap<EncodeHintType, Any>(EncodeHintType::class.java)
        hints[EncodeHintType.CHARACTER_SET] = "UTF-8"
        hints[EncodeHintType.ERROR_CORRECTION] = ErrorCorrectionLevel.M
        hints[EncodeHintType.MARGIN] = 2
        return QRCodeWriter().encode(content, BarcodeFormat.QR_CODE, safeSize, safeSize, hints)
    }

    fun encodeBitmap(
        content: String,
        sizePx: Int = DEFAULT_QR_SIZE_PX,
    ): Bitmap {
        val matrix = encodeMatrix(content, sizePx)
        val width = matrix.width
        val height = matrix.height
        val pixels = IntArray(width * height)
        for (y in 0 until height) {
            val offset = y * width
            for (x in 0 until width) {
                pixels[offset + x] = if (matrix[x, y]) Color.BLACK else Color.WHITE
            }
        }
        return Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888).apply {
            setPixels(pixels, 0, width, 0, 0, width, height)
        }
    }

    fun decodeMatrix(matrix: BitMatrix): String? {
        val width = matrix.width
        val height = matrix.height
        val pixels = IntArray(width * height)
        for (y in 0 until height) {
            val offset = y * width
            for (x in 0 until width) {
                pixels[offset + x] = if (matrix[x, y]) 0xFF000000.toInt() else 0xFFFFFFFF.toInt()
            }
        }
        return decodeRgbPixels(pixels, width, height)
    }

    fun decodeBitmap(bitmap: Bitmap): String? {
        val scaled =
            if (bitmap.width > MAX_DECODE_DIMENSION || bitmap.height > MAX_DECODE_DIMENSION) {
                val scale = MAX_DECODE_DIMENSION.toFloat() / maxOf(bitmap.width, bitmap.height)
                Bitmap.createScaledBitmap(
                    bitmap,
                    (bitmap.width * scale).toInt().coerceAtLeast(1),
                    (bitmap.height * scale).toInt().coerceAtLeast(1),
                    true,
                )
            } else {
                bitmap
            }
        val pixels = IntArray(scaled.width * scaled.height)
        scaled.getPixels(pixels, 0, scaled.width, 0, 0, scaled.width, scaled.height)
        return decodeRgbPixels(pixels, scaled.width, scaled.height)
    }

    fun decodeYuvPlane(
        yPlaneBytes: ByteArray,
        width: Int,
        height: Int,
        rowStride: Int = width,
    ): String? {
        if (width <= 0 || height <= 0 || rowStride < width) return null
        val requiredBytes = rowStride.toLong() * (height - 1).toLong() + width.toLong()
        if (yPlaneBytes.size.toLong() < requiredBytes) return null
        val source =
            PlanarYUVLuminanceSource(
                yPlaneBytes,
                rowStride,
                height,
                0,
                0,
                width,
                height,
                false,
            )
        return decodeBinaryBitmap(BinaryBitmap(HybridBinarizer(source)))
    }

    fun extractImportablePayload(rawText: String): String = rawText.trim()

    fun extractTsubasaUris(rawText: String): List<String> =
        rawText
            .lineSequence()
            .map { it.trim() }
            .filter { it.startsWith("tsubasa://", ignoreCase = true) }
            .toList()

    private fun decodeRgbPixels(
        pixels: IntArray,
        width: Int,
        height: Int,
    ): String? {
        val source = RGBLuminanceSource(width, height, pixels)
        return decodeBinaryBitmap(BinaryBitmap(HybridBinarizer(source)))
    }

    private fun decodeBinaryBitmap(bitmap: BinaryBitmap): String? {
        val hints = EnumMap<DecodeHintType, Any>(DecodeHintType::class.java)
        hints[DecodeHintType.POSSIBLE_FORMATS] = listOf(BarcodeFormat.QR_CODE)
        hints[DecodeHintType.CHARACTER_SET] = "UTF-8"
        hints[DecodeHintType.TRY_HARDER] = true
        val reader = MultiFormatReader().apply { setHints(hints) }
        return try {
            reader.decodeWithState(bitmap).text
        } catch (_: NotFoundException) {
            null
        } finally {
            reader.reset()
        }
    }

    private const val MAX_DECODE_DIMENSION = 1600
}
