package dev.termbridge.herdr.network

import android.annotation.SuppressLint
import dev.termbridge.herdr.protocol.Auth
import okhttp3.OkHttpClient
import java.net.URI
import java.security.SecureRandom
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLContext
import javax.net.ssl.TrustManager
import javax.net.ssl.X509TrustManager

object TlsPinning {
    private val SHA256_HEX = Regex("^[a-fA-F0-9]{64}$")

    fun buildClient(
        relayUrl: String,
        tlsPin: String,
        pingIntervalSeconds: Long = 20L,
    ): OkHttpClient {
        val builder = OkHttpClient.Builder()
            .connectTimeout(10, TimeUnit.SECONDS)
            .readTimeout(0, TimeUnit.MILLISECONDS) // WebSocket stays open indefinitely
            .writeTimeout(15, TimeUnit.SECONDS)
        if (pingIntervalSeconds > 0L) {
            builder.pingInterval(pingIntervalSeconds, TimeUnit.SECONDS)
        }

        val normalizedPin = tlsPin.trim().lowercase()
        val isWss = runCatching { URI(relayUrl.trim()).scheme?.equals("wss", ignoreCase = true) == true }
            .getOrDefault(false)

        if (isWss && normalizedPin.isNotEmpty()) {
            require(SHA256_HEX.matches(normalizedPin)) { "TLS pin must be 64 hex chars" }
            val trustManager = PinnedLeafTrustManager(normalizedPin)
            val sslContext = SSLContext.getInstance("TLS")
            sslContext.init(null, arrayOf<TrustManager>(trustManager), SecureRandom())
            builder.sslSocketFactory(sslContext.socketFactory, trustManager)
            builder.hostnameVerifier { _, session ->
                val peerCert = session.peerCertificates.firstOrNull() as? X509Certificate
                    ?: return@hostnameVerifier false
                val actualPin = Auth.sha256Hex(peerCert.encoded)
                Auth.constantTimeEqualsHex(actualPin, normalizedPin)
            }
        }

        return builder.build()
    }

    @SuppressLint("CustomX509TrustManager")
    private class PinnedLeafTrustManager(
        private val expectedPinHex: String,
    ) : X509TrustManager {
        override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) {
            throw CertificateException("Client certificates are not verified here")
        }

        override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
            val leaf = chain?.firstOrNull()
                ?: throw CertificateException("Server presented an empty certificate chain")
            val actual = Auth.sha256Hex(leaf.encoded)
            if (!Auth.constantTimeEqualsHex(actual, expectedPinHex)) {
                throw CertificateException(
                    "TLS fingerprint mismatch: expected $expectedPinHex, got $actual"
                )
            }
        }

        override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
    }
}
