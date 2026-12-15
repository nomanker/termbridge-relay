package dev.termbridge.herdr.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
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
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.filled.Language
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Computer
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.DesktopMac
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.FolderOpen
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Terminal
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.FilterChipDefaults
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.SwipeToDismissBox
import androidx.compose.material3.SwipeToDismissBoxValue
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberSwipeToDismissBoxState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.termbridge.herdr.data.AndroidUpdateState
import dev.termbridge.herdr.herdr.HerdrPane
import dev.termbridge.herdr.herdr.HerdrWorkspace
import dev.termbridge.herdr.network.ConnectionState
import dev.termbridge.herdr.network.RemoteHost
import java.net.URI

@Composable
fun WorkspacesScreen(
    state: AppUiState,
    listState: LazyListState = rememberLazyListState(),
    onSelectProfile: (String) -> Unit,
    onSelectHost: (RemoteHost) -> Unit,
    onRefresh: () -> Unit,
    onOpenSettings: () -> Unit,
    onOpenFiles: () -> Unit,
    onOpenDesktop: () -> Unit,
    onOpenDevPreview: () -> Unit,
    onOpenPane: (HerdrPane) -> Unit,
    onCreateWorkspace: (label: String, cwd: String) -> Unit,
    onRenameWorkspace: (workspaceId: String, newLabel: String) -> Unit,
    onCloseWorkspace: (workspaceId: String) -> Unit,
    onCreateTab: (workspaceId: String, label: String, cwd: String) -> Unit,
    onRenameTab: (pane: HerdrPane, newLabel: String) -> Unit,
    onCloseTab: (pane: HerdrPane) -> Unit,
    onClearSharedImages: () -> Unit,
    onInstallUpdate: () -> Unit,
) {
    var showCreateWorkspaceDialog by remember { mutableStateOf(false) }
    var renameWorkspaceTarget by remember { mutableStateOf<HerdrWorkspace?>(null) }
    var deleteWorkspaceTarget by remember { mutableStateOf<HerdrWorkspace?>(null) }
    var createTabWorkspace by remember { mutableStateOf<HerdrWorkspace?>(null) }
    var renameTabTarget by remember { mutableStateOf<HerdrPane?>(null) }
    var deleteTabTarget by remember { mutableStateOf<HerdrPane?>(null) }
    val activeUrlForHost = state.discovery.resolvedRelayUrl.ifBlank { state.config.relayUrl }
    val relayDisplay = state.discovery.relayName.ifBlank {
        runCatching { URI(activeUrlForHost).host }.getOrNull().orEmpty().ifBlank { "Relay" }
    }
    val profilePrefix = state.config.displayProfileName
    val statusColor = when (state.discovery.connectionState) {
        ConnectionState.CONNECTED -> HerdrColors.Green
        ConnectionState.CONNECTING -> HerdrColors.Amber
        ConnectionState.ERROR -> HerdrColors.Red
        ConnectionState.DISCONNECTED -> HerdrColors.TextSecondary
    }
    val statusLabel = when (state.discovery.connectionState) {
        ConnectionState.CONNECTED -> "$profilePrefix · $relayDisplay"
        ConnectionState.CONNECTING -> state.discovery.error?.let { "$profilePrefix · 重连中 ($it)" }
            ?: if (state.config.usesDynamicDiscovery) "$profilePrefix · 正在解析地址..." else "$profilePrefix · 正在连接..."
        ConnectionState.ERROR -> "$profilePrefix · ${state.discovery.error ?: "连接错误"}"
        ConnectionState.DISCONNECTED -> "$profilePrefix · 未连接"
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(HerdrColors.Background)
            .statusBarsPadding()
            .navigationBarsPadding(),
    ) {
        // Top header bar
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(HerdrColors.Surface)
                .padding(horizontal = 16.dp, vertical = 12.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = "Herdr 工作区",
                    color = HerdrColors.TextPrimary,
                    fontSize = 18.sp,
                    fontWeight = FontWeight.Bold,
                )
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Box(
                        modifier = Modifier
                            .size(8.dp)
                            .clip(CircleShape)
                            .background(statusColor)
                    )
                    Text(
                        text = statusLabel,
                        color = HerdrColors.TextSecondary,
                        fontSize = 12.sp,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
            if (state.selectedHost != null) {
                IconButton(onClick = onOpenFiles) {
                    Icon(
                        imageVector = Icons.Default.FolderOpen,
                        contentDescription = "浏览电脑文件",
                        tint = HerdrColors.Amber,
                    )
                }
                IconButton(onClick = onOpenDevPreview) {
                    Icon(imageVector = Icons.Default.Language, contentDescription = "电脑开发预览")
                }
                IconButton(onClick = onOpenDesktop) {
                    Icon(
                        imageVector = Icons.Default.DesktopMac,
                        contentDescription = "远程桌面",
                        tint = HerdrColors.Green,
                    )
                }
                IconButton(onClick = { showCreateWorkspaceDialog = true }) {
                    Icon(
                        imageVector = Icons.Default.Add,
                        contentDescription = "新建工作区",
                        tint = HerdrColors.Accent,
                    )
                }
            }
            IconButton(onClick = onRefresh) {
                Icon(
                    imageVector = Icons.Default.Refresh,
                    contentDescription = "刷新",
                    tint = HerdrColors.TextPrimary,
                )
            }
            IconButton(onClick = onOpenSettings) {
                Icon(
                    imageVector = Icons.Default.Settings,
                    contentDescription = "配对设置",
                    tint = HerdrColors.TextPrimary,
                )
            }
        }

        HorizontalDivider(color = HerdrColors.Border)

        if (state.profiles.size > 1) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(HerdrColors.Surface)
                    .horizontalScroll(rememberScrollState())
                    .padding(horizontal = 12.dp, vertical = 6.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                for (profile in state.profiles) {
                    val selected = profile.id == state.activeProfileId
                    FilterChip(
                        selected = selected,
                        onClick = { onSelectProfile(profile.id) },
                        label = {
                            Text(
                                text = if (profile.usesDynamicDiscovery) "${profile.displayProfileName} · 动态" else profile.displayProfileName,
                                fontSize = 12.sp,
                                maxLines = 1,
                            )
                        },
                        colors = FilterChipDefaults.filterChipColors(
                            selectedContainerColor = HerdrColors.Green.copy(alpha = 0.2f),
                            selectedLabelColor = HerdrColors.Green,
                        ),
                    )
                }
            }
            HorizontalDivider(color = HerdrColors.Border)
        }

        when (val upd = state.updateState) {
            is AndroidUpdateState.Available -> {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .background(HerdrColors.Green.copy(alpha = 0.14f))
                        .clickable(onClick = onInstallUpdate)
                        .padding(horizontal = 14.dp, vertical = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        text = "发现新版本 v${upd.info.version} · 点击一键下载更新",
                        color = HerdrColors.Green,
                        fontSize = 12.5.sp,
                        fontWeight = FontWeight.Medium,
                        modifier = Modifier.weight(1f),
                    )
                    Text(
                        text = "更新",
                        color = HerdrColors.Background,
                        fontSize = 11.5.sp,
                        fontWeight = FontWeight.SemiBold,
                        modifier = Modifier
                            .clip(RoundedCornerShape(999.dp))
                            .background(HerdrColors.Green)
                            .padding(horizontal = 10.dp, vertical = 4.dp),
                    )
                }
                HorizontalDivider(color = HerdrColors.Border)
            }

            is AndroidUpdateState.Downloading -> {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .background(HerdrColors.Surface)
                        .padding(horizontal = 14.dp, vertical = 8.dp),
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    val pct = upd.progress?.let { "${(it * 100).toInt()}%" } ?: "..."
                    Text(
                        text = "正在下载 v${upd.info.version} ($pct)",
                        color = HerdrColors.Accent,
                        fontSize = 12.sp,
                    )
                    if (upd.progress != null) {
                        LinearProgressIndicator(
                            progress = { upd.progress },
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
                HorizontalDivider(color = HerdrColors.Border)
            }

            else -> Unit
        }

        if (state.queuedSharedImages.isNotEmpty()) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(HerdrColors.Accent.copy(alpha = 0.16f))
                    .padding(horizontal = 14.dp, vertical = 10.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = "已收到 ${state.queuedSharedImages.size} 张待发送图片 — 点选任意窗口进入即可自动上传",
                    color = HerdrColors.Accent,
                    fontSize = 12.5.sp,
                    modifier = Modifier.weight(1f),
                )
                Text(
                    text = "取消",
                    color = HerdrColors.TextSecondary,
                    fontSize = 12.sp,
                    modifier = Modifier
                        .clickable(onClick = onClearSharedImages)
                        .padding(horizontal = 8.dp, vertical = 4.dp),
                )
            }
            HorizontalDivider(color = HerdrColors.Border)
        }

        // Online host switcher strip
        if (state.discovery.hosts.isNotEmpty()) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(HerdrColors.Surface.copy(alpha = 0.7f))
                    .horizontalScroll(rememberScrollState())
                    .padding(horizontal = 12.dp, vertical = 8.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                for (host in state.discovery.hosts) {
                    val selected = host.hostId == state.selectedHostId
                    FilterChip(
                        selected = selected,
                        onClick = { if (host.isHerdrTunnel) onSelectHost(host) },
                        enabled = host.isHerdrTunnel,
                        label = {
                            Text(
                                text = if (host.isHerdrTunnel) host.name else "${host.name} (非 Herdr)",
                                fontSize = 12.5.sp,
                                maxLines = 1,
                            )
                        },
                        leadingIcon = {
                            Icon(
                                imageVector = Icons.Default.Computer,
                                contentDescription = null,
                                modifier = Modifier.size(16.dp),
                            )
                        },
                        colors = FilterChipDefaults.filterChipColors(
                            selectedContainerColor = HerdrColors.Accent.copy(alpha = 0.2f),
                            selectedLabelColor = HerdrColors.Accent,
                            selectedLeadingIconColor = HerdrColors.Accent,
                        ),
                    )
                }
            }
            HorizontalDivider(color = HerdrColors.Border)
        }

        // Body content
        Box(modifier = Modifier.fillMaxSize()) {
            when {
                state.discovery.connectionState == ConnectionState.ERROR -> {
                    EmptyStateMessage(
                        title = "无法连接 Relay",
                        subtitle = state.discovery.error ?: "请检查网络或配对设置",
                    )
                }

                state.discovery.hosts.isEmpty() && state.discovery.connectionState == ConnectionState.CONNECTED -> {
                    EmptyStateMessage(
                        title = "暂无在线电脑",
                        subtitle = "请确保 Mac 上的 TermBridge Herdr.app 已开启“共享本机 Herdr”并连接到同一中继。",
                    )
                }

                state.herdrHosts.isEmpty() && state.discovery.hosts.isNotEmpty() -> {
                    EmptyStateMessage(
                        title = "未发现 Herdr 隧道主机",
                        subtitle = "当前在线的主机不是 TermBridge Herdr 隧道端（hostId 需以 herdr- 开头）。",
                    )
                }

                state.snapshotLoading && state.snapshot == null -> {
                    Column(
                        modifier = Modifier.align(Alignment.Center),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        CircularProgressIndicator(color = HerdrColors.Accent)
                        Text(
                            text = "正在读取 ${state.selectedHost?.name ?: "远端主机"} 的 Herdr 状态...",
                            color = HerdrColors.TextSecondary,
                            fontSize = 13.sp,
                        )
                    }
                }

                state.snapshotError != null && state.snapshot == null -> {
                    EmptyStateMessage(
                        title = "读取 Herdr 失败",
                        subtitle = state.snapshotError,
                    )
                }

                state.snapshot != null && state.snapshot.workspaces.isEmpty() -> {
                    EmptyStateMessage(
                        title = "Herdr 中暂无打开的 Pane",
                        subtitle = "在 Mac 上打开 Herdr 工作区后点击右上角刷新。",
                    )
                }

                state.snapshot != null -> {
                    LazyColumn(
                        state = listState,
                        modifier = Modifier.fillMaxSize(),
                        contentPadding = PaddingValues(14.dp),
                        verticalArrangement = Arrangement.spacedBy(14.dp),
                    ) {
                        if (state.snapshotError != null) {
                            item {
                                Surface(
                                    color = HerdrColors.Red.copy(alpha = 0.14f),
                                    shape = RoundedCornerShape(10.dp),
                                    modifier = Modifier.fillMaxWidth(),
                                ) {
                                    Text(
                                        text = "上次刷新失败: ${state.snapshotError}",
                                        color = HerdrColors.Red,
                                        fontSize = 12.sp,
                                        modifier = Modifier.padding(10.dp),
                                    )
                                }
                            }
                        }
                        items(state.snapshot.workspaces, key = { it.workspaceId }) { workspace ->
                            WorkspaceCard(
                                workspace = workspace,
                                lastOpenedPaneId = state.lastOpenedPaneId,
                                onOpenPane = onOpenPane,
                                onRenameWorkspace = { renameWorkspaceTarget = workspace },
                                onRequestDeleteWorkspace = { deleteWorkspaceTarget = workspace },
                                onCreateTab = { createTabWorkspace = workspace },
                                onRenameTab = { pane -> renameTabTarget = pane },
                                onRequestDeleteTab = { pane -> deleteTabTarget = pane },
                            )
                        }
                        item { Spacer(modifier = Modifier.height(12.dp)) }
                    }
                }
            }
        }
    }

    if (showCreateWorkspaceDialog) {
        var wsLabel by remember { mutableStateOf("") }
        var wsCwd by remember { mutableStateOf("") }
        AlertDialog(
            onDismissRequest = { showCreateWorkspaceDialog = false },
            containerColor = HerdrColors.Surface,
            title = { Text("新建 Herdr 工作区", color = HerdrColors.TextPrimary, fontSize = 16.sp) },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    OutlinedTextField(
                        value = wsLabel,
                        onValueChange = { wsLabel = it },
                        label = { Text("工作区名称（可选）") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                    OutlinedTextField(
                        value = wsCwd,
                        onValueChange = { wsCwd = it },
                        label = { Text("工作目录（可选，如 ~/workspace）") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                }
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        showCreateWorkspaceDialog = false
                        onCreateWorkspace(wsLabel.trim(), wsCwd.trim())
                    },
                ) {
                    Text("创建并打开")
                }
            },
            dismissButton = {
                TextButton(onClick = { showCreateWorkspaceDialog = false }) { Text("取消") }
            },
        )
    }

    renameWorkspaceTarget?.let { ws ->
        var text by remember(ws.workspaceId) { mutableStateOf(ws.label) }
        AlertDialog(
            onDismissRequest = { renameWorkspaceTarget = null },
            containerColor = HerdrColors.Surface,
            title = { Text("重命名工作区", color = HerdrColors.TextPrimary, fontSize = 16.sp) },
            text = {
                OutlinedTextField(
                    value = text,
                    onValueChange = { text = it },
                    label = { Text("工作区名称") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
            },
            confirmButton = {
                TextButton(
                    enabled = text.isNotBlank(),
                    onClick = {
                        val next = text.trim()
                        renameWorkspaceTarget = null
                        onRenameWorkspace(ws.workspaceId, next)
                    },
                ) { Text("保存") }
            },
            dismissButton = {
                TextButton(onClick = { renameWorkspaceTarget = null }) { Text("取消") }
            },
        )
    }

    createTabWorkspace?.let { ws ->
        val defaultCwd = ws.panes.firstOrNull { !it.cwd.isNullOrBlank() }?.cwd.orEmpty()
        var tabLabel by remember(ws.workspaceId) { mutableStateOf("") }
        var tabCwd by remember(ws.workspaceId) { mutableStateOf(defaultCwd) }
        AlertDialog(
            onDismissRequest = { createTabWorkspace = null },
            containerColor = HerdrColors.Surface,
            title = { Text("在「${ws.label}」新建 Tab", color = HerdrColors.TextPrimary, fontSize = 16.sp) },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    OutlinedTextField(
                        value = tabLabel,
                        onValueChange = { tabLabel = it },
                        label = { Text("Tab 名称（可选）") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                    OutlinedTextField(
                        value = tabCwd,
                        onValueChange = { tabCwd = it },
                        label = { Text("工作目录（可选）") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                }
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        createTabWorkspace = null
                        onCreateTab(ws.workspaceId, tabLabel.trim(), tabCwd.trim())
                    },
                ) { Text("新建并进入") }
            },
            dismissButton = {
                TextButton(onClick = { createTabWorkspace = null }) { Text("取消") }
            },
        )
    }

    renameTabTarget?.let { pane ->
        var text by remember(pane.paneId) { mutableStateOf(pane.displayTitle) }
        AlertDialog(
            onDismissRequest = { renameTabTarget = null },
            containerColor = HerdrColors.Surface,
            title = { Text("重命名 Tab", color = HerdrColors.TextPrimary, fontSize = 16.sp) },
            text = {
                OutlinedTextField(
                    value = text,
                    onValueChange = { text = it },
                    label = { Text("Tab 名称") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
            },
            confirmButton = {
                TextButton(
                    enabled = text.isNotBlank(),
                    onClick = {
                        val next = text.trim()
                        renameTabTarget = null
                        onRenameTab(pane, next)
                    },
                ) { Text("保存") }
            },
            dismissButton = {
                TextButton(onClick = { renameTabTarget = null }) { Text("取消") }
            },
        )
    }

    deleteTabTarget?.let { pane ->
        AlertDialog(
            onDismissRequest = { deleteTabTarget = null },
            containerColor = HerdrColors.Surface,
            title = { Text("关闭 Tab？", color = HerdrColors.TextPrimary, fontSize = 16.sp) },
            text = {
                Text(
                    text = "确定关闭「${pane.displayTitle}」（${pane.paneId}）吗？该终端内正在运行的进程会被终止。",
                    color = HerdrColors.TextSecondary,
                    fontSize = 13.5.sp,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        deleteTabTarget = null
                        onCloseTab(pane)
                    },
                ) { Text("关闭", color = HerdrColors.Red) }
            },
            dismissButton = {
                TextButton(onClick = { deleteTabTarget = null }) { Text("取消") }
            },
        )
    }

    deleteWorkspaceTarget?.let { ws ->
        AlertDialog(
            onDismissRequest = { deleteWorkspaceTarget = null },
            containerColor = HerdrColors.Surface,
            title = { Text("关闭工作区？", color = HerdrColors.TextPrimary, fontSize = 16.sp) },
            text = {
                Text(
                    text = "确定关闭工作区「${ws.label}」及其中的 ${ws.panes.size} 个 Tab 吗？",
                    color = HerdrColors.TextSecondary,
                    fontSize = 13.5.sp,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        deleteWorkspaceTarget = null
                        onCloseWorkspace(ws.workspaceId)
                    },
                ) { Text("关闭工作区", color = HerdrColors.Red) }
            },
            dismissButton = {
                TextButton(onClick = { deleteWorkspaceTarget = null }) { Text("取消") }
            },
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun WorkspaceCard(
    workspace: HerdrWorkspace,
    lastOpenedPaneId: String?,
    onOpenPane: (HerdrPane) -> Unit,
    onRenameWorkspace: () -> Unit,
    onRequestDeleteWorkspace: () -> Unit,
    onCreateTab: () -> Unit,
    onRenameTab: (HerdrPane) -> Unit,
    onRequestDeleteTab: (HerdrPane) -> Unit,
) {
    Card(
        colors = CardDefaults.cardColors(containerColor = HerdrColors.Surface),
        border = BorderStroke(1.dp, HerdrColors.Border),
        shape = RoundedCornerShape(14.dp),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column {
            val wsSwipeState = rememberSwipeToDismissBoxState(
                confirmValueChange = { value ->
                    if (value == SwipeToDismissBoxValue.EndToStart) {
                        onRequestDeleteWorkspace()
                    }
                    false
                },
            )
            SwipeToDismissBox(
                state = wsSwipeState,
                enableDismissFromStartToEnd = false,
                enableDismissFromEndToStart = true,
                backgroundContent = {
                    if (wsSwipeState.dismissDirection == SwipeToDismissBoxValue.EndToStart) {
                        SwipeDeleteBackground(label = "删除工作区")
                    }
                },
            ) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .background(HerdrColors.SurfaceElevated)
                        .padding(start = 14.dp, end = 8.dp, top = 6.dp, bottom = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        text = workspace.label,
                        color = HerdrColors.TextPrimary,
                        fontSize = 14.sp,
                        fontWeight = FontWeight.SemiBold,
                        modifier = Modifier.weight(1f),
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    IconButton(
                        onClick = onRenameWorkspace,
                        modifier = Modifier.size(32.dp),
                    ) {
                        Icon(
                            imageVector = Icons.Default.Edit,
                            contentDescription = "重命名工作区",
                            tint = HerdrColors.TextSecondary,
                            modifier = Modifier.size(16.dp),
                        )
                    }
                    Spacer(modifier = Modifier.width(4.dp))
                    Surface(
                        color = HerdrColors.Accent.copy(alpha = 0.16f),
                        shape = RoundedCornerShape(999.dp),
                        modifier = Modifier
                            .clip(RoundedCornerShape(999.dp))
                            .clickable(onClick = onCreateTab),
                    ) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(2.dp),
                            modifier = Modifier.padding(horizontal = 9.dp, vertical = 4.dp),
                        ) {
                            Icon(
                                imageVector = Icons.Default.Add,
                                contentDescription = null,
                                tint = HerdrColors.Accent,
                                modifier = Modifier.size(14.dp),
                            )
                            Text(
                                text = "Tab",
                                color = HerdrColors.Accent,
                                fontSize = 11.5.sp,
                                fontWeight = FontWeight.Medium,
                            )
                        }
                    }
                }
            }

            workspace.panes.forEachIndexed { index, pane ->
                if (index > 0) {
                    HorizontalDivider(color = HerdrColors.Border.copy(alpha = 0.6f))
                }
                val paneSwipeState = rememberSwipeToDismissBoxState(
                    confirmValueChange = { value ->
                        if (value == SwipeToDismissBoxValue.EndToStart) {
                            onRequestDeleteTab(pane)
                        }
                        false
                    },
                )
                SwipeToDismissBox(
                    state = paneSwipeState,
                    enableDismissFromStartToEnd = false,
                    enableDismissFromEndToStart = true,
                    backgroundContent = {
                        if (paneSwipeState.dismissDirection == SwipeToDismissBoxValue.EndToStart) {
                            SwipeDeleteBackground(label = "关闭 Tab")
                        }
                    },
                ) {
                    val isLastOpened = pane.paneId == lastOpenedPaneId
                    Box(
                        modifier = Modifier
                            .background(HerdrColors.Surface)
                            .then(
                                if (isLastOpened) Modifier.background(HerdrColors.Accent.copy(alpha = 0.10f))
                                else Modifier
                            )
                    ) {
                        PaneRow(
                            pane = pane,
                            onClick = { onOpenPane(pane) },
                            onRename = { onRenameTab(pane) },
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun SwipeDeleteBackground(label: String) {
    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(HerdrColors.Red.copy(alpha = 0.85f))
            .padding(horizontal = 18.dp),
        contentAlignment = Alignment.CenterEnd,
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Icon(
                imageVector = Icons.Default.Delete,
                contentDescription = label,
                tint = Color.White,
                modifier = Modifier.size(18.dp),
            )
            Text(
                text = label,
                color = Color.White,
                fontSize = 12.5.sp,
                fontWeight = FontWeight.SemiBold,
            )
        }
    }
}

@Composable
private fun PaneRow(
    pane: HerdrPane,
    onClick: () -> Unit,
    onRename: () -> Unit,
) {
    val (statusText, statusColor) = formatPaneStatus(pane.status)

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .padding(horizontal = 14.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(
            modifier = Modifier
                .size(36.dp)
                .clip(RoundedCornerShape(10.dp))
                .background(HerdrColors.SurfaceElevated),
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                imageVector = Icons.Default.Terminal,
                contentDescription = null,
                tint = statusColor,
                modifier = Modifier.size(18.dp),
            )
        }

        Spacer(modifier = Modifier.width(12.dp))

        Column(modifier = Modifier.weight(1f)) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Text(
                    text = pane.displayTitle,
                    color = HerdrColors.TextPrimary,
                    fontSize = 14.5.sp,
                    fontWeight = FontWeight.Medium,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f, fill = false),
                )
                if (!pane.agent.isNullOrBlank()) {
                    Surface(
                        color = HerdrColors.Purple.copy(alpha = 0.16f),
                        shape = RoundedCornerShape(6.dp),
                    ) {
                        Text(
                            text = pane.agent,
                            color = HerdrColors.Purple,
                            fontSize = 10.5.sp,
                            fontFamily = FontFamily.Monospace,
                            modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
                        )
                    }
                }
            }

            if (!pane.subtitle.isNullOrBlank()) {
                Spacer(modifier = Modifier.height(2.dp))
                Text(
                    text = pane.subtitle,
                    color = HerdrColors.TextSecondary.copy(alpha = 0.85f),
                    fontSize = 12.sp,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }

            Spacer(modifier = Modifier.height(3.dp))

            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    text = pane.paneId,
                    color = HerdrColors.TextSecondary,
                    fontSize = 11.5.sp,
                    fontFamily = FontFamily.Monospace,
                )
                if (!pane.shortCwd.isNullOrBlank()) {
                    Text(
                        text = pane.shortCwd!!,
                        color = HerdrColors.TextSecondary,
                        fontSize = 11.5.sp,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
        }

        Spacer(modifier = Modifier.width(4.dp))

        IconButton(
            onClick = onRename,
            modifier = Modifier.size(32.dp),
        ) {
            Icon(
                imageVector = Icons.Default.Edit,
                contentDescription = "重命名 Tab",
                tint = HerdrColors.TextSecondary,
                modifier = Modifier.size(16.dp),
            )
        }

        Spacer(modifier = Modifier.width(4.dp))

        Surface(
            color = statusColor.copy(alpha = 0.15f),
            shape = RoundedCornerShape(999.dp),
        ) {
            Text(
                text = statusText,
                color = statusColor,
                fontSize = 11.sp,
                fontWeight = FontWeight.Medium,
                modifier = Modifier.padding(horizontal = 9.dp, vertical = 4.dp),
            )
        }
    }
}

@Composable
private fun EmptyStateMessage(
    title: String,
    subtitle: String,
) {
    Column(
        modifier = Modifier
            .fillMaxSize()
            .padding(32.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center,
    ) {
        Text(
            text = title,
            color = HerdrColors.TextPrimary,
            fontSize = 16.sp,
            fontWeight = FontWeight.SemiBold,
        )
        Spacer(modifier = Modifier.height(8.dp))
        Text(
            text = subtitle,
            color = HerdrColors.TextSecondary,
            fontSize = 13.sp,
            lineHeight = 19.sp,
        )
    }
}

fun formatPaneStatus(raw: String): Pair<String, Color> = when (raw.lowercase()) {
    "working", "running", "thinking" -> "运行中" to HerdrColors.Amber
    "waiting", "needs_input", "approval", "confirm" -> "待确认" to HerdrColors.Accent
    "done", "completed" -> "已完成" to HerdrColors.Green
    "error", "failed" -> "异常" to HerdrColors.Red
    "idle", "ready", "unknown", "" -> "空闲" to HerdrColors.TextSecondary
    else -> raw to HerdrColors.TextSecondary
}
