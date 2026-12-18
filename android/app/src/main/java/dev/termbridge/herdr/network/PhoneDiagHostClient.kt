package dev.termbridge.herdr.network

import android.content.Context
import android.os.Build
import dev.termbridge.herdr.data.AppDiagnostics
import dev.termbridge.herdr.data.AppUpdater
import dev.termbridge.herdr.data.PairingConfig
import dev.termbridge.herdr.phoneuse.PhoneUseAccessibilityService
import dev.termbridge.herdr.phoneuse.PhoneUseStore
import dev.termbridge.herdr.protocol.Auth
import dev.termbridge.herdr.protocol.Frame
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

/**
 * Opt-in reverse host registered on the same Relay room under
 * `hostId = "diag-android-<device>"`.
 *
 * Whitelisted stream targets:
 * - `"diag"`: read-only sanitized App status + ring-buffer logs ([AppDiagnostics]),
 *   gated by [allowDiag].
 * - `"phone-use"`: AccessibilityService AX-tree observation & semantic UI actions
 *   ([PhoneUseAccessibilityService]), strictly gated by [allowPhoneUse] AND
 *   system Accessibility authorization.
 */
class PhoneDiagHostClient {
    private data class StreamKey(val clientId: Int, val streamId: Int)
    private class PendingPhoneUseStream {
        val buffer = ByteArrayOutputStream()
        var dispatched = false
    }

    private class PendingPushApkStream(
        val tempFile: File,
        val finalFile: File,
    ) {
        val headerBuf = ByteArrayOutputStream()
        var headerParsed = false
        var fileName = "pushed-update.apk"
        var expectedSize = -1L
        var expectedSha256 = ""
        var receivedBytes = 0L
        var firstFourBytes = ByteArray(4)
        var firstFourCount = 0
        var outStream: FileOutputStream? = null
        val digest: MessageDigest = MessageDigest.getInstance("SHA-256")
        var finished = false

        fun cleanup(deleteTemp: Boolean) {
            runCatching { outStream?.close() }
            outStream = null
            if (deleteTemp && tempFile.exists()) {
                runCatching { tempFile.delete() }
            }
        }
    }

    companion object {
        private const val MAX_REQUEST_BYTES = 32 * 1024
        private const val MAX_PUSH_APK_HEADER_BYTES = 8 * 1024
        private const val MAX_PUSH_APK_BYTES = 150L * 1024L * 1024L
        private const val CHUNK_SIZE = 32 * 1024
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val hostInstanceId: String = UUID.randomUUID().toString()
    private val pendingPhoneUse = ConcurrentHashMap<StreamKey, PendingPhoneUseStream>()
    private val pendingPushApk = ConcurrentHashMap<StreamKey, PendingPushApkStream>()

    val hostId: String = buildStableHostId()
    val hostName: String = "${Build.MODEL} (Phone)"

    @Volatile private var appContext: Context? = null
    @Volatile private var activeConfig: PairingConfig? = null
    @Volatile private var allowDiag: Boolean = false
    @Volatile private var allowPhoneUse: Boolean = false
    @Volatile private var enabled: Boolean = false
    @Volatile private var httpClient: OkHttpClient? = null
    @Volatile private var webSocket: WebSocket? = null
    @Volatile private var generation: Long = 0
    @Volatile private var connected: Boolean = false
    private var reconnectJob: Job? = null

    fun isConnected(): Boolean = connected && webSocket != null

    fun configure(
        context: Context,
        config: PairingConfig,
        allowDiag: Boolean,
        allowPhoneUse: Boolean,
    ) {
        this.appContext = context.applicationContext
        this.allowDiag = allowDiag
        this.allowPhoneUse = allowPhoneUse
        val wantEnabled = (allowDiag || allowPhoneUse) && config.isValid
        val prevEnabled = this.enabled
        val prevConfig = this.activeConfig
        this.enabled = wantEnabled

        if (!wantEnabled) {
            stop()
            return
        }

        // Keep existing warm connection if config is unchanged and socket is alive or connecting.
        if (prevEnabled && prevConfig == config && webSocket != null) {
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
        enabled = false
        connected = false
        reconnectJob?.cancel()
        closeSocket()
    }

    fun close() {
        stop()
        scope.cancel()
    }

    private fun closeSocket() {
        pendingPhoneUse.clear()
        clearAllPushApkStreams()
        webSocket?.close(1000, "reverse host stop")
        webSocket = null
        httpClient?.dispatcher?.executorService?.shutdown()
        httpClient = null
    }

    private fun clearAllPushApkStreams() {
        val iter = pendingPushApk.values.iterator()
        while (iter.hasNext()) {
            val st = iter.next()
            synchronized(st) {
                st.finished = true
                st.cleanup(deleteTemp = true)
            }
        }
        pendingPushApk.clear()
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
                    pendingPhoneUse.clear()
                    clearAllPushApkStreams()
                    scheduleReconnect(config, gen, attempt, code)
                }

                override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                    if (gen != generation) return
                    connected = false
                    pendingPhoneUse.clear()
                    clearAllPushApkStreams()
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
                AppDiagnostics.info("DIAG", "reverse phone host online as $hostId (diag=$allowDiag phoneUse=$allowPhoneUse)")
            }
            return
        }

        when (decoded) {
            is Frame.Decoded.StreamOpen -> handleStreamOpen(ws, clientId, decoded)
            is Frame.Decoded.StreamData -> handleStreamData(ws, clientId, decoded)
            is Frame.Decoded.StreamHalfClose -> handleStreamHalfClose(ws, clientId, decoded.streamId)
            is Frame.Decoded.StreamClose -> {
                val key = StreamKey(clientId, decoded.streamId)
                pendingPhoneUse.remove(key)
                pendingPushApk.remove(key)?.let { st ->
                    synchronized(st) {
                        st.finished = true
                        st.cleanup(deleteTemp = true)
                    }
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

    private fun handleStreamOpen(ws: WebSocket, clientId: Int, open: Frame.Decoded.StreamOpen) {
        when (open.target) {
            "diag" -> {
                if (!allowDiag) {
                    sendEnvelope(ws, clientId, Frame.encodeStreamError(open.streamId, "remote diagnostics is turned off"))
                    return
                }
                sendEnvelope(ws, clientId, Frame.encodeStreamOpenOk(open.streamId))
                val payload = (AppDiagnostics.buildSnapshotJson(limit = 250).toString() + "\n")
                    .toByteArray(StandardCharsets.UTF_8)
                sendStreamResponseAndClose(ws, clientId, open.streamId, payload)
            }

            "phone-use" -> {
                val ctx = appContext
                if (ctx == null || !allowPhoneUse || !PhoneUseStore.isEnabled(ctx)) {
                    sendEnvelope(
                        ws,
                        clientId,
                        Frame.encodeStreamError(
                            open.streamId,
                            "remote phone-use is turned off in TermBridge Herdr settings",
                        ),
                    )
                    return
                }
                pendingPhoneUse[StreamKey(clientId, open.streamId)] = PendingPhoneUseStream()
                sendEnvelope(ws, clientId, Frame.encodeStreamOpenOk(open.streamId))
            }

            "push-apk" -> {
                val ctx = appContext
                if (ctx == null || (!allowDiag && !allowPhoneUse)) {
                    sendEnvelope(
                        ws,
                        clientId,
                        Frame.encodeStreamError(open.streamId, "remote push-apk is turned off on phone"),
                    )
                    return
                }
                val dir = File(ctx.cacheDir, "updates").apply { mkdirs() }
                val tmp = File(dir, "pushed-${open.streamId}-${System.currentTimeMillis()}.apk.part")
                val finalApk = File(dir, "termbridge-herdr-pushed.apk")
                val key = StreamKey(clientId, open.streamId)
                pendingPushApk.remove(key)?.let { old ->
                    synchronized(old) {
                        old.finished = true
                        old.cleanup(deleteTemp = true)
                    }
                }
                pendingPushApk[key] = PendingPushApkStream(tempFile = tmp, finalFile = finalApk)
                AppDiagnostics.info("UPDATE", "push-apk stream opened (stream=${open.streamId})")
                sendEnvelope(ws, clientId, Frame.encodeStreamOpenOk(open.streamId))
            }

            else -> {
                sendEnvelope(ws, clientId, Frame.encodeStreamError(open.streamId, "unsupported reverse stream target"))
            }
        }
    }

    private fun handleStreamData(ws: WebSocket, clientId: Int, dataFrame: Frame.Decoded.StreamData) {
        val key = StreamKey(clientId, dataFrame.streamId)
        pendingPushApk[key]?.let { apkStream ->
            handlePushApkData(ws, clientId, dataFrame.streamId, key, apkStream, dataFrame.data)
            return
        }
        val pending = pendingPhoneUse[key] ?: return
        val bytesToDispatch: ByteArray? = synchronized(pending) {
            if (pending.dispatched) return@synchronized null
            if (pending.buffer.size() + dataFrame.data.size > MAX_REQUEST_BYTES) {
                pending.dispatched = true
                pendingPhoneUse.remove(key)
                sendEnvelope(ws, clientId, Frame.encodeStreamError(dataFrame.streamId, "phone-use request too large"))
                return@synchronized null
            }
            pending.buffer.write(dataFrame.data)
            val hasNewline = dataFrame.data.any { it == '\n'.code.toByte() }
            if (hasNewline) {
                pending.dispatched = true
                pendingPhoneUse.remove(key)
                pending.buffer.toByteArray()
            } else {
                null
            }
        }
        if (bytesToDispatch != null) {
            dispatchPhoneUse(ws, clientId, dataFrame.streamId, bytesToDispatch)
        }
    }

    private fun handleStreamHalfClose(ws: WebSocket, clientId: Int, streamId: Int) {
        val key = StreamKey(clientId, streamId)
        pendingPushApk.remove(key)?.let { apkStream ->
            finishPushApk(ws, clientId, streamId, apkStream)
            return
        }
        val pending = pendingPhoneUse.remove(key) ?: return
        val bytesToDispatch: ByteArray? = synchronized(pending) {
            if (pending.dispatched) return@synchronized null
            pending.dispatched = true
            pending.buffer.toByteArray()
        }
        if (bytesToDispatch != null) {
            dispatchPhoneUse(ws, clientId, streamId, bytesToDispatch)
        }
    }

    private fun dispatchPhoneUse(ws: WebSocket, clientId: Int, streamId: Int, rawBytes: ByteArray) {
        val ctx = appContext ?: run {
            sendEnvelope(ws, clientId, Frame.encodeStreamError(streamId, "phone-use context unavailable"))
            return
        }
        scope.launch {
            val responseJson = try {
                val rawText = String(rawBytes, StandardCharsets.UTF_8).trim()
                val req = if (rawText.isEmpty()) JSONObject().put("action", "status") else JSONObject(rawText)
                val action = req.optString("action", "")
                if (action == "status" && !PhoneUseAccessibilityService.isRunning()) {
                    val metrics = ctx.resources.displayMetrics
                    JSONObject()
                        .put("ok", true)
                        .put("enabled", PhoneUseStore.isEnabled(ctx))
                        .put("accessibility_running", false)
                        .put("accessibility_setting_enabled", PhoneUseAccessibilityService.isAccessibilitySettingEnabled(ctx))
                        .put("device", "${Build.MANUFACTURER} ${Build.MODEL}")
                        .put("screen", "${metrics.widthPixels}x${metrics.heightPixels}")
                        .put("hostId", hostId)
                } else {
                    PhoneUseAccessibilityService.execute(ctx, req)
                }
            } catch (e: Exception) {
                PhoneUseAccessibilityService.error("invalid phone-use request: ${e.message ?: e.javaClass.simpleName}")
            }

            if (ws !== webSocket) return@launch
            val payload = (responseJson.toString() + "\n").toByteArray(StandardCharsets.UTF_8)
            sendStreamResponseAndClose(ws, clientId, streamId, payload)
        }
    }

    private fun handlePushApkData(
        ws: WebSocket,
        clientId: Int,
        streamId: Int,
        key: StreamKey,
        st: PendingPushApkStream,
        chunk: ByteArray,
    ) {
        if (chunk.isEmpty()) return
        synchronized(st) {
            if (st.finished) return
            try {
                var bodyStart = 0
                if (!st.headerParsed) {
                    val nlIdx = chunk.indexOf('\n'.code.toByte())
                    if (nlIdx < 0) {
                        if (st.headerBuf.size() + chunk.size > MAX_PUSH_APK_HEADER_BYTES) {
                            throw IllegalArgumentException("push-apk header too large")
                        }
                        st.headerBuf.write(chunk)
                        return
                    }
                    st.headerBuf.write(chunk, 0, nlIdx)
                    val headerText = String(st.headerBuf.toByteArray(), StandardCharsets.UTF_8).trim()
                    val meta = JSONObject(headerText)
                    st.fileName = meta.optString("name", "pushed-update.apk").ifBlank { "pushed-update.apk" }
                    st.expectedSize = meta.optLong("size", -1L)
                    st.expectedSha256 = meta.optString("sha256", "").trim().lowercase()
                    if (st.expectedSize > MAX_PUSH_APK_BYTES) {
                        throw IllegalArgumentException("APK size exceeds 150 MB limit")
                    }
                    st.outStream = FileOutputStream(st.tempFile)
                    st.headerParsed = true
                    bodyStart = nlIdx + 1
                }

                val bodyLen = chunk.size - bodyStart
                if (bodyLen > 0) {
                    if (st.receivedBytes + bodyLen > MAX_PUSH_APK_BYTES) {
                        throw IllegalArgumentException("APK stream exceeds 150 MB limit")
                    }
                    if (st.firstFourCount < 4) {
                        val take = minOf(4 - st.firstFourCount, bodyLen)
                        System.arraycopy(chunk, bodyStart, st.firstFourBytes, st.firstFourCount, take)
                        st.firstFourCount += take
                    }
                    st.outStream?.write(chunk, bodyStart, bodyLen)
                    st.digest.update(chunk, bodyStart, bodyLen)
                    st.receivedBytes += bodyLen
                }
            } catch (e: Exception) {
                st.finished = true
                pendingPushApk.remove(key)
                st.cleanup(deleteTemp = true)
                val msg = "push-apk failed: ${e.message ?: e.javaClass.simpleName}"
                AppDiagnostics.error("UPDATE", msg)
                sendEnvelope(ws, clientId, Frame.encodeStreamError(streamId, msg))
            }
        }
    }

    private fun finishPushApk(
        ws: WebSocket,
        clientId: Int,
        streamId: Int,
        st: PendingPushApkStream,
    ) {
        val ctx = appContext ?: run {
            synchronized(st) {
                st.finished = true
                st.cleanup(deleteTemp = true)
            }
            sendEnvelope(ws, clientId, Frame.encodeStreamError(streamId, "push-apk context unavailable"))
            return
        }

        scope.launch {
            val resultJson = try {
                var name = ""
                var bytes = 0L
                var actualSha = ""
                var finalFile: File? = null

                synchronized(st) {
                    if (st.finished) return@launch
                    st.finished = true
                    st.outStream?.flush()
                    st.outStream?.close()
                    st.outStream = null

                    if (!st.headerParsed || st.receivedBytes < 4) {
                        st.cleanup(deleteTemp = true)
                        throw IllegalStateException("incomplete APK upload (bytes=${st.receivedBytes})")
                    }
                    val isZipMagic = st.firstFourBytes[0] == 0x50.toByte() &&
                        st.firstFourBytes[1] == 0x4B.toByte() &&
                        st.firstFourBytes[2] == 0x03.toByte() &&
                        st.firstFourBytes[3] == 0x04.toByte()
                    if (!isZipMagic) {
                        st.cleanup(deleteTemp = true)
                        throw IllegalArgumentException("file is not a valid APK/ZIP archive")
                    }
                    if (st.expectedSize > 0 && st.receivedBytes != st.expectedSize) {
                        st.cleanup(deleteTemp = true)
                        throw IllegalStateException("APK size mismatch: got ${st.receivedBytes}, expected ${st.expectedSize}")
                    }
                    actualSha = st.digest.digest().joinToString("") { "%02x".format(it) }
                    if (st.expectedSha256.isNotEmpty() && actualSha != st.expectedSha256) {
                        st.cleanup(deleteTemp = true)
                        throw IllegalStateException("APK sha256 mismatch")
                    }

                    if (st.finalFile.exists()) st.finalFile.delete()
                    if (!st.tempFile.renameTo(st.finalFile)) {
                        st.tempFile.copyTo(st.finalFile, overwrite = true)
                        st.tempFile.delete()
                    }
                    name = st.fileName
                    bytes = st.receivedBytes
                    finalFile = st.finalFile
                }

                val apk = finalFile!!
                val launched = withContext(Dispatchers.Main) {
                    AppUpdater.launchInstall(ctx, apk)
                }
                AppDiagnostics.info("UPDATE", "push-apk ready name=$name bytes=$bytes launched=$launched")
                JSONObject()
                    .put("ok", true)
                    .put("name", name)
                    .put("bytes", bytes)
                    .put("sha256", actualSha)
                    .put("launched", launched)
                    .put("needs_permission", !launched)
            } catch (e: Exception) {
                val msg = e.message ?: e.javaClass.simpleName
                AppDiagnostics.error("UPDATE", "push-apk finish error: $msg")
                JSONObject().put("ok", false).put("error", msg)
            }

            if (ws !== webSocket) return@launch
            val payload = (resultJson.toString() + "\n").toByteArray(StandardCharsets.UTF_8)
            sendStreamResponseAndClose(ws, clientId, streamId, payload)
        }
    }

    private fun sendStreamResponseAndClose(ws: WebSocket, clientId: Int, streamId: Int, payload: ByteArray) {
        var offset = 0
        while (offset < payload.size) {
            val end = minOf(payload.size, offset + CHUNK_SIZE)
            sendEnvelope(ws, clientId, Frame.encodeStreamData(streamId, payload.copyOfRange(offset, end)))
            offset = end
        }
        sendEnvelope(ws, clientId, Frame.encodeStreamHalfClose(streamId))
        sendEnvelope(ws, clientId, Frame.encodeStreamClose(streamId))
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
