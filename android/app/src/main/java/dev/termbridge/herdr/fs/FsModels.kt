package dev.termbridge.herdr.fs

import org.json.JSONObject
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

data class FsShortcut(
    val name: String,
    val path: String,
)

data class FsEntry(
    val name: String,
    val path: String,
    val rel: String? = null,
    val isDir: Boolean,
    val size: Long,
    val mtimeSec: Long,
    val hidden: Boolean,
    val isPrivate: Boolean,
)

data class FsListResult(
    val path: String,
    val home: String,
    val parent: String?,
    val total: Int,
    val truncated: Boolean,
    val shortcuts: List<FsShortcut>,
    val entries: List<FsEntry>,
)

data class FsSearchResult(
    val path: String,
    val query: String,
    val visited: Int,
    val truncated: Boolean,
    val entries: List<FsEntry>,
)

data class FsPreviewResult(
    val kind: String, // "text" | "image" | "binary"
    val path: String,
    val name: String,
    val ext: String,
    val size: Long,
    val mtimeSec: Long,
    val mime: String,
    val truncated: Boolean,
    val content: String?,
    val base64: String?,
)

data class PathCrumb(
    val label: String,
    val path: String,
)

object FsParser {
    fun parseList(json: JSONObject): FsListResult {
        if (!json.optBoolean("ok", false)) {
            throw IllegalStateException(json.optString("error").ifBlank { "读取目录失败" })
        }
        val shortcutsArr = json.optJSONArray("shortcuts")
        val shortcuts = mutableListOf<FsShortcut>()
        if (shortcutsArr != null) {
            for (i in 0 until shortcutsArr.length()) {
                val o = shortcutsArr.optJSONObject(i) ?: continue
                val name = o.optString("name", "")
                val path = o.optString("path", "")
                if (name.isNotBlank() && path.isNotBlank()) {
                    shortcuts.add(FsShortcut(name, path))
                }
            }
        }
        val entries = parseEntries(json)
        val parent = json.optString("parent", "").takeIf { it.isNotBlank() && it != "null" }
        return FsListResult(
            path = json.optString("path", ""),
            home = json.optString("home", ""),
            parent = parent,
            total = json.optInt("total", entries.size),
            truncated = json.optBoolean("truncated", false),
            shortcuts = shortcuts,
            entries = entries,
        )
    }

    fun parseSearch(json: JSONObject): FsSearchResult {
        if (!json.optBoolean("ok", false)) {
            throw IllegalStateException(json.optString("error").ifBlank { "搜索失败" })
        }
        return FsSearchResult(
            path = json.optString("path", ""),
            query = json.optString("query", ""),
            visited = json.optInt("visited", 0),
            truncated = json.optBoolean("truncated", false),
            entries = parseEntries(json),
        )
    }

    fun parsePreview(json: JSONObject): FsPreviewResult {
        if (!json.optBoolean("ok", false)) {
            throw IllegalStateException(json.optString("error").ifBlank { "无法预览该文件" })
        }
        return FsPreviewResult(
            kind = json.optString("kind", "binary"),
            path = json.optString("path", ""),
            name = json.optString("name", ""),
            ext = json.optString("ext", ""),
            size = json.optLong("size", 0L),
            mtimeSec = json.optLong("mtime", 0L),
            mime = json.optString("mime", "application/octet-stream"),
            truncated = json.optBoolean("truncated", false),
            content = if (json.isNull("content")) null else json.optString("content", ""),
            base64 = if (json.isNull("base64")) null else json.optString("base64", ""),
        )
    }

    private fun parseEntries(json: JSONObject): List<FsEntry> {
        val arr = json.optJSONArray("entries") ?: return emptyList()
        val out = ArrayList<FsEntry>(arr.length())
        for (i in 0 until arr.length()) {
            val o = arr.optJSONObject(i) ?: continue
            val name = o.optString("name", "")
            val path = o.optString("path", "")
            if (name.isBlank() || path.isBlank()) continue
            val rel = if (o.isNull("rel")) null else o.optString("rel", "").takeIf { it.isNotBlank() }
            out.add(
                FsEntry(
                    name = name,
                    path = path,
                    rel = rel,
                    isDir = o.optBoolean("is_dir", false),
                    size = o.optLong("size", 0L),
                    mtimeSec = o.optLong("mtime", 0L),
                    hidden = o.optBoolean("hidden", false),
                    isPrivate = o.optBoolean("private", false),
                )
            )
        }
        return out
    }

    fun buildBreadcrumbs(path: String, home: String): List<PathCrumb> {
        if (path.isBlank()) return emptyList()
        val cleanHome = home.trimEnd('/')
        val cleanPath = if (path == "/") "/" else path.trimEnd('/')
        if (cleanHome.isNotEmpty() && (cleanPath == cleanHome || cleanPath.startsWith("$cleanHome/"))) {
            val crumbs = mutableListOf(PathCrumb("~", cleanHome))
            val suffix = cleanPath.removePrefix(cleanHome).trimStart('/')
            if (suffix.isNotEmpty()) {
                var acc = cleanHome
                for (seg in suffix.split('/')) {
                    if (seg.isEmpty()) continue
                    acc = "$acc/$seg"
                    crumbs.add(PathCrumb(seg, acc))
                }
            }
            return crumbs
        }
        val crumbs = mutableListOf(PathCrumb("/", "/"))
        val parts = cleanPath.trimStart('/').split('/').filter { it.isNotEmpty() }
        var acc = ""
        for (seg in parts) {
            acc = "$acc/$seg"
            crumbs.add(PathCrumb(seg, acc))
        }
        return crumbs
    }

    fun formatSize(bytes: Long): String {
        if (bytes < 1024L) return "${bytes}B"
        val kb = bytes / 1024.0
        if (kb < 1024.0) return String.format(Locale.US, "%.1fKB", kb)
        val mb = kb / 1024.0
        if (mb < 1024.0) return String.format(Locale.US, "%.1fMB", mb)
        return String.format(Locale.US, "%.2fGB", mb / 1024.0)
    }

    fun formatTime(mtimeSec: Long, nowMs: Long = System.currentTimeMillis()): String {
        if (mtimeSec <= 0L) return ""
        val diffSec = (nowMs / 1000L) - mtimeSec
        return when {
            diffSec < 60L -> "刚刚"
            diffSec < 3600L -> "${diffSec / 60L}分钟前"
            diffSec < 86400L -> "${diffSec / 3600L}小时前"
            diffSec < 86400L * 7L -> "${diffSec / 86400L}天前"
            else -> SimpleDateFormat("MM-dd HH:mm", Locale.US).format(Date(mtimeSec * 1000L))
        }
    }
}
