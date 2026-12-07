package dev.termbridge.herdr

import android.content.Intent
import android.os.Bundle
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback
import androidx.activity.compose.setContent
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import com.journeyapps.barcodescanner.ScanContract
import com.journeyapps.barcodescanner.ScanOptions
import dev.termbridge.herdr.data.PairingConfig
import dev.termbridge.herdr.data.PairingStore
import dev.termbridge.herdr.ui.AppController
import dev.termbridge.herdr.ui.PairingScreen
import dev.termbridge.herdr.ui.PaneScreen
import dev.termbridge.herdr.ui.Screen
import dev.termbridge.herdr.ui.TermBridgeHerdrTheme
import dev.termbridge.herdr.ui.WorkspacesScreen

class MainActivity : ComponentActivity() {
    private lateinit var controller: AppController

    private val qrLauncher = registerForActivityResult(ScanContract()) { result ->
        val raw = result.contents ?: return@registerForActivityResult
        handlePairingUri(raw)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        controller = AppController(PairingStore(this))

        intent?.dataString?.let { uri ->
            if (uri.startsWith("termbridge://pair", ignoreCase = true)) {
                handlePairingUri(uri)
            }
        }

        onBackPressedDispatcher.addCallback(
            this,
            object : OnBackPressedCallback(true) {
                override fun handleOnBackPressed() {
                    when (controller.uiState.value.screen) {
                        Screen.PANE -> controller.closePane()
                        Screen.PAIRING -> {
                            if (controller.uiState.value.config.isValid) {
                                controller.closePairingScreenIfConfigured()
                            } else {
                                finish()
                            }
                        }
                        Screen.WORKSPACES -> finish()
                    }
                }
            }
        )

        setContent {
            TermBridgeHerdrTheme {
                val uiState by controller.uiState.collectAsState()
                when (uiState.screen) {
                    Screen.PAIRING -> PairingScreen(
                        initialConfig = uiState.config,
                        canNavigateBack = uiState.config.isValid,
                        onBack = { controller.closePairingScreenIfConfigured() },
                        onScanQr = { launchQrScanner() },
                        onConnect = { controller.applyConfig(it) },
                        onDisconnect = { controller.disconnectAndReset() },
                    )

                    Screen.WORKSPACES -> WorkspacesScreen(
                        state = uiState,
                        onSelectHost = { controller.selectHost(it) },
                        onRefresh = { controller.refreshSnapshotNow() },
                        onOpenSettings = { controller.openPairingScreen() },
                        onOpenPane = { controller.openPane(it) },
                    )

                    Screen.PANE -> {
                        val viewer = uiState.paneViewer
                        if (viewer != null) {
                            PaneScreen(
                                viewer = viewer,
                                onBack = { controller.closePane() },
                                onToggleMode = { controller.togglePaneMode() },
                                onToggleWrap = { controller.toggleWrapLines() },
                                onAdjustFont = { controller.adjustFontSize(it) },
                                onRefresh = { controller.refreshPaneNow() },
                                onSendText = { text, enter -> controller.sendText(text, enter) },
                                onSendKey = { key -> controller.sendKeys(key) },
                            )
                        } else {
                            controller.closePane()
                        }
                    }
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        intent.dataString?.let { uri ->
            if (uri.startsWith("termbridge://pair", ignoreCase = true)) {
                handlePairingUri(uri)
            }
        }
    }

    override fun onDestroy() {
        super.onDestroy()
        controller.destroy()
    }

    private fun launchQrScanner() {
        val options = ScanOptions().apply {
            setDesiredBarcodeFormats(ScanOptions.QR_CODE)
            setPrompt("扫描 Mac 版 TermBridge Herdr 的配对二维码")
            setBeepEnabled(false)
            setOrientationLocked(true)
        }
        qrLauncher.launch(options)
    }

    private fun handlePairingUri(raw: String) {
        try {
            val parsed = PairingConfig.parsePairingUri(raw)
            controller.applyConfig(parsed)
            Toast.makeText(this, "配对成功，正在连接...", Toast.LENGTH_SHORT).show()
        } catch (e: Exception) {
            Toast.makeText(this, e.message ?: "无效的配对二维码", Toast.LENGTH_LONG).show()
        }
    }
}
