package dev.termbridge.herdr.ui

import android.annotation.SuppressLint
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.webkit.JavascriptInterface
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.foundation.BorderStroke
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
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.AspectRatio
import androidx.compose.material.icons.filled.Keyboard
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.TouchApp
import androidx.compose.material.icons.filled.Visibility
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import dev.termbridge.herdr.data.PairingConfig
import dev.termbridge.herdr.network.RemoteHost
import dev.termbridge.herdr.network.VncTunnelClient
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayInputStream

private data class DesktopKeyItem(val label: String, val code: String)

private val DESKTOP_KEYS = listOf(
    DesktopKeyItem("Esc", "esc"),
    DesktopKeyItem("Tab", "tab"),
    DesktopKeyItem("⌫", "backspace"),
    DesktopKeyItem("Enter", "enter"),
    DesktopKeyItem("⌘C", "cmd_c"),
    DesktopKeyItem("⌘V", "cmd_v"),
    DesktopKeyItem("⌘A", "cmd_a"),
    DesktopKeyItem("←桌面", "space_left"),
    DesktopKeyItem("桌面→", "space_right"),
    DesktopKeyItem("调度中心", "mission_control"),
)

private const val VNC_PREFS = "termbridge_vnc_creds"

@SuppressLint("SetJavaScriptEnabled")
@Composable
fun RemoteDesktopScreen(
    config: PairingConfig,
    host: RemoteHost,
    onBack: () -> Unit,
) {
    val context = LocalContext.current
    val mainHandler = remember { Handler(Looper.getMainLooper()) }
    val credKey = "${config.id}:${host.hostId}"
    val credsPrefs = remember { context.getSharedPreferences(VNC_PREFS, Context.MODE_PRIVATE) }

    var status by remember { mutableStateOf("connecting") }
    var statusDetail by remember { mutableStateOf("正在连接 Mac 屏幕共享…") }
    var desktopName by remember { mutableStateOf(host.name) }
    var fitScreen by remember { mutableStateOf(true) }
    var viewOnly by remember { mutableStateOf(false) }
    var showKeyboardBar by remember { mutableStateOf(false) }
    var textInput by remember { mutableStateOf("") }

    var authTypes by remember { mutableStateOf<List<String>?>(null) }
    var authError by remember { mutableStateOf<String?>(null) }
    var savedAttempted by remember { mutableStateOf(false) }

    val webViewRef = remember { mutableStateOf<WebView?>(null) }
    val tunnelRef = remember { mutableStateOf<VncTunnelClient?>(null) }

    fun evalJs(js: String) {
        mainHandler.post {
            webViewRef.value?.evaluateJavascript(js, null)
        }
    }

    fun startTunnel() {
        tunnelRef.value?.close()
        savedAttempted = false
        authError = null
        status = "connecting"
        statusDetail = "正在连接 ${host.name} 屏幕共享…"
        evalJs("window.__vnc && window.__vnc.start()")

        val tunnel = VncTunnelClient(
            config = config,
            hostId = host.hostId,
            onOpen = {
                mainHandler.post {
                    statusDetail = "已建立隧道，正在协商画面…"
                }
                evalJs("window.__vnc && window.__vnc.onOpen()")
            },
            onData = { bytes ->
                val b64 = Base64.encodeToString(bytes, Base64.NO_WRAP)
                evalJs("window.__vnc && window.__vnc.onData('$b64')")
            },
            onError = { err ->
                mainHandler.post {
                    status = "error"
                    statusDetail = err
                }
                evalJs("window.__vnc && window.__vnc.onError(${JSONObject.quote(err)})")
            },
            onClose = { reason ->
                mainHandler.post {
                    if (status != "error") {
                        status = "disconnected"
                        statusDetail = reason
                    }
                }
                evalJs("window.__vnc && window.__vnc.onClose(${JSONObject.quote(reason)})")
            },
        )
        tunnelRef.value = tunnel
        tunnel.start()
    }

    DisposableEffect(config.id, host.hostId) {
        onDispose {
            tunnelRef.value?.close()
            tunnelRef.value = null
            webViewRef.value?.let { wv ->
                runCatching { wv.evaluateJavascript("window.__vnc && window.__vnc.disconnect()", null) }
                runCatching { wv.destroy() }
            }
            webViewRef.value = null
        }
    }

    val statusDotColor = when (status) {
        "connected" -> HerdrColors.Green
        "connecting" -> HerdrColors.Amber
        else -> HerdrColors.Red
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(HerdrColors.Background)
            .statusBarsPadding()
            .navigationBarsPadding()
            .imePadding(),
    ) {
        // Top native toolbar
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
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = desktopName,
                    color = HerdrColors.TextPrimary,
                    fontSize = 15.sp,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(5.dp),
                ) {
                    Box(
                        modifier = Modifier
                            .size(7.dp)
                            .clip(CircleShape)
                            .background(statusDotColor)
                    )
                    Text(
                        text = when (status) {
                            "connected" -> if (viewOnly) "已连接 · 仅查看" else "已连接 · 可触控"
                            "connecting" -> statusDetail
                            else -> "未连接"
                        },
                        color = HerdrColors.TextSecondary,
                        fontSize = 11.sp,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }

            IconButton(
                onClick = {
                    viewOnly = !viewOnly
                    evalJs("window.__vnc && window.__vnc.setViewOnly($viewOnly)")
                },
            ) {
                Icon(
                    imageVector = if (viewOnly) Icons.Default.Visibility else Icons.Default.TouchApp,
                    contentDescription = if (viewOnly) "仅查看模式" else "触控操作模式",
                    tint = if (viewOnly) HerdrColors.Amber else HerdrColors.Accent,
                )
            }
            IconButton(
                onClick = {
                    fitScreen = !fitScreen
                    evalJs("window.__vnc && window.__vnc.setScaleMode($fitScreen)")
                },
            ) {
                Icon(
                    imageVector = Icons.Default.AspectRatio,
                    contentDescription = if (fitScreen) "适应屏幕" else "原始比例拖动",
                    tint = if (fitScreen) HerdrColors.TextSecondary else HerdrColors.Accent,
                )
            }
            IconButton(onClick = { showKeyboardBar = !showKeyboardBar }) {
                Icon(
                    imageVector = Icons.Default.Keyboard,
                    contentDescription = "键盘与快捷键",
                    tint = if (showKeyboardBar) HerdrColors.Accent else HerdrColors.TextSecondary,
                )
            }
            IconButton(onClick = { startTunnel() }) {
                Icon(
                    imageVector = Icons.Default.Refresh,
                    contentDescription = "重新连接",
                    tint = HerdrColors.TextPrimary,
                )
            }
        }

        HorizontalDivider(color = HerdrColors.Border)

        // Center noVNC Canvas viewport
        Box(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth()
                .background(HerdrColors.Background),
        ) {
            AndroidView(
                modifier = Modifier.fillMaxSize(),
                factory = { ctx ->
                    WebView(ctx).apply {
                        setBackgroundColor(android.graphics.Color.parseColor("#0D1117"))
                        settings.javaScriptEnabled = true
                        settings.allowFileAccess = false
                        settings.allowContentAccess = false
                        settings.domStorageEnabled = false
                        settings.setSupportMultipleWindows(false)
                        isVerticalScrollBarEnabled = false
                        isHorizontalScrollBarEnabled = false

                        val jsBridge = object {
                            @JavascriptInterface
                            fun onPageReady() {
                                mainHandler.post { startTunnel() }
                            }

                            @JavascriptInterface
                            fun sendBase64(b64: String) {
                                val bytes = runCatching { Base64.decode(b64, Base64.DEFAULT) }.getOrNull() ?: return
                                tunnelRef.value?.send(bytes)
                            }

                            @JavascriptInterface
                            fun requestClose() {
                                tunnelRef.value?.close()
                            }

                            @JavascriptInterface
                            fun onStatus(newStatus: String, detail: String) {
                                mainHandler.post {
                                    status = newStatus
                                    if (detail.isNotBlank()) statusDetail = detail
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
                                    val savedUser = credsPrefs.getString("$credKey:user", "").orEmpty()
                                    val savedPass = credsPrefs.getString("$credKey:pass", "").orEmpty()
                                    val needsUser = "username" in list
                                    if (!savedAttempted && savedPass.isNotEmpty() && (!needsUser || savedUser.isNotEmpty())) {
                                        savedAttempted = true
                                        statusDetail = "正在自动认证…"
                                        evalJs(
                                            "window.__vnc && window.__vnc.sendCredentials(${JSONObject.quote(savedUser)}, ${JSONObject.quote(savedPass)})"
                                        )
                                    } else {
                                        authTypes = list
                                    }
                                }
                            }

                            @JavascriptInterface
                            fun onSecurityFailure(reason: String) {
                                mainHandler.post {
                                    authError = reason
                                    status = "error"
                                    statusDetail = reason
                                }
                            }

                            @JavascriptInterface
                            fun onDesktopName(name: String) {
                                mainHandler.post { desktopName = name }
                            }
                        }

                        addJavascriptInterface(jsBridge, "VncBridge")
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
                                        val stream = runCatching { ctx.assets.open(assetPath) }.getOrNull()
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
                        }
                        loadUrl("https://desktop.termbridge.local/novnc/index.html")
                        webViewRef.value = this
                    }
                },
            )

            // Overlay spinner / error card when not connected
            if (status != "connected") {
                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .background(HerdrColors.Background.copy(alpha = 0.88f)),
                    contentAlignment = Alignment.Center,
                ) {
                    Column(
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(12.dp),
                        modifier = Modifier.padding(horizontal = 28.dp),
                    ) {
                        if (status == "connecting") {
                            CircularProgressIndicator(color = HerdrColors.Accent)
                        }
                        Text(
                            text = statusDetail,
                            color = if (status == "error") HerdrColors.Red else HerdrColors.TextSecondary,
                            fontSize = 13.5.sp,
                        )
                        if (status == "error" || status == "disconnected") {
                            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                                OutlinedButton(onClick = { startTunnel() }) {
                                    Text("重新连接", color = HerdrColors.Accent)
                                }
                                OutlinedButton(
                                    onClick = {
                                        credsPrefs.edit()
                                            .remove("$credKey:user")
                                            .remove("$credKey:pass")
                                            .apply()
                                        startTunnel()
                                    },
                                ) {
                                    Text("清除密码重登", color = HerdrColors.TextSecondary)
                                }
                            }
                        }
                    }
                }
            }
        }

        // Collapsible native keyboard & shortcut bar
        if (showKeyboardBar) {
            HorizontalDivider(color = HerdrColors.Border)
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(HerdrColors.Surface),
            ) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .horizontalScroll(rememberScrollState())
                        .padding(horizontal = 10.dp, vertical = 7.dp),
                    horizontalArrangement = Arrangement.spacedBy(7.dp),
                ) {
                    for (k in DESKTOP_KEYS) {
                        Surface(
                            color = HerdrColors.SurfaceElevated,
                            shape = RoundedCornerShape(8.dp),
                            modifier = Modifier
                                .clip(RoundedCornerShape(8.dp))
                                .clickable { evalJs("window.__vnc && window.__vnc.sendSpecialKey('${k.code}')") },
                        ) {
                            Text(
                                text = k.label,
                                color = HerdrColors.TextPrimary,
                                fontSize = 12.sp,
                                fontFamily = FontFamily.Monospace,
                                modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp),
                            )
                        }
                    }
                }
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 10.dp, vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    OutlinedTextField(
                        value = textInput,
                        onValueChange = { textInput = it },
                        placeholder = { Text("输入文字（支持中文粘贴到 Mac）", fontSize = 12.5.sp) },
                        singleLine = true,
                        modifier = Modifier.weight(1f),
                    )
                    Surface(
                        color = if (textInput.isNotEmpty()) HerdrColors.Accent else HerdrColors.SurfaceElevated,
                        shape = RoundedCornerShape(10.dp),
                        border = BorderStroke(1.dp, HerdrColors.Border),
                        modifier = Modifier
                            .size(42.dp)
                            .clip(RoundedCornerShape(10.dp))
                            .clickable(enabled = textInput.isNotEmpty()) {
                                val toSend = textInput
                                textInput = ""
                                evalJs("window.__vnc && window.__vnc.sendText(${JSONObject.quote(toSend)})")
                            },
                    ) {
                        Box(contentAlignment = Alignment.Center) {
                            Icon(
                                imageVector = Icons.AutoMirrored.Filled.Send,
                                contentDescription = "发送文字",
                                tint = if (textInput.isNotEmpty()) HerdrColors.Background else HerdrColors.TextSecondary,
                                modifier = Modifier.size(18.dp),
                            )
                        }
                    }
                }
            }
        }
    }

    // Native credentials dialog (macOS ARD username + password, or VNC password)
    authTypes?.let { types ->
        val needsUser = "username" in types
        var username by remember(types) {
            mutableStateOf(credsPrefs.getString("$credKey:user", "").orEmpty())
        }
        var password by remember(types) { mutableStateOf("") }
        var rememberCreds by remember(types) { mutableStateOf(true) }

        AlertDialog(
            onDismissRequest = {
                authTypes = null
                onBack()
            },
            containerColor = HerdrColors.Surface,
            title = {
                Text(
                    text = if (needsUser) "登录 Mac 屏幕共享" else "输入屏幕共享密码",
                    color = HerdrColors.TextPrimary,
                    fontSize = 16.sp,
                )
            },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    if (!authError.isNullOrBlank()) {
                        Text(text = authError!!, color = HerdrColors.Red, fontSize = 12.sp)
                    }
                    if (needsUser) {
                        OutlinedTextField(
                            value = username,
                            onValueChange = { username = it },
                            label = { Text("Mac 登录用户名（如 nomanker）") },
                            singleLine = true,
                            modifier = Modifier.fillMaxWidth(),
                        )
                    }
                    OutlinedTextField(
                        value = password,
                        onValueChange = { password = it },
                        label = { Text("密码") },
                        singleLine = true,
                        visualTransformation = PasswordVisualTransformation(),
                        modifier = Modifier.fillMaxWidth(),
                    )
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        modifier = Modifier.clickable { rememberCreds = !rememberCreds },
                    ) {
                        Checkbox(checked = rememberCreds, onCheckedChange = { rememberCreds = it })
                        Spacer(modifier = Modifier.width(4.dp))
                        Text("在本机记住该 Mac 登录密码", color = HerdrColors.TextSecondary, fontSize = 12.5.sp)
                    }
                }
            },
            confirmButton = {
                TextButton(
                    enabled = password.isNotEmpty() && (!needsUser || username.isNotBlank()),
                    onClick = {
                        val u = username.trim()
                        val p = password
                        if (rememberCreds) {
                            credsPrefs.edit()
                                .putString("$credKey:user", u)
                                .putString("$credKey:pass", p)
                                .apply()
                        }
                        authTypes = null
                        authError = null
                        status = "connecting"
                        statusDetail = "正在认证登录…"
                        evalJs(
                            "window.__vnc && window.__vnc.sendCredentials(${JSONObject.quote(u)}, ${JSONObject.quote(p)})"
                        )
                    },
                ) {
                    Text("连接")
                }
            },
            dismissButton = {
                TextButton(
                    onClick = {
                        authTypes = null
                        onBack()
                    },
                ) {
                    Text("取消")
                }
            },
        )
    }
}
