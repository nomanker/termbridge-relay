package dev.termbridge.herdr.herdr

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.style.TextDecoration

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
    private val WEB_URL_REGEX = Regex(
        """https?://[^\s"'`<>()\[\]{}]+"""
    )

    // Must have a file extension (1..12 alphanumeric chars) to avoid matching bare directories
    private val HAS_EXT_REGEX = Regex("""\.[a-zA-Z0-9]{1,12}$""")
    private val LINE_ANCHOR_SUFFIX = Regex("""(?:#L\d+(?:-L?\d+)?|:\d+(?::\d+)?)$""")

    private val LINK_STYLE = TextLinkStyles(
        style = SpanStyle(
            color = Color(0xFF58A6FF),
            textDecoration = TextDecoration.Underline,
        )
    )

    /**
     * Attaches Compose [LinkAnnotation.Clickable] spans to all file paths and
     * HTTP(S) URLs inside an ANSI-parsed [AnnotatedString] while preserving all
     * existing colors and styles.
     */
    fun attachClickableLinks(
        source: AnnotatedString,
        onFileClick: (String) -> Unit,
        onUrlClick: (String) -> Unit,
    ): AnnotatedString {
        val text = source.text
        if (text.isEmpty()) return source

        val fileMatches = FILE_PATH_REGEX.findAll(text).toList()
        val urlMatches = WEB_URL_REGEX.findAll(text).toList()
        if (fileMatches.isEmpty() && urlMatches.isEmpty()) return source

        return buildAnnotatedString {
            append(source)

            for (m in fileMatches) {
                val cleaned = cleanPath(m.value) ?: continue
                // Trim trailing punctuation from clickable range too
                val endOffset = trimRangeEnd(m.value, m.range.first)
                if (endOffset > m.range.first) {
                    addLink(
                        clickable = LinkAnnotation.Clickable(
                            tag = "file",
                            styles = LINK_STYLE,
                            linkInteractionListener = { onFileClick(cleaned) },
                        ),
                        start = m.range.first,
                        end = endOffset,
                    )
                }
            }

            for (m in urlMatches) {
                val endOffset = trimRangeEnd(m.value, m.range.first)
                if (endOffset > m.range.first) {
                    val cleanUrl = text.substring(m.range.first, endOffset)
                    addLink(
                        clickable = LinkAnnotation.Clickable(
                            tag = "url",
                            styles = LINK_STYLE,
                            linkInteractionListener = { onUrlClick(cleanUrl) },
                        ),
                        start = m.range.first,
                        end = endOffset,
                    )
                }
            }
        }
    }

    private fun trimRangeEnd(raw: String, start: Int): Int {
        var len = raw.length
        while (len > 0 && raw[len - 1] in setOf('.', ',', ';', ':', '!', '?', ')', ']', '}', '>', '、', '，', '。', '）', '】')) {
            len--
        }
        return start + len
    }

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
