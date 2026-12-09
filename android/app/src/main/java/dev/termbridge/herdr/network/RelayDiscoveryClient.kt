package dev.termbridge.herdr.network

import dev.termbridge.herdr.data.AppDiagnostics
import dev.termbridge.herdr.data.PairingConfig
import dev.termbridge.herdr.protocol.Auth
import dev.termbridge.herdr.protocol.Frame
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString
import java.util.UUID

data class RemoteHost(
    val hostId: String,
    val name: String,
) {
    val isHerdrTunnel: Boolean
        get() = hostId.startsWith("herdr-")

    val isDiagNode: Boolean
        get() = hostId.startsWith("diag-")
}

enum class ConnectionState {
    DISCONNECTED,
    CONNECTING,
    CONNECTED,
    ERROR,
}

data class RelayDiscoveryState(
    val connectionState: ConnectionState = ConnectionState.DISCONNECTED,
    val relayName: String = "",
    val resolvedRelayUrl: String = "",
    val hosts: List<RemoteHost> = emptyList(),
    val error: String? = null,
)

/**
 * Maintains a lightweight discovery WebSocket (hostId="") to the Elixir Relay
 * so the Android app always sees the relay name and online hosts in real time.
 */
class RelayDiscoveryClient(
    private val deviceName: String = "Android Herdr",
) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val _state = MutableStateFlow(RelayDiscoveryState())
    val state: StateFlow<RelayDiscoveryState> = _state.asStateFlow()

    @Volatile private var activeConfig: PairingConfig? = null
    @Volatile private var httpClient: OkHttpClient? = null
    @Volatile private var webSocket: WebSocket? = null
    @Volatile private var generation: Long = 0
    @Volatile private var hasEverConnected: Boolean = false
    private var reconnectJob: Job? = null
    private val instanceId: String = UUID.randomUUID().toString()

    fun connect(config: PairingConfig) {
        if (!config.isValid) {
            disconnect()
            return
        }
        val gen = ++generation
        activeConfig = config
        hasEverConnected = false
        reconnectJob?.cancel()
        closeSocket()
        EndpointResolver.invalidate(config.id)
        val desc = if (config.usesDynamicDiscovery) "${config.displayProfileName} (dynamic)" else config.relayUrl
        AppDiagnostics.info("DISCOVERY", "connecting to $desc")
        _state.update {
            it.copy(
                connectionState = ConnectionState.CONNECTING,
                relayName = "",
                resolvedRelayUrl = "",
                hosts = emptyList(),
                error = null,
            )
        }
        openSocket(config, gen, attempt = 0)
    }

    /**
     * Immediately drops any backoff wait and re-establishes the discovery socket
     * if disconnected/reconnecting (or force-probes on network handoff).
     */
    fun reconnectNowIfNeeded(reason: String, force: Boolean = false) {
        val cfg = activeConfig ?: return
        if (!cfg.isValid) return
        val currentState = _state.value.connectionState
        if (!force && currentState == ConnectionState.CONNECTED && webSocket != null) return
        AppDiagnostics.info("DISCOVERY", "immediate reconnect ($reason, prev=$currentState, force=$force)")
        if (force) {
            EndpointResolver.invalidate(cfg.id)
        }
        val gen = ++generation
        hasEverConnected = false
        reconnectJob?.cancel()
        closeSocket()
        _state.update {
            it.copy(connectionState = ConnectionState.CONNECTING, error = null)
        }
        openSocket(cfg, gen, attempt = 0)
    }

    fun disconnect() {
        generation++
        activeConfig = null
        reconnectJob?.cancel()
        closeSocket()
        _state.value = RelayDiscoveryState(connectionState = ConnectionState.DISCONNECTED)
    }

    fun close() {
        disconnect()
        scope.cancel()
    }

    private fun closeSocket() {
        webSocket?.close(1000, "client disconnect")
        webSocket = null
        httpClient?.dispatcher?.executorService?.shutdown()
        httpClient = null
    }

    private fun openSocket(config: PairingConfig, gen: Long, attempt: Int) {
        scope.launch {
            if (gen != generation) return@launch
            val resolvedUrl = try {
                EndpointResolver.resolve(config, forceRefresh = attempt > 0)
            } catch (e: Exception) {
                if (gen != generation) return@launch
                val msg = e.message ?: "动态地址解析失败"
                handleDisconnect(config, gen, attempt, -1, msg)
                return@launch
            }
            if (gen != generation) return@launch
            _state.update { it.copy(resolvedRelayUrl = resolvedUrl) }

            val client = try {
                TlsPinning.buildClient(resolvedUrl, config.tlsPin)
            } catch (e: Exception) {
                _state.update {
                    it.copy(connectionState = ConnectionState.ERROR, error = e.message ?: "TLS 配置错误")
                }
                return@launch
            }
            if (gen != generation) {
                client.dispatcher.executorService.shutdown()
                return@launch
            }
            httpClient = client

            val reqBuilder = Request.Builder().url(resolvedUrl.trim())
            if (Auth.isRoomPath(resolvedUrl)) {
                reqBuilder.header(Auth.ROOM_KEY_HEADER, config.secret.trim())
            }

            val listener = object : WebSocketListener() {
                override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                    if (gen != generation) return
                    handleFrame(webSocket, config, bytes.toByteArray())
                }

                override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                    webSocket.close(code, reason)
                }

                override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                    if (gen != generation) return
                    handleDisconnect(config, gen, attempt, code, reason)
                }

                override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                    if (gen != generation) return
                    val detail = response?.let { "HTTP ${it.code}: ${t.message}" } ?: (t.message ?: "连接失败")
                    handleDisconnect(config, gen, attempt, -1, detail)
                }
            }

            webSocket = client.newWebSocket(reqBuilder.build(), listener)
        }
    }

    private fun handleFrame(ws: WebSocket, config: PairingConfig, bytes: ByteArray) {
        val decoded = runCatching { Frame.decode(bytes) }.getOrNull() ?: return
        if (decoded !is Frame.Decoded.Control) return
        val msg = decoded.message
        when (msg["t"] as? String) {
            "auth_challenge" -> {
                val nonce = msg["nonce"] as? String ?: ""
                val required = msg["required"] as? Boolean ?: true
                if (required && nonce.isNotEmpty()) {
                    val mac = Auth.hmacSha256Hex(config.secret.trim(), nonce)
                    sendControl(ws, mapOf("t" to "auth_response", "mac" to mac))
                }
                sendControl(
                    ws,
                    mapOf(
                        "t" to "hello",
                        "role" to "client",
                        "hostId" to "",
                        "name" to deviceName,
                        "wantsHosts" to true,
                        "wantsTopology" to true,
                        "clientInstanceId" to instanceId,
                    ),
                )
            }

            "host_list_result" -> {
                val rawHosts = msg["hosts"] as? List<*> ?: emptyList<Any?>()
                val parsed = rawHosts.mapNotNull { item ->
                    val map = item as? Map<*, *> ?: return@mapNotNull null
                    val id = map["hostId"] as? String ?: return@mapNotNull null
                    val name = (map["name"] as? String)?.takeIf { it.isNotBlank() } ?: id
                    RemoteHost(hostId = id, name = name)
                }.filterNot { it.isDiagNode }.sortedWith(
                    compareByDescending<RemoteHost> { it.isHerdrTunnel }
                        .thenBy { it.name.lowercase() }
                )
                if (!hasEverConnected) {
                    hasEverConnected = true
                    AppDiagnostics.info("DISCOVERY", "connected; ${parsed.size} host(s) online")
                }
                _state.update {
                    it.copy(
                        connectionState = ConnectionState.CONNECTED,
                        hosts = parsed,
                        error = null,
                    )
                }
            }

            "relay_topology" -> {
                val nodes = msg["nodes"] as? List<*> ?: return
                val relayNode = nodes.firstOrNull { item ->
                    (item as? Map<*, *>)?.get("role") == "relay"
                } as? Map<*, *>
                val relayName = relayNode?.get("name") as? String ?: return
                if (relayName.isNotBlank()) {
                    _state.update { it.copy(relayName = relayName) }
                }
            }

            "error" -> {
                val reason = msg["message"] as? String ?: msg["code"] as? String ?: "Relay 错误"
                _state.update { it.copy(error = reason) }
            }
        }
    }

    private fun handleDisconnect(
        config: PairingConfig,
        gen: Long,
        attempt: Int,
        code: Int,
        reason: String,
    ) {
        val nextAttempt = if (hasEverConnected) 0 else attempt + 1
        hasEverConnected = false
        EndpointResolver.invalidate(config.id)
        AppDiagnostics.warn("DISCOVERY", "disconnected code=$code reason=$reason nextAttempt=$nextAttempt")
        if (code == 4007) {
            _state.update {
                it.copy(connectionState = ConnectionState.DISCONNECTED, error = "连接已被新实例接管")
            }
            return
        }
        val fatalReject = code == 4001 || code == 4002 || code == 4003
        _state.update {
            it.copy(
                connectionState = if (fatalReject) ConnectionState.ERROR else ConnectionState.CONNECTING,
                error = when {
                    code == 4001 || code == 4003 -> "认证失败（密钥错误）"
                    code == 4002 -> "握手被拒绝: $reason"
                    reason.isNotBlank() -> reason
                    else -> "连接断开，正在重连..."
                },
            )
        }
        if (fatalReject) return

        reconnectJob?.cancel()
        reconnectJob = scope.launch {
            val backoffMs = minOf(8_000L, 1_000L * (nextAttempt + 1))
            delay(backoffMs)
            if (gen == generation && activeConfig == config) {
                closeSocket()
                openSocket(config, gen, nextAttempt)
            }
        }
    }

    private fun sendControl(ws: WebSocket, payload: Map<String, Any?>) {
        ws.send(Frame.encodeControl(payload).toByteString())
    }

    companion object {
        /**
         * One-shot host list query for background previewing of another environment
         * without disturbing the active profile's live discovery socket.
         */
        suspend fun fetchHostsOnce(
            config: PairingConfig,
            timeoutMs: Long = 5_000L,
        ): List<RemoteHost> {
            if (!config.isValid) return emptyList()
            val resolvedUrl = EndpointResolver.resolve(config, forceRefresh = false)
            val client = TlsPinning.buildClient(resolvedUrl, config.tlsPin)
            val deferred = CompletableDeferred<List<RemoteHost>>()
            val instanceId = UUID.randomUUID().toString()
            var wsRef: WebSocket? = null
            try {
                val reqBuilder = Request.Builder().url(resolvedUrl.trim())
                if (Auth.isRoomPath(resolvedUrl)) {
                    reqBuilder.header(Auth.ROOM_KEY_HEADER, config.secret.trim())
                }
                val listener = object : WebSocketListener() {
                    override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                        val decoded = runCatching { Frame.decode(bytes.toByteArray()) }.getOrNull()
                        if (decoded !is Frame.Decoded.Control) return
                        val msg = decoded.message
                        when (msg["t"] as? String) {
                            "auth_challenge" -> {
                                val nonce = msg["nonce"] as? String ?: ""
                                val required = msg["required"] as? Boolean ?: true
                                if (required && nonce.isNotEmpty()) {
                                    val mac = Auth.hmacSha256Hex(config.secret.trim(), nonce)
                                    webSocket.send(
                                        Frame.encodeControl(mapOf("t" to "auth_response", "mac" to mac)).toByteString()
                                    )
                                }
                                webSocket.send(
                                    Frame.encodeControl(
                                        mapOf(
                                            "t" to "hello",
                                            "role" to "client",
                                            "hostId" to "",
                                            "name" to "Android QuickSwitch",
                                            "wantsHosts" to true,
                                            "wantsTopology" to false,
                                            "clientInstanceId" to instanceId,
                                        )
                                    ).toByteString()
                                )
                            }

                            "host_list_result" -> {
                                val rawHosts = msg["hosts"] as? List<*> ?: emptyList<Any?>()
                                val parsed = rawHosts.mapNotNull { item ->
                                    val map = item as? Map<*, *> ?: return@mapNotNull null
                                    val id = map["hostId"] as? String ?: return@mapNotNull null
                                    val name = (map["name"] as? String)?.takeIf { it.isNotBlank() } ?: id
                                    RemoteHost(hostId = id, name = name)
                                }.filter { it.isHerdrTunnel }.sortedBy { it.name.lowercase() }
                                deferred.complete(parsed)
                            }

                            "error" -> {
                                if (!deferred.isCompleted) deferred.complete(emptyList())
                            }
                        }
                    }

                    override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                        if (!deferred.isCompleted) deferred.complete(emptyList())
                    }

                    override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                        if (!deferred.isCompleted) deferred.complete(emptyList())
                    }
                }
                wsRef = client.newWebSocket(reqBuilder.build(), listener)
                return withTimeoutOrNull(timeoutMs) { deferred.await() } ?: emptyList()
            } finally {
                wsRef?.close(1000, "preview done")
                client.dispatcher.executorService.shutdown()
            }
        }
    }
}
