package dev.termbridge.herdr.phoneuse

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Path
import android.graphics.Rect
import android.os.Bundle
import android.view.accessibility.AccessibilityNodeInfo
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID
import java.util.concurrent.CompletableFuture

/**
 * Captures a compact, pruned Android Accessibility (AX) tree snapshot with a
 * one-shot token and node-identity verification so stale snapshots never misclick.
 *
 * All methods must run on the AccessibilityService main thread.
 */
internal class PhoneUseUiSnapshot {
    companion object {
        private const val MAX_NODES = 180
        private const val MAX_VISITED = 700
        private const val MAX_DEPTH = 48
        private const val MAX_TEXT_LEN = 180
        private const val MAX_READ_TEXT_LEN = 8192
    }

    private data class Entry(
        val node: AccessibilityNodeInfo,
        val identity: String,
        val bounds: Rect,
    )

    private val nodes = mutableListOf<Entry>()
    private val session = UUID.randomUUID().toString().substring(0, 8)
    private var sequence: Long = 0
    private var token: String? = null
    private var observedWindowId: Int = -1
    private var visited: Int = 0
    private var truncated: Boolean = false

    fun clear() {
        token = null
        observedWindowId = -1
        nodes.clear()
    }

    fun isValidToken(candidate: String?, windowId: Int): Boolean =
        token != null && token == candidate && observedWindowId == windowId

    fun observe(root: AccessibilityNodeInfo?, screenWidth: Int, screenHeight: Int): JSONObject {
        clear()
        if (root == null) {
            return PhoneUseAccessibilityService.error("No active window yet. Observe again.")
        }
        visited = 0
        truncated = false
        val rows = JSONArray()
        visit(root, parent = -1, clickTarget = -1, rows = rows, depth = 0)
        val nextToken = "$session-${++sequence}"
        token = nextToken
        observedWindowId = root.windowId
        return JSONObject()
            .put("ok", true)
            .put("snapshot", nextToken)
            .put("package", root.packageName?.toString().orEmpty())
            .put("screen", "${screenWidth}x${screenHeight}")
            .put("nodes", rows)
            .put("truncated", truncated)
    }

    private fun visit(
        node: AccessibilityNodeInfo,
        parent: Int,
        clickTarget: Int,
        rows: JSONArray,
        depth: Int,
    ) {
        if (++visited > MAX_VISITED || nodes.size >= MAX_NODES || depth > MAX_DEPTH) {
            truncated = true
            return
        }
        var nextParent = parent
        var nextClickTarget = clickTarget
        if (node.isVisibleToUser) {
            val bounds = Rect()
            node.getBoundsInScreen(bounds)
            val row = describe(node, bounds)
            val hasMeaning = row.getJSONArray("actions").length() > 0 ||
                row.has("text") ||
                row.has("description") ||
                row.has("checked") ||
                row.has("password")
            if (hasMeaning && bounds.width() > 0 && bounds.height() > 0) {
                val id = nodes.size
                nodes.add(Entry(node, row.toString(), bounds))
                row.put("id", id).put("parent", parent)
                if (node.isClickable && node.isEnabled) {
                    nextClickTarget = id
                } else if (clickTarget >= 0) {
                    row.put("click_node", clickTarget)
                }
                rows.put(row)
                nextParent = id
            }
        }
        val childCount = node.childCount
        for (i in 0 until childCount) {
            if (nodes.size >= MAX_NODES || visited >= MAX_VISITED) {
                truncated = true
                break
            }
            val child = node.getChild(i)
            if (child != null) {
                visit(child, nextParent, nextClickTarget, rows, depth + 1)
            }
        }
    }

    private fun shortClass(raw: CharSequence?): String {
        val s = raw?.toString().orEmpty()
        val idx = s.lastIndexOf('.')
        return if (idx >= 0 && idx + 1 < s.length) s.substring(idx + 1) else s
    }

    private fun shortViewId(raw: String?): String? {
        if (raw.isNullOrBlank()) return null
        val idx = raw.indexOf(":id/")
        return if (idx >= 0) raw.substring(idx + 4) else raw
    }

    private fun shortText(raw: CharSequence?): String {
        if (raw == null) return ""
        val len = minOf(raw.length, MAX_TEXT_LEN)
        return raw.subSequence(0, len).toString().replace("\n", " ").trim()
    }

    private fun describe(node: AccessibilityNodeInfo, bounds: Rect): JSONObject {
        val row = JSONObject()
            .put("class", shortClass(node.className))
            .put("bounds", "${bounds.left},${bounds.top},${bounds.right},${bounds.bottom}")
        shortViewId(node.viewIdResourceName)?.let { row.put("view", it) }

        if (node.isPassword) {
            row.put("password", true)
        } else {
            val text = shortText(node.text)
            val label = shortText(node.contentDescription)
            if (text.isNotEmpty()) row.put("text", text)
            if (label.isNotEmpty() && label != text) row.put("description", label)
        }

        val actions = JSONArray()
        if (node.isEnabled) {
            for (action in node.actionList) {
                when (action.id) {
                    AccessibilityNodeInfo.ACTION_CLICK -> actions.put("click")
                    AccessibilityNodeInfo.ACTION_LONG_CLICK -> actions.put("long_click")
                    AccessibilityNodeInfo.ACTION_SET_TEXT -> if (!node.isPassword) actions.put("set_text")
                    AccessibilityNodeInfo.ACTION_SCROLL_FORWARD -> actions.put("scroll_forward")
                    AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD -> actions.put("scroll_backward")
                }
            }
        }
        if (node.isCheckable) row.put("checked", node.isChecked)
        if (node.isSelected) row.put("selected", true)
        if (node.isFocused) row.put("focused", true)
        return row.put("actions", actions)
    }

    fun act(
        request: JSONObject,
        action: String,
        root: AccessibilityNodeInfo?,
        service: PhoneUseAccessibilityService,
        reply: CompletableFuture<JSONObject>,
    ) {
        if (!request.has("snapshot") || !request.has("node")) {
            reply.complete(
                PhoneUseAccessibilityService.error(
                    "This action needs both snapshot and node. Run observe first."
                )
            )
            return
        }
        val reqToken = request.optString("snapshot", "")
        val id = request.optInt("node", -1)
        if (token == null || token != reqToken || id < 0 || id >= nodes.size) {
            reply.complete(PhoneUseAccessibilityService.error("Stale snapshot or invalid node. Observe again."))
            return
        }
        val entry = nodes[id]
        if (action != "read_text") {
            clear()
        }
        val node = entry.node
        val freshBounds = Rect()
        val refreshed = root != null &&
            node.windowId == root.windowId &&
            node.refresh() &&
            node.isVisibleToUser &&
            run {
                node.getBoundsInScreen(freshBounds)
                entry.identity == describe(node, freshBounds).toString()
            }
        if (!refreshed) {
            reply.complete(PhoneUseAccessibilityService.error("The node changed. Observe again."))
            return
        }

        if (action == "read_text") {
            if (node.isPassword) {
                reply.complete(PhoneUseAccessibilityService.error("Password fields have no readable text"))
                return
            }
            val content = node.text ?: node.contentDescription ?: ""
            val truncatedText = content.length > MAX_READ_TEXT_LEN
            val slice = content.subSequence(0, minOf(content.length, MAX_READ_TEXT_LEN)).toString()
            reply.complete(
                JSONObject()
                    .put("ok", true)
                    .put("text", slice)
                    .put("truncated", truncatedText)
            )
            return
        }

        when (action) {
            "click" -> {
                if (node.performAction(AccessibilityNodeInfo.ACTION_CLICK)) {
                    reply.complete(PhoneUseAccessibilityService.acted(true))
                } else {
                    // Fallback to direct tap at verified node center for Compose/WebView custom controls
                    dispatchNodeTap(service, freshBounds, durationMs = 70L, reply = reply)
                }
            }

            "long_click" -> {
                if (node.performAction(AccessibilityNodeInfo.ACTION_LONG_CLICK)) {
                    reply.complete(PhoneUseAccessibilityService.acted(true))
                } else {
                    dispatchNodeTap(service, freshBounds, durationMs = 600L, reply = reply)
                }
            }

            "scroll_forward" -> {
                reply.complete(
                    PhoneUseAccessibilityService.acted(
                        node.performAction(AccessibilityNodeInfo.ACTION_SCROLL_FORWARD)
                    )
                )
            }

            "scroll_backward" -> {
                reply.complete(
                    PhoneUseAccessibilityService.acted(
                        node.performAction(AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD)
                    )
                )
            }

            "set_text" -> {
                if (node.isPassword) {
                    reply.complete(
                        PhoneUseAccessibilityService.error("Password input requires direct user interaction.")
                    )
                    return
                }
                val text = request.optString("text", "")
                val args = Bundle().apply {
                    putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
                }
                node.performAction(AccessibilityNodeInfo.ACTION_FOCUS)
                reply.complete(
                    PhoneUseAccessibilityService.acted(
                        node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
                    )
                )
            }

            else -> reply.complete(PhoneUseAccessibilityService.error("Unknown node action: $action"))
        }
    }

    private fun dispatchNodeTap(
        service: PhoneUseAccessibilityService,
        bounds: Rect,
        durationMs: Long,
        reply: CompletableFuture<JSONObject>,
    ) {
        val cx = bounds.exactCenterX()
        val cy = bounds.exactCenterY()
        val path = Path().apply { moveTo(cx, cy) }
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
                        PhoneUseAccessibilityService.error("Android cancelled the tap gesture. Observe again.")
                    )
                }
            },
            null,
        )
        if (!submitted) {
            reply.complete(PhoneUseAccessibilityService.error("Android declined the action. Observe again."))
        }
    }
}
