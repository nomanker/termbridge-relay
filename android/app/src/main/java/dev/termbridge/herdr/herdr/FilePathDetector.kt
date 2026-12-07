package dev.termbridge.herdr.herdr

data class DetectedFile(
    val remotePath: String,
    val fileName: String,
    val shortDir: String,
)

/**
 * Extracts downloadable file paths/links (e.g. `file:///Users/...`, `/Users/...`,
 * `~/workspace/...`, `/tmp/...`) from Herdr pane text, ordered most-recent first.
 */
object FilePathDetector {
    private val FILE_PATH_REGEX = Regex(
        """(?:file://)?(?:~/|/(?:Users|tmp|var|opt|Applications|Library)/)[^\s"'`<>()\[\]{}]+"""
    )

    // Must have a file extension (1..12 alphanumeric chars) to avoid matching bare directories
    private val HAS_EXT_REGEX = Regex("""\.[a-zA-Z0-9]{1,12}$""")
    private val LINE_ANCHOR_SUFFIX = Regex("""(?:#L\d+(?:-L?\d+)?|:\d+(?::\d+)?)$""")

    fun detect(rawAnsiOrText: String, maxResults: Int = 30): List<DetectedFile> {
        val plain = AnsiParser.stripAnsi(rawAnsiOrText)
        val matches = FILE_PATH_REGEX.findAll(plain).toList()
        if (matches.isEmpty()) return emptyList()

        val seen = LinkedHashSet<String>()
        val result = mutableListOf<DetectedFile>()

        // Walk backwards so most recently printed files appear at the top of the download sheet
        for (i in matches.lastIndex downTo 0) {
            val cleaned = cleanPath(matches[i].value) ?: continue
            if (!seen.add(cleaned)) continue

            val fileName = cleaned.substringAfterLast('/')
            val parent = cleaned.substringBeforeLast('/', "")
            val parts = parent.split('/').filter { it.isNotEmpty() }
            val shortDir = if (parts.size <= 2) parent else "…/${parts.takeLast(2).joinToString("/")}"

            result.add(
                DetectedFile(
                    remotePath = cleaned,
                    fileName = fileName,
                    shortDir = shortDir,
                )
            )
            if (result.size >= maxResults) break
        }

        return result
    }

    private fun cleanPath(raw: String): String? {
        var s = raw.trim()
        if (s.startsWith("file://")) {
            s = s.removePrefix("file://")
        }
        // Strip trailing punctuation often glued to paths in prose/markdown
        s = s.trimEnd('.', ',', ';', ':', '!', '?', ')', ']', '}', '>', '、', '，', '。', '）', '】')
        s = LINE_ANCHOR_SUFFIX.replace(s, "")
        s = s.trimEnd('/')
        if (s.length < 4) return null
        val fileName = s.substringAfterLast('/')
        if (fileName.isBlank() || !HAS_EXT_REGEX.containsMatchIn(fileName)) return null
        if (fileName.endsWith(".sock", ignoreCase = true)) return null
        return s
    }
}
