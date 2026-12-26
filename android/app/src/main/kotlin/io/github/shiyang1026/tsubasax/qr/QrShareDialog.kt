package io.github.shiyang1026.tsubasax.qr

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.graphics.Bitmap
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXRadius
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

@Composable
fun QrShareDialog(
    nodeName: String,
    uri: String,
    onDismiss: () -> Unit,
    onCopied: () -> Unit,
) {
    val context = LocalContext.current
    var bitmap by remember(uri) { mutableStateOf<Bitmap?>(null) }

    LaunchedEffect(uri) {
        bitmap =
            withContext(Dispatchers.Default) {
                try {
                    QrCodeCodec.encodeBitmap(uri, 512)
                } catch (_: Exception) {
                    null
                }
            }
    }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("分享节点：$nodeName") },
        text = {
            Column(
                modifier = Modifier.fillMaxWidth(),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
            ) {
                val qr = bitmap
                if (qr != null) {
                    Image(
                        bitmap = qr.asImageBitmap(),
                        contentDescription = "节点 $nodeName 的分享二维码",
                        modifier =
                            Modifier
                                .size(220.dp)
                                .background(Color.White, RoundedCornerShape(TsubasaXRadius.Sm))
                                .padding(TsubasaXSpacing.Sm),
                    )
                } else {
                    Text(
                        text = "正在生成二维码...",
                        style = MaterialTheme.typography.bodyMedium,
                    )
                }
                Text(
                    text = "二维码与分享链接包含节点认证凭据，请勿在不信任渠道传播。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Text(
                    text = uri,
                    style = MaterialTheme.typography.labelSmall,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        },
        confirmButton = {
            TextButton(
                onClick = {
                    val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                    clipboard?.setPrimaryClip(ClipData.newPlainText("Tsubasa URI", uri))
                    onCopied()
                },
            ) {
                Text("复制链接")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("关闭")
            }
        },
    )
}
