package dev.termbridge.herdr.ui

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.SurfaceTexture
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.text.InputType
import android.text.TextUtils
import android.util.TypedValue
import android.view.GestureDetector
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.ScaleGestureDetector
import android.view.Surface
import android.view.TextureView
import android.view.View
import android.view.ViewGroup
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.Button
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.HorizontalScrollView
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import android.widget.Toast
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import dev.termbridge.herdr.data.AppDiagnostics
import dev.termbridge.herdr.data.PairingConfig
import dev.termbridge.herdr.data.PairingStore
import dev.termbridge.herdr.desktop.AacAudioPlayer
import dev.termbridge.herdr.desktop.DesktopH264StreamClient
import dev.termbridge.herdr.desktop.H264TextureDecoder

private data class QualityPreset(
    val id: String,
    val label: String,
    val maxWidth: Int,
    val fps: Int,
    val bitrateKbps: Int,
)

private val H264_PRESETS = listOf(
    QualityPreset("eco", "省流", 960, 24, 500),
    QualityPreset("smooth", "流畅", 1280, 30, 1000),
    QualityPreset("hd", "高清", 1920, 30, 2400),
)

private data class H264ShortcutKey(val label: String, val code: String)

private val H264_SHORTCUTS = listOf(
    H264ShortcutKey("Esc", "esc"),
    H264ShortcutKey("Tab", "tab"),
    H264ShortcutKey("⌫", "backspace"),
    H264ShortcutKey("Enter", "enter"),
    H264ShortcutKey("⌘C", "cmd_c"),
    H264ShortcutKey("⌘V", "cmd_v"),
    H264ShortcutKey("⌘A", "cmd_a"),
    H264ShortcutKey("⌘Z", "cmd_z"),
    H264ShortcutKey("⌘Tab", "cmd_tab"),
    H264ShortcutKey("←桌面", "space_left"),
    H264ShortcutKey("桌面→", "space_right"),
    H264ShortcutKey("调度中心", "mission_control"),
)

/**
 * Ultra-low-latency hardware H.264 remote desktop viewer using Android native
 * `TextureView` + `MediaCodec("video/avc")` over the encrypted TermBridge Relay
 * `"desktop"` stream. Automatically falls back to legacy VNC [RemoteDesktopActivity]
 * if connecting to an older Mac host.
 */
class H264DesktopActivity : Activity(), TextureView.SurfaceTextureListener {
    companion object {
        private const val EXTRA_CONFIG_ID = "config_id"
        private const val EXTRA_HOST_ID = "host_id"
        private const val EXTRA_HOST_NAME = "host_name"

        fun createIntent(context: Context, configId: String, hostId: String, hostName: String): Intent =
            Intent(context, H264DesktopActivity::class.java)
                .putExtra(EXTRA_CONFIG_ID, configId)
                .putExtra(EXTRA_HOST_ID, hostId)
                .putExtra(EXTRA_HOST_NAME, hostName)
    }

    private val bgColor = Color.parseColor("#0D1117")
    private val surfaceColor = Color.parseColor("#161B22")
    private val elevatedColor = Color.parseColor("#21262D")
    private val borderColor = Color.parseColor("#30363D")
    private val textPrimary = Color.parseColor("#E6EDF3")
    private val textSecondary = Color.parseColor("#8B949E")
    private val accentColor = Color.parseColor("#58A6FF")
    private val greenColor = Color.parseColor("#3FB950")
    private val amberColor = Color.parseColor("#D29922")
    private val redColor = Color.parseColor("#F85149")

    private val mainHandler = Handler(Looper.getMainLooper())

    private lateinit var config: PairingConfig
    private lateinit var hostId: String
    private lateinit var hostName: String

    private lateinit var textureView: TextureView
    private lateinit var statusDotView: View
    private lateinit var statusSubView: TextView
    private lateinit var presetBtn: TextView
    private lateinit var audioBtn: TextView
    private lateinit var dragModeBtn: TextView
    private lateinit var keyboardBtn: TextView
    private lateinit var keyboardBar: LinearLayout
    private lateinit var textInput: EditText
    private lateinit var overlayView: LinearLayout
    private lateinit var overlaySpinner: ProgressBar
    private lateinit var overlayMessage: TextView
    private lateinit var overlayRetryBtn: Button
    private lateinit var overlayVncBtn: Button

    private var streamClient: DesktopH264StreamClient? = null
    private var decoder: H264TextureDecoder? = null
    private var audioPlayer: AacAudioPlayer? = null
    private var renderSurface: Surface? = null

    private var presetIndex = 1 // default "smooth" (1280px, 30fps, ~1000kbps)
    private var audioEnabled = true
    private var dragMouseMode = false
    private var accessibilityGranted = true
    private var hasFallbackTriggered = false
    private var firstFrameRendered = false

    // Video & Viewport Transform state
    private var videoWidth = 1280
    private var videoHeight = 800
    private var viewWidth = 1
    private var viewHeight = 1
    private var zoom = 1f
    private var panX = 0f
    private var panY = 0f
    private var drawnLeft = 0f
    private var drawnTop = 0f
    private var drawnW = 1f
    private var drawnH = 1f
    private val transformMatrix = Matrix()

    // Touch state
    private lateinit var gestureDetector: GestureDetector
    private lateinit var scaleDetector: ScaleGestureDetector
    private var isMouseDragging = false
    private var isTwoFingerScrolling = false
    private var lastPanX = 0f
    private var lastPanY = 0f
    private var lastScrollY = 0f
    private var lastScrollX = 0f
    private var lastMoveSentMs = 0L

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        WindowCompat.setDecorFitsSystemWindows(window, false)
        window.statusBarColor = surfaceColor
        window.navigationBarColor = surfaceColor

        val configId = intent.getStringExtra(EXTRA_CONFIG_ID).orEmpty()
        hostId = intent.getStringExtra(EXTRA_HOST_ID).orEmpty()
        hostName = intent.getStringExtra(EXTRA_HOST_NAME).orEmpty().ifBlank { hostId }
        val storeState = PairingStore(this).loadStore()
        config = storeState.profiles.firstOrNull { it.id == configId } ?: storeState.activeProfile
        if (!config.isValid || hostId.isBlank()) {
            finish()
            return
        }

        setupGestureDetectors()
        setContentView(buildContentView())
        startStream()
    }

    override fun onDestroy() {
        streamClient?.close()
        streamClient = null
        decoder?.close()
        decoder = null
        audioPlayer?.stop()
        audioPlayer = null
        renderSurface?.release()
        renderSurface = null
        super.onDestroy()
    }

    // --- TextureView.SurfaceTextureListener ---

    override fun onSurfaceTextureAvailable(st: SurfaceTexture, width: Int, height: Int) {
        viewWidth = maxOf(1, width)
        viewHeight = maxOf(1, height)
        renderSurface?.release()
        val s = Surface(st)
        renderSurface = s
        decoder?.attachSurface(s)
        applyTransform()
    }

    override fun onSurfaceTextureSizeChanged(st: SurfaceTexture, width: Int, height: Int) {
        viewWidth = maxOf(1, width)
        viewHeight = maxOf(1, height)
        applyTransform()
    }

    override fun onSurfaceTextureDestroyed(st: SurfaceTexture): Boolean {
        decoder?.detachSurface()
        renderSurface?.release()
        renderSurface = null
        return true
    }

    override fun onSurfaceTextureUpdated(st: SurfaceTexture) = Unit

    // --- Stream Lifecycle ---

    private fun startStream() {
        firstFrameRendered = false
        streamClient?.close()
        decoder?.close()
        audioPlayer?.stop()
        audioPlayer = AacAudioPlayer()

        showOverlay("正在建立 H.264 硬件实时流...", showSpinner = true, showButtons = false)
        setStatus(amberColor, "H.264 连接中...")

        val dec = H264TextureDecoder(
            onFirstFrameRendered = {
                mainHandler.post {
                    firstFrameRendered = true
                    overlayView.visibility = View.GONE
                    setStatus(
                        if (accessibilityGranted) greenColor else amberColor,
                        if (accessibilityGranted) {
                            "H.264 实时 · ${H264_PRESETS[presetIndex].label}"
                        } else {
                            "观看模式（请在 Mac 辅助功能勾选 Tether）"
                        },
                    )
                }
            },
            onNeedKeyframe = {
                streamClient?.sendRequestKeyframe()
            },
        )
        dec.start()
        renderSurface?.let { dec.attachSurface(it) }
        decoder = dec

        val client = DesktopH264StreamClient(
            config = config,
            hostId = hostId,
            onOpen = {
                val p = H264_PRESETS[presetIndex]
                streamClient?.sendConfig(p.id, p.maxWidth, p.fps, p.bitrateKbps, audio = audioEnabled)
            },
            onHello = { hello ->
                mainHandler.post {
                    videoWidth = hello.width
                    videoHeight = hello.height
                    accessibilityGranted = hello.accessibility
                    applyTransform()
                    dec.configureSize(hello.width, hello.height)
                    if (hello.audio && audioEnabled) {
                        audioPlayer?.start(hello.audioSampleRate, hello.audioChannels)
                    } else {
                        audioPlayer?.stop()
                    }
                    AppDiagnostics.info(
                        "H264",
                        "hello ${hello.width}x${hello.height} fps=${hello.fps} br=${hello.bitrateKbps}k ax=${hello.accessibility} audio=${hello.audio}",
                    )
                    if (!hello.accessibility) {
                        Toast.makeText(
                            this,
                            "Mac 尚未授予「辅助功能」权限，目前可流畅观看；勾选后即可触控点击",
                            Toast.LENGTH_LONG,
                        ).show()
                    }
                }
            },
            onVideoFrame = { isKey, tsMs, annexB ->
                dec.submitFrame(isKey, tsMs, annexB)
            },
            onAudioFrame = { _, aac ->
                if (audioEnabled) {
                    audioPlayer?.submit(aac)
                }
            },
            onStats = { st ->
                mainHandler.post {
                    accessibilityGranted = st.accessibility
                    if (firstFrameRendered) {
                        val sizeText = if (st.avgFrameKb > 0.0) "${st.avgFrameKb}KB" else "静止 0KB"
                        val axTag = if (st.accessibility) "" else " · 仅观看"
                        setStatus(
                            if (st.accessibility) greenColor else amberColor,
                            "H.264 · ${st.fps}fps · $sizeText · ${st.kbps}kbps$axTag",
                        )
                    }
                }
            },
            onPermissionRequired = { msg ->
                mainHandler.post {
                    setStatus(amberColor, "等待 Mac 授权屏幕录制")
                    showOverlay(msg, showSpinner = false, showButtons = true)
                }
            },
            onUnsupportedFallback = { reason ->
                mainHandler.post {
                    if (!hasFallbackTriggered) {
                        hasFallbackTriggered = true
                        AppDiagnostics.info("H264", "falling back to VNC ($reason)")
                        Toast.makeText(this, "目标 Mac 暂未升级 H.264 引擎，自动切换 VNC 模式", Toast.LENGTH_SHORT).show()
                        switchToLegacyVnc()
                    }
                }
            },
            onError = { err ->
                mainHandler.post {
                    setStatus(redColor, err)
                    showOverlay(err, showSpinner = false, showButtons = true)
                }
            },
            onClose = { reason ->
                mainHandler.post {
                    if (!isFinishing && !hasFallbackTriggered) {
                        setStatus(amberColor, reason)
                        showOverlay(reason, showSpinner = false, showButtons = true)
                    }
                }
            },
        )
        streamClient = client
        client.start()
    }

    private fun switchToLegacyVnc() {
        hasFallbackTriggered = true
        streamClient?.close()
        decoder?.close()
        audioPlayer?.stop()
        startActivity(RemoteDesktopActivity.createIntent(this, config.id, hostId, hostName))
        finish()
    }

    private fun cyclePreset() {
        presetIndex = (presetIndex + 1) % H264_PRESETS.size
        val p = H264_PRESETS[presetIndex]
        presetBtn.text = p.label
        streamClient?.sendConfig(p.id, p.maxWidth, p.fps, p.bitrateKbps, audio = audioEnabled)
        Toast.makeText(this, "已切换「${p.label}」(${p.maxWidth}p · ${p.bitrateKbps}kbps)", Toast.LENGTH_SHORT).show()
    }

    private fun toggleAudio() {
        audioEnabled = !audioEnabled
        audioBtn.text = if (audioEnabled) "声音" else "静音"
        audioBtn.background = pillDrawable(if (audioEnabled) Color.parseColor("#1F3A5F") else elevatedColor)
        streamClient?.sendAudioEnabled(audioEnabled)
        if (!audioEnabled) {
            audioPlayer?.stop()
        } else {
            audioPlayer?.start(48_000, 1)
        }
    }

    // --- Viewport Matrix & Touch Coordinate Mapping ---

    private fun applyTransform() {
        if (!::textureView.isInitialized || viewWidth <= 0 || viewHeight <= 0 || videoWidth <= 0 || videoHeight <= 0) {
            return
        }
        val vw = viewWidth.toFloat()
        val vh = viewHeight.toFloat()
        val fitScale = minOf(vw / videoWidth.toFloat(), vh / videoHeight.toFloat())
        drawnW = videoWidth * fitScale * zoom
        drawnH = videoHeight * fitScale * zoom

        drawnLeft = if (drawnW <= vw) {
            panX = 0f
            (vw - drawnW) / 2f
        } else {
            panX = panX.coerceIn(vw - drawnW, 0f)
            panX
        }
        drawnTop = if (drawnH <= vh) {
            panY = 0f
            (vh - drawnH) / 2f
        } else {
            panY = panY.coerceIn(vh - drawnH, 0f)
            panY
        }

        transformMatrix.reset()
        transformMatrix.postScale(drawnW / vw, drawnH / vh)
        transformMatrix.postTranslate(drawnLeft, drawnTop)
        textureView.setTransform(transformMatrix)
    }

    private fun mapTouchToNormalized(x: Float, y: Float): Pair<Float, Float> {
        val nx = ((x - drawnLeft) / maxOf(1f, drawnW)).coerceIn(0f, 1f)
        val ny = ((y - drawnTop) / maxOf(1f, drawnH)).coerceIn(0f, 1f)
        return nx to ny
    }

    private fun setupGestureDetectors() {
        gestureDetector = GestureDetector(
            this,
            object : GestureDetector.SimpleOnGestureListener() {
                override fun onSingleTapConfirmed(e: MotionEvent): Boolean {
                    val (nx, ny) = mapTouchToNormalized(e.x, e.y)
                    streamClient?.sendMouse(DesktopH264StreamClient.MOUSE_LEFT_CLICK, nx, ny)
                    return true
                }

                override fun onDoubleTap(e: MotionEvent): Boolean {
                    val (nx, ny) = mapTouchToNormalized(e.x, e.y)
                    streamClient?.sendMouse(DesktopH264StreamClient.MOUSE_DOUBLE_CLICK, nx, ny)
                    return true
                }

                override fun onLongPress(e: MotionEvent) {
                    if (isMouseDragging || isTwoFingerScrolling) return
                    textureView.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                    val (nx, ny) = mapTouchToNormalized(e.x, e.y)
                    streamClient?.sendMouse(DesktopH264StreamClient.MOUSE_RIGHT_CLICK, nx, ny)
                }
            },
        )

        scaleDetector = ScaleGestureDetector(
            this,
            object : ScaleGestureDetector.SimpleOnScaleGestureListener() {
                override fun onScale(detector: ScaleGestureDetector): Boolean {
                    val prevZoom = zoom
                    val nextZoom = (zoom * detector.scaleFactor).coerceIn(1f, 4.5f)
                    if (nextZoom != prevZoom) {
                        val fx = detector.focusX
                        val fy = detector.focusY
                        val ratio = nextZoom / prevZoom
                        panX = fx - (fx - drawnLeft) * ratio
                        panY = fy - (fy - drawnTop) * ratio
                        zoom = nextZoom
                        applyTransform()
                    }
                    return true
                }
            },
        )
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun handleVideoTouch(event: MotionEvent): Boolean {
        scaleDetector.onTouchEvent(event)
        if (!scaleDetector.isInProgress) {
            gestureDetector.onTouchEvent(event)
        }

        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                lastPanX = event.x
                lastPanY = event.y
                isMouseDragging = false
                isTwoFingerScrolling = false
            }

            MotionEvent.ACTION_POINTER_DOWN -> {
                if (event.pointerCount == 2) {
                    if (isMouseDragging) {
                        val (nx, ny) = mapTouchToNormalized(event.x, event.y)
                        streamClient?.sendMouse(DesktopH264StreamClient.MOUSE_LEFT_UP, nx, ny)
                        isMouseDragging = false
                    }
                    isTwoFingerScrolling = true
                    lastScrollX = (event.getX(0) + event.getX(1)) * 0.5f
                    lastScrollY = (event.getY(0) + event.getY(1)) * 0.5f
                }
            }

            MotionEvent.ACTION_MOVE -> {
                if (event.pointerCount == 2 && !scaleDetector.isInProgress && isTwoFingerScrolling) {
                    val midX = (event.getX(0) + event.getX(1)) * 0.5f
                    val midY = (event.getY(0) + event.getY(1)) * 0.5f
                    val dx = midX - lastScrollX
                    val dy = midY - lastScrollY
                    lastScrollX = midX
                    lastScrollY = midY
                    if (zoom > 1.05f && (kotlin.math.abs(dx) > 1f || kotlin.math.abs(dy) > 1f)) {
                        // Two-finger pan when zoomed in
                        panX += dx
                        panY += dy
                        applyTransform()
                    } else if (kotlin.math.abs(dy) > 2f || kotlin.math.abs(dx) > 2f) {
                        // Two-finger trackpad scroll at 1x zoom
                        val (nx, ny) = mapTouchToNormalized(midX, midY)
                        streamClient?.sendMouse(
                            action = DesktopH264StreamClient.MOUSE_SCROLL,
                            xNorm = nx,
                            yNorm = ny,
                            scrollDx = (dx * 1.6f).toInt(),
                            scrollDy = (dy * 1.6f).toInt(),
                        )
                    }
                } else if (event.pointerCount == 1 && !isTwoFingerScrolling && !scaleDetector.isInProgress) {
                    val dx = event.x - lastPanX
                    val dy = event.y - lastPanY
                    val movedEnough = kotlin.math.hypot(dx.toDouble(), dy.toDouble()) > dp(6)
                    if (!dragMouseMode && zoom > 1.05f) {
                        // 1-finger pan when zoomed in
                        panX += dx
                        panY += dy
                        lastPanX = event.x
                        lastPanY = event.y
                        applyTransform()
                    } else if (dragMouseMode && (isMouseDragging || movedEnough)) {
                        val (nx, ny) = mapTouchToNormalized(event.x, event.y)
                        val now = System.currentTimeMillis()
                        if (!isMouseDragging) {
                            isMouseDragging = true
                            streamClient?.sendMouse(DesktopH264StreamClient.MOUSE_LEFT_DOWN, nx, ny)
                            lastMoveSentMs = now
                        } else if (now - lastMoveSentMs >= 16L) {
                            streamClient?.sendMouse(DesktopH264StreamClient.MOUSE_MOVE, nx, ny)
                            lastMoveSentMs = now
                        }
                    }
                }
            }

            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                if (isMouseDragging) {
                    val (nx, ny) = mapTouchToNormalized(event.x, event.y)
                    streamClient?.sendMouse(DesktopH264StreamClient.MOUSE_LEFT_UP, nx, ny)
                    isMouseDragging = false
                }
                isTwoFingerScrolling = false
            }

            MotionEvent.ACTION_POINTER_UP -> {
                if (event.pointerCount <= 2) {
                    isTwoFingerScrolling = false
                }
            }
        }
        return true
    }

    // --- UI Construction ---

    private fun dp(value: Int): Int =
        TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value.toFloat(), resources.displayMetrics).toInt()

    private fun pillDrawable(fill: Int, stroke: Int = borderColor, radiusDp: Int = 8): GradientDrawable =
        GradientDrawable().apply {
            setColor(fill)
            cornerRadius = dp(radiusDp).toFloat()
            setStroke(dp(1), stroke)
        }

    private fun makeTopAction(text: String, fill: Int = elevatedColor, onClick: () -> Unit): TextView =
        TextView(this).apply {
            this.text = text
            setTextColor(textPrimary)
            textSize = 11.5f
            gravity = Gravity.CENTER
            background = pillDrawable(fill)
            setPadding(dp(9), dp(5), dp(9), dp(5))
            setOnClickListener { onClick() }
        }

    private fun setStatus(dotColor: Int, subtitle: String) {
        (statusDotView.background as? GradientDrawable)?.setColor(dotColor)
        statusSubView.text = subtitle
    }

    private fun showOverlay(msg: String, showSpinner: Boolean, showButtons: Boolean) {
        overlayView.visibility = View.VISIBLE
        overlaySpinner.visibility = if (showSpinner) View.VISIBLE else View.GONE
        overlayMessage.text = msg
        overlayRetryBtn.visibility = if (showButtons) View.VISIBLE else View.GONE
        overlayVncBtn.visibility = if (showButtons) View.VISIBLE else View.GONE
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun buildContentView(): View {
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(bgColor)
            layoutParams = ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            )
        }

        // Top HUD bar
        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(surfaceColor)
            setPadding(dp(8), dp(6), dp(8), dp(6))
        }

        val backBtn = makeTopAction("←", fill = Color.TRANSPARENT) { finish() }.apply {
            textSize = 18f
            setPadding(dp(8), dp(2), dp(8), dp(2))
            background = null
        }
        topBar.addView(backBtn)

        val titleCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = dp(6)
            }
        }
        val titleRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        statusDotView = View(this).apply {
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(amberColor)
            }
            layoutParams = LinearLayout.LayoutParams(dp(8), dp(8)).apply { marginEnd = dp(6) }
        }
        val titleView = TextView(this).apply {
            text = hostName
            setTextColor(textPrimary)
            textSize = 13.5f
            setTypeface(null, Typeface.BOLD)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
        titleRow.addView(statusDotView)
        titleRow.addView(titleView)

        statusSubView = TextView(this).apply {
            text = "H.264 连接中..."
            setTextColor(textSecondary)
            textSize = 10.5f
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
        titleCol.addView(titleRow)
        titleCol.addView(statusSubView)
        topBar.addView(titleCol)

        presetBtn = makeTopAction(H264_PRESETS[presetIndex].label, fill = Color.parseColor("#1F3A5F")) {
            cyclePreset()
        }.apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                marginEnd = dp(5)
            }
        }
        topBar.addView(presetBtn)

        audioBtn = makeTopAction(if (audioEnabled) "声音" else "静音", fill = Color.parseColor("#1F3A5F")) {
            toggleAudio()
        }.apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                marginEnd = dp(5)
            }
        }
        topBar.addView(audioBtn)

        dragModeBtn = makeTopAction("点按") {
            dragMouseMode = !dragMouseMode
            dragModeBtn.text = if (dragMouseMode) "拖曳" else "点按"
            dragModeBtn.background = pillDrawable(if (dragMouseMode) accentColor else elevatedColor)
            dragModeBtn.setTextColor(if (dragMouseMode) bgColor else textPrimary)
        }.apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                marginEnd = dp(5)
            }
        }
        topBar.addView(dragModeBtn)

        keyboardBtn = makeTopAction("键盘") { toggleKeyboardBar() }.apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                marginEnd = dp(5)
            }
        }
        topBar.addView(keyboardBtn)

        val resetBtn = makeTopAction("1:1") {
            zoom = 1f
            panX = 0f
            panY = 0f
            applyTransform()
        }.apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                marginEnd = dp(5)
            }
        }
        topBar.addView(resetBtn)

        val vncBtn = makeTopAction("VNC") { switchToLegacyVnc() }
        topBar.addView(vncBtn)

        root.addView(topBar)

        // Video Frame container
        val videoContainer = FrameLayout(this).apply {
            setBackgroundColor(Color.BLACK)
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f)
        }

        textureView = TextureView(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            )
            surfaceTextureListener = this@H264DesktopActivity
            setOnTouchListener { _, event -> handleVideoTouch(event) }
        }
        videoContainer.addView(textureView)

        // Loading / Permission Overlay
        overlayView = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setBackgroundColor(Color.parseColor("#E60D1117"))
            setPadding(dp(28), dp(24), dp(28), dp(24))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            )
        }
        overlaySpinner = ProgressBar(this).apply {
            layoutParams = LinearLayout.LayoutParams(dp(36), dp(36)).apply { bottomMargin = dp(14) }
        }
        overlayMessage = TextView(this).apply {
            text = "正在建立 H.264 硬件实时流..."
            setTextColor(textPrimary)
            textSize = 14f
            gravity = Gravity.CENTER
        }
        val btnRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(18) }
        }
        overlayRetryBtn = Button(this).apply {
            text = "重试连接"
            visibility = View.GONE
            setOnClickListener { startStream() }
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                marginEnd = dp(10)
            }
        }
        overlayVncBtn = Button(this).apply {
            text = "改用 VNC"
            visibility = View.GONE
            setOnClickListener { switchToLegacyVnc() }
        }
        btnRow.addView(overlayRetryBtn)
        btnRow.addView(overlayVncBtn)
        overlayView.addView(overlaySpinner)
        overlayView.addView(overlayMessage)
        overlayView.addView(btnRow)
        videoContainer.addView(overlayView)

        root.addView(videoContainer)

        // Collapsible Bottom Keyboard & Shortcut Bar
        keyboardBar = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(surfaceColor)
            visibility = View.GONE
            setPadding(dp(8), dp(6), dp(8), dp(8))
        }

        val keyScroll = HorizontalScrollView(this).apply {
            isHorizontalScrollBarEnabled = false
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { bottomMargin = dp(6) }
        }
        val keyRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        for (def in H264_SHORTCUTS) {
            keyRow.addView(
                makeTopAction(def.label) {
                    streamClient?.sendKey(def.code)
                }.apply {
                    layoutParams = LinearLayout.LayoutParams(
                        ViewGroup.LayoutParams.WRAP_CONTENT,
                        ViewGroup.LayoutParams.WRAP_CONTENT,
                    ).apply { marginEnd = dp(6) }
                },
            )
        }
        keyScroll.addView(keyRow)
        keyboardBar.addView(keyScroll)

        val inputRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        textInput = EditText(this).apply {
            hint = "输入中英文发送到 Mac..."
            setHintTextColor(textSecondary)
            setTextColor(textPrimary)
            textSize = 13.5f
            background = pillDrawable(elevatedColor)
            setPadding(dp(10), dp(8), dp(10), dp(8))
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
            imeOptions = EditorInfo.IME_ACTION_SEND
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = dp(8)
            }
            setOnEditorActionListener { _, actionId, _ ->
                if (actionId == EditorInfo.IME_ACTION_SEND) {
                    sendTypedText(withEnter = true)
                    true
                } else {
                    false
                }
            }
        }
        val sendBtn = makeTopAction("发送", fill = accentColor) {
            sendTypedText(withEnter = false)
        }.apply {
            setTextColor(bgColor)
            setTypeface(null, Typeface.BOLD)
            setPadding(dp(14), dp(8), dp(14), dp(8))
        }
        inputRow.addView(textInput)
        inputRow.addView(sendBtn)
        keyboardBar.addView(inputRow)
        root.addView(keyboardBar)

        // Edge-to-edge WindowInsets (status bar + navigation bar + IME)
        ViewCompat.setOnApplyWindowInsetsListener(root) { _, insets ->
            val sysBars = insets.getInsets(WindowInsetsCompat.Type.systemBars())
            val ime = insets.getInsets(WindowInsetsCompat.Type.ime())
            topBar.setPadding(dp(8) + sysBars.left, dp(6) + sysBars.top, dp(8) + sysBars.right, dp(6))
            val bottomPad = maxOf(sysBars.bottom, ime.bottom)
            root.setPadding(0, 0, 0, bottomPad)
            insets
        }

        return root
    }

    private fun toggleKeyboardBar() {
        val show = keyboardBar.visibility != View.VISIBLE
        keyboardBar.visibility = if (show) View.VISIBLE else View.GONE
        val imm = getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
        if (show) {
            textInput.requestFocus()
            imm?.showSoftInput(textInput, InputMethodManager.SHOW_IMPLICIT)
        } else {
            imm?.hideSoftInputFromWindow(textInput.windowToken, 0)
        }
    }

    private fun sendTypedText(withEnter: Boolean) {
        val text = textInput.text?.toString().orEmpty()
        if (text.isNotEmpty()) {
            streamClient?.sendText(text)
            textInput.setText("")
        }
        if (withEnter) {
            streamClient?.sendKey("enter")
        }
    }
}
