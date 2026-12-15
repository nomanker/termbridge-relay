package dev.termbridge.herdr.fs

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.BitmapFactory
import android.os.Bundle
import android.util.Base64
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback
import androidx.activity.compose.setContent
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.rememberTransformableState
import androidx.compose.foundation.gestures.transformable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.InsertDriveFile
import androidx.compose.material.icons.automirrored.filled.Sort
import androidx.compose.material.icons.filled.ChevronRight
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Code
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.Description
import androidx.compose.material.icons.filled.Download
import androidx.compose.material.icons.filled.Folder
import androidx.compose.material.icons.filled.FolderOpen
import androidx.compose.material.icons.filled.Image
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Visibility
import androidx.compose.material.icons.filled.VisibilityOff
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.termbridge.herdr.data.FileDownloader
import dev.termbridge.herdr.data.PairingConfig
import dev.termbridge.herdr.data.PairingStore
import dev.termbridge.herdr.data.SavedRemoteFile
import dev.termbridge.herdr.network.HerdrTunnelClient
import dev.termbridge.herdr.ui.HerdrColors
import dev.termbridge.herdr.ui.TermBridgeHerdrTheme
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.File
import java.util.UUID

private sealed class FileDownloadUiState {
    data class Downloading(val progress: Float?) : FileDownloadUiState()
    data class Done(val saved: SavedRemoteFile) : FileDownloadUiState()
    data class Failed(val error: String) : FileDownloadUiState()
}

private data class FileBrowserUiState(
    val currentPath: String = "~",
    val homePath: String = "",
    val parentPath: String? = null,
    val hostShortcuts: List<FsShortcut> = emptyList(),
    val workspaceShortcuts: List<FsShortcut> = emptyList(),
    val entries: List<FsEntry> = emptyList(),
    val total: Int = 0,
    val truncated: Boolean = false,
    val showHidden: Boolean = false,
    val sortByMtime: Boolean = false,
    val loading: Boolean = true,
    val error: String? = null,
    val filterText: String = "",
    val searchActive: Boolean = false,
    val searchLoading: Boolean = false,
    val searchResults: List<FsEntry> = emptyList(),
    val searchQuery: String = "",
    val searchTruncated: Boolean = false,
    val previewEntry: FsEntry? = null,
    val previewLoading: Boolean = false,
    val previewResult: FsPreviewResult? = null,
    val previewBitmap: ImageBitmap? = null,
    val previewError: String? = null,
    val downloads: Map<String, FileDownloadUiState> = emptyMap(),
    val previewFontSp: Float = 12.5f,
    val previewWrap: Boolean = true,
)

class FileBrowserActivity : ComponentActivity() {
    companion object {
        private const val EXTRA_CONFIG_ID = "config_id"
        private const val EXTRA_HOST_ID = "host_id"
        private const val EXTRA_HOST_NAME = "host_name"
        private const val EXTRA_INITIAL_PATH = "initial_path"
        private const val EXTRA_WORKSPACE_CWDS = "workspace_cwds"

        fun createIntent(
            context: Context,
            configId: String,
            hostId: String,
            hostName: String,
            initialPath: String = "~",
            workspaceCwds: ArrayList<String> = arrayListOf(),
        ): Intent = Intent(context, FileBrowserActivity::class.java)
            .putExtra(EXTRA_CONFIG_ID, configId)
            .putExtra(EXTRA_HOST_ID, hostId)
            .putExtra(EXTRA_HOST_NAME, hostName)
            .putExtra(EXTRA_INITIAL_PATH, initialPath)
            .putStringArrayListExtra(EXTRA_WORKSPACE_CWDS, workspaceCwds)
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val _state = MutableStateFlow(FileBrowserUiState())
    private val state = _state.asStateFlow()

    private lateinit var config: PairingConfig
    private lateinit var hostId: String
    private lateinit var hostName: String
    private var tunnel: HerdrTunnelClient? = null
    private val historyStack = ArrayDeque<String>()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val configId = intent.getStringExtra(EXTRA_CONFIG_ID).orEmpty()
        hostId = intent.getStringExtra(EXTRA_HOST_ID).orEmpty()
        hostName = intent.getStringExtra(EXTRA_HOST_NAME).orEmpty().ifBlank { hostId }
        val initialPath = intent.getStringExtra(EXTRA_INITIAL_PATH).orEmpty().ifBlank { "~" }
        val rawCwds = intent.getStringArrayListExtra(EXTRA_WORKSPACE_CWDS).orEmpty()

        val store = PairingStore(this).loadStore()
        config = store.profiles.firstOrNull { it.id == configId } ?: store.activeProfile
        if (!config.isValid || hostId.isBlank()) {
            finish()
            return
        }

        val wsShortcuts = rawCwds
            .map { it.trim().trimEnd('/') }
            .filter { it.isNotEmpty() }
            .distinct()
            .take(6)
            .map { p ->
                val label = p.substringAfterLast('/').ifBlank { p }
                FsShortcut(name = label, path = p)
            }

        _state.update { it.copy(currentPath = initialPath, workspaceShortcuts = wsShortcuts) }

        onBackPressedDispatcher.addCallback(
            this,
            object : OnBackPressedCallback(true) {
                override fun handleOnBackPressed() {
                    handleBackNavigation()
                }
            }
        )

        setContent {
            TermBridgeHerdrTheme {
                val ui by state.collectAsState()
                FileBrowserScreenContent(
                    hostName = hostName,
                    state = ui,
                    onBack = { handleBackNavigation() },
                    onCloseActivity = { finish() },
                    onRefresh = { loadDirectory(ui.currentPath, pushHistory = false) },
                    onToggleHidden = {
                        _state.update { it.copy(showHidden = !it.showHidden) }
                        loadDirectory(_state.value.currentPath, pushHistory = false)
                    },
                    onToggleSort = {
                        _state.update { it.copy(sortByMtime = !it.sortByMtime) }
                        loadDirectory(_state.value.currentPath, pushHistory = false)
                    },
                    onNavigateTo = { targetPath ->
                        loadDirectory(targetPath, pushHistory = true)
                    },
                    onFilterChange = { text ->
                        _state.update {
                            if (text.isBlank()) {
                                it.copy(filterText = "", searchActive = false, searchResults = emptyList(), searchQuery = "")
                            } else {
                                it.copy(filterText = text)
                            }
                        }
                    },
                    onDeepSearch = { query ->
                        runDeepSearch(query)
                    },
                    onClearSearch = {
                        _state.update {
                            it.copy(filterText = "", searchActive = false, searchResults = emptyList(), searchQuery = "")
                        }
                    },
                    onOpenEntry = { entry ->
                        if (entry.isPrivate) {
                            Toast.makeText(this, "受保护的私密文件/目录禁止读取", Toast.LENGTH_SHORT).show()
                        } else if (entry.isDir) {
                            loadDirectory(entry.path, pushHistory = true)
                        } else {
                            openFilePreview(entry, maxBytes = 128 * 1024)
                        }
                    },
                    onClosePreview = {
                        _state.update {
                            it.copy(
                                previewEntry = null,
                                previewResult = null,
                                previewBitmap = null,
                                previewError = null,
                                previewLoading = false,
                            )
                        }
                    },
                    onLoadMorePreview = { entry ->
                        openFilePreview(entry, maxBytes = 512 * 1024)
                    },
                    onDownloadFile = { path ->
                        downloadAndOpen(path, openAfter = false)
                    },
                    onOpenDownloaded = { saved ->
                        if (!FileDownloader.openFile(this, saved)) {
                            Toast.makeText(this, "已保存到 ${saved.savedLocationLabel}", Toast.LENGTH_LONG).show()
                        }
                    },
                    onCopyText = { text ->
                        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                        cm.setPrimaryClip(ClipData.newPlainText("TermBridge File", text))
                        Toast.makeText(this, "已复制到剪贴板", Toast.LENGTH_SHORT).show()
                    },
                    onAdjustFont = { delta ->
                        _state.update { it.copy(previewFontSp = (it.previewFontSp + delta).coerceIn(9.5f, 20f)) }
                    },
                    onToggleWrap = {
                        _state.update { it.copy(previewWrap = !it.previewWrap) }
                    },
                )
            }
        }

        loadDirectory(initialPath, pushHistory = false)
    }

    override fun onDestroy() {
        tunnel?.close()
        tunnel = null
        scope.cancel()
        super.onDestroy()
    }

    private fun handleBackNavigation() {
        val cur = _state.value
        if (cur.previewEntry != null) {
            _state.update {
                it.copy(previewEntry = null, previewResult = null, previewBitmap = null, previewError = null, previewLoading = false)
            }
            return
        }
        if (cur.searchActive) {
            _state.update { it.copy(searchActive = false, searchResults = emptyList(), searchQuery = "") }
            return
        }
        val prev = historyStack.removeLastOrNull()
        if (prev != null) {
            loadDirectory(prev, pushHistory = false)
            return
        }
        finish()
    }

    private fun getOrCreateTunnel(): HerdrTunnelClient {
        val existing = tunnel
        if (existing != null && !existing.isClosed) return existing
        existing?.close()
        val created = HerdrTunnelClient(config, hostId)
        tunnel = created
        return created
    }

    private fun resetTunnel() {
        tunnel?.close()
        tunnel = null
    }

    private fun loadDirectory(targetPath: String, pushHistory: Boolean) {
        val prevPath = _state.value.currentPath
        if (pushHistory && prevPath.isNotBlank() && prevPath != targetPath && prevPath != "~") {
            historyStack.addLast(prevPath)
            if (historyStack.size > 32) historyStack.removeFirst()
        }
        val showHidden = _state.value.showHidden
        val sort = if (_state.value.sortByMtime) "mtime" else "name"

        _state.update {
            it.copy(
                loading = true,
                error = null,
                searchActive = false,
                searchResults = emptyList(),
                filterText = "",
            )
        }

        scope.launch {
            try {
                val res = withContext(Dispatchers.IO) {
                    val req = JSONObject()
                        .put("action", "list")
                        .put("path", targetPath)
                        .put("show_hidden", showHidden)
                        .put("sort", sort)
                    FsParser.parseList(getOrCreateTunnel().requestFs(req))
                }
                _state.update {
                    it.copy(
                        currentPath = res.path,
                        homePath = res.home,
                        parentPath = res.parent,
                        hostShortcuts = res.shortcuts,
                        entries = res.entries,
                        total = res.total,
                        truncated = res.truncated,
                        loading = false,
                        error = null,
                    )
                }
            } catch (e: Exception) {
                resetTunnel()
                val raw = e.message.orEmpty()
                val friendly = if (raw.contains("unsupported tunnel target", ignoreCase = true)) {
                    "Mac 端版本较旧，请先将 Mac 版更新至 v0.11.1+ 以启用远程文件浏览"
                } else {
                    raw.ifBlank { "读取目录失败" }
                }
                _state.update { it.copy(loading = false, error = friendly) }
            }
        }
    }

    private fun runDeepSearch(query: String) {
        val cleaned = query.trim()
        if (cleaned.isEmpty()) return
        val basePath = _state.value.currentPath
        val showHidden = _state.value.showHidden

        _state.update {
            it.copy(
                searchActive = true,
                searchLoading = true,
                searchQuery = cleaned,
                error = null,
            )
        }

        scope.launch {
            try {
                val res = withContext(Dispatchers.IO) {
                    val req = JSONObject()
                        .put("action", "search")
                        .put("path", basePath)
                        .put("query", cleaned)
                        .put("show_hidden", showHidden)
                    FsParser.parseSearch(getOrCreateTunnel().requestFs(req, timeoutMs = 20_000L))
                }
                _state.update {
                    it.copy(
                        searchLoading = false,
                        searchResults = res.entries,
                        searchTruncated = res.truncated,
                    )
                }
            } catch (e: Exception) {
                resetTunnel()
                _state.update {
                    it.copy(searchLoading = false, error = e.message ?: "搜索失败")
                }
            }
        }
    }

    private fun openFilePreview(entry: FsEntry, maxBytes: Int) {
        _state.update {
            it.copy(
                previewEntry = entry,
                previewLoading = true,
                previewResult = null,
                previewBitmap = null,
                previewError = null,
            )
        }

        scope.launch {
            try {
                val (res, bmp) = withContext(Dispatchers.IO) {
                    val req = JSONObject()
                        .put("action", "preview")
                        .put("path", entry.path)
                        .put("max_bytes", maxBytes)
                    val parsed = FsParser.parsePreview(getOrCreateTunnel().requestFs(req, timeoutMs = 20_000L))
                    val imageBitmap: ImageBitmap? = if (parsed.kind == "image" && !parsed.base64.isNullOrBlank()) {
                        runCatching {
                            val bytes = Base64.decode(parsed.base64, Base64.DEFAULT)
                            BitmapFactory.decodeByteArray(bytes, 0, bytes.size)?.asImageBitmap()
                        }.getOrNull()
                    } else {
                        null
                    }
                    parsed to imageBitmap
                }
                _state.update {
                    it.copy(
                        previewLoading = false,
                        previewResult = res,
                        previewBitmap = bmp,
                        previewError = null,
                    )
                }
            } catch (e: Exception) {
                resetTunnel()
                _state.update {
                    it.copy(
                        previewLoading = false,
                        previewError = e.message ?: "无法预览该文件",
                    )
                }
            }
        }
    }

    private fun downloadAndOpen(remotePath: String, openAfter: Boolean) {
        if (_state.value.downloads[remotePath] is FileDownloadUiState.Downloading) return
        _state.update { it.copy(downloads = it.downloads + (remotePath to FileDownloadUiState.Downloading(null))) }

        scope.launch {
            val tmpDir = File(cacheDir, "downloads").apply { mkdirs() }
            val tmpFile = File(tmpDir, "fs-${UUID.randomUUID().toString().take(8)}.tmp")
            val dlTunnel = HerdrTunnelClient(config, hostId, enablePing = false)
            try {
                val meta = withContext(Dispatchers.IO) {
                    dlTunnel.downloadFile(remotePath, tmpFile) { rec, tot ->
                        val p = if (tot > 0L) (rec.toFloat() / tot.toFloat()).coerceIn(0f, 1f) else null
                        _state.update { it.copy(downloads = it.downloads + (remotePath to FileDownloadUiState.Downloading(p))) }
                    }
                }
                val saved = withContext(Dispatchers.IO) {
                    FileDownloader.publishToDownloads(this@FileBrowserActivity, tmpFile, meta.name, meta.mime)
                }
                _state.update { it.copy(downloads = it.downloads + (remotePath to FileDownloadUiState.Done(saved))) }
                Toast.makeText(this@FileBrowserActivity, "已保存到 ${saved.savedLocationLabel}", Toast.LENGTH_SHORT).show()
                if (openAfter) {
                    FileDownloader.openFile(this@FileBrowserActivity, saved)
                }
            } catch (e: Exception) {
                runCatching { tmpFile.delete() }
                _state.update {
                    it.copy(downloads = it.downloads + (remotePath to FileDownloadUiState.Failed(e.message ?: "下载失败")))
                }
            } finally {
                dlTunnel.close()
            }
        }
    }
}

@Composable
private fun FileBrowserScreenContent(
    hostName: String,
    state: FileBrowserUiState,
    onBack: () -> Unit,
    onCloseActivity: () -> Unit,
    onRefresh: () -> Unit,
    onToggleHidden: () -> Unit,
    onToggleSort: () -> Unit,
    onNavigateTo: (String) -> Unit,
    onFilterChange: (String) -> Unit,
    onDeepSearch: (String) -> Unit,
    onClearSearch: () -> Unit,
    onOpenEntry: (FsEntry) -> Unit,
    onClosePreview: () -> Unit,
    onLoadMorePreview: (FsEntry) -> Unit,
    onDownloadFile: (String) -> Unit,
    onOpenDownloaded: (SavedRemoteFile) -> Unit,
    onCopyText: (String) -> Unit,
    onAdjustFont: (Float) -> Unit,
    onToggleWrap: () -> Unit,
) {
    var showPathDialog by remember { mutableStateOf(false) }
    var manualPath by remember { mutableStateOf("") }

    if (state.previewEntry != null) {
        FilePreviewOverlay(
            entry = state.previewEntry,
            loading = state.previewLoading,
            result = state.previewResult,
            bitmap = state.previewBitmap,
            error = state.previewError,
            downloadState = state.downloads[state.previewEntry.path],
            fontSp = state.previewFontSp,
            wrap = state.previewWrap,
            onBack = onClosePreview,
            onLoadMore = { onLoadMorePreview(state.previewEntry) },
            onDownload = { onDownloadFile(state.previewEntry.path) },
            onOpenDownloaded = onOpenDownloaded,
            onCopyText = onCopyText,
            onAdjustFont = onAdjustFont,
            onToggleWrap = onToggleWrap,
        )
        return
    }

    val listState = rememberLazyListState()
    LaunchedEffect(state.currentPath, state.searchActive) {
        listState.scrollToItem(0)
    }

    val displayedEntries = remember(state.entries, state.filterText, state.searchActive, state.searchResults) {
        if (state.searchActive) {
            state.searchResults
        } else if (state.filterText.isBlank()) {
            state.entries
        } else {
            val q = state.filterText.trim().lowercase()
            state.entries.filter { it.name.lowercase().contains(q) }
        }
    }

    val allShortcuts = remember(state.workspaceShortcuts, state.hostShortcuts) {
        val seen = HashSet<String>()
        val list = mutableListOf<Pair<FsShortcut, Boolean>>()
        for (s in state.workspaceShortcuts) {
            if (seen.add(s.path.trimEnd('/'))) list.add(s to true)
        }
        for (s in state.hostShortcuts) {
            if (seen.add(s.path.trimEnd('/'))) list.add(s to false)
        }
        list
    }

    val crumbs = remember(state.currentPath, state.homePath) {
        FsParser.buildBreadcrumbs(state.currentPath, state.homePath)
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(HerdrColors.Background)
            .statusBarsPadding()
            .navigationBarsPadding(),
    ) {
        // Header bar
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(HerdrColors.Surface)
                .padding(horizontal = 4.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            IconButton(onClick = onBack) {
                Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "返回", tint = HerdrColors.TextPrimary)
            }
            Column(
                modifier = Modifier
                    .weight(1f)
                    .clickable {
                        manualPath = state.currentPath
                        showPathDialog = true
                    },
            ) {
                Text(
                    text = "文件浏览 · $hostName",
                    color = HerdrColors.TextPrimary,
                    fontSize = 15.sp,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Text(
                    text = if (state.searchActive) {
                        "深搜「${state.searchQuery}」· ${displayedEntries.size} 项"
                    } else {
                        "${state.total} 项 · 点此输入路径跳转"
                    },
                    color = HerdrColors.TextSecondary,
                    fontSize = 11.sp,
                    maxLines = 1,
                )
            }
            IconButton(onClick = onToggleHidden) {
                Icon(
                    imageVector = if (state.showHidden) Icons.Default.Visibility else Icons.Default.VisibilityOff,
                    contentDescription = "显示/隐藏点文件",
                    tint = if (state.showHidden) HerdrColors.Accent else HerdrColors.TextSecondary,
                )
            }
            IconButton(onClick = onToggleSort) {
                Icon(
                    imageVector = Icons.AutoMirrored.Filled.Sort,
                    contentDescription = "切换排序",
                    tint = if (state.sortByMtime) HerdrColors.Green else HerdrColors.TextSecondary,
                )
            }
            IconButton(onClick = onRefresh) {
                Icon(Icons.Default.Refresh, contentDescription = "刷新", tint = HerdrColors.TextPrimary)
            }
            IconButton(onClick = onCloseActivity) {
                Icon(Icons.Default.Close, contentDescription = "关闭", tint = HerdrColors.TextSecondary)
            }
        }

        // Quick-jump shortcut pills (Workspace CWDs + Home/Desktop/Downloads/workspace)
        if (allShortcuts.isNotEmpty()) {
            LazyRow(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(HerdrColors.Surface)
                    .padding(bottom = 6.dp),
                contentPadding = PaddingValues(horizontal = 12.dp),
                horizontalArrangement = Arrangement.spacedBy(7.dp),
            ) {
                items(allShortcuts, key = { it.first.path }) { (shortcut, isWorkspace) ->
                    val selected = state.currentPath.trimEnd('/') == shortcut.path.trimEnd('/')
                    val accent = if (isWorkspace) HerdrColors.Purple else HerdrColors.Accent
                    Surface(
                        color = if (selected) accent.copy(alpha = 0.22f) else HerdrColors.SurfaceElevated,
                        shape = RoundedCornerShape(999.dp),
                        modifier = Modifier
                            .border(
                                1.dp,
                                if (selected) accent.copy(alpha = 0.7f) else HerdrColors.Border,
                                RoundedCornerShape(999.dp),
                            )
                            .clip(RoundedCornerShape(999.dp))
                            .clickable { onNavigateTo(shortcut.path) },
                    ) {
                        Row(
                            modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            Icon(
                                imageVector = if (isWorkspace) Icons.Default.FolderOpen else Icons.Default.Folder,
                                contentDescription = null,
                                tint = accent,
                                modifier = Modifier.size(13.dp),
                            )
                            Text(
                                text = shortcut.name,
                                color = if (selected) accent else HerdrColors.TextPrimary,
                                fontSize = 11.5.sp,
                                fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium,
                                maxLines = 1,
                            )
                        }
                    }
                }
            }
        }

        // Breadcrumb bar
        if (crumbs.isNotEmpty()) {
            val crumbScroll = rememberScrollState()
            LaunchedEffect(crumbs.size) {
                crumbScroll.scrollTo(crumbScroll.maxValue)
            }
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(HerdrColors.SurfaceElevated.copy(alpha = 0.65f))
                    .horizontalScroll(crumbScroll)
                    .padding(horizontal = 10.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                crumbs.forEachIndexed { idx, crumb ->
                    if (idx > 0) {
                        Icon(
                            imageVector = Icons.Default.ChevronRight,
                            contentDescription = null,
                            tint = HerdrColors.TextSecondary,
                            modifier = Modifier.size(14.dp),
                        )
                    }
                    val isLast = idx == crumbs.lastIndex
                    Text(
                        text = crumb.label,
                        color = if (isLast) HerdrColors.TextPrimary else HerdrColors.Accent,
                        fontSize = 12.sp,
                        fontFamily = FontFamily.Monospace,
                        fontWeight = if (isLast) FontWeight.SemiBold else FontWeight.Normal,
                        modifier = Modifier
                            .clip(RoundedCornerShape(6.dp))
                            .clickable { if (!isLast) onNavigateTo(crumb.path) }
                            .padding(horizontal = 5.dp, vertical = 2.dp),
                    )
                }
            }
        }

        // Instant filter + Deep search bar
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(HerdrColors.Surface)
                .padding(horizontal = 10.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(
                modifier = Modifier
                    .weight(1f)
                    .clip(RoundedCornerShape(10.dp))
                    .background(HerdrColors.Background)
                    .border(1.dp, HerdrColors.Border, RoundedCornerShape(10.dp))
                    .padding(horizontal = 10.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(
                    imageVector = Icons.Default.Search,
                    contentDescription = null,
                    tint = HerdrColors.TextSecondary,
                    modifier = Modifier.size(16.dp),
                )
                Spacer(Modifier.width(6.dp))
                Box(modifier = Modifier.weight(1f)) {
                    if (state.filterText.isEmpty()) {
                        Text(
                            text = "筛选当前目录，或点右侧深搜子目录...",
                            color = HerdrColors.TextSecondary,
                            fontSize = 12.5.sp,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    BasicTextField(
                        value = state.filterText,
                        onValueChange = onFilterChange,
                        singleLine = true,
                        textStyle = TextStyle(color = HerdrColors.TextPrimary, fontSize = 13.sp),
                        cursorBrush = SolidColor(HerdrColors.Accent),
                        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
                        keyboardActions = KeyboardActions(onSearch = {
                            if (state.filterText.isNotBlank()) onDeepSearch(state.filterText)
                        }),
                        modifier = Modifier.fillMaxWidth(),
                    )
                }
                if (state.filterText.isNotEmpty() || state.searchActive) {
                    Icon(
                        imageVector = Icons.Default.Close,
                        contentDescription = "清除",
                        tint = HerdrColors.TextSecondary,
                        modifier = Modifier
                            .size(16.dp)
                            .clickable { onClearSearch() },
                    )
                }
            }

            Surface(
                color = if (state.filterText.isNotBlank()) HerdrColors.Accent else HerdrColors.SurfaceElevated,
                shape = RoundedCornerShape(10.dp),
                modifier = Modifier
                    .clip(RoundedCornerShape(10.dp))
                    .clickable(enabled = state.filterText.isNotBlank() && !state.searchLoading) {
                        onDeepSearch(state.filterText)
                    },
            ) {
                Text(
                    text = if (state.searchLoading) "搜索中" else "深搜",
                    color = if (state.filterText.isNotBlank()) HerdrColors.Background else HerdrColors.TextSecondary,
                    fontSize = 12.sp,
                    fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
                )
            }
        }

        HorizontalDivider(color = HerdrColors.Border)

        if (state.error != null) {
            Text(
                text = state.error,
                color = HerdrColors.Red,
                fontSize = 12.sp,
                modifier = Modifier
                    .fillMaxWidth()
                    .background(HerdrColors.Red.copy(alpha = 0.14f))
                    .padding(horizontal = 12.dp, vertical = 8.dp),
            )
        }

        if (state.loading || state.searchLoading) {
            Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                CircularProgressIndicator(color = HerdrColors.Accent)
            }
        } else if (displayedEntries.isEmpty()) {
            Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(
                        text = if (state.searchActive) "未找到匹配文件" else "该目录为空",
                        color = HerdrColors.TextPrimary,
                        fontSize = 15.sp,
                        fontWeight = FontWeight.Medium,
                    )
                    if (!state.showHidden && !state.searchActive) {
                        Text(
                            text = "点右上角眼睛图标可显示隐藏文件（.开头）",
                            color = HerdrColors.TextSecondary,
                            fontSize = 12.sp,
                        )
                    }
                }
            }
        } else {
            LazyColumn(
                state = listState,
                modifier = Modifier.fillMaxSize(),
                contentPadding = PaddingValues(horizontal = 10.dp, vertical = 8.dp),
                verticalArrangement = Arrangement.spacedBy(5.dp),
            ) {
                if (!state.searchActive && state.parentPath != null) {
                    item(key = "__parent__") {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(10.dp))
                                .background(HerdrColors.Surface)
                                .border(1.dp, HerdrColors.Border.copy(alpha = 0.7f), RoundedCornerShape(10.dp))
                                .clickable { onNavigateTo(state.parentPath) }
                                .padding(horizontal = 12.dp, vertical = 10.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                        ) {
                            Icon(Icons.Default.Folder, contentDescription = null, tint = HerdrColors.Amber, modifier = Modifier.size(20.dp))
                            Text("..", color = HerdrColors.TextPrimary, fontSize = 14.sp, fontFamily = FontFamily.Monospace, fontWeight = FontWeight.SemiBold)
                            Text("返回上级目录", color = HerdrColors.TextSecondary, fontSize = 12.sp)
                        }
                    }
                }

                items(displayedEntries, key = { it.path }) { entry ->
                    FsEntryRow(entry = entry, showRelPath = state.searchActive, onClick = { onOpenEntry(entry) })
                }

                if (state.truncated || (state.searchActive && state.searchTruncated)) {
                    item(key = "__trunc__") {
                        Text(
                            text = if (state.searchActive) "搜索结果过多，已截断前 ${displayedEntries.size} 项，请输入更精确关键字" else "目录文件过多，已显示前 ${state.entries.size} / ${state.total} 项",
                            color = HerdrColors.TextSecondary,
                            fontSize = 11.5.sp,
                            modifier = Modifier.padding(12.dp),
                        )
                    }
                }
            }
        }
    }

    if (showPathDialog) {
        AlertDialog(
            onDismissRequest = { showPathDialog = false },
            containerColor = HerdrColors.Surface,
            title = { Text("跳转到目录", color = HerdrColors.TextPrimary) },
            text = {
                OutlinedTextField(
                    value = manualPath,
                    onValueChange = { manualPath = it },
                    singleLine = true,
                    placeholder = { Text("~/workspace", color = HerdrColors.TextSecondary) },
                    modifier = Modifier.fillMaxWidth(),
                )
            },
            confirmButton = {
                TextButton(onClick = {
                    showPathDialog = false
                    val target = manualPath.trim()
                    if (target.isNotEmpty()) onNavigateTo(target)
                }) { Text("打开", color = HerdrColors.Accent) }
            },
            dismissButton = {
                TextButton(onClick = { showPathDialog = false }) { Text("取消", color = HerdrColors.TextSecondary) }
            },
        )
    }
}

@Composable
private fun FsEntryRow(
    entry: FsEntry,
    showRelPath: Boolean,
    onClick: () -> Unit,
) {
    val (icon, iconTint) = remember(entry.isDir, entry.isPrivate, entry.name) {
        fileIconAndColor(entry)
    }
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(10.dp))
            .background(HerdrColors.Surface)
            .border(1.dp, HerdrColors.Border.copy(alpha = 0.65f), RoundedCornerShape(10.dp))
            .clickable(onClick = onClick)
            .padding(horizontal = 12.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = iconTint,
            modifier = Modifier.size(22.dp),
        )
        Column(modifier = Modifier.weight(1f)) {
            Text(
                text = entry.name,
                color = if (entry.isPrivate) HerdrColors.TextSecondary else HerdrColors.TextPrimary,
                fontSize = 13.5.sp,
                fontWeight = if (entry.isDir) FontWeight.Medium else FontWeight.Normal,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            val meta = buildString {
                if (showRelPath && !entry.rel.isNullOrBlank()) {
                    append(entry.rel)
                    append(" · ")
                }
                if (entry.isPrivate) {
                    append("受保护")
                } else if (!entry.isDir) {
                    append(FsParser.formatSize(entry.size))
                } else {
                    append("文件夹")
                }
                val ts = FsParser.formatTime(entry.mtimeSec)
                if (ts.isNotEmpty()) {
                    append(" · ")
                    append(ts)
                }
            }
            Text(
                text = meta,
                color = HerdrColors.TextSecondary,
                fontSize = 11.sp,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
        if (entry.isDir && !entry.isPrivate) {
            Icon(
                imageVector = Icons.Default.ChevronRight,
                contentDescription = null,
                tint = HerdrColors.TextSecondary,
                modifier = Modifier.size(18.dp),
            )
        }
    }
}

@Composable
private fun FilePreviewOverlay(
    entry: FsEntry,
    loading: Boolean,
    result: FsPreviewResult?,
    bitmap: ImageBitmap?,
    error: String?,
    downloadState: FileDownloadUiState?,
    fontSp: Float,
    wrap: Boolean,
    onBack: () -> Unit,
    onLoadMore: () -> Unit,
    onDownload: () -> Unit,
    onOpenDownloaded: (SavedRemoteFile) -> Unit,
    onCopyText: (String) -> Unit,
    onAdjustFont: (Float) -> Unit,
    onToggleWrap: () -> Unit,
) {
    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(HerdrColors.Background)
            .statusBarsPadding()
            .navigationBarsPadding(),
    ) {
        // Preview header
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(HerdrColors.Surface)
                .padding(horizontal = 4.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            IconButton(onClick = onBack) {
                Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "返回列表", tint = HerdrColors.TextPrimary)
            }
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = entry.name,
                    color = HerdrColors.TextPrimary,
                    fontSize = 14.5.sp,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Text(
                    text = "${FsParser.formatSize(result?.size ?: entry.size)} · ${result?.mime ?: ""}",
                    color = HerdrColors.TextSecondary,
                    fontSize = 11.sp,
                    maxLines = 1,
                )
            }
            if (result?.kind == "text" && !result.content.isNullOrEmpty()) {
                IconButton(onClick = { onCopyText(result.content) }) {
                    Icon(Icons.Default.ContentCopy, contentDescription = "复制全文", tint = HerdrColors.TextPrimary)
                }
            }
            when (downloadState) {
                is FileDownloadUiState.Done -> {
                    TextButton(onClick = { onOpenDownloaded(downloadState.saved) }) {
                        Text("打开", color = HerdrColors.Green, fontSize = 12.5.sp, fontWeight = FontWeight.SemiBold)
                    }
                }
                is FileDownloadUiState.Downloading -> {
                    CircularProgressIndicator(
                        color = HerdrColors.Accent,
                        strokeWidth = 2.dp,
                        modifier = Modifier.padding(10.dp).size(18.dp),
                    )
                }
                else -> {
                    IconButton(onClick = onDownload) {
                        Icon(Icons.Default.Download, contentDescription = "下载到手机", tint = HerdrColors.Accent)
                    }
                }
            }
        }

        // Sub-toolbar for text preview
        if (result?.kind == "text") {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(HerdrColors.SurfaceElevated.copy(alpha = 0.65f))
                    .padding(horizontal = 12.dp, vertical = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Text(
                    text = if (result.truncated) "已预览前 ${FsParser.formatSize(result.content?.toByteArray()?.size?.toLong() ?: 0L)} / ${FsParser.formatSize(result.size)}" else "完整内容",
                    color = if (result.truncated) HerdrColors.Amber else HerdrColors.TextSecondary,
                    fontSize = 11.sp,
                    modifier = Modifier.weight(1f),
                    maxLines = 1,
                )
                if (result.truncated) {
                    Text(
                        text = "加载更多",
                        color = HerdrColors.Accent,
                        fontSize = 11.5.sp,
                        fontWeight = FontWeight.Medium,
                        modifier = Modifier
                            .clip(RoundedCornerShape(6.dp))
                            .clickable(onClick = onLoadMore)
                            .padding(horizontal = 6.dp, vertical = 2.dp),
                    )
                }
                Text(
                    text = if (wrap) "换行✓" else "不换行",
                    color = if (wrap) HerdrColors.Accent else HerdrColors.TextSecondary,
                    fontSize = 11.5.sp,
                    modifier = Modifier
                        .clip(RoundedCornerShape(6.dp))
                        .clickable(onClick = onToggleWrap)
                        .padding(horizontal = 6.dp, vertical = 2.dp),
                )
                Text(
                    text = "A-",
                    color = HerdrColors.TextSecondary,
                    fontSize = 12.sp,
                    modifier = Modifier.clickable { onAdjustFont(-1f) }.padding(4.dp),
                )
                Text(
                    text = "A+",
                    color = HerdrColors.TextSecondary,
                    fontSize = 12.sp,
                    modifier = Modifier.clickable { onAdjustFont(1f) }.padding(4.dp),
                )
            }
        }

        if (downloadState is FileDownloadUiState.Downloading) {
            val p = downloadState.progress
            if (p != null) {
                LinearProgressIndicator(progress = { p }, color = HerdrColors.Accent, modifier = Modifier.fillMaxWidth())
            } else {
                LinearProgressIndicator(color = HerdrColors.Accent, modifier = Modifier.fillMaxWidth())
            }
        } else if (downloadState is FileDownloadUiState.Failed) {
            Text(
                text = "下载失败: ${downloadState.error}",
                color = HerdrColors.Red,
                fontSize = 11.5.sp,
                modifier = Modifier
                    .fillMaxWidth()
                    .background(HerdrColors.Red.copy(alpha = 0.14f))
                    .padding(horizontal = 12.dp, vertical = 6.dp),
            )
        }

        HorizontalDivider(color = HerdrColors.Border)

        when {
            loading -> {
                Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                    CircularProgressIndicator(color = HerdrColors.Accent)
                }
            }
            error != null -> {
                Box(modifier = Modifier.fillMaxSize().padding(24.dp), contentAlignment = Alignment.Center) {
                    Text(error, color = HerdrColors.Red, fontSize = 13.5.sp)
                }
            }
            result == null -> Unit
            result.kind == "text" -> {
                val text = result.content.orEmpty()
                val vScroll = rememberScrollState()
                val hScroll = rememberScrollState()
                val mod = Modifier
                    .fillMaxSize()
                    .verticalScroll(vScroll)
                    .let { if (wrap) it else it.horizontalScroll(hScroll) }
                    .padding(12.dp)
                SelectionContainer {
                    Text(
                        text = text.ifEmpty { "(空文件)" },
                        color = HerdrColors.TextPrimary,
                        fontSize = fontSp.sp,
                        lineHeight = (fontSp * 1.42f).sp,
                        fontFamily = FontFamily.Monospace,
                        softWrap = wrap,
                        modifier = mod,
                    )
                }
            }
            result.kind == "image" && bitmap != null -> {
                var scale by remember { mutableFloatStateOf(1f) }
                var offset by remember { mutableStateOf(Offset.Zero) }
                val transformState = rememberTransformableState { zoomChange, panChange, _ ->
                    scale = (scale * zoomChange).coerceIn(1f, 5f)
                    offset = if (scale <= 1.02f) Offset.Zero else offset + panChange
                }
                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .background(Color.Black)
                        .transformable(transformState),
                    contentAlignment = Alignment.Center,
                ) {
                    Image(
                        bitmap = bitmap,
                        contentDescription = entry.name,
                        modifier = Modifier
                            .fillMaxSize()
                            .graphicsLayer(
                                scaleX = scale,
                                scaleY = scale,
                                translationX = offset.x,
                                translationY = offset.y,
                            ),
                    )
                }
            }
            else -> {
                Box(modifier = Modifier.fillMaxSize().padding(28.dp), contentAlignment = Alignment.Center) {
                    Column(
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        Icon(
                            imageVector = if (result.kind == "image") Icons.Default.Image else Icons.AutoMirrored.Filled.InsertDriveFile,
                            contentDescription = null,
                            tint = HerdrColors.Accent,
                            modifier = Modifier.size(52.dp),
                        )
                        Text(
                            text = result.name,
                            color = HerdrColors.TextPrimary,
                            fontSize = 16.sp,
                            fontWeight = FontWeight.SemiBold,
                        )
                        Text(
                            text = "${FsParser.formatSize(result.size)} · ${result.mime}",
                            color = HerdrColors.TextSecondary,
                            fontSize = 12.5.sp,
                        )
                        Text(
                            text = if (result.kind == "image") "图片大于 1.5 MB，下载后可高清查看或保存" else "二进制/多媒体文件，下载后可用手机本机应用打开",
                            color = HerdrColors.TextSecondary,
                            fontSize = 12.sp,
                        )
                        Spacer(Modifier.height(6.dp))
                        when (downloadState) {
                            is FileDownloadUiState.Done -> {
                                Button(
                                    onClick = { onOpenDownloaded(downloadState.saved) },
                                    colors = ButtonDefaults.buttonColors(containerColor = HerdrColors.Green),
                                ) {
                                    Text("打开文件", color = HerdrColors.Background, fontWeight = FontWeight.SemiBold)
                                }
                            }
                            is FileDownloadUiState.Downloading -> {
                                OutlinedButton(onClick = {}, enabled = false) {
                                    Text("下载中…", color = HerdrColors.Accent)
                                }
                            }
                            else -> {
                                Button(
                                    onClick = onDownload,
                                    colors = ButtonDefaults.buttonColors(containerColor = HerdrColors.Accent),
                                ) {
                                    Icon(Icons.Default.Download, contentDescription = null, tint = HerdrColors.Background, modifier = Modifier.size(18.dp))
                                    Spacer(Modifier.width(6.dp))
                                    Text("下载到手机", color = HerdrColors.Background, fontWeight = FontWeight.SemiBold)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

private fun fileIconAndColor(entry: FsEntry): Pair<ImageVector, Color> {
    if (entry.isPrivate) return Icons.Default.Lock to HerdrColors.TextSecondary
    if (entry.isDir) return Icons.Default.Folder to HerdrColors.Amber
    val ext = entry.name.substringAfterLast('.', "").lowercase()
    return when (ext) {
        "png", "jpg", "jpeg", "webp", "gif", "heic", "svg" -> Icons.Default.Image to HerdrColors.Green
        "kt", "kts", "java", "swift", "ex", "exs", "ts", "tsx", "js", "jsx", "py", "rs", "go", "c", "cpp", "h", "sh", "zsh", "html", "css" ->
            Icons.Default.Code to HerdrColors.Accent
        "md", "txt", "log", "json", "yaml", "yml", "toml", "xml", "csv" ->
            Icons.Default.Description to HerdrColors.Purple
        else -> Icons.AutoMirrored.Filled.InsertDriveFile to HerdrColors.TextSecondary
    }
}
