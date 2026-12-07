package dev.termbridge.herdr.data

import android.content.Context
import java.net.URI
import java.net.URLDecoder
import java.net.URLEncoder
import java.nio.charset.StandardCharsets

data class PairingConfig(
    val relayUrl: String = "",
    val secret: String = "",
    val tlsPin: String = "",
    val preferredHostId: String = "",
) {
    val isValid: Boolean
        get() = relayUrl.isNotBlank() && secret.isNotBlank()

    fun toPairingUri(): String {
        val params = mutableListOf(
            "v=1",
            "relay=${encode(relayUrl.trim())}",
            "secret=${encode(secret.trim())}",
        )
        val pin = tlsPin.trim().lowercase()
        if (pin.isNotEmpty()) params += "pin=${encode(pin)}"
        val host = preferredHostId.trim()
        if (host.isNotEmpty()) params += "host=${encode(host)}"
        return "termbridge://pair?${params.joinToString("&")}"
    }

    companion object {
        private val PAIR_URI_IN_TEXT = Regex("""termbridge://pair\?[^\s]+""", RegexOption.IGNORE_CASE)
        private val SHA256_HEX = Regex("""^[a-fA-F0-9]{64}$""")
        private val HOST_ID_REGEX = Regex("""^[a-zA-Z0-9._:-]{1,128}$""")

        fun parsePairingUri(raw: String): PairingConfig {
            val trimmed = raw.trim()
            val candidate = PAIR_URI_IN_TEXT.find(trimmed)?.value ?: trimmed
            val uri = runCatching { URI(candidate) }.getOrNull()
                ?: throw IllegalArgumentException("无效的配对链接")
            if (!uri.scheme.equals("termbridge", ignoreCase = true) ||
                !uri.host.equals("pair", ignoreCase = true)
            ) {
                throw IllegalArgumentException("不是 termbridge://pair 配对链接")
            }

            val fields = uri.rawQuery.orEmpty()
                .split('&')
                .mapNotNull { entry ->
                    val idx = entry.indexOf('=')
                    if (idx < 0) null
                    else decode(entry.substring(0, idx)) to decode(entry.substring(idx + 1))
                }
                .toMap()

            if (fields["v"] != "1") {
                throw IllegalArgumentException("不支持的配对协议版本: ${fields["v"].orEmpty()}")
            }

            val relay = fields["relay"].orEmpty().trim()
            val secret = fields["secret"].orEmpty().trim()
            val pin = fields["pin"].orEmpty().trim().lowercase()
            val hostId = fields["host"].orEmpty().trim()

            val relayUri = runCatching { URI(relay) }.getOrNull()
                ?: throw IllegalArgumentException("Relay 地址格式无效")
            val scheme = relayUri.scheme?.lowercase()
            if ((scheme != "wss" && scheme != "ws") || relayUri.host.isNullOrBlank()) {
                throw IllegalArgumentException("Relay 必须是 ws:// 或 wss:// 地址")
            }
            if (secret.length !in 1..256) {
                throw IllegalArgumentException("配对密钥长度无效")
            }
            if (pin.isNotEmpty() && !SHA256_HEX.matches(pin)) {
                throw IllegalArgumentException("TLS 指纹必须是 64 位十六进制 SHA-256")
            }
            if (hostId.isNotEmpty() && !HOST_ID_REGEX.matches(hostId)) {
                throw IllegalArgumentException("Host ID 格式无效")
            }

            return PairingConfig(
                relayUrl = relay,
                secret = secret,
                tlsPin = pin,
                preferredHostId = hostId,
            )
        }

        private fun decode(value: String): String =
            URLDecoder.decode(value, StandardCharsets.UTF_8.name())

        private fun encode(value: String): String =
            URLEncoder.encode(value, StandardCharsets.UTF_8.name())
    }
}

class PairingStore(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    fun load(): PairingConfig = PairingConfig(
        relayUrl = prefs.getString(KEY_RELAY_URL, "").orEmpty(),
        secret = prefs.getString(KEY_SECRET, "").orEmpty(),
        tlsPin = prefs.getString(KEY_TLS_PIN, "").orEmpty(),
        preferredHostId = prefs.getString(KEY_PREFERRED_HOST_ID, "").orEmpty(),
    )

    fun save(config: PairingConfig) {
        prefs.edit()
            .putString(KEY_RELAY_URL, config.relayUrl.trim())
            .putString(KEY_SECRET, config.secret.trim())
            .putString(KEY_TLS_PIN, config.tlsPin.trim().lowercase())
            .putString(KEY_PREFERRED_HOST_ID, config.preferredHostId.trim())
            .apply()
    }

    fun clear() {
        prefs.edit().clear().apply()
    }

    companion object {
        private const val PREFS_NAME = "termbridge_herdr_pairing"
        private const val KEY_RELAY_URL = "relay_url"
        private const val KEY_SECRET = "secret"
        private const val KEY_TLS_PIN = "tls_pin"
        private const val KEY_PREFERRED_HOST_ID = "preferred_host_id"
    }
}
