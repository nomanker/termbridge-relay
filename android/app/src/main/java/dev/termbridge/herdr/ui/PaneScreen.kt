package dev.termbridge.herdr.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.History
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.automirrored.filled.WrapText
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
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
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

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
    QuickKey("←", "left"),
    QuickKey("→", "right"),
    QuickKey("⌫", "backspace"),
    QuickKey("Ctrl+D", "ctrl+d"),
    QuickKey("Ctrl+L", "ctrl+l"),
)

@Composable
fun PaneScreen(
    viewer: PaneViewerState,
    onBack: () -> Unit,
    onToggleMode: () -> Unit,
    onToggleWrap: () -> Unit,
    onAdjustFont: (Float) -> Unit,
    onRefresh: () -> Unit,
    onSendText: (String, Boolean) -> Unit,
    onSendKey: (String) -> Unit,
) {
    var inputText by remember { mutableStateOf("") }
    val verticalScroll = rememberScrollState()
    val horizontalScroll = rememberScrollState()

    // Auto-scroll to bottom when new output arrives if the user is already near the bottom
    LaunchedEffect(viewer.revision, viewer.rawText.length, viewer.mode) {
        val nearBottom = verticalScroll.maxValue - verticalScroll.value < 220
        if (nearBottom || verticalScroll.value == 0) {
            verticalScroll.scrollTo(verticalScroll.maxValue)
        }
    }

    val (statusLabel, statusColor) = formatPaneStatus(viewer.pane.status)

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
                .padding(horizontal = 6.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            IconButton(onClick = onBack) {
                Icon(
                    imageVector = Icons.AutoMirrored.Filled.ArrowBack,
                    contentDescription = "返回工作区",
                    tint = HerdrColors.TextPrimary,
                )
            }
            Column(modifier = Modifier.weight(1f)) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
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

            IconButton(onClick = onToggleMode) {
                Icon(
                    imageVector = Icons.Default.History,
                    contentDescription = "切换实时/历史",
                    tint = if (viewer.mode == PaneReadMode.HISTORY) HerdrColors.Accent else HerdrColors.TextSecondary,
                )
            }
            IconButton(onClick = onToggleWrap) {
                Icon(
                    imageVector = Icons.AutoMirrored.Filled.WrapText,
                    contentDescription = "切换自动折行",
                    tint = if (viewer.wrapLines) HerdrColors.Accent else HerdrColors.TextSecondary,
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

        // Sub-toolbar: Live/History indicator + Font zoom
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(HerdrColors.SurfaceElevated.copy(alpha = 0.55f))
                .padding(horizontal = 12.dp, vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                text = if (viewer.mode == PaneReadMode.LIVE) {
                    "● 实时画面 (${viewer.pane.cols}×${viewer.pane.rows})"
                } else {
                    "历史回溯 (最近 200 行)"
                },
                color = if (viewer.mode == PaneReadMode.LIVE) HerdrColors.Green else HerdrColors.Accent,
                fontSize = 11.sp,
                modifier = Modifier.weight(1f),
            )
            Text(
                text = "A-",
                color = HerdrColors.TextSecondary,
                fontSize = 12.sp,
                fontWeight = FontWeight.Medium,
                modifier = Modifier
                    .clip(RoundedCornerShape(6.dp))
                    .clickable { onAdjustFont(-1f) }
                    .padding(horizontal = 8.dp, vertical = 3.dp),
            )
            Spacer(modifier = Modifier.width(4.dp))
            Text(
                text = "A+",
                color = HerdrColors.TextSecondary,
                fontSize = 12.sp,
                fontWeight = FontWeight.Medium,
                modifier = Modifier
                    .clip(RoundedCornerShape(6.dp))
                    .clickable { onAdjustFont(1f) }
                    .padding(horizontal = 8.dp, vertical = 3.dp),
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

        // Terminal output viewport
        Box(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth()
                .background(HerdrColors.Background),
        ) {
            if (viewer.loading && viewer.rawText.isEmpty()) {
                CircularProgressIndicator(
                    color = HerdrColors.Accent,
                    modifier = Modifier.align(Alignment.Center),
                )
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

                SelectionContainer {
                    Text(
                        text = viewer.content,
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
        }

        HorizontalDivider(color = HerdrColors.Border)

        // Quick-key bar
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

        // Native IME composer
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(HerdrColors.Surface)
                .padding(start = 10.dp, end = 8.dp, top = 2.dp, bottom = 10.dp),
            verticalAlignment = Alignment.Bottom,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            OutlinedTextField(
                value = inputText,
                onValueChange = { inputText = it },
                placeholder = {
                    Text(
                        text = "输入消息或命令（支持中文 / 语音 / 粘贴）",
                        fontSize = 13.sp,
                        color = HerdrColors.TextSecondary,
                    )
                },
                maxLines = 4,
                shape = RoundedCornerShape(12.dp),
                colors = OutlinedTextFieldDefaults.colors(
                    focusedBorderColor = HerdrColors.Accent,
                    unfocusedBorderColor = HerdrColors.Border,
                    focusedContainerColor = HerdrColors.Background,
                    unfocusedContainerColor = HerdrColors.Background,
                ),
                modifier = Modifier.weight(1f),
            )

            Surface(
                color = if (viewer.sending) HerdrColors.SurfaceElevated else HerdrColors.Accent,
                shape = RoundedCornerShape(12.dp),
                modifier = Modifier
                    .height(50.dp)
                    .width(50.dp)
                    .clip(RoundedCornerShape(12.dp))
                    .clickable(enabled = !viewer.sending) {
                        val toSend = inputText
                        inputText = ""
                        onSendText(toSend, true)
                    },
            ) {
                Box(contentAlignment = Alignment.Center) {
                    if (viewer.sending) {
                        CircularProgressIndicator(
                            color = HerdrColors.Accent,
                            strokeWidth = 2.dp,
                            modifier = Modifier.size(20.dp),
                        )
                    } else {
                        Icon(
                            imageVector = Icons.AutoMirrored.Filled.Send,
                            contentDescription = "发送",
                            tint = HerdrColors.Background,
                            modifier = Modifier.size(20.dp),
                        )
                    }
                }
            }
        }
    }
}
