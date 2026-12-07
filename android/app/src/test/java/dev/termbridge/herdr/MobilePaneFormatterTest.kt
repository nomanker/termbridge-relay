package dev.termbridge.herdr

import dev.termbridge.herdr.herdr.MobilePaneFormatter
import dev.termbridge.herdr.herdr.PaneBlock
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class MobilePaneFormatterTest {
    @Test
    fun compactsWideRulesStripsEmptyPromptAndExtractsFooter() {
        val wideRule = "─".repeat(188)
        val raw = listOf(
            "Hello from Agent   ",
            "",
            "",
            "",
            wideRule,
            ">   ",
            wideRule,
            "● [00:10:51] cd /Users/dev && mix test running",
            wideRule,
            "? for shortcuts",
            "auto · Gemini 4 Neon · high · 3 task(s) · /tasks",
        ).joinToString("\n")

        val doc = MobilePaneFormatter.format(raw)
        assertEquals("auto · Gemini 4 Neon · high · 3 task(s) · /tasks", doc.footerHint)
        // Must have a text block and a task item, with no redundant empty `>` prompt or 188-char rule text
        assertTrue(doc.blocks.any { it is PaneBlock.TextGroup && it.text.text.contains("Hello from Agent") })
        assertTrue(doc.blocks.any { it is PaneBlock.TaskItem && it.text.text.contains("mix test running") })
        assertFalse(doc.blocks.any { it is PaneBlock.TextGroup && it.text.text.contains("────") })
        assertFalse(doc.blocks.any { it is PaneBlock.TextGroup && it.text.text.trim() == ">" })
    }
}
