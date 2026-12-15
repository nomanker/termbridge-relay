package dev.termbridge.herdr.browser

import dev.termbridge.herdr.data.PairingConfig
import dev.termbridge.herdr.network.EndpointResolver
import dev.termbridge.herdr.network.TlsPinning
import dev.termbridge.herdr.protocol.Auth
import dev.termbridge.herdr.protocol.Frame
import kotlinx.coroutines.*
import okhttp3.*
import okio.ByteString
import okio.ByteString.Companion.toByteString
import java.io.Closeable
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean

interface DevStream : Closeable {
    fun start()
    fun send(bytes: ByteArray): Boolean
    fun halfClose()
}

interface DevStreamListener {
    fun opened()
    fun data(bytes: ByteArray)
    fun eof()
    fun failed(reason: String)
}

/** One authenticated relay stream per browser TCP connection, bounded by LocalDevProxy. */
class DevTunnelClient(
    private val config: PairingConfig,
    private val hostId: String,
    private val target: String,
    private val listener: DevStreamListener,
) : DevStream {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val closed = AtomicBoolean(false)
    private val requested = AtomicBoolean(false)
    private val opened = AtomicBoolean(false)
    private val instanceId = UUID.randomUUID().toString()
    @Volatile private var client: OkHttpClient? = null
    @Volatile private var socket: WebSocket? = null

    override fun start() {
        scope.launch {
            try {
                val url = EndpointResolver.resolve(config)
                val http = TlsPinning.buildClient(url, config.tlsPin, pingIntervalSeconds = 25L)
                synchronized(this@DevTunnelClient) {
                    if (closed.get()) {
                        http.dispatcher.executorService.shutdown()
                        http.connectionPool.evictAll()
                        return@launch
                    }
                    client = http
                    val request = Request.Builder().url(url)
                    if (Auth.isRoomPath(url)) request.header("X-Termbridge-Room-Key", config.secret.trim())
                    socket = http.newWebSocket(request.build(), object : WebSocketListener() {
                        override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                            if (closed.get()) return
                            try {
                                when (val frame = Frame.decode(bytes.toByteArray())) {
                                    is Frame.Decoded.Control -> control(webSocket, frame.message)
                                    is Frame.Decoded.StreamOpenOk -> if (frame.streamId == 1 && opened.compareAndSet(false, true)) listener.opened()
                                    is Frame.Decoded.StreamData -> if (frame.streamId == 1) listener.data(frame.data)
                                    is Frame.Decoded.StreamHalfClose -> if (frame.streamId == 1) listener.eof()
                                    is Frame.Decoded.StreamClose -> if (frame.streamId == 1) fail("开发服务连接已关闭")
                                    is Frame.Decoded.StreamError -> if (frame.streamId == 1) fail(frame.reason)
                                    else -> Unit
                                }
                            } catch (e: Exception) {
                                fail(e.message ?: "开发预览连接失败")
                            }
                        }
                        override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                            webSocket.close(code, reason)
                            fail(reason.ifEmpty { "中转连接已关闭" })
                        }
                        override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                            EndpointResolver.invalidate(config.id)
                            fail(t.message ?: "中转连接失败")
                        }
                    })
                }
            } catch (e: Exception) {
                if (e !is CancellationException) fail(e.message ?: "开发预览连接失败")
            }
        }
    }

    private fun control(ws: WebSocket, msg: Map<String, Any?>) {
        when (msg["t"]) {
            "auth_challenge" -> {
                val nonce = msg["nonce"] as? String ?: ""
                if (msg["required"] != false && nonce.isNotEmpty()) {
                    ws.send(Frame.encodeControl(mapOf("t" to "auth_response", "mac" to Auth.hmacSha256Hex(config.secret.trim(), nonce))).toByteString())
                }
                ws.send(Frame.encodeControl(mapOf(
                    "t" to "hello", "role" to "client", "hostId" to hostId,
                    "name" to "Android Dev Preview", "wantsHosts" to true,
                    "wantsTopology" to false, "clientInstanceId" to instanceId,
                )).toByteString())
            }
            "host_list_result" -> if (requested.compareAndSet(false, true)) {
                ws.send(Frame.encodeStreamOpen(1, target).toByteString())
            }
            "error" -> fail(msg["message"] as? String ?: msg["code"] as? String ?: "中转连接失败")
        }
    }

    override fun send(bytes: ByteArray): Boolean {
        val ws = socket ?: return false
        // Keep a slow relay from accumulating an unbounded upload queue.
        while (!closed.get() && ws.queueSize() > 1024 * 1024) Thread.sleep(10)
        return !closed.get() && opened.get() && ws.send(Frame.encodeStreamData(1, bytes).toByteString())
    }

    override fun halfClose() {
        if (!closed.get()) socket?.send(Frame.encodeStreamHalfClose(1).toByteString())
    }

    private fun fail(reason: String) {
        if (!closed.get()) {
            listener.failed(reason)
            close()
        }
    }

    @Synchronized override fun close() {
        if (!closed.compareAndSet(false, true)) return
        socket?.let {
            it.send(Frame.encodeStreamClose(1).toByteString())
            it.close(1000, "preview closed")
        }
        socket = null
        client?.dispatcher?.executorService?.shutdown()
        client?.connectionPool?.evictAll()
        client = null
        scope.cancel()
    }
}
