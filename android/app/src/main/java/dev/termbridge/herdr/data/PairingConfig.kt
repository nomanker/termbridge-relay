package dev.termbridge.herdr.data

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.net.URI
import java.net.URLDecoder
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.util.UUID

data class PairingConfig(
    val relayUrl: String = "",
    val secret: String = "",
    val tlsPin: String = "",
    val preferredHostId: String = "",
    val id: String = UUID.randomUUID().toString(),
    val profileName: String = "默认",
    val discoveryUrl: String = "",
    val discoveryToken: String = "",
) {
    val usesDynamicDiscovery: Boolean
        get() = discoveryUrl.isNotBlank()

    val displayProfileName: String
        get() = profileName.trim().ifBlank { "未命名" }

    val effectiveRelayTemplate: String
        get() = relayUrl.trim().ifBlank { if (usesDynamicDiscovery) "wss://{ip}:8001" else "" }

    val isValid: Boolean
        get() = (relayUrl.isNotBlank() || discoveryUrl.isNotBlank()) && secret.isNotBlank()

    fun toPairingUri(): String {
        val params = mutableListOf(
            "v=1",
            "relay=${encode(effectiveRelayTemplate)}",
            "secret=${encode(secret.trim())}",
        )
        val pin = tlsPin.trim().lowercase()
        if (pin.isNotEmpty()) params += "pin=${encode(pin)}"
        val host = preferredHostId.trim()
        if (host.isNotEmpty()) params += "host=${encode(host)}"
        val pname = profileName.trim()
        if (pname.isNotEmpty() && pname != "默认") params += "profile=${encode(pname)}"
        val disc = discoveryUrl.trim()
        if (disc.isNotEmpty()) {
            params += "discover=${encode(disc)}"
            val tok = discoveryToken.trim()
            if (tok.isNotEmpty()) params += "dtoken=${encode(tok)}"
        }
        return "termbridge://pair?${params.joinToString("&")}"
    }

    fun toJson(): JSONObject = JSONObject()
        .put("id", id)
        .put("profileName", profileName)
        .put("relayUrl", relayUrl)
        .put("discoveryUrl", discoveryUrl)
        .put("discoveryToken", discoveryToken)
        .put("secret", secret)
        .put("tlsPin", tlsPin)
        .put("preferredHostId", preferredHostId)

    companion object {
        private val PAIR_URI_IN_TEXT = Regex("""termbridge://pair\?[^\s]+""", RegexOption.IGNORE_CASE)
        private val SHA256_HEX = Regex("""^[a-fA-F0-9]{64}$""")
        private val HOST_ID_REGEX = Regex("""^[a-zA-Z0-9._:-]{1,128}$""")
        private val PLACEHOLDER_REGEX = Regex("""\{(ip|host)\}""", RegexOption.IGNORE_CASE)

        fun fromJson(obj: JSONObject): PairingConfig = PairingConfig(
            id = obj.optString("id").ifBlank { UUID.randomUUID().toString() },
            profileName = obj.optString("profileName").ifBlank { "默认" },
            relayUrl = obj.optString("relayUrl", ""),
            discoveryUrl = obj.optString("discoveryUrl", ""),
            discoveryToken = obj.optString("discoveryToken", ""),
            secret = obj.optString("secret", ""),
            tlsPin = obj.optString("tlsPin", ""),
            preferredHostId = obj.optString("preferredHostId", ""),
        )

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

            val relayRaw = fields["relay"].orEmpty().trim()
            val discover = fields["discover"].orEmpty().trim()
            val dtoken = fields["dtoken"].orEmpty().trim()
            val profile = fields["profile"].orEmpty().trim()
            val secret = fields["secret"].orEmpty().trim()
            val pin = fields["pin"].orEmpty().trim().lowercase()
            val hostId = fields["host"].orEmpty().trim()

            if (discover.isNotEmpty()) {
                val discUri = runCatching { URI(discover) }.getOrNull()
                    ?: throw IllegalArgumentException("动态查询地址格式无效")
                val dScheme = discUri.scheme?.lowercase()
                if ((dScheme != "http" && dScheme != "https") || discUri.host.isNullOrBlank()) {
                    throw IllegalArgumentException("动态查询地址必须是 http:// 或 https://")
                }
            }

            val relay = if (relayRaw.isEmpty() && discover.isNotEmpty()) "wss://{ip}:8001" else relayRaw
            val parseCandidate = if (discover.isNotEmpty()) {
                PLACEHOLDER_REGEX.replace(relay, "placeholder.invalid")
            } else {
                relay
            }

            val relayUri = runCatching { URI(parseCandidate) }.getOrNull()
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
                profileName = profile.ifBlank { if (discover.isNotEmpty()) "动态中继" else "默认" },
                discoveryUrl = discover,
                discoveryToken = dtoken,
            )
        }

        private fun decode(value: String): String =
            URLDecoder.decode(value, StandardCharsets.UTF_8.name())

        private fun encode(value: String): String =
            URLEncoder.encode(value, StandardCharsets.UTF_8.name())
    }
}

data class ProfileStoreState(
    val profiles: List<PairingConfig>,
    val activeProfileId: String,
) {
    val activeProfile: PairingConfig
        get() = profiles.firstOrNull { it.id == activeProfileId } ?: profiles.firstOrNull() ?: PairingConfig()
}

class PairingStore(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    fun loadStore(): ProfileStoreState {
        val rawJson = prefs.getString(KEY_PROFILES_JSON, null)
        if (!rawJson.isNullOrBlank()) {
            val parsed = runCatching {
                val arr = JSONArray(rawJson)
                buildList {
                    for (i in 0 until arr.length()) {
                        add(PairingConfig.fromJson(arr.getJSONObject(i)))
                    }
                }
            }.getOrNull()
            if (!parsed.isNullOrEmpty()) {
                val activeId = prefs.getString(KEY_ACTIVE_PROFILE_ID, "").orEmpty()
                    .takeIf { id -> parsed.any { it.id == id } }
                    ?: parsed.first().id
                return ProfileStoreState(profiles = parsed, activeProfileId = activeId)
            }
        }

        // Seamless migration from legacy single-profile prefs
        val legacy = PairingConfig(
            relayUrl = prefs.getString(KEY_RELAY_URL, "").orEmpty(),
            secret = prefs.getString(KEY_SECRET, "").orEmpty(),
            tlsPin = prefs.getString(KEY_TLS_PIN, "").orEmpty(),
            preferredHostId = prefs.getString(KEY_PREFERRED_HOST_ID, "").orEmpty(),
            profileName = "默认",
        )
        val state = ProfileStoreState(profiles = listOf(legacy), activeProfileId = legacy.id)
        if (legacy.isValid) {
            saveStore(state)
        }
        return state
    }

    fun saveStore(state: ProfileStoreState) {
        val profiles = state.profiles.ifEmpty { listOf(PairingConfig()) }
        val activeId = state.activeProfileId.takeIf { id -> profiles.any { it.id == id } } ?: profiles.first().id
        val active = profiles.first { it.id == activeId }

        val arr = JSONArray()
        profiles.forEach { arr.put(it.toJson()) }

        prefs.edit()
            .putString(KEY_PROFILES_JSON, arr.toString())
            .putString(KEY_ACTIVE_PROFILE_ID, activeId)
            .putString(KEY_RELAY_URL, active.relayUrl.trim())
            .putString(KEY_SECRET, active.secret.trim())
            .putString(KEY_TLS_PIN, active.tlsPin.trim().lowercase())
            .putString(KEY_PREFERRED_HOST_ID, active.preferredHostId.trim())
            .apply()
    }

    fun load(): PairingConfig = loadStore().activeProfile

    fun save(config: PairingConfig) {
        val current = loadStore()
        val updatedList = current.profiles.toMutableList()
        val idx = updatedList.indexOfFirst { it.id == config.id }
        if (idx >= 0) {
            updatedList[idx] = config
        } else {
            updatedList.add(config)
        }
        saveStore(ProfileStoreState(profiles = updatedList, activeProfileId = config.id))
    }

    fun loadPreferChatMode(): Boolean =
        prefs.getBoolean(KEY_PREFER_CHAT_MODE, false)

    fun savePreferChatMode(prefer: Boolean) {
        prefs.edit().putBoolean(KEY_PREFER_CHAT_MODE, prefer).apply()
    }

    fun clear() {
        prefs.edit().clear().apply()
    }

    companion object {
        private const val PREFS_NAME = "termbridge_herdr_pairing"
        private const val KEY_PROFILES_JSON = "profiles_json_v2"
        private const val KEY_ACTIVE_PROFILE_ID = "active_profile_id_v2"
        private const val KEY_RELAY_URL = "relay_url"
        private const val KEY_SECRET = "secret"
        private const val KEY_TLS_PIN = "tls_pin"
        private const val KEY_PREFERRED_HOST_ID = "preferred_host_id"
        private const val KEY_PREFER_CHAT_MODE = "prefer_chat_mode"
    }
}
