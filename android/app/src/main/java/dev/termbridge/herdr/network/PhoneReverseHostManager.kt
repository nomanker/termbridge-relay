package dev.termbridge.herdr.network

import android.content.Context
import dev.termbridge.herdr.data.AppDiagnostics
import dev.termbridge.herdr.data.PairingStore
import dev.termbridge.herdr.phoneuse.PhoneUseStore

/**
 * Process-wide owner of the phone's outbound reverse host WebSocket so
 * `diag` and `phone-use` share one encrypted connection that survives
 * `MainActivity` backgrounding while [dev.termbridge.herdr.phoneuse.PhoneRemoteControlService]
 * is active.
 */
object PhoneReverseHostManager {
    private val client = PhoneDiagHostClient()

    val hostId: String
        get() = client.hostId

    fun isConnected(): Boolean = client.isConnected()

    fun syncFromStore(context: Context) {
        val appCtx = context.applicationContext
        val cfg = PairingStore(appCtx).loadStore().activeProfile
        val allowDiag = AppDiagnostics.isRemoteDiagEnabled(appCtx)
        val allowPhoneUse = PhoneUseStore.isEnabled(appCtx)
        client.configure(appCtx, cfg, allowDiag = allowDiag, allowPhoneUse = allowPhoneUse)
    }

    fun ensureConnectedNow() {
        client.ensureConnectedNow()
    }

    fun stop() {
        client.stop()
    }
}
