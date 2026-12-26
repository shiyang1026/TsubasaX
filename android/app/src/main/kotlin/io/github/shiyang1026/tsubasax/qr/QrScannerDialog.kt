package io.github.shiyang1026.tsubasax.qr

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.BitmapFactory
import android.net.Uri
import android.view.ViewGroup
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.PhotoLibrary
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LocalLifecycleOwner
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun QrScannerDialog(
    onDismiss: () -> Unit,
    onResult: (String) -> Unit,
    onError: (String) -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var hasCameraPermission by remember {
        mutableStateOf(
            ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) ==
                PackageManager.PERMISSION_GRANTED,
        )
    }
    var permissionRequested by remember { mutableStateOf(false) }

    val cameraPermissionLauncher =
        rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            hasCameraPermission = granted
            permissionRequested = true
        }

    val photoPickerLauncher =
        rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) { uri ->
            if (uri != null) {
                scope.launch {
                    val decoded = decodeQrFromUri(context, uri)
                    if (decoded != null) {
                        onResult(decoded)
                    } else {
                        onError("未在所选图片中识别到二维码")
                    }
                }
            }
        }

    LaunchedEffect(Unit) {
        if (!hasCameraPermission) {
            cameraPermissionLauncher.launch(Manifest.permission.CAMERA)
        }
    }

    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(usePlatformDefaultWidth = false),
    ) {
        QrScannerScaffold(
            hasCameraPermission = hasCameraPermission,
            permissionRequested = permissionRequested,
            onDismiss = onDismiss,
            onResult = onResult,
            onRequestCamera = { cameraPermissionLauncher.launch(Manifest.permission.CAMERA) },
            onPickGallery = {
                photoPickerLauncher.launch(
                    PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly),
                )
            },
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun QrScannerScaffold(
    hasCameraPermission: Boolean,
    permissionRequested: Boolean,
    onDismiss: () -> Unit,
    onResult: (String) -> Unit,
    onRequestCamera: () -> Unit,
    onPickGallery: () -> Unit,
) {
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("扫描节点二维码") },
                navigationIcon = {
                    IconButton(onClick = onDismiss) {
                        Icon(Icons.Filled.Close, contentDescription = "关闭扫码")
                    }
                },
                actions = {
                    IconButton(onClick = onPickGallery) {
                        Icon(Icons.Filled.PhotoLibrary, contentDescription = "从相册选择二维码图片")
                    }
                },
            )
        },
    ) { innerPadding ->
        Box(
            modifier = Modifier.fillMaxSize().padding(innerPadding),
            contentAlignment = Alignment.Center,
        ) {
            if (hasCameraPermission) {
                CameraQrPreview(onDecoded = onResult, modifier = Modifier.fillMaxSize())
            } else {
                CameraPermissionFallback(
                    permissionRequested = permissionRequested,
                    onRequestCamera = onRequestCamera,
                    onPickFromGallery = onPickGallery,
                )
            }
        }
    }
}

@Composable
private fun CameraPermissionFallback(
    permissionRequested: Boolean,
    onRequestCamera: () -> Unit,
    onPickFromGallery: () -> Unit,
) {
    Column(
        modifier =
            Modifier
                .fillMaxWidth()
                .padding(TsubasaXSpacing.Xl),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
    ) {
        Text(
            text = if (permissionRequested) "未授予相机权限" else "正在请求相机权限",
            style = MaterialTheme.typography.titleMedium,
        )
        Text(
            text = "授权相机后可直接扫描节点二维码，或点击下方从相册图片中识别。",
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Row(horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md)) {
            Button(onClick = onRequestCamera) {
                Text("申请相机权限")
            }
            OutlinedButton(onClick = onPickFromGallery) {
                Text("从相册选择")
            }
        }
    }
}

@Composable
private fun CameraQrPreview(
    onDecoded: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val executor = remember { Executors.newSingleThreadExecutor() }
    val delivered = remember { AtomicBoolean(false) }

    DisposableEffect(Unit) {
        onDispose {
            executor.shutdown()
        }
    }

    AndroidView(
        modifier = modifier,
        factory = { viewContext ->
            val previewView =
                PreviewView(viewContext).apply {
                    layoutParams =
                        ViewGroup.LayoutParams(
                            ViewGroup.LayoutParams.MATCH_PARENT,
                            ViewGroup.LayoutParams.MATCH_PARENT,
                        )
                }
            val cameraProviderFuture = ProcessCameraProvider.getInstance(viewContext)
            cameraProviderFuture.addListener(
                {
                    bindCameraAnalyzer(
                        cameraProvider = cameraProviderFuture.get(),
                        lifecycleOwner = lifecycleOwner,
                        previewView = previewView,
                        executor = executor,
                        delivered = delivered,
                        onDecoded = onDecoded,
                        context = context,
                    )
                },
                ContextCompat.getMainExecutor(viewContext),
            )
            previewView
        },
    )
}

private fun bindCameraAnalyzer(
    cameraProvider: ProcessCameraProvider,
    lifecycleOwner: androidx.lifecycle.LifecycleOwner,
    previewView: PreviewView,
    executor: java.util.concurrent.ExecutorService,
    delivered: AtomicBoolean,
    onDecoded: (String) -> Unit,
    context: Context,
) {
    val preview =
        Preview.Builder().build().also {
            it.surfaceProvider = previewView.surfaceProvider
        }
    val analysis =
        ImageAnalysis
            .Builder()
            .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
            .build()
    analysis.setAnalyzer(executor) { imageProxy ->
        analyzeImageProxy(imageProxy, delivered) { decoded ->
            ContextCompat.getMainExecutor(context).execute {
                onDecoded(decoded)
            }
        }
    }
    try {
        cameraProvider.unbindAll()
        cameraProvider.bindToLifecycle(
            lifecycleOwner,
            CameraSelector.DEFAULT_BACK_CAMERA,
            preview,
            analysis,
        )
    } catch (_: Exception) {
        // Camera unavailable on emulator or hardware without back camera.
    }
}

private fun analyzeImageProxy(
    imageProxy: ImageProxy,
    delivered: AtomicBoolean,
    onDecoded: (String) -> Unit,
) {
    try {
        if (delivered.get()) return
        val yPlane = imageProxy.planes.firstOrNull() ?: return
        val buffer = yPlane.buffer
        val bytes = ByteArray(buffer.remaining())
        buffer.get(bytes)
        val result =
            QrCodeCodec.decodeYuvPlane(
                yPlaneBytes = bytes,
                width = imageProxy.width,
                height = imageProxy.height,
                rowStride = yPlane.rowStride,
            )
        if (!result.isNullOrBlank() && delivered.compareAndSet(false, true)) {
            onDecoded(result)
        }
    } finally {
        imageProxy.close()
    }
}

private suspend fun decodeQrFromUri(
    context: Context,
    uri: Uri,
): String? =
    withContext(Dispatchers.IO) {
        try {
            context.contentResolver.openInputStream(uri)?.use { stream ->
                val bitmap = BitmapFactory.decodeStream(stream) ?: return@withContext null
                try {
                    QrCodeCodec.decodeBitmap(bitmap)
                } finally {
                    bitmap.recycle()
                }
            }
        } catch (_: Exception) {
            null
        }
    }
