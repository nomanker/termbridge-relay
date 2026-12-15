package dev.termbridge.herdr.network

import dev.termbridge.herdr.data.AppDiagnostics
import dev.termbridge.herdr.data.PairingConfig
import dev.termbridge.herdr.protocol.Auth
import dev.termbridge.herdr.protocol.Frame
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.nio.charset.StandardCharsets
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger
import java.util.zip.GZIPInputStream

data class DownloadedFileMeta(
    val name: String,
    val size: Long,
    val mime: String,
)

data class SmartRpcResponse(
    val notModified: Boolean,
    val etag: String?,
    val body: String?,
)

/**
 * Maintains a WebSocket connection bound to a specific Herdr host (`hostId`)
 * and multiplexes NDJSON RPC calls over TermBridge binary stream frames
 * targeting `"herdr"` -> remote Mac `herdr.sock`.
 */
class HerdrTunnelClient(
    private val config: PairingConfig,
    val hostId: String,
    private val deviceName: String = "Android Herdr",
    private val enablePing: Boolean = true,
) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    @Volatile private var httpClient: OkHttpClient? = null
    private val instanceId: String = UUID.randomUUID().toString()
    private val nextStreamId = AtomicInteger(1)
    private val pendingStreams = ConcurrentHashMap<Int, PendingRpcStream>()
    private val pendingSmartStreams = ConcurrentHashMap<Int, PendingSmartStream>()
    private val pendingDownloads = ConcurrentHashMap<Int, PendingDownloadStream>()

    @Volatile private var webSocket: WebSocket? = null
    @Volatile private var closed = false
    @Volatile private var smartRpcSupported = true
    private val readyDeferred = CompletableDeferred<Unit>()

    private class PendingRpcStream(
        val openDeferred: CompletableDeferred<Unit> = CompletableDeferred(),
        val responseDeferred: CompletableDeferred<String> = CompletableDeferred(),
        val buffer: ByteArrayOutputStream = ByteArrayOutputStream(),
    )

    private class PendingSmartStream(
        val openDeferred: CompletableDeferred<Unit> = CompletableDeferred(),
        val rawDeferred: CompletableDeferred<ByteArray> = CompletableDeferred(),
        val buffer: ByteArrayOutputStream = ByteArrayOutputStream(),
    )

    private class PendingDownloadStream(
        val destFile: File,
        val onProgress: (Long, Long) -> Unit,
        val openDeferred: CompletableDeferred<Unit> = CompletableDeferred(),
        val doneDeferred: CompletableDeferred<DownloadedFileMeta> = CompletableDeferred(),
    ) {
        val lock = Any()
        var headerParsed = false
        val headerBuf = ByteArrayOutputStream()
        var meta: DownloadedFileMeta? = null
        var output: FileOutputStream? = null
        var receivedBytes: Long = 0L

        fun appendChunk(data: ByteArray) {
            synchronized(lock) {
                if (doneDeferred.isCompleted) return
                if (!headerParsed) {
                    var newlineAt = -1
                    for (i in data.indices) {
                        if (data[i] == '\n'.code.toByte()) {
                            newlineAt = i
                            break
                        }
                    }
                    if (newlineAt < 0) {
                        headerBuf.write(data)
                        return
                    }
                    headerBuf.write(data, 0, newlineAt)
                    headerParsed = true
                    val headerLine = headerBuf.toString(StandardCharsets.UTF_8.name()).trim()
                    val json = try {
                        JSONObject(headerLine)
                    } catch (e: Exception) {
                        fail(IllegalStateException("下载响应头无效", e))
                        return
                    }
                    if (!json.optBoolean("ok", false)) {
                        val msg = json.optString("error").ifBlank { "远端拒绝下载该文件" }
                        fail(IllegalStateException(msg))
                        return
                    }
                    val parsedMeta = DownloadedFileMeta(
                        name = json.optString("name").ifBlank { destFile.name },
                        size = json.optLong("size", -1L),
                        mime = json.optString("mime").ifBlank { "application/octet-stream" },
                    )
                    meta = parsedMeta
                    output = FileOutputStream(destFile)

                    val bodyOffset = newlineAt + 1
                    val bodyLen = data.size - bodyOffset
                    if (bodyLen > 0) {
                        output?.write(data, bodyOffset, bodyLen)
                        receivedBytes += bodyLen
                        onProgress(receivedBytes, parsedMeta.size)
                    }
                } else {
                    output?.write(data)
                    receivedBytes += data.size
                    onProgress(receivedBytes, meta?.size ?: -1L)
                }
            }
        }

        fun finish() {
            synchronized(lock) {
                runCatching { output?.flush() }
                runCatching { output?.close() }
                output = null
                if (!doneDeferred.isCompleted) {
                    val m = meta
                    if (m != null) {
                        doneDeferred.complete(m)
                    } else {
                        val raw = headerBuf.toString(StandardCharsets.UTF_8.name()).trim()
                        val msg = runCatching { JSONObject(raw).optString("error") }.getOrNull()
                            ?.takeIf { it.isNotBlank() } ?: "远端返回空下载响应"
                        doneDeferred.completeExceptionally(IllegalStateException(msg))
                    }
                }
            }
        }

        fun fail(err: Throwable) {
            synchronized(lock) {
                runCatching { output?.close() }
                output = null
                runCatching { destFile.delete() }
                if (!openDeferred.isCompleted) openDeferred.completeExceptionally(err)
                if (!doneDeferred.isCompleted) doneDeferred.completeExceptionally(err)
            }
        }
    }

    init {
        openSocket()
    }

    val isClosed: Boolean
        get() = closed

    private fun openSocket() {
        scope.launch {
            val resolvedUrl = try {
                EndpointResolver.resolve(config)
            } catch (e: Exception) {
                EndpointResolver.invalidate(config.id)
                failAll(IllegalStateException(e.message ?: "动态地址解析失败", e))
                return@launch
            }
            if (closed) return@launch

            val client = try {
                TlsPinning.buildClient(
                    resolvedUrl,
                    config.tlsPin,
                    pingIntervalSeconds = if (enablePing) 20L else 0L,
                )
            } catch (e: Exception) {
                failAll(IllegalStateException(e.message ?: "TLS 配置错误", e))
                return@launch
            }
            if (closed) {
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
                    handleFrame(webSocket, bytes.toByteArray())
                }

                override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                    webSocket.close(code, reason)
                }

                override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                    AppDiagnostics.warn("TUNNEL", "closed host=$hostId code=$code reason=$reason")
                    val msg = if (reason.isNotBlank()) "隧道已关闭 ($code: $reason)" else "隧道已关闭 ($code)"
                    failAll(IllegalStateException(msg))
                }

                override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                    EndpointResolver.invalidate(config.id)
                    AppDiagnostics.error("TUNNEL", "failure host=$hostId http=${response?.code}", t)
                    val msg = response?.let { "HTTP ${it.code}: ${t.message}" } ?: (t.message ?: "隧道连接失败")
                    failAll(IllegalStateException(msg, t))
                }
            }

            webSocket = client.newWebSocket(reqBuilder.build(), listener)
        }
    }

    suspend fun awaitReady(timeoutMs: Long = 10_000L) {
        try {
            withTimeout(timeoutMs) {
                readyDeferred.await()
            }
        } catch (e: TimeoutCancellationException) {
            throw IllegalStateException("连接远端主机 $hostId 超时", e)
        }
    }

    /**
     * Opens a `"herdr"` stream through HostBridge to remote `herdr.sock`,
     * writes one NDJSON request line + half-close (SHUT_WR), and returns the
     * NDJSON response line.
     */
    suspend fun requestNdjson(
        requestLine: String,
        timeoutMs: Long = 12_000L,
        target: String = "herdr",
    ): String {
        if (closed) throw IllegalStateException("隧道已断开")
        awaitReady(minOf(timeoutMs, 8_000L))
        val ws = webSocket ?: throw IllegalStateException("WebSocket 不可用")

        val streamId = nextStreamId.getAndIncrement()
        val stream = PendingRpcStream()
        pendingStreams[streamId] = stream

        try {
            val sentOpen = ws.send(Frame.encodeStreamOpen(streamId, target).toByteString())
            if (!sentOpen) throw IllegalStateException("发送 stream_open 失败")

            withTimeout(minOf(timeoutMs, 5_000L)) {
                stream.openDeferred.await()
            }

            val payload = (if (requestLine.endsWith("\n")) requestLine else "$requestLine\n")
                .toByteArray(StandardCharsets.UTF_8)
            val sentData = ws.send(Frame.encodeStreamData(streamId, payload).toByteString())
            val sentHalfClose = ws.send(Frame.encodeStreamHalfClose(streamId).toByteString())
            if (!sentData || !sentHalfClose) {
                throw IllegalStateException("发送 Herdr 请求失败")
            }

            return withTimeout(timeoutMs) {
                stream.responseDeferred.await()
            }
        } catch (e: TimeoutCancellationException) {
            ws.send(Frame.encodeStreamClose(streamId).toByteString())
            throw IllegalStateException("Herdr RPC 请求超时", e)
        } finally {
            pendingStreams.remove(streamId)
        }
    }

    /**
     * Bandwidth-saving RPC over `"herdr-smart"`: supports ETag deduplication
     * (`not_modified: true` = ~48 bytes) and gzip compression (~4-6x smaller).
     * Automatically falls back to plain `"herdr"` if talking to an older HostBridge.
     */
    suspend fun requestSmartNdjson(
        reqJson: JSONObject,
        ifNoneMatch: String? = null,
        timeoutMs: Long = 12_000L,
    ): SmartRpcResponse {
        if (!smartRpcSupported) {
            return SmartRpcResponse(false, null, requestNdjson(reqJson.toString(), timeoutMs))
        }
        if (closed) throw IllegalStateException("隧道已断开")
        awaitReady(minOf(timeoutMs, 8_000L))
        val ws = webSocket ?: throw IllegalStateException("WebSocket 不可用")

        val streamId = nextStreamId.getAndIncrement()
        val stream = PendingSmartStream()
        pendingSmartStreams[streamId] = stream

        try {
            if (!ws.send(Frame.encodeStreamOpen(streamId, "herdr-smart").toByteString())) {
                throw IllegalStateException("发送 herdr-smart stream_open 失败")
            }
            try {
                withTimeout(minOf(timeoutMs, 5_000L)) {
                    stream.openDeferred.await()
                }
            } catch (e: Exception) {
                if (e.message?.contains("unsupported tunnel target", ignoreCase = true) == true) {
                    smartRpcSupported = false
                    return SmartRpcResponse(false, null, requestNdjson(reqJson.toString(), timeoutMs))
                }
                throw e
            }

            val envelope = JSONObject()
                .put("req", reqJson)
                .put("gzip", true)
            if (!ifNoneMatch.isNullOrBlank()) {
                envelope.put("if_none_match", ifNoneMatch)
            }
            val payload = (envelope.toString() + "\n").toByteArray(StandardCharsets.UTF_8)
            if (!ws.send(Frame.encodeStreamData(streamId, payload).toByteString()) ||
                !ws.send(Frame.encodeStreamHalfClose(streamId).toByteString())
            ) {
                throw IllegalStateException("发送 herdr-smart 请求失败")
            }

            val raw = withTimeout(timeoutMs) { stream.rawDeferred.await() }
            return decodeSmartResponse(raw)
        } catch (e: TimeoutCancellationException) {
            ws.send(Frame.encodeStreamClose(streamId).toByteString())
            throw IllegalStateException("Herdr RPC 请求超时", e)
        } finally {
            pendingSmartStreams.remove(streamId)
        }
    }

    /**
     * Fetches normalized Agent Chat timeline (`"agent-chat"` stream) with ETag + Gzip.
     */
    suspend fun requestAgentChat(
        paneId: String,
        limit: Int = 60,
        ifNoneMatch: String? = null,
        timeoutMs: Long = 12_000L,
    ): SmartRpcResponse {
        if (closed) throw IllegalStateException("隧道已断开")
        awaitReady(minOf(timeoutMs, 8_000L))
        val ws = webSocket ?: throw IllegalStateException("WebSocket 不可用")

        val streamId = nextStreamId.getAndIncrement()
        val stream = PendingSmartStream()
        pendingSmartStreams[streamId] = stream

        try {
            if (!ws.send(Frame.encodeStreamOpen(streamId, "agent-chat").toByteString())) {
                throw IllegalStateException("发送 agent-chat stream_open 失败")
            }
            withTimeout(minOf(timeoutMs, 5_000L)) {
                stream.openDeferred.await()
            }

            val req = JSONObject()
                .put("pane_id", paneId)
                .put("limit", limit)
                .put("gzip", true)
            if (!ifNoneMatch.isNullOrBlank()) {
                req.put("if_none_match", ifNoneMatch)
            }
            val payload = (req.toString() + "\n").toByteArray(StandardCharsets.UTF_8)
            if (!ws.send(Frame.encodeStreamData(streamId, payload).toByteString()) ||
                !ws.send(Frame.encodeStreamHalfClose(streamId).toByteString())
            ) {
                throw IllegalStateException("发送 agent-chat 请求失败")
            }

            val raw = withTimeout(timeoutMs) { stream.rawDeferred.await() }
            return decodeSmartResponse(raw)
        } catch (e: TimeoutCancellationException) {
            ws.send(Frame.encodeStreamClose(streamId).toByteString())
            throw IllegalStateException("获取对话记录超时", e)
        } finally {
            pendingSmartStreams.remove(streamId)
        }
    }

    /**
     * Executes a remote file system operation (`list`, `search`, `preview`) over the
     * `"fs"` gzip-compressed smart stream target.
     */
    suspend fun requestFs(
        req: JSONObject,
        timeoutMs: Long = 15_000L,
    ): JSONObject {
        if (closed) throw IllegalStateException("隧道已断开")
        awaitReady(minOf(timeoutMs, 8_000L))
        val ws = webSocket ?: throw IllegalStateException("WebSocket 不可用")

        val streamId = nextStreamId.getAndIncrement()
        val stream = PendingSmartStream()
        pendingSmartStreams[streamId] = stream

        try {
            if (!ws.send(Frame.encodeStreamOpen(streamId, "fs").toByteString())) {
                throw IllegalStateException("发送 fs stream_open 失败")
            }
            withTimeout(minOf(timeoutMs, 5_000L)) {
                stream.openDeferred.await()
            }

            val payloadObj = JSONObject(req.toString()).put("gzip", true)
            val payload = (payloadObj.toString() + "\n").toByteArray(StandardCharsets.UTF_8)
            if (!ws.send(Frame.encodeStreamData(streamId, payload).toByteString()) ||
                !ws.send(Frame.encodeStreamHalfClose(streamId).toByteString())
            ) {
                throw IllegalStateException("发送 fs 请求失败")
            }

            val raw = withTimeout(timeoutMs) { stream.rawDeferred.await() }
            val smart = decodeSmartResponse(raw)
            val body = smart.body.orEmpty()
            if (body.isBlank()) throw IllegalStateException("远端文件服务返回空响应")
            return JSONObject(body)
        } catch (e: TimeoutCancellationException) {
            ws.send(Frame.encodeStreamClose(streamId).toByteString())
            throw IllegalStateException("文件服务请求超时", e)
        } finally {
            pendingSmartStreams.remove(streamId)
        }
    }

    private fun decodeSmartResponse(raw: ByteArray): SmartRpcResponse {
        var nl = -1
        for (i in raw.indices) {
            if (raw[i] == '\n'.code.toByte()) {
                nl = i
                break
            }
        }
        val headerBytes = if (nl >= 0) raw.copyOfRange(0, nl) else raw
        val headerStr = String(headerBytes, StandardCharsets.UTF_8).trim()
        val header = JSONObject(headerStr)
        val err = header.optString("error", "")
        if (err.isNotBlank()) {
            throw IllegalStateException(err)
        }
        val etag = header.optString("etag", "").takeIf { it.isNotBlank() }
        if (header.optBoolean("not_modified", false)) {
            return SmartRpcResponse(notModified = true, etag = etag, body = null)
        }
        val bodyBytes = if (nl >= 0 && nl + 1 < raw.size) raw.copyOfRange(nl + 1, raw.size) else ByteArray(0)
        val decoded = if (header.optBoolean("gzip", false)) {
            GZIPInputStream(ByteArrayInputStream(bodyBytes)).use { it.readBytes() }
        } else {
            bodyBytes
        }
        val text = String(decoded, StandardCharsets.UTF_8).trim()
        return SmartRpcResponse(notModified = false, etag = etag, body = text)
    }

    /**
     * Streams a verified image payload over `stream_open("upload")` to the remote
     * Mac HostBridge, returning the NDJSON response line (`{"ok":true,"path":"..."}`).
     */
    suspend fun uploadImage(
        headerJsonLine: String,
        imageBytes: ByteArray,
        timeoutMs: Long = 30_000L,
    ): String {
        if (closed) throw IllegalStateException("隧道已断开")
        awaitReady(minOf(timeoutMs, 8_000L))
        val ws = webSocket ?: throw IllegalStateException("WebSocket 不可用")

        val streamId = nextStreamId.getAndIncrement()
        val stream = PendingRpcStream()
        pendingStreams[streamId] = stream

        try {
            if (!ws.send(Frame.encodeStreamOpen(streamId, "upload").toByteString())) {
                throw IllegalStateException("发送 upload stream_open 失败")
            }

            withTimeout(minOf(timeoutMs, 6_000L)) {
                stream.openDeferred.await()
            }

            val headerBytes = (if (headerJsonLine.endsWith("\n")) headerJsonLine else "$headerJsonLine\n")
                .toByteArray(StandardCharsets.UTF_8)
            if (!ws.send(Frame.encodeStreamData(streamId, headerBytes).toByteString())) {
                throw IllegalStateException("发送上传元数据失败")
            }

            val chunkSize = 64 * 1024
            var offset = 0
            while (offset < imageBytes.size) {
                val end = minOf(imageBytes.size, offset + chunkSize)
                val slice = imageBytes.copyOfRange(offset, end)
                if (!ws.send(Frame.encodeStreamData(streamId, slice).toByteString())) {
                    throw IllegalStateException("发送图片分片失败")
                }
                offset = end
            }

            if (!ws.send(Frame.encodeStreamHalfClose(streamId).toByteString())) {
                throw IllegalStateException("发送上传结束标记失败")
            }

            return withTimeout(timeoutMs) {
                stream.responseDeferred.await()
            }
        } catch (e: TimeoutCancellationException) {
            ws.send(Frame.encodeStreamClose(streamId).toByteString())
            throw IllegalStateException("图片上传超时", e)
        } finally {
            pendingStreams.remove(streamId)
        }
    }

    /**
     * Streams a remote file over `stream_open("download")` directly to [destFile].
     */
    suspend fun downloadFile(
        remotePath: String,
        destFile: File,
        timeoutMs: Long = 120_000L,
        onProgress: (Long, Long) -> Unit = { _, _ -> },
    ): DownloadedFileMeta {
        if (closed) throw IllegalStateException("隧道已断开")
        awaitReady(minOf(timeoutMs, 8_000L))
        val ws = webSocket ?: throw IllegalStateException("WebSocket 不可用")

        val streamId = nextStreamId.getAndIncrement()
        val dl = PendingDownloadStream(destFile = destFile, onProgress = onProgress)
        pendingDownloads[streamId] = dl

        try {
            if (!ws.send(Frame.encodeStreamOpen(streamId, "download").toByteString())) {
                throw IllegalStateException("发送 download stream_open 失败")
            }

            withTimeout(minOf(timeoutMs, 6_000L)) {
                dl.openDeferred.await()
            }

            val reqJson = (JSONObject().put("path", remotePath).toString() + "\n")
                .toByteArray(StandardCharsets.UTF_8)
            if (!ws.send(Frame.encodeStreamData(streamId, reqJson).toByteString()) ||
                !ws.send(Frame.encodeStreamHalfClose(streamId).toByteString())
            ) {
                throw IllegalStateException("发送下载请求失败")
            }

            return withTimeout(timeoutMs) {
                dl.doneDeferred.await()
            }
        } catch (e: TimeoutCancellationException) {
            ws.send(Frame.encodeStreamClose(streamId).toByteString())
            dl.fail(IllegalStateException("文件下载超时", e))
            throw IllegalStateException("文件下载超时", e)
        } finally {
            pendingDownloads.remove(streamId)
        }
    }

    fun close() {
        if (closed) return
        closed = true
        failAll(IllegalStateException("隧道已主动关闭"))
        webSocket?.close(1000, "client close")
        webSocket = null
        httpClient?.dispatcher?.executorService?.shutdown()
        httpClient = null
        scope.cancel()
    }

    private fun handleFrame(ws: WebSocket, bytes: ByteArray) {
        val decoded = runCatching { Frame.decode(bytes) }.getOrNull() ?: return
        when (decoded) {
            is Frame.Decoded.Control -> handleControl(ws, decoded.message)
            is Frame.Decoded.StreamOpenOk -> {
                pendingStreams[decoded.streamId]?.openDeferred?.complete(Unit)
                pendingSmartStreams[decoded.streamId]?.openDeferred?.complete(Unit)
                pendingDownloads[decoded.streamId]?.openDeferred?.complete(Unit)
            }
            is Frame.Decoded.StreamError -> {
                val err = IllegalStateException("Herdr 通道错误: ${decoded.reason}")
                pendingStreams.remove(decoded.streamId)?.let { s ->
                    s.openDeferred.completeExceptionally(err)
                    s.responseDeferred.completeExceptionally(err)
                }
                pendingSmartStreams.remove(decoded.streamId)?.let { s ->
                    s.openDeferred.completeExceptionally(err)
                    s.rawDeferred.completeExceptionally(err)
                }
                pendingDownloads.remove(decoded.streamId)?.fail(err)
            }
            is Frame.Decoded.StreamData -> {
                val dl = pendingDownloads[decoded.streamId]
                if (dl != null) {
                    dl.appendChunk(decoded.data)
                    return
                }
                val smart = pendingSmartStreams[decoded.streamId]
                if (smart != null) {
                    synchronized(smart.buffer) {
                        smart.buffer.write(decoded.data)
                    }
                    return
                }
                val stream = pendingStreams[decoded.streamId] ?: return
                synchronized(stream.buffer) {
                    stream.buffer.write(decoded.data)
                    val current = stream.buffer.toString(StandardCharsets.UTF_8.name())
                    val newlineIdx = current.indexOf('\n')
                    if (newlineIdx >= 0) {
                        val line = current.substring(0, newlineIdx).trim()
                        if (line.isNotEmpty() && !stream.responseDeferred.isCompleted) {
                            stream.responseDeferred.complete(line)
                            ws.send(Frame.encodeStreamClose(decoded.streamId).toByteString())
                        }
                    }
                }
            }
            is Frame.Decoded.StreamHalfClose,
            is Frame.Decoded.StreamClose,
            -> {
                val streamId = when (decoded) {
                    is Frame.Decoded.StreamHalfClose -> decoded.streamId
                    is Frame.Decoded.StreamClose -> decoded.streamId
                    else -> return
                }
                pendingDownloads[streamId]?.let { dl ->
                    dl.finish()
                    return
                }
                pendingSmartStreams[streamId]?.let { smart ->
                    val bytes = synchronized(smart.buffer) { smart.buffer.toByteArray() }
                    if (!smart.rawDeferred.isCompleted) {
                        if (bytes.isNotEmpty()) {
                            smart.rawDeferred.complete(bytes)
                        } else {
                            smart.rawDeferred.completeExceptionally(IllegalStateException("Herdr 返回空响应"))
                        }
                    }
                    return
                }
                val stream = pendingStreams[streamId] ?: return
                val text = synchronized(stream.buffer) {
                    stream.buffer.toString(StandardCharsets.UTF_8.name()).trim()
                }
                if (text.isNotEmpty()) {
                    val firstLine = text.lineSequence().firstOrNull { it.isNotBlank() } ?: text
                    stream.responseDeferred.complete(firstLine)
                } else if (!stream.responseDeferred.isCompleted) {
                    val err = IllegalStateException("Herdr 返回空响应")
                    stream.openDeferred.completeExceptionally(err)
                    stream.responseDeferred.completeExceptionally(err)
                }
            }
            else -> Unit
        }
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
                ws.send(
                    Frame.encodeControl(
                        mapOf(
                            "t" to "hello",
                            "role" to "client",
                            "hostId" to hostId,
                            "name" to deviceName,
                            "wantsHosts" to true,
                            "wantsTopology" to false,
                            "clientInstanceId" to instanceId,
                        )
                    ).toByteString()
                )
            }

            "host_list_result" -> {
                if (!readyDeferred.isCompleted) {
                    AppDiagnostics.info("TUNNEL", "ready host=$hostId")
                    readyDeferred.complete(Unit)
                }
            }

            "host_status" -> {
                val online = msg["online"] as? Boolean ?: false
                if (online) {
                    readyDeferred.complete(Unit)
                } else if (!readyDeferred.isCompleted) {
                    readyDeferred.completeExceptionally(
                        IllegalStateException("主机 $hostId 当前离线")
                    )
                }
            }

            "error" -> {
                val detail = msg["message"] as? String ?: msg["code"] as? String ?: "Relay 错误"
                if (!readyDeferred.isCompleted) {
                    readyDeferred.completeExceptionally(IllegalStateException(detail))
                }
            }
        }
    }

    private fun failAll(error: Throwable) {
        closed = true
        if (!readyDeferred.isCompleted) {
            readyDeferred.completeExceptionally(error)
        }
        val entries = pendingStreams.values.toList()
        pendingStreams.clear()
        for (stream in entries) {
            stream.openDeferred.completeExceptionally(error)
            stream.responseDeferred.completeExceptionally(error)
        }
        val smarts = pendingSmartStreams.values.toList()
        pendingSmartStreams.clear()
        for (s in smarts) {
            s.openDeferred.completeExceptionally(error)
            s.rawDeferred.completeExceptionally(error)
        }
        val dls = pendingDownloads.values.toList()
        pendingDownloads.clear()
        for (dl in dls) {
            dl.fail(error)
        }
    }
}
