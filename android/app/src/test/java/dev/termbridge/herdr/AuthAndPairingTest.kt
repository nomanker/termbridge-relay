package dev.termbridge.herdr

import dev.termbridge.herdr.data.PairingConfig
import dev.termbridge.herdr.protocol.Auth
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AuthAndPairingTest {
    @Test
    fun hmacMatchesStandardVector() {
        // RFC 4231 / standard HMAC-SHA256("key", "The quick brown fox jumps over the lazy dog")
        val mac = Auth.hmacSha256Hex("key", "The quick brown fox jumps over the lazy dog")
        assertEquals(
            "f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8",
            mac,
        )
    }

    @Test
    fun detectsRoomPathCorrectly() {
        val room = "a".repeat(64)
        assertTrue(Auth.isRoomPath("wss://relay.example.com:8001/r/$room"))
        assertFalse(Auth.isRoomPath("wss://relay.example.com:8001"))
        assertFalse(Auth.isRoomPath("wss://relay.example.com:8001/r/short"))
    }

    @Test
    fun parsesPairingUriAndExtractsFromPastedText() {
        val pin = "0123456789abcdef".repeat(4)
        val uri = "配对链接: termbridge://pair?v=1&relay=wss%3A%2F%2Frelay.example.com%3A8001&secret=my-test-secret&pin=$pin&host=herdr-mac1"
        val config = PairingConfig.parsePairingUri(uri)
        assertEquals("wss://relay.example.com:8001", config.relayUrl)
        assertEquals("my-test-secret", config.secret)
        assertEquals(pin, config.tlsPin)
        assertEquals("herdr-mac1", config.preferredHostId)

        val roundTrip = PairingConfig.parsePairingUri(config.toPairingUri())
        assertEquals(config.copy(id = roundTrip.id), roundTrip)
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsBadPinLength() {
        PairingConfig.parsePairingUri(
            "termbridge://pair?v=1&relay=wss://relay.example.com&secret=abc&pin=1234"
        )
    }
}
