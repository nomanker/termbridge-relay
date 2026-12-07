package dev.termbridge.herdr.ui

import androidx.compose.ui.text.AnnotatedString
import dev.termbridge.herdr.data.PairingConfig
import dev.termbridge.herdr.data.PairingStore
import dev.termbridge.herdr.herdr.AnsiParser
import dev.termbridge.herdr.herdr.HerdrPane
import dev.termbridge.herdr.herdr.HerdrRpcClient
import dev.termbridge.herdr.herdr.HerdrSnapshot
import dev.termbridge.herdr.network.ConnectionState
import dev.termbridge.herdr.network.HerdrTunnelClient
import dev.termbridge.herdr.network.RelayDiscoveryClient
import dev.termbridge.herdr.network.RelayDiscoveryState
import dev.termbridge.herdr.network.RemoteHost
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

enum class Screen {
    PAIRING,
    WORKSPACES,
    PANE,
}

enum class PaneReadMode {
    LIVE,
    HISTORY,
}

data class PaneViewerState(
    val host: RemoteHost,
    val pane: HerdrPane,
    val mode: PaneReadMode = PaneReadMode.LIVE,
    val content: AnnotatedString = AnnotatedString(""),
    val rawText: String = "",
    val revision: Long = -1L,
    val loading: Boolean = true,
    val sending: Boolean = false,
    val error: String? = null,
    val wrapLines: Boolean = true,
    val fontSizeSp: Float = 12.5f,
)

data class AppUiState(
    val screen: Screen = Screen.PAIRING,
    val config: PairingConfig = PairingConfig(),
    val discovery: RelayDiscoveryState = RelayDiscoveryState(),
    val selectedHostId: String? = null,
    val snapshot: HerdrSnapshot? = null,
    val snapshotLoading: Boolean = false,
    val snapshotError: String? = null,
    val paneViewer: PaneViewerState? = null,
) {
    val herdrHosts: List<RemoteHost>
        get() = discovery.hosts.filter { it.isHerdrTunnel }

    val selectedHost: RemoteHost?
        get() = discovery.hosts.firstOrNull { it.hostId == selectedHostId }
}

class AppController(
    private val store: PairingStore,
) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val discoveryClient = RelayDiscoveryClient()
    private val rpcLock = Mutex()

    private val _uiState = MutableStateFlow(AppUiState())
    val uiState: StateFlow<AppUiState> = _uiState.asStateFlow()

    private var activeRpc: HerdrRpcClient? = null
    private var snapshotPollJob: Job? = null
    private var panePollJob: Job? = null

    init {
        val saved = store.load()
        _uiState.update {
            it.copy(
                config = saved,
                screen = if (saved.isValid) Screen.WORKSPACES else Screen.PAIRING,
                selectedHostId = saved.preferredHostId.ifBlank { null },
            )
        }

        scope.launch {
            discoveryClient.state.collect { disc ->
                handleDiscoveryUpdate(disc)
            }
        }

        if (saved.isValid) {
            discoveryClient.connect(saved)
            startSnapshotPolling()
        }
    }

    fun applyConfig(newConfig: PairingConfig) {
        val cleaned = newConfig.copy(
            relayUrl = newConfig.relayUrl.trim(),
            secret = newConfig.secret.trim(),
            tlsPin = newConfig.tlsPin.trim().lowercase(),
            preferredHostId = newConfig.preferredHostId.trim(),
        )
        store.save(cleaned)
        closeActiveRpc()
        stopPanePolling()
        _uiState.update {
            it.copy(
                config = cleaned,
                screen = Screen.WORKSPACES,
                selectedHostId = cleaned.preferredHostId.ifBlank { null },
                snapshot = null,
                snapshotError = null,
                paneViewer = null,
            )
        }
        discoveryClient.connect(cleaned)
        startSnapshotPolling()
    }

    fun openPairingScreen() {
        stopPanePolling()
        _uiState.update { it.copy(screen = Screen.PAIRING) }
    }

    fun closePairingScreenIfConfigured() {
        if (_uiState.value.config.isValid) {
            _uiState.update { it.copy(screen = Screen.WORKSPACES) }
        }
    }

    fun disconnectAndReset() {
        store.clear()
        stopSnapshotPolling()
        stopPanePolling()
        closeActiveRpc()
        discoveryClient.disconnect()
        _uiState.value = AppUiState(screen = Screen.PAIRING)
    }

    fun selectHost(host: RemoteHost) {
        if (!host.isHerdrTunnel) return
        if (_uiState.value.selectedHostId == host.hostId && _uiState.value.snapshot != null) {
            refreshSnapshotNow()
            return
        }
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

    fun openPane(pane: HerdrPane) {
        val host = _uiState.value.selectedHost ?: return
        _uiState.update {
            it.copy(
                screen = Screen.PANE,
                paneViewer = PaneViewerState(
                    host = host,
                    pane = pane,
                    mode = PaneReadMode.LIVE,
                    loading = true,
                ),
            )
        }
        startPanePolling(host.hostId, pane.paneId)
    }

    fun closePane() {
        stopPanePolling()
        _uiState.update {
            it.copy(
                screen = Screen.WORKSPACES,
                paneViewer = null,
            )
        }
        refreshSnapshotNow()
    }

    fun togglePaneMode() {
        val viewer = _uiState.value.paneViewer ?: return
        val nextMode = if (viewer.mode == PaneReadMode.LIVE) PaneReadMode.HISTORY else PaneReadMode.LIVE
        _uiState.update {
            it.copy(
                paneViewer = viewer.copy(
                    mode = nextMode,
                    loading = true,
                    error = null,
                )
            )
        }
        if (nextMode == PaneReadMode.HISTORY) {
            stopPanePolling()
            scope.launch(Dispatchers.IO) {
                fetchPaneOnce(viewer.host.hostId, viewer.pane.paneId, PaneReadMode.HISTORY)
            }
        } else {
            startPanePolling(viewer.host.hostId, viewer.pane.paneId)
        }
    }

    fun refreshPaneNow() {
        val viewer = _uiState.value.paneViewer ?: return
        scope.launch(Dispatchers.IO) {
            fetchPaneOnce(viewer.host.hostId, viewer.pane.paneId, viewer.mode)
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
            val next = (v.fontSizeSp + delta).coerceIn(9f, 20f)
            state.copy(paneViewer = v.copy(fontSizeSp = next))
        }
    }

    fun sendText(text: String, pressEnter: Boolean = true) {
        val viewer = _uiState.value.paneViewer ?: return
        scope.launch(Dispatchers.IO) {
            _uiState.update { s ->
                s.paneViewer?.let { s.copy(paneViewer = it.copy(sending = true, error = null)) } ?: s
            }
            try {
                val rpc = getOrCreateRpc(viewer.host.hostId)
                rpc.sendText(viewer.pane.paneId, text, pressEnter)
                delay(120)
                fetchPaneOnce(viewer.host.hostId, viewer.pane.paneId, viewer.mode)
            } catch (e: Exception) {
                resetRpcIfBroken(viewer.host.hostId)
                _uiState.update { s ->
                    s.paneViewer?.let { s.copy(paneViewer = it.copy(error = e.message ?: "发送失败")) } ?: s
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
                delay(120)
                fetchPaneOnce(viewer.host.hostId, viewer.pane.paneId, viewer.mode)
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

        if (nextSelectedId != null && (hostChanged || prev.snapshot == null)) {
            scope.launch(Dispatchers.IO) {
                loadSnapshot(nextSelectedId, showSpinner = prev.snapshot == null)
            }
        }
    }

    private fun startSnapshotPolling() {
        snapshotPollJob?.cancel()
        snapshotPollJob = scope.launch(Dispatchers.IO) {
            while (isActive) {
                delay(4_000)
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
        panePollJob = scope.launch(Dispatchers.IO) {
            while (isActive) {
                fetchPaneOnce(hostId, paneId, PaneReadMode.LIVE)
                delay(450)
            }
        }
    }

    private fun stopPanePolling() {
        panePollJob?.cancel()
        panePollJob = null
    }

    private suspend fun loadSnapshot(hostId: String, showSpinner: Boolean) {
        if (showSpinner) {
            _uiState.update { it.copy(snapshotLoading = true, snapshotError = null) }
        }
        try {
            val rpc = getOrCreateRpc(hostId)
            val snap = rpc.snapshot()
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

    private suspend fun fetchPaneOnce(hostId: String, paneId: String, mode: PaneReadMode) {
        try {
            val rpc = getOrCreateRpc(hostId)
            val result = when (mode) {
                PaneReadMode.LIVE -> rpc.readVisible(paneId)
                PaneReadMode.HISTORY -> rpc.readRecent(paneId, lines = 200)
            }
            val cleaned = AnsiParser.trimTrailingBlankLines(result.text)
            val currentViewer = _uiState.value.paneViewer
            if (currentViewer == null || currentViewer.pane.paneId != paneId || currentViewer.mode != mode) {
                return
            }
            if (cleaned == currentViewer.rawText && result.revision == currentViewer.revision && !currentViewer.loading) {
                return
            }
            val annotated = AnsiParser.parse(cleaned)
            _uiState.update { s ->
                val v = s.paneViewer
                if (v == null || v.pane.paneId != paneId || v.mode != mode) return@update s
                s.copy(
                    paneViewer = v.copy(
                        content = annotated,
                        rawText = cleaned,
                        revision = result.revision,
                        loading = false,
                        error = null,
                    )
                )
            }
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
