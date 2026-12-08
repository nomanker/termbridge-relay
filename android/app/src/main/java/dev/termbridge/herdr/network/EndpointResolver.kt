package dev.termbridge.herdr.network

import dev.termbridge.herdr.data.PairingConfig
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONObject
import java.net.URI
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit

/**
 * Generic HTTP(S) dynamic Relay endpoint resolver.
 *
 * When a profile configures [PairingConfig.discoveryUrl], performs an HTTP GET
 * (with optional `Authorization: Bearer <token>`) to resolve the current Relay
 * IP/host/URL and applies it to the profile's Relay URL template (e.g.
 * `wss://{ip}:8001` or `wss://{ip}:8001/r/<roomId>`).
 *
 * Guarantees:
 *  - Accepts any valid routable IPv4, IPv6, hostname, or `ws(s)://` URL (NOT restricted to LAN IPs).
 *  - Strict profile isolation: fails explicitly without falling back to any other profile/relay.
 *  - Never logs or leaks discovery Bearer tokens.
 */
object EndpointResolver {
    private const val CACHE_TTL_MS = 5_000L
    private const val DEFAULT_PORT = 8001

    private val ROOM_PATH_REGEX = Regex("""^/r/[a-fA-F0-9]{64}$""")
    private val PLACEHOLDER_IP = Regex("""\{(ip|host)\}""", RegexOption.IGNORE_CASE)
    private val PLACEHOLDER_PORT = Regex("""\{port\}""", RegexOption.IGNORE_CASE)
    private val WS_KEYS = listOf("relay_url", "relayUrl", "relay", "ws_url", "wsUrl", "url")
    private val HOST_KEYS = listOf("ip", "host", "address", "ipv4", "public_ip", "private_ip", "lan_ip", "endpoint", "value")
    private val NESTED_KEYS = listOf("data", "result", "device")
    private val IPV4_REGEX = Regex("""^(\d{1,3}\.){3}\d{1,3}$""")
    private val HOSTNAME_REGEX = Regex("""^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$""")

    private data class CacheEntry(
        val key: String,
        val resolvedUrl: String,
        val expiresAtMs: Long,
    )

    private val cache = ConcurrentHashMap<String, CacheEntry>()

    private val httpClient: OkHttpClient by lazy {
        OkHttpClient.Builder()
            .connectTimeout(6, TimeUnit.SECONDS)
            .readTimeout(6, TimeUnit.SECONDS)
            .callTimeout(8, TimeUnit.SECONDS)
            .followRedirects(true)
            .build()
    }

    fun invalidate(profileId: String) {
        cache.remove(profileId)
    }

    fun invalidateAll() {
        cache.clear()
    }

    fun resolve(config: PairingConfig, forceRefresh: Boolean = false): String {
        val discUrl = config.discoveryUrl.trim()
        if (discUrl.isEmpty()) {
            val url = config.relayUrl.trim()
            require(url.isNotEmpty()) { "未配置 Relay 地址" }
            return url
        }

        val token = config.discoveryToken.trim()
        val template = config.effectiveRelayTemplate
        val cacheKey = "$discUrl|$template|${token.hashCode()}"
        val now = System.currentTimeMillis()
        if (!forceRefresh) {
            val cached = cache[config.id]
            if (cached != null && cached.key == cacheKey && cached.expiresAtMs > now) {
                return cached.resolvedUrl
            }
        }

        val uri = runCatching { URI(discUrl) }.getOrNull()
            ?: throw IllegalArgumentException("动态查询地址格式无效")
        val scheme = uri.scheme?.lowercase()
        if ((scheme != "http" && scheme != "https") || uri.host.isNullOrBlank()) {
            throw IllegalArgumentException("动态查询地址必须是 http:// 或 https://")
        }

        val reqBuilder = Request.Builder()
            .url(discUrl)
            .header("Accept", "application/json, text/plain")
            .header("User-Agent", "TermBridge-Herdr-Android/0.10")
        if (token.isNotEmpty()) {
            reqBuilder.header("Authorization", "Bearer $token")
        }

        val body = httpClient.newCall(reqBuilder.build()).execute().use { resp ->
            if (!resp.isSuccessful) {
                throw IllegalStateException("动态地址查询失败 (HTTP ${resp.code})")
            }
            resp.body?.string().orEmpty()
        }

        val resolved = resolveFromBody(body, template)
        cache[config.id] = CacheEntry(
            key = cacheKey,
            resolvedUrl = resolved,
            expiresAtMs = System.currentTimeMillis() + CACHE_TTL_MS,
        )
        return resolved
    }

    internal fun resolveFromBody(rawBody: String, template: String): String {
        val trimmed = rawBody.trim()
        if (trimmed.isEmpty()) {
            throw IllegalStateException("动态地址服务返回内容为空")
        }

        var extracted: String? = null
        var portHint: Int? = null

        if (trimmed.startsWith("{")) {
            val root = runCatching { JSONObject(trimmed) }.getOrNull()
                ?: throw IllegalStateException("无法解析动态地址 JSON 响应")
            val candidates = mutableListOf(root)
            for (nestedKey in NESTED_KEYS) {
                root.optJSONObject(nestedKey)?.let { candidates.add(it) }
            }

            for (obj in candidates) {
                if (portHint == null) {
                    portHint = extractPort(obj)
                }
            }
            outerWs@ for (obj in candidates) {
                for (k in WS_KEYS) {
                    val v = obj.optString(k, "").trim()
                    if (v.startsWith("ws://", ignoreCase = true) || v.startsWith("wss://", ignoreCase = true)) {
                        extracted = v
                        break@outerWs
                    }
                }
            }
            if (extracted == null) {
                outerHost@ for (obj in candidates) {
                    for (k in HOST_KEYS) {
                        val v = obj.optString(k, "").trim()
                        if (v.isNotEmpty() && v != "null") {
                            extracted = v
                            break@outerHost
                        }
                    }
                }
            }
        } else if (trimmed.startsWith("\"") && trimmed.endsWith("\"") && trimmed.length >= 2) {
            extracted = trimmed.substring(1, trimmed.length - 1).trim()
        } else {
            val tokens = trimmed.split(Regex("""[\s,;]+""")).filter { it.isNotBlank() }
            extracted = tokens.firstOrNull { tok ->
                tok.startsWith("ws://", ignoreCase = true) ||
                    tok.startsWith("wss://", ignoreCase = true) ||
                    isValidHostToken(tok)
            }
        }

        val value = extracted?.trim().orEmpty()
        if (value.isEmpty()) {
            throw IllegalStateException("动态地址响应中未找到 IP 或 Relay 地址")
        }

        return applyTemplate(value, portHint, template.trim())
    }

    internal fun applyTemplate(extracted: String, portHint: Int?, template: String): String {
        if (extracted.startsWith("ws://", ignoreCase = true) ||
            extracted.startsWith("wss://", ignoreCase = true)
        ) {
            return preserveRoomPath(extracted, template)
        }

        if (!isValidHostToken(extracted)) {
            throw IllegalStateException("动态地址解析结果不是有效的 IP 或主机名: $extracted")
        }

        val formattedHost = if (extracted.contains(":") && !extracted.startsWith("[")) {
            "[$extracted]"
        } else {
            extracted
        }

        val candidate = when {
            template.isEmpty() -> "wss://$formattedHost:${portHint ?: DEFAULT_PORT}"
            PLACEHOLDER_IP.containsMatchIn(template) -> {
                var replaced = PLACEHOLDER_IP.replace(template, formattedHost)
                if (portHint != null && PLACEHOLDER_PORT.containsMatchIn(replaced)) {
                    replaced = PLACEHOLDER_PORT.replace(replaced, portHint.toString())
                }
                replaced
            }
            template.startsWith("ws://", ignoreCase = true) || template.startsWith("wss://", ignoreCase = true) -> {
                replaceUriHost(template, formattedHost, portHint)
            }
            else -> "wss://$formattedHost:${portHint ?: DEFAULT_PORT}"
        }

        val parsed = runCatching { URI(candidate) }.getOrNull()
        val scheme = parsed?.scheme?.lowercase()
        if (parsed == null || (scheme != "ws" && scheme != "wss") || parsed.host.isNullOrBlank()) {
            throw IllegalStateException("拼接后的 Relay 地址无效: $candidate")
        }
        return candidate
    }

    private fun preserveRoomPath(wsUrl: String, template: String): String {
        val tUri = runCatching { URI(PLACEHOLDER_IP.replace(template, "placeholder.invalid")) }.getOrNull()
        val uUri = runCatching { URI(wsUrl) }.getOrNull() ?: return wsUrl
        val tPath = tUri?.rawPath.orEmpty()
        val uPath = uUri.rawPath.orEmpty()
        if (ROOM_PATH_REGEX.matches(tPath) && (uPath.isEmpty() || uPath == "/")) {
            return URI(uUri.scheme, uUri.userInfo, uUri.host, uUri.port, tPath, uUri.rawQuery, uUri.rawFragment).toString()
        }
        return wsUrl
    }

    private fun replaceUriHost(template: String, formattedHost: String, portHint: Int?): String {
        val u = runCatching { URI(template) }.getOrNull()
            ?: return "wss://$formattedHost:${portHint ?: DEFAULT_PORT}"
        val port = if (u.port > 0) u.port else (portHint ?: -1)
        val authority = if (port > 0) "$formattedHost:$port" else formattedHost
        val path = u.rawPath.orEmpty()
        val query = u.rawQuery?.let { "?$it" }.orEmpty()
        return "${u.scheme}://$authority$path$query"
    }

    private fun extractPort(obj: JSONObject): Int? {
        if (!obj.has("port")) return null
        val p = obj.optInt("port", -1)
        if (p in 1..65535) return p
        val s = obj.optString("port", "").trim().toIntOrNull()
        return if (s != null && s in 1..65535) s else null
    }

    private fun isValidHostToken(token: String): Boolean {
        val clean = token.trim().removePrefix("[").removeSuffix("]")
        if (clean.isEmpty() || clean.length > 253) return false
        if (clean.any { it == '/' || it == '?' || it == '#' || it == '@' || it.isWhitespace() }) return false
        if (IPV4_REGEX.matches(clean)) {
            return clean.split('.').all { it.toIntOrNull()?.let { n -> n in 0..255 } == true }
        }
        if (clean.contains(':') && clean.all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' || it == ':' || it == '.' }) {
            return true
        }
        return HOSTNAME_REGEX.matches(clean)
    }
}
