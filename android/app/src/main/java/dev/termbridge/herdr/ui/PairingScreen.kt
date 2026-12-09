package dev.termbridge.herdr.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.widget.Toast
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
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
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.ContentPaste
import androidx.compose.material.icons.filled.QrCodeScanner
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.FilterChip
import androidx.compose.material3.FilterChipDefaults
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
import androidx.compose.runtime.rememberCoroutineScope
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
import dev.termbridge.herdr.network.EndpointResolver
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
fun PairingScreen(
    profiles: List<PairingConfig>,
    activeProfileId: String,
    initialConfig: PairingConfig,
    canNavigateBack: Boolean,
    updateState: AndroidUpdateState,
    remoteDiagEnabled: Boolean,
    phoneUseEnabled: Boolean,
    phoneUseAccessibilityActive: Boolean,
    diagHostId: String,
    onBack: () -> Unit,
    onScanQr: () -> Unit,
    onSelectProfile: (String) -> Unit,
    onAddProfile: () -> Unit,
    onDeleteProfile: (String) -> Unit,
    onImportUri: (PairingConfig) -> Unit,
    onConnect: (PairingConfig) -> Unit,
    onDisconnect: () -> Unit,
    onCheckUpdate: () -> Unit,
    onToggleRemoteDiag: (Boolean) -> Unit,
    onTogglePhoneUse: (Boolean) -> Unit,
    onOpenAccessibilitySettings: () -> Unit,
    onInstallUpdate: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()

    var profileName by remember(initialConfig.id, initialConfig.profileName) { mutableStateOf(initialConfig.profileName) }
    var dynamicMode by remember(initialConfig.id, initialConfig.discoveryUrl) { mutableStateOf(initialConfig.usesDynamicDiscovery) }
    var relayUrl by remember(initialConfig.id, initialConfig.relayUrl) {
        mutableStateOf(initialConfig.relayUrl.ifBlank { if (initialConfig.usesDynamicDiscovery) "wss://{ip}:8001" else "" })
    }
    var discoveryUrl by remember(initialConfig.id, initialConfig.discoveryUrl) { mutableStateOf(initialConfig.discoveryUrl) }
    var discoveryToken by remember(initialConfig.id, initialConfig.discoveryToken) { mutableStateOf(initialConfig.discoveryToken) }
    var secret by remember(initialConfig.id, initialConfig.secret) { mutableStateOf(initialConfig.secret) }
    var tlsPin by remember(initialConfig.id, initialConfig.tlsPin) { mutableStateOf(initialConfig.tlsPin) }
    var preferredHost by remember(initialConfig.id, initialConfig.preferredHostId) { mutableStateOf(initialConfig.preferredHostId) }

    var showSecret by remember { mutableStateOf(false) }
    var showToken by remember { mutableStateOf(false) }
    var showDiagDialog by remember { mutableStateOf(false) }
    var testingDiscovery by remember { mutableStateOf(false) }
    var discoveryTestMsg by remember(initialConfig.id) { mutableStateOf<String?>(null) }
    var discoveryTestOk by remember(initialConfig.id) { mutableStateOf(false) }
    var errorText by remember(initialConfig.id) { mutableStateOf<String?>(null) }

    fun importPairingLink(raw: String) {
        try {
            val parsed = PairingConfig.parsePairingUri(raw)
            errorText = null
            onImportUri(parsed)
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
                    text = "多环境中继严格隔离 · 直连 Mac Herdr 公开 API",
                    color = HerdrColors.TextSecondary,
                    fontSize = 12.5.sp,
                )
            }
        }

        // Profile Switcher Card
        Card(
            colors = CardDefaults.cardColors(containerColor = HerdrColors.Surface),
            shape = RoundedCornerShape(14.dp),
            modifier = Modifier.fillMaxWidth(),
        ) {
            Column(
                modifier = Modifier.padding(14.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        text = "中继环境配置（外网 / 公司内网隔离）",
                        color = HerdrColors.TextPrimary,
                        fontSize = 14.sp,
                        fontWeight = FontWeight.SemiBold,
                        modifier = Modifier.weight(1f),
                    )
                    TextButton(onClick = onAddProfile) {
                        Icon(
                            imageVector = Icons.Default.Add,
                            contentDescription = null,
                            modifier = Modifier.padding(end = 2.dp),
                        )
                        Text("新建", fontSize = 12.5.sp)
                    }
                }
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .horizontalScroll(rememberScrollState()),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    for (profile in profiles) {
                        val selected = profile.id == activeProfileId
                        FilterChip(
                            selected = selected,
                            onClick = { onSelectProfile(profile.id) },
                            label = {
                                Text(
                                    text = if (profile.usesDynamicDiscovery) "${profile.displayProfileName} · 动态" else profile.displayProfileName,
                                    fontSize = 12.5.sp,
                                )
                            },
                            colors = FilterChipDefaults.filterChipColors(
                                selectedContainerColor = HerdrColors.Accent.copy(alpha = 0.2f),
                                selectedLabelColor = HerdrColors.Accent,
                            ),
                        )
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
                Text(
                    text = "快速配对（自动新增/合并配置，不覆盖已有环境）",
                    color = HerdrColors.TextPrimary,
                    fontSize = 14.5.sp,
                    fontWeight = FontWeight.SemiBold,
                )
                Text(
                    text = "在 Mac 版 TermBridge Herdr.app 中点击“复制链接”或“二维码”，支持同时导入固定中继或动态 IP 解析配置。",
                    color = HerdrColors.TextSecondary,
                    fontSize = 12.sp,
                    lineHeight = 17.sp,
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
                    text = "当前配置详情",
                    color = HerdrColors.TextPrimary,
                    fontSize = 15.sp,
                    fontWeight = FontWeight.SemiBold,
                )

                OutlinedTextField(
                    value = profileName,
                    onValueChange = { profileName = it },
                    label = { Text("配置名称（如：个人外网 / 公司内网）") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )

                Row(
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    FilterChip(
                        selected = !dynamicMode,
                        onClick = { dynamicMode = false },
                        label = { Text("固定 Relay 地址") },
                        colors = FilterChipDefaults.filterChipColors(
                            selectedContainerColor = HerdrColors.Accent.copy(alpha = 0.2f),
                            selectedLabelColor = HerdrColors.Accent,
                        ),
                    )
                    FilterChip(
                        selected = dynamicMode,
                        onClick = {
                            dynamicMode = true
                            if (relayUrl.isBlank()) relayUrl = "wss://{ip}:8001"
                        },
                        label = { Text("动态查询 IP") },
                        colors = FilterChipDefaults.filterChipColors(
                            selectedContainerColor = HerdrColors.Accent.copy(alpha = 0.2f),
                            selectedLabelColor = HerdrColors.Accent,
                        ),
                    )
                }

                if (dynamicMode) {
                    OutlinedTextField(
                        value = discoveryUrl,
                        onValueChange = {
                            discoveryUrl = it
                            errorText = null
                            discoveryTestMsg = null
                        },
                        label = { Text("IP 查询接口 URL (HTTP GET)") },
                        placeholder = { Text("https://.../api/v1/resolve/...") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                    OutlinedTextField(
                        value = discoveryToken,
                        onValueChange = {
                            discoveryToken = it
                            errorText = null
                            discoveryTestMsg = null
                        },
                        label = { Text("查询密钥 (Bearer Token，可选)") },
                        singleLine = true,
                        visualTransformation = if (showToken) VisualTransformation.None else PasswordVisualTransformation(),
                        trailingIcon = {
                            TextButton(onClick = { showToken = !showToken }) {
                                Text(if (showToken) "隐藏" else "显示", fontSize = 12.sp)
                            }
                        },
                        modifier = Modifier.fillMaxWidth(),
                    )
                    OutlinedTextField(
                        value = relayUrl,
                        onValueChange = {
                            relayUrl = it
                            errorText = null
                        },
                        label = { Text("Relay 地址模板 (支持 {ip}，如 wss://{ip}:8001)") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )

                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        OutlinedButton(
                            enabled = !testingDiscovery && discoveryUrl.isNotBlank(),
                            onClick = {
                                testingDiscovery = true
                                discoveryTestMsg = null
                                val testCfg = PairingConfig(
                                    id = initialConfig.id,
                                    profileName = profileName.trim().ifBlank { "默认" },
                                    relayUrl = relayUrl.trim().ifBlank { "wss://{ip}:8001" },
                                    discoveryUrl = discoveryUrl.trim(),
                                    discoveryToken = discoveryToken.trim(),
                                    secret = secret.trim(),
                                )
                                scope.launch {
                                    val result = withContext(Dispatchers.IO) {
                                        runCatching { EndpointResolver.resolve(testCfg, forceRefresh = true) }
                                    }
                                    testingDiscovery = false
                                    result.onSuccess { resolved ->
                                        discoveryTestOk = true
                                        discoveryTestMsg = "解析成功 -> $resolved"
                                    }.onFailure { err ->
                                        discoveryTestOk = false
                                        discoveryTestMsg = "解析失败: ${err.message ?: "请求异常"}"
                                    }
                                }
                            },
                        ) {
                            Text(if (testingDiscovery) "正在测试..." else "测试 IP 解析")
                        }
                        if (discoveryTestMsg != null) {
                            Text(
                                text = discoveryTestMsg!!,
                                color = if (discoveryTestOk) HerdrColors.Green else HerdrColors.Red,
                                fontSize = 12.sp,
                                modifier = Modifier.weight(1f),
                            )
                        }
                    }
                } else {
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
                }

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
                        val cleanedUrl = relayUrl.trim().ifBlank { if (dynamicMode) "wss://{ip}:8001" else "" }
                        val cleanedDisc = if (dynamicMode) discoveryUrl.trim() else ""
                        val cleanedToken = if (dynamicMode) discoveryToken.trim() else ""
                        val cleanedSecret = secret.trim()
                        val cleanedPin = tlsPin.trim().lowercase()
                        when {
                            dynamicMode && !cleanedDisc.startsWith("http://") && !cleanedDisc.startsWith("https://") ->
                                errorText = "IP 查询接口 URL 必须以 http:// 或 https:// 开头"
                            !cleanedUrl.startsWith("wss://") && !cleanedUrl.startsWith("ws://") ->
                                errorText = "Relay URL / 模板必须以 wss:// 或 ws:// 开头"
                            cleanedSecret.isEmpty() ->
                                errorText = "请填写 Secret"
                            cleanedPin.isNotEmpty() && !Regex("^[a-f0-9]{64}$").matches(cleanedPin) ->
                                errorText = "TLS 指纹必须是 64 位十六进制 SHA-256"
                            else -> {
                                errorText = null
                                onConnect(
                                    PairingConfig(
                                        id = initialConfig.id,
                                        profileName = profileName.trim().ifBlank { "默认" },
                                        relayUrl = cleanedUrl,
                                        discoveryUrl = cleanedDisc,
                                        discoveryToken = cleanedToken,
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

                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.End,
                ) {
                    if (profiles.size > 1) {
                        TextButton(
                            onClick = { onDeleteProfile(initialConfig.id) },
                            colors = ButtonDefaults.textButtonColors(contentColor = HerdrColors.Red),
                        ) {
                            Text("删除此配置")
                        }
                    } else if (initialConfig.isValid) {
                        TextButton(
                            onClick = onDisconnect,
                            colors = ButtonDefaults.textButtonColors(contentColor = HerdrColors.Red),
                        ) {
                            Text("清除配对并断开")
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
                            text = "远程手机操控（无障碍 AX 树）",
                            color = HerdrColors.TextPrimary,
                            fontSize = 14.5.sp,
                            fontWeight = FontWeight.SemiBold,
                        )
                        val phoneUseStatus = when {
                            !phoneUseEnabled -> "默认关闭 · 开启后同房间 Mac 可通过 tb phone 快速精准操作，无需截屏，支持外网/5G"
                            phoneUseAccessibilityActive -> "已就绪 · 后台加密连接在线 ($diagHostId) · 可在通知栏随时一键停止"
                            else -> "开关已开启，请点下方按钮在系统无障碍中启用「TermBridge 远程操控」"
                        }
                        Text(
                            text = phoneUseStatus,
                            color = when {
                                phoneUseEnabled && phoneUseAccessibilityActive -> HerdrColors.Green
                                phoneUseEnabled -> HerdrColors.Accent
                                else -> HerdrColors.TextSecondary
                            },
                            fontSize = 12.sp,
                            lineHeight = 17.sp,
                        )
                    }
                    Switch(
                        checked = phoneUseEnabled,
                        onCheckedChange = onTogglePhoneUse,
                    )
                }
                OutlinedButton(
                    onClick = onOpenAccessibilitySettings,
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text(
                        if (phoneUseAccessibilityActive) {
                            "无障碍服务已运行（查看系统无障碍设置）"
                        } else {
                            "前往系统无障碍设置（开启 TermBridge 远程操控）"
                        }
                    )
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
                                "允许同房间 Mac 通过 tb diag 拉取日志 ($diagHostId)"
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
