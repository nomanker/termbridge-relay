package dev.termbridge.herdr

import dev.termbridge.herdr.herdr.FilePathDetector
import org.junit.Assert.assertEquals
import org.junit.Test

class FilePathDetectorTest {
    @Test
    fun detectsAndDeduplicatesMacFilePathsNewestFirst() {
        val text = """
            已读取图片（/Users/nomanker/.termbridge/uploads/herdr/img-1.jpg）。
            查看日志 file:///Users/nomanker/workspace/demo/report.pdf#L10-L20
            旧路径 /Users/nomanker/.termbridge/uploads/herdr/img-1.jpg
            忽略目录 /Users/nomanker/workspace/termbridge-relay/
            最新产物 ~/workspace/termbridge-relay/dist/TermBridge-Herdr-android.apk,
        """.trimIndent()

        val files = FilePathDetector.detect(text)
        assertEquals(3, files.size)
        assertEquals("~/workspace/termbridge-relay/dist/TermBridge-Herdr-android.apk", files[0].remotePath)
        assertEquals("TermBridge-Herdr-android.apk", files[0].fileName)
        assertEquals("/Users/nomanker/.termbridge/uploads/herdr/img-1.jpg", files[1].remotePath)
        assertEquals("/Users/nomanker/workspace/demo/report.pdf", files[2].remotePath)
    }
}
