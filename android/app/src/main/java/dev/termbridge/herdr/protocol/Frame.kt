package dev.termbridge.herdr.protocol

import org.msgpack.core.MessagePack
import org.msgpack.core.MessagePacker
import org.msgpack.value.Value
import org.msgpack.value.ValueType
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.charset.StandardCharsets

/**
 * Wire-compatible binary frame codec matching TermbridgeRelay.Protocol.Frame.
 *
 * Client <-> Relay frames are bare (no 4-byte clientId envelope):
 * - 0x00 CONTROL:           <<0, msgpack(map)>>
 * - 0x10 STREAM_OPEN:       <<16, streamId::32-big, target::utf8>>
 * - 0x11 STREAM_DATA:       <<17, streamId::32-big, data::binary>>
 * - 0x12 STREAM_CLOSE:      <<18, streamId::32-big>>
 * - 0x13 STREAM_ERROR:      <<19, streamId::32-big, reason::utf8>>
 * - 0x14 STREAM_HALF_CLOSE: <<20, streamId::32-big>>
 * - 0x15 STREAM_OPEN_OK:    <<21, streamId::32-big>>
 */
object Frame {
    const val CONTROL: Byte = 0x00
    const val STREAM_OPEN: Byte = 0x10
    const val STREAM_DATA: Byte = 0x11
    const val STREAM_CLOSE: Byte = 0x12
    const val STREAM_ERROR: Byte = 0x13
    const val STREAM_HALF_CLOSE: Byte = 0x14
    const val STREAM_OPEN_OK: Byte = 0x15

    sealed class Decoded {
        data class Control(val message: Map<String, Any?>) : Decoded()
        data class StreamOpen(val streamId: Int, val target: String) : Decoded()
        data class StreamData(val streamId: Int, val data: ByteArray) : Decoded() {
            override fun equals(other: Any?): Boolean =
                other is StreamData && streamId == other.streamId && data.contentEquals(other.data)
            override fun hashCode(): Int = 31 * streamId + data.contentHashCode()
        }
        data class StreamClose(val streamId: Int) : Decoded()
        data class StreamError(val streamId: Int, val reason: String) : Decoded()
        data class StreamHalfClose(val streamId: Int) : Decoded()
        data class StreamOpenOk(val streamId: Int) : Decoded()
        data class Unknown(val type: Byte, val payload: ByteArray) : Decoded() {
            override fun equals(other: Any?): Boolean =
                other is Unknown && type == other.type && payload.contentEquals(other.payload)
            override fun hashCode(): Int = 31 * type.toInt() + payload.contentHashCode()
        }
    }

    fun encodeControl(message: Map<String, Any?>): ByteArray {
        val out = ByteArrayOutputStream()
        out.write(CONTROL.toInt())
        MessagePack.newDefaultPacker(out).use { packer ->
            packAny(packer, message)
        }
        return out.toByteArray()
    }

    fun encodeStreamOpen(streamId: Int, target: String): ByteArray {
        val targetBytes = target.toByteArray(StandardCharsets.UTF_8)
        return ByteBuffer.allocate(5 + targetBytes.size)
            .order(ByteOrder.BIG_ENDIAN)
            .put(STREAM_OPEN)
            .putInt(streamId)
            .put(targetBytes)
            .array()
    }

    fun encodeStreamData(streamId: Int, data: ByteArray): ByteArray =
        ByteBuffer.allocate(5 + data.size)
            .order(ByteOrder.BIG_ENDIAN)
            .put(STREAM_DATA)
            .putInt(streamId)
            .put(data)
            .array()

    fun encodeStreamClose(streamId: Int): ByteArray =
        ByteBuffer.allocate(5)
            .order(ByteOrder.BIG_ENDIAN)
            .put(STREAM_CLOSE)
            .putInt(streamId)
            .array()

    fun encodeStreamHalfClose(streamId: Int): ByteArray =
        ByteBuffer.allocate(5)
            .order(ByteOrder.BIG_ENDIAN)
            .put(STREAM_HALF_CLOSE)
            .putInt(streamId)
            .array()

    fun encodeStreamOpenOk(streamId: Int): ByteArray =
        ByteBuffer.allocate(5)
            .order(ByteOrder.BIG_ENDIAN)
            .put(STREAM_OPEN_OK)
            .putInt(streamId)
            .array()

    fun encodeStreamError(streamId: Int, reason: String): ByteArray {
        val reasonBytes = reason.toByteArray(StandardCharsets.UTF_8)
        return ByteBuffer.allocate(5 + reasonBytes.size)
            .order(ByteOrder.BIG_ENDIAN)
            .put(STREAM_ERROR)
            .putInt(streamId)
            .put(reasonBytes)
            .array()
    }

    fun decode(bytes: ByteArray): Decoded {
        require(bytes.isNotEmpty()) { "Empty frame" }
        val type = bytes[0]
        return when (type) {
            CONTROL -> {
                MessagePack.newDefaultUnpacker(bytes, 1, bytes.size - 1).use { unpacker ->
                    val value = unpacker.unpackValue()
                    val map = unpackValue(value) as? Map<*, *>
                        ?: throw IllegalArgumentException("Control frame payload must be a map")
                    @Suppress("UNCHECKED_CAST")
                    Decoded.Control(map as Map<String, Any?>)
                }
            }
            STREAM_OPEN -> {
                require(bytes.size >= 5) { "Truncated STREAM_OPEN frame" }
                val streamId = readIntBigEndian(bytes, 1)
                val target = String(bytes, 5, bytes.size - 5, StandardCharsets.UTF_8)
                Decoded.StreamOpen(streamId, target)
            }
            STREAM_DATA -> {
                require(bytes.size >= 5) { "Truncated STREAM_DATA frame" }
                val streamId = readIntBigEndian(bytes, 1)
                val data = bytes.copyOfRange(5, bytes.size)
                Decoded.StreamData(streamId, data)
            }
            STREAM_CLOSE -> {
                require(bytes.size >= 5) { "Truncated STREAM_CLOSE frame" }
                Decoded.StreamClose(readIntBigEndian(bytes, 1))
            }
            STREAM_ERROR -> {
                require(bytes.size >= 5) { "Truncated STREAM_ERROR frame" }
                val streamId = readIntBigEndian(bytes, 1)
                val reason = String(bytes, 5, bytes.size - 5, StandardCharsets.UTF_8)
                Decoded.StreamError(streamId, reason)
            }
            STREAM_HALF_CLOSE -> {
                require(bytes.size >= 5) { "Truncated STREAM_HALF_CLOSE frame" }
                Decoded.StreamHalfClose(readIntBigEndian(bytes, 1))
            }
            STREAM_OPEN_OK -> {
                require(bytes.size >= 5) { "Truncated STREAM_OPEN_OK frame" }
                Decoded.StreamOpenOk(readIntBigEndian(bytes, 1))
            }
            else -> Decoded.Unknown(type, bytes.copyOfRange(1, bytes.size))
        }
    }

    private fun readIntBigEndian(bytes: ByteArray, offset: Int): Int =
        ((bytes[offset].toInt() and 0xFF) shl 24) or
            ((bytes[offset + 1].toInt() and 0xFF) shl 16) or
            ((bytes[offset + 2].toInt() and 0xFF) shl 8) or
            (bytes[offset + 3].toInt() and 0xFF)

    private fun packAny(packer: MessagePacker, value: Any?) {
        when (value) {
            null -> packer.packNil()
            is Boolean -> packer.packBoolean(value)
            is Byte -> packer.packByte(value)
            is Short -> packer.packShort(value)
            is Int -> packer.packInt(value)
            is Long -> packer.packLong(value)
            is Float -> packer.packFloat(value)
            is Double -> packer.packDouble(value)
            is String -> packer.packString(value)
            is ByteArray -> {
                packer.packBinaryHeader(value.size)
                packer.writePayload(value)
            }
            is Map<*, *> -> {
                packer.packMapHeader(value.size)
                for ((k, v) in value) {
                    packer.packString(k.toString())
                    packAny(packer, v)
                }
            }
            is Collection<*> -> {
                packer.packArrayHeader(value.size)
                for (item in value) {
                    packAny(packer, item)
                }
            }
            else -> packer.packString(value.toString())
        }
    }

    private fun unpackValue(value: Value): Any? = when (value.valueType) {
        ValueType.NIL -> null
        ValueType.BOOLEAN -> value.asBooleanValue().boolean
        ValueType.INTEGER -> {
            val iv = value.asIntegerValue()
            if (iv.isInLongRange) iv.asLong() else iv.asBigInteger()
        }
        ValueType.FLOAT -> value.asFloatValue().toDouble()
        ValueType.STRING -> value.asStringValue().asString()
        ValueType.BINARY -> value.asBinaryValue().asByteArray()
        ValueType.ARRAY -> value.asArrayValue().list().map { unpackValue(it) }
        ValueType.MAP -> {
            val map = LinkedHashMap<String, Any?>()
            for ((k, v) in value.asMapValue().map()) {
                val key = if (k.isStringValue) k.asStringValue().asString() else k.toString()
                map[key] = unpackValue(v)
            }
            map
        }
        ValueType.EXTENSION -> null // MsgPack-JS undefined (ext type 0) -> null
        null -> null
    }
}
