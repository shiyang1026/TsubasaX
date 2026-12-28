package io.github.shiyang1026.tsubasax

import android.content.Intent
import android.net.VpnService
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.material3.windowsizeclass.ExperimentalMaterial3WindowSizeClassApi
import androidx.compose.material3.windowsizeclass.calculateWindowSizeClass
import io.github.shiyang1026.tsubasax.ui.navigation.TsubasaXAppRoot
import io.github.shiyang1026.tsubasax.ui.viewmodel.MainViewModel

class MainActivity : ComponentActivity() {
    private val appContainer: AppContainer
        get() = (application as TsubasaXApplication).container

    private val viewModel: MainViewModel by viewModels {
        MainViewModel.Factory(appContainer)
    }

    private val vpnPermissionLauncher =
        registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
            if (result.resultCode == RESULT_OK) {
                viewModel.startVpnAfterPermissionGranted()
            } else {
                viewModel.onVpnPermissionDenied()
            }
        }

    @OptIn(ExperimentalMaterial3WindowSizeClassApi::class)
    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)

        handleIncomingIntent(intent)

        setContent {
            val windowSizeClass = calculateWindowSizeClass(this)
            TsubasaXAppRoot(
                viewModel = viewModel,
                container = appContainer,
                widthSizeClass = windowSizeClass.widthSizeClass,
                onToggleConnection = ::handleToggleConnection,
                onEnableMeshAndConnect = ::handleEnableMeshAndConnect,
                onRetryVpnPermission = ::launchVpnPermissionPrompt,
            )
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIncomingIntent(intent)
    }

    private fun handleToggleConnection() {
        val prepareIntent = VpnService.prepare(this)
        viewModel.requestStartOrStop(
            isVpnPrepared = prepareIntent == null,
            onNeedVpnPermission = {
                if (prepareIntent != null) {
                    vpnPermissionLauncher.launch(prepareIntent)
                }
            },
        )
    }

    private fun handleEnableMeshAndConnect() {
        val prepareIntent = VpnService.prepare(this)
        viewModel.enableMeshAndConnect(
            isVpnPrepared = prepareIntent == null,
            onNeedVpnPermission = {
                if (prepareIntent != null) {
                    vpnPermissionLauncher.launch(prepareIntent)
                }
            },
        )
    }

    private fun launchVpnPermissionPrompt() {
        val prepareIntent = VpnService.prepare(this)
        if (prepareIntent == null) {
            viewModel.startVpnAfterPermissionGranted()
        } else {
            vpnPermissionLauncher.launch(prepareIntent)
        }
    }

    private fun handleIncomingIntent(intent: Intent?) {
        if (intent == null) return
        if (intent.getBooleanExtra(EXTRA_VPN_PERMISSION_DENIED, false)) {
            viewModel.onVpnPermissionDenied()
        }
        val dataUri = intent.data?.toString()
        if (!dataUri.isNullOrBlank() && dataUri.startsWith("tsubasa://", ignoreCase = true)) {
            viewModel.nodeActions.requestUriImportConfirmation(dataUri)
        }
    }

    companion object {
        const val EXTRA_VPN_PERMISSION_DENIED = "extra_vpn_permission_denied"
    }
}
