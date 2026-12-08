package dev.termbridge.herdr.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.widget.Toast
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.ContentPaste
import androidx.compose.material.icons.filled.QrCodeScanner
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.termbridge.herdr.BuildConfig
import dev.termbridge.herdr.data.AndroidUpdateState
import dev.termbridge.herdr.data.AppDiagnostics
import dev.termbridge.herdr.data.PairingConfig

@Composable
fun PairingScreen(
    initialConfig: PairingConfig,
    canNavigateBack: Boolean,
    updateState: AndroidUpdateState,
    remoteDiagEnabled: Boolean,
    diagHostId: String,
    onBack: () -> Unit,
    onScanQr: () -> Unit,
    onConnect: (PairingConfig) -> Unit,
    onDisconnect: () -> Unit,
    onCheckUpdate: () -> Unit,
    onToggleRemoteDiag: (Boolean) -> Unit,
    onInstallUpdate: () -> Unit,
) {
    val context = LocalContext.current
    var relayUrl by remember(initialConfig) { mutableStateOf(initialConfig.relayUrl) }
    var secret by remember(initialConfig) { mutableStateOf(initialConfig.secret) }
    var tlsPin by remember(initialConfig) { mutableStateOf(initialConfig.tlsPin) }
    var preferredHost by remember(initialConfig) { mutableStateOf(initialConfig.preferredHostId) }
    var showSecret by remember { mutableStateOf(false) }
    var showDiagDialog by remember { mutableStateOf(false) }
    var errorText by remember { mutableStateOf<String?>(null) }

    fun importPairingLink(raw: String) {
        try {
            val parsed = PairingConfig.parsePairingUri(raw)
            relayUrl = parsed.relayUrl
            secret = parsed.secret
            tlsPin = parsed.tlsPin
            preferredHost = parsed.preferredHostId
            errorText = null
            onConnect(parsed)
        } catch (e: Exception) {
            errorText = e.message ?: "无法解析配对链接"
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(HerdrColors.Background)
            .statusBarsPadding()
            .imePadding()
            .verticalScroll(rememberScrollState())
            .padding(20.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.fillMaxWidth(),
        ) {
            if (canNavigateBack) {
                IconButton(onClick = onBack) {
                    Icon(
                        imageVector = Icons.AutoMirrored.Filled.ArrowBack,
                        contentDescription = "返回",
                        tint = HerdrColors.TextPrimary,
                    )
                }
            }
            Column {
                Text(
                    text = "TermBridge Herdr",
                    color = HerdrColors.TextPrimary,
                    fontSize = 22.sp,
                    fontWeight = FontWeight.Bold,
                )
                Text(
                    text = "直连 Mac Herdr 公开 API · 零布局干扰",
                    color = HerdrColors.TextSecondary,
                    fontSize = 13.sp,
                )
            }
        }

        Card(
            colors = CardDefaults.cardColors(containerColor = HerdrColors.Surface),
            shape = RoundedCornerShape(14.dp),
            modifier = Modifier.fillMaxWidth(),
        ) {
            Column(
                modifier = Modifier.padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Text(
                    text = "快速配对",
                    color = HerdrColors.TextPrimary,
                    fontSize = 15.sp,
                    fontWeight = FontWeight.SemiBold,
                )
                Text(
                    text = "在 Mac 版 TermBridge Herdr.app 中点击“复制配对链接”或扫码，即可自动填入 Relay 地址、密钥与自签证书指纹。",
                    color = HerdrColors.TextSecondary,
                    fontSize = 12.5.sp,
                    lineHeight = 18.sp,
                )
                Row(
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Button(
                        onClick = {
                            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                            val text = cm.primaryClip?.getItemAt(0)?.coerceToText(context)?.toString().orEmpty()
                            if (text.isBlank()) {
                                errorText = "剪贴板为空"
                            } else {
                                importPairingLink(text)
                            }
                        },
                        modifier = Modifier.weight(1f),
                    ) {
                        Icon(
                            imageVector = Icons.Default.ContentPaste,
                            contentDescription = null,
                            modifier = Modifier.padding(end = 6.dp),
                        )
                        Text("粘贴配对链接")
                    }
                    OutlinedButton(
                        onClick = onScanQr,
                        modifier = Modifier.weight(1f),
                    ) {
                        Icon(
                            imageVector = Icons.Default.QrCodeScanner,
                            contentDescription = null,
                            modifier = Modifier.padding(end = 6.dp),
                        )
                        Text("扫码配对")
                    }
                }
            }
        }

        if (errorText != null) {
            Text(
                text = errorText!!,
                color = HerdrColors.Red,
                fontSize = 13.sp,
            )
        }

        Card(
            colors = CardDefaults.cardColors(containerColor = HerdrColors.Surface),
            shape = RoundedCornerShape(14.dp),
            modifier = Modifier.fillMaxWidth(),
        ) {
            Column(
                modifier = Modifier.padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Text(
                    text = "手动配置",
                    color = HerdrColors.TextPrimary,
                    fontSize = 15.sp,
                    fontWeight = FontWeight.SemiBold,
                )
                OutlinedTextField(
                    value = relayUrl,
                    onValueChange = {
                        relayUrl = it
                        errorText = null
                    },
                    label = { Text("Relay URL (wss://... 或 ws://...)") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                OutlinedTextField(
                    value = secret,
                    onValueChange = {
                        secret = it
                        errorText = null
                    },
                    label = { Text("Secret / 房间密钥") },
                    singleLine = true,
                    visualTransformation = if (showSecret) VisualTransformation.None else PasswordVisualTransformation(),
                    trailingIcon = {
                        TextButton(onClick = { showSecret = !showSecret }) {
                            Text(if (showSecret) "隐藏" else "显示", fontSize = 12.sp)
                        }
                    },
                    modifier = Modifier.fillMaxWidth(),
                )
                OutlinedTextField(
                    value = tlsPin,
                    onValueChange = {
                        tlsPin = it
                        errorText = null
                    },
                    label = { Text("TLS 证书指纹 (自签证书 64 位 SHA-256，可选)") },
                    singleLine = true,
                    textStyle = androidx.compose.ui.text.TextStyle(fontFamily = FontFamily.Monospace, fontSize = 12.sp),
                    modifier = Modifier.fillMaxWidth(),
                )

                Button(
                    onClick = {
                        val cleanedUrl = relayUrl.trim()
                        val cleanedSecret = secret.trim()
                        val cleanedPin = tlsPin.trim().lowercase()
                        when {
                            !cleanedUrl.startsWith("wss://") && !cleanedUrl.startsWith("ws://") ->
                                errorText = "Relay URL 必须以 wss:// 或 ws:// 开头"
                            cleanedSecret.isEmpty() ->
                                errorText = "请填写 Secret"
                            cleanedPin.isNotEmpty() && !Regex("^[a-f0-9]{64}$").matches(cleanedPin) ->
                                errorText = "TLS 指纹必须是 64 位十六进制 SHA-256"
                            else -> {
                                errorText = null
                                onConnect(
                                    PairingConfig(
                                        relayUrl = cleanedUrl,
                                        secret = cleanedSecret,
                                        tlsPin = cleanedPin,
                                        preferredHostId = preferredHost.trim(),
                                    )
                                )
                            }
                        }
                    },
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(48.dp),
                ) {
                    Text("保存并连接", fontWeight = FontWeight.SemiBold)
                }

                if (initialConfig.isValid) {
                    TextButton(
                        onClick = onDisconnect,
                        colors = ButtonDefaults.textButtonColors(contentColor = HerdrColors.Red),
                        modifier = Modifier.align(Alignment.End),
                    ) {
                        Text("清除配对并断开")
                    }
                }
            }
        }

        Card(
            colors = CardDefaults.cardColors(containerColor = HerdrColors.Surface),
            shape = RoundedCornerShape(14.dp),
            modifier = Modifier.fillMaxWidth(),
        ) {
            Column(
                modifier = Modifier.padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text(
                            text = "应用更新",
                            color = HerdrColors.TextPrimary,
                            fontSize = 14.5.sp,
                            fontWeight = FontWeight.SemiBold,
                        )
                        val statusSub = when (updateState) {
                            AndroidUpdateState.Idle -> "当前版本 v${BuildConfig.VERSION_NAME}"
                            AndroidUpdateState.Checking -> "正在检查 GitHub 最新版本..."
                            AndroidUpdateState.UpToDate -> "当前已是最新版本 v${BuildConfig.VERSION_NAME}"
                            is AndroidUpdateState.Available -> "发现新版本 v${updateState.info.version}"
                            is AndroidUpdateState.Downloading -> {
                                val pct = updateState.progress?.let { "${(it * 100).toInt()}%" } ?: "..."
                                "正在下载 v${updateState.info.version} ($pct)"
                            }
                            is AndroidUpdateState.Error -> updateState.message
                        }
                        Text(
                            text = statusSub,
                            color = when (updateState) {
                                is AndroidUpdateState.Available -> HerdrColors.Green
                                is AndroidUpdateState.Error -> HerdrColors.Red
                                else -> HerdrColors.TextSecondary
                            },
                            fontSize = 12.sp,
                        )
                    }
                    when (updateState) {
                        is AndroidUpdateState.Available -> {
                            Button(onClick = onInstallUpdate) {
                                Text("一键更新")
                            }
                        }
                        is AndroidUpdateState.Downloading,
                        AndroidUpdateState.Checking,
                        -> {
                            OutlinedButton(onClick = {}, enabled = false) {
                                Text("处理中...")
                            }
                        }
                        else -> {
                            OutlinedButton(onClick = onCheckUpdate) {
                                Text("检查更新")
                            }
                        }
                    }
                }
            }
        }

        Card(
            colors = CardDefaults.cardColors(containerColor = HerdrColors.Surface),
            shape = RoundedCornerShape(14.dp),
            modifier = Modifier.fillMaxWidth(),
        ) {
            Column(
                modifier = Modifier.padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text(
                            text = "远程诊断日志（只读脱敏）",
                            color = HerdrColors.TextPrimary,
                            fontSize = 14.5.sp,
                            fontWeight = FontWeight.SemiBold,
                        )
                        Text(
                            text = if (remoteDiagEnabled) {
                                "允许同房间 Mac 通过 tb-diag 拉取日志 ($diagHostId)"
                            } else {
                                "已关闭远程拉取，仅保留本机日志查看"
                            },
                            color = HerdrColors.TextSecondary,
                            fontSize = 12.sp,
                        )
                    }
                    Switch(
                        checked = remoteDiagEnabled,
                        onCheckedChange = onToggleRemoteDiag,
                    )
                }
                OutlinedButton(
                    onClick = { showDiagDialog = true },
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text("查看 / 复制手机运行日志")
                }
            }
        }

        Spacer(modifier = Modifier.height(16.dp))
    }

    if (showDiagDialog) {
        val logText = remember(showDiagDialog) { AppDiagnostics.formatPlainText(150) }
        AlertDialog(
            onDismissRequest = { showDiagDialog = false },
            containerColor = HerdrColors.Surface,
            title = {
                Text("诊断日志（已脱敏）", color = HerdrColors.TextPrimary, fontSize = 16.sp)
            },
            text = {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(max = 380.dp)
                        .verticalScroll(rememberScrollState()),
                ) {
                    Text(
                        text = logText,
                        color = HerdrColors.TextSecondary,
                        fontFamily = FontFamily.Monospace,
                        fontSize = 10.5.sp,
                        lineHeight = 14.5.sp,
                    )
                }
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                        cm.setPrimaryClip(ClipData.newPlainText("TermBridge Herdr Diagnostics", logText))
                        Toast.makeText(context, "已复制诊断日志", Toast.LENGTH_SHORT).show()
                    },
                ) {
                    Text("复制全部")
                }
            },
            dismissButton = {
                TextButton(onClick = { showDiagDialog = false }) {
                    Text("关闭")
                }
            },
        )
    }
}
