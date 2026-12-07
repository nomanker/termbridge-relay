package dev.termbridge.herdr.network

import dev.termbridge.herdr.data.PairingConfig
import dev.termbridge.herdr.protocol.Auth
import dev.termbridge.herdr.protocol.Frame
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
    private var reconnectJob: Job? = null
    private val instanceId: String = "android-mon-${UUID.randomUUID().toString().take(8)}"

    fun connect(config: PairingConfig) {
        if (!config.isValid) {
            disconnect()
            return
        }
        val gen = ++generation
        activeConfig = config
        reconnectJob?.cancel()
        closeSocket()
        _state.update {
            it.copy(
                connectionState = ConnectionState.CONNECTING,
                error = null,
            )
        }
        openSocket(config, gen, attempt = 0)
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
        if (gen != generation) return
        val client = try {
            TlsPinning.buildClient(config.relayUrl, config.tlsPin)
        } catch (e: Exception) {
            _state.update {
                it.copy(connectionState = ConnectionState.ERROR, error = e.message ?: "TLS 配置错误")
            }
            return
        }
        httpClient = client

        val reqBuilder = Request.Builder().url(config.relayUrl.trim())
        if (Auth.isRoomPath(config.relayUrl)) {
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
                _state.update {
                    it.copy(connectionState = ConnectionState.CONNECTED, error = null)
                }
            }

            "host_list_result" -> {
                val rawHosts = msg["hosts"] as? List<*> ?: emptyList<Any?>()
                val parsed = rawHosts.mapNotNull { item ->
                    val map = item as? Map<*, *> ?: return@mapNotNull null
                    val id = map["hostId"] as? String ?: return@mapNotNull null
                    val name = (map["name"] as? String)?.takeIf { it.isNotBlank() } ?: id
                    RemoteHost(hostId = id, name = name)
                }.sortedWith(
                    compareByDescending<RemoteHost> { it.isHerdrTunnel }
                        .thenBy { it.name.lowercase() }
                )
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
        if (code == 4007) {
            _state.update {
                it.copy(connectionState = ConnectionState.DISCONNECTED, error = "连接已被新实例接管")
            }
            return
        }
        val authRejected = code == 4001 || code == 4003
        _state.update {
            it.copy(
                connectionState = if (authRejected) ConnectionState.ERROR else ConnectionState.CONNECTING,
                error = when {
                    authRejected -> "认证失败（密钥错误）"
                    reason.isNotBlank() -> reason
                    else -> "连接断开，正在重连..."
                },
            )
        }
        if (authRejected) return

        reconnectJob?.cancel()
        reconnectJob = scope.launch {
            val backoffMs = minOf(10_000L, 1_500L * (attempt + 1))
            delay(backoffMs)
            if (gen == generation && activeConfig == config) {
                closeSocket()
                openSocket(config, gen, attempt + 1)
            }
        }
    }

    private fun sendControl(ws: WebSocket, payload: Map<String, Any?>) {
        ws.send(Frame.encodeControl(payload).toByteString())
    }
}
