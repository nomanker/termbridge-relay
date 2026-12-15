package dev.termbridge.herdr.browser

import android.Manifest
import android.annotation.SuppressLint
import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback
import android.app.AlertDialog
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.view.View
import android.view.inputmethod.EditorInfo
import android.webkit.*
import android.widget.*
import androidx.webkit.ProxyConfig
import androidx.webkit.ProxyController
import androidx.webkit.WebViewFeature
import dev.termbridge.herdr.BuildConfig
import dev.termbridge.herdr.data.PairingStore
import java.util.concurrent.Executor

/** Separate process: WebView's global proxy cannot affect terminals or remote desktop. */
class DevBrowserActivity : ComponentActivity() {
    companion object {
        private var webViewInitialized = false
        fun createIntent(context: Context, configId: String, hostId: String, hostName: String, url: String = "") =
            Intent(context, DevBrowserActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP)
                .putExtra("config_id", configId).putExtra("host_id", hostId)
                .putExtra("host_name", hostName).putExtra("url", url)
    }

    private lateinit var web: WebView
    private lateinit var address: EditText
    private lateinit var status: TextView
    private var proxy: LocalDevProxy? = null
    private var proxyReady = false
    private var pendingPermission: PermissionRequest? = null
    private var runtimePermissionRequest: PermissionRequest? = null
    private var permissionDialog: AlertDialog? = null
    private val uiExecutor = Executor { runOnUiThread(it) }

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val config = PairingStore(this).loadStore().profiles.firstOrNull { it.id == intent.getStringExtra("config_id") }
        val host = intent.getStringExtra("host_id").orEmpty()
        if (config == null || host.isBlank()) {
            Toast.makeText(this, "请返回工作区，重新选择电脑", Toast.LENGTH_LONG).show()
            finish(); return
        }
        if (!webViewInitialized) {
            if (Build.VERSION.SDK_INT >= 28) WebView.setDataDirectorySuffix("dev-preview")
            webViewInitialized = true
        }
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.PROXY_OVERRIDE) ||
            !WebViewFeature.isFeatureSupported(WebViewFeature.PROXY_OVERRIDE_REVERSE_BYPASS)) {
            Toast.makeText(this, "请先更新 Android System WebView 以使用开发预览", Toast.LENGTH_LONG).show()
            finish(); return
        }
        WebView.setWebContentsDebuggingEnabled(BuildConfig.DEBUG)
        val root = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        // Target SDK 36 draws behind system bars; inset the controls and page.
        root.setOnApplyWindowInsetsListener { v, insets ->
            if (Build.VERSION.SDK_INT >= 30) {
                val bars = insets.getInsets(android.view.WindowInsets.Type.systemBars() or android.view.WindowInsets.Type.ime())
                v.setPadding(bars.left, bars.top, bars.right, bars.bottom)
            } else {
                @Suppress("DEPRECATION")
                v.setPadding(insets.systemWindowInsetLeft, insets.systemWindowInsetTop, insets.systemWindowInsetRight, insets.systemWindowInsetBottom)
            }
            insets
        }
        val toolbar = LinearLayout(this)
        toolbar.addView(Button(this).apply { text = "返回"; setOnClickListener { finish() } })
        toolbar.addView(TextView(this).apply {
            text = "电脑开发预览 · ${intent.getStringExtra("host_name").orEmpty()}"
            setPadding(12, 16, 0, 12)
        }, LinearLayout.LayoutParams(0, -2, 1f))
        root.addView(toolbar)
        val urlRow = LinearLayout(this)
        address = EditText(this).apply {
            setSingleLine(true)
            inputType = android.text.InputType.TYPE_CLASS_TEXT or android.text.InputType.TYPE_TEXT_VARIATION_URI
            imeOptions = EditorInfo.IME_ACTION_GO
            hint = "http://localhost:8765"
            setOnEditorActionListener { _, action, _ ->
                if (action == EditorInfo.IME_ACTION_GO) { navigate(text.toString()); true } else false
            }
        }
        urlRow.addView(address, LinearLayout.LayoutParams(0, -2, 1f))
        urlRow.addView(Button(this).apply { text = "打开"; setOnClickListener { navigate(address.text.toString()) } })
        root.addView(urlRow)
        status = TextView(this).apply { text = "通过中转访问这台电脑的 localhost"; setPadding(16, 4, 16, 8) }
        root.addView(status)
        web = WebView(this).apply {
            settings.javaScriptEnabled = true
            settings.domStorageEnabled = true
            settings.allowFileAccess = false
            settings.allowContentAccess = false
            settings.mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
            settings.mediaPlaybackRequiresUserGesture = true
            webViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                    if (!request.isForMainFrame) return false
                    val url = request.url.toString()
                    val normalized = DevUrlPolicy.normalize(url)
                    if (normalized == url) return false
                    navigate(url)
                    return true
                }
                override fun onPageStarted(view: WebView, url: String, favicon: android.graphics.Bitmap?) {
                    cancelPermission()
                    address.setText(url)
                    status.text = "正在通过中转加载…"
                }
                override fun onPageFinished(view: WebView, url: String) {
                    if (view.progress == 100) status.text = "电脑开发预览 · ${view.title.orEmpty()}"
                }
                override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
                    if (request.isForMainFrame) status.text = "连接失败：请确认电脑在线、端口正确，并更新电脑端 Host"
                }
            }
            webChromeClient = object : WebChromeClient() {
                override fun onPermissionRequest(request: PermissionRequest) = runOnUiThread { askMicrophone(request) }
                override fun onPermissionRequestCanceled(request: PermissionRequest) = runOnUiThread {
                    if (pendingPermission === request) cancelPermission()
                }
            }
        }
        root.addView(web, LinearLayout.LayoutParams(-1, 0, 1f))
        setContentView(root)
        onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() { if (web.canGoBack()) web.goBack() else finish() }
        })
        root.requestApplyInsets()
        proxy = LocalDevProxy(
            connect = { target, listener -> DevTunnelClient(config, host, target, listener) },
            onError = { reason -> runOnUiThread { if (!isDestroyed) status.text = reason } },
        )
        val rules = ProxyConfig.Builder()
            .addProxyRule("socks://127.0.0.1:${proxy!!.port}")
            .removeImplicitRules()
            .addBypassRule("localhost").addBypassRule("127.0.0.1").addBypassRule("[::1]")
            .addBypassRule("0.0.0.0").addBypassRule("[::]")
            .setReverseBypassEnabled(true).build()
        ProxyController.getInstance().setProxyOverride(rules, uiExecutor) {
            if (!isDestroyed) {
                proxyReady = true
                val initial = intent.getStringExtra("url").orEmpty()
                if (initial.isNotBlank()) navigate(initial)
            }
        }
    }

    private fun navigate(input: String) {
        if (!proxyReady) return
        val url = input.trim()
        val local = DevUrlPolicy.normalize(url)
        if (local != null) {
            cancelPermission()
            address.clearFocus()
            (getSystemService(Context.INPUT_METHOD_SERVICE) as android.view.inputmethod.InputMethodManager)
                .hideSoftInputFromWindow(address.windowToken, 0)
            web.loadUrl(local)
        } else if (Uri.parse(url).scheme in setOf("http", "https")) {
            runCatching { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) }
                .onFailure { status.text = "无法打开链接" }
        } else {
            status.text = "请输入电脑的 http://localhost:端口 地址"
        }
    }

    private fun askMicrophone(request: PermissionRequest) {
        val origin = DevUrlPolicy.origin(request.origin.toString())
        if (origin == null || origin != DevUrlPolicy.origin(web.url) ||
            PermissionRequest.RESOURCE_AUDIO_CAPTURE !in request.resources) {
            request.deny(); return
        }
        cancelPermission()
        pendingPermission = request
        permissionDialog = AlertDialog.Builder(this)
            .setTitle("允许网页使用麦克风？")
            .setMessage("$origin 请求语音输入。")
            .setNegativeButton("取消") { _, _ -> cancelPermission() }
            .setOnCancelListener { cancelPermission() }
            .setPositiveButton("允许") { _, _ ->
                if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
                    grantMicrophone()
                } else {
                    runtimePermissionRequest = request
                    requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 701)
                }
            }.show()
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 701) {
            val approved = runtimePermissionRequest
            runtimePermissionRequest = null
            if (approved != null && approved === pendingPermission) {
                if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) grantMicrophone() else cancelPermission()
            }
        }
    }

    private fun grantMicrophone() {
        val request = pendingPermission ?: return
        pendingPermission = null
        if (DevUrlPolicy.origin(request.origin.toString()) == DevUrlPolicy.origin(web.url)) {
            request.grant(arrayOf(PermissionRequest.RESOURCE_AUDIO_CAPTURE))
        } else request.deny()
    }

    private fun cancelPermission() {
        pendingPermission?.deny()
        pendingPermission = null
        permissionDialog?.dismiss()
        permissionDialog = null
    }

    override fun onDestroy() {
        cancelPermission()
        if (::web.isInitialized) { web.stopLoading(); web.destroy() }
        proxy?.close()
        if (proxyReady) ProxyController.getInstance().clearProxyOverride(uiExecutor) {}
        super.onDestroy()
    }
}
