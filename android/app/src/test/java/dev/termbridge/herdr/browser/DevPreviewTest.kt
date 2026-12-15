package dev.termbridge.herdr.browser

import org.junit.Assert.*
import org.junit.Test
import java.io.DataInputStream
import java.net.Socket
import java.util.concurrent.atomic.AtomicBoolean

class DevPreviewTest {
    @Test fun localUrlsPreserveEncodingAndRejectOtherDestinations() {
        assertEquals("http://localhost:8765/a%2Fb?q=%25#hello", DevUrlPolicy.normalize("http://localhost:8765/a%2Fb?q=%25#hello"))
        assertEquals("http://localhost:3000", DevUrlPolicy.normalize("http://0.0.0.0:3000"))
        assertEquals("dev6:443", DevUrlPolicy.target("[::1]", 443))
        assertEquals("http://localhost:80", DevUrlPolicy.origin("http://localhost/a"))
        for (url in listOf("file:///etc/passwd", "http://localhost.evil:8765", "http://user@localhost:8765", "http://localhost:65536", "http://192.168.1.1", "https://example.com")) {
            assertNull(url, DevUrlPolicy.normalize(url))
        }
    }

    @Test fun socksPreservesHttpUpgradeFramesAndHalfClose() {
        val closed = AtomicBoolean(false)
        LocalDevProxy({ target, listener ->
            assertEquals("dev:8765", target)
            object : DevStream {
                override fun start() = listener.opened()
                override fun send(bytes: ByteArray): Boolean { listener.data(bytes); return true }
                override fun halfClose() = listener.eof()
                override fun close() { closed.set(true) }
            }
        }, { fail(it) }).use { proxy ->
            Socket("127.0.0.1", proxy.port).use { socket ->
                socket.soTimeout = 3000
                val input = DataInputStream(socket.getInputStream())
                val output = socket.getOutputStream()
                output.write(byteArrayOf(5, 1, 0))
                assertEquals(5, input.readUnsignedByte()); assertEquals(0, input.readUnsignedByte())
                val host = "localhost".toByteArray()
                output.write(byteArrayOf(5, 1, 0, 3, host.size.toByte()) + host + byteArrayOf(0x22, 0x3d))
                val result = ByteArray(10).also { input.readFully(it) }
                assertEquals(0, result[1].toInt())
                val request = "GET /ws?q=%2F HTTP/1.1\r\nHost: localhost:8765\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n".toByteArray()
                output.write(request)
                assertArrayEquals(request, ByteArray(request.size).also { input.readFully(it) })
                val frame = byteArrayOf(0x82.toByte(), 5, 0, 0xff.toByte(), 1, 2, 3)
                output.write(frame)
                assertArrayEquals(frame, ByteArray(frame.size).also { input.readFully(it) })
                socket.shutdownOutput()
                assertEquals(-1, input.read())
            }
        }
        assertTrue(closed.get())
    }

    @Test fun socksRejectsNonLoopbackWithoutOpeningRelay() {
        LocalDevProxy({ _, _ -> throw AssertionError("must not connect") }, { fail(it) }).use { proxy ->
            Socket("127.0.0.1", proxy.port).use { socket ->
                socket.soTimeout = 3000
                val input = DataInputStream(socket.getInputStream())
                val output = socket.getOutputStream()
                output.write(byteArrayOf(5, 1, 0))
                input.readUnsignedShort()
                val host = "example.com".toByteArray()
                output.write(byteArrayOf(5, 1, 0, 3, host.size.toByte()) + host + byteArrayOf(0, 80))
                assertEquals(2, ByteArray(10).also { input.readFully(it) }[1].toInt())
            }
        }
    }
}
