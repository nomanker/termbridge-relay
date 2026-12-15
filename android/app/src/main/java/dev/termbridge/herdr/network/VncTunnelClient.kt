package dev.termbridge.herdr.network

import dev.termbridge.herdr.data.AppDiagnostics
import dev.termbridge.herdr.data.PairingConfig
import dev.termbridge.herdr.protocol.Auth
import dev.termbridge.herdr.protocol.Frame
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Dedicated full-duplex binary WebSocket tunnel for `"vnc"` streams
 * (Host loopback 127.0.0.1:5900 <-> Android embedded noVNC).
 *
 * Closing this client tears down only the VNC connection and never impacts
 * the main Herdr terminal/chat RPC tunnel.
 */
class VncTunnelClient(
    private val config: PairingConfig,
    private val hostId: String,
    private val onOpen: () -> Unit,
    private val onData: (ByteArray) -> Unit,
    private val onError: (String) -> Unit,
    private val onClose: (String) -> Unit,
    private val target: String = "vnc",
) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val clientInstanceId = UUID.randomUUID().toString()
    private val closed = AtomicBoolean(false)
    private val streamOpened = AtomicBoolean(false)

    @Volatile private var httpClient: OkHttpClient? = null
    @Volatile private var webSocket: WebSocket? = null

    private val streamId: Int = 1

    fun start() {
        scope.launch {
            val resolvedUrl = try {
                EndpointResolver.resolve(config)
            } catch (e: Exception) {
                emitError(e.message ?: "无法解析中继地址")
                return@launch
            }
            if (closed.get()) return@launch

            val client = try {
                TlsPinning.buildClient(resolvedUrl, config.tlsPin, pingIntervalSeconds = 25L)
            } catch (e: Exception) {
                emitError(e.message ?: "TLS 配置错误")
                return@launch
            }
            httpClient = client

            val reqBuilder = Request.Builder().url(resolvedUrl)
            if (Auth.isRoomPath(resolvedUrl)) {
                reqBuilder.header("X-Termbridge-Room-Key", config.secret.trim())
            }

            AppDiagnostics.info("VNC", "connecting host=$hostId")
            webSocket = client.newWebSocket(reqBuilder.build(), object : WebSocketListener() {
                override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                    if (closed.get()) return
                    val frame = runCatching { Frame.decode(bytes.toByteArray()) }.getOrNull() ?: return
                    when (frame) {
                        is Frame.Decoded.Control -> handleControl(webSocket, frame.message)
                        is Frame.Decoded.StreamOpenOk -> {
                            if (frame.streamId == streamId && streamOpened.compareAndSet(false, true)) {
                                AppDiagnostics.info("VNC", "stream open ok host=$hostId")
                                onOpen()
                            }
                        }
                        is Frame.Decoded.StreamData -> {
                            if (frame.streamId == streamId) {
                                onData(frame.data)
                            }
                        }
                        is Frame.Decoded.StreamError -> {
                            if (frame.streamId == streamId) {
                                AppDiagnostics.warn("VNC", "stream error: ${frame.reason}")
                                emitError(frame.reason)
                                closeInternal(notify = false)
                            }
                        }
                        is Frame.Decoded.StreamHalfClose -> {
                            if (frame.streamId == streamId) {
                                emitClose("远端屏幕共享已关闭连接")
                                closeInternal(notify = false)
                            }
                        }
                        is Frame.Decoded.StreamClose -> {
                            if (frame.streamId == streamId) {
                                emitClose("远端屏幕共享已关闭连接")
                                closeInternal(notify = false)
                            }
                        }
                        else -> Unit
                    }
                }

                override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                    webSocket.close(code, reason)
                }

                override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                    emitClose(reason.ifBlank { "隧道已关闭 ($code)" })
                    closeInternal(notify = false)
                }

                override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                    EndpointResolver.invalidate(config.id)
                    AppDiagnostics.error("VNC", "failure host=$hostId (${t.message})")
                    emitError(t.message ?: "远程桌面隧道连接失败")
                    closeInternal(notify = false)
                }
            })
        }
    }

    fun send(bytes: ByteArray) {
        if (closed.get() || !streamOpened.get() || bytes.isEmpty()) return
        val ws = webSocket ?: return
        // Chunk large writes at 64 KiB to stay well within Relay frame quotas
        var offset = 0
        val chunkSize = 64 * 1024
        while (offset < bytes.size) {
            val end = minOf(bytes.size, offset + chunkSize)
            val slice = if (offset == 0 && end == bytes.size) bytes else bytes.copyOfRange(offset, end)
            ws.send(Frame.encodeStreamData(streamId, slice).toByteString())
            offset = end
        }
    }

    fun close() {
        closeInternal(notify = false)
    }

    private fun handleControl(ws: WebSocket, msg: Map<String, Any?>) {
        when (msg["t"] as? String) {
            "auth_challenge" -> {
                val nonce = msg["nonce"] as? String ?: ""
                val required = msg["required"] as? Boolean ?: true
                if (required && nonce.isNotEmpty()) {
                    val mac = Auth.hmacSha256Hex(config.secret.trim(), nonce)
                    ws.send(Frame.encodeControl(mapOf("t" to "auth_response", "mac" to mac)).toByteString())
                }
                val hello = mapOf(
                    "t" to "hello",
                    "role" to "client",
                    "hostId" to hostId,
                    "name" to "Android Desktop",
                    "wantsHosts" to true,
                    "wantsTopology" to false,
                    "clientInstanceId" to clientInstanceId,
                )
                ws.send(Frame.encodeControl(hello).toByteString())
            }

            "host_list_result" -> {
                if (!streamOpened.get()) {
                    ws.send(Frame.encodeStreamOpen(streamId, target).toByteString())
                }
            }

            "error" -> {
                val detail = (msg["message"] as? String) ?: (msg["code"] as? String) ?: "Relay 错误"
                emitError(detail)
                closeInternal(notify = false)
            }
        }
    }

    private fun emitError(msg: String) {
        if (!closed.get()) {
            onError(msg)
        }
    }

    private fun emitClose(reason: String) {
        if (!closed.get()) {
            onClose(reason)
        }
    }

    private fun closeInternal(notify: Boolean) {
        if (!closed.compareAndSet(false, true)) return
        val ws = webSocket
        webSocket = null
        if (ws != null) {
            runCatching { ws.send(Frame.encodeStreamClose(streamId).toByteString()) }
            runCatching { ws.close(1000, "bye") }
        }
        httpClient?.dispatcher?.executorService?.shutdown()
        httpClient?.connectionPool?.evictAll()
        httpClient = null
        scope.cancel()
        if (notify) {
            onClose("已断开")
        }
    }
}
