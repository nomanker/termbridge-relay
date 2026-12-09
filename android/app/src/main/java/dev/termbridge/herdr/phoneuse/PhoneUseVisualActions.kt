package dev.termbridge.herdr.phoneuse

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Bitmap
import android.graphics.Path
import android.hardware.HardwareBuffer
import android.hardware.display.DisplayManager
import android.os.Build
import android.util.Base64
import android.view.Display
import android.view.accessibility.AccessibilityNodeInfo
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.Executors

/**
 * Fallback visual screenshot capture (API 30+) and normalized-coordinate tap/swipe
 * gestures. Supports both screenshot tokens and AX-tree observe tokens so gestures
 * like swiping a feed never require taking a screenshot first.
 */
internal class PhoneUseVisualActions(
    private val service: PhoneUseAccessibilityService,
    private val uiSnapshot: PhoneUseUiSnapshot,
) {
    private val encoder = Executors.newSingleThreadExecutor()
    private val session = UUID.randomUUID().toString().substring(0, 8)
    private var sequence: Long = 0
    private var token: String? = null
    private var windowId: Int = -1
    private var rotation: Int = -1
    private var width: Int = 0
    private var height: Int = 0

    fun invalidate() {
        token = null
    }

    fun close() {
        encoder.shutdown()
    }

    fun perform(action: String, request: JSONObject, reply: CompletableFuture<JSONObject>) {
        try {
            val root = service.targetRoot()
            if (root == null) {
                reply.complete(PhoneUseAccessibilityService.error("No active window"))
                return
            }
            val dm = service.getSystemService(DisplayManager::class.java)
            val display = dm?.getDisplay(Display.DEFAULT_DISPLAY)
            if (display == null) {
                reply.complete(PhoneUseAccessibilityService.error("No default display available"))
                return
            }

            if (action == "screenshot") {
                capture(root.windowId, display.rotation, reply)
                return
            }

            val reqToken = request.optString("snapshot", "")
            val hasVisualToken = token != null &&
                token == reqToken &&
                windowId == root.windowId &&
                rotation == display.rotation
            val hasUiToken = uiSnapshot.isValidToken(reqToken, root.windowId)

            if (!hasVisualToken && !hasUiToken) {
                reply.complete(
                    PhoneUseAccessibilityService.error("The screen changed. Observe or take a screenshot again.")
                )
                return
            }

            val metrics = service.resources.displayMetrics
            val w = if (hasVisualToken && width > 0) width else metrics.widthPixels
            val h = if (hasVisualToken && height > 0) height else metrics.heightPixels

            token = null
            uiSnapshot.clear()

            val isSwipe = action == "swipe"
            val path = Path().apply {
                moveTo(coordinate(request, "x", w), coordinate(request, "y", h))
                if (isSwipe) {
                    lineTo(coordinate(request, "end_x", w), coordinate(request, "end_y", h))
                }
            }
            val durationMs = if (isSwipe) {
                request.optLong("duration_ms", 320L).coerceIn(80L, 1500L)
            } else {
                70L
            }
            val gesture = GestureDescription.Builder()
                .addStroke(GestureDescription.StrokeDescription(path, 0L, durationMs))
                .build()
            val submitted = service.dispatchGesture(
                gesture,
                object : AccessibilityService.GestureResultCallback() {
                    override fun onCompleted(gestureDescription: GestureDescription?) {
                        reply.complete(PhoneUseAccessibilityService.acted(true))
                    }

                    override fun onCancelled(gestureDescription: GestureDescription?) {
                        reply.complete(
                            PhoneUseAccessibilityService.error("Android cancelled the gesture. Observe again.")
                        )
                    }
                },
                null,
            )
            if (!submitted) {
                reply.complete(PhoneUseAccessibilityService.error("Android declined the gesture"))
            }
        } catch (e: Exception) {
            reply.complete(PhoneUseAccessibilityService.error(e.message ?: e.javaClass.simpleName))
        }
    }

    private fun coordinate(request: JSONObject, key: String, dimension: Int): Float {
        val n = request.getDouble(key)
        require(n in 0.0..1.0) { "$key must be between 0 and 1" }
        return (n * (dimension - 1)).toFloat()
    }

    private fun capture(observedWindow: Int, observedRotation: Int, reply: CompletableFuture<JSONObject>) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            reply.complete(PhoneUseAccessibilityService.error("Screenshot requires Android 11+"))
            return
        }
        service.takeScreenshot(
            Display.DEFAULT_DISPLAY,
            service.mainExecutor,
            object : AccessibilityService.TakeScreenshotCallback {
                override fun onFailure(errorCode: Int) {
                    reply.complete(PhoneUseAccessibilityService.error("Android screenshot error $errorCode"))
                }

                override fun onSuccess(shot: AccessibilityService.ScreenshotResult) {
                    val buffer = shot.hardwareBuffer
                    val root = service.targetRoot()
                    if (root == null || root.windowId != observedWindow || encoder.isShutdown) {
                        buffer.close()
                        reply.complete(PhoneUseAccessibilityService.error("The window changed during capture"))
                        return
                    }
                    windowId = observedWindow
                    rotation = observedRotation
                    width = buffer.width
                    height = buffer.height
                    val capturedToken = "$session-s${++sequence}"
                    token = capturedToken
                    encoder.execute {
                        try {
                            buffer.use { pixels: HardwareBuffer ->
                                val hw = Bitmap.wrapHardwareBuffer(pixels, shot.colorSpace)
                                    ?: error("Android returned an unreadable screenshot")
                                val cpu = hw.copy(Bitmap.Config.ARGB_8888, false)
                                hw.recycle()
                                try {
                                    reply.complete(encodeJpeg(cpu, capturedToken))
                                } finally {
                                    cpu.recycle()
                                }
                            }
                        } catch (e: Exception) {
                            reply.complete(
                                PhoneUseAccessibilityService.error(e.message ?: e.javaClass.simpleName)
                            )
                        }
                    }
                }
            },
        )
    }

    private fun encodeJpeg(image: Bitmap, capturedToken: String): JSONObject {
        for (edge in intArrayOf(1024, 640)) {
            val scale = minOf(1.0, edge.toDouble() / maxOf(image.width, image.height))
            val targetW = maxOf(1, (image.width * scale).toInt())
            val targetH = maxOf(1, (image.height * scale).toInt())
            val sample = Bitmap.createScaledBitmap(image, targetW, targetH, true)
            val bytes = ByteArrayOutputStream()
            sample.compress(Bitmap.CompressFormat.JPEG, 70, bytes)
            if (sample !== image) sample.recycle()
            if (bytes.size() <= 170 * 1024) {
                return JSONObject()
                    .put("ok", true)
                    .put("snapshot", capturedToken)
                    .put("width", image.width)
                    .put("height", image.height)
                    .put("jpeg", Base64.encodeToString(bytes.toByteArray(), Base64.NO_WRAP))
            }
        }
        return PhoneUseAccessibilityService.error("Screenshot exceeds the image size limit")
    }
}
