package dev.termbridge.herdr

import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.Network
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback
import androidx.activity.compose.setContent
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.ui.Modifier
import com.journeyapps.barcodescanner.ScanContract
import com.journeyapps.barcodescanner.ScanOptions
import dev.termbridge.herdr.data.PairingConfig
import dev.termbridge.herdr.data.PairingStore
import dev.termbridge.herdr.fs.FileBrowserActivity
import dev.termbridge.herdr.ui.AppController
import dev.termbridge.herdr.ui.H264DesktopActivity
import dev.termbridge.herdr.ui.PairingScreen
import dev.termbridge.herdr.ui.PaneScreen
import dev.termbridge.herdr.ui.RadialQuickSwitcherOverlay
import dev.termbridge.herdr.ui.RemoteDesktopActivity
import dev.termbridge.herdr.ui.Screen
import dev.termbridge.herdr.ui.TermBridgeHerdrTheme
import dev.termbridge.herdr.ui.WorkspacesScreen

class MainActivity : ComponentActivity() {
    private lateinit var controller: AppController
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var activeNetworkId: Long = -1L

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
        controller = AppController(this, PairingStore(this))
        registerNetworkWatcher()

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
                val workspacesListState = rememberLazyListState()
                LaunchedEffect(uiState.activeProfileId, uiState.selectedHostId) {
                    workspacesListState.scrollToItem(0)
                }
                Box(modifier = Modifier.fillMaxSize()) {
                    when (uiState.screen) {
                        Screen.PAIRING -> PairingScreen(
                        profiles = uiState.profiles,
                        activeProfileId = uiState.activeProfileId,
                        initialConfig = uiState.config,
                        canNavigateBack = uiState.config.isValid,
                        updateState = uiState.updateState,
                        remoteDiagEnabled = uiState.remoteDiagEnabled,
                        phoneUseEnabled = uiState.phoneUseEnabled,
                        phoneUseAccessibilityActive = uiState.phoneUseAccessibilityActive,
                        diagHostId = uiState.diagHostId,
                        onBack = { controller.closePairingScreenIfConfigured() },
                        onScanQr = { launchQrScanner() },
                        onSelectProfile = { controller.switchProfile(it) },
                        onAddProfile = {
                            val name = if (uiState.profiles.size == 1) "公司内网" else "配置 ${uiState.profiles.size + 1}"
                            controller.createNewProfile(name)
                        },
                        onDeleteProfile = { controller.deleteProfile(it) },
                        onImportUri = { controller.importPairingConfig(it) },
                        onConnect = { controller.applyConfig(it) },
                        onDisconnect = { controller.disconnectAndReset() },
                        onCheckUpdate = { controller.checkForUpdates(silent = false) },
                        onToggleRemoteDiag = { controller.setRemoteDiagEnabled(it) },
                        onTogglePhoneUse = { controller.setPhoneUseEnabled(it) },
                        onOpenAccessibilitySettings = {
                            runCatching {
                                startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                            }.onFailure {
                                Toast.makeText(this@MainActivity, "无法打开系统无障碍设置", Toast.LENGTH_SHORT).show()
                            }
                        },
                        onInstallUpdate = {
                            controller.downloadAndInstallUpdate(this@MainActivity) {
                                Toast.makeText(
                                    this@MainActivity,
                                    "请先开启“允许安装未知应用”，返回后再点一次更新即可",
                                    Toast.LENGTH_LONG,
                                ).show()
                            }
                        },
                    )

                    Screen.WORKSPACES -> WorkspacesScreen(
                        state = uiState,
                        listState = workspacesListState,
                        onSelectProfile = { controller.switchProfile(it) },
                        onSelectHost = { controller.selectHost(it) },
                        onRefresh = { controller.refreshSnapshotNow() },
                        onOpenSettings = { controller.openPairingScreen() },
                        onOpenFiles = {
                            val host = uiState.selectedHost
                            if (host != null) {
                                val cwds = ArrayList(
                                    uiState.snapshot?.workspaces
                                        ?.flatMap { it.panes }
                                        ?.mapNotNull { it.cwd?.trim()?.takeIf(String::isNotEmpty) }
                                        ?.distinct()
                                        .orEmpty()
                                )
                                startActivity(
                                    FileBrowserActivity.createIntent(
                                        this@MainActivity,
                                        uiState.config.id,
                                        host.hostId,
                                        host.name,
                                        initialPath = "~",
                                        workspaceCwds = cwds,
                                    )
                                )
                            }
                        },
                        onOpenDevPreview = {
                            uiState.selectedHost?.let { host ->
                                startActivity(dev.termbridge.herdr.browser.DevBrowserActivity.createIntent(this@MainActivity, uiState.config.id, host.hostId, host.name))
                            }
                        },
                            onOpenDesktop = {
                                val host = uiState.selectedHost
                                if (host != null) {
                                    startActivity(
                                        H264DesktopActivity.createIntent(
                                            this@MainActivity,
                                            uiState.config.id,
                                            host.hostId,
                                            host.name,
                                        )
                                    )
                                }
                            },
                        onOpenPane = { controller.openPane(it) },
                        onCreateWorkspace = { label, cwd -> controller.createWorkspace(label, cwd) },
                        onRenameWorkspace = { id, label -> controller.renameWorkspace(id, label) },
                        onCloseWorkspace = { id -> controller.closeWorkspace(id) },
                        onCreateTab = { wsId, label, cwd -> controller.createTab(wsId, label, cwd) },
                        onRenameTab = { pane, label -> controller.renameTab(pane, label) },
                        onCloseTab = { pane -> controller.closeTab(pane) },
                        onClearSharedImages = { controller.clearQueuedSharedImages() },
                        onInstallUpdate = {
                            controller.downloadAndInstallUpdate(this@MainActivity) {
                                Toast.makeText(
                                    this@MainActivity,
                                    "请先开启“允许安装未知应用”，返回后再点一次更新即可",
                                    Toast.LENGTH_LONG,
                                ).show()
                            }
                        },
                    )

                    Screen.PANE -> {
                        val viewer = uiState.paneViewer
                        if (viewer != null) {
                            key(uiState.activeProfileId, viewer.host.hostId, viewer.pane.paneId) {
                                PaneScreen(
                                    viewer = viewer,
                                    configId = uiState.config.id,
                                    onBack = { controller.closePane() },
                                    onToggleChatMode = { controller.toggleChatMode() },
                                    onLoadMoreChat = { controller.loadMoreChatMessages() },
                                    onToggleCompactMobile = { controller.toggleCompactMobile() },
                                    onToggleMobileWidth = { cols -> controller.toggleMobileWidth(cols) },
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
                                    onAttachImageUris = { uris -> controller.attachImageUris(this@MainActivity, uris) },
                                    onRemoveAttachment = { id -> controller.removeAttachment(id) },
                                    onRetryAttachment = { id -> controller.retryAttachment(id) },
                                    onDownloadFile = { path -> controller.downloadRemoteFile(this@MainActivity, path) },
                                    onOpenFiles = {
                                        val cwds = ArrayList(
                                            uiState.snapshot?.workspaces
                                                ?.flatMap { it.panes }
                                                ?.mapNotNull { it.cwd?.trim()?.takeIf(String::isNotEmpty) }
                                                ?.distinct()
                                                .orEmpty()
                                        )
                                        val startPath = viewer.pane.cwd?.trim()?.takeIf { it.isNotEmpty() } ?: "~"
                                        startActivity(
                                            FileBrowserActivity.createIntent(
                                                this@MainActivity,
                                                uiState.config.id,
                                                viewer.host.hostId,
                                                viewer.host.name,
                                                initialPath = startPath,
                                                workspaceCwds = cwds,
                                            )
                                        )
                                    },
                                    onRenameTab = { newName -> controller.renameTab(viewer.pane, newName) },
                                    onSendMessage = { text, enter -> controller.sendComposerMessage(text, enter) },
                                    onSendKey = { key -> controller.sendKeys(key) },
                                )
                            }
                        } else {
                            controller.closePane()
                        }
                    }
                    }

                    RadialQuickSwitcherOverlay(
                        state = uiState,
                        onUpdateDockState = { controller.updateOrbDockState(it) },
                        onRefreshProfilePreview = { profileId, force ->
                            controller.refreshProfilePreview(profileId, force)
                        },
                        onSwitchProfileOnly = { profileId ->
                            controller.switchProfile(profileId)
                        },
                        onJumpToTab = { profileId, hostId, hostName, pane ->
                            controller.jumpToTab(profileId, hostId, hostName, pane)
                        },
                    )
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIncomingIntent(intent)
    }

    override fun onStart() {
        super.onStart()
        controller.onForegroundChanged(true)
    }

    override fun onStop() {
        super.onStop()
        controller.onForegroundChanged(false)
    }

    override fun onDestroy() {
        super.onDestroy()
        unregisterNetworkWatcher()
        controller.destroy()
    }

    private fun registerNetworkWatcher() {
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                val handle = network.networkHandle
                if (activeNetworkId == -1L) {
                    activeNetworkId = handle
                    return
                }
                if (handle != activeNetworkId) {
                    activeNetworkId = handle
                    runOnUiThread { controller.onNetworkChanged("network switched") }
                }
            }

            override fun onLost(network: Network) {
                if (network.networkHandle == activeNetworkId) {
                    activeNetworkId = -2L
                }
            }
        }
        runCatching {
            cm.registerDefaultNetworkCallback(cb)
            networkCallback = cb
        }
    }

    private fun unregisterNetworkWatcher() {
        val cb = networkCallback ?: return
        networkCallback = null
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
        runCatching { cm.unregisterNetworkCallback(cb) }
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
            controller.importPairingConfig(parsed)
            Toast.makeText(this, "已导入到「${parsed.displayProfileName}」，正在连接...", Toast.LENGTH_SHORT).show()
        } catch (e: Exception) {
            Toast.makeText(this, e.message ?: "无效的配对二维码", Toast.LENGTH_LONG).show()
        }
    }
}
