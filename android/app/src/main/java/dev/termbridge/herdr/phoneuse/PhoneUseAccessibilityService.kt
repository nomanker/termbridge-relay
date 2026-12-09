package dev.termbridge.herdr.phoneuse

import android.accessibilityservice.AccessibilityService
import android.app.DownloadManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import dev.termbridge.herdr.data.AppDiagnostics
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

/**
 * AccessibilityService providing fast, zero-screenshot AX-tree observation and
 * semantic UI actions for remote `phone-use` calls over the encrypted Relay tunnel.
 */
class PhoneUseAccessibilityService : AccessibilityService() {
    companion object {
        private val activeRef = AtomicReference<PhoneUseAccessibilityService?>(null)

        fun isRunning(): Boolean = activeRef.get() != null

        fun isAccessibilitySettingEnabled(context: Context): Boolean {
            if (isRunning()) return true
            val enabled = runCatching {
                Settings.Secure.getString(
                    context.contentResolver,
                    Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
                )
            }.getOrNull().orEmpty()
            val expected = "${context.packageName}/${PhoneUseAccessibilityService::class.java.name}"
            val shortExpected = "${context.packageName}/.phoneuse.PhoneUseAccessibilityService"
            return enabled.split(':').any { it.equals(expected, ignoreCase = true) || it.equals(shortExpected, ignoreCase = true) }
        }

        fun execute(context: Context, request: JSONObject): JSONObject {
            if (!PhoneUseStore.isEnabled(context)) {
                return error("Remote Phone Use is turned off in TermBridge Herdr settings.")
            }
            val service = activeRef.get()
                ?: return error("Android Accessibility Service is not enabled. Enable 'TermBridge 远程操控' in system Accessibility settings.")
            return service.handleRequest(request)
        }

        fun acted(applied: Boolean): JSONObject =
            if (applied) {
                JSONObject().put("ok", true).put("next", "observe")
            } else {
                error("Android declined the action. Observe the current window.")
            }

        fun error(message: String): JSONObject =
            JSONObject().put("ok", false).put("error", message)
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val ui = PhoneUseUiSnapshot()
    private val visual by lazy { PhoneUseVisualActions(this, ui) }

    override fun onServiceConnected() {
        super.onServiceConnected()
        activeRef.set(this)
        AppDiagnostics.info("PHONE_USE", "AccessibilityService connected")
        if (PhoneUseStore.isEnabled(this)) {
            PhoneRemoteControlService.sync(this)
        }
    }

    override fun onUnbind(intent: Intent?): Boolean {
        activeRef.compareAndSet(this, null)
        ui.clear()
        visual.invalidate()
        AppDiagnostics.info("PHONE_USE", "AccessibilityService unbound")
        PhoneRemoteControlService.sync(this)
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        activeRef.compareAndSet(this, null)
        ui.clear()
        visual.close()
        super.onDestroy()
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event?.eventType == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) {
            ui.clear()
            visual.invalidate()
        }
    }

    override fun onInterrupt() {
        ui.clear()
        visual.invalidate()
    }

    internal fun targetRoot(): AccessibilityNodeInfo? {
        val active = rootInActiveWindow
        if (active != null) return active
        for (window in windows) {
            if (window.type == AccessibilityWindowInfo.TYPE_APPLICATION && (window.isFocused || window.isActive)) {
                val root = window.root
                if (root != null) return root
            }
        }
        return null
    }

    private fun handleRequest(request: JSONObject): JSONObject {
        val action = request.optString("action", "")
        if (action.isBlank()) return error("Missing action field")
        val wantObserve = request.optBoolean("observe", false)
        val settleMs = request.optLong("settle_ms", 260L).coerceIn(50L, 2000L)

        val resultFuture = CompletableFuture<JSONObject>()
        mainHandler.post {
            try {
                dispatchOnMain(action, request, resultFuture)
            } catch (e: Exception) {
                resultFuture.complete(error(e.message ?: e.javaClass.simpleName))
            }
        }

        val timeoutSec = if (action == "observe" || action == "screenshot") 9L else 7L
        val first = try {
            resultFuture.get(timeoutSec, TimeUnit.SECONDS)
        } catch (e: Exception) {
            return error("Android is still updating the window (${e.javaClass.simpleName}). Observe again.")
        }

        if (wantObserve && first.optBoolean("ok", false) && action !in setOf("observe", "apps", "read_text", "status")) {
            runCatching { Thread.sleep(settleMs) }
            val obsFuture = CompletableFuture<JSONObject>()
            mainHandler.post {
                try {
                    val metrics = resources.displayMetrics
                    obsFuture.complete(ui.observe(targetRoot(), metrics.widthPixels, metrics.heightPixels))
                } catch (e: Exception) {
                    obsFuture.complete(error(e.message ?: e.javaClass.simpleName))
                }
            }
            val obs = runCatching { obsFuture.get(7L, TimeUnit.SECONDS) }.getOrNull()
            if (obs != null && obs.optBoolean("ok", false)) {
                first.put("observation", obs)
            }
        }
        return first
    }

    private fun dispatchOnMain(action: String, request: JSONObject, reply: CompletableFuture<JSONObject>) {
        when (action) {
            "status" -> {
                val root = targetRoot()
                val metrics = resources.displayMetrics
                reply.complete(
                    JSONObject()
                        .put("ok", true)
                        .put("enabled", PhoneUseStore.isEnabled(this))
                        .put("accessibility_running", true)
                        .put("accessibility_setting_enabled", true)
                        .put("device", "${android.os.Build.MANUFACTURER} ${android.os.Build.MODEL}")
                        .put("package", root?.packageName?.toString().orEmpty())
                        .put("screen", "${metrics.widthPixels}x${metrics.heightPixels}")
                )
            }

            "observe" -> {
                val metrics = resources.displayMetrics
                reply.complete(ui.observe(targetRoot(), metrics.widthPixels, metrics.heightPixels))
            }

            "apps" -> {
                val query = request.optString("query", "").trim().lowercase()
                val launcher = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
                val resolved = packageManager.queryIntentActivities(launcher, 0)
                val arr = JSONArray()
                val seen = HashSet<String>()
                for (info in resolved) {
                    val pkg = info.activityInfo?.packageName ?: continue
                    if (!seen.add(pkg)) continue
                    val label = info.loadLabel(packageManager)?.toString().orEmpty()
                    if (query.isNotEmpty() && !pkg.lowercase().contains(query) && !label.lowercase().contains(query)) {
                        continue
                    }
                    arr.put(JSONObject().put("package", pkg).put("label", label))
                }
                reply.complete(JSONObject().put("ok", true).put("apps", arr))
            }

            "open" -> {
                val target = request.optString("target", "").trim()
                if (target.isEmpty()) {
                    reply.complete(error("Missing target for open"))
                    return
                }
                val intent: Intent? = when (target) {
                    "settings" -> Intent(Settings.ACTION_SETTINGS)
                    "about" -> Intent(Settings.ACTION_DEVICE_INFO_SETTINGS)
                    "files" -> {
                        val candidate = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_APP_FILES)
                        val info = packageManager.resolveActivity(candidate, 0)
                        if (info != null) {
                            candidate.setClassName(info.activityInfo.packageName, info.activityInfo.name)
                        } else {
                            null
                        }
                    }
                    "downloads" -> Intent(DownloadManager.ACTION_VIEW_DOWNLOADS)
                    else -> {
                        val uri = Uri.parse(target)
                        if ((uri.scheme == "https" || uri.scheme == "http") && !uri.host.isNullOrBlank()) {
                            Intent(Intent.ACTION_VIEW, uri).addCategory(Intent.CATEGORY_BROWSABLE)
                        } else {
                            packageManager.getLaunchIntentForPackage(target)?.apply {
                                addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                            }
                        }
                    }
                }
                if (intent == null) {
                    reply.complete(error("No launchable activity for $target"))
                    return
                }
                startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                ui.clear()
                visual.invalidate()
                reply.complete(acted(true))
            }

            "back" -> {
                ui.clear()
                visual.invalidate()
                reply.complete(acted(performGlobalAction(GLOBAL_ACTION_BACK)))
            }

            "home" -> {
                ui.clear()
                visual.invalidate()
                reply.complete(acted(performGlobalAction(GLOBAL_ACTION_HOME)))
            }

            "recents" -> {
                ui.clear()
                visual.invalidate()
                reply.complete(acted(performGlobalAction(GLOBAL_ACTION_RECENTS)))
            }

            "notifications" -> {
                ui.clear()
                visual.invalidate()
                reply.complete(acted(performGlobalAction(GLOBAL_ACTION_NOTIFICATIONS)))
            }

            "click", "long_click", "read_text", "set_text", "scroll_forward", "scroll_backward" -> {
                ui.act(request, action, targetRoot(), this, reply)
            }

            "screenshot", "tap", "swipe" -> {
                visual.perform(action, request, reply)
            }

            else -> reply.complete(error("Unknown action: $action"))
        }
    }
}
