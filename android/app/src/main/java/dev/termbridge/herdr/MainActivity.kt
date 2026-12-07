package dev.termbridge.herdr

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback
import androidx.activity.compose.setContent
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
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

    private val photoPickerLauncher = registerForActivityResult(
        ActivityResultContracts.PickMultipleVisualMedia(5)
    ) { uris ->
        if (uris.isNotEmpty()) {
            controller.attachImageUris(this, uris)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        controller = AppController(PairingStore(this))

        handleIncomingIntent(intent)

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
                        updateState = uiState.updateState,
                        onBack = { controller.closePairingScreenIfConfigured() },
                        onScanQr = { launchQrScanner() },
                        onConnect = { controller.applyConfig(it) },
                        onDisconnect = { controller.disconnectAndReset() },
                        onCheckUpdate = { controller.checkForUpdates(silent = false) },
                        onInstallUpdate = {
                            controller.downloadAndInstallUpdate(this) {
                                Toast.makeText(
                                    this,
                                    "请先开启“允许安装未知应用”，返回后再点一次更新即可",
                                    Toast.LENGTH_LONG,
                                ).show()
                            }
                        },
                    )

                    Screen.WORKSPACES -> WorkspacesScreen(
                        state = uiState,
                        onSelectHost = { controller.selectHost(it) },
                        onRefresh = { controller.refreshSnapshotNow() },
                        onOpenSettings = { controller.openPairingScreen() },
                        onOpenPane = { controller.openPane(it) },
                        onClearSharedImages = { controller.clearQueuedSharedImages() },
                        onInstallUpdate = {
                            controller.downloadAndInstallUpdate(this) {
                                Toast.makeText(
                                    this,
                                    "请先开启“允许安装未知应用”，返回后再点一次更新即可",
                                    Toast.LENGTH_LONG,
                                ).show()
                            }
                        },
                    )

                    Screen.PANE -> {
                        val viewer = uiState.paneViewer
                        if (viewer != null) {
                            PaneScreen(
                                viewer = viewer,
                                onBack = { controller.closePane() },
                                onToggleCompactMobile = { controller.toggleCompactMobile() },
                                onToggleMode = { controller.togglePaneMode() },
                                onLoadMoreHistory = { controller.loadMoreHistory() },
                                onToggleWrap = { controller.toggleWrapLines() },
                                onAdjustFont = { controller.adjustFontSize(it) },
                                onRefresh = { controller.refreshPaneNow() },
                                onPickImages = {
                                    photoPickerLauncher.launch(
                                        PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)
                                    )
                                },
                                onAttachImageUris = { uris -> controller.attachImageUris(this, uris) },
                                onRemoveAttachment = { id -> controller.removeAttachment(id) },
                                onRetryAttachment = { id -> controller.retryAttachment(id) },
                                onDownloadFile = { path -> controller.downloadRemoteFile(this, path) },
                                onSendMessage = { text, enter -> controller.sendComposerMessage(text, enter) },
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
        setIntent(intent)
        handleIncomingIntent(intent)
    }

    override fun onDestroy() {
        super.onDestroy()
        controller.destroy()
    }

    private fun handleIncomingIntent(intent: Intent?) {
        if (intent == null) return
        when (intent.action) {
            Intent.ACTION_VIEW -> {
                intent.dataString?.let { uri ->
                    if (uri.startsWith("termbridge://pair", ignoreCase = true)) {
                        handlePairingUri(uri)
                    }
                }
            }

            Intent.ACTION_SEND -> {
                val uri = extractSingleStreamUri(intent)
                if (uri != null) {
                    controller.attachImageUris(this, listOf(uri))
                    Toast.makeText(this, "已接收分享图片", Toast.LENGTH_SHORT).show()
                }
            }

            Intent.ACTION_SEND_MULTIPLE -> {
                val uris = extractMultipleStreamUris(intent)
                if (uris.isNotEmpty()) {
                    controller.attachImageUris(this, uris)
                    Toast.makeText(this, "已接收 ${uris.size} 张分享图片", Toast.LENGTH_SHORT).show()
                }
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun extractSingleStreamUri(intent: Intent): Uri? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            intent.getParcelableExtra(Intent.EXTRA_STREAM)
        }

    @Suppress("DEPRECATION")
    private fun extractMultipleStreamUris(intent: Intent): List<Uri> =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java).orEmpty()
        } else {
            intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM).orEmpty()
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
