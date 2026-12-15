package dev.termbridge.herdr.browser

import java.net.URI

/** No DNS lookup: only literal loopback destinations can reach the host. */
object DevUrlPolicy {
    fun target(host: String, port: Int): String? {
        if (port !in 1..65535) return null
        return when (host.lowercase().removeSurrounding("[", "]")) {
            "localhost", "127.0.0.1", "0.0.0.0" -> "dev:$port"
            "::1", "0:0:0:0:0:0:0:1", "::" -> "dev6:$port"
            else -> null
        }
    }

    fun normalize(url: String): String? {
        val uri = runCatching { URI(url.trim()) }.getOrNull() ?: return null
        if (uri.scheme?.lowercase() !in setOf("http", "https") || uri.rawUserInfo != null) return null
        val host = uri.host ?: return null
        val port = if (uri.port == -1) if (uri.scheme.equals("https", true)) 443 else 80 else uri.port
        if (target(host, port) == null) return null
        // Preserve encoded paths, queries and fragments exactly.
        val normalizedHost = when (host) { "0.0.0.0" -> "localhost"; "[::]" -> "[::1]"; else -> host }
        return uri.scheme.lowercase() + "://" + normalizedHost +
            (if (uri.port == -1) "" else ":${uri.port}") +
            uri.rawPath.orEmpty() + (uri.rawQuery?.let { "?$it" } ?: "") +
            (uri.rawFragment?.let { "#$it" } ?: "")
    }

    fun origin(url: String?): String? {
        val uri = runCatching { URI(normalize(url ?: "") ?: return null) }.getOrNull() ?: return null
        val port = if (uri.port == -1) if (uri.scheme == "https") 443 else 80 else uri.port
        return "${uri.scheme}://${uri.host.lowercase()}:$port"
    }
}
