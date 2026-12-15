package dev.termbridge.herdr.ui

import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.widget.Toast
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.content.MediaType
import androidx.compose.foundation.content.ReceiveContentListener
import androidx.compose.foundation.content.consume
import androidx.compose.foundation.content.contentReceiver
import androidx.compose.foundation.content.hasMediaType
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.clearText
import androidx.compose.foundation.text.input.rememberTextFieldState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.automirrored.filled.WrapText
import androidx.compose.material.icons.filled.AddPhotoAlternate
import androidx.compose.material.icons.filled.ArrowDownward
import androidx.compose.material.icons.filled.AutoAwesome
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.ContentPaste
import androidx.compose.material.icons.filled.Download
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.Error
import androidx.compose.material.icons.filled.FolderOpen
import androidx.compose.material.icons.filled.History
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Terminal
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import kotlinx.coroutines.launch
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.termbridge.herdr.data.FileDownloader
import dev.termbridge.herdr.herdr.FilePathDetector
import dev.termbridge.herdr.herdr.PaneBlock

private data class QuickKey(
    val label: String,
    val herdrKey: String,
    val danger: Boolean = false,
)

private val QUICK_KEYS = listOf(
    QuickKey("Enter", "enter"),
    QuickKey("Esc", "esc"),
    QuickKey("Ctrl+C", "ctrl+c", danger = true),
    QuickKey("Tab", "tab"),
    QuickKey("S-Tab", "shift+tab"),
    QuickKey("↑", "up"),
    QuickKey("↓", "down"),
    QuickKey("PgUp", "pageup"),
    QuickKey("PgDn", "pagedown"),
    QuickKey("←", "left"),
    QuickKey("→", "right"),
    QuickKey("⌫", "backspace"),
    QuickKey("Ctrl+D", "ctrl+d"),
    QuickKey("Ctrl+L", "ctrl+l"),
)

@OptIn(ExperimentalFoundationApi::class, ExperimentalMaterial3Api::class)
@Composable
fun PaneScreen(
    viewer: PaneViewerState,
    configId: String,
    onBack: () -> Unit,
    onToggleChatMode: () -> Unit,
    onLoadMoreChat: () -> Unit,
    onToggleCompactMobile: () -> Unit,
    onToggleMobileWidth: (Int) -> Unit,
    onToggleMode: () -> Unit,
    onLoadMoreHistory: () -> Unit,
    onToggleWrap: () -> Unit,
    onAdjustFont: (Float) -> Unit,
    onRefresh: () -> Unit,
    onPickImages: () -> Unit,
    onAttachImageUris: (List<Uri>) -> Unit,
    onRemoveAttachment: (String) -> Unit,
    onRetryAttachment: (String) -> Unit,
    onDownloadFile: (String) -> Unit,
    onOpenFiles: () -> Unit,
    onRenameTab: (String) -> Unit,
    onSendMessage: (String, Boolean) -> Unit,
    onSendKey: (String) -> Unit,
) {
    val context = LocalContext.current
    val screenWidthDp = LocalConfiguration.current.screenWidthDp
    val idealMobileCols = ((screenWidthDp - 28f) / (viewer.fontSizeSp * 0.61f))
        .toInt()
        .coerceIn(44, 62)
    val inputState = rememberTextFieldState()
    val verticalScroll = rememberScrollState()
    val horizontalScroll = rememberScrollState()
    val coroutineScope = rememberCoroutineScope()
    var hasInitialScrolled by remember(viewer.host.hostId, viewer.pane.paneId) { mutableStateOf(false) }
    var showFilesSheet by remember { mutableStateOf(false) }
    var showRenameDialog by remember { mutableStateOf(false) }

    val currentFileClick by rememberUpdatedState<(String) -> Unit> { remotePath ->
        val existing = viewer.downloads[remotePath]
        if (existing is RemoteDownloadState.Done) {
            if (!FileDownloader.openFile(context, existing.saved)) {
                showFilesSheet = true
            }
        } else {
            showFilesSheet = true
            onDownloadFile(remotePath)
        }
    }

    val currentUrlClick by rememberUpdatedState<(String) -> Unit> { url ->
        runCatching {
            context.startActivity(
                if (dev.termbridge.herdr.browser.DevUrlPolicy.normalize(url) != null) {
                    dev.termbridge.herdr.browser.DevBrowserActivity.createIntent(context, configId, viewer.host.hostId, viewer.host.name, url)
                } else Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            )
        }.onFailure {
            Toast.makeText(context, "无法打开链接: $url", Toast.LENGTH_SHORT).show()
        }
    }

    val receiveContentListener = remember(onAttachImageUris) {
        ReceiveContentListener { transferableContent ->
            if (!transferableContent.hasMediaType(MediaType.Image)) {
                return@ReceiveContentListener transferableContent
            }
            val uris = mutableListOf<Uri>()
            val remaining = transferableContent.consume { item ->
                val uri = item.uri
                if (uri != null) {
                    uris.add(uri)
                    true
                } else {
                    false
                }
            }
            if (uris.isNotEmpty()) {
                onAttachImageUris(uris)
            }
            remaining
        }
    }

    // Auto-scroll to bottom on initial load (waiting for post-layout maxValue > 0),
    // or on live updates ONLY when already near bottom.
    // Never yank the user back to bottom when they deliberately scrolled up to the top.
    LaunchedEffect(
        viewer.host.hostId,
        viewer.pane.paneId,
        viewer.revision,
        viewer.rawText.length,
        viewer.mode,
        viewer.compactMobile,
        verticalScroll.maxValue,
    ) {
        if (viewer.rawText.isEmpty()) return@LaunchedEffect
        val nearBottom = verticalScroll.maxValue - verticalScroll.value < 260
        if (!hasInitialScrolled || (viewer.mode == PaneReadMode.LIVE && nearBottom)) {
            verticalScroll.scrollTo(verticalScroll.maxValue)
            if (verticalScroll.maxValue > 0) {
                hasInitialScrolled = true
            }
        }
    }

    val (statusLabel, statusColor) = formatPaneStatus(viewer.pane.status)

    fun pasteFromSystemClipboard() {
        val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val clip = cm.primaryClip
        if (clip == null || clip.itemCount == 0) {
            Toast.makeText(context, "剪贴板为空", Toast.LENGTH_SHORT).show()
            return
        }
        val imageUris = mutableListOf<Uri>()
        for (i in 0 until clip.itemCount) {
            val uri = clip.getItemAt(i).uri
            if (uri != null) {
                val mime = context.contentResolver.getType(uri).orEmpty()
                if (mime.startsWith("image/") || clip.description.hasMimeType("image/*")) {
                    imageUris.add(uri)
                }
            }
        }
        if (imageUris.isNotEmpty()) {
            onAttachImageUris(imageUris)
            return
        }
        val text = clip.getItemAt(0).coerceToText(context)?.toString().orEmpty()
        if (text.isNotEmpty()) {
            inputState.edit { append(text) }
        } else {
            Toast.makeText(context, "剪贴板里没有可粘贴的文字或图片", Toast.LENGTH_SHORT).show()
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(HerdrColors.Background)
            .statusBarsPadding()
            .navigationBarsPadding()
            .imePadding(),
    ) {
        // Top bar
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(HerdrColors.Surface)
                .padding(horizontal = 4.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            IconButton(onClick = onBack) {
                Icon(
                    imageVector = Icons.AutoMirrored.Filled.ArrowBack,
                    contentDescription = "返回工作区",
                    tint = HerdrColors.TextPrimary,
                )
            }
            Column(
                modifier = Modifier
                    .weight(1f)
                    .clickable { showRenameDialog = true },
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(5.dp),
                ) {
                    Text(
                        text = viewer.pane.displayTitle,
                        color = HerdrColors.TextPrimary,
                        fontSize = 15.sp,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                    Icon(
                        imageVector = Icons.Default.Edit,
                        contentDescription = "重命名 Tab",
                        tint = HerdrColors.TextSecondary.copy(alpha = 0.75f),
                        modifier = Modifier.size(13.dp),
                    )
                    Surface(
                        color = statusColor.copy(alpha = 0.16f),
                        shape = RoundedCornerShape(999.dp),
                    ) {
                        Text(
                            text = statusLabel,
                            color = statusColor,
                            fontSize = 10.sp,
                            modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
                        )
                    }
                }
                Text(
                    text = "${viewer.host.name} · ${viewer.pane.workspaceLabel} · ${viewer.pane.paneId}",
                    color = HerdrColors.TextSecondary,
                    fontSize = 11.5.sp,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }

            // Remote filesystem browser button (opens directly at current pane's cwd)
            IconButton(onClick = onOpenFiles) {
                Icon(
                    imageVector = Icons.Default.FolderOpen,
                    contentDescription = "浏览电脑文件",
                    tint = HerdrColors.Amber,
                )
            }
            // Remote file downloads button
            IconButton(onClick = { showFilesSheet = true }) {
                Box {
                    Icon(
                        imageVector = Icons.Default.Download,
                        contentDescription = "下载远端文件",
                        tint = if (viewer.detectedFiles.isNotEmpty()) HerdrColors.Accent else HerdrColors.TextSecondary,
                    )
                    if (viewer.detectedFiles.isNotEmpty()) {
                        Box(
                            modifier = Modifier
                                .align(Alignment.TopEnd)
                                .size(14.dp)
                                .clip(CircleShape)
                                .background(HerdrColors.Accent),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(
                                text = minOf(viewer.detectedFiles.size, 9).toString(),
                                color = HerdrColors.Background,
                                fontSize = 9.sp,
                                fontWeight = FontWeight.Bold,
                            )
                        }
                    }
                }
            }
            // Mobile Reading vs Raw Terminal mode toggle
            IconButton(onClick = onToggleCompactMobile) {
                Icon(
                    imageVector = if (viewer.compactMobile) Icons.Default.AutoAwesome else Icons.Default.Terminal,
                    contentDescription = if (viewer.compactMobile) "当前：移动精简视图（点此切原始终端）" else "当前：原始终端（点此切移动精简视图）",
                    tint = if (viewer.compactMobile) HerdrColors.Accent else HerdrColors.TextSecondary,
                )
            }
            if (!viewer.compactMobile) {
                IconButton(onClick = onToggleWrap) {
                    Icon(
                        imageVector = Icons.AutoMirrored.Filled.WrapText,
                        contentDescription = "切换自动折行",
                        tint = if (viewer.wrapLines) HerdrColors.Accent else HerdrColors.TextSecondary,
                    )
                }
            }
            IconButton(onClick = onToggleMode) {
                Icon(
                    imageVector = Icons.Default.History,
                    contentDescription = "切换实时/历史",
                    tint = if (viewer.mode == PaneReadMode.HISTORY) HerdrColors.Accent else HerdrColors.TextSecondary,
                )
            }
            IconButton(onClick = onRefresh) {
                Icon(
                    imageVector = Icons.Default.Refresh,
                    contentDescription = "刷新",
                    tint = HerdrColors.TextPrimary,
                )
            }
        }

        // Sub-toolbar: Chat/Terminal switcher + view badge + mobile-width pill + font zoom
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(HerdrColors.SurfaceElevated.copy(alpha = 0.55f))
                .padding(horizontal = 10.dp, vertical = 5.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Surface(
                color = if (viewer.chatMode) HerdrColors.Accent.copy(alpha = 0.22f) else HerdrColors.Surface,
                shape = RoundedCornerShape(999.dp),
                border = BorderStroke(
                    1.dp,
                    if (viewer.chatMode) HerdrColors.Accent.copy(alpha = 0.75f) else HerdrColors.Border,
                ),
                modifier = Modifier
                    .clip(RoundedCornerShape(999.dp))
                    .clickable { onToggleChatMode() },
            ) {
                Text(
                    text = if (viewer.chatMode) "对话 ✓" else "对话",
                    color = if (viewer.chatMode) HerdrColors.Accent else HerdrColors.TextPrimary,
                    fontSize = 11.sp,
                    fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.padding(horizontal = 9.dp, vertical = 2.5.dp),
                )
            }
            Spacer(modifier = Modifier.width(8.dp))
            val modeText = if (viewer.chatMode) {
                val snap = viewer.chatSnapshot
                buildString {
                    append(snap?.provider?.takeIf { it.isNotBlank() }?.uppercase() ?: "对话")
                    if (snap != null && snap.state == "ready") {
                        append(" · ${snap.messages.size}/${snap.total}条")
                    } else if (snap?.state == "pending") {
                        append(" · 新会话")
                    }
                }
            } else {
                buildString {
                    if (viewer.mode == PaneReadMode.LIVE) {
                        append("● 实时 (${viewer.historyLines}行)")
                    } else {
                        append("历史 (${viewer.historyLines}行)")
                    }
                    append(if (viewer.compactMobile) " · 精简" else " · 原始 ${viewer.pane.cols}×${viewer.pane.rows}")
                    viewer.mobileDocument.footerHint?.takeIf { viewer.compactMobile }?.let {
                        append(" · ")
                        append(it)
                    }
                }
            }
            Text(
                text = modeText,
                color = if (viewer.mode == PaneReadMode.LIVE || viewer.chatMode) HerdrColors.TextSecondary else HerdrColors.Accent,
                fontSize = 11.sp,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
            if (!viewer.chatMode) {
                Spacer(modifier = Modifier.width(6.dp))
                val widthPillText = when {
                    viewer.mobileWidthUpdating -> "调整中…"
                    viewer.mobileWidthActive -> "手机宽 ${viewer.mobileWidthCols ?: idealMobileCols}列"
                    else -> "手机宽"
                }
                Surface(
                    color = if (viewer.mobileWidthActive) {
                        HerdrColors.Accent.copy(alpha = 0.18f)
                    } else {
                        HerdrColors.Surface
                    },
                    shape = RoundedCornerShape(999.dp),
                    border = BorderStroke(
                        1.dp,
                        if (viewer.mobileWidthActive) HerdrColors.Accent.copy(alpha = 0.65f) else HerdrColors.Border,
                    ),
                    modifier = Modifier
                        .clip(RoundedCornerShape(999.dp))
                        .clickable(enabled = !viewer.mobileWidthUpdating) {
                            onToggleMobileWidth(idealMobileCols)
                        },
                ) {
                    Text(
                        text = widthPillText,
                        color = if (viewer.mobileWidthActive) HerdrColors.Accent else HerdrColors.TextSecondary,
                        fontSize = 10.5.sp,
                        fontWeight = if (viewer.mobileWidthActive) FontWeight.SemiBold else FontWeight.Medium,
                        modifier = Modifier.padding(horizontal = 8.dp, vertical = 2.dp),
                    )
                }
            }
            Spacer(modifier = Modifier.width(4.dp))
            Text(
                text = "A-",
                color = HerdrColors.TextSecondary,
                fontSize = 12.sp,
                fontWeight = FontWeight.Medium,
                modifier = Modifier
                    .clip(RoundedCornerShape(6.dp))
                    .clickable { onAdjustFont(-1f) }
                    .padding(horizontal = 8.dp, vertical = 2.dp),
            )
            Spacer(modifier = Modifier.width(2.dp))
            Text(
                text = "A+",
                color = HerdrColors.TextSecondary,
                fontSize = 12.sp,
                fontWeight = FontWeight.Medium,
                modifier = Modifier
                    .clip(RoundedCornerShape(6.dp))
                    .clickable { onAdjustFont(1f) }
                    .padding(horizontal = 8.dp, vertical = 2.dp),
            )
        }

        HorizontalDivider(color = HerdrColors.Border)

        if (viewer.error != null) {
            Surface(
                color = HerdrColors.Red.copy(alpha = 0.14f),
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text(
                    text = viewer.error,
                    color = HerdrColors.Red,
                    fontSize = 12.sp,
                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
                )
            }
        }

        // Main output viewport
        Box(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth()
                .background(HerdrColors.Background),
        ) {
            if (viewer.chatMode) {
                AgentChatViewport(
                    snapshot = viewer.chatSnapshot,
                    loading = viewer.chatLoading,
                    pendingMessage = viewer.pendingChatMessage,
                    fontSizeSp = viewer.fontSizeSp,
                    onSwitchToTerminal = onToggleChatMode,
                    onLoadEarlier = onLoadMoreChat,
                    onClickUrl = currentUrlClick,
                    onClickFile = currentFileClick,
                )
            } else if (viewer.loading && viewer.rawText.isEmpty()) {
                CircularProgressIndicator(
                    color = HerdrColors.Accent,
                    modifier = Modifier.align(Alignment.Center),
                )
            } else if (viewer.compactMobile) {
                SelectionContainer {
                    Column(
                        modifier = Modifier
                            .fillMaxSize()
                            .verticalScroll(verticalScroll)
                            .padding(horizontal = 14.dp, vertical = 12.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        // Top pill to load deeper scrollback (800 -> 1600 -> 3000 lines, also works on Codex alt-screen)
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.Center,
                        ) {
                            Surface(
                                color = HerdrColors.Surface,
                                shape = RoundedCornerShape(999.dp),
                                border = BorderStroke(1.dp, HerdrColors.Border),
                                modifier = Modifier
                                    .clip(RoundedCornerShape(999.dp))
                                    .clickable(onClick = onLoadMoreHistory),
                            ) {
                                Text(
                                    text = if (viewer.historyLines < 3000) {
                                        "↑ 加载更多历史记录（当前 ${viewer.historyLines} 行）"
                                    } else {
                                        "已加载最近 ${viewer.historyLines} 行"
                                    },
                                    color = HerdrColors.Accent,
                                    fontSize = 11.5.sp,
                                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 5.dp),
                                )
                            }
                        }

                        for (block in viewer.mobileDocument.blocks) {
                            when (block) {
                                PaneBlock.Divider -> {
                                    HorizontalDivider(
                                        color = HerdrColors.Border.copy(alpha = 0.75f),
                                        thickness = 1.dp,
                                        modifier = Modifier.padding(vertical = 4.dp),
                                    )
                                }

                                is PaneBlock.TaskItem -> {
                                    Surface(
                                        color = HerdrColors.Surface,
                                        shape = RoundedCornerShape(10.dp),
                                        border = BorderStroke(1.dp, HerdrColors.Border.copy(alpha = 0.7f)),
                                        modifier = Modifier.fillMaxWidth(),
                                    ) {
                                        Text(
                                            text = block.text,
                                            color = HerdrColors.TextPrimary,
                                            style = TextStyle(
                                                fontFamily = FontFamily.Monospace,
                                                fontSize = (viewer.fontSizeSp - 0.5f).coerceAtLeast(10f).sp,
                                                lineHeight = (viewer.fontSizeSp * 1.4f).sp,
                                            ),
                                            modifier = Modifier.padding(horizontal = 10.dp, vertical = 7.dp),
                                        )
                                    }
                                }

                                is PaneBlock.TextGroup -> {
                                    val linkedText = remember(block.text) {
                                        FilePathDetector.attachClickableLinks(
                                            source = block.text,
                                            onFileClick = { currentFileClick(it) },
                                            onUrlClick = { currentUrlClick(it) },
                                        )
                                    }
                                    Text(
                                        text = linkedText,
                                        color = HerdrColors.TextPrimary,
                                        style = TextStyle(
                                            fontFamily = FontFamily.Monospace,
                                            fontSize = viewer.fontSizeSp.sp,
                                            lineHeight = (viewer.fontSizeSp * 1.48f).sp,
                                        ),
                                        modifier = Modifier.fillMaxWidth(),
                                    )
                                }
                            }
                        }
                        Spacer(modifier = Modifier.height(6.dp))
                    }
                }
            } else {
                val textModifier = if (viewer.wrapLines) {
                    Modifier
                        .fillMaxSize()
                        .verticalScroll(verticalScroll)
                        .padding(horizontal = 10.dp, vertical = 10.dp)
                } else {
                    Modifier
                        .fillMaxSize()
                        .verticalScroll(verticalScroll)
                        .horizontalScroll(horizontalScroll)
                        .padding(horizontal = 10.dp, vertical = 10.dp)
                }

                val linkedRaw = remember(viewer.content) {
                    FilePathDetector.attachClickableLinks(
                        source = viewer.content,
                        onFileClick = { currentFileClick(it) },
                        onUrlClick = { currentUrlClick(it) },
                    )
                }
                SelectionContainer {
                    Text(
                        text = linkedRaw,
                        color = HerdrColors.TextPrimary,
                        style = TextStyle(
                            fontFamily = FontFamily.Monospace,
                            fontSize = viewer.fontSizeSp.sp,
                            lineHeight = (viewer.fontSizeSp * 1.38f).sp,
                        ),
                        softWrap = viewer.wrapLines,
                        modifier = textModifier,
                    )
                }
            }

            // Floating "Jump to bottom" pill when user scrolled up (terminal mode)
            if (!viewer.chatMode && verticalScroll.maxValue - verticalScroll.value > 260) {
                Surface(
                    color = HerdrColors.SurfaceElevated.copy(alpha = 0.94f),
                    shape = RoundedCornerShape(999.dp),
                    border = BorderStroke(1.dp, HerdrColors.Border),
                    shadowElevation = 4.dp,
                    modifier = Modifier
                        .align(Alignment.BottomEnd)
                        .padding(end = 14.dp, bottom = 12.dp)
                        .clip(RoundedCornerShape(999.dp))
                        .clickable {
                            coroutineScope.launch {
                                verticalScroll.animateScrollTo(verticalScroll.maxValue)
                            }
                        },
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                        modifier = Modifier.padding(horizontal = 11.dp, vertical = 6.dp),
                    ) {
                        Icon(
                            imageVector = Icons.Default.ArrowDownward,
                            contentDescription = "回到底部",
                            tint = HerdrColors.Accent,
                            modifier = Modifier.size(14.dp),
                        )
                        Text(
                            text = if (viewer.mode == PaneReadMode.HISTORY) "回到底部" else "最新",
                            color = HerdrColors.TextPrimary,
                            fontSize = 11.5.sp,
                        )
                    }
                }
            }
        }

        HorizontalDivider(color = HerdrColors.Border)

        // Quick-key bar (terminal mode only; chat mode keeps a clean native composer)
        if (!viewer.chatMode) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(HerdrColors.Surface)
                    .horizontalScroll(rememberScrollState())
                    .padding(horizontal = 10.dp, vertical = 7.dp),
                horizontalArrangement = Arrangement.spacedBy(7.dp),
            ) {
                for (qk in QUICK_KEYS) {
                    Surface(
                        color = if (qk.danger) HerdrColors.Red.copy(alpha = 0.18f) else HerdrColors.SurfaceElevated,
                        shape = RoundedCornerShape(8.dp),
                        modifier = Modifier
                            .clip(RoundedCornerShape(8.dp))
                            .clickable { onSendKey(qk.herdrKey) },
                    ) {
                        Text(
                            text = qk.label,
                            color = if (qk.danger) HerdrColors.Red else HerdrColors.TextPrimary,
                            fontSize = 12.sp,
                            fontFamily = FontFamily.Monospace,
                            fontWeight = FontWeight.Medium,
                            modifier = Modifier.padding(horizontal = 11.dp, vertical = 6.dp),
                        )
                    }
                }
            }
        }

        // Attached image thumbnails strip
        if (viewer.attachments.isNotEmpty()) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(HerdrColors.Surface)
                    .horizontalScroll(rememberScrollState())
                    .padding(horizontal = 10.dp, vertical = 6.dp),
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                for (att in viewer.attachments) {
                    AttachmentThumbnailChip(
                        attachment = att,
                        onRemove = { onRemoveAttachment(att.id) },
                        onRetry = { onRetryAttachment(att.id) },
                    )
                }
            }
        }

        // Native IME composer with ReceiveContent image paste + Gallery + Clipboard paste
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(HerdrColors.Surface)
                .padding(start = 6.dp, end = 8.dp, top = 2.dp, bottom = 10.dp),
            verticalAlignment = Alignment.Bottom,
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            IconButton(
                onClick = onPickImages,
                modifier = Modifier.size(42.dp),
            ) {
                Icon(
                    imageVector = Icons.Default.AddPhotoAlternate,
                    contentDescription = "从相册选图",
                    tint = HerdrColors.TextSecondary,
                )
            }

            IconButton(
                onClick = { pasteFromSystemClipboard() },
                modifier = Modifier.size(42.dp),
            ) {
                Icon(
                    imageVector = Icons.Default.ContentPaste,
                    contentDescription = "粘贴文字或图片",
                    tint = HerdrColors.TextSecondary,
                )
            }

            Box(
                modifier = Modifier
                    .weight(1f)
                    .heightIn(min = 44.dp, max = 120.dp)
                    .clip(RoundedCornerShape(12.dp))
                    .background(HerdrColors.Background)
                    .border(1.dp, HerdrColors.Border, RoundedCornerShape(12.dp))
                    .contentReceiver(receiveContentListener)
                    .padding(horizontal = 12.dp, vertical = 10.dp),
                contentAlignment = Alignment.CenterStart,
            ) {
                if (inputState.text.isEmpty()) {
                    Text(
                        text = if (viewer.attachments.isNotEmpty()) {
                            "输入附言（可直接发送图片）..."
                        } else {
                            "输入消息，或直接粘贴图片..."
                        },
                        color = HerdrColors.TextSecondary,
                        fontSize = 13.5.sp,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                BasicTextField(
                    state = inputState,
                    textStyle = TextStyle(
                        color = HerdrColors.TextPrimary,
                        fontSize = 14.sp,
                        lineHeight = 20.sp,
                    ),
                    cursorBrush = SolidColor(HerdrColors.Accent),
                    lineLimits = TextFieldLineLimits.MultiLine(minHeightInLines = 1, maxHeightInLines = 4),
                    modifier = Modifier.fillMaxWidth(),
                )
            }

            Spacer(modifier = Modifier.width(2.dp))

            val hasUploading = viewer.attachments.any { it.status == AttachmentStatus.UPLOADING }
            Surface(
                color = if (viewer.sending || hasUploading) HerdrColors.SurfaceElevated else HerdrColors.Accent,
                shape = RoundedCornerShape(12.dp),
                modifier = Modifier
                    .height(44.dp)
                    .width(46.dp)
                    .clip(RoundedCornerShape(12.dp))
                    .clickable(enabled = !viewer.sending && !hasUploading) {
                        val toSend = inputState.text.toString()
                        inputState.clearText()
                        onSendMessage(toSend, true)
                    },
            ) {
                Box(contentAlignment = Alignment.Center) {
                    if (viewer.sending || hasUploading) {
                        CircularProgressIndicator(
                            color = HerdrColors.Accent,
                            strokeWidth = 2.dp,
                            modifier = Modifier.size(18.dp),
                        )
                    } else {
                        Icon(
                            imageVector = Icons.AutoMirrored.Filled.Send,
                            contentDescription = "发送",
                            tint = HerdrColors.Background,
                            modifier = Modifier.size(19.dp),
                        )
                    }
                }
            }
        }
    }

    if (showRenameDialog) {
        var newName by remember(viewer.pane.paneId, viewer.pane.displayTitle) {
            mutableStateOf(viewer.pane.displayTitle)
        }
        AlertDialog(
            onDismissRequest = { showRenameDialog = false },
            containerColor = HerdrColors.Surface,
            title = { Text("重命名 Tab", color = HerdrColors.TextPrimary, fontSize = 16.sp) },
            text = {
                OutlinedTextField(
                    value = newName,
                    onValueChange = { newName = it },
                    label = { Text("Tab 名称") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
            },
            confirmButton = {
                TextButton(
                    enabled = newName.isNotBlank(),
                    onClick = {
                        val next = newName.trim()
                        showRenameDialog = false
                        onRenameTab(next)
                    },
                ) { Text("保存") }
            },
            dismissButton = {
                TextButton(onClick = { showRenameDialog = false }) { Text("取消") }
            },
        )
    }

    if (showFilesSheet) {
        val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
        var customPath by remember { mutableStateOf("") }

        ModalBottomSheet(
            onDismissRequest = { showFilesSheet = false },
            sheetState = sheetState,
            containerColor = HerdrColors.Surface,
        ) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 16.dp, vertical = 8.dp)
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Text(
                    text = "下载远端文件",
                    color = HerdrColors.TextPrimary,
                    fontSize = 17.sp,
                    fontWeight = FontWeight.Bold,
                )
                Text(
                    text = "自动识别当前窗口中出现的 Mac 文件路径，下载后保存到手机 Download/TermBridgeHerdr/（私密凭据文件受保护禁止下载）。",
                    color = HerdrColors.TextSecondary,
                    fontSize = 12.sp,
                    lineHeight = 17.sp,
                )

                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    OutlinedTextField(
                        value = customPath,
                        onValueChange = { customPath = it },
                        placeholder = { Text("手动输入 Mac 路径（如 ~/Desktop/a.png）", fontSize = 12.sp) },
                        singleLine = true,
                        modifier = Modifier.weight(1f),
                    )
                    Button(
                        onClick = {
                            val p = customPath.trim()
                            if (p.isNotEmpty()) onDownloadFile(p)
                        },
                        enabled = customPath.trim().isNotEmpty(),
                    ) {
                        Text("下载")
                    }
                }

                // Show custom path download status if initiated
                val customKey = customPath.trim()
                if (customKey.isNotEmpty() && viewer.downloads.containsKey(customKey)) {
                    DownloadStatusBanner(
                        state = viewer.downloads[customKey]!!,
                        onOpen = { saved ->
                            if (!FileDownloader.openFile(context, saved)) {
                                Toast.makeText(context, "已保存到 ${saved.savedLocationLabel}", Toast.LENGTH_LONG).show()
                            }
                        },
                    )
                }

                val detectedByPath = viewer.detectedFiles.associateBy { it.remotePath }
                val extraFromDownloads = viewer.downloads.keys
                    .filterNot { it in detectedByPath }
                    .map { path ->
                        val cleaned = path.trim()
                        val idx = cleaned.lastIndexOf('/')
                        val name = if (idx >= 0 && idx < cleaned.length - 1) cleaned.substring(idx + 1) else cleaned
                        val dir = if (idx > 0) cleaned.substring(0, idx) else ""
                        dev.termbridge.herdr.herdr.DetectedFile(
                            remotePath = cleaned,
                            fileName = name,
                            shortDir = dir,
                        )
                    }
                val displayFiles = extraFromDownloads + viewer.detectedFiles

                if (displayFiles.isEmpty()) {
                    Text(
                        text = "当前窗口输出中暂未检测到文件路径，可在上方手动输入路径下载。",
                        color = HerdrColors.TextSecondary,
                        fontSize = 13.sp,
                        modifier = Modifier.padding(vertical = 12.dp),
                    )
                } else {
                    for (file in displayFiles) {
                        val dlState = viewer.downloads[file.remotePath]
                        Surface(
                            color = HerdrColors.Background,
                            shape = RoundedCornerShape(12.dp),
                            border = BorderStroke(1.dp, HerdrColors.Border),
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            Column(
                                modifier = Modifier.padding(12.dp),
                                verticalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                                ) {
                                    Column(modifier = Modifier.weight(1f)) {
                                        Text(
                                            text = file.fileName,
                                            color = HerdrColors.TextPrimary,
                                            fontSize = 14.sp,
                                            fontWeight = FontWeight.Medium,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                        Text(
                                            text = file.shortDir,
                                            color = HerdrColors.TextSecondary,
                                            fontSize = 11.5.sp,
                                            fontFamily = FontFamily.Monospace,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }

                                    when (dlState) {
                                        is RemoteDownloadState.Downloading -> {
                                            CircularProgressIndicator(
                                                color = HerdrColors.Accent,
                                                strokeWidth = 2.dp,
                                                modifier = Modifier.size(22.dp),
                                            )
                                        }
                                        is RemoteDownloadState.Done -> {
                                            Button(
                                                onClick = {
                                                    if (!FileDownloader.openFile(context, dlState.saved)) {
                                                        Toast.makeText(
                                                            context,
                                                            "已保存到 ${dlState.saved.savedLocationLabel}",
                                                            Toast.LENGTH_LONG,
                                                        ).show()
                                                    }
                                                },
                                            ) {
                                                Icon(
                                                    imageVector = Icons.Default.FolderOpen,
                                                    contentDescription = null,
                                                    modifier = Modifier
                                                        .size(16.dp)
                                                        .padding(end = 4.dp),
                                                )
                                                Text("打开", fontSize = 12.sp)
                                            }
                                        }
                                        else -> {
                                            OutlinedButton(onClick = { onDownloadFile(file.remotePath) }) {
                                                Text(if (dlState is RemoteDownloadState.Failed) "重试" else "下载", fontSize = 12.sp)
                                            }
                                        }
                                    }
                                }

                                if (dlState != null) {
                                    DownloadStatusBanner(
                                        state = dlState,
                                        onOpen = { saved ->
                                            FileDownloader.openFile(context, saved)
                                        },
                                    )
                                }
                            }
                        }
                    }
                }

                Spacer(modifier = Modifier.height(24.dp))
            }
        }
    }
}

@Composable
private fun DownloadStatusBanner(
    state: RemoteDownloadState,
    onOpen: (dev.termbridge.herdr.data.SavedRemoteFile) -> Unit,
) {
    when (state) {
        is RemoteDownloadState.Downloading -> {
            if (state.progress != null) {
                LinearProgressIndicator(
                    progress = { state.progress },
                    color = HerdrColors.Accent,
                    modifier = Modifier.fillMaxWidth(),
                )
            } else {
                LinearProgressIndicator(
                    color = HerdrColors.Accent,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        }
        is RemoteDownloadState.Done -> {
            Text(
                text = "✓ 已保存到 ${state.saved.savedLocationLabel}",
                color = HerdrColors.Green,
                fontSize = 11.5.sp,
                modifier = Modifier.clickable { onOpen(state.saved) },
            )
        }
        is RemoteDownloadState.Failed -> {
            Text(
                text = "失败: ${state.error}",
                color = HerdrColors.Red,
                fontSize = 11.5.sp,
            )
        }
    }
}

@Composable
private fun AttachmentThumbnailChip(
    attachment: PendingAttachment,
    onRemove: () -> Unit,
    onRetry: () -> Unit,
) {
    Box(
        modifier = Modifier
            .size(62.dp)
            .clip(RoundedCornerShape(10.dp))
            .background(HerdrColors.SurfaceElevated)
            .border(
                width = 1.dp,
                color = when (attachment.status) {
                    AttachmentStatus.READY -> HerdrColors.Green
                    AttachmentStatus.FAILED -> HerdrColors.Red
                    AttachmentStatus.UPLOADING -> HerdrColors.Accent
                },
                shape = RoundedCornerShape(10.dp),
            )
            .clickable(enabled = attachment.status == AttachmentStatus.FAILED) { onRetry() },
    ) {
        if (attachment.thumbnail != null) {
            Image(
                bitmap = attachment.thumbnail,
                contentDescription = attachment.displayName,
                contentScale = ContentScale.Crop,
                modifier = Modifier.fillMaxSize(),
            )
        }

        // Status overlay
        when (attachment.status) {
            AttachmentStatus.UPLOADING -> {
                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .background(Color.Black.copy(alpha = 0.45f)),
                    contentAlignment = Alignment.Center,
                ) {
                    CircularProgressIndicator(
                        color = HerdrColors.Accent,
                        strokeWidth = 2.dp,
                        modifier = Modifier.size(22.dp),
                    )
                }
            }

            AttachmentStatus.READY -> {
                Icon(
                    imageVector = Icons.Default.CheckCircle,
                    contentDescription = "已上传到 Mac",
                    tint = HerdrColors.Green,
                    modifier = Modifier
                        .align(Alignment.BottomEnd)
                        .padding(3.dp)
                        .size(16.dp)
                        .background(HerdrColors.Background, CircleShape),
                )
            }

            AttachmentStatus.FAILED -> {
                Icon(
                    imageVector = Icons.Default.Error,
                    contentDescription = attachment.error ?: "上传失败",
                    tint = HerdrColors.Red,
                    modifier = Modifier
                        .align(Alignment.BottomEnd)
                        .padding(3.dp)
                        .size(16.dp)
                        .background(HerdrColors.Background, CircleShape),
                )
            }
        }

        // Remove button
        Box(
            modifier = Modifier
                .align(Alignment.TopEnd)
                .padding(2.dp)
                .size(18.dp)
                .clip(CircleShape)
                .background(Color.Black.copy(alpha = 0.72f))
                .clickable(onClick = onRemove),
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                imageVector = Icons.Default.Close,
                contentDescription = "移除",
                tint = Color.White,
                modifier = Modifier.size(12.dp),
            )
        }
    }
}
