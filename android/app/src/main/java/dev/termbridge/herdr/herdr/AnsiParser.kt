package dev.termbridge.herdr.herdr

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration

/**
 * Converts Herdr ANSI terminal output (`format: "ansi"`) into a Jetpack Compose
 * [AnnotatedString] with full 16-color, 256-color, and 24-bit TrueColor SGR support,
 * while stripping non-SGR control sequences (CSI/OSC/DCS) cleanly.
 */
object AnsiParser {
    val DefaultForeground = Color(0xFFE6EDF3)
    val DefaultBackground = Color(0xFF0D1117)

    private val STANDARD_16 = arrayOf(
        Color(0xFF484F58), // 0 black (brightened slightly for dark bg legibility)
        Color(0xFFFF7B72), // 1 red
        Color(0xFF3FB950), // 2 green
        Color(0xFFD29922), // 3 yellow
        Color(0xFF58A6FF), // 4 blue
        Color(0xFFBC8CFF), // 5 magenta
        Color(0xFF39C5CF), // 6 cyan
        Color(0xFFB1BAC4), // 7 white
        Color(0xFF6E7681), // 8 bright black
        Color(0xFFFFA198), // 9 bright red
        Color(0xFF56D364), // 10 bright green
        Color(0xFFE3B341), // 11 bright yellow
        Color(0xFF79C0FF), // 12 bright blue
        Color(0xFFD2A8FF), // 13 bright magenta
        Color(0xFF56D4DD), // 14 bright cyan
        Color(0xFFF0F6FC), // 15 bright white
    )

    private data class SgrState(
        var fg: Color? = null,
        var bg: Color? = null,
        var bold: Boolean = false,
        var dim: Boolean = false,
        var italic: Boolean = false,
        var underline: Boolean = false,
        var strikethrough: Boolean = false,
        var inverse: Boolean = false,
    ) {
        fun reset() {
            fg = null
            bg = null
            bold = false
            dim = false
            italic = false
            underline = false
            strikethrough = false
            inverse = false
        }

        fun toSpanStyle(): SpanStyle? {
            if (fg == null && bg == null && !bold && !dim && !italic && !underline && !strikethrough && !inverse) {
                return null
            }
            var resolvedFg = fg
            var resolvedBg = bg
            if (inverse) {
                val origFg = resolvedFg ?: DefaultForeground
                val origBg = resolvedBg ?: DefaultBackground
                resolvedFg = origBg
                resolvedBg = origFg
            }
            if (dim) {
                resolvedFg = (resolvedFg ?: DefaultForeground).copy(alpha = 0.62f)
            }
            val decoration = when {
                underline && strikethrough -> TextDecoration.combine(
                    listOf(TextDecoration.Underline, TextDecoration.LineThrough)
                )
                underline -> TextDecoration.Underline
                strikethrough -> TextDecoration.LineThrough
                else -> null
            }
            return SpanStyle(
                color = resolvedFg ?: Color.Unspecified,
                background = resolvedBg ?: Color.Unspecified,
                fontWeight = if (bold) FontWeight.Bold else null,
                fontStyle = if (italic) FontStyle.Italic else null,
                textDecoration = decoration,
            )
        }
    }

    fun parse(input: String): AnnotatedString {
        if (input.isEmpty()) return AnnotatedString("")
        val builder = AnnotatedString.Builder(input.length)
        val state = SgrState()
        val chunk = StringBuilder()

        fun flush() {
            if (chunk.isEmpty()) return
            val style = state.toSpanStyle()
            if (style != null) {
                val start = builder.length
                builder.append(chunk)
                builder.addStyle(style, start, builder.length)
            } else {
                builder.append(chunk)
            }
            chunk.setLength(0)
        }

        var i = 0
        val n = input.length
        while (i < n) {
            val c = input[i]
            if (c == '\u001B' && i + 1 < n) {
                val next = input[i + 1]
                when (next) {
                    '[' -> {
                        // CSI sequence: ESC [ <params> <final byte 0x40..0x7E>
                        var j = i + 2
                        while (j < n && input[j].code !in 0x40..0x7E) j++
                        if (j < n) {
                            val finalChar = input[j]
                            if (finalChar == 'm') {
                                flush()
                                applySgr(state, input.substring(i + 2, j))
                            }
                            i = j + 1
                            continue
                        }
                    }
                    ']' -> {
                        // OSC sequence: terminated by BEL (\u0007) or ST (ESC \)
                        var j = i + 2
                        while (j < n) {
                            if (input[j] == '\u0007') {
                                j++
                                break
                            }
                            if (input[j] == '\u001B' && j + 1 < n && input[j + 1] == '\\') {
                                j += 2
                                break
                            }
                            j++
                        }
                        i = j
                        continue
                    }
                    '(', ')', '*', '+' -> {
                        i = minOf(n, i + 3)
                        continue
                    }
                    else -> {
                        i = minOf(n, i + 2)
                        continue
                    }
                }
            }
            if (c != '\r') {
                chunk.append(c)
            }
            i++
        }
        flush()
        return builder.toAnnotatedString()
    }

    /**
     * Trims trailing blank lines from a terminal visible screen so the mobile
     * viewport stays compact and focused on actual output.
     */
    fun trimTrailingBlankLines(raw: String): String {
        val lines = raw.replace("\r\n", "\n").replace("\r", "").split('\n')
        var end = lines.size
        while (end > 1 && stripAnsi(lines[end - 1]).isBlank()) {
            end--
        }
        return lines.subList(0, end).joinToString("\n")
    }

    fun stripAnsi(input: String): String = parse(input).text

    private fun applySgr(state: SgrState, paramsRaw: String) {
        if (paramsRaw.isEmpty()) {
            state.reset()
            return
        }
        val params = paramsRaw.split(';', ':').map { it.toIntOrNull() ?: 0 }
        var idx = 0
        while (idx < params.size) {
            when (val code = params[idx]) {
                0 -> state.reset()
                1 -> state.bold = true
                2 -> state.dim = true
                3 -> state.italic = true
                4 -> state.underline = true
                7 -> state.inverse = true
                9 -> state.strikethrough = true
                21, 22 -> {
                    state.bold = false
                    state.dim = false
                }
                23 -> state.italic = false
                24 -> state.underline = false
                27 -> state.inverse = false
                29 -> state.strikethrough = false
                in 30..37 -> state.fg = STANDARD_16[code - 30]
                39 -> state.fg = null
                in 40..47 -> state.bg = STANDARD_16[code - 40]
                49 -> state.bg = null
                in 90..97 -> state.fg = STANDARD_16[8 + (code - 90)]
                in 100..107 -> state.bg = STANDARD_16[8 + (code - 100)]
                38, 48 -> {
                    val isFg = code == 38
                    val mode = params.getOrNull(idx + 1)
                    when (mode) {
                        5 -> {
                            val colorIdx = params.getOrNull(idx + 2)
                            if (colorIdx != null) {
                                val resolved = xterm256Color(colorIdx)
                                if (isFg) state.fg = resolved else state.bg = resolved
                            }
                            idx += 2
                        }
                        2 -> {
                            val r = params.getOrNull(idx + 2)?.coerceIn(0, 255) ?: 0
                            val g = params.getOrNull(idx + 3)?.coerceIn(0, 255) ?: 0
                            val b = params.getOrNull(idx + 4)?.coerceIn(0, 255) ?: 0
                            val resolved = Color(r, g, b)
                            if (isFg) state.fg = resolved else state.bg = resolved
                            idx += 4
                        }
                    }
                }
            }
            idx++
        }
    }

    internal fun xterm256Color(index: Int): Color {
        val n = index.coerceIn(0, 255)
        if (n < 16) return STANDARD_16[n]
        if (n in 16..231) {
            val cube = n - 16
            val r = cube / 36
            val g = (cube % 36) / 6
            val b = cube % 6
            val levels = intArrayOf(0, 95, 135, 175, 215, 255)
            return Color(levels[r], levels[g], levels[b])
        }
        val gray = 8 + (n - 232) * 10
        return Color(gray, gray, gray)
    }
}
