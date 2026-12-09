package dev.termbridge.herdr.ui

import androidx.activity.compose.BackHandler
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectDragGestures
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
import androidx.compose.foundation.layout.height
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
import androidx.compose.material.icons.filled.Refresh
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
import kotlin.math.PI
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

private enum class WheelRing {
    ENV,
    WORKSPACE,
    TAB,
}

/**
 * Edge-docked thumb-friendly concentric radial wheel switcher allowing 1-step
 * cross-environment jumps: Environment (inner arc) -> Workspace (middle arc) -> Tab (outer arc),
 * plus recent cross-environment tabs at the top and smooth rotary dial scrolling.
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

    // Automatically close wheel if keyboard pops up while collapsed/expanded
    LaunchedEffect(imeVisible) {
        if (imeVisible && expanded) {
            expanded = false
        }
    }

    BackHandler(enabled = expanded) {
        expanded = false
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
    var envScroll by remember { mutableFloatStateOf(0f) }
    var wsScroll by remember { mutableFloatStateOf(0f) }
    var tabScroll by remember { mutableFloatStateOf(0f) }

    // Initialize selection to current active environment/workspace whenever opened
    LaunchedEffect(expanded) {
        if (expanded) {
            val activeSlot = envSlots.firstOrNull { it.isCurrent } ?: envSlots.first()
            selectedEnvKey = activeSlot.key
            val currentWsId = state.paneViewer?.pane?.workspaceId
                ?: activeSlot.workspaces.firstOrNull()?.workspaceId
                ?: ""
            selectedWorkspaceId = currentWsId
            envScroll = 0f
            wsScroll = 0f
            tabScroll = 0f

            // Quietly refresh other valid profiles if their catalog cache is stale
            state.profiles
                .filter { it.isValid && it.id != state.activeProfileId }
                .take(3)
                .forEach { onRefreshProfilePreview(it.id, false) }
        }
    }

    val selectedEnv = envSlots.firstOrNull { it.key == selectedEnvKey }
        ?: envSlots.firstOrNull { it.isCurrent }
        ?: envSlots.first()

    val workspaces = selectedEnv.workspaces
    val selectedWs = workspaces.firstOrNull { it.workspaceId == selectedWorkspaceId }
        ?: workspaces.firstOrNull()
    val tabs = selectedWs?.panes.orEmpty()

    // Keep scroll offsets clamped when dataset changes
    val maxEnvVisible = 4
    val maxWsVisible = 5
    val maxTabVisible = 7
    val clampedEnvScroll = envScroll.coerceIn(0f, maxOf(0, envSlots.size - maxEnvVisible).toFloat())
    val clampedWsScroll = wsScroll.coerceIn(0f, maxOf(0, workspaces.size - maxWsVisible).toFloat())
    val clampedTabScroll = tabScroll.coerceIn(0f, maxOf(0, tabs.size - maxTabVisible).toFloat())

    val openProgress by animateFloatAsState(
        targetValue = if (expanded) 1f else 0f,
        animationSpec = tween(durationMillis = 210, easing = FastOutSlowInEasing),
        label = "radial_wheel_open",
    )

    BoxWithConstraints(modifier = Modifier.fillMaxSize()) {
        val widthPx = with(density) { maxWidth.toPx() }
        val heightPx = with(density) { maxHeight.toPx() }
        val dockState = state.orbDockState

        if (expanded || openProgress > 0.01f) {
            val dockRight = dockState.dockRight
            val anchorX = if (dockRight) widthPx else 0f
            val anchorY = (heightPx * dockState.yFraction).coerceIn(heightPx * 0.36f, heightPx * 0.68f)

            val padOppPx = with(density) { 54.dp.toPx() }
            val maxR = minOf(widthPx - padOppPx, heightPx * 0.43f).coerceAtLeast(with(density) { 240.dp.toPx() })
            val rEnv = maxR * 0.33f * openProgress
            val rWs = maxR * 0.63f * openProgress
            val rTab = maxR * 0.94f * openProgress

            val fanHalfDeg = 72f
            val baseAngleDeg = if (dockRight) 180f else 0f

            // Visible slices for each ring
            val visibleEnvs = visibleWindow(envSlots, clampedEnvScroll, maxEnvVisible)
            val visibleWs = visibleWindow(workspaces, clampedWsScroll, maxWsVisible)
            val visibleTabs = visibleWindow(tabs, clampedTabScroll, maxTabVisible)

            // Locate selected angles for visual glowing connector lines
            val selectedEnvAngle = visibleEnvs.firstOrNull { it.item.key == selectedEnv.key }?.angleDeg
            val selectedWsAngle = selectedWs?.let { ws ->
                visibleWs.firstOrNull { it.item.workspaceId == ws.workspaceId }?.angleDeg
            }

            // Rotary drag state tracked by touch radius
            var activeDragRing by remember { mutableStateOf<WheelRing?>(null) }
            var lastDragAngle by remember { mutableFloatStateOf(0f) }
            var lastDetentInt by remember { mutableStateOf(0) }

            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .alpha(openProgress)
                    .background(Color(0xB805080D))
                    .pointerInput(dockRight, anchorX, anchorY, maxR, envSlots.size, workspaces.size, tabs.size) {
                        detectTapGestures {
                            expanded = false
                        }
                    }
                    .pointerInput(dockRight, anchorX, anchorY, maxR, envSlots.size, workspaces.size, tabs.size) {
                        detectDragGestures(
                            onDragStart = { pos ->
                                val dist = hypot(pos.x - anchorX, pos.y - anchorY)
                                activeDragRing = when {
                                    dist < maxR * 0.48f && envSlots.size > maxEnvVisible -> WheelRing.ENV
                                    dist < maxR * 0.78f && workspaces.size > maxWsVisible -> WheelRing.WORKSPACE
                                    dist <= maxR * 1.18f && tabs.size > maxTabVisible -> WheelRing.TAB
                                    else -> null
                                }
                                lastDragAngle = atan2(pos.y - anchorY, pos.x - anchorX)
                                lastDetentInt = when (activeDragRing) {
                                    WheelRing.ENV -> envScroll.roundToInt()
                                    WheelRing.WORKSPACE -> wsScroll.roundToInt()
                                    WheelRing.TAB -> tabScroll.roundToInt()
                                    null -> 0
                                }
                            },
                            onDragEnd = { activeDragRing = null },
                            onDragCancel = { activeDragRing = null },
                            onDrag = { change, _ ->
                                val ring = activeDragRing ?: return@detectDragGestures
                                change.consume()
                                val pos = change.position
                                val curAngle = atan2(pos.y - anchorY, pos.x - anchorX)
                                var delta = curAngle - lastDragAngle
                                while (delta > PI) delta -= (2.0 * PI).toFloat()
                                while (delta < -PI) delta += (2.0 * PI).toFloat()
                                lastDragAngle = curAngle

                                // Invert for right-docked so dragging finger upward scrolls forward naturally
                                val signedDelta = if (dockRight) delta else -delta
                                val stepSensitivity = 2.8f
                                val nextVal = when (ring) {
                                    WheelRing.ENV -> {
                                        val maxS = maxOf(0, envSlots.size - maxEnvVisible).toFloat()
                                        (envScroll + signedDelta * stepSensitivity).coerceIn(0f, maxS).also { envScroll = it }
                                    }
                                    WheelRing.WORKSPACE -> {
                                        val maxS = maxOf(0, workspaces.size - maxWsVisible).toFloat()
                                        (wsScroll + signedDelta * stepSensitivity).coerceIn(0f, maxS).also { wsScroll = it }
                                    }
                                    WheelRing.TAB -> {
                                        val maxS = maxOf(0, tabs.size - maxTabVisible).toFloat()
                                        (tabScroll + signedDelta * stepSensitivity).coerceIn(0f, maxS).also { tabScroll = it }
                                    }
                                }
                                val detent = nextVal.roundToInt()
                                if (detent != lastDetentInt) {
                                    lastDetentInt = detent
                                    haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                }
                            },
                        )
                    }
            ) {
                // Concentric rings + radial glow + active path connectors
                Canvas(modifier = Modifier.fillMaxSize()) {
                    val center = Offset(anchorX, anchorY)
                    val startSweep = baseAngleDeg - fanHalfDeg - 6f
                    val sweepSpan = (fanHalfDeg + 6f) * 2f

                    // Soft radial aura behind the wheel
                    if (rTab > 1f) {
                        drawCircle(
                            brush = Brush.radialGradient(
                                colors = listOf(
                                    HerdrColors.Accent.copy(alpha = 0.22f),
                                    HerdrColors.Surface.copy(alpha = 0.55f),
                                    Color.Transparent,
                                ),
                                center = center,
                                radius = rTab + 60f,
                            ),
                            radius = rTab + 60f,
                            center = center,
                        )
                    }

                    val ringStyle = Stroke(
                        width = 1.5.dp.toPx(),
                        pathEffect = PathEffect.dashPathEffect(floatArrayOf(10f, 10f)),
                        cap = StrokeCap.Round,
                    )
                    val activeRingStyle = Stroke(width = 2.dp.toPx(), cap = StrokeCap.Round)

                    listOf(
                        rEnv to HerdrColors.Accent.copy(alpha = 0.55f),
                        rWs to HerdrColors.Purple.copy(alpha = 0.45f),
                        rTab to HerdrColors.Green.copy(alpha = 0.45f),
                    ).forEach { (r, color) ->
                        if (r > 4f) {
                            drawArc(
                                color = color,
                                startAngle = startSweep,
                                sweepAngle = sweepSpan,
                                useCenter = false,
                                topLeft = Offset(anchorX - r, anchorY - r),
                                size = Size(r * 2f, r * 2f),
                                style = ringStyle,
                            )
                        }
                    }

                    // Connector line: Hub -> Selected Env -> Selected Workspace
                    if (selectedEnvAngle != null && rEnv > 4f) {
                        val envPos = polarToOffset(anchorX, anchorY, rEnv, selectedEnvAngle)
                        drawLine(
                            color = HerdrColors.Accent.copy(alpha = 0.75f),
                            start = center,
                            end = envPos,
                            strokeWidth = 2.dp.toPx(),
                            cap = StrokeCap.Round,
                        )
                        if (selectedWsAngle != null && rWs > 4f) {
                            val wsPos = polarToOffset(anchorX, anchorY, rWs, selectedWsAngle)
                            drawLine(
                                color = HerdrColors.Purple.copy(alpha = 0.7f),
                                start = envPos,
                                end = wsPos,
                                strokeWidth = 2.dp.toPx(),
                                cap = StrokeCap.Round,
                            )
                        }
                    }

                    // Small inner hub arc
                    val hubR = 36.dp.toPx() * openProgress
                    if (hubR > 4f) {
                        drawArc(
                            color = HerdrColors.Accent.copy(alpha = 0.8f),
                            startAngle = startSweep,
                            sweepAngle = sweepSpan,
                            useCenter = false,
                            topLeft = Offset(anchorX - hubR, anchorY - hubR),
                            size = Size(hubR * 2f, hubR * 2f),
                            style = activeRingStyle,
                        )
                    }
                }

                // Top header: Breadcrumb + Refresh + Recent cross-environment tabs
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .statusBarsPadding()
                        .padding(horizontal = 14.dp, vertical = 10.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Surface(
                        color = HerdrColors.Surface.copy(alpha = 0.94f),
                        shape = RoundedCornerShape(14.dp),
                        border = BorderStroke(1.dp, HerdrColors.Border),
                    ) {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(horizontal = 12.dp, vertical = 6.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Column(modifier = Modifier.weight(1f)) {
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
                                }
                                Text(
                                    text = buildString {
                                        append(selectedWs?.label ?: "暂无工作区缓存")
                                        if (tabs.isNotEmpty()) append(" · ${tabs.size} 个 Tab")
                                        if (workspaces.size > maxWsVisible || tabs.size > maxTabVisible) {
                                            append(" · 滑动弧线可旋转")
                                        }
                                    },
                                    color = HerdrColors.TextPrimary,
                                    fontSize = 11.5.sp,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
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
                                    modifier = Modifier.size(30.dp),
                                ) {
                                    Icon(
                                        imageVector = Icons.Default.Refresh,
                                        contentDescription = "刷新环境目录",
                                        tint = HerdrColors.TextSecondary,
                                        modifier = Modifier.size(17.dp),
                                    )
                                }
                            }
                            IconButton(
                                onClick = { expanded = false },
                                modifier = Modifier.size(30.dp),
                            ) {
                                Icon(
                                    imageVector = Icons.Default.Close,
                                    contentDescription = "关闭轮盘",
                                    tint = HerdrColors.TextSecondary,
                                    modifier = Modifier.size(18.dp),
                                )
                            }
                        }
                    }

                    // Recent cross-environment tabs strip (1-tap jump)
                    val currentKey = state.paneViewer?.let {
                        "${state.activeProfileId}::${it.host.hostId}::${it.pane.paneId}"
                    }
                    val recentPicks = state.recentTabs
                        .filterNot { it.identityKey == currentKey }
                        .take(4)

                    if (recentPicks.isNotEmpty()) {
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

                // Ring 1 (Inner): Environments / Hosts
                for (placed in visibleEnvs) {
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
                        maxWidthDp = 96,
                        onClick = {
                            haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            selectedEnvKey = slot.key
                            selectedWorkspaceId = slot.workspaces.firstOrNull()?.workspaceId ?: ""
                            wsScroll = 0f
                            tabScroll = 0f
                            onRefreshProfilePreview(slot.profileId, false)
                        },
                    )
                }

                // Ring 2 (Middle): Workspaces
                if (visibleWs.isNotEmpty()) {
                    for (placed in visibleWs) {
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
                            maxWidthDp = 112,
                            onClick = {
                                haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                selectedWorkspaceId = ws.workspaceId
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
                        title = if (loading) "同步中..." else "点此切换环境",
                        subtitle = if (loading) "正在拉取工作区" else "尚无缓存目录",
                        badge = null,
                        accentColor = HerdrColors.Amber,
                        selected = false,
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

                // Ring 3 (Outer): Tabs / Panes
                for (placed in visibleTabs) {
                    val pane = placed.item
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
                        selected = isCurrentPane,
                        isLiveCurrent = isCurrentPane,
                        maxWidthDp = 122,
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

                // Bottom ring legend & scroll hint
                Row(
                    modifier = Modifier
                        .align(Alignment.BottomCenter)
                        .navigationBarsPadding()
                        .padding(bottom = 14.dp, start = 16.dp, end = 16.dp),
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    RingLegendDot(HerdrColors.Accent, "内环: 环境")
                    RingLegendDot(HerdrColors.Purple, "中环: Workspace")
                    RingLegendDot(HerdrColors.Green, "外环: Tab 直达")
                }

                // Edge close hub button
                val hubSizePx = with(density) { 44.dp.toPx() }
                val hubX = if (dockRight) (widthPx - hubSizePx - with(density) { 4.dp.toPx() }) else with(density) { 4.dp.toPx() }
                Surface(
                    color = HerdrColors.SurfaceElevated,
                    shape = CircleShape,
                    border = BorderStroke(1.5.dp, HerdrColors.Accent),
                    shadowElevation = 6.dp,
                    modifier = Modifier
                        .offset { IntOffset(hubX.roundToInt(), (anchorY - hubSizePx / 2f).roundToInt()) }
                        .size(44.dp)
                        .clickable { expanded = false },
                ) {
                    Box(contentAlignment = Alignment.Center) {
                        Icon(
                            imageVector = Icons.Default.Close,
                            contentDescription = "收起",
                            tint = HerdrColors.TextPrimary,
                            modifier = Modifier.size(20.dp),
                        )
                    }
                }
            }
        } else if (!imeVisible) {
            // Collapsed edge-docked floating radial orb (draggable vertically & flips left/right edge)
            val orbSize = 46.dp
            val orbSizePx = with(density) { orbSize.toPx() }
            val tuckPx = with(density) { 4.dp.toPx() }

            var dragging by remember { mutableStateOf(false) }
            var dragX by remember { mutableFloatStateOf(0f) }
            var dragY by remember { mutableFloatStateOf(0f) }

            val restX = if (dockState.dockRight) (widthPx - orbSizePx + tuckPx) else -tuckPx
            val restY = (heightPx * dockState.yFraction - orbSizePx / 2f)
                .coerceIn(heightPx * 0.16f, heightPx * 0.84f - orbSizePx)

            val displayX = if (dragging) dragX else restX
            val displayY = if (dragging) dragY else restY

            Surface(
                color = HerdrColors.SurfaceElevated.copy(alpha = 0.88f),
                shape = CircleShape,
                border = BorderStroke(1.5.dp, HerdrColors.Accent.copy(alpha = 0.78f)),
                shadowElevation = 8.dp,
                modifier = Modifier
                    .offset { IntOffset(displayX.roundToInt(), displayY.roundToInt()) }
                    .size(orbSize)
                    .pointerInput(widthPx, heightPx, dockState) {
                        detectTapGestures {
                            haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            expanded = true
                        }
                    }
                    .pointerInput(widthPx, heightPx, dockState) {
                        detectDragGestures(
                            onDragStart = {
                                dragging = true
                                dragX = restX
                                dragY = restY
                            },
                            onDragEnd = {
                                dragging = false
                                val nextRight = (dragX + orbSizePx / 2f) >= (widthPx / 2f)
                                val nextYFrac = ((dragY + orbSizePx / 2f) / heightPx).coerceIn(0.18f, 0.82f)
                                onUpdateDockState(OrbDockState(dockRight = nextRight, yFraction = nextYFrac))
                            },
                            onDragCancel = {
                                dragging = false
                            },
                            onDrag = { change, amount ->
                                change.consume()
                                dragX = (dragX + amount.x).coerceIn(-tuckPx, widthPx - orbSizePx + tuckPx)
                                dragY = (dragY + amount.y).coerceIn(heightPx * 0.14f, heightPx * 0.86f - orbSizePx)
                            },
                        )
                    },
            ) {
                Box(contentAlignment = Alignment.Center) {
                    // Crisp 3-ring concentric dial glyph
                    Canvas(modifier = Modifier.size(24.dp)) {
                        val c = Offset(size.width / 2f, size.height / 2f)
                        val stroke = Stroke(width = 1.9.dp.toPx(), cap = StrokeCap.Round)
                        val start = if (dockState.dockRight) 125f else -55f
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

private data class PlacedWheelItem<T>(
    val item: T,
    val angleDeg: Float,
)

private fun <T> visibleWindow(
    items: List<T>,
    scrollOffset: Float,
    maxVisible: Int,
): List<PlacedWheelItem<T>> {
    if (items.isEmpty()) return emptyList()
    val count = minOf(items.size, maxVisible)
    val startIdx = scrollOffset.roundToInt().coerceIn(0, maxOf(0, items.size - count))
    val slice = items.subList(startIdx, minOf(items.size, startIdx + count))
    val fracShift = (scrollOffset - startIdx).coerceIn(-0.45f, 0.45f)

    // Spread items symmetrically along the 132° fan (-66°..+66° relative to horizontal)
    val spanDeg = when (slice.size) {
        1 -> 0f
        2 -> 44f
        3 -> 78f
        4 -> 104f
        5 -> 122f
        else -> 136f
    }
    val stepDeg = if (slice.size <= 1) 0f else spanDeg / (slice.size - 1)
    val startDeg = -spanDeg / 2f

    return slice.mapIndexed { idx, item ->
        val relDeg = startDeg + (idx - fracShift) * stepDeg
        PlacedWheelItem(item = item, angleDeg = relDeg)
    }
}

private fun polarToOffset(
    anchorX: Float,
    anchorY: Float,
    radiusPx: Float,
    relativeAngleDeg: Float,
): Offset {
    // relativeAngleDeg is -68..+68; right-docked mirrors horizontally across X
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
        selected -> accentColor.copy(alpha = 0.28f)
        isLiveCurrent -> HerdrColors.SurfaceElevated
        else -> HerdrColors.Surface.copy(alpha = 0.94f)
    }
    val borderColor = when {
        selected -> accentColor
        isLiveCurrent -> HerdrColors.Green.copy(alpha = 0.75f)
        else -> HerdrColors.Border
    }

    Surface(
        color = bgColor,
        shape = RoundedCornerShape(18.dp),
        border = BorderStroke(if (selected) 1.6.dp else 1.dp, borderColor),
        shadowElevation = if (selected) 6.dp else 2.dp,
        modifier = Modifier
            .offset { IntOffset(xPx, yPx) }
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
