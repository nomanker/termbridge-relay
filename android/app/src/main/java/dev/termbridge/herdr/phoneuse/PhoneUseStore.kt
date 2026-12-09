package dev.termbridge.herdr.phoneuse

import android.content.Context

/**
 * Persists user opt-in state for remote Phone Use (Accessibility AX-tree control
 * over the encrypted Relay reverse channel). Strictly disabled by default.
 */
object PhoneUseStore {
    private const val PREFS_NAME = "termbridge_herdr_phone_use"
    private const val KEY_ENABLED = "enabled"

    fun isEnabled(context: Context): Boolean {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return prefs.getBoolean(KEY_ENABLED, false)
    }

    fun setEnabled(context: Context, enabled: Boolean) {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().putBoolean(KEY_ENABLED, enabled).apply()
    }
}
