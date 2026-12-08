package dev.termbridge.herdr.network

import android.os.Build
import dev.termbridge.herdr.data.AppDiagnostics
import dev.termbridge.herdr.data.PairingConfig
import dev.termbridge.herdr.protocol.Auth
import dev.termbridge.herdr.protocol.Frame
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString
import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.charset.StandardCharsets
import java.util.UUID

/**
 * Opt-in, read-only reverse diagnostic host registered on the same Relay room
 * under `hostId = "diag-android-<device>"`.
 *
 * Whitelisted capability ONLY: `stream_open("diag")` returns sanitized App
 * status + ring-buffer logs ([AppDiagnostics]). Never exposes shell, ADB,
 * secrets, or other apps' data.
 */
class PhoneDiagHostClient {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val hostInstanceId: String = UUID.randomUUID().toString()
    val hostId: String = buildStableHostId()
    val hostName: String = "${Build.MODEL} (诊断)"

    @Volatile private var activeConfig: PairingConfig? = null
    @Volatile private var enabled: Boolean = false
    @Volatile private var httpClient: OkHttpClient? = null
    @Volatile private var webSocket: WebSocket? = null
    @Volatile private var generation: Long = 0
    @Volatile private var connected: Boolean = false
    private var reconnectJob: Job? = null

    fun configure(config: PairingConfig, enabled: Boolean) {
        this.enabled = enabled
        if (!enabled || !config.isValid) {
            stop()
            return
        }
        val gen = ++generation
        activeConfig = config
        reconnectJob?.cancel()
        closeSocket()
        openSocket(config, gen, attempt = 0)
    }

    fun ensureConnectedNow() {
        val cfg = activeConfig ?: return
        if (!enabled || !cfg.isValid) return
        if (connected && webSocket != null) return
        val gen = ++generation
        reconnectJob?.cancel()
        closeSocket()
        openSocket(cfg, gen, attempt = 0)
    }

    fun stop() {
        generation++
        activeConfig = null
        connected = false
        reconnectJob?.cancel()
        closeSocket()
    }

    fun close() {
        stop()
        scope.cancel()
    }

    private fun closeSocket() {
        webSocket?.close(1000, "diag stop")
        webSocket = null
        httpClient?.dispatcher?.executorService?.shutdown()
        httpClient = null
    }

    private fun openSocket(config: PairingConfig, gen: Long, attempt: Int) {
        scope.launch {
            if (gen != generation || !enabled) return@launch
            val resolvedUrl = runCatching { EndpointResolver.resolve(config, forceRefresh = attempt > 0) }
                .getOrNull()
            if (resolvedUrl == null) {
                if (gen == generation && enabled) {
                    scheduleReconnect(config, gen, attempt, -1)
                }
                return@launch
            }
            if (gen != generation || !enabled) return@launch
            val client = runCatching { TlsPinning.buildClient(resolvedUrl, config.tlsPin) }
                .getOrNull() ?: return@launch
            if (gen != generation || !enabled) {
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
                    connected = false
                    scheduleReconnect(config, gen, attempt, code)
                }

                override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                    if (gen != generation) return
                    connected = false
                    scheduleReconnect(config, gen, attempt, -1)
                }
            }

            webSocket = client.newWebSocket(reqBuilder.build(), listener)
        }
    }

    private fun handleFrame(ws: WebSocket, config: PairingConfig, bytes: ByteArray) {
        // Before host_register_ok, Relay sends bare control frames (auth_challenge).
        // After registration, Relay sends 4-byte big-endian clientId envelopes: <<clientId::32, frame>>.
        if (!connected) {
            val bare = runCatching { Frame.decode(bytes) }.getOrNull()
            if (bare is Frame.Decoded.Control) {
                when (bare.message["t"] as? String) {
                    "auth_challenge" -> {
                        val nonce = bare.message["nonce"] as? String ?: ""
                        val required = bare.message["required"] as? Boolean ?: true
                        if (required && nonce.isNotEmpty()) {
                            val mac = Auth.hmacSha256Hex(config.secret.trim(), nonce)
                            ws.send(Frame.encodeControl(mapOf("t" to "auth_response", "mac" to mac)).toByteString())
                        }
                        ws.send(
                            Frame.encodeControl(
                                mapOf(
                                    "t" to "hello",
                                    "role" to "host",
                                    "hostId" to hostId,
                                    "name" to hostName,
                                    "hostInstanceId" to hostInstanceId,
                                    "replaceExisting" to true,
                                )
                            ).toByteString()
                        )
                        return
                    }
                }
            }
        }

        // Decode 4-byte envelope <<clientId::32, innerFrame>>
        if (bytes.size < 5) return
        val clientId = ByteBuffer.wrap(bytes, 0, 4).order(ByteOrder.BIG_ENDIAN).int
        val inner = bytes.copyOfRange(4, bytes.size)
        val decoded = runCatching { Frame.decode(inner) }.getOrNull() ?: return

        if (clientId == 0 && decoded is Frame.Decoded.Control) {
            if (decoded.message["t"] == "host_register_ok") {
                connected = true
                AppDiagnostics.info("DIAG", "reverse diag host online as $hostId")
            }
            return
        }

        when (decoded) {
            is Frame.Decoded.StreamOpen -> {
                if (decoded.target == "diag") {
                    sendEnvelope(ws, clientId, Frame.encodeStreamOpenOk(decoded.streamId))
                    val payload = (AppDiagnostics.buildSnapshotJson(limit = 250).toString() + "\n")
                        .toByteArray(StandardCharsets.UTF_8)
                    val chunkSize = 32 * 1024
                    var offset = 0
                    while (offset < payload.size) {
                        val end = minOf(payload.size, offset + chunkSize)
                        sendEnvelope(ws, clientId, Frame.encodeStreamData(decoded.streamId, payload.copyOfRange(offset, end)))
                        offset = end
                    }
                    sendEnvelope(ws, clientId, Frame.encodeStreamHalfClose(decoded.streamId))
                    sendEnvelope(ws, clientId, Frame.encodeStreamClose(decoded.streamId))
                } else {
                    sendEnvelope(ws, clientId, Frame.encodeStreamError(decoded.streamId, "only read-only diag stream is allowed"))
                }
            }

            is Frame.Decoded.Control -> {
                if (decoded.message["t"] == "session_list") {
                    val reply = Frame.encodeControl(mapOf("t" to "session_list_result", "sessions" to emptyList<Any>()))
                    sendEnvelope(ws, clientId, reply)
                }
            }

            else -> Unit
        }
    }

    private fun sendEnvelope(ws: WebSocket, clientId: Int, innerFrame: ByteArray) {
        val out = ByteBuffer.allocate(4 + innerFrame.size)
            .order(ByteOrder.BIG_ENDIAN)
            .putInt(clientId)
            .put(innerFrame)
            .array()
        ws.send(out.toByteString())
    }

    private fun scheduleReconnect(config: PairingConfig, gen: Long, attempt: Int, code: Int) {
        if (code == 4001 || code == 4002 || code == 4003 || code == 4007) return
        reconnectJob?.cancel()
        reconnectJob = scope.launch {
            val backoff = minOf(15_000L, 2_000L * (attempt + 1))
            delay(backoff)
            if (gen == generation && enabled && activeConfig == config) {
                closeSocket()
                openSocket(config, gen, attempt + 1)
            }
        }
    }

    private fun buildStableHostId(): String {
        val cleanModel = Build.MODEL.lowercase()
            .replace(Regex("[^a-z0-9]+"), "-")
            .trim('-')
            .take(24)
            .ifBlank { "phone" }
        return "diag-android-$cleanModel"
    }
}
