package dev.termbridge.herdr.ui

import android.annotation.SuppressLint
import android.app.Activity
import android.app.AlertDialog
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.text.InputType
import android.text.TextUtils
import android.util.Base64
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.inputmethod.EditorInfo
import android.webkit.ConsoleMessage
import android.webkit.JavascriptInterface
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.HorizontalScrollView
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import androidx.core.graphics.Insets
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import dev.termbridge.herdr.data.AppDiagnostics
import dev.termbridge.herdr.data.PairingConfig
import dev.termbridge.herdr.data.PairingStore
import dev.termbridge.herdr.network.VncTunnelClient
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.atomic.AtomicBoolean

private const val VNC_TAG = "TermBridgeVNC"
private const val VNC_PREFS = "termbridge_vnc_creds"

private data class DesktopKeyDef(val label: String, val code: String)

private val DESKTOP_SHORTCUT_KEYS = listOf(
    DesktopKeyDef("Esc", "esc"),
    DesktopKeyDef("Tab", "tab"),
    DesktopKeyDef("⌫", "backspace"),
    DesktopKeyDef("Enter", "enter"),
    DesktopKeyDef("⌘C", "cmd_c"),
    DesktopKeyDef("⌘V", "cmd_v"),
    DesktopKeyDef("⌘A", "cmd_a"),
    DesktopKeyDef("←桌面", "space_left"),
    DesktopKeyDef("桌面→", "space_right"),
    DesktopKeyDef("调度中心", "mission_control"),
)

/**
 * Dedicated native Activity hosting offline embedded noVNC in a standard Android
 * ViewGroup (LinearLayout + WebView), avoiding Jetpack Compose AndroidView(WebView)
 * surface-composition conflicts on Android 15+ / OEM ROMs and supporting free
 * portrait/landscape rotation.
 */
class RemoteDesktopActivity : Activity() {
    companion object {
        private const val EXTRA_CONFIG_ID = "config_id"
        private const val EXTRA_HOST_ID = "host_id"
        private const val EXTRA_HOST_NAME = "host_name"

        fun createIntent(context: Context, configId: String, hostId: String, hostName: String): Intent =
            Intent(context, RemoteDesktopActivity::class.java)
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
    private lateinit var credKey: String

    private lateinit var webView: WebView
    private lateinit var titleView: TextView
    private lateinit var statusDotView: View
    private lateinit var statusSubView: TextView
    private lateinit var viewOnlyBtn: TextView
    private lateinit var scaleModeBtn: TextView
    private lateinit var keyboardBtn: TextView
    private lateinit var overlayView: LinearLayout
    private lateinit var overlaySpinner: ProgressBar
    private lateinit var overlayMessage: TextView
    private lateinit var overlayActionsRow: LinearLayout
    private lateinit var keyboardBar: LinearLayout
    private lateinit var textInput: EditText

    private var tunnel: VncTunnelClient? = null
    private var loginDialog: AlertDialog? = null

    private var status: String = "connecting"
    private var statusDetail: String = "正在加载远程桌面组件…"
    private var fitScreen: Boolean = true
    private var viewOnly: Boolean = false
    private var showKeyboardBar: Boolean = false
    private var savedAttempted: Boolean = false
    private var authError: String? = null
    private var pageReady: Boolean = false
    private var destroyed: Boolean = false
    private val pendingRxChunks = ConcurrentLinkedQueue<ByteArray>()
    private val rxDrainScheduled = AtomicBoolean(false)

    private fun dp(value: Int): Int =
        TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value.toFloat(), resources.displayMetrics).toInt()

    private fun pillBackground(fillColor: Int, strokeColor: Int = borderColor, radiusDp: Int = 8): GradientDrawable =
        GradientDrawable().apply {
            setColor(fillColor)
            setStroke(dp(1), strokeColor)
            cornerRadius = dp(radiusDp).toFloat()
        }

    private fun dotDrawable(color: Int): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(color)
        }

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val configId = intent.getStringExtra(EXTRA_CONFIG_ID).orEmpty()
        hostId = intent.getStringExtra(EXTRA_HOST_ID).orEmpty()
        hostName = intent.getStringExtra(EXTRA_HOST_NAME).orEmpty().ifBlank { hostId }

        val store = PairingStore(this).loadStore()
        val resolved = store.profiles.firstOrNull { it.id == configId } ?: store.activeProfile
        if (!resolved.isValid || hostId.isBlank()) {
            finish()
            return
        }
        config = resolved
        credKey = "${config.id}:$hostId"

        @Suppress("DEPRECATION")
        window.statusBarColor = bgColor
        @Suppress("DEPRECATION")
        window.navigationBarColor = bgColor
        WindowCompat.getInsetsController(window, window.decorView).apply {
            isAppearanceLightStatusBars = false
            isAppearanceLightNavigationBars = false
        }

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(bgColor)
            layoutParams = ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            )
        }

        val topBar = buildTopToolbar()
        val topDivider = View(this).apply {
            setBackgroundColor(borderColor)
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(1))
        }

        val viewportContainer = FrameLayout(this).apply {
            setBackgroundColor(bgColor)
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f)
        }

        webView = buildWebView()
        viewportContainer.addView(
            webView,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            ),
        )

        overlayView = buildStatusOverlay()
        viewportContainer.addView(
            overlayView,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            ),
        )

        keyboardBar = buildKeyboardBar()

        root.addView(topBar)
        root.addView(topDivider)
        root.addView(viewportContainer)
        root.addView(keyboardBar)

        setContentView(root)

        ViewCompat.setOnApplyWindowInsetsListener(root) { v, windowInsets ->
            val sysBars: Insets = windowInsets.getInsets(WindowInsetsCompat.Type.systemBars())
            val ime: Insets = windowInsets.getInsets(WindowInsetsCompat.Type.ime())
            val bottom = maxOf(sysBars.bottom, ime.bottom)
            v.setPadding(sysBars.left, sysBars.top, sysBars.right, bottom)
            windowInsets
        }

        updateStatusUi()
        AppDiagnostics.info("VNC", "RemoteDesktopActivity created host=$hostId")
        Log.i(VNC_TAG, "RemoteDesktopActivity created host=$hostId")
        webView.loadUrl("https://desktop.termbridge.local/novnc/index.html")
    }

    override fun onResume() {
        super.onResume()
        if (::webView.isInitialized) {
            webView.onResume()
        }
    }

    override fun onPause() {
        if (::webView.isInitialized) {
            webView.onPause()
        }
        super.onPause()
    }

    override fun onDestroy() {
        destroyed = true
        pendingRxChunks.clear()
        loginDialog?.dismiss()
        loginDialog = null
        tunnel?.close()
        tunnel = null
        if (::webView.isInitialized) {
            runCatching { webView.evaluateJavascript("window.__vnc && window.__vnc.disconnect()", null) }
            runCatching { webView.removeJavascriptInterface("VncBridge") }
            runCatching { (webView.parent as? ViewGroup)?.removeView(webView) }
            runCatching { webView.destroy() }
        }
        super.onDestroy()
    }

    private fun buildTopToolbar(): LinearLayout {
        val bar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(surfaceColor)
            setPadding(dp(6), dp(6), dp(8), dp(6))
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            )
        }

        val backBtn = makeToolbarButton("←", textPrimary, "返回工作区") {
            finish()
        }
        bar.addView(backBtn)

        val titleCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(4), 0, dp(4), 0)
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        }

        titleView = TextView(this).apply {
            text = hostName
            setTextColor(textPrimary)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14.5f)
            setTypeface(null, Typeface.BOLD)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
        titleCol.addView(titleView)

        val subRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        statusDotView = View(this).apply {
            background = dotDrawable(amberColor)
            layoutParams = LinearLayout.LayoutParams(dp(7), dp(7)).apply {
                marginEnd = dp(5)
            }
        }
        statusSubView = TextView(this).apply {
            text = statusDetail
            setTextColor(textSecondary)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
        subRow.addView(statusDotView)
        subRow.addView(statusSubView)
        titleCol.addView(subRow)
        bar.addView(titleCol)

        viewOnlyBtn = makeToolbarChip("触控", accentColor) {
            viewOnly = !viewOnly
            evalJs("window.__vnc && window.__vnc.setViewOnly($viewOnly)")
            updateToolbarToggles()
            updateStatusUi()
        }
        scaleModeBtn = makeToolbarChip("适应", textSecondary) {
            fitScreen = !fitScreen
            evalJs("window.__vnc && window.__vnc.setScaleMode($fitScreen)")
            updateToolbarToggles()
        }
        keyboardBtn = makeToolbarChip("键盘", textSecondary) {
            showKeyboardBar = !showKeyboardBar
            keyboardBar.visibility = if (showKeyboardBar) View.VISIBLE else View.GONE
            updateToolbarToggles()
        }
        val reconnectBtn = makeToolbarChip("重连", textPrimary) {
            startTunnel()
        }

        bar.addView(viewOnlyBtn)
        bar.addView(scaleModeBtn)
        bar.addView(keyboardBtn)
        bar.addView(reconnectBtn)
        return bar
    }

    private fun makeToolbarButton(label: String, color: Int, desc: String, onClick: () -> Unit): TextView =
        TextView(this).apply {
            text = label
            contentDescription = desc
            setTextColor(color)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
            gravity = Gravity.CENTER
            minWidth = dp(40)
            minHeight = dp(40)
            setPadding(dp(6), dp(4), dp(6), dp(4))
            setOnClickListener { onClick() }
        }

    private fun makeToolbarChip(label: String, color: Int, onClick: () -> Unit): TextView =
        TextView(this).apply {
            text = label
            setTextColor(color)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            gravity = Gravity.CENTER
            background = pillBackground(elevatedColor, borderColor, 8)
            setPadding(dp(9), dp(6), dp(9), dp(6))
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply {
                marginStart = dp(5)
            }
            setOnClickListener { onClick() }
        }

    private fun updateToolbarToggles() {
        viewOnlyBtn.text = if (viewOnly) "仅看" else "触控"
        viewOnlyBtn.setTextColor(if (viewOnly) amberColor else accentColor)
        scaleModeBtn.text = if (fitScreen) "适应" else "放大"
        scaleModeBtn.setTextColor(if (fitScreen) textSecondary else accentColor)
        keyboardBtn.setTextColor(if (showKeyboardBar) accentColor else textSecondary)
    }

    private fun buildStatusOverlay(): LinearLayout {
        val box = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setBackgroundColor(Color.argb(232, 13, 17, 23))
            setPadding(dp(28), dp(24), dp(28), dp(24))
        }

        overlaySpinner = ProgressBar(this).apply {
            isIndeterminate = true
            layoutParams = LinearLayout.LayoutParams(dp(40), dp(40)).apply {
                bottomMargin = dp(14)
            }
        }
        box.addView(overlaySpinner)

        overlayMessage = TextView(this).apply {
            text = statusDetail
            setTextColor(textSecondary)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13.5f)
            gravity = Gravity.CENTER
        }
        box.addView(overlayMessage)

        overlayActionsRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            visibility = View.GONE
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(16)
            }
        }

        val retryBtn = Button(this).apply {
            text = "重新连接"
            isAllCaps = false
            setTextColor(accentColor)
            background = pillBackground(elevatedColor, accentColor, 8)
            setPadding(dp(16), dp(8), dp(16), dp(8))
            setOnClickListener { startTunnel() }
        }
        val clearCredsBtn = Button(this).apply {
            text = "清除密码重登"
            isAllCaps = false
            setTextColor(textSecondary)
            background = pillBackground(elevatedColor, borderColor, 8)
            setPadding(dp(14), dp(8), dp(14), dp(8))
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply {
                marginStart = dp(10)
            }
            setOnClickListener {
                getSharedPreferences(VNC_PREFS, MODE_PRIVATE).edit()
                    .remove("$credKey:user")
                    .remove("$credKey:pass")
                    .apply()
                startTunnel()
            }
        }
        overlayActionsRow.addView(retryBtn)
        overlayActionsRow.addView(clearCredsBtn)
        box.addView(overlayActionsRow)
        return box
    }

    private fun buildKeyboardBar(): LinearLayout {
        val container = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(surfaceColor)
            visibility = View.GONE
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            )
        }

        container.addView(
            View(this).apply {
                setBackgroundColor(borderColor)
                layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(1))
            },
        )

        val keysScroll = HorizontalScrollView(this).apply {
            isHorizontalScrollBarEnabled = false
            setPadding(dp(10), dp(7), dp(10), dp(7))
        }
        val keysRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        for (k in DESKTOP_SHORTCUT_KEYS) {
            val chip = TextView(this).apply {
                text = k.label
                setTextColor(textPrimary)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
                typeface = Typeface.MONOSPACE
                background = pillBackground(elevatedColor, borderColor, 8)
                setPadding(dp(10), dp(6), dp(10), dp(6))
                layoutParams = LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                ).apply {
                    marginEnd = dp(7)
                }
                setOnClickListener {
                    evalJs("window.__vnc && window.__vnc.sendSpecialKey('${k.code}')")
                }
            }
            keysRow.addView(chip)
        }
        keysScroll.addView(keysRow)
        container.addView(keysScroll)

        val inputRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(10), dp(4), dp(10), dp(8))
        }
        textInput = EditText(this).apply {
            hint = "输入文字（支持中文粘贴到 Mac）"
            setHintTextColor(textSecondary)
            setTextColor(textPrimary)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            isSingleLine = true
            imeOptions = EditorInfo.IME_ACTION_SEND
            background = pillBackground(elevatedColor, borderColor, 8)
            setPadding(dp(12), dp(9), dp(12), dp(9))
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            setOnEditorActionListener { _, actionId, _ ->
                if (actionId == EditorInfo.IME_ACTION_SEND) {
                    sendTypedText()
                    true
                } else {
                    false
                }
            }
        }
        val sendBtn = TextView(this).apply {
            text = "发送"
            setTextColor(bgColor)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            setTypeface(null, Typeface.BOLD)
            gravity = Gravity.CENTER
            background = pillBackground(accentColor, accentColor, 8)
            setPadding(dp(14), dp(9), dp(14), dp(9))
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply {
                marginStart = dp(8)
            }
            setOnClickListener { sendTypedText() }
        }
        inputRow.addView(textInput)
        inputRow.addView(sendBtn)
        container.addView(inputRow)
        return container
    }

    private fun sendTypedText() {
        val text = textInput.text?.toString().orEmpty()
        if (text.isEmpty()) return
        textInput.setText("")
        evalJs("window.__vnc && window.__vnc.sendText(${JSONObject.quote(text)})")
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun buildWebView(): WebView = WebView(this).apply {
        setBackgroundColor(Color.TRANSPARENT)
        settings.javaScriptEnabled = true
        settings.allowFileAccess = false
        settings.allowContentAccess = false
        settings.domStorageEnabled = false
        settings.setSupportMultipleWindows(false)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            settings.isAlgorithmicDarkeningAllowed = false
        }
        isVerticalScrollBarEnabled = false
        isHorizontalScrollBarEnabled = false

        addJavascriptInterface(JsBridge(), "VncBridge")

        webChromeClient = object : WebChromeClient() {
            override fun onConsoleMessage(cm: ConsoleMessage): Boolean {
                val msg = "[JS ${cm.messageLevel()}] ${cm.message()} (${cm.sourceId()}:${cm.lineNumber()})"
                Log.d(VNC_TAG, msg)
                if (cm.messageLevel() == ConsoleMessage.MessageLevel.ERROR ||
                    cm.messageLevel() == ConsoleMessage.MessageLevel.WARNING
                ) {
                    AppDiagnostics.warn("VNC_JS", cm.message())
                }
                return true
            }
        }

        webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest) = true

            override fun shouldInterceptRequest(
                view: WebView,
                request: WebResourceRequest,
            ): WebResourceResponse {
                val uri = request.url
                if (uri.scheme == "https" &&
                    uri.host == "desktop.termbridge.local" &&
                    uri.path?.startsWith("/novnc/") == true
                ) {
                    val assetPath = uri.path!!.removePrefix("/")
                    if (!assetPath.contains("..")) {
                        val mime = when {
                            assetPath.endsWith(".js") -> "text/javascript"
                            assetPath.endsWith(".css") -> "text/css"
                            assetPath.endsWith(".html") -> "text/html"
                            else -> "text/plain"
                        }
                        val stream = runCatching { assets.open(assetPath) }.getOrNull()
                        if (stream != null) {
                            return WebResourceResponse(mime, "UTF-8", stream)
                        }
                    }
                }
                return WebResourceResponse(
                    "text/plain",
                    "UTF-8",
                    404,
                    "Not Found",
                    emptyMap(),
                    ByteArrayInputStream(ByteArray(0)),
                )
            }

            override fun onReceivedError(
                view: WebView,
                request: WebResourceRequest,
                error: WebResourceError,
            ) {
                if (request.isForMainFrame) {
                    val desc = error.description?.toString().orEmpty()
                    AppDiagnostics.error("VNC", "WebView load error: $desc")
                    Log.e(VNC_TAG, "WebView load error: $desc")
                    status = "error"
                    statusDetail = "远程桌面视图加载失败：$desc"
                    updateStatusUi()
                }
            }

            override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                val crashed = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) detail.didCrash() else true
                AppDiagnostics.error("VNC", "WebView render process gone (didCrash=$crashed)")
                Log.e(VNC_TAG, "WebView render process gone didCrash=$crashed")
                status = "error"
                statusDetail = "渲染进程已退出，请返回后重新打开"
                updateStatusUi()
                return true
            }
        }
    }

    private fun evalJs(js: String) {
        if (destroyed) return
        mainHandler.post {
            if (!destroyed && ::webView.isInitialized) {
                webView.evaluateJavascript(js, null)
            }
        }
    }

    private fun updateStatusUi() {
        if (destroyed) return
        val dotColor = when (status) {
            "connected" -> greenColor
            "connecting" -> amberColor
            else -> redColor
        }
        statusDotView.background = dotDrawable(dotColor)
        statusSubView.text = when (status) {
            "connected" -> {
                val modeText = if (viewOnly) "仅查看" else "可触控"
                if (statusDetail.isNotBlank()) "已连接 · $modeText · $statusDetail" else "已连接 · $modeText"
            }
            "connecting" -> statusDetail
            else -> "未连接"
        }

        if (status == "connected") {
            overlayView.visibility = View.GONE
        } else {
            overlayView.visibility = View.VISIBLE
            overlaySpinner.visibility = if (status == "connecting") View.VISIBLE else View.GONE
            overlayMessage.text = statusDetail
            overlayMessage.setTextColor(if (status == "error") redColor else textSecondary)
            overlayActionsRow.visibility =
                if (status == "error" || status == "disconnected") View.VISIBLE else View.GONE
        }
    }

    private fun enqueueRxChunk(bytes: ByteArray) {
        if (destroyed || bytes.isEmpty()) return
        pendingRxChunks.add(bytes)
        if (rxDrainScheduled.compareAndSet(false, true)) {
            mainHandler.post { drainRxChunks() }
        }
    }

    private fun drainRxChunks() {
        rxDrainScheduled.set(false)
        if (destroyed || !::webView.isInitialized) {
            pendingRxChunks.clear()
            return
        }
        val first = pendingRxChunks.poll() ?: return
        val combined: ByteArray = if (pendingRxChunks.isEmpty()) {
            first
        } else {
            val out = ByteArrayOutputStream(maxOf(first.size * 2, 32 * 1024))
            out.write(first)
            while (out.size() < 192 * 1024) {
                val next = pendingRxChunks.poll() ?: break
                out.write(next)
            }
            out.toByteArray()
        }
        val b64 = Base64.encodeToString(combined, Base64.NO_WRAP)
        webView.evaluateJavascript("window.__vnc && window.__vnc.onData('$b64')", null)
        if (!pendingRxChunks.isEmpty() && rxDrainScheduled.compareAndSet(false, true)) {
            mainHandler.post { drainRxChunks() }
        }
    }

    private fun startTunnel() {
        if (destroyed || !pageReady) return
        tunnel?.close()
        tunnel = null
        pendingRxChunks.clear()
        savedAttempted = false
        authError = null
        status = "connecting"
        statusDetail = "正在连接 $hostName 屏幕共享…"
        updateStatusUi()

        evalJs("window.__vnc && window.__vnc.start()")

        val client = VncTunnelClient(
            config = config,
            hostId = hostId,
            onOpen = {
                mainHandler.post {
                    statusDetail = "已建立隧道，正在协商画面…"
                    updateStatusUi()
                }
                evalJs("window.__vnc && window.__vnc.onOpen()")
            },
            onData = { bytes ->
                enqueueRxChunk(bytes)
            },
            onError = { err ->
                mainHandler.post {
                    status = "error"
                    statusDetail = err
                    updateStatusUi()
                }
                evalJs("window.__vnc && window.__vnc.onError(${JSONObject.quote(err)})")
            },
            onClose = { reason ->
                mainHandler.post {
                    if (status != "error") {
                        status = "disconnected"
                        statusDetail = reason
                        updateStatusUi()
                    }
                }
                evalJs("window.__vnc && window.__vnc.onClose(${JSONObject.quote(reason)})")
            },
        )
        tunnel = client
        client.start()
    }

    private fun showLoginDialog(types: List<String>) {
        if (destroyed) return
        loginDialog?.dismiss()
        val needsUser = "username" in types
        val prefs = getSharedPreferences(VNC_PREFS, MODE_PRIVATE)

        val form = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(12), dp(20), dp(4))
        }

        if (!authError.isNullOrBlank()) {
            val errTv = TextView(this).apply {
                text = authError
                setTextColor(redColor)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
                setPadding(0, 0, 0, dp(8))
            }
            form.addView(errTv)
        }

        val userField = EditText(this).apply {
            hint = "Mac 登录用户名（如 nomanker）"
            isSingleLine = true
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD
            setText(prefs.getString("$credKey:user", "").orEmpty())
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                importantForAutofill = View.IMPORTANT_FOR_AUTOFILL_NO
            }
        }
        val passField = EditText(this).apply {
            hint = "密码"
            isSingleLine = true
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                importantForAutofill = View.IMPORTANT_FOR_AUTOFILL_NO
            }
        }
        val rememberBox = CheckBox(this).apply {
            text = "在本机记住该 Mac 登录密码"
            isChecked = true
        }

        if (needsUser) form.addView(userField)
        form.addView(passField)
        form.addView(rememberBox)

        loginDialog = AlertDialog.Builder(this, android.R.style.Theme_Material_Dialog_Alert)
            .setTitle(if (needsUser) "登录 Mac 屏幕共享" else "输入屏幕共享密码")
            .setView(form)
            .setPositiveButton("连接") { _, _ ->
                val u = userField.text?.toString()?.trim().orEmpty()
                val p = passField.text?.toString().orEmpty()
                if (rememberBox.isChecked && p.isNotEmpty()) {
                    prefs.edit()
                        .putString("$credKey:user", u)
                        .putString("$credKey:pass", p)
                        .apply()
                }
                authError = null
                status = "connecting"
                statusDetail = "正在认证登录…"
                updateStatusUi()
                evalJs(
                    "window.__vnc && window.__vnc.sendCredentials(${JSONObject.quote(u)}, ${JSONObject.quote(p)})"
                )
            }
            .setNegativeButton("取消") { _, _ ->
                finish()
            }
            .setOnCancelListener {
                finish()
            }
            .create()
            .also { dlg ->
                dlg.setOnDismissListener {
                    passField.text?.clear()
                    loginDialog = null
                }
                dlg.show()
            }
    }

    private inner class JsBridge {
        @JavascriptInterface
        fun onPageReady() {
            mainHandler.post {
                if (destroyed) return@post
                pageReady = true
                AppDiagnostics.info("VNC", "noVNC page ready host=$hostId")
                Log.i(VNC_TAG, "noVNC page ready host=$hostId")
                startTunnel()
            }
        }

        @JavascriptInterface
        fun sendBase64(b64: String) {
            val bytes = runCatching { Base64.decode(b64, Base64.DEFAULT) }.getOrNull() ?: return
            tunnel?.send(bytes)
        }

        @JavascriptInterface
        fun requestClose() {
            tunnel?.close()
        }

        @JavascriptInterface
        fun onStatus(newStatus: String, detail: String) {
            mainHandler.post {
                if (destroyed) return@post
                status = newStatus
                if (detail.isNotBlank()) statusDetail = detail
                Log.i(VNC_TAG, "status=$newStatus detail=$detail")
                updateStatusUi()
            }
        }

        @JavascriptInterface
        fun onLog(level: String, msg: String) {
            Log.d(VNC_TAG, "[$level] $msg")
            when (level) {
                "E" -> AppDiagnostics.error("VNC", msg)
                "W" -> AppDiagnostics.warn("VNC", msg)
                else -> AppDiagnostics.info("VNC", msg)
            }
        }

        @JavascriptInterface
        fun onCredentialsRequired(typesJson: String) {
            val arr = runCatching { JSONArray(typesJson) }.getOrNull()
            val list = buildList {
                if (arr != null) {
                    for (i in 0 until arr.length()) {
                        add(arr.optString(i))
                    }
                }
            }.ifEmpty { listOf("password") }

            mainHandler.post {
                if (destroyed) return@post
                val prefs = getSharedPreferences(VNC_PREFS, MODE_PRIVATE)
                val savedUser = prefs.getString("$credKey:user", "").orEmpty()
                val savedPass = prefs.getString("$credKey:pass", "").orEmpty()
                val needsUser = "username" in list
                if (!savedAttempted && savedPass.isNotEmpty() && (!needsUser || savedUser.isNotEmpty())) {
                    savedAttempted = true
                    statusDetail = "正在自动认证…"
                    updateStatusUi()
                    evalJs(
                        "window.__vnc && window.__vnc.sendCredentials(${JSONObject.quote(savedUser)}, ${JSONObject.quote(savedPass)})"
                    )
                } else {
                    showLoginDialog(list)
                }
            }
        }

        @JavascriptInterface
        fun onSecurityFailure(reason: String) {
            mainHandler.post {
                if (destroyed) return@post
                authError = reason
                status = "error"
                statusDetail = reason
                updateStatusUi()
            }
        }

        @JavascriptInterface
        fun onDesktopName(name: String) {
            mainHandler.post {
                if (destroyed) return@post
                titleView.text = name
            }
        }
    }
}
