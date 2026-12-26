package io.github.shiyang1026.tsubasax

import android.content.Intent
import android.net.VpnService
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.result.contract.ActivityResultContracts
import kotlinx.coroutines.launch

class VpnAuthorizeActivity : ComponentActivity() {
    private val vpnPrepareLauncher =
        registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
            if (result.resultCode == RESULT_OK) {
                startVpnAndFinish()
            } else {
                openMainWithDeniedHint()
            }
        }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val prepareIntent = VpnService.prepare(this)
        if (prepareIntent == null) {
            startVpnAndFinish()
        } else {
            vpnPrepareLauncher.launch(prepareIntent)
        }
    }

    private fun startVpnAndFinish() {
        val container = (application as TsubasaXApplication).container
        container.appScope.launch {
            val config = container.configStore.current()
            if (config.allActiveNodes().isNotEmpty()) {
                container.vpnBridge.tunnel.startVpn(config)
            } else {
                val mainIntent =
                    Intent(container.appContext, MainActivity::class.java).apply {
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                    }
                container.appContext.startActivity(mainIntent)
            }
        }
        finish()
    }

    private fun openMainWithDeniedHint() {
        val mainIntent =
            Intent(this, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                putExtra(MainActivity.EXTRA_VPN_PERMISSION_DENIED, true)
            }
        startActivity(mainIntent)
        finish()
    }
}
