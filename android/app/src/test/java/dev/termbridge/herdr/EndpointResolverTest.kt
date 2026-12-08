package dev.termbridge.herdr

import dev.termbridge.herdr.data.PairingConfig
import dev.termbridge.herdr.network.EndpointResolver
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class EndpointResolverTest {

    @Test
    fun resolvesJsonIpAndPreservesRoomPath() {
        val room = "a".repeat(64)
        val url = EndpointResolver.resolveFromBody(
            """{"ip":"198.51.100.42","port":8001}""",
            "wss://{ip}:8001/r/$room",
        )
        assertEquals("wss://198.51.100.42:8001/r/$room", url)
    }

    @Test
    fun resolvesNestedDataIpAndPlainTextAndFullWsUrl() {
        assertEquals(
            "wss://203.0.113.9:8001",
            EndpointResolver.resolveFromBody(
                """{"ok":true,"data":{"ip":"203.0.113.9"}}""",
                "wss://placeholder:8001",
            ),
        )
        assertEquals(
            "ws://203.0.113.9:8001",
            EndpointResolver.resolveFromBody("203.0.113.9\n", "ws://{host}:8001"),
        )
        val room = "b".repeat(64)
        assertEquals(
            "ws://203.0.113.9:9443/r/$room",
            EndpointResolver.resolveFromBody(
                """{"relay_url":"ws://203.0.113.9:9443"}""",
                "ws://{ip}:8001/r/$room",
            ),
        )
    }

    @Test
    fun pairingUriRoundTripsDynamicProfileAndDiscoveryParams() {
        val original = PairingConfig(
            profileName = "公司内网",
            relayUrl = "wss://{ip}:8001",
            discoveryUrl = "https://resolver.example.invalid/api/v1/resolve/node-a",
            discoveryToken = "read_tok_example_123",
            secret = "my-room-secret",
            tlsPin = "a".repeat(64),
        )
        val uri = original.toPairingUri()
        val parsed = PairingConfig.parsePairingUri(uri)

        assertTrue(parsed.usesDynamicDiscovery)
        assertEquals("公司内网", parsed.profileName)
        assertEquals("wss://{ip}:8001", parsed.relayUrl)
        assertEquals("https://resolver.example.invalid/api/v1/resolve/node-a", parsed.discoveryUrl)
        assertEquals("read_tok_example_123", parsed.discoveryToken)
        assertEquals("my-room-secret", parsed.secret)
        assertEquals("a".repeat(64), parsed.tlsPin)
    }

    @Test
    fun extractsReleaseTagFromGitHubRedirectUrl() {
        assertEquals(
            "v0.10.1",
            dev.termbridge.herdr.data.AppUpdater.extractTagFromReleaseUrl(
                "https://github.com/nomanker/termbridge-relay/releases/tag/v0.10.1"
            ),
        )
        assertEquals(
            "v0.10.1",
            dev.termbridge.herdr.data.AppUpdater.extractTagFromReleaseUrl(
                "https://github.com/nomanker/termbridge-relay/releases/tag/v0.10.1?foo=1"
            ),
        )
    }
}
