package dev.termbridge.herdr.fs

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class FsModelsTest {
    @Test
    fun parseListAndBreadcrumbs() {
        val json = JSONObject()
            .put("ok", true)
            .put("path", "/Users/dev/workspace/termbridge-relay")
            .put("home", "/Users/dev")
            .put("parent", "/Users/dev/workspace")
            .put("total", 2)
            .put("truncated", false)
            .put(
                "shortcuts",
                JSONArray().put(JSONObject().put("name", "主目录").put("path", "/Users/dev")),
            )
            .put(
                "entries",
                JSONArray()
                    .put(
                        JSONObject()
                            .put("name", "android")
                            .put("path", "/Users/dev/workspace/termbridge-relay/android")
                            .put("is_dir", true)
                            .put("size", 0)
                            .put("mtime", 1734000000L)
                            .put("hidden", false)
                            .put("private", false),
                    )
                    .put(
                        JSONObject()
                            .put("name", "README.md")
                            .put("path", "/Users/dev/workspace/termbridge-relay/README.md")
                            .put("is_dir", false)
                            .put("size", 2048)
                            .put("mtime", 1734000000L)
                            .put("hidden", false)
                            .put("private", false),
                    ),
            )

        val res = FsParser.parseList(json)
        assertEquals(2, res.entries.size)
        assertTrue(res.entries[0].isDir)
        assertFalse(res.entries[1].isDir)
        assertEquals("2.0KB", FsParser.formatSize(res.entries[1].size))

        val crumbs = FsParser.buildBreadcrumbs(res.path, res.home)
        assertEquals(listOf("~", "workspace", "termbridge-relay"), crumbs.map { it.label })
        assertEquals("/Users/dev/workspace", crumbs[1].path)
    }

    @Test
    fun parsePreviewTextAndBinary() {
        val text = FsParser.parsePreview(
            JSONObject()
                .put("ok", true)
                .put("kind", "text")
                .put("path", "/tmp/a.kt")
                .put("name", "a.kt")
                .put("ext", ".kt")
                .put("size", 12)
                .put("mtime", 100L)
                .put("mime", "text/plain")
                .put("truncated", false)
                .put("content", "fun main() {}")
        )
        assertEquals("text", text.kind)
        assertEquals("fun main() {}", text.content)
        assertFalse(text.truncated)
    }
}
