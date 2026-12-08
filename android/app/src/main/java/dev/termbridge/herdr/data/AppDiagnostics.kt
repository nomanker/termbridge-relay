package dev.termbridge.herdr.data

import android.content.Context
import android.os.Build
import dev.termbridge.herdr.BuildConfig
import org.json.JSONArray
import org.json.JSONObject
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.CopyOnWriteArrayList

data class DiagEntry(
    val timestampMs: Long,
    val level: String,
    val tag: String,
    val message: String,
) {
    fun formatLine(): String {
        val fmt = SimpleDateFormat("HH:mm:ss.SSS", Locale.US)
        return "${fmt.format(Date(timestampMs))} [$level/$tag] $message"
    }

    fun toJson(): JSONObject = JSONObject()
        .put("ts", timestampMs)
        .put("time", SimpleDateFormat("HH:mm:ss.SSS", Locale.US).format(Date(timestampMs)))
        .put("level", level)
        .put("tag", tag)
        .put("msg", message)
}

/**
 * In-memory ring buffer of sanitized app diagnostics (max 300 entries) plus
 * persisted last-crash summary. Strictly never stores secrets, pins, or pane text.
 */
object AppDiagnostics {
    private const val MAX_ENTRIES = 300
    private const val PREFS_NAME = "termbridge_herdr_diag"
    private const val KEY_LAST_CRASH = "last_crash"
    private const val KEY_REMOTE_DIAG_ENABLED = "remote_diag_enabled"

    private val entries = CopyOnWriteArrayList<DiagEntry>()
    private val startedAtMs = System.currentTimeMillis()

    @Volatile private var appContext: Context? = null
    @Volatile private var statusProvider: (() -> JSONObject)? = null
    @Volatile private var crashHandlerInstalled = false

    fun init(context: Context, provider: () -> JSONObject) {
        appContext = context.applicationContext
        statusProvider = provider
        installCrashHandlerOnce()
        info("APP", "initialized v${BuildConfig.VERSION_NAME} (${Build.MANUFACTURER} ${Build.MODEL}, API ${Build.VERSION.SDK_INT})")
    }

    fun isRemoteDiagEnabled(context: Context): Boolean {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return prefs.getBoolean(KEY_REMOTE_DIAG_ENABLED, true)
    }

    fun setRemoteDiagEnabled(context: Context, enabled: Boolean) {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().putBoolean(KEY_REMOTE_DIAG_ENABLED, enabled).apply()
        info("DIAG", "remote diagnostics ${if (enabled) "enabled" else "disabled"}")
    }

    fun info(tag: String, message: String) = record("I", tag, message)
    fun warn(tag: String, message: String) = record("W", tag, message)
    fun error(tag: String, message: String, t: Throwable? = null) {
        val detail = if (t != null) "$message (${t.javaClass.simpleName}: ${t.message})" else message
        record("E", tag, detail)
    }

    private fun record(level: String, tag: String, rawMessage: String) {
        val clean = sanitize(rawMessage).take(400)
        entries.add(DiagEntry(System.currentTimeMillis(), level, tag, clean))
        while (entries.size > MAX_ENTRIES) {
            runCatching { entries.removeAt(0) }
        }
    }

    fun recentEntries(limit: Int = MAX_ENTRIES): List<DiagEntry> {
        val snapshot = entries.toList()
        return if (snapshot.size <= limit) snapshot else snapshot.takeLast(limit)
    }

    fun buildSnapshotJson(limit: Int = 200): JSONObject {
        val lastCrash = appContext?.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            ?.getString(KEY_LAST_CRASH, null)

        val logsArr = JSONArray()
        for (e in recentEntries(limit)) {
            logsArr.put(e.toJson())
        }

        val stateJson = runCatching { statusProvider?.invoke() }.getOrNull() ?: JSONObject()

        return JSONObject()
            .put("ok", true)
            .put("appVersion", BuildConfig.VERSION_NAME)
            .put("versionCode", BuildConfig.VERSION_CODE)
            .put("device", "${Build.MANUFACTURER} ${Build.MODEL}")
            .put("androidSdk", Build.VERSION.SDK_INT)
            .put("uptimeSec", (System.currentTimeMillis() - startedAtMs) / 1000L)
            .put("state", stateJson)
            .put("lastCrash", lastCrash ?: JSONObject.NULL)
            .put("logCount", logsArr.length())
            .put("logs", logsArr)
    }

    fun formatPlainText(limit: Int = 150): String {
        val snap = buildSnapshotJson(limit)
        val sb = StringBuilder()
        sb.appendLine("=== TermBridge Herdr Diagnostics ===")
        sb.appendLine("Version: v${snap.optString("appVersion")} (${snap.optInt("versionCode")})")
        sb.appendLine("Device: ${snap.optString("device")} (API ${snap.optInt("androidSdk")})")
        sb.appendLine("Uptime: ${snap.optLong("uptimeSec")}s")
        sb.appendLine("State: ${snap.optJSONObject("state")}")
        val crash = snap.optString("lastCrash")
        if (crash.isNotBlank() && crash != "null") {
            sb.appendLine("LastCrash: $crash")
        }
        sb.appendLine("--- Logs ---")
        for (e in recentEntries(limit)) {
            sb.appendLine(e.formatLine())
        }
        return sb.toString()
    }

    private fun installCrashHandlerOnce() {
        if (crashHandlerInstalled) return
        crashHandlerInstalled = true
        val prev = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, throwable ->
            runCatching {
                val summary = "${Date()} [${thread.name}] ${throwable.stackTraceToString().take(1800)}"
                appContext?.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                    ?.edit()
                    ?.putString(KEY_LAST_CRASH, sanitize(summary))
                    ?.commit()
            }
            prev?.uncaughtException(thread, throwable)
        }
    }

    internal fun sanitize(input: String): String =
        input
            .replace(Regex("""secret=[^\s&]+""", RegexOption.IGNORE_CASE), "secret=[REDACTED]")
            .replace(Regex("""dtoken=[^\s&]+""", RegexOption.IGNORE_CASE), "dtoken=[REDACTED]")
            .replace(Regex("""Bearer\s+[^\s,;]+""", RegexOption.IGNORE_CASE), "Bearer [REDACTED]")
            .replace(Regex("""pin=[a-fA-F0-9]{16,}""", RegexOption.IGNORE_CASE), "pin=[REDACTED]")
            .replace(Regex("""tb1_[A-Za-z0-9_-]+"""), "tb1_[REDACTED]")
}
