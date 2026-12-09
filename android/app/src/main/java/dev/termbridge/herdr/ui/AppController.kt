package dev.termbridge.herdr.ui

import android.content.Context
import android.net.Uri
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.text.AnnotatedString
import dev.termbridge.herdr.data.AndroidUpdateState
import dev.termbridge.herdr.data.AppDiagnostics
import dev.termbridge.herdr.data.AppUpdater
import dev.termbridge.herdr.data.CachedHostSnapshot
import dev.termbridge.herdr.data.EncodedImage
import dev.termbridge.herdr.data.FileDownloader
import dev.termbridge.herdr.data.ImageEncoder
import dev.termbridge.herdr.data.OrbDockState
import dev.termbridge.herdr.data.PairingConfig
import dev.termbridge.herdr.data.PairingStore
import dev.termbridge.herdr.data.ProfileStoreState
import dev.termbridge.herdr.data.QuickSwitchStore
import dev.termbridge.herdr.data.RecentTabEntry
import dev.termbridge.herdr.data.SavedRemoteFile
import dev.termbridge.herdr.herdr.AgentChatSnapshot
import dev.termbridge.herdr.herdr.AnsiParser
import dev.termbridge.herdr.herdr.DetectedFile
import dev.termbridge.herdr.herdr.FilePathDetector
import dev.termbridge.herdr.herdr.HerdrPane
import dev.termbridge.herdr.herdr.HerdrRpcClient
import dev.termbridge.herdr.herdr.HerdrSnapshot
import dev.termbridge.herdr.herdr.MobilePaneDocument
import dev.termbridge.herdr.herdr.MobilePaneFormatter
import dev.termbridge.herdr.network.ConnectionState
import dev.termbridge.herdr.network.EndpointResolver
import dev.termbridge.herdr.network.HerdrTunnelClient
import dev.termbridge.herdr.network.PhoneReverseHostManager
import dev.termbridge.herdr.network.RelayDiscoveryClient
import dev.termbridge.herdr.network.RelayDiscoveryState
import dev.termbridge.herdr.network.RemoteHost
import dev.termbridge.herdr.phoneuse.PhoneRemoteControlService
import dev.termbridge.herdr.phoneuse.PhoneUseAccessibilityService
import dev.termbridge.herdr.phoneuse.PhoneUseStore
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.util.UUID

enum class Screen {
    PAIRING,
    WORKSPACES,
    PANE,
}

enum class PaneReadMode {
    LIVE,
    HISTORY,
}

enum class AttachmentStatus {
    UPLOADING,
    READY,
    FAILED,
}

data class PendingAttachment(
    val id: String = UUID.randomUUID().toString(),
    val displayName: String,
    val thumbnail: ImageBitmap?,
    val status: AttachmentStatus = AttachmentStatus.UPLOADING,
    val remotePath: String? = null,
    val error: String? = null,
    val encoded: EncodedImage? = null,
)

sealed class RemoteDownloadState {
    data class Downloading(val progress: Float?) : RemoteDownloadState()
    data class Done(val saved: SavedRemoteFile) : RemoteDownloadState()
    data class Failed(val error: String) : RemoteDownloadState()
}

data class PaneViewerState(
    val host: RemoteHost,
    val pane: HerdrPane,
    val mode: PaneReadMode = PaneReadMode.LIVE,
    val historyLines: Int = 300,
    val compactMobile: Boolean = true,
    val mobileDocument: MobilePaneDocument = MobilePaneDocument(emptyList()),
    val detectedFiles: List<DetectedFile> = emptyList(),
    val downloads: Map<String, RemoteDownloadState> = emptyMap(),
    val content: AnnotatedString = AnnotatedString(""),
    val rawText: String = "",
    val revision: Long = -1L,
    val loading: Boolean = true,
    val sending: Boolean = false,
    val error: String? = null,
    val wrapLines: Boolean = true,
    val fontSizeSp: Float = 13f,
    val attachments: List<PendingAttachment> = emptyList(),
    val mobileWidthActive: Boolean = false,
    val mobileWidthCols: Int? = null,
    val desktopCols: Int? = null,
    val mobileWidthUpdating: Boolean = false,
    val chatMode: Boolean = false,
    val chatSnapshot: AgentChatSnapshot? = null,
    val chatLoading: Boolean = false,
    val chatLimit: Int = 24,
    val pendingChatMessage: String? = null,
)

data class AppUiState(
    val screen: Screen = Screen.PAIRING,
    val profiles: List<PairingConfig> = listOf(PairingConfig()),
    val activeProfileId: String = "",
    val config: PairingConfig = PairingConfig(),
    val discovery: RelayDiscoveryState = RelayDiscoveryState(),
    val selectedHostId: String? = null,
    val snapshot: HerdrSnapshot? = null,
    val snapshotLoading: Boolean = false,
    val snapshotError: String? = null,
    val paneViewer: PaneViewerState? = null,
    val queuedSharedImages: List<EncodedImage> = emptyList(),
    val updateState: AndroidUpdateState = AndroidUpdateState.Idle,
    val remoteDiagEnabled: Boolean = true,
    val phoneUseEnabled: Boolean = false,
    val phoneUseAccessibilityActive: Boolean = false,
    val diagHostId: String = "",
    val preferChatMode: Boolean = false,
    val lastOpenedPaneId: String? = null,
    val cachedHostSnapshots: Map<String, CachedHostSnapshot> = emptyMap(),
    val recentTabs: List<RecentTabEntry> = emptyList(),
    val orbDockState: OrbDockState = OrbDockState(),
    val previewingProfileIds: Set<String> = emptySet(),
) {
    val herdrHosts: List<RemoteHost>
        get() = discovery.hosts.filter { it.isHerdrTunnel }

    val selectedHost: RemoteHost?
        get() = discovery.hosts.firstOrNull { it.hostId == selectedHostId }
}

class AppController(
    private val context: Context,
    private val store: PairingStore,
) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val discoveryClient = RelayDiscoveryClient()
    private val quickSwitchStore = QuickSwitchStore(context)
    private val rpcLock = Mutex()

    private val _uiState = MutableStateFlow(AppUiState())
    val uiState: StateFlow<AppUiState> = _uiState.asStateFlow()

    @Volatile private var inForeground: Boolean = true
    @Volatile private var lastSnapshotEtag: String? = null
    @Volatile private var lastPaneEtag: String? = null
    @Volatile private var lastChatEtag: String? = null
    @Volatile private var paneIdleStreak: Int = 0
    private var activeRpc: HerdrRpcClient? = null
    private var snapshotPollJob: Job? = null
    private var panePollJob: Job? = null

    init {
        AppDiagnostics.init(context) {
            val s = _uiState.value
            org.json.JSONObject()
                .put("screen", s.screen.name)
                .put("inForeground", inForeground)
                .put("connectionState", s.discovery.connectionState.name)
                .put("relayName", s.discovery.relayName)
                .put("onlineHosts", s.discovery.hosts.size)
                .put("selectedHostId", s.selectedHostId ?: "")
                .put("activePaneId", s.paneViewer?.pane?.paneId ?: "")
                .put("diagHostId", PhoneReverseHostManager.hostId)
                .put("phoneUseEnabled", s.phoneUseEnabled)
                .put("phoneUseAccessibilityActive", PhoneUseAccessibilityService.isRunning())
                .put("lastDiscoveryError", s.discovery.error ?: "")
                .put("lastPaneError", s.paneViewer?.error ?: "")
        }

        val storeState = store.loadStore()
        val saved = storeState.activeProfile
        val diagEnabled = AppDiagnostics.isRemoteDiagEnabled(context)
        val phoneUseEnabled = PhoneUseStore.isEnabled(context)
        val phoneUseActive = PhoneUseAccessibilityService.isRunning()
        val preferChat = store.loadPreferChatMode()
        val cachedSnaps = quickSwitchStore.loadSnapshots()
        val recentTabs = quickSwitchStore.loadRecentTabs()
        val dockState = quickSwitchStore.loadDockState()
        _uiState.update {
            it.copy(
                profiles = storeState.profiles,
                activeProfileId = storeState.activeProfileId,
                config = saved,
                screen = if (saved.isValid) Screen.WORKSPACES else Screen.PAIRING,
                selectedHostId = saved.preferredHostId.ifBlank { null },
                remoteDiagEnabled = diagEnabled,
                phoneUseEnabled = phoneUseEnabled,
                phoneUseAccessibilityActive = phoneUseActive,
                diagHostId = PhoneReverseHostManager.hostId,
                preferChatMode = preferChat,
                cachedHostSnapshots = cachedSnaps,
                recentTabs = recentTabs,
                orbDockState = dockState,
            )
        }

        scope.launch {
            discoveryClient.state.collect { disc ->
                handleDiscoveryUpdate(disc)
            }
        }

        if (saved.isValid) {
            discoveryClient.connect(saved)
            PhoneRemoteControlService.sync(context)
            startSnapshotPolling()
        }
        checkForUpdates(silent = true)
    }

    fun setRemoteDiagEnabled(enabled: Boolean) {
        AppDiagnostics.setRemoteDiagEnabled(context, enabled)
        _uiState.update { it.copy(remoteDiagEnabled = enabled) }
        PhoneReverseHostManager.syncFromStore(context)
    }

    fun setPhoneUseEnabled(enabled: Boolean) {
        PhoneUseStore.setEnabled(context, enabled)
        _uiState.update {
            it.copy(
                phoneUseEnabled = enabled,
                phoneUseAccessibilityActive = PhoneUseAccessibilityService.isRunning(),
            )
        }
        PhoneRemoteControlService.sync(context)
    }

    fun refreshPhoneUseStatus() {
        val enabled = PhoneUseStore.isEnabled(context)
        val active = PhoneUseAccessibilityService.isRunning()
        _uiState.update {
            it.copy(
                phoneUseEnabled = enabled,
                phoneUseAccessibilityActive = active,
            )
        }
        PhoneRemoteControlService.sync(context)
    }

    fun onForegroundChanged(foreground: Boolean) {
        inForeground = foreground
        AppDiagnostics.info("LIFE", if (foreground) "app foreground" else "app background")
        if (!foreground) {
            stopPanePolling()
            stopSnapshotPolling()
            return
        }

        refreshPhoneUseStatus()
        val state = _uiState.value
        if (!state.config.isValid) return
        discoveryClient.reconnectNowIfNeeded("foreground")
        PhoneReverseHostManager.ensureConnectedNow()
        startSnapshotPolling()

        val viewer = state.paneViewer
        if (state.screen == Screen.PANE && viewer != null) {
            if (activeRpc?.isClosed == true) {
                closeActiveRpc()
            }
            if (viewer.mode == PaneReadMode.LIVE) {
                startPanePolling(viewer.host.hostId, viewer.pane.paneId)
            }
        } else if (state.selectedHostId != null) {
            refreshSnapshotNow()
        }
    }

    fun onNetworkChanged(event: String) {
        AppDiagnostics.info("NET", event)
        if (_uiState.value.config.isValid) {
            PhoneReverseHostManager.ensureConnectedNow()
        }
        if (!inForeground || !_uiState.value.config.isValid) return
        discoveryClient.reconnectNowIfNeeded(event, force = true)
        closeActiveRpc()
        val state = _uiState.value
        if (state.screen == Screen.PANE && state.paneViewer != null) {
            refreshPaneNow()
        } else if (state.selectedHostId != null) {
            refreshSnapshotNow()
        }
    }

    fun checkForUpdates(silent: Boolean = false) {
        val current = _uiState.value.updateState
        if (current is AndroidUpdateState.Checking || current is AndroidUpdateState.Downloading) return
        if (!silent) {
            _uiState.update { it.copy(updateState = AndroidUpdateState.Checking) }
        }
        scope.launch(Dispatchers.IO) {
            try {
                val info = AppUpdater.checkLatestRelease()
                _uiState.update {
                    it.copy(
                        updateState = when {
                            info != null -> AndroidUpdateState.Available(info)
                            silent -> it.updateState
                            else -> AndroidUpdateState.UpToDate
                        }
                    )
                }
            } catch (e: Exception) {
                if (!silent) {
                    _uiState.update {
                        it.copy(updateState = AndroidUpdateState.Error(e.message ?: "检查更新失败"))
                    }
                }
            }
        }
    }

    fun downloadAndInstallUpdate(context: Context, onNeedsPermission: () -> Unit) {
        val avail = _uiState.value.updateState as? AndroidUpdateState.Available ?: return
        val info = avail.info
        _uiState.update { it.copy(updateState = AndroidUpdateState.Downloading(info, null)) }
        scope.launch(Dispatchers.IO) {
            try {
                val apkFile = AppUpdater.downloadApk(context.applicationContext, info) { progress ->
                    _uiState.update { s ->
                        if (s.updateState is AndroidUpdateState.Downloading) {
                            s.copy(updateState = AndroidUpdateState.Downloading(info, progress))
                        } else s
                    }
                }
                scope.launch(Dispatchers.Main) {
                    try {
                        _uiState.update { it.copy(updateState = AndroidUpdateState.Available(info)) }
                        val launched = AppUpdater.launchInstall(context, apkFile)
                        if (!launched) {
                            onNeedsPermission()
                        }
                    } catch (e: Exception) {
                        _uiState.update {
                            it.copy(updateState = AndroidUpdateState.Error("拉起安装失败: ${e.message ?: "未知错误"}"))
                        }
                    }
                }
            } catch (e: Exception) {
                _uiState.update {
                    it.copy(updateState = AndroidUpdateState.Error(e.message ?: "下载更新失败"))
                }
            }
        }
    }

    fun applyConfig(newConfig: PairingConfig) {
        val cleaned = newConfig.copy(
            profileName = newConfig.profileName.trim().ifBlank { "默认" },
            relayUrl = newConfig.relayUrl.trim(),
            discoveryUrl = newConfig.discoveryUrl.trim(),
            discoveryToken = newConfig.discoveryToken.trim(),
            secret = newConfig.secret.trim(),
            tlsPin = newConfig.tlsPin.trim().lowercase(),
            preferredHostId = newConfig.preferredHostId.trim(),
        )
        val currentProfiles = _uiState.value.profiles.toMutableList()
        val idx = currentProfiles.indexOfFirst { it.id == cleaned.id }
        if (idx >= 0) {
            currentProfiles[idx] = cleaned
        } else {
            currentProfiles.add(cleaned)
        }
        val nextStore = ProfileStoreState(profiles = currentProfiles, activeProfileId = cleaned.id)
        store.saveStore(nextStore)
        activateProfileLocked(nextStore, goToWorkspaces = true)
    }

    fun importPairingConfig(parsed: PairingConfig) {
        val currentProfiles = _uiState.value.profiles.toMutableList()
        val active = _uiState.value.config
        val matchedIdx = when {
            parsed.profileName.isNotBlank() && parsed.profileName != "默认" ->
                currentProfiles.indexOfFirst { it.displayProfileName.equals(parsed.profileName, ignoreCase = true) }
            !active.isValid ->
                currentProfiles.indexOfFirst { it.id == active.id }
            else ->
                currentProfiles.indexOfFirst {
                    it.relayUrl == parsed.relayUrl && it.discoveryUrl == parsed.discoveryUrl
                }
        }
        val target = if (matchedIdx >= 0) {
            val existing = currentProfiles[matchedIdx]
            parsed.copy(
                id = existing.id,
                profileName = parsed.profileName.takeIf { it.isNotBlank() && it != "默认" } ?: existing.profileName,
            )
        } else {
            val defaultName = if (parsed.profileName.isBlank() || parsed.profileName == "默认") {
                if (parsed.usesDynamicDiscovery) "动态中继" else "配置 ${currentProfiles.size + 1}"
            } else {
                parsed.profileName
            }
            parsed.copy(profileName = defaultName)
        }
        applyConfig(target)
    }

    fun switchProfile(profileId: String) {
        val current = _uiState.value
        if (profileId == current.activeProfileId) return
        val target = current.profiles.firstOrNull { it.id == profileId } ?: return
        val nextStore = ProfileStoreState(profiles = current.profiles, activeProfileId = target.id)
        store.saveStore(nextStore)
        activateProfileLocked(nextStore, goToWorkspaces = target.isValid && current.screen != Screen.PAIRING)
    }

    fun createNewProfile(defaultName: String = "公司内网") {
        val current = _uiState.value
        val fresh = PairingConfig(profileName = defaultName)
        val nextList = current.profiles + fresh
        val nextStore = ProfileStoreState(profiles = nextList, activeProfileId = fresh.id)
        store.saveStore(nextStore)
        activateProfileLocked(nextStore, goToWorkspaces = false)
    }

    fun deleteProfile(profileId: String) {
        val current = _uiState.value
        if (current.profiles.size <= 1) {
            disconnectAndReset()
            return
        }
        val idx = current.profiles.indexOfFirst { it.id == profileId }
        if (idx < 0) return
        val remaining = current.profiles.filterNot { it.id == profileId }
        val nextActive = remaining[minOf(idx, remaining.lastIndex)]
        val nextStore = ProfileStoreState(profiles = remaining, activeProfileId = nextActive.id)
        store.saveStore(nextStore)
        activateProfileLocked(nextStore, goToWorkspaces = false)
    }

    private fun activateProfileLocked(nextStore: ProfileStoreState, goToWorkspaces: Boolean) {
        val active = nextStore.activeProfile
        EndpointResolver.invalidateAll()
        stopSnapshotPolling()
        stopPanePolling()
        closeActiveRpc()
        PhoneReverseHostManager.stop()
        discoveryClient.disconnect()

        _uiState.update {
            it.copy(
                profiles = nextStore.profiles,
                activeProfileId = nextStore.activeProfileId,
                config = active,
                screen = if (goToWorkspaces && active.isValid) Screen.WORKSPACES else if (!active.isValid) Screen.PAIRING else it.screen,
                selectedHostId = active.preferredHostId.ifBlank { null },
                snapshot = null,
                snapshotError = null,
                snapshotLoading = false,
                paneViewer = null,
            )
        }
        if (active.isValid) {
            discoveryClient.connect(active)
            PhoneRemoteControlService.sync(context)
            startSnapshotPolling()
        } else {
            PhoneRemoteControlService.sync(context)
        }
    }

    fun openPairingScreen() {
        stopPanePolling()
        refreshPhoneUseStatus()
        _uiState.update { it.copy(screen = Screen.PAIRING) }
    }

    fun closePairingScreenIfConfigured() {
        if (_uiState.value.config.isValid) {
            _uiState.update { it.copy(screen = Screen.WORKSPACES) }
        }
    }

    fun disconnectAndReset() {
        EndpointResolver.invalidateAll()
        store.clear()
        stopSnapshotPolling()
        stopPanePolling()
        closeActiveRpc()
        PhoneReverseHostManager.stop()
        PhoneRemoteControlService.sync(context)
        discoveryClient.disconnect()
        val fresh = PairingConfig()
        _uiState.value = AppUiState(
            screen = Screen.PAIRING,
            profiles = listOf(fresh),
            activeProfileId = fresh.id,
            config = fresh,
            remoteDiagEnabled = _uiState.value.remoteDiagEnabled,
            phoneUseEnabled = PhoneUseStore.isEnabled(context),
            phoneUseAccessibilityActive = PhoneUseAccessibilityService.isRunning(),
            diagHostId = PhoneReverseHostManager.hostId,
        )
    }

    fun selectHost(host: RemoteHost) {
        if (!host.isHerdrTunnel) return
        if (_uiState.value.selectedHostId == host.hostId && _uiState.value.snapshot != null) {
            lastSnapshotEtag = null
            refreshSnapshotNow()
            return
        }
        lastSnapshotEtag = null
        closeActiveRpc()
        _uiState.update {
            it.copy(
                selectedHostId = host.hostId,
                snapshot = null,
                snapshotError = null,
                snapshotLoading = true,
            )
        }
        refreshSnapshotNow()
    }

    fun refreshSnapshotNow() {
        val hostId = _uiState.value.selectedHostId ?: return
        scope.launch(Dispatchers.IO) {
            loadSnapshot(hostId, showSpinner = true)
        }
    }

    fun createWorkspace(label: String, cwd: String, openAfterCreate: Boolean = true) {
        val hostId = _uiState.value.selectedHostId ?: return
        scope.launch(Dispatchers.IO) {
            try {
                val rpc = getOrCreateRpc(hostId)
                val createdRef = rpc.createWorkspace(label = label, cwd = cwd)
                val snap = rpc.snapshot()
                _uiState.update {
                    it.copy(snapshot = snap, snapshotLoading = false, snapshotError = null)
                }
                if (openAfterCreate) {
                    val target = snap.workspaces.flatMap { it.panes }
                        .firstOrNull { it.paneId == createdRef || (createdRef != null && it.tabId == createdRef) }
                        ?: snap.workspaces.lastOrNull()?.panes?.lastOrNull()
                    if (target != null) {
                        scope.launch(Dispatchers.Main) { openPane(target) }
                    }
                }
            } catch (e: Exception) {
                resetRpcIfBroken(hostId)
                _uiState.update { it.copy(snapshotError = "新建工作区失败: ${e.message ?: "未知错误"}") }
            }
        }
    }

    fun renameWorkspace(workspaceId: String, newLabel: String) {
        val cleaned = newLabel.trim()
        if (cleaned.isEmpty()) return
        val hostId = _uiState.value.selectedHostId ?: return
        scope.launch(Dispatchers.IO) {
            try {
                val rpc = getOrCreateRpc(hostId)
                rpc.renameWorkspace(workspaceId, cleaned)
                loadSnapshot(hostId, showSpinner = false)
            } catch (e: Exception) {
                resetRpcIfBroken(hostId)
                _uiState.update { it.copy(snapshotError = "重命名工作区失败: ${e.message ?: "未知错误"}") }
            }
        }
    }

    fun createTab(workspaceId: String, label: String, cwd: String, openAfterCreate: Boolean = true) {
        val hostId = _uiState.value.selectedHostId ?: return
        val existingPaneIds = _uiState.value.snapshot?.workspaces
            ?.flatMap { it.panes }?.map { it.paneId }?.toSet().orEmpty()
        scope.launch(Dispatchers.IO) {
            try {
                val rpc = getOrCreateRpc(hostId)
                val createdRef = rpc.createTab(workspaceId = workspaceId, label = label, cwd = cwd)
                val snap = rpc.snapshot()
                _uiState.update {
                    it.copy(snapshot = snap, snapshotLoading = false, snapshotError = null)
                }
                if (openAfterCreate) {
                    val wsPanes = snap.workspaces.firstOrNull { it.workspaceId == workspaceId }?.panes.orEmpty()
                    val target = wsPanes.firstOrNull { it.paneId == createdRef || (createdRef != null && it.tabId == createdRef) }
                        ?: wsPanes.firstOrNull { it.paneId !in existingPaneIds }
                        ?: wsPanes.lastOrNull()
                    if (target != null) {
                        scope.launch(Dispatchers.Main) { openPane(target) }
                    }
                }
            } catch (e: Exception) {
                resetRpcIfBroken(hostId)
                _uiState.update { it.copy(snapshotError = "新建 Tab 失败: ${e.message ?: "未知错误"}") }
            }
        }
    }

    fun renameTab(pane: HerdrPane, newLabel: String) {
        val cleaned = newLabel.trim()
        if (cleaned.isEmpty()) return
        val hostId = _uiState.value.paneViewer?.host?.hostId ?: _uiState.value.selectedHostId ?: return
        scope.launch(Dispatchers.IO) {
            try {
                val rpc = getOrCreateRpc(hostId)
                rpc.renameTabOrPane(pane.tabId, pane.paneId, cleaned)
                _uiState.update { state ->
                    val updatedViewer = state.paneViewer?.let { v ->
                        if (v.pane.paneId == pane.paneId || (pane.tabId != null && v.pane.tabId == pane.tabId)) {
                            v.copy(pane = v.pane.copy(title = cleaned))
                        } else v
                    }
                    state.copy(paneViewer = updatedViewer)
                }
                loadSnapshot(hostId, showSpinner = false)
            } catch (e: Exception) {
                resetRpcIfBroken(hostId)
                _uiState.update { state ->
                    val err = "重命名 Tab 失败: ${e.message ?: "未知错误"}"
                    state.copy(
                        snapshotError = err,
                        paneViewer = state.paneViewer?.copy(error = err),
                    )
                }
            }
        }
    }

    fun closeWorkspace(workspaceId: String) {
        val hostId = _uiState.value.selectedHostId ?: return
        scope.launch(Dispatchers.IO) {
            try {
                val rpc = getOrCreateRpc(hostId)
                rpc.closeWorkspace(workspaceId)
                lastSnapshotEtag = null
                loadSnapshot(hostId, showSpinner = false)
            } catch (e: Exception) {
                resetRpcIfBroken(hostId)
                _uiState.update { it.copy(snapshotError = "删除工作区失败: ${e.message ?: "未知错误"}") }
            }
        }
    }

    fun closeTab(pane: HerdrPane) {
        val hostId = _uiState.value.selectedHostId ?: return
        scope.launch(Dispatchers.IO) {
            try {
                val rpc = getOrCreateRpc(hostId)
                rpc.closeTabOrPane(pane.tabId, pane.paneId)
                lastSnapshotEtag = null
                loadSnapshot(hostId, showSpinner = false)
            } catch (e: Exception) {
                resetRpcIfBroken(hostId)
                _uiState.update { it.copy(snapshotError = "删除 Tab 失败: ${e.message ?: "未知错误"}") }
            }
        }
    }

    private fun isChatCapablePane(pane: HerdrPane): Boolean {
        val agent = pane.agent?.trim()?.lowercase().orEmpty()
        return agent in setOf("agy", "antigravity", "antigravity-cli", "codex")
    }

    fun openPane(pane: HerdrPane) {
        val state = _uiState.value
        val host = state.selectedHost ?: return
        val queued = state.queuedSharedImages
        val openInChat = state.preferChatMode && isChatCapablePane(pane)
        lastPaneEtag = null
        lastChatEtag = null
        paneIdleStreak = 0
        recordRecentTab(state.config, host, pane)
        _uiState.update {
            it.copy(
                screen = Screen.PANE,
                lastOpenedPaneId = pane.paneId,
                queuedSharedImages = emptyList(),
                paneViewer = PaneViewerState(
                    host = host,
                    pane = pane,
                    mode = PaneReadMode.LIVE,
                    historyLines = 200,
                    loading = !openInChat,
                    chatMode = openInChat,
                    chatLoading = openInChat,
                ),
            )
        }
        startPanePolling(host.hostId, pane.paneId)
        refreshPaneWidthStatus(host.hostId, pane.paneId)
        if (queued.isNotEmpty()) {
            queued.forEach { encoded ->
                uploadEncodedImageToCurrentPane(host.hostId, encoded)
            }
        }
    }

    fun updateOrbDockState(dockState: OrbDockState) {
        quickSwitchStore.saveDockState(dockState)
        _uiState.update { it.copy(orbDockState = dockState) }
    }

    /**
     * Refreshes another environment's live Host -> Workspace -> Tab catalog in the
     * background without disconnecting the currently active profile or Tab.
     */
    fun refreshProfilePreview(profileId: String, force: Boolean = false) {
        val state = _uiState.value
        if (profileId == state.activeProfileId) {
            if (force && state.selectedHostId != null) {
                scope.launch(Dispatchers.IO) {
                    loadSnapshot(state.selectedHostId, showSpinner = false)
                }
            }
            return
        }
        val targetProfile = state.profiles.firstOrNull { it.id == profileId } ?: return
        if (!targetProfile.isValid) return
        if (profileId in state.previewingProfileIds) return

        val newestCached = state.cachedHostSnapshots.values
            .filter { it.profileId == profileId }
            .maxOfOrNull { it.updatedAtMs } ?: 0L
        if (!force && newestCached > 0L && (System.currentTimeMillis() - newestCached) < 20_000L) {
            return
        }

        _uiState.update { it.copy(previewingProfileIds = it.previewingProfileIds + profileId) }
        scope.launch(Dispatchers.IO) {
            try {
                val hosts = RelayDiscoveryClient.fetchHostsOnce(targetProfile, timeoutMs = 5_000L)
                if (hosts.isNotEmpty()) {
                    pruneOfflineHostsForProfile(profileId, hosts.map { it.hostId }.toSet())
                }
                for (host in hosts.take(3)) {
                    val tunnel = HerdrTunnelClient(config = targetProfile, hostId = host.hostId)
                    val rpc = HerdrRpcClient(tunnel)
                    try {
                        val snap = rpc.snapshot()
                        cacheHostSnapshot(profileId, host.hostId, host.name, snap)
                    } catch (_: Exception) {
                        // Ignore unreachable host during background preview
                    } finally {
                        rpc.close()
                    }
                }
            } catch (_: Exception) {
                // Keep cached entries on transient network errors
            } finally {
                _uiState.update { it.copy(previewingProfileIds = it.previewingProfileIds - profileId) }
            }
        }
    }

    /**
     * Jumps directly from any screen/tab into any Workspace Tab across any environment
     * (Profile + Host + Pane) without stepping back through the Workspaces screen.
     */
    fun jumpToTab(
        profileId: String,
        hostId: String,
        hostName: String,
        pane: HerdrPane,
    ) {
        val state = _uiState.value
        val targetHost = RemoteHost(hostId = hostId, name = hostName.ifBlank { hostId })
        val openInChat = state.preferChatMode && isChatCapablePane(pane)

        // Case 1: Same profile & same host -> instant jump
        if (profileId == state.activeProfileId && hostId == state.selectedHostId) {
            val freshPane = state.snapshot?.workspaces
                ?.flatMap { it.panes }
                ?.firstOrNull { it.paneId == pane.paneId }
                ?: pane
            if (state.selectedHost != null) {
                openPane(freshPane)
                return
            }
        }

        val targetProfile = state.profiles.firstOrNull { it.id == profileId } ?: return
        if (!targetProfile.isValid) return

        val switchingProfile = profileId != state.activeProfileId
        lastPaneEtag = null
        lastChatEtag = null
        lastSnapshotEtag = null
        paneIdleStreak = 0
        stopPanePolling()
        closeActiveRpc()

        val cachedSnap = state.cachedHostSnapshots[CachedHostSnapshot.keyOf(profileId, hostId)]
            ?.let { HerdrSnapshot(protocol = 1, workspaces = it.workspaces) }

        if (switchingProfile) {
            EndpointResolver.invalidateAll()
            stopSnapshotPolling()
            PhoneReverseHostManager.stop()
            discoveryClient.disconnect()
            val nextStore = ProfileStoreState(profiles = state.profiles, activeProfileId = targetProfile.id)
            store.saveStore(nextStore)
        }

        recordRecentTab(targetProfile, targetHost, pane)

        _uiState.update { s ->
            s.copy(
                activeProfileId = targetProfile.id,
                config = targetProfile,
                screen = Screen.PANE,
                selectedHostId = hostId,
                snapshot = if (switchingProfile) cachedSnap else (cachedSnap ?: s.snapshot),
                snapshotError = null,
                snapshotLoading = false,
                lastOpenedPaneId = pane.paneId,
                queuedSharedImages = emptyList(),
                paneViewer = PaneViewerState(
                    host = targetHost,
                    pane = pane,
                    mode = PaneReadMode.LIVE,
                    historyLines = 200,
                    loading = !openInChat,
                    chatMode = openInChat,
                    chatLoading = openInChat,
                ),
            )
        }

        if (switchingProfile) {
            discoveryClient.connect(targetProfile)
            PhoneRemoteControlService.sync(context)
            startSnapshotPolling()
        }

        startPanePolling(hostId, pane.paneId)
        refreshPaneWidthStatus(hostId, pane.paneId)
        scope.launch(Dispatchers.IO) {
            loadSnapshot(hostId, showSpinner = false)
        }
    }

    private fun recordRecentTab(profile: PairingConfig, host: RemoteHost, pane: HerdrPane) {
        val entry = RecentTabEntry(
            profileId = profile.id,
            profileName = profile.displayProfileName,
            hostId = host.hostId,
            hostName = host.name,
            workspaceId = pane.workspaceId,
            workspaceLabel = pane.workspaceLabel,
            paneId = pane.paneId,
            tabId = pane.tabId,
            title = pane.displayTitle,
            agent = pane.agent,
            lastOpenedMs = System.currentTimeMillis(),
        )
        val updated = (listOf(entry) + _uiState.value.recentTabs.filterNot { it.identityKey == entry.identityKey })
            .take(6)
        quickSwitchStore.saveRecentTabs(updated)
        _uiState.update { it.copy(recentTabs = updated) }
    }

    private fun cacheHostSnapshot(
        profileId: String,
        hostId: String,
        hostName: String,
        snap: HerdrSnapshot,
    ) {
        val entry = CachedHostSnapshot(
            profileId = profileId,
            hostId = hostId,
            hostName = hostName.ifBlank { hostId },
            updatedAtMs = System.currentTimeMillis(),
            workspaces = snap.workspaces,
        )
        val updated = LinkedHashMap(_uiState.value.cachedHostSnapshots)
        updated[entry.key] = entry
        quickSwitchStore.saveSnapshots(updated)
        _uiState.update { it.copy(cachedHostSnapshots = updated) }
    }

    private fun pruneOfflineHostsForProfile(profileId: String, onlineHostIds: Set<String>) {
        val current = _uiState.value.cachedHostSnapshots
        val staleKeys = current.entries
            .filter { (_, snap) -> snap.profileId == profileId && snap.hostId !in onlineHostIds }
            .map { it.key }
        if (staleKeys.isEmpty()) return
        val updated = LinkedHashMap(current)
        for (k in staleKeys) updated.remove(k)
        quickSwitchStore.saveSnapshots(updated)
        _uiState.update { it.copy(cachedHostSnapshots = updated) }
    }

    fun closePane() {
        val hostId = _uiState.value.selectedHostId
        stopPanePolling()
        _uiState.update {
            it.copy(
                screen = Screen.WORKSPACES,
                paneViewer = null,
            )
        }
        // Silent ETag refresh so returning to Workspaces never flickers or resets scroll position.
        if (hostId != null) {
            scope.launch(Dispatchers.IO) {
                loadSnapshot(hostId, showSpinner = false)
            }
        }
    }

    fun clearQueuedSharedImages() {
        _uiState.update { it.copy(queuedSharedImages = emptyList()) }
    }

    fun toggleCompactMobile() {
        lastPaneEtag = null
        paneIdleStreak = 0
        _uiState.update { state ->
            val v = state.paneViewer ?: return@update state
            state.copy(paneViewer = v.copy(compactMobile = !v.compactMobile))
        }
        refreshPaneNow()
    }

    fun toggleChatMode() {
        val viewer = _uiState.value.paneViewer ?: return
        val nextChat = !viewer.chatMode
        // Persist global chat preference whenever toggled on a chat-capable pane (or turning chat on).
        if (nextChat || isChatCapablePane(viewer.pane)) {
            store.savePreferChatMode(nextChat)
        }
        lastPaneEtag = null
        lastChatEtag = null
        paneIdleStreak = 0
        _uiState.update { state ->
            val v = state.paneViewer ?: return@update state
            state.copy(
                preferChatMode = if (nextChat || isChatCapablePane(v.pane)) nextChat else state.preferChatMode,
                paneViewer = v.copy(
                    chatMode = nextChat,
                    chatLoading = nextChat && v.chatSnapshot == null,
                    error = null,
                )
            )
        }
        if (nextChat) {
            if (panePollJob == null || !panePollJob!!.isActive) {
                startPanePolling(viewer.host.hostId, viewer.pane.paneId)
            } else {
                refreshPaneNow()
            }
        } else {
            refreshPaneNow()
        }
    }

    fun loadMoreChatMessages() {
        val viewer = _uiState.value.paneViewer ?: return
        val nextLimit = when {
            viewer.chatLimit < 60 -> 60
            viewer.chatLimit < 120 -> 120
            viewer.chatLimit < 200 -> 200
            else -> 200
        }
        lastChatEtag = null
        _uiState.update { state ->
            val v = state.paneViewer ?: return@update state
            state.copy(paneViewer = v.copy(chatLimit = nextLimit, chatLoading = true))
        }
        refreshPaneNow()
    }

    fun toggleMobileWidth(targetCols: Int) {
        val viewer = _uiState.value.paneViewer ?: return
        if (viewer.mobileWidthUpdating) return
        val hostId = viewer.host.hostId
        val paneId = viewer.pane.paneId
        val enableMobile = !viewer.mobileWidthActive

        _uiState.update { state ->
            val v = state.paneViewer ?: return@update state
            if (v.pane.paneId != paneId) state
            else state.copy(paneViewer = v.copy(mobileWidthUpdating = true, error = null))
        }

        scope.launch(Dispatchers.IO) {
            try {
                val rpc = getOrCreateRpc(hostId)
                val status = if (enableMobile) {
                    rpc.setPaneWidth(paneId, targetCols.coerceIn(40, 68))
                } else {
                    rpc.restorePaneWidth(paneId)
                }
                lastPaneEtag = null
                paneIdleStreak = 0
                _uiState.update { state ->
                    val v = state.paneViewer ?: return@update state
                    if (v.pane.paneId != paneId) state
                    else state.copy(
                        paneViewer = v.copy(
                            mobileWidthActive = status.mobileActive,
                            mobileWidthCols = status.cols.takeIf { it > 0 },
                            desktopCols = status.desktopCols.takeIf { it > 0 },
                            mobileWidthUpdating = false,
                            error = null,
                        )
                    )
                }
                // Give the TUI a moment to process SIGWINCH and redraw, then refresh twice.
                delay(180)
                refreshPaneNow()
                delay(420)
                lastPaneEtag = null
                refreshPaneNow()
            } catch (e: Exception) {
                val rawMsg = e.message ?: "未知错误"
                val friendly = if (rawMsg.contains("unsupported tunnel target", ignoreCase = true)) {
                    "Mac 端版本较旧，请先将 Mac 版更新至 v0.10.6+"
                } else {
                    "切换手机宽度失败: $rawMsg"
                }
                _uiState.update { state ->
                    val v = state.paneViewer ?: return@update state
                    if (v.pane.paneId != paneId) state
                    else state.copy(paneViewer = v.copy(mobileWidthUpdating = false, error = friendly))
                }
            }
        }
    }

    private fun refreshPaneWidthStatus(hostId: String, paneId: String) {
        scope.launch(Dispatchers.IO) {
            runCatching {
                val rpc = getOrCreateRpc(hostId)
                val status = rpc.getPaneWidthStatus(paneId)
                _uiState.update { state ->
                    val v = state.paneViewer ?: return@update state
                    if (v.pane.paneId != paneId) state
                    else state.copy(
                        paneViewer = v.copy(
                            mobileWidthActive = status.mobileActive,
                            mobileWidthCols = status.cols.takeIf { it > 0 },
                            desktopCols = status.desktopCols.takeIf { it > 0 },
                        )
                    )
                }
            }
        }
    }

    fun togglePaneMode() {
        val viewer = _uiState.value.paneViewer ?: return
        lastPaneEtag = null
        paneIdleStreak = 0
        val nextMode = if (viewer.mode == PaneReadMode.LIVE) PaneReadMode.HISTORY else PaneReadMode.LIVE
        val nextLines = if (nextMode == PaneReadMode.HISTORY) maxOf(viewer.historyLines, 800) else 200
        _uiState.update {
            it.copy(
                paneViewer = viewer.copy(
                    mode = nextMode,
                    historyLines = nextLines,
                    loading = true,
                    error = null,
                )
            )
        }
        if (nextMode == PaneReadMode.HISTORY) {
            stopPanePolling()
            scope.launch(Dispatchers.IO) {
                fetchPaneOnce(viewer.host.hostId, viewer.pane.paneId, PaneReadMode.HISTORY, nextLines)
            }
        } else {
            startPanePolling(viewer.host.hostId, viewer.pane.paneId)
        }
    }

    fun loadMoreHistory() {
        val viewer = _uiState.value.paneViewer ?: return
        lastPaneEtag = null
        val nextLines = when {
            viewer.historyLines < 800 -> 800
            viewer.historyLines < 1600 -> 1600
            else -> 3000
        }
        _uiState.update {
            it.copy(
                paneViewer = viewer.copy(
                    mode = PaneReadMode.HISTORY,
                    historyLines = nextLines,
                    loading = true,
                    error = null,
                )
            )
        }
        stopPanePolling()
        scope.launch(Dispatchers.IO) {
            fetchPaneOnce(viewer.host.hostId, viewer.pane.paneId, PaneReadMode.HISTORY, nextLines)
        }
    }

    fun refreshPaneNow() {
        val viewer = _uiState.value.paneViewer ?: return
        lastPaneEtag = null
        lastChatEtag = null
        paneIdleStreak = 0
        scope.launch(Dispatchers.IO) {
            if (viewer.chatMode) {
                fetchAgentChatOnce(viewer.host.hostId, viewer.pane.paneId, viewer.chatLimit)
            } else {
                fetchPaneOnce(viewer.host.hostId, viewer.pane.paneId, viewer.mode, viewer.historyLines)
            }
        }
    }

    fun toggleWrapLines() {
        _uiState.update { state ->
            val v = state.paneViewer ?: return@update state
            state.copy(paneViewer = v.copy(wrapLines = !v.wrapLines))
        }
    }

    fun adjustFontSize(delta: Float) {
        _uiState.update { state ->
            val v = state.paneViewer ?: return@update state
            val next = (v.fontSizeSp + delta).coerceIn(9.5f, 20f)
            state.copy(paneViewer = v.copy(fontSizeSp = next))
        }
    }

    /**
     * Accepts image URIs from any Android channel:
     * 1. Gallery / Photo Picker
     * 2. System Share Sheet (ACTION_SEND / ACTION_SEND_MULTIPLE)
     * 3. Clipboard paste button
     * 4. IME / Keyboard ReceiveContent paste
     */
    fun attachImageUris(context: Context, uris: List<Uri>) {
        if (uris.isEmpty()) return
        val resolver = context.applicationContext.contentResolver
        scope.launch(Dispatchers.IO) {
            val encodedList = uris.take(5).mapNotNull { uri ->
                runCatching { ImageEncoder.encode(resolver, uri) }
                    .onFailure { err ->
                        _uiState.update { s ->
                            s.paneViewer?.let {
                                s.copy(paneViewer = it.copy(error = "读取图片失败: ${err.message}"))
                            } ?: s
                        }
                    }
                    .getOrNull()
            }
            if (encodedList.isEmpty()) return@launch

            val viewer = _uiState.value.paneViewer
            if (viewer != null && _uiState.value.screen == Screen.PANE) {
                encodedList.forEach { encoded ->
                    uploadEncodedImageToCurrentPane(viewer.host.hostId, encoded)
                }
            } else {
                _uiState.update { s ->
                    s.copy(queuedSharedImages = (s.queuedSharedImages + encodedList).take(5))
                }
            }
        }
    }

    fun removeAttachment(attachmentId: String) {
        _uiState.update { s ->
            val v = s.paneViewer ?: return@update s
            s.copy(paneViewer = v.copy(attachments = v.attachments.filterNot { it.id == attachmentId }))
        }
    }

    fun retryAttachment(attachmentId: String) {
        val viewer = _uiState.value.paneViewer ?: return
        val att = viewer.attachments.firstOrNull { it.id == attachmentId } ?: return
        val encoded = att.encoded ?: return
        _uiState.update { s ->
            val v = s.paneViewer ?: return@update s
            s.copy(
                paneViewer = v.copy(
                    attachments = v.attachments.map {
                        if (it.id == attachmentId) it.copy(status = AttachmentStatus.UPLOADING, error = null) else it
                    },
                    error = null,
                )
            )
        }
        runAttachmentUpload(viewer.host.hostId, attachmentId, encoded)
    }

    fun downloadRemoteFile(context: Context, remotePath: String) {
        val viewer = _uiState.value.paneViewer ?: return
        val cleaned = remotePath.trim()
        if (cleaned.isEmpty()) return
        val current = viewer.downloads[cleaned]
        if (current is RemoteDownloadState.Downloading) return

        val hostId = viewer.host.hostId
        val activeCfg = _uiState.value.config
        _uiState.update { s ->
            val v = s.paneViewer ?: return@update s
            s.copy(
                paneViewer = v.copy(
                    downloads = v.downloads + (cleaned to RemoteDownloadState.Downloading(null))
                )
            )
        }

        scope.launch(Dispatchers.IO) {
            var lastErr: Exception? = null
            val tmpFile = java.io.File(context.cacheDir, "dl-${UUID.randomUUID().toString().take(8)}.tmp")
            for (attempt in 0..1) {
                // Dedicated tunnel with ping disabled prevents both live pane polling and
                // OkHttp's 20s ping-pong watchdog from killing slow large-file downloads at 40s.
                val dlTunnel = HerdrTunnelClient(config = activeCfg, hostId = hostId, enablePing = false)
                try {
                    val meta = dlTunnel.downloadFile(cleaned, tmpFile, timeoutMs = 180_000L) { received, total ->
                        val p = if (total > 0) (received.toFloat() / total.toFloat()).coerceIn(0f, 1f) else null
                        _uiState.update { s ->
                            val v = s.paneViewer ?: return@update s
                            s.copy(
                                paneViewer = v.copy(
                                    downloads = v.downloads + (cleaned to RemoteDownloadState.Downloading(p))
                                )
                            )
                        }
                    }
                    val saved = FileDownloader.publishToDownloads(context, tmpFile, meta.name, meta.mime)
                    _uiState.update { s ->
                        val v = s.paneViewer ?: return@update s
                        s.copy(
                            paneViewer = v.copy(
                                downloads = v.downloads + (cleaned to RemoteDownloadState.Done(saved))
                            )
                        )
                    }
                    return@launch
                } catch (e: Exception) {
                    lastErr = e
                    tmpFile.delete()
                    if (attempt == 0) delay(500)
                } finally {
                    dlTunnel.close()
                }
            }
            _uiState.update { s ->
                val v = s.paneViewer ?: return@update s
                s.copy(
                    paneViewer = v.copy(
                        downloads = v.downloads + (cleaned to RemoteDownloadState.Failed(lastErr?.message ?: "下载失败"))
                    )
                )
            }
        }
    }

    private fun uploadEncodedImageToCurrentPane(hostId: String, encoded: EncodedImage) {
        val pending = PendingAttachment(
            displayName = encoded.displayName,
            thumbnail = encoded.thumbnail,
            status = AttachmentStatus.UPLOADING,
            encoded = encoded,
        )
        _uiState.update { s ->
            val v = s.paneViewer ?: return@update s
            s.copy(paneViewer = v.copy(attachments = (v.attachments + pending).takeLast(6), error = null))
        }
        runAttachmentUpload(hostId, pending.id, encoded)
    }

    private fun runAttachmentUpload(hostId: String, attachmentId: String, encoded: EncodedImage) {
        scope.launch(Dispatchers.IO) {
            var lastError: Exception? = null
            for (attempt in 0..1) {
                try {
                    val rpc = getOrCreateRpc(hostId)
                    val remotePath = rpc.uploadImage(encoded.bytes, encoded.mime, encoded.displayName)
                    _uiState.update { s ->
                        val v = s.paneViewer ?: return@update s
                        s.copy(
                            paneViewer = v.copy(
                                attachments = v.attachments.map { att ->
                                    if (att.id == attachmentId) {
                                        att.copy(
                                            status = AttachmentStatus.READY,
                                            remotePath = remotePath,
                                            error = null,
                                            encoded = null,
                                        )
                                    } else {
                                        att
                                    }
                                }
                            )
                        )
                    }
                    return@launch
                } catch (e: Exception) {
                    lastError = e
                    resetRpcIfBroken(hostId)
                    if (attempt == 0) {
                        delay(450)
                    }
                }
            }

            _uiState.update { s ->
                val v = s.paneViewer ?: return@update s
                s.copy(
                    paneViewer = v.copy(
                        attachments = v.attachments.map { att ->
                            if (att.id == attachmentId) {
                                att.copy(
                                    status = AttachmentStatus.FAILED,
                                    error = lastError?.message ?: "上传失败",
                                )
                            } else {
                                att
                            }
                        },
                        error = "图片上传失败（点红色缩略图可重试）: ${lastError?.message ?: "隧道断开"}",
                    )
                )
            }
        }
    }

    fun sendComposerMessage(text: String, pressEnter: Boolean = true) {
        val viewer = _uiState.value.paneViewer ?: return
        val readyAttachments = viewer.attachments.filter { it.status == AttachmentStatus.READY && !it.remotePath.isNullOrBlank() }
        val uploadingCount = viewer.attachments.count { it.status == AttachmentStatus.UPLOADING }
        if (uploadingCount > 0) {
            _uiState.update { s ->
                s.paneViewer?.let { s.copy(paneViewer = it.copy(error = "还有 $uploadingCount 张图片正在上传，请稍候 1 秒")) } ?: s
            }
            return
        }

        val pathsPart = readyAttachments.mapNotNull { it.remotePath }.joinToString(" ")
        val finalPayload = when {
            pathsPart.isNotEmpty() && text.isNotBlank() -> "$pathsPart $text"
            pathsPart.isNotEmpty() -> pathsPart
            else -> text
        }

        val sentIds = readyAttachments.map { it.id }.toSet()
        scope.launch(Dispatchers.IO) {
            _uiState.update { s ->
                s.paneViewer?.let {
                    s.copy(
                        paneViewer = it.copy(
                            sending = true,
                            error = null,
                            attachments = it.attachments.filterNot { att -> att.id in sentIds },
                        )
                    )
                } ?: s
            }
            try {
                val rpc = getOrCreateRpc(viewer.host.hostId)
                if (viewer.chatMode && finalPayload.isNotBlank()) {
                    _uiState.update { s ->
                        s.paneViewer?.let { s.copy(paneViewer = it.copy(pendingChatMessage = finalPayload)) } ?: s
                    }
                }
                rpc.sendText(viewer.pane.paneId, finalPayload, pressEnter)
                paneIdleStreak = 0
                lastChatEtag = null
                delay(200)
                if (_uiState.value.paneViewer?.chatMode == true) {
                    val limit = _uiState.value.paneViewer?.chatLimit ?: 24
                    fetchAgentChatOnce(viewer.host.hostId, viewer.pane.paneId, limit)
                } else {
                    fetchPaneOnce(viewer.host.hostId, viewer.pane.paneId, viewer.mode, viewer.historyLines)
                }
            } catch (e: Exception) {
                resetRpcIfBroken(viewer.host.hostId)
                _uiState.update { s ->
                    s.paneViewer?.let {
                        s.copy(paneViewer = it.copy(error = e.message ?: "发送失败", pendingChatMessage = null))
                    } ?: s
                }
            } finally {
                _uiState.update { s ->
                    s.paneViewer?.let { s.copy(paneViewer = it.copy(sending = false)) } ?: s
                }
            }
        }
    }

    fun sendKeys(vararg keys: String) {
        val viewer = _uiState.value.paneViewer ?: return
        scope.launch(Dispatchers.IO) {
            _uiState.update { s ->
                s.paneViewer?.let { s.copy(paneViewer = it.copy(sending = true, error = null)) } ?: s
            }
            try {
                val rpc = getOrCreateRpc(viewer.host.hostId)
                rpc.sendKeys(viewer.pane.paneId, *keys)
                paneIdleStreak = 0
                delay(120)
                fetchPaneOnce(viewer.host.hostId, viewer.pane.paneId, viewer.mode, viewer.historyLines)
            } catch (e: Exception) {
                resetRpcIfBroken(viewer.host.hostId)
                _uiState.update { s ->
                    s.paneViewer?.let { s.copy(paneViewer = it.copy(error = e.message ?: "发送按键失败")) } ?: s
                }
            } finally {
                _uiState.update { s ->
                    s.paneViewer?.let { s.copy(paneViewer = it.copy(sending = false)) } ?: s
                }
            }
        }
    }

    fun destroy() {
        stopSnapshotPolling()
        stopPanePolling()
        closeActiveRpc()
        if (!PhoneUseStore.isEnabled(context)) {
            PhoneReverseHostManager.stop()
        }
        discoveryClient.close()
        scope.cancel()
    }

    private fun handleDiscoveryUpdate(disc: RelayDiscoveryState) {
        val prev = _uiState.value
        val herdrHosts = disc.hosts.filter { it.isHerdrTunnel }
        val currentStillOnline = prev.selectedHostId != null &&
            herdrHosts.any { it.hostId == prev.selectedHostId }

        val nextSelectedId = when {
            currentStillOnline -> prev.selectedHostId
            herdrHosts.isEmpty() && disc.connectionState != ConnectionState.CONNECTED -> prev.selectedHostId
            herdrHosts.isNotEmpty() -> {
                val pref = prev.config.preferredHostId
                herdrHosts.firstOrNull { it.hostId == pref }?.hostId ?: herdrHosts.first().hostId
            }
            else -> null
        }

        val hostChanged = nextSelectedId != prev.selectedHostId
        if (hostChanged) {
            closeActiveRpc()
        }

        _uiState.update {
            it.copy(
                discovery = disc,
                selectedHostId = nextSelectedId,
                snapshot = if (hostChanged) null else it.snapshot,
                snapshotError = if (hostChanged) null else it.snapshotError,
            )
        }

        if (disc.connectionState == ConnectionState.CONNECTED) {
            pruneOfflineHostsForProfile(prev.activeProfileId, herdrHosts.map { it.hostId }.toSet())
        }

        if (nextSelectedId != null && (hostChanged || prev.snapshot == null) && disc.connectionState == ConnectionState.CONNECTED) {
            scope.launch(Dispatchers.IO) {
                loadSnapshot(nextSelectedId, showSpinner = prev.snapshot == null)
            }
        }
    }

    private fun startSnapshotPolling() {
        snapshotPollJob?.cancel()
        snapshotPollJob = scope.launch(Dispatchers.IO) {
            while (isActive) {
                delay(8_000)
                val state = _uiState.value
                if (state.screen == Screen.WORKSPACES &&
                    state.discovery.connectionState == ConnectionState.CONNECTED &&
                    state.selectedHostId != null
                ) {
                    loadSnapshot(state.selectedHostId, showSpinner = false)
                }
            }
        }
    }

    private fun stopSnapshotPolling() {
        snapshotPollJob?.cancel()
        snapshotPollJob = null
    }

    private fun startPanePolling(hostId: String, paneId: String) {
        panePollJob?.cancel()
        paneIdleStreak = 0
        panePollJob = scope.launch(Dispatchers.IO) {
            while (isActive) {
                val viewer = _uiState.value.paneViewer
                val changed = if (viewer?.chatMode == true) {
                    fetchAgentChatOnce(hostId, paneId, viewer.chatLimit)
                } else {
                    val lines = viewer?.historyLines ?: 200
                    fetchPaneOnce(hostId, paneId, PaneReadMode.LIVE, lines)
                }
                if (changed) {
                    paneIdleStreak = 0
                } else {
                    paneIdleStreak = minOf(paneIdleStreak + 1, 100)
                }
                val isChat = viewer?.chatMode == true
                val intervalMs = when {
                    paneIdleStreak == 0 -> if (isChat) 850L else 650L
                    paneIdleStreak < 5 -> if (isChat) 1_400L else 1_100L
                    paneIdleStreak < 12 -> 2_200L
                    else -> 3_200L
                }
                delay(intervalMs)
            }
        }
    }

    private fun stopPanePolling() {
        panePollJob?.cancel()
        panePollJob = null
    }

    private suspend fun loadSnapshot(hostId: String, showSpinner: Boolean) {
        if (showSpinner) {
            lastSnapshotEtag = null
            _uiState.update { it.copy(snapshotLoading = true, snapshotError = null) }
        }
        try {
            val rpc = getOrCreateRpc(hostId)
            val smart = rpc.snapshotSmart(ifNoneMatch = if (showSpinner) null else lastSnapshotEtag)
            if (smart.etag != null) {
                lastSnapshotEtag = smart.etag
            }
            if (smart.notModified) {
                _uiState.update { s ->
                    if (s.selectedHostId != hostId) s else s.copy(snapshotLoading = false, snapshotError = null)
                }
                return
            }
            val snap = smart.snapshot ?: return
            val curState = _uiState.value
            val resolvedHostName = curState.discovery.hosts.firstOrNull { it.hostId == hostId }?.name
                ?: curState.paneViewer?.host?.takeIf { it.hostId == hostId }?.name
                ?: hostId
            cacheHostSnapshot(curState.activeProfileId, hostId, resolvedHostName, snap)
            _uiState.update { s ->
                if (s.selectedHostId != hostId) return@update s
                val updatedViewer = s.paneViewer?.let { v ->
                    val freshPane = snap.workspaces.flatMap { it.panes }
                        .firstOrNull { it.paneId == v.pane.paneId }
                    if (freshPane != null) v.copy(pane = freshPane) else v
                }
                s.copy(
                    snapshot = snap,
                    snapshotLoading = false,
                    snapshotError = null,
                    paneViewer = updatedViewer,
                )
            }
        } catch (e: Exception) {
            resetRpcIfBroken(hostId)
            _uiState.update { s ->
                if (s.selectedHostId != hostId) return@update s
                s.copy(
                    snapshotLoading = false,
                    snapshotError = e.message ?: "读取 Herdr 工作区失败",
                )
            }
        }
    }

    private suspend fun fetchAgentChatOnce(hostId: String, paneId: String, limit: Int): Boolean {
        try {
            val rpc = getOrCreateRpc(hostId)
            val smart = rpc.readAgentChat(paneId = paneId, limit = limit, ifNoneMatch = lastChatEtag)
            if (smart.etag != null) {
                lastChatEtag = smart.etag
            }
            if (smart.notModified) {
                _uiState.update { state ->
                    val v = state.paneViewer ?: return@update state
                    if (v.pane.paneId != paneId) state else state.copy(paneViewer = v.copy(chatLoading = false))
                }
                return false
            }
            val snap = smart.snapshot ?: return false
            val chatTextForPaths = buildString {
                for (msg in snap.messages.takeLast(10)) {
                    for (b in msg.blocks) {
                        if (b is dev.termbridge.herdr.herdr.AgentChatBlock.Text) {
                            append(b.text)
                            append('\n')
                        }
                    }
                }
            }
            val chatDetectedFiles = FilePathDetector.detect(chatTextForPaths)
            _uiState.update { state ->
                val v = state.paneViewer ?: return@update state
                if (v.pane.paneId != paneId) return@update state
                val pending = v.pendingChatMessage
                val observed = !pending.isNullOrBlank() && snap.messages.takeLast(4).any { msg ->
                    msg.role == "user" && msg.blocks.any { b ->
                        b is dev.termbridge.herdr.herdr.AgentChatBlock.Text &&
                            (b.text.contains(pending.trim()) || pending.trim().contains(b.text.trim()))
                    }
                }
                state.copy(
                    paneViewer = v.copy(
                        chatSnapshot = snap,
                        chatLoading = false,
                        detectedFiles = if (chatDetectedFiles.isNotEmpty()) chatDetectedFiles else v.detectedFiles,
                        pendingChatMessage = if (observed) null else pending,
                        error = null,
                    )
                )
            }
            return true
        } catch (e: Exception) {
            val raw = e.message ?: "读取对话记录失败"
            val friendly = if (raw.contains("unsupported tunnel target", ignoreCase = true)) {
                "Mac 端版本较旧，请先将 Mac 版更新至 v0.10.8+"
            } else {
                raw
            }
            _uiState.update { state ->
                val v = state.paneViewer ?: return@update state
                if (v.pane.paneId != paneId) return@update state
                state.copy(
                    paneViewer = v.copy(
                        chatLoading = false,
                        error = friendly,
                    )
                )
            }
            return false
        }
    }

    private suspend fun fetchPaneOnce(hostId: String, paneId: String, mode: PaneReadMode, lines: Int): Boolean {
        try {
            val rpc = getOrCreateRpc(hostId)
            // Keep full ANSI colors in live mode; gzip compresses ANSI codes to ~+0.5 KB
            // and unchanged screens still hit 51-byte ETag not_modified.
            val stripAnsi = mode == PaneReadMode.HISTORY
            val smart = when (mode) {
                PaneReadMode.LIVE -> {
                    runCatching {
                        rpc.readPaneSmart(
                            paneId = paneId,
                            source = "recent",
                            stripAnsi = stripAnsi,
                            lines = lines,
                            ifNoneMatch = lastPaneEtag,
                        )
                    }.getOrElse {
                        rpc.readPaneSmart(
                            paneId = paneId,
                            source = "visible",
                            stripAnsi = stripAnsi,
                            lines = null,
                            ifNoneMatch = lastPaneEtag,
                        )
                    }
                }
                PaneReadMode.HISTORY -> rpc.readPaneSmart(
                    paneId = paneId,
                    source = "recent",
                    stripAnsi = true,
                    lines = lines,
                    ifNoneMatch = lastPaneEtag,
                )
            }
            if (smart.etag != null) {
                lastPaneEtag = smart.etag
            }
            if (smart.notModified) {
                val cur = _uiState.value.paneViewer
                if (cur != null && cur.loading) {
                    _uiState.update { s ->
                        s.paneViewer?.let { s.copy(paneViewer = it.copy(loading = false, error = null)) } ?: s
                    }
                }
                return false
            }
            val result = smart.read ?: return false
            val cleaned = AnsiParser.trimTrailingBlankLines(result.text)
            val currentViewer = _uiState.value.paneViewer
            if (currentViewer == null || currentViewer.pane.paneId != paneId || currentViewer.mode != mode) {
                return false
            }
            if (cleaned == currentViewer.rawText && result.revision == currentViewer.revision && !currentViewer.loading) {
                return false
            }
            val annotated = AnsiParser.parse(cleaned)
            val mobileDoc = MobilePaneFormatter.format(cleaned)
            val detectedFiles = FilePathDetector.detect(cleaned)
            _uiState.update { s ->
                val v = s.paneViewer
                if (v == null || v.pane.paneId != paneId || v.mode != mode) return@update s
                s.copy(
                    paneViewer = v.copy(
                        content = annotated,
                        mobileDocument = mobileDoc,
                        detectedFiles = detectedFiles,
                        rawText = cleaned,
                        revision = result.revision,
                        loading = false,
                        error = null,
                    )
                )
            }
            return true
        } catch (e: Exception) {
            resetRpcIfBroken(hostId)
            _uiState.update { s ->
                val v = s.paneViewer ?: return@update s
                if (v.pane.paneId != paneId) return@update s
                s.copy(
                    paneViewer = v.copy(
                        loading = false,
                        error = e.message ?: "读取终端内容失败",
                    )
                )
            }
            return false
        }
    }

    private suspend fun getOrCreateRpc(hostId: String): HerdrRpcClient = rpcLock.withLock {
        val existing = activeRpc
        if (existing != null && existing.hostId == hostId && !existing.isClosed) {
            return existing
        }
        existing?.close()
        val config = _uiState.value.config
        val tunnel = HerdrTunnelClient(config = config, hostId = hostId)
        val rpc = HerdrRpcClient(tunnel)
        activeRpc = rpc
        rpc
    }

    private suspend fun resetRpcIfBroken(hostId: String) = rpcLock.withLock {
        val existing = activeRpc
        if (existing != null && existing.hostId == hostId) {
            existing.close()
            activeRpc = null
        }
    }

    private fun closeActiveRpc() {
        val old = activeRpc
        activeRpc = null
        old?.close()
    }
}
