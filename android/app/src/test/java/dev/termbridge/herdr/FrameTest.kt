package dev.termbridge.herdr

import dev.termbridge.herdr.protocol.Frame
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class FrameTest {
    @Test
    fun controlFrameRoundTrip() {
        val original = mapOf(
            "t" to "hello",
            "role" to "client",
            "hostId" to "herdr-mac-01",
            "wantsHosts" to true,
            "count" to 42L,
            "items" to listOf("a", "b"),
        )
        val encoded = Frame.encodeControl(original)
        assertEquals(Frame.CONTROL, encoded[0])

        val decoded = Frame.decode(encoded)
        assertTrue(decoded is Frame.Decoded.Control)
        val map = (decoded as Frame.Decoded.Control).message
        assertEquals("hello", map["t"])
        assertEquals("herdr-mac-01", map["hostId"])
        assertEquals(true, map["wantsHosts"])
        assertEquals(42L, map["count"])
        assertEquals(listOf("a", "b"), map["items"])
    }

    @Test
    fun streamFramesRoundTrip() {
        val open = Frame.decode(Frame.encodeStreamOpen(7, "herdr"))
        assertEquals(Frame.Decoded.StreamOpen(7, "herdr"), open)

        val openOk = Frame.decode(Frame.encodeStreamOpenOk(7))
        assertEquals(Frame.Decoded.StreamOpenOk(7), openOk)

        val payload = "{\"id\":\"m1\",\"method\":\"session.snapshot\",\"params\":{}}\n".toByteArray()
        val data = Frame.decode(Frame.encodeStreamData(7, payload))
        assertTrue(data is Frame.Decoded.StreamData)
        assertEquals(7, (data as Frame.Decoded.StreamData).streamId)
        assertArrayEquals(payload, data.data)

        val halfClose = Frame.decode(Frame.encodeStreamHalfClose(7))
        assertEquals(Frame.Decoded.StreamHalfClose(7), halfClose)

        val close = Frame.decode(Frame.encodeStreamClose(7))
        assertEquals(Frame.Decoded.StreamClose(7), close)

        val err = Frame.decode(Frame.encodeStreamError(7, "enoent"))
        assertEquals(Frame.Decoded.StreamError(7, "enoent"), err)
    }
}
