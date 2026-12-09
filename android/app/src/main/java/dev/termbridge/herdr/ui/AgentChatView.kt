package dev.termbridge.herdr.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.widget.Toast
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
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
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.ClickableText
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Build
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.ExpandLess
import androidx.compose.material.icons.filled.ExpandMore
import androidx.compose.material.icons.filled.Schedule
import androidx.compose.material.icons.filled.Terminal
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.termbridge.herdr.herdr.AgentChatBlock
import dev.termbridge.herdr.herdr.AgentChatMessage
import dev.termbridge.herdr.herdr.AgentChatSnapshot

@Composable
fun AgentChatViewport(
    snapshot: AgentChatSnapshot?,
    loading: Boolean,
    pendingMessage: String?,
    fontSizeSp: Float,
    onSwitchToTerminal: () -> Unit,
    onLoadEarlier: () -> Unit,
    onClickUrl: (String) -> Unit,
    onClickFile: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val listState = rememberLazyListState()
    var hasInitialScrolled by remember { mutableStateOf(false) }
    val messages = snapshot?.messages.orEmpty()
    val lastMsgKey = messages.lastOrNull()?.let { "${it.id}:${it.blocks.size}:${it.blocks.lastOrNull().hashCode()}" }
    val totalLayoutItems = listState.layoutInfo.totalItemsCount

    LaunchedEffect(lastMsgKey, pendingMessage, totalLayoutItems) {
        val totalItems = listState.layoutInfo.totalItemsCount
        if (totalItems > 0) {
            val lastVisible = listState.layoutInfo.visibleItemsInfo.lastOrNull()?.index ?: 0
            val nearBottom = totalItems - 1 - lastVisible <= 3 || listState.firstVisibleItemIndex == 0
            if (!hasInitialScrolled || nearBottom) {
                listState.scrollToItem(index = totalItems - 1, scrollOffset = 100_000)
                hasInitialScrolled = true
            }
        }
    }

    Box(
        modifier = modifier
            .fillMaxSize()
            .background(HerdrColors.Background),
    ) {
        when {
            loading && snapshot == null -> {
                CircularProgressIndicator(
                    color = HerdrColors.Accent,
                    modifier = Modifier.align(Alignment.Center),
                )
            }

            snapshot == null || snapshot.state == "unsupported" || snapshot.state == "unavailable" -> {
                Column(
                    modifier = Modifier
                        .align(Alignment.Center)
                        .padding(horizontal = 28.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    Icon(
                        imageVector = Icons.Default.Terminal,
                        contentDescription = null,
                        tint = HerdrColors.TextSecondary,
                        modifier = Modifier.size(36.dp),
                    )
                    Text(
                        text = snapshot?.reason ?: "当前会话暂不支持对话视图，请切回终端视图",
                        color = HerdrColors.TextSecondary,
                        fontSize = 14.sp,
                    )
                    OutlinedButton(onClick = onSwitchToTerminal) {
                        Text("切回终端视图", color = HerdrColors.Accent)
                    }
                }
            }

            else -> {
                Column(modifier = Modifier.fillMaxSize()) {
                    if (snapshot.agentStatus.equals("blocked", ignoreCase = true)) {
                        Surface(
                            color = HerdrColors.Amber.copy(alpha = 0.16f),
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable { onSwitchToTerminal() },
                        ) {
                            Row(
                                modifier = Modifier.padding(horizontal = 14.dp, vertical = 8.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                Icon(
                                    imageVector = Icons.Default.Warning,
                                    contentDescription = null,
                                    tint = HerdrColors.Amber,
                                    modifier = Modifier.size(16.dp),
                                )
                                Text(
                                    text = "Agent 正在等待确认或选择 — 点此切回终端操作",
                                    color = HerdrColors.Amber,
                                    fontSize = 12.sp,
                                    fontWeight = FontWeight.Medium,
                                )
                            }
                        }
                    }

                    if (messages.isEmpty() && pendingMessage == null) {
                        Box(
                            modifier = Modifier
                                .weight(1f)
                                .fillMaxWidth(),
                            contentAlignment = Alignment.Center,
                        ) {
                            Column(
                                horizontalAlignment = Alignment.CenterHorizontally,
                                verticalArrangement = Arrangement.spacedBy(6.dp),
                                modifier = Modifier.padding(24.dp),
                            ) {
                                Text(
                                    text = "${snapshot.provider.uppercase()} 新对话已就绪",
                                    color = HerdrColors.TextPrimary,
                                    fontSize = 15.sp,
                                    fontWeight = FontWeight.SemiBold,
                                )
                                Text(
                                    text = "直接在下方输入框发消息即可开始对话",
                                    color = HerdrColors.TextSecondary,
                                    fontSize = 13.sp,
                                )
                            }
                        }
                    } else {
                        SelectionContainer(modifier = Modifier.weight(1f)) {
                            LazyColumn(
                                state = listState,
                                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 12.dp),
                                verticalArrangement = Arrangement.spacedBy(10.dp),
                                modifier = Modifier.fillMaxSize(),
                            ) {
                                if (snapshot.hasMore) {
                                    item(key = "_load_more") {
                                        Box(
                                            modifier = Modifier.fillMaxWidth(),
                                            contentAlignment = Alignment.Center,
                                        ) {
                                            Surface(
                                                color = HerdrColors.Surface,
                                                shape = RoundedCornerShape(999.dp),
                                                border = BorderStroke(1.dp, HerdrColors.Border),
                                                modifier = Modifier
                                                    .clip(RoundedCornerShape(999.dp))
                                                    .clickable { onLoadEarlier() },
                                            ) {
                                                Text(
                                                    text = "加载更早对话（当前 ${messages.size}/${snapshot.total}）",
                                                    color = HerdrColors.Accent,
                                                    fontSize = 11.5.sp,
                                                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 5.dp),
                                                )
                                            }
                                        }
                                    }
                                }

                                items(messages, key = { it.id }) { msg ->
                                    ChatMessageBubble(
                                        message = msg,
                                        fontSizeSp = fontSizeSp,
                                        onClickUrl = onClickUrl,
                                        onClickFile = onClickFile,
                                    )
                                }

                                if (!pendingMessage.isNullOrBlank()) {
                                    item(key = "_pending_user") {
                                        Row(
                                            modifier = Modifier.fillMaxWidth(),
                                            horizontalArrangement = Arrangement.End,
                                        ) {
                                            Surface(
                                                color = HerdrColors.Accent.copy(alpha = 0.14f),
                                                shape = RoundedCornerShape(14.dp, 14.dp, 4.dp, 14.dp),
                                                border = BorderStroke(1.dp, HerdrColors.Accent.copy(alpha = 0.45f)),
                                                modifier = Modifier.widthIn(max = 320.dp),
                                            ) {
                                                Column(
                                                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 9.dp),
                                                    verticalArrangement = Arrangement.spacedBy(4.dp),
                                                ) {
                                                    Text(
                                                        text = pendingMessage,
                                                        color = HerdrColors.TextPrimary,
                                                        fontSize = (fontSizeSp + 1f).sp,
                                                        lineHeight = (fontSizeSp + 6f).sp,
                                                    )
                                                    Text(
                                                        text = "已送达终端，等待记录同步…",
                                                        color = HerdrColors.TextSecondary,
                                                        fontSize = 10.sp,
                                                    )
                                                }
                                            }
                                        }
                                    }
                                }

                                if (snapshot.agentStatus.equals("working", ignoreCase = true)) {
                                    item(key = "_working_indicator") {
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .padding(vertical = 4.dp, horizontal = 4.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                                        ) {
                                            CircularProgressIndicator(
                                                color = HerdrColors.Accent,
                                                strokeWidth = 2.dp,
                                                modifier = Modifier.size(14.dp),
                                            )
                                            Text(
                                                text = "${snapshot.provider.uppercase()} 正在思考与执行中…",
                                                color = HerdrColors.TextSecondary,
                                                fontSize = 12.sp,
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun ChatMessageBubble(
    message: AgentChatMessage,
    fontSizeSp: Float,
    onClickUrl: (String) -> Unit,
    onClickFile: (String) -> Unit,
) {
    when (message.role) {
        "user" -> {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.End,
            ) {
                Surface(
                    color = HerdrColors.Accent.copy(alpha = 0.2f),
                    shape = RoundedCornerShape(14.dp, 14.dp, 4.dp, 14.dp),
                    border = BorderStroke(1.dp, HerdrColors.Accent.copy(alpha = 0.45f)),
                    modifier = Modifier.widthIn(max = 330.dp),
                ) {
                    Column(
                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 9.dp),
                        verticalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        for (b in message.blocks) {
                            if (b is AgentChatBlock.Text) {
                                Text(
                                    text = b.text,
                                    color = HerdrColors.TextPrimary,
                                    fontSize = (fontSizeSp + 1f).sp,
                                    lineHeight = (fontSizeSp + 6.5f).sp,
                                )
                            }
                        }
                    }
                }
            }
        }

        "system" -> {
            Surface(
                color = HerdrColors.Red.copy(alpha = 0.12f),
                shape = RoundedCornerShape(10.dp),
                border = BorderStroke(1.dp, HerdrColors.Red.copy(alpha = 0.35f)),
                modifier = Modifier.fillMaxWidth(),
            ) {
                Column(modifier = Modifier.padding(horizontal = 10.dp, vertical = 7.dp)) {
                    for (b in message.blocks) {
                        if (b is AgentChatBlock.Text) {
                            Text(
                                text = b.text,
                                color = HerdrColors.Red,
                                fontSize = 12.sp,
                            )
                        }
                    }
                }
            }
        }

        else -> {
            val grouped = remember(message.blocks) { groupAssistantBlocks(message.blocks) }
            val toolsOnly = grouped.all { it is AssistantDisplayGroup.Tools }
            if (toolsOnly) {
                Column(
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    for (g in grouped) {
                        if (g is AssistantDisplayGroup.Tools) {
                            ToolCallGroupChip(groupKey = "${message.id}:${g.firstId}", tools = g.tools)
                        }
                    }
                }
            } else {
                Surface(
                    color = HerdrColors.Surface,
                    shape = RoundedCornerShape(14.dp, 14.dp, 14.dp, 4.dp),
                    border = BorderStroke(1.dp, HerdrColors.Border),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Column(
                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        for (g in grouped) {
                            when (g) {
                                is AssistantDisplayGroup.Text -> {
                                    MarkdownContent(
                                        markdown = g.text,
                                        fontSizeSp = fontSizeSp + 0.5f,
                                        onClickUrl = onClickUrl,
                                        onClickFile = onClickFile,
                                    )
                                }
                                is AssistantDisplayGroup.Tools -> {
                                    ToolCallGroupChip(groupKey = "${message.id}:${g.firstId}", tools = g.tools)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

private sealed class AssistantDisplayGroup {
    data class Text(val text: String) : AssistantDisplayGroup()
    data class Tools(val firstId: String, val tools: List<AgentChatBlock.ToolCall>) : AssistantDisplayGroup()
}

private fun groupAssistantBlocks(blocks: List<AgentChatBlock>): List<AssistantDisplayGroup> {
    val out = mutableListOf<AssistantDisplayGroup>()
    val pendingTools = mutableListOf<AgentChatBlock.ToolCall>()

    fun flushTools() {
        if (pendingTools.isNotEmpty()) {
            out.add(AssistantDisplayGroup.Tools(pendingTools.first().id, pendingTools.toList()))
            pendingTools.clear()
        }
    }

    for (b in blocks) {
        when (b) {
            is AgentChatBlock.ToolCall -> pendingTools.add(b)
            is AgentChatBlock.Text -> {
                flushTools()
                out.add(AssistantDisplayGroup.Text(b.text))
            }
        }
    }
    flushTools()
    return out
}

@Composable
private fun ToolCallGroupChip(
    groupKey: String,
    tools: List<AgentChatBlock.ToolCall>,
) {
    if (tools.size == 1) {
        ToolCallChip(tool = tools.first())
        return
    }
    var expanded by remember(groupKey) { mutableStateOf(false) }
    val doneCount = tools.count { it.done }
    val allDone = doneCount == tools.size
    val distinctNames = tools.map { it.name }.distinct().take(3).joinToString("、")
    val headerLabel = if (allDone) {
        "已执行 ${tools.size} 个工具（$distinctNames${if (tools.map { it.name }.distinct().size > 3) "…" else ""}）"
    } else {
        "执行工具中（$doneCount/${tools.size}）· $distinctNames"
    }

    Surface(
        color = HerdrColors.SurfaceElevated.copy(alpha = 0.72f),
        shape = RoundedCornerShape(10.dp),
        border = BorderStroke(1.dp, HerdrColors.Border),
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(10.dp)),
    ) {
        Column {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .clickable { expanded = !expanded }
                    .padding(horizontal = 10.dp, vertical = 6.dp),
            ) {
                Icon(
                    imageVector = if (allDone) Icons.Default.CheckCircle else Icons.Default.Schedule,
                    contentDescription = null,
                    tint = if (allDone) HerdrColors.Green else HerdrColors.Amber,
                    modifier = Modifier.size(13.dp),
                )
                Text(
                    text = headerLabel,
                    color = HerdrColors.TextSecondary,
                    fontSize = 11.5.sp,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                Icon(
                    imageVector = if (expanded) Icons.Default.ExpandLess else Icons.Default.ExpandMore,
                    contentDescription = null,
                    tint = HerdrColors.TextSecondary,
                    modifier = Modifier.size(15.dp),
                )
            }

            if (expanded) {
                HorizontalDivider(color = HerdrColors.Border)
                Column(
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                    modifier = Modifier.padding(8.dp),
                ) {
                    for (t in tools) {
                        ToolCallChip(tool = t)
                    }
                }
            }
        }
    }
}

@Composable
private fun ToolCallChip(tool: AgentChatBlock.ToolCall) {
    var expanded by remember(tool.id) { mutableStateOf(false) }
    val hasDetails = !tool.args.isNullOrBlank() || !tool.output.isNullOrBlank()

    Surface(
        color = HerdrColors.SurfaceElevated,
        shape = RoundedCornerShape(10.dp),
        border = BorderStroke(1.dp, HerdrColors.Border),
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(10.dp))
            .clickable(enabled = hasDetails) { expanded = !expanded },
    ) {
        Column(modifier = Modifier.padding(horizontal = 10.dp, vertical = 7.dp)) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Icon(
                    imageVector = if (tool.done) Icons.Default.CheckCircle else Icons.Default.Schedule,
                    contentDescription = null,
                    tint = if (tool.done) HerdrColors.Green else HerdrColors.Amber,
                    modifier = Modifier.size(14.dp),
                )
                Icon(
                    imageVector = Icons.Default.Build,
                    contentDescription = null,
                    tint = HerdrColors.TextSecondary,
                    modifier = Modifier.size(12.dp),
                )
                Text(
                    text = tool.summary,
                    color = HerdrColors.TextPrimary,
                    fontSize = 11.5.sp,
                    fontFamily = FontFamily.Monospace,
                    maxLines = if (expanded) 4 else 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                if (hasDetails) {
                    Icon(
                        imageVector = if (expanded) Icons.Default.ExpandLess else Icons.Default.ExpandMore,
                        contentDescription = null,
                        tint = HerdrColors.TextSecondary,
                        modifier = Modifier.size(16.dp),
                    )
                }
            }

            if (expanded) {
                Spacer(modifier = Modifier.height(6.dp))
                HorizontalDivider(color = HerdrColors.Border)
                if (!tool.args.isNullOrBlank()) {
                    Text(
                        text = "参数",
                        color = HerdrColors.TextSecondary,
                        fontSize = 10.sp,
                        fontWeight = FontWeight.SemiBold,
                        modifier = Modifier.padding(top = 6.dp, bottom = 2.dp),
                    )
                    Text(
                        text = tool.args,
                        color = HerdrColors.TextPrimary.copy(alpha = 0.9f),
                        fontSize = 11.sp,
                        fontFamily = FontFamily.Monospace,
                        lineHeight = 15.sp,
                    )
                }
                if (!tool.output.isNullOrBlank()) {
                    Text(
                        text = "输出",
                        color = HerdrColors.TextSecondary,
                        fontSize = 10.sp,
                        fontWeight = FontWeight.SemiBold,
                        modifier = Modifier.padding(top = 6.dp, bottom = 2.dp),
                    )
                    Text(
                        text = tool.output,
                        color = HerdrColors.TextSecondary,
                        fontSize = 11.sp,
                        fontFamily = FontFamily.Monospace,
                        lineHeight = 15.sp,
                    )
                }
            }
        }
    }
}

// --- Lightweight Native Markdown Renderer (Fenced Code, Tables, Headings, Lists, Quotes, Links) ---

private sealed class MdElement {
    data class CodeBlock(val lang: String, val code: String) : MdElement()
    data class Table(val headers: List<String>, val rows: List<List<String>>) : MdElement()
    data class Heading(val level: Int, val text: String) : MdElement()
    data class Quote(val text: String) : MdElement()
    data class ListItem(val bullet: String, val text: String) : MdElement()
    data class Paragraph(val text: String) : MdElement()
    data object Rule : MdElement()
}

@Composable
private fun MarkdownContent(
    markdown: String,
    fontSizeSp: Float,
    onClickUrl: (String) -> Unit,
    onClickFile: (String) -> Unit,
) {
    val context = LocalContext.current
    val elements = remember(markdown) { parseMarkdownElements(markdown) }

    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        for (el in elements) {
            when (el) {
                is MdElement.Rule -> HorizontalDivider(color = HerdrColors.Border, modifier = Modifier.padding(vertical = 2.dp))

                is MdElement.Heading -> {
                    val sz = when (el.level) {
                        1 -> fontSizeSp + 4f
                        2 -> fontSizeSp + 2.5f
                        else -> fontSizeSp + 1f
                    }
                    InlineMarkdownText(
                        raw = el.text,
                        fontSizeSp = sz,
                        fontWeight = FontWeight.Bold,
                        color = HerdrColors.TextPrimary,
                        onClickUrl = onClickUrl,
                        onClickFile = onClickFile,
                    )
                }

                is MdElement.Quote -> {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .background(HerdrColors.SurfaceElevated.copy(alpha = 0.6f), RoundedCornerShape(6.dp))
                            .padding(vertical = 6.dp, horizontal = 8.dp),
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Box(
                            modifier = Modifier
                                .width(3.dp)
                                .height(18.dp)
                                .background(HerdrColors.Accent.copy(alpha = 0.7f), RoundedCornerShape(2.dp)),
                        )
                        InlineMarkdownText(
                            raw = el.text,
                            fontSizeSp = fontSizeSp - 0.5f,
                            color = HerdrColors.TextSecondary,
                            onClickUrl = onClickUrl,
                            onClickFile = onClickFile,
                            modifier = Modifier.weight(1f),
                        )
                    }
                }

                is MdElement.ListItem -> {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Text(
                            text = el.bullet,
                            color = HerdrColors.Accent,
                            fontSize = fontSizeSp.sp,
                            fontWeight = FontWeight.SemiBold,
                            modifier = Modifier.padding(top = 0.5.dp),
                        )
                        InlineMarkdownText(
                            raw = el.text,
                            fontSizeSp = fontSizeSp,
                            color = HerdrColors.TextPrimary,
                            onClickUrl = onClickUrl,
                            onClickFile = onClickFile,
                            modifier = Modifier.weight(1f),
                        )
                    }
                }

                is MdElement.CodeBlock -> {
                    Surface(
                        color = Color(0xFF0D1117),
                        shape = RoundedCornerShape(8.dp),
                        border = BorderStroke(1.dp, HerdrColors.Border),
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        Column {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .background(HerdrColors.SurfaceElevated)
                                    .padding(horizontal = 10.dp, vertical = 4.dp),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Text(
                                    text = el.lang.ifBlank { "code" },
                                    color = HerdrColors.TextSecondary,
                                    fontSize = 10.5.sp,
                                    fontFamily = FontFamily.Monospace,
                                    modifier = Modifier.weight(1f),
                                )
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                                    modifier = Modifier
                                        .clip(RoundedCornerShape(4.dp))
                                        .clickable {
                                            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                                            cm.setPrimaryClip(ClipData.newPlainText("code", el.code))
                                            Toast.makeText(context, "已复制代码", Toast.LENGTH_SHORT).show()
                                        }
                                        .padding(horizontal = 6.dp, vertical = 2.dp),
                                ) {
                                    Icon(
                                        imageVector = Icons.Default.ContentCopy,
                                        contentDescription = "复制代码",
                                        tint = HerdrColors.Accent,
                                        modifier = Modifier.size(12.dp),
                                    )
                                    Text("复制", color = HerdrColors.Accent, fontSize = 10.5.sp)
                                }
                            }
                            Box(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .horizontalScroll(rememberScrollState())
                                    .padding(10.dp),
                            ) {
                                Text(
                                    text = el.code,
                                    color = Color(0xFFE6EDF3),
                                    fontSize = (fontSizeSp - 1f).coerceAtLeast(10f).sp,
                                    fontFamily = FontFamily.Monospace,
                                    lineHeight = (fontSizeSp + 3.5f).sp,
                                )
                            }
                        }
                    }
                }

                is MdElement.Table -> {
                    val colCount = maxOf(el.headers.size, el.rows.maxOfOrNull { it.size } ?: 0)
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .horizontalScroll(rememberScrollState()),
                    ) {
                        Column(
                            modifier = Modifier
                                .clip(RoundedCornerShape(8.dp))
                                .border(1.dp, HerdrColors.Border, RoundedCornerShape(8.dp)),
                        ) {
                            Row(modifier = Modifier.background(HerdrColors.SurfaceElevated)) {
                                for (c in 0 until colCount) {
                                    Text(
                                        text = el.headers.getOrElse(c) { "" }.replace("**", ""),
                                        color = HerdrColors.TextPrimary,
                                        fontSize = (fontSizeSp - 1f).sp,
                                        fontWeight = FontWeight.SemiBold,
                                        modifier = Modifier
                                            .widthIn(min = 84.dp, max = 220.dp)
                                            .padding(horizontal = 8.dp, vertical = 6.dp),
                                    )
                                }
                            }
                            for (row in el.rows) {
                                HorizontalDivider(color = HerdrColors.Border)
                                Row {
                                    for (c in 0 until colCount) {
                                        Text(
                                            text = row.getOrElse(c) { "" }.replace("**", "").replace("`", ""),
                                            color = HerdrColors.TextPrimary.copy(alpha = 0.9f),
                                            fontSize = (fontSizeSp - 1f).sp,
                                            modifier = Modifier
                                                .widthIn(min = 84.dp, max = 220.dp)
                                                .padding(horizontal = 8.dp, vertical = 5.dp),
                                        )
                                    }
                                }
                            }
                        }
                    }
                }

                is MdElement.Paragraph -> {
                    InlineMarkdownText(
                        raw = el.text,
                        fontSizeSp = fontSizeSp,
                        color = HerdrColors.TextPrimary,
                        onClickUrl = onClickUrl,
                        onClickFile = onClickFile,
                    )
                }
            }
        }
    }
}

@Suppress("DEPRECATION")
@Composable
private fun InlineMarkdownText(
    raw: String,
    fontSizeSp: Float,
    color: Color,
    fontWeight: FontWeight = FontWeight.Normal,
    onClickUrl: (String) -> Unit,
    onClickFile: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val annotated = remember(raw, color) { buildInlineAnnotated(raw) }
    ClickableText(
        text = annotated,
        style = TextStyle(
            color = color,
            fontSize = fontSizeSp.sp,
            fontWeight = fontWeight,
            lineHeight = (fontSizeSp + 6f).sp,
        ),
        modifier = modifier,
        onClick = { offset ->
            annotated.getStringAnnotations("FILE", offset, offset).firstOrNull()?.let {
                onClickFile(it.item)
                return@ClickableText
            }
            annotated.getStringAnnotations("URL", offset, offset).firstOrNull()?.let {
                onClickUrl(it.item)
            }
        },
    )
}

private val INLINE_TOKEN_RE = Regex(
    """(\[([^\]]+)\]\(([^)]+)\))|(`([^`\n]+)`)|(\*\*([^*]+)\*\*)|(\*([^*\n]+)\*)"""
)

private fun buildInlineAnnotated(raw: String): AnnotatedString = buildAnnotatedString {
    var cursor = 0
    for (m in INLINE_TOKEN_RE.findAll(raw)) {
        if (m.range.first > cursor) {
            append(raw.substring(cursor, m.range.first))
        }
        when {
            m.groups[1] != null -> {
                val label = m.groups[2]?.value.orEmpty()
                val target = m.groups[3]?.value.orEmpty().trim()
                val start = length
                append(label)
                val end = length
                addStyle(
                    SpanStyle(color = HerdrColors.Accent, textDecoration = TextDecoration.Underline),
                    start,
                    end,
                )
                if (target.startsWith("file://")) {
                    val cleanPath = target.removePrefix("file://").substringBefore('#')
                    addStringAnnotation("FILE", cleanPath, start, end)
                } else if (target.startsWith("http://") || target.startsWith("https://")) {
                    addStringAnnotation("URL", target, start, end)
                }
            }
            m.groups[4] != null -> {
                val code = m.groups[5]?.value.orEmpty()
                val start = length
                append(" $code ")
                val end = length
                addStyle(
                    SpanStyle(
                        fontFamily = FontFamily.Monospace,
                        background = Color(0xFF21262D),
                        color = Color(0xFF79C0FF),
                    ),
                    start,
                    end,
                )
            }
            m.groups[6] != null -> {
                val bold = m.groups[7]?.value.orEmpty()
                val start = length
                append(bold)
                addStyle(SpanStyle(fontWeight = FontWeight.Bold), start, length)
            }
            m.groups[8] != null -> {
                val italic = m.groups[9]?.value.orEmpty()
                val start = length
                append(italic)
                addStyle(SpanStyle(fontStyle = FontStyle.Italic), start, length)
            }
        }
        cursor = m.range.last + 1
    }
    if (cursor < raw.length) {
        append(raw.substring(cursor))
    }
}

private fun parseMarkdownElements(markdown: String): List<MdElement> {
    val lines = markdown.replace("\r\n", "\n").split('\n')
    val out = mutableListOf<MdElement>()
    var i = 0
    val paraBuf = mutableListOf<String>()

    fun flushPara() {
        if (paraBuf.isNotEmpty()) {
            out.add(MdElement.Paragraph(paraBuf.joinToString("\n")))
            paraBuf.clear()
        }
    }

    while (i < lines.size) {
        val line = lines[i]
        val trimmed = line.trim()

        if (trimmed.isEmpty()) {
            flushPara()
            i++
            continue
        }

        // Fenced code block
        if (trimmed.startsWith("```")) {
            flushPara()
            val lang = trimmed.removePrefix("```").trim()
            val codeLines = mutableListOf<String>()
            i++
            while (i < lines.size && !lines[i].trim().startsWith("```")) {
                codeLines.add(lines[i])
                i++
            }
            if (i < lines.size) i++
            out.add(MdElement.CodeBlock(lang, codeLines.joinToString("\n")))
            continue
        }

        // Horizontal rule
        if (trimmed.matches(Regex("""^[-*_]{3,}$"""))) {
            flushPara()
            out.add(MdElement.Rule)
            i++
            continue
        }

        // Markdown table
        if (trimmed.startsWith("|") && i + 1 < lines.size &&
            lines[i + 1].trim().matches(Regex("""^\|[\s:|\-]+\|?$"""))
        ) {
            flushPara()
            val headers = splitTableRow(trimmed)
            i += 2
            val rows = mutableListOf<List<String>>()
            while (i < lines.size && lines[i].trim().startsWith("|")) {
                rows.add(splitTableRow(lines[i].trim()))
                i++
            }
            out.add(MdElement.Table(headers, rows))
            continue
        }

        // Heading
        val headingMatch = Regex("""^(#{1,3})\s+(.+)$""").find(trimmed)
        if (headingMatch != null) {
            flushPara()
            out.add(MdElement.Heading(headingMatch.groupValues[1].length, headingMatch.groupValues[2]))
            i++
            continue
        }

        // Blockquote
        if (trimmed.startsWith(">")) {
            flushPara()
            val qLines = mutableListOf<String>()
            while (i < lines.size && lines[i].trim().startsWith(">")) {
                qLines.add(lines[i].trim().removePrefix(">").trim())
                i++
            }
            out.add(MdElement.Quote(qLines.joinToString("\n")))
            continue
        }

        // List item
        val bulletMatch = Regex("""^([-*•]|\d+\.)\s+(.+)$""").find(trimmed)
        if (bulletMatch != null) {
            flushPara()
            val marker = bulletMatch.groupValues[1]
            val displayBullet = if (marker in listOf("-", "*", "•")) "•" else marker
            out.add(MdElement.ListItem(displayBullet, bulletMatch.groupValues[2]))
            i++
            continue
        }

        paraBuf.add(line)
        i++
    }
    flushPara()
    return out
}

private fun splitTableRow(line: String): List<String> =
    line.trim().removePrefix("|").removeSuffix("|").split('|').map { it.trim() }
