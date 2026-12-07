package dev.termbridge.herdr.protocol

import java.net.URI
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

object Auth {
    const val ROOM_KEY_HEADER = "X-Termbridge-Room-Key"
    private val ROOM_PATH_REGEX = Regex("^/r/[a-fA-F0-9]{64}$")

    fun hmacSha256Hex(secret: String, nonce: String): String {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(secret.toByteArray(StandardCharsets.UTF_8), "HmacSHA256"))
        val digest = mac.doFinal(nonce.toByteArray(StandardCharsets.UTF_8))
        return bytesToLowerHex(digest)
    }

    fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        return bytesToLowerHex(digest)
    }

    fun isRoomPath(relayUrl: String): Boolean {
        val uri = runCatching { URI(relayUrl.trim()) }.getOrNull() ?: return false
        return ROOM_PATH_REGEX.matches(uri.path.orEmpty())
    }

    fun constantTimeEqualsHex(a: String, b: String): Boolean {
        val ba = a.lowercase().toByteArray(StandardCharsets.US_ASCII)
        val bb = b.lowercase().toByteArray(StandardCharsets.US_ASCII)
        return MessageDigest.isEqual(ba, bb)
    }

    fun bytesToLowerHex(bytes: ByteArray): String {
        val hexChars = "0123456789abcdef"
        val sb = StringBuilder(bytes.size * 2)
        for (byte in bytes) {
            val i = byte.toInt() and 0xFF
            sb.append(hexChars[i ushr 4])
            sb.append(hexChars[i and 0x0F])
        }
        return sb.toString()
    }
}
