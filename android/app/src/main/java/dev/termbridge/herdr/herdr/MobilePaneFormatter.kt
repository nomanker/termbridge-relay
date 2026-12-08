package dev.termbridge.herdr.herdr

import androidx.compose.ui.text.AnnotatedString

sealed class PaneBlock {
    data object Divider : PaneBlock()
    data class TaskItem(val text: AnnotatedString) : PaneBlock()
    data class TextGroup(val text: AnnotatedString) : PaneBlock()
}

data class MobilePaneDocument(
    val blocks: List<PaneBlock>,
    val footerHint: String? = null,
)

/**
 * Adapts wide desktop Herdr ANSI screens (e.g. 180+ cols) into a clean,
 * mobile-readable layout without modifying the remote desktop pane size:
 * - Converts wide repeated box-drawing rules (`────...`) into single native dividers
 *   instead of wrapping 4-5 ugly lines on narrow phone screens.
 * - Trims trailing padding spaces and collapses excessive blank lines.
 * - Hides the redundant empty bottom desktop composer box (`─── / > / ───`) since
 *   Android provides a native bottom input composer.
 * - Extracts bottom shortcut/model status hints into a compact single-line pill.
 */
object MobilePaneFormatter {
    private val HORIZONTAL_RULE = Regex("""^[\s┌┐└┘├┤┬┴┼╭╮╰╯]*[─━═╌┄┈\-_=]{8,}[\s┌┐└┘├┤┬┴┼╭╮╰╯]*$""")
    private val EMPTY_PROMPT_LINE = Regex("""^\s*[>›❯]\s*$""")
    private val SHORTCUT_HINT = Regex("""^\s*\?\s+for shortcuts\b.*$""", RegexOption.IGNORE_CASE)
    private val MODEL_FOOTER = Regex(
        """^\s*(?:auto\s*·|gpt-[\w.-]+\b|claude[\w.-]*\b|ctx\s+[█▓▒░·]|esc to (?:cancel|interrupt)\b|press up to edit queued messages\b).*$""",
        RegexOption.IGNORE_CASE,
    )
    private val RUNNING_TASK_LINE = Regex("""^\s*[●○◉⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]\s+\[\d{2}:\d{2}:\d{2}\]\s+.+""")

    fun format(rawAnsi: String): MobilePaneDocument {
        val rawLines = rawAnsi.replace("\r\n", "\n").replace("\r", "").split('\n')
        val cleaned = rawLines.map { line ->
            val trimmedRight = trimTrailingSpacesPreservingAnsi(line)
            val plain = AnsiParser.stripAnsi(trimmedRight)
            trimmedRight to plain
        }.toMutableList()

        // Trim trailing blank lines first
        while (cleaned.isNotEmpty() && cleaned.last().second.isBlank()) {
            cleaned.removeAt(cleaned.lastIndex)
        }

        // Extract bottom footer hints (`? for shortcuts`, `auto · Gemini ...`) into a compact status string
        val footerParts = mutableListOf<String>()
        var footerScan = 0
        while (cleaned.isNotEmpty() && footerScan < 4) {
            val plain = cleaned.last().second.trim()
            when {
                plain.isEmpty() -> {
                    cleaned.removeAt(cleaned.lastIndex)
                }
                SHORTCUT_HINT.matches(plain) -> {
                    cleaned.removeAt(cleaned.lastIndex)
                    footerScan++
                }
                MODEL_FOOTER.matches(plain) -> {
                    footerParts.add(0, plain)
                    cleaned.removeAt(cleaned.lastIndex)
                    footerScan++
                }
                else -> break
            }
        }

        // Remove redundant empty desktop prompt box near the bottom (e.g. `───`, `>`, `───`)
        stripEmptyBottomPromptBox(cleaned)

        // Trim leading/trailing dividers & blank lines left over after stripping chrome
        while (cleaned.isNotEmpty() &&
            (cleaned.last().second.isBlank() || HORIZONTAL_RULE.matches(cleaned.last().second))
        ) {
            cleaned.removeAt(cleaned.lastIndex)
        }

        val blocks = mutableListOf<PaneBlock>()
        val textBuffer = mutableListOf<String>()
        var consecutiveBlanks = 0

        fun flushTextBuffer() {
            while (textBuffer.isNotEmpty() && AnsiParser.stripAnsi(textBuffer.first()).isBlank()) {
                textBuffer.removeAt(0)
            }
            while (textBuffer.isNotEmpty() && AnsiParser.stripAnsi(textBuffer.last()).isBlank()) {
                textBuffer.removeAt(textBuffer.lastIndex)
            }
            if (textBuffer.isNotEmpty()) {
                blocks.add(PaneBlock.TextGroup(AnsiParser.parse(textBuffer.joinToString("\n"))))
                textBuffer.clear()
            }
        }

        for ((ansiLine, plain) in cleaned) {
            when {
                plain.isBlank() -> {
                    consecutiveBlanks++
                    if (consecutiveBlanks == 1 && textBuffer.isNotEmpty()) {
                        textBuffer.add("")
                    }
                }

                HORIZONTAL_RULE.matches(plain) -> {
                    consecutiveBlanks = 0
                    flushTextBuffer()
                    if (blocks.isNotEmpty() && blocks.last() !is PaneBlock.Divider) {
                        blocks.add(PaneBlock.Divider)
                    }
                }

                RUNNING_TASK_LINE.matches(plain) -> {
                    consecutiveBlanks = 0
                    flushTextBuffer()
                    blocks.add(PaneBlock.TaskItem(AnsiParser.parse(ansiLine.trimStart())))
                }

                else -> {
                    consecutiveBlanks = 0
                    textBuffer.add(ansiLine)
                }
            }
        }
        flushTextBuffer()

        while (blocks.isNotEmpty() && blocks.last() is PaneBlock.Divider) {
            blocks.removeAt(blocks.lastIndex)
        }

        return MobilePaneDocument(
            blocks = blocks,
            footerHint = footerParts
                .joinToString(" · ")
                .replace(Regex("""\s{2,}"""), " · ")
                .ifBlank { null },
        )
    }

    private fun stripEmptyBottomPromptBox(lines: MutableList<Pair<String, String>>) {
        val searchStart = maxOf(0, lines.size - 16)
        var promptIdx = -1
        for (i in lines.lastIndex downTo searchStart) {
            if (EMPTY_PROMPT_LINE.matches(lines[i].second)) {
                promptIdx = i
                break
            }
        }
        if (promptIdx < 0) return

        // Check if bordered by horizontal rules around the empty prompt
        var startIdx = promptIdx
        var i = promptIdx - 1
        while (i >= 0 && lines[i].second.isBlank()) i--
        if (i >= 0 && HORIZONTAL_RULE.matches(lines[i].second)) {
            startIdx = i
        }

        var endIdx = promptIdx
        var j = promptIdx + 1
        while (j < lines.size && lines[j].second.isBlank()) j++
        if (j < lines.size && HORIZONTAL_RULE.matches(lines[j].second)) {
            endIdx = j
        }

        if (startIdx < promptIdx || endIdx > promptIdx) {
            lines.subList(startIdx, endIdx + 1).clear()
        }
    }

    internal fun trimTrailingSpacesPreservingAnsi(line: String): String {
        // Trim trailing whitespace while keeping any trailing ANSI reset intact
        var end = line.length
        while (end > 0 && (line[end - 1] == ' ' || line[end - 1] == '\t')) {
            end--
        }
        return line.substring(0, end)
    }
}
