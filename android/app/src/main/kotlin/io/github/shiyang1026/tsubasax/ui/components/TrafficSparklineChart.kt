package io.github.shiyang1026.tsubasax.ui.components

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.ui.theme.tsubasaColors
import io.github.shiyang1026.tsubasax.ui.viewmodel.SpeedSample

private const val MAX_BAR_SLOTS = 60

@Composable
fun TrafficSparklineChart(
    samples: List<SpeedSample>,
    modifier: Modifier = Modifier,
) {
    val downloadColor = MaterialTheme.tsubasaColors.download
    val uploadColor = MaterialTheme.tsubasaColors.upload
    val guideColor = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.55f)
    val trackColor = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.4f)

    Canvas(
        modifier =
            modifier
                .fillMaxWidth()
                .height(84.dp)
                .semantics {
                    contentDescription = "最近 60 秒上下行实时速率镜像柱状图"
                },
    ) {
        val midY = size.height / 2f
        val maxHalfHeight = (size.height / 2f) - 4.dp.toPx()
        val slotWidth = size.width / MAX_BAR_SLOTS
        val barWidth = (slotWidth * 0.65f).coerceAtLeast(2f)
        val radius = CornerRadius(barWidth / 2f, barWidth / 2f)

        drawLine(
            color = guideColor,
            start = Offset(0f, midY),
            end = Offset(size.width, midY),
            strokeWidth = 1.dp.toPx(),
        )

        val padded =
            if (samples.size >= MAX_BAR_SLOTS) {
                samples.takeLast(MAX_BAR_SLOTS)
            } else {
                List(MAX_BAR_SLOTS - samples.size) { SpeedSample(0L, 0L) } + samples
            }

        val maxPeak =
            padded
                .maxOfOrNull { maxOf(it.downloadBytesPerSec, it.uploadBytesPerSec) }
                ?.coerceAtLeast(1024L)
                ?: 1024L

        for (i in padded.indices) {
            val sample = padded[i]
            val x = i * slotWidth + (slotWidth - barWidth) / 2f
            val downRatio = (sample.downloadBytesPerSec.toFloat() / maxPeak.toFloat()).coerceIn(0f, 1f)
            val upRatio = (sample.uploadBytesPerSec.toFloat() / maxPeak.toFloat()).coerceIn(0f, 1f)

            val downH = if (sample.downloadBytesPerSec > 0L) (downRatio * maxHalfHeight).coerceAtLeast(3f) else 2f
            val upH = if (sample.uploadBytesPerSec > 0L) (upRatio * maxHalfHeight).coerceAtLeast(3f) else 2f

            drawRoundRect(
                color = if (sample.downloadBytesPerSec > 0L) downloadColor else trackColor,
                topLeft = Offset(x, midY - downH - 1.dp.toPx()),
                size = Size(barWidth, downH),
                cornerRadius = radius,
            )
            drawRoundRect(
                color = if (sample.uploadBytesPerSec > 0L) uploadColor else trackColor,
                topLeft = Offset(x, midY + 1.dp.toPx()),
                size = Size(barWidth, upH),
                cornerRadius = radius,
            )
        }
    }
}
