package dev.termbridge.herdr

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import dev.termbridge.herdr.herdr.AnsiParser
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class AnsiParserTest {
    @Test
    fun parsesBasicAndTrueColorSgrAndStripsOsc() {
        val raw = "\u001B]0;Window Title\u0007\u001B[1;32mOK\u001B[0m \u001B[38;2;255;128;0mOrange\u001B[0m"
        val parsed = AnsiParser.parse(raw)
        assertEquals("OK Orange", parsed.text)
        assertTrue(parsed.spanStyles.any { it.item.fontWeight == FontWeight.Bold })
        assertTrue(parsed.spanStyles.any { it.item.color == Color(255, 128, 0) })
    }

    @Test
    fun trimsTrailingBlankLines() {
        val raw = "line1\nline2\n   \n\u001B[0m\n"
        assertEquals("line1\nline2", AnsiParser.trimTrailingBlankLines(raw))
    }
}
