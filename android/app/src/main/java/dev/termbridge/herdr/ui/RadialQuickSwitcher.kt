package dev.termbridge.herdr.ui

import androidx.activity.compose.BackHandler
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.SwapHoriz
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.termbridge.herdr.data.CachedHostSnapshot
import dev.termbridge.herdr.data.OrbDockState
import dev.termbridge.herdr.data.RecentTabEntry
import dev.termbridge.herdr.herdr.HerdrPane
import dev.termbridge.herdr.herdr.HerdrWorkspace
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.roundToInt
import kotlin.math.sin

private data class EnvWheelSlot(
    val key: String,
    val profileId: String,
    val profileName: String,
    val hostId: String?,
    val hostName: String?,
    val showHostSublabel: Boolean,
    val workspaces: List<HerdrWorkspace>,
    val isCurrent: Boolean,
)

private data class PlacedWheelItem<T>(
    val item: T,
    val angleDeg: Float,
)

private enum class SlideStage {
    CENTER,
    ENV,
    WORKSPACE,
    TAB,
}

private data class WheelGeometry(
    val widthPx: Float,
    val heightPx: Float,
    val dockRight: Boolean,
    val anchorX: Float,
    val anchorY: Float,
    val orbX: Float,
    val orbY: Float,
    val rEnv: Float,
    val rWs: Float,
    val rTab: Float,
)

/**
 * Fixed edge-docked progressive stage-locked radial quick switcher:
 *
 * Press & hold the fixed orb -> slide outward through 3 locked stages:
 *   1. Stage ENV: shows all Environments/Machines on the inner ring.
 *      Push outward past the inner boundary -> LOCKS the chosen machine and
 *      HIDES all other machines on that ring so sweeping to any Workspace never
 *      accidentally switches machines.
 *   2. Stage WORKSPACE: shows ONLY the 1 locked machine + all its Workspaces on
 *      the middle ring. Push outward past the middle boundary -> LOCKS the chosen
 *      Workspace and HIDES all other Workspaces.
 *   3. Stage TAB: shows ONLY the 1 locked machine + 1 locked Workspace + all its
 *      Tabs on the outer ring. Release on any Tab -> direct cross-environment jump!
 *
 * Pulling your finger back inward smoothly unlocks the previous stage (with hysteresis)
 * so sibling items reappear immediately if you want to change your mind.
 */
@Composable
fun RadialQuickSwitcherOverlay(
    state: AppUiState,
    onUpdateDockState: (OrbDockState) -> Unit,
    onRefreshProfilePreview: (profileId: String, force: Boolean) -> Unit,
    onSwitchProfileOnly: (profileId: String) -> Unit,
    onJumpToTab: (profileId: String, hostId: String, hostName: String, pane: HerdrPane) -> Unit,
) {
    if (state.screen == Screen.PAIRING) return

    val density = LocalDensity.current
    val haptic = LocalHapticFeedback.current
    val imeVisible = WindowInsets.ime.getBottom(density) > 0

    var expanded by remember { mutableStateOf(false) }
    var slideActive by remember { mutableStateOf(false) }
    var slideStage by remember { mutableStateOf(SlideStage.CENTER) }
    var fingerRootPos by remember { mutableStateOf<Offset?>(null) }

    LaunchedEffect(imeVisible) {
        if (imeVisible && expanded) {
            expanded = false
            slideActive = false
            slideStage = SlideStage.CENTER
            fingerRootPos = null
        }
    }

    BackHandler(enabled = expanded) {
        expanded = false
        slideActive = false
        slideStage = SlideStage.CENTER
        fingerRootPos = null
    }

    val envSlots = remember(
        state.profiles,
        state.activeProfileId,
        state.selectedHostId,
        state.discovery.hosts,
        state.snapshot,
        state.cachedHostSnapshots,
    ) {
        buildEnvSlots(state)
    }

    if (envSlots.isEmpty()) return

    var selectedEnvKey by remember { mutableStateOf("") }
    var selectedWorkspaceId by remember { mutableStateOf("") }
    var hoveredPaneId by remember { mutableStateOf<String?>(null) }
    var hoveredUncachedEnv by remember { mutableStateOf(false) }
    var envScroll by remember { mutableFloatStateOf(0f) }
    var wsScroll by remember { mutableFloatStateOf(0f) }
    var tabScroll by remember { mutableFloatStateOf(0f) }

    fun initializeSelection() {
        val activeSlot = envSlots.firstOrNull { it.isCurrent } ?: envSlots.first()
        selectedEnvKey = activeSlot.key
        selectedWorkspaceId = state.paneViewer?.pane?.workspaceId
            ?: activeSlot.workspaces.firstOrNull()?.workspaceId
            ?: ""
        hoveredPaneId = null
        hoveredUncachedEnv = false
        slideStage = SlideStage.CENTER
        envScroll = 0f
        wsScroll = 0f
        tabScroll = 0f

        state.profiles
            .filter { it.isValid && it.id != state.activeProfileId }
            .take(3)
            .forEach { onRefreshProfilePreview(it.id, false) }
    }

    val selectedEnv = envSlots.firstOrNull { it.key == selectedEnvKey }
        ?: envSlots.firstOrNull { it.isCurrent }
        ?: envSlots.first()

    val workspaces = selectedEnv.workspaces
    val selectedWs = workspaces.firstOrNull { it.workspaceId == selectedWorkspaceId }
        ?: workspaces.firstOrNull()
    val tabs = selectedWs?.panes.orEmpty()
    val hoveredTab = hoveredPaneId?.let { pid -> tabs.firstOrNull { it.paneId == pid } }

    val maxEnvVisible = 4
    val maxWsVisible = 5
    val maxTabVisible = 7
    val clampedEnvScroll = envScroll.coerceIn(0f, maxOf(0, envSlots.size - maxEnvVisible).toFloat())
    val clampedWsScroll = wsScroll.coerceIn(0f, maxOf(0, workspaces.size - maxWsVisible).toFloat())
    val clampedTabScroll = tabScroll.coerceIn(0f, maxOf(0, tabs.size - maxTabVisible).toFloat())

    val fullVisibleEnvs = visibleWindow(envSlots, clampedEnvScroll, maxEnvVisible)
    val fullVisibleWs = visibleWindow(workspaces, clampedWsScroll, maxWsVisible)
    val fullVisibleTabs = visibleWindow(tabs, clampedTabScroll, maxTabVisible)

    // Progressive stage-locked visibility during slide gesture:
    // - Once ENV is locked (WORKSPACE or TAB stage), hide all sibling environments!
    // - Once WORKSPACE is locked (TAB stage), hide all sibling workspaces!
    // - While still in CENTER or ENV stage, only show the inner ENV ring so outer rings don't distract.
    val displayedEnvs = remember(slideActive, slideStage, fullVisibleEnvs, selectedEnv) {
        if (slideActive && (slideStage == SlideStage.WORKSPACE || slideStage == SlideStage.TAB)) {
            fullVisibleEnvs.filter { it.item.key == selectedEnv.key }
                .ifEmpty { listOf(PlacedWheelItem(selectedEnv, 0f)) }
        } else {
            fullVisibleEnvs
        }
    }

    val showWsRing = !slideActive || slideStage == SlideStage.WORKSPACE || slideStage == SlideStage.TAB
    val displayedWs = remember(slideActive, slideStage, fullVisibleWs, selectedWs) {
        when {
            !showWsRing -> emptyList()
            slideActive && slideStage == SlideStage.TAB -> {
                selectedWs?.let { ws ->
                    fullVisibleWs.filter { it.item.workspaceId == ws.workspaceId }
                        .ifEmpty { listOf(PlacedWheelItem(ws, 0f)) }
                } ?: emptyList()
            }
            else -> fullVisibleWs
        }
    }

    val showTabRing = !slideActive || slideStage == SlideStage.TAB
    val displayedTabs = if (showTabRing) fullVisibleTabs else emptyList()

    val openProgress by animateFloatAsState(
        targetValue = if (expanded) 1f else 0f,
        animationSpec = tween(durationMillis = 150, easing = FastOutSlowInEasing),
        label = "radial_wheel_open",
    )

    BoxWithConstraints(modifier = Modifier.fillMaxSize()) {
        val widthPx = with(density) { maxWidth.toPx() }
        val heightPx = with(density) { maxHeight.toPx() }
        val dockState = state.orbDockState
        val dockRight = dockState.dockRight

        val orbSize = 48.dp
        val orbSizePx = with(density) { orbSize.toPx() }
        val tuckPx = with(density) { 4.dp.toPx() }

        val anchorX = if (dockRight) widthPx else 0f
        val anchorY = (heightPx * dockState.yFraction).coerceIn(heightPx * 0.34f, heightPx * 0.68f)
        val orbX = if (dockRight) (widthPx - orbSizePx + tuckPx) else -tuckPx
        val orbY = (anchorY - orbSizePx / 2f).coerceIn(heightPx * 0.14f, heightPx * 0.86f - orbSizePx)

        val padOppPx = with(density) { 54.dp.toPx() }
        val maxR = minOf(widthPx - padOppPx, heightPx * 0.43f).coerceAtLeast(with(density) { 240.dp.toPx() })
        val fullREnv = maxR * 0.30f
        val fullRWs = maxR * 0.60f
        val fullRTab = maxR * 0.92f

        val geom = WheelGeometry(
            widthPx = widthPx,
            heightPx = heightPx,
            dockRight = dockRight,
            anchorX = anchorX,
            anchorY = anchorY,
            orbX = orbX,
            orbY = orbY,
            rEnv = fullREnv,
            rWs = fullRWs,
            rTab = fullRTab,
        )

        // Always-fresh refs for uninterrupted pointerInput(Unit) continuous slide gesture
        val geomRef by rememberUpdatedState(geom)
        val expandedRef by rememberUpdatedState(expanded)
        val slideStageRef by rememberUpdatedState(slideStage)
        val envSlotsRef by rememberUpdatedState(envSlots)
        val fullVisibleEnvsRef by rememberUpdatedState(fullVisibleEnvs)
        val fullVisibleWsRef by rememberUpdatedState(fullVisibleWs)
        val fullVisibleTabsRef by rememberUpdatedState(fullVisibleTabs)
        val selectedEnvRef by rememberUpdatedState(selectedEnv)
        val selectedWsRef by rememberUpdatedState(selectedWs)
        val hoveredTabRef by rememberUpdatedState(hoveredTab)
        val hoveredUncachedRef by rememberUpdatedState(hoveredUncachedEnv)
        val workspacesRef by rememberUpdatedState(workspaces)
        val tabsRef by rememberUpdatedState(tabs)
        val initSelRef by rememberUpdatedState(::initializeSelection)
        val refreshPreviewRef by rememberUpdatedState(onRefreshProfilePreview)
        val switchProfileRef by rememberUpdatedState(onSwitchProfileOnly)
        val jumpToTabRef by rememberUpdatedState(onJumpToTab)

        // 1. Expanded Concentric Wheel Layer (behind fixed orb)
        if (expanded || openProgress > 0.01f) {
            val rEnv = fullREnv * openProgress
            val rWs = fullRWs * openProgress
            val rTab = fullRTab * openProgress
            val fanHalfDeg = 74f
            val baseAngleDeg = if (dockRight) 180f else 0f

            val selectedEnvAngle = displayedEnvs.firstOrNull { it.item.key == selectedEnv.key }?.angleDeg
            val selectedWsAngle = selectedWs?.let { ws ->
                displayedWs.firstOrNull { it.item.workspaceId == ws.workspaceId }?.angleDeg
            }
            val hoveredTabAngle = hoveredTab?.let { pane ->
                displayedTabs.firstOrNull { it.item.paneId == pane.paneId }?.angleDeg
            }

            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .alpha(openProgress)
                    .background(Color(0xBC05080D))
                    .pointerInput(Unit) {
                        detectTapGestures {
                            expanded = false
                            slideActive = false
                            slideStage = SlideStage.CENTER
                            fingerRootPos = null
                        }
                    }
            ) {
                Canvas(modifier = Modifier.fillMaxSize()) {
                    val center = Offset(anchorX, anchorY)
                    val startSweep = baseAngleDeg - fanHalfDeg - 6f
                    val sweepSpan = (fanHalfDeg + 6f) * 2f

                    if (rTab > 1f) {
                        drawCircle(
                            brush = Brush.radialGradient(
                                colors = listOf(
                                    HerdrColors.Accent.copy(alpha = 0.22f),
                                    HerdrColors.Surface.copy(alpha = 0.52f),
                                    Color.Transparent,
                                ),
                                center = center,
                                radius = rTab + 64f,
                            ),
                            radius = rTab + 64f,
                            center = center,
                        )
                    }

                    val dashedStroke = Stroke(
                        width = 1.5.dp.toPx(),
                        pathEffect = PathEffect.dashPathEffect(floatArrayOf(10f, 10f)),
                        cap = StrokeCap.Round,
                    )
                    val activeStroke = Stroke(width = 2.4.dp.toPx(), cap = StrokeCap.Round)

                    // Ring 1 arc (Env)
                    if (rEnv > 4f) {
                        val envActive = !slideActive || slideStage == SlideStage.ENV
                        drawArc(
                            color = HerdrColors.Accent.copy(alpha = if (envActive) 0.72f else 0.22f),
                            startAngle = startSweep,
                            sweepAngle = sweepSpan,
                            useCenter = false,
                            topLeft = Offset(anchorX - rEnv, anchorY - rEnv),
                            size = Size(rEnv * 2f, rEnv * 2f),
                            style = if (slideActive && slideStage == SlideStage.ENV) activeStroke else dashedStroke,
                        )
                    }

                    // Ring 2 arc (Workspace)
                    if (rWs > 4f && showWsRing) {
                        val wsActive = !slideActive || slideStage == SlideStage.WORKSPACE
                        drawArc(
                            color = HerdrColors.Purple.copy(alpha = if (wsActive) 0.72f else 0.22f),
                            startAngle = startSweep,
                            sweepAngle = sweepSpan,
                            useCenter = false,
                            topLeft = Offset(anchorX - rWs, anchorY - rWs),
                            size = Size(rWs * 2f, rWs * 2f),
                            style = if (slideActive && slideStage == SlideStage.WORKSPACE) activeStroke else dashedStroke,
                        )
                    }

                    // Ring 3 arc (Tab)
                    if (rTab > 4f && showTabRing) {
                        drawArc(
                            color = HerdrColors.Green.copy(alpha = if (slideStage == SlideStage.TAB) 0.78f else 0.45f),
                            startAngle = startSweep,
                            sweepAngle = sweepSpan,
                            useCenter = false,
                            topLeft = Offset(anchorX - rTab, anchorY - rTab),
                            size = Size(rTab * 2f, rTab * 2f),
                            style = if (slideActive && slideStage == SlideStage.TAB) activeStroke else dashedStroke,
                        )
                    }

                    // Glowing locked path: Hub -> Locked Env -> Locked Workspace -> Hovered Tab
                    if (selectedEnvAngle != null && rEnv > 4f) {
                        val envPos = polarToOffset(anchorX, anchorY, rEnv, selectedEnvAngle)
                        drawLine(
                            color = HerdrColors.Accent.copy(alpha = 0.85f),
                            start = center,
                            end = envPos,
                            strokeWidth = 2.5.dp.toPx(),
                            cap = StrokeCap.Round,
                        )
                        if (showWsRing && selectedWsAngle != null && rWs > 4f) {
                            val wsPos = polarToOffset(anchorX, anchorY, rWs, selectedWsAngle)
                            drawLine(
                                color = HerdrColors.Purple.copy(alpha = 0.85f),
                                start = envPos,
                                end = wsPos,
                                strokeWidth = 2.5.dp.toPx(),
                                cap = StrokeCap.Round,
                            )
                            if (showTabRing && hoveredTabAngle != null && rTab > 4f) {
                                val tabPos = polarToOffset(anchorX, anchorY, rTab, hoveredTabAngle)
                                drawLine(
                                    color = HerdrColors.Green.copy(alpha = 0.95f),
                                    start = wsPos,
                                    end = tabPos,
                                    strokeWidth = 3.dp.toPx(),
                                    cap = StrokeCap.Round,
                                )
                            }
                        }
                    }

                    // Live subtle finger indicator while sliding
                    val fp = fingerRootPos
                    if (slideActive && fp != null) {
                        val cursorColor = when (slideStage) {
                            SlideStage.TAB -> if (hoveredTab != null) HerdrColors.Green else HerdrColors.Green.copy(alpha = 0.65f)
                            SlideStage.WORKSPACE -> HerdrColors.Purple
                            else -> HerdrColors.Accent
                        }
                        drawCircle(
                            color = cursorColor.copy(alpha = 0.28f),
                            radius = 18.dp.toPx(),
                            center = fp,
                        )
                        drawCircle(
                            color = cursorColor,
                            radius = 5.dp.toPx(),
                            center = fp,
                        )
                    }
                }

                // Top Header: Stage-aware guidance & Release-to-Jump preview
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .statusBarsPadding()
                        .padding(horizontal = 14.dp, vertical = 10.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    val lockedTab = hoveredTab
                    Surface(
                        color = if (lockedTab != null) {
                            HerdrColors.Green.copy(alpha = 0.18f)
                        } else {
                            HerdrColors.Surface.copy(alpha = 0.95f)
                        },
                        shape = RoundedCornerShape(14.dp),
                        border = BorderStroke(
                            width = if (lockedTab != null) 1.5.dp else 1.dp,
                            color = if (lockedTab != null) HerdrColors.Green else HerdrColors.Border,
                        ),
                    ) {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(horizontal = 12.dp, vertical = 7.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Column(modifier = Modifier.weight(1f)) {
                                if (lockedTab != null) {
                                    Text(
                                        text = "松手直达 · ${selectedEnv.profileName} › ${selectedWs?.label.orEmpty()}",
                                        color = HerdrColors.Green,
                                        fontSize = 11.5.sp,
                                        fontWeight = FontWeight.SemiBold,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                    Text(
                                        text = lockedTab.displayTitle +
                                            (lockedTab.agent?.let { " ($it)" } ?: ""),
                                        color = HerdrColors.TextPrimary,
                                        fontSize = 14.sp,
                                        fontWeight = FontWeight.Bold,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                } else {
                                    Row(
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                                    ) {
                                        Text(
                                            text = selectedEnv.profileName,
                                            color = HerdrColors.Accent,
                                            fontSize = 12.5.sp,
                                            fontWeight = FontWeight.Bold,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                        if (!selectedEnv.hostName.isNullOrBlank()) {
                                            Text(
                                                text = "· ${selectedEnv.hostName}",
                                                color = HerdrColors.TextSecondary,
                                                fontSize = 11.5.sp,
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis,
                                            )
                                        }
                                        if (slideActive && slideStage == SlideStage.TAB && selectedWs != null) {
                                            Text(
                                                text = "› ${selectedWs.label}",
                                                color = HerdrColors.Purple,
                                                fontSize = 12.sp,
                                                fontWeight = FontWeight.SemiBold,
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis,
                                            )
                                        }
                                    }
                                    val hintText = if (slideActive) {
                                        when (slideStage) {
                                            SlideStage.CENTER, SlideStage.ENV -> "① 选定环境/机器后继续向外划，锁定进入下一层"
                                            SlideStage.WORKSPACE -> "② 已锁定「${selectedEnv.profileName}」· 选 Workspace 后向外划（往回退重选机器）"
                                            SlideStage.TAB -> "③ 已锁定「${selectedWs?.label.orEmpty()}」· 划到 Tab 松手直达（往回退重选 Workspace）"
                                        }
                                    } else {
                                        "${selectedWs?.label ?: "暂无缓存"} · 按住浮球逐层向外划一笔直达"
                                    }
                                    Text(
                                        text = hintText,
                                        color = HerdrColors.TextPrimary,
                                        fontSize = 11.5.sp,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                }
                            }

                            if (!slideActive) {
                                if (selectedEnv.profileId in state.previewingProfileIds) {
                                    CircularProgressIndicator(
                                        modifier = Modifier.size(16.dp),
                                        strokeWidth = 2.dp,
                                        color = HerdrColors.Accent,
                                    )
                                    Spacer(modifier = Modifier.width(6.dp))
                                } else {
                                    IconButton(
                                        onClick = { onRefreshProfilePreview(selectedEnv.profileId, true) },
                                        modifier = Modifier.size(28.dp),
                                    ) {
                                        Icon(
                                            imageVector = Icons.Default.Refresh,
                                            contentDescription = "刷新环境目录",
                                            tint = HerdrColors.TextSecondary,
                                            modifier = Modifier.size(16.dp),
                                        )
                                    }
                                }
                                IconButton(
                                    onClick = {
                                        onUpdateDockState(
                                            dockState.copy(yFraction = (dockState.yFraction - 0.08f).coerceIn(0.24f, 0.78f))
                                        )
                                    },
                                    modifier = Modifier.size(28.dp),
                                ) {
                                    Icon(
                                        imageVector = Icons.Default.KeyboardArrowUp,
                                        contentDescription = "上移浮球",
                                        tint = HerdrColors.TextSecondary,
                                        modifier = Modifier.size(18.dp),
                                    )
                                }
                                IconButton(
                                    onClick = {
                                        onUpdateDockState(
                                            dockState.copy(yFraction = (dockState.yFraction + 0.08f).coerceIn(0.24f, 0.78f))
                                        )
                                    },
                                    modifier = Modifier.size(28.dp),
                                ) {
                                    Icon(
                                        imageVector = Icons.Default.KeyboardArrowDown,
                                        contentDescription = "下移浮球",
                                        tint = HerdrColors.TextSecondary,
                                        modifier = Modifier.size(18.dp),
                                    )
                                }
                                IconButton(
                                    onClick = {
                                        onUpdateDockState(dockState.copy(dockRight = !dockState.dockRight))
                                    },
                                    modifier = Modifier.size(28.dp),
                                ) {
                                    Icon(
                                        imageVector = Icons.Default.SwapHoriz,
                                        contentDescription = "切换左右边",
                                        tint = HerdrColors.TextSecondary,
                                        modifier = Modifier.size(16.dp),
                                    )
                                }
                                IconButton(
                                    onClick = { expanded = false },
                                    modifier = Modifier.size(28.dp),
                                ) {
                                    Icon(
                                        imageVector = Icons.Default.Close,
                                        contentDescription = "关闭",
                                        tint = HerdrColors.TextSecondary,
                                        modifier = Modifier.size(17.dp),
                                    )
                                }
                            }
                        }
                    }

                    // Recent cross-environment tabs strip (visible in tap mode)
                    val currentKey = state.paneViewer?.let {
                        "${state.activeProfileId}::${it.host.hostId}::${it.pane.paneId}"
                    }
                    val recentPicks = state.recentTabs
                        .filterNot { it.identityKey == currentKey }
                        .take(4)

                    if (!slideActive && recentPicks.isNotEmpty()) {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .horizontalScroll(rememberScrollState()),
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text(
                                text = "最近",
                                color = HerdrColors.TextSecondary,
                                fontSize = 11.sp,
                                fontWeight = FontWeight.Medium,
                            )
                            for (recent in recentPicks) {
                                RecentTabChip(
                                    entry = recent,
                                    onClick = {
                                        haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                        expanded = false
                                        val cachedPane = findCachedPane(state, recent)
                                            ?: recent.toPlaceholderPane()
                                        onJumpToTab(recent.profileId, recent.hostId, recent.hostName, cachedPane)
                                    },
                                )
                            }
                        }
                    }
                }

                // Ring 1 (Inner): Environments / Hosts (ONLY locked one shown once stage >= WORKSPACE!)
                val envLocked = slideActive && (slideStage == SlideStage.WORKSPACE || slideStage == SlideStage.TAB)
                for (placed in displayedEnvs) {
                    val slot = placed.item
                    val isSelected = slot.key == selectedEnv.key
                    val pos = polarToOffset(anchorX, anchorY, rEnv, placed.angleDeg)
                    RadialNodePill(
                        centerX = pos.x,
                        centerY = pos.y,
                        screenWidthPx = widthPx,
                        title = slot.profileName,
                        subtitle = if (slot.showHostSublabel) slot.hostName else null,
                        badge = slot.workspaces.size.takeIf { it > 0 }?.toString(),
                        accentColor = HerdrColors.Accent,
                        selected = isSelected,
                        isLiveCurrent = slot.isCurrent,
                        dimmed = envLocked,
                        maxWidthDp = 96,
                        onClick = {
                            haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            selectedEnvKey = slot.key
                            selectedWorkspaceId = slot.workspaces.firstOrNull()?.workspaceId ?: ""
                            hoveredPaneId = null
                            wsScroll = 0f
                            tabScroll = 0f
                            onRefreshProfilePreview(slot.profileId, false)
                        },
                    )
                }

                // Ring 2 (Middle): Workspaces (shown only once stage >= WORKSPACE; ONLY locked one shown in TAB stage!)
                if (showWsRing) {
                    val wsLocked = slideActive && slideStage == SlideStage.TAB
                    if (displayedWs.isNotEmpty()) {
                        for (placed in displayedWs) {
                            val ws = placed.item
                            val isSelected = ws.workspaceId == selectedWs?.workspaceId
                            val isCurrentWs = selectedEnv.isCurrent && state.paneViewer?.pane?.workspaceId == ws.workspaceId
                            val pos = polarToOffset(anchorX, anchorY, rWs, placed.angleDeg)
                            RadialNodePill(
                                centerX = pos.x,
                                centerY = pos.y,
                                screenWidthPx = widthPx,
                                title = ws.label,
                                subtitle = null,
                                badge = ws.panes.size.toString(),
                                accentColor = HerdrColors.Purple,
                                selected = isSelected,
                                isLiveCurrent = isCurrentWs,
                                dimmed = wsLocked,
                                maxWidthDp = 112,
                                onClick = {
                                    haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                    selectedWorkspaceId = ws.workspaceId
                                    hoveredPaneId = null
                                    tabScroll = 0f
                                },
                            )
                        }
                    } else {
                        val pos = polarToOffset(anchorX, anchorY, rWs, 0f)
                        val loading = selectedEnv.profileId in state.previewingProfileIds
                        RadialNodePill(
                            centerX = pos.x,
                            centerY = pos.y,
                            screenWidthPx = widthPx,
                            title = if (loading) "同步中..." else "松手切换环境",
                            subtitle = if (loading) "正在拉取工作区" else "尚无缓存目录",
                            badge = null,
                            accentColor = HerdrColors.Amber,
                            selected = hoveredUncachedEnv,
                            isLiveCurrent = false,
                            maxWidthDp = 128,
                            onClick = {
                                if (!loading) {
                                    haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                    expanded = false
                                    onSwitchProfileOnly(selectedEnv.profileId)
                                }
                            },
                        )
                    }
                }

                // Ring 3 (Outer): Tabs / Panes (shown once stage == TAB or in sticky tap mode)
                if (showTabRing) {
                    for (placed in displayedTabs) {
                        val pane = placed.item
                        val isHovered = hoveredPaneId == pane.paneId
                        val isCurrentPane = selectedEnv.isCurrent && state.paneViewer?.pane?.paneId == pane.paneId
                        val pos = polarToOffset(anchorX, anchorY, rTab, placed.angleDeg)
                        val dotColor = paneStatusColor(pane.status)
                        RadialNodePill(
                            centerX = pos.x,
                            centerY = pos.y,
                            screenWidthPx = widthPx,
                            title = pane.displayTitle,
                            subtitle = pane.agent?.takeIf { !it.equals(pane.displayTitle, ignoreCase = true) },
                            badge = null,
                            statusDotColor = dotColor,
                            accentColor = HerdrColors.Green,
                            selected = isHovered,
                            isLiveCurrent = isCurrentPane,
                            maxWidthDp = 124,
                            onClick = {
                                val targetHostId = selectedEnv.hostId
                                if (targetHostId != null) {
                                    haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                                    expanded = false
                                    onJumpToTab(
                                        selectedEnv.profileId,
                                        targetHostId,
                                        selectedEnv.hostName ?: targetHostId,
                                        pane,
                                    )
                                }
                            },
                        )
                    }
                }

                // Bottom ring legend
                Row(
                    modifier = Modifier
                        .align(Alignment.BottomCenter)
                        .navigationBarsPadding()
                        .padding(bottom = 14.dp, start = 16.dp, end = 16.dp),
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    RingLegendDot(HerdrColors.Accent, "① 环境/机器")
                    RingLegendDot(HerdrColors.Purple, "② Workspace")
                    RingLegendDot(HerdrColors.Green, "③ Tab 松手直达")
                }
            }
        }

        // 2. Fixed Edge-Docked Floating Orb (ALWAYS mounted when !imeVisible so slide gesture never cancels!)
        if (!imeVisible) {
            val tapSlopPx = with(density) { 16.dp.toPx() }

            Surface(
                color = if (expanded) HerdrColors.SurfaceElevated else HerdrColors.SurfaceElevated.copy(alpha = 0.90f),
                shape = CircleShape,
                border = BorderStroke(
                    width = if (expanded) 1.8.dp else 1.5.dp,
                    color = if (hoveredTab != null) HerdrColors.Green else HerdrColors.Accent.copy(alpha = 0.85f),
                ),
                shadowElevation = 8.dp,
                modifier = Modifier
                    .offset { IntOffset(orbX.roundToInt(), orbY.roundToInt()) }
                    .size(orbSize)
                    .pointerInput(Unit) {
                        awaitEachGesture {
                            val down = awaitFirstDown(requireUnconsumed = false)
                            down.consume()

                            val wasAlreadyExpanded = expandedRef
                            if (wasAlreadyExpanded) {
                                while (true) {
                                    val ev = awaitPointerEvent()
                                    if (ev.changes.none { it.pressed }) break
                                }
                                expanded = false
                                slideActive = false
                                slideStage = SlideStage.CENTER
                                fingerRootPos = null
                                hoveredPaneId = null
                                hoveredUncachedEnv = false
                                return@awaitEachGesture
                            }

                            val downTimeMs = System.currentTimeMillis()
                            val downLocal = down.position
                            var maxDistMoved = 0f
                            var lastScrollNudgeMs = 0L

                            initSelRef()
                            expanded = true
                            slideActive = true
                            slideStage = SlideStage.ENV
                            haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)

                            val g0 = geomRef
                            fingerRootPos = Offset(g0.orbX + downLocal.x, g0.orbY + downLocal.y)

                            while (true) {
                                val event = awaitPointerEvent()
                                val primary = event.changes.firstOrNull { it.id == down.id } ?: event.changes.firstOrNull()
                                if (primary == null || !primary.pressed) {
                                    primary?.consume()
                                    break
                                }
                                primary.consume()

                                val g = geomRef
                                val rootPos = Offset(g.orbX + primary.position.x, g.orbY + primary.position.y)
                                fingerRootPos = rootPos

                                val moveDist = hypot(primary.position.x - downLocal.x, primary.position.y - downLocal.y)
                                if (moveDist > maxDistMoved) maxDistMoved = moveDist

                                val dx = rootPos.x - g.anchorX
                                val dy = rootPos.y - g.anchorY
                                val dist = hypot(dx, dy)
                                val inwardX = if (g.dockRight) -dx else dx
                                val relAngleDeg = Math.toDegrees(atan2(dy.toDouble(), inwardX.toDouble())).toFloat()

                                // Hysteresis thresholds prevent flickering at ring boundaries:
                                // Forward lock thresholds are midway between rings;
                                // Backward unlock thresholds require pulling slightly closer inward.
                                val centerDeadzone = g.rEnv * 0.44f
                                val lockEnvThreshold = (g.rEnv + g.rWs) * 0.50f
                                val unlockEnvThreshold = g.rEnv * 1.12f
                                val lockWsThreshold = (g.rWs + g.rTab) * 0.50f
                                val unlockWsThreshold = g.rWs * 1.06f

                                val curStage = slideStageRef
                                val nextStage = when (curStage) {
                                    SlideStage.CENTER -> when {
                                        dist >= lockEnvThreshold -> SlideStage.WORKSPACE
                                        dist >= centerDeadzone -> SlideStage.ENV
                                        else -> SlideStage.CENTER
                                    }

                                    SlideStage.ENV -> when {
                                        dist < centerDeadzone -> SlideStage.CENTER
                                        dist >= lockEnvThreshold -> SlideStage.WORKSPACE
                                        else -> SlideStage.ENV
                                    }

                                    SlideStage.WORKSPACE -> when {
                                        dist < centerDeadzone -> SlideStage.CENTER
                                        dist < unlockEnvThreshold -> SlideStage.ENV
                                        dist >= lockWsThreshold && workspacesRef.isNotEmpty() -> SlideStage.TAB
                                        else -> SlideStage.WORKSPACE
                                    }

                                    SlideStage.TAB -> when {
                                        dist < centerDeadzone -> SlideStage.CENTER
                                        dist < unlockEnvThreshold -> SlideStage.ENV
                                        dist < unlockWsThreshold -> SlideStage.WORKSPACE
                                        else -> SlideStage.TAB
                                    }
                                }

                                if (nextStage != curStage) {
                                    slideStage = nextStage
                                    haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                    if (nextStage != SlideStage.TAB) {
                                        hoveredPaneId = null
                                    }
                                    if (nextStage != SlideStage.WORKSPACE) {
                                        hoveredUncachedEnv = false
                                    }
                                    if (nextStage == SlideStage.WORKSPACE) {
                                        // Ensure selected workspace is valid & refresh preview for locked env
                                        val lockedSlot = selectedEnvRef
                                        if (selectedWsRef == null && lockedSlot.workspaces.isNotEmpty()) {
                                            selectedWorkspaceId = lockedSlot.workspaces.first().workspaceId
                                        }
                                        refreshPreviewRef(lockedSlot.profileId, false)
                                    }
                                }

                                val nowMs = System.currentTimeMillis()
                                when (nextStage) {
                                    SlideStage.CENTER -> {
                                        hoveredPaneId = null
                                        hoveredUncachedEnv = false
                                    }

                                    SlideStage.ENV -> {
                                        // Only select among Environments/Machines
                                        val envs = fullVisibleEnvsRef
                                        val nearest = envs.minByOrNull { abs(it.angleDeg - relAngleDeg) }
                                        if (nearest != null && abs(nearest.angleDeg - relAngleDeg) <= 44f) {
                                            val slot = nearest.item
                                            if (slot.key != selectedEnvRef.key) {
                                                selectedEnvKey = slot.key
                                                selectedWorkspaceId = slot.workspaces.firstOrNull()?.workspaceId ?: ""
                                                wsScroll = 0f
                                                tabScroll = 0f
                                                haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                                refreshPreviewRef(slot.profileId, false)
                                            }
                                        }
                                        if (envSlotsRef.size > maxEnvVisible && nowMs - lastScrollNudgeMs > 180L) {
                                            val maxS = (envSlotsRef.size - maxEnvVisible).toFloat()
                                            if (relAngleDeg < -62f && envScroll > 0f) {
                                                envScroll = (envScroll - 1f).coerceIn(0f, maxS)
                                                lastScrollNudgeMs = nowMs
                                                haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                            } else if (relAngleDeg > 62f && envScroll < maxS) {
                                                envScroll = (envScroll + 1f).coerceIn(0f, maxS)
                                                lastScrollNudgeMs = nowMs
                                                haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                            }
                                        }
                                    }

                                    SlideStage.WORKSPACE -> {
                                        // Machine is LOCKED! Sweep full fan freely to choose Workspace.
                                        val wsList = fullVisibleWsRef
                                        if (wsList.isEmpty()) {
                                            hoveredUncachedEnv = true
                                        } else {
                                            hoveredUncachedEnv = false
                                            val nearest = wsList.minByOrNull { abs(it.angleDeg - relAngleDeg) }
                                            if (nearest != null) {
                                                val ws = nearest.item
                                                if (ws.workspaceId != selectedWsRef?.workspaceId) {
                                                    selectedWorkspaceId = ws.workspaceId
                                                    tabScroll = 0f
                                                    haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                                }
                                            }
                                            if (workspacesRef.size > maxWsVisible && nowMs - lastScrollNudgeMs > 180L) {
                                                val maxS = (workspacesRef.size - maxWsVisible).toFloat()
                                                if (relAngleDeg < -64f && wsScroll > 0f) {
                                                    wsScroll = (wsScroll - 1f).coerceIn(0f, maxS)
                                                    lastScrollNudgeMs = nowMs
                                                    haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                                } else if (relAngleDeg > 64f && wsScroll < maxS) {
                                                    wsScroll = (wsScroll + 1f).coerceIn(0f, maxS)
                                                    lastScrollNudgeMs = nowMs
                                                    haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                                }
                                            }
                                        }
                                    }

                                    SlideStage.TAB -> {
                                        // Machine & Workspace are LOCKED! Sweep full fan freely to pick Tab.
                                        val tList = fullVisibleTabsRef
                                        val nearest = tList.minByOrNull { abs(it.angleDeg - relAngleDeg) }
                                        if (nearest != null) {
                                            val pane = nearest.item
                                            if (hoveredPaneId != pane.paneId) {
                                                hoveredPaneId = pane.paneId
                                                haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                            }
                                        } else {
                                            hoveredPaneId = null
                                        }
                                        if (tabsRef.size > maxTabVisible && nowMs - lastScrollNudgeMs > 180L) {
                                            val maxS = (tabsRef.size - maxTabVisible).toFloat()
                                            if (relAngleDeg < -66f && tabScroll > 0f) {
                                                tabScroll = (tabScroll - 1f).coerceIn(0f, maxS)
                                                lastScrollNudgeMs = nowMs
                                                haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                            } else if (relAngleDeg > 66f && tabScroll < maxS) {
                                                tabScroll = (tabScroll + 1f).coerceIn(0f, maxS)
                                                lastScrollNudgeMs = nowMs
                                                haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                            }
                                        }
                                    }
                                }
                            }

                            // Finger released!
                            val elapsedMs = System.currentTimeMillis() - downTimeMs
                            val chosenTab = hoveredTabRef
                            val chosenEnv = selectedEnvRef
                            val wantUncachedSwitch = hoveredUncachedRef

                            slideActive = false
                            slideStage = SlideStage.CENTER
                            fingerRootPos = null
                            hoveredPaneId = null
                            hoveredUncachedEnv = false

                            when {
                                chosenTab != null && chosenEnv.hostId != null -> {
                                    haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                                    expanded = false
                                    jumpToTabRef(
                                        chosenEnv.profileId,
                                        chosenEnv.hostId,
                                        chosenEnv.hostName ?: chosenEnv.hostId,
                                        chosenTab,
                                    )
                                }

                                wantUncachedSwitch -> {
                                    haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                    expanded = false
                                    switchProfileRef(chosenEnv.profileId)
                                }

                                maxDistMoved < tapSlopPx && elapsedMs < 260L -> {
                                    // Quick tap -> keep wheel open in sticky tap-mode
                                    expanded = true
                                }

                                else -> {
                                    expanded = false
                                }
                            }
                        }
                    },
            ) {
                Box(contentAlignment = Alignment.Center) {
                    if (expanded) {
                        Icon(
                            imageVector = Icons.Default.Close,
                            contentDescription = "取消",
                            tint = HerdrColors.TextPrimary,
                            modifier = Modifier.size(20.dp),
                        )
                    } else {
                        Canvas(modifier = Modifier.size(24.dp)) {
                            val c = Offset(size.width / 2f, size.height / 2f)
                            val stroke = Stroke(width = 1.9.dp.toPx(), cap = StrokeCap.Round)
                            val start = if (dockRight) 125f else -55f
                            val sweep = 110f
                            drawArc(
                                color = HerdrColors.Green,
                                startAngle = start,
                                sweepAngle = sweep,
                                useCenter = false,
                                topLeft = Offset(1f, 1f),
                                size = Size(size.width - 2f, size.height - 2f),
                                style = stroke,
                            )
                            drawArc(
                                color = HerdrColors.Purple,
                                startAngle = start,
                                sweepAngle = sweep,
                                useCenter = false,
                                topLeft = Offset(size.width * 0.19f, size.height * 0.19f),
                                size = Size(size.width * 0.62f, size.height * 0.62f),
                                style = stroke,
                            )
                            drawCircle(
                                color = HerdrColors.Accent,
                                radius = 3.2.dp.toPx(),
                                center = c,
                            )
                        }
                    }
                }
            }
        }
    }
}

private fun <T> visibleWindow(
    items: List<T>,
    scrollOffset: Float,
    maxVisible: Int,
): List<PlacedWheelItem<T>> {
    if (items.isEmpty()) return emptyList()
    val count = minOf(items.size, maxVisible)
    val startIdx = scrollOffset.roundToInt().coerceIn(0, maxOf(0, items.size - count))
    val slice = items.subList(startIdx, minOf(items.size, startIdx + count))

    val spanDeg = when (slice.size) {
        1 -> 0f
        2 -> 46f
        3 -> 80f
        4 -> 106f
        5 -> 124f
        else -> 138f
    }
    val stepDeg = if (slice.size <= 1) 0f else spanDeg / (slice.size - 1)
    val startDeg = -spanDeg / 2f

    return slice.mapIndexed { idx, item ->
        val relDeg = startDeg + idx * stepDeg
        PlacedWheelItem(item = item, angleDeg = relDeg)
    }
}

private fun polarToOffset(
    anchorX: Float,
    anchorY: Float,
    radiusPx: Float,
    relativeAngleDeg: Float,
): Offset {
    val isRightDocked = anchorX > 1f
    val rad = Math.toRadians(relativeAngleDeg.toDouble())
    val dx = (cos(rad) * radiusPx).toFloat() * if (isRightDocked) -1f else 1f
    val dy = (sin(rad) * radiusPx).toFloat()
    return Offset(anchorX + dx, anchorY + dy)
}

@Composable
private fun RadialNodePill(
    centerX: Float,
    centerY: Float,
    screenWidthPx: Float,
    title: String,
    subtitle: String?,
    badge: String?,
    accentColor: Color,
    selected: Boolean,
    isLiveCurrent: Boolean,
    maxWidthDp: Int,
    statusDotColor: Color? = null,
    dimmed: Boolean = false,
    onClick: () -> Unit,
) {
    val density = LocalDensity.current
    val edgeMarginPx = with(density) { 8.dp.toPx() }
    val fallbackW = with(density) { (maxWidthDp.dp).toPx() }
    val fallbackH = with(density) { (if (subtitle != null) 42.dp else 32.dp).toPx() }
    var measuredSize by remember { mutableStateOf(IntSize.Zero) }

    val wPx = if (measuredSize.width > 0) measuredSize.width.toFloat() else fallbackW
    val hPx = if (measuredSize.height > 0) measuredSize.height.toFloat() else fallbackH
    val maxX = maxOf(edgeMarginPx, screenWidthPx - wPx - edgeMarginPx)
    val xPx = (centerX - wPx / 2f).coerceIn(edgeMarginPx, maxX).roundToInt()
    val yPx = (centerY - hPx / 2f).roundToInt()

    val bgColor = when {
        dimmed -> accentColor.copy(alpha = 0.22f)
        selected -> accentColor.copy(alpha = 0.36f)
        isLiveCurrent -> HerdrColors.SurfaceElevated
        else -> HerdrColors.Surface.copy(alpha = 0.94f)
    }
    val borderColor = when {
        dimmed -> accentColor.copy(alpha = 0.72f)
        selected -> accentColor
        isLiveCurrent -> HerdrColors.Green.copy(alpha = 0.75f)
        else -> HerdrColors.Border
    }

    Surface(
        color = bgColor,
        shape = RoundedCornerShape(18.dp),
        border = BorderStroke(if (selected && !dimmed) 2.dp else 1.2.dp, borderColor),
        shadowElevation = if (selected && !dimmed) 8.dp else 2.dp,
        modifier = Modifier
            .offset { IntOffset(xPx, yPx) }
            .alpha(if (dimmed) 0.78f else 1f)
            .widthIn(min = 52.dp, max = maxWidthDp.dp)
            .onSizeChanged { measuredSize = it }
            .clip(RoundedCornerShape(18.dp))
            .clickable(onClick = onClick),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 9.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp),
        ) {
            if (statusDotColor != null) {
                Box(
                    modifier = Modifier
                        .size(7.dp)
                        .clip(CircleShape)
                        .background(statusDotColor),
                )
            } else if (isLiveCurrent) {
                Box(
                    modifier = Modifier
                        .size(6.dp)
                        .clip(CircleShape)
                        .background(HerdrColors.Green),
                )
            }
            Column(modifier = Modifier.weight(1f, fill = false)) {
                Text(
                    text = title,
                    color = if (selected) HerdrColors.TextPrimary else HerdrColors.TextPrimary.copy(alpha = 0.92f),
                    fontSize = 11.5.sp,
                    fontWeight = if (selected) FontWeight.Bold else FontWeight.Medium,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                if (!subtitle.isNullOrBlank()) {
                    Text(
                        text = subtitle,
                        color = HerdrColors.TextSecondary,
                        fontSize = 9.5.sp,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
            if (!badge.isNullOrBlank()) {
                Text(
                    text = badge,
                    color = if (selected) accentColor else HerdrColors.TextSecondary,
                    fontSize = 10.sp,
                    fontWeight = FontWeight.SemiBold,
                )
            }
        }
    }
}

@Composable
private fun RecentTabChip(
    entry: RecentTabEntry,
    onClick: () -> Unit,
) {
    Surface(
        color = HerdrColors.SurfaceElevated.copy(alpha = 0.94f),
        shape = RoundedCornerShape(12.dp),
        border = BorderStroke(1.dp, HerdrColors.Border),
        modifier = Modifier
            .clip(RoundedCornerShape(12.dp))
            .clickable(onClick = onClick),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 9.dp, vertical = 5.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Text(
                text = entry.profileName,
                color = HerdrColors.Accent,
                fontSize = 10.5.sp,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1,
            )
            Text(
                text = "·",
                color = HerdrColors.TextSecondary,
                fontSize = 10.5.sp,
            )
            Text(
                text = entry.title,
                color = HerdrColors.TextPrimary,
                fontSize = 11.sp,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.widthIn(max = 110.dp),
            )
        }
    }
}

@Composable
private fun RingLegendDot(color: Color, label: String) {
    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Box(
            modifier = Modifier
                .size(7.dp)
                .clip(CircleShape)
                .background(color),
        )
        Text(
            text = label,
            color = HerdrColors.TextSecondary,
            fontSize = 10.5.sp,
        )
    }
}

private fun paneStatusColor(status: String): Color = when (status.lowercase()) {
    "running", "working", "busy", "active" -> HerdrColors.Green
    "waiting", "needs_input", "attention" -> HerdrColors.Amber
    "error", "failed" -> HerdrColors.Red
    else -> HerdrColors.TextSecondary.copy(alpha = 0.7f)
}

private fun findCachedPane(state: AppUiState, recent: RecentTabEntry): HerdrPane? {
    if (recent.profileId == state.activeProfileId && recent.hostId == state.selectedHostId) {
        state.snapshot?.workspaces?.flatMap { it.panes }
            ?.firstOrNull { it.paneId == recent.paneId }
            ?.let { return it }
    }
    val snap = state.cachedHostSnapshots[CachedHostSnapshot.keyOf(recent.profileId, recent.hostId)]
        ?: return null
    return snap.workspaces.flatMap { it.panes }.firstOrNull { it.paneId == recent.paneId }
}

private fun buildEnvSlots(state: AppUiState): List<EnvWheelSlot> {
    val validProfiles = state.profiles.filter { it.isValid }
    val slots = mutableListOf<EnvWheelSlot>()

    for (profile in validProfiles) {
        val isActiveProfile = profile.id == state.activeProfileId
        val cachedForProfile = state.cachedHostSnapshots.values
            .filter { it.profileId == profile.id }
            .associateBy { it.hostId }

        val hostIds = LinkedHashSet<String>()
        if (isActiveProfile) {
            state.discovery.hosts.filter { it.isHerdrTunnel }.forEach { hostIds.add(it.hostId) }
            state.selectedHostId?.let { hostIds.add(it) }
        }
        cachedForProfile.keys.forEach { hostIds.add(it) }

        if (hostIds.isEmpty()) {
            slots.add(
                EnvWheelSlot(
                    key = "${profile.id}::none",
                    profileId = profile.id,
                    profileName = profile.displayProfileName,
                    hostId = null,
                    hostName = null,
                    showHostSublabel = false,
                    workspaces = emptyList(),
                    isCurrent = isActiveProfile,
                )
            )
        } else {
            val multiHost = hostIds.size > 1
            for (hid in hostIds) {
                val liveHost = if (isActiveProfile) {
                    state.discovery.hosts.firstOrNull { it.hostId == hid }
                } else {
                    null
                }
                val cached = cachedForProfile[hid]
                val hostName = liveHost?.name ?: cached?.hostName ?: hid
                val workspaces = if (isActiveProfile && hid == state.selectedHostId && state.snapshot != null) {
                    state.snapshot.workspaces
                } else {
                    cached?.workspaces.orEmpty()
                }
                slots.add(
                    EnvWheelSlot(
                        key = "${profile.id}::$hid",
                        profileId = profile.id,
                        profileName = profile.displayProfileName,
                        hostId = hid,
                        hostName = hostName,
                        showHostSublabel = multiHost,
                        workspaces = workspaces,
                        isCurrent = isActiveProfile && hid == state.selectedHostId,
                    )
                )
            }
        }
    }
    return slots
}
