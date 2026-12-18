package dev.termbridge.herdr.desktop

import dev.termbridge.herdr.data.PairingConfig
import dev.termbridge.herdr.network.VncTunnelClient
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.charset.StandardCharsets

data class DesktopHelloInfo(
    val width: Int,
    val height: Int,
    val displayWidth: Int,
    val displayHeight: Int,
    val preset: String,
    val fps: Int,
    val bitrateKbps: Int,
    val accessibility: Boolean,
    val audio: Boolean = false,
    val audioSampleRate: Int = 48_000,
    val audioChannels: Int = 1,
)

data class DesktopStatsInfo(
    val fps: Int,
    val kbps: Int,
    val avgFrameKb: Double,
    val width: Int,
    val height: Int,
    val preset: String,
    val accessibility: Boolean,
)

/**
 * Framed binary client for the `"desktop"` hardware H.264 stream over the
 * encrypted TermBridge Relay tunnel.
 *
 * Wire framing: `[len:u32be][type:u8][payload...]`
 */
class DesktopH264StreamClient(
    config: PairingConfig,
    hostId: String,
    private val onOpen: () -> Unit = {},
    private val onHello: (DesktopHelloInfo) -> Unit,
    private val onVideoFrame: (isKey: Boolean, tsMs: Long, annexB: ByteArray) -> Unit,
    private val onAudioFrame: (tsMs: Long, aacFrame: ByteArray) -> Unit = { _, _ -> },
    private val onStats: (DesktopStatsInfo) -> Unit,
    private val onPermissionRequired: (String) -> Unit,
    private val onUnsupportedFallback: (String) -> Unit,
    private val onError: (String) -> Unit,
    private val onClose: (String) -> Unit,
) {
    companion object {
        private const val MSG_HELLO: Int = 0x01
        private const val MSG_KEYFRAME: Int = 0x02
        private const val MSG_DELTA: Int = 0x03
        private const val MSG_STATUS: Int = 0x04
        private const val MSG_AUDIO: Int = 0x06

        private const val CMD_CONFIG: Byte = 0x10
        private const val CMD_REQ_KEYFRAME: Byte = 0x11
        private const val CMD_MOUSE: Byte = 0x12
        private const val CMD_KEY: Byte = 0x13

        const val MOUSE_MOVE = 0
        const val MOUSE_LEFT_DOWN = 1
        const val MOUSE_LEFT_UP = 2
        const val MOUSE_RIGHT_DOWN = 3
        const val MOUSE_RIGHT_UP = 4
        const val MOUSE_SCROLL = 5
        const val MOUSE_LEFT_CLICK = 6
        const val MOUSE_RIGHT_CLICK = 7
        const val MOUSE_DOUBLE_CLICK = 8

        private const val MAX_PACKET_BYTES = 4 * 1024 * 1024
    }

    private val rxLock = Any()
    private val rxBuf = ByteArrayOutputStream(64 * 1024)

    private val tunnel = VncTunnelClient(
        config = config,
        hostId = hostId,
        target = "desktop",
        onOpen = { onOpen() },
        onData = { chunk -> ingestBytes(chunk) },
        onError = { reason ->
            if (reason.contains("unsupported tunnel target", ignoreCase = true) ||
                reason.contains("helper unavailable", ignoreCase = true)
            ) {
                onUnsupportedFallback(reason)
            } else {
                onError(reason)
            }
        },
        onClose = { reason -> onClose(reason) },
    )

    fun start() = tunnel.start()

    fun close() = tunnel.close()

    fun sendConfig(preset: String, maxWidth: Int, fps: Int, bitrateKbps: Int, audio: Boolean? = null) {
        val json = JSONObject()
            .put("preset", preset)
            .put("maxWidth", maxWidth)
            .put("fps", fps)
            .put("bitrateKbps", bitrateKbps)
        if (audio != null) {
            json.put("audio", audio)
        }
        sendFramed(CMD_CONFIG, json.toString().toByteArray(StandardCharsets.UTF_8))
    }

    fun sendAudioEnabled(enabled: Boolean) {
        val json = JSONObject().put("audio", enabled).toString()
        sendFramed(CMD_CONFIG, json.toByteArray(StandardCharsets.UTF_8))
    }

    fun sendRequestKeyframe() {
        sendFramed(CMD_REQ_KEYFRAME, ByteArray(0))
    }

    fun sendMouse(
        action: Int,
        xNorm: Float,
        yNorm: Float,
        buttons: Int = 0,
        scrollDx: Int = 0,
        scrollDy: Int = 0,
    ) {
        val xU16 = (xNorm.coerceIn(0f, 1f) * 65535f).toInt().coerceIn(0, 65535)
        val yU16 = (yNorm.coerceIn(0f, 1f) * 65535f).toInt().coerceIn(0, 65535)
        val payload = ByteBuffer.allocate(10)
            .order(ByteOrder.BIG_ENDIAN)
            .put(action.toByte())
            .putShort(xU16.toShort())
            .putShort(yU16.toShort())
            .put(buttons.toByte())
            .putShort(scrollDx.coerceIn(-32000, 32000).toShort())
            .putShort(scrollDy.coerceIn(-32000, 32000).toShort())
            .array()
        sendFramed(CMD_MOUSE, payload)
    }

    fun sendText(text: String) {
        if (text.isEmpty()) return
        val json = JSONObject().put("t", "text").put("text", text).toString()
        sendFramed(CMD_KEY, json.toByteArray(StandardCharsets.UTF_8))
    }

    fun sendKey(key: String) {
        val json = JSONObject().put("t", "key").put("key", key).toString()
        sendFramed(CMD_KEY, json.toByteArray(StandardCharsets.UTF_8))
    }

    private fun sendFramed(type: Byte, payload: ByteArray) {
        val len = 1 + payload.size
        val packet = ByteBuffer.allocate(4 + len)
            .order(ByteOrder.BIG_ENDIAN)
            .putInt(len)
            .put(type)
            .put(payload)
            .array()
        tunnel.send(packet)
    }

    private fun ingestBytes(chunk: ByteArray) {
        if (chunk.isEmpty()) return
        synchronized(rxLock) {
            rxBuf.write(chunk)
            val all = rxBuf.toByteArray()
            var offset = 0
            while (offset + 4 <= all.size) {
                val pktLen = ((all[offset].toInt() and 0xFF) shl 24) or
                    ((all[offset + 1].toInt() and 0xFF) shl 16) or
                    ((all[offset + 2].toInt() and 0xFF) shl 8) or
                    (all[offset + 3].toInt() and 0xFF)
                if (pktLen < 1 || pktLen > MAX_PACKET_BYTES) {
                    rxBuf.reset()
                    onError("视频流帧头异常 ($pktLen)")
                    close()
                    return
                }
                if (offset + 4 + pktLen > all.size) {
                    break
                }
                val msgType = all[offset + 4].toInt() and 0xFF
                val payloadStart = offset + 5
                val payloadLen = pktLen - 1
                dispatchPacket(msgType, all, payloadStart, payloadLen)
                offset += 4 + pktLen
            }
            if (offset > 0) {
                rxBuf.reset()
                if (offset < all.size) {
                    rxBuf.write(all, offset, all.size - offset)
                }
            }
        }
    }

    private fun dispatchPacket(msgType: Int, data: ByteArray, offset: Int, length: Int) {
        when (msgType) {
            MSG_HELLO -> {
                val raw = String(data, offset, length, StandardCharsets.UTF_8)
                val obj = runCatching { JSONObject(raw) }.getOrNull() ?: return
                onHello(
                    DesktopHelloInfo(
                        width = obj.optInt("width", 1280),
                        height = obj.optInt("height", 800),
                        displayWidth = obj.optInt("displayWidth", 1280),
                        displayHeight = obj.optInt("displayHeight", 800),
                        preset = obj.optString("preset", "smooth"),
                        fps = obj.optInt("fps", 30),
                        bitrateKbps = obj.optInt("bitrateKbps", 1000),
                        accessibility = obj.optBoolean("accessibility", true),
                        audio = obj.optBoolean("audio", false),
                        audioSampleRate = obj.optInt("audioSampleRate", 48_000),
                        audioChannels = obj.optInt("audioChannels", 1),
                    )
                )
            }

            MSG_KEYFRAME, MSG_DELTA -> {
                if (length <= 8) return
                val tsMs = ByteBuffer.wrap(data, offset, 8).order(ByteOrder.BIG_ENDIAN).long
                val annexB = data.copyOfRange(offset + 8, offset + length)
                onVideoFrame(msgType == MSG_KEYFRAME, tsMs, annexB)
            }

            MSG_AUDIO -> {
                if (length <= 8) return
                val tsMs = ByteBuffer.wrap(data, offset, 8).order(ByteOrder.BIG_ENDIAN).long
                val aac = data.copyOfRange(offset + 8, offset + length)
                onAudioFrame(tsMs, aac)
            }

            MSG_STATUS -> {
                val raw = String(data, offset, length, StandardCharsets.UTF_8)
                val obj = runCatching { JSONObject(raw) }.getOrNull() ?: return
                when (obj.optString("t")) {
                    "permission_required" -> onPermissionRequired(obj.optString("message", "请在 Mac 授权屏幕录制权限"))
                    "error" -> onError(obj.optString("message", "Mac 桌面流异常"))
                    "stats" -> onStats(
                        DesktopStatsInfo(
                            fps = obj.optInt("fps", 0),
                            kbps = obj.optInt("kbps", 0),
                            avgFrameKb = obj.optDouble("avgFrameKb", 0.0),
                            width = obj.optInt("w", 0),
                            height = obj.optInt("h", 0),
                            preset = obj.optString("preset", "smooth"),
                            accessibility = obj.optBoolean("accessibility", true),
                        )
                    )
                }
            }
        }
    }
}
