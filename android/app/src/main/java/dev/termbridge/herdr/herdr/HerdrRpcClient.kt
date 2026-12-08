package dev.termbridge.herdr.herdr

import dev.termbridge.herdr.network.DownloadedFileMeta
import dev.termbridge.herdr.network.HerdrTunnelClient
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong

data class SmartSnapshotResult(
    val notModified: Boolean,
    val etag: String?,
    val snapshot: HerdrSnapshot?,
)

data class SmartPaneReadResult(
    val notModified: Boolean,
    val etag: String?,
    val read: PaneReadResult?,
)

data class PaneWidthStatus(
    val cols: Int,
    val desktopCols: Int,
    val mobileActive: Boolean,
)

/**
 * High-level typed client for Herdr's public NDJSON Unix-socket API,
 * tunneled through [HerdrTunnelClient].
 */
class HerdrRpcClient(
    private val tunnel: HerdrTunnelClient,
) {
    private val seq = AtomicLong(1L)
    private val inputLocks = ConcurrentHashMap<String, Mutex>()

    val hostId: String get() = tunnel.hostId
    val isClosed: Boolean get() = tunnel.isClosed

    suspend fun snapshot(): HerdrSnapshot {
        val resp = call("session.snapshot", JSONObject())
        return HerdrParser.parseSnapshot(resp)
    }

    suspend fun snapshotSmart(ifNoneMatch: String? = null): SmartSnapshotResult {
        val req = JSONObject()
            .put("id", "m${seq.getAndIncrement()}")
            .put("method", "session.snapshot")
            .put("params", JSONObject())
        val smart = tunnel.requestSmartNdjson(req, ifNoneMatch = ifNoneMatch)
        if (smart.notModified) {
            return SmartSnapshotResult(notModified = true, etag = smart.etag, snapshot = null)
        }
        val body = smart.body ?: throw IllegalStateException("Herdr 返回空 snapshot")
        return SmartSnapshotResult(
            notModified = false,
            etag = smart.etag,
            snapshot = HerdrParser.parseSnapshot(JSONObject(body)),
        )
    }

    suspend fun readPaneSmart(
        paneId: String,
        source: String,
        stripAnsi: Boolean,
        lines: Int?,
        ifNoneMatch: String? = null,
    ): SmartPaneReadResult {
        val params = JSONObject()
            .put("pane_id", paneId)
            .put("source", source)
            .put("format", if (stripAnsi) "text" else "ansi")
            .put("strip_ansi", stripAnsi)
        if (lines != null && source == "recent") {
            params.put("lines", lines)
        }
        val req = JSONObject()
            .put("id", "m${seq.getAndIncrement()}")
            .put("method", "pane.read")
            .put("params", params)
        val smart = tunnel.requestSmartNdjson(req, ifNoneMatch = ifNoneMatch)
        if (smart.notModified) {
            return SmartPaneReadResult(notModified = true, etag = smart.etag, read = null)
        }
        val body = smart.body ?: throw IllegalStateException("Herdr 返回空终端内容")
        return SmartPaneReadResult(
            notModified = false,
            etag = smart.etag,
            read = HerdrParser.parsePaneRead(JSONObject(body)),
        )
    }

    suspend fun readVisible(paneId: String): PaneReadResult {
        val params = JSONObject()
            .put("pane_id", paneId)
            .put("source", "visible")
            .put("format", "ansi")
            .put("strip_ansi", false)
        val resp = call("pane.read", params)
        return HerdrParser.parsePaneRead(resp)
    }

    suspend fun readRecentAnsi(paneId: String, lines: Int = 300): PaneReadResult {
        val params = JSONObject()
            .put("pane_id", paneId)
            .put("source", "recent")
            .put("format", "ansi")
            .put("strip_ansi", false)
            .put("lines", lines)
        val resp = call("pane.read", params)
        return HerdrParser.parsePaneRead(resp)
    }

    suspend fun readRecent(paneId: String, lines: Int = 600): PaneReadResult {
        val params = JSONObject()
            .put("pane_id", paneId)
            .put("source", "recent")
            .put("format", "text")
            .put("strip_ansi", true)
            .put("lines", lines)
        val resp = call("pane.read", params)
        return HerdrParser.parsePaneRead(resp)
    }

    /**
     * Sends UTF-8 text and optionally an `enter` key in strict per-pane order
     * so `enter` can never overtake preceding text over the network.
     */
    suspend fun sendText(paneId: String, text: String, pressEnter: Boolean = true) {
        val lock = inputLocks.getOrPut(paneId) { Mutex() }
        lock.withLock {
            if (text.isNotEmpty()) {
                val resp = call(
                    "pane.send_input",
                    JSONObject()
                        .put("pane_id", paneId)
                        .put("text", text),
                )
                HerdrParser.checkOk(resp)
            }
            if (pressEnter) {
                val resp = call(
                    "pane.send_input",
                    JSONObject()
                        .put("pane_id", paneId)
                        .put("keys", JSONArray().put("enter")),
                )
                HerdrParser.checkOk(resp)
            }
        }
    }

    suspend fun sendKeys(paneId: String, vararg keys: String) {
        if (keys.isEmpty()) return
        val lock = inputLocks.getOrPut(paneId) { Mutex() }
        lock.withLock {
            val arr = JSONArray()
            for (k in keys) arr.put(k)
            val resp = call(
                "pane.send_input",
                JSONObject()
                    .put("pane_id", paneId)
                    .put("keys", arr),
            )
            HerdrParser.checkOk(resp)
        }
    }

    suspend fun createWorkspace(label: String? = null, cwd: String? = null): String? {
        val params = JSONObject().put("focus", false)
        label?.trim()?.takeIf { it.isNotEmpty() }?.let { params.put("label", it) }
        cwd?.trim()?.takeIf { it.isNotEmpty() }?.let { params.put("cwd", it) }
        val resp = call("workspace.create", params)
        HerdrParser.checkOk(resp)
        val result = resp.optJSONObject("result")
        return result?.optJSONObject("pane")?.optString("pane_id")?.takeIf { it.isNotBlank() }
            ?: result?.optString("pane_id")?.takeIf { it.isNotBlank() }
    }

    suspend fun renameWorkspace(workspaceId: String, label: String) {
        val params = JSONObject()
            .put("workspace_id", workspaceId)
            .put("label", label.trim())
        val resp = call("workspace.rename", params)
        HerdrParser.checkOk(resp)
    }

    suspend fun createTab(workspaceId: String, label: String? = null, cwd: String? = null): String? {
        val params = JSONObject()
            .put("workspace_id", workspaceId)
            .put("focus", false)
        label?.trim()?.takeIf { it.isNotEmpty() }?.let { params.put("label", it) }
        cwd?.trim()?.takeIf { it.isNotEmpty() }?.let { params.put("cwd", it) }
        val resp = call("tab.create", params)
        HerdrParser.checkOk(resp)
        val result = resp.optJSONObject("result")
        return result?.optJSONObject("pane")?.optString("pane_id")?.takeIf { it.isNotBlank() }
            ?: result?.optString("pane_id")?.takeIf { it.isNotBlank() }
            ?: result?.optJSONObject("tab")?.optString("tab_id")?.takeIf { it.isNotBlank() }
    }

    suspend fun renameTabOrPane(tabId: String?, paneId: String, label: String) {
        val cleaned = label.trim()
        val resp = if (!tabId.isNullOrBlank()) {
            call(
                "tab.rename",
                JSONObject()
                    .put("tab_id", tabId)
                    .put("label", cleaned),
            )
        } else {
            call(
                "pane.rename",
                JSONObject()
                    .put("pane_id", paneId)
                    .put("label", cleaned),
            )
        }
        HerdrParser.checkOk(resp)
    }

    suspend fun closeWorkspace(workspaceId: String) {
        val resp = call(
            "workspace.close",
            JSONObject().put("workspace_id", workspaceId),
        )
        HerdrParser.checkOk(resp)
    }

    suspend fun closeTabOrPane(tabId: String?, paneId: String) {
        val resp = if (!tabId.isNullOrBlank()) {
            call("tab.close", JSONObject().put("tab_id", tabId))
        } else {
            call("pane.close", JSONObject().put("pane_id", paneId))
        }
        HerdrParser.checkOk(resp)
    }

    suspend fun uploadImage(bytes: ByteArray, mime: String, name: String): String {
        val header = JSONObject()
            .put("mime", mime)
            .put("name", name)
            .toString()
        val rawLine = tunnel.uploadImage(header, bytes)
        val resp = JSONObject(rawLine)
        if (!resp.optBoolean("ok", false)) {
            throw IllegalStateException(resp.optString("error").ifBlank { "远端保存图片失败" })
        }
        return resp.optString("path").ifBlank {
            throw IllegalStateException("远端未返回图片路径")
        }
    }

    suspend fun downloadFile(
        remotePath: String,
        destFile: File,
        onProgress: (Long, Long) -> Unit = { _, _ -> },
    ): DownloadedFileMeta = tunnel.downloadFile(remotePath, destFile, onProgress = onProgress)

    suspend fun getPaneWidthStatus(paneId: String): PaneWidthStatus =
        callPaneWidth(JSONObject().put("action", "status").put("pane_id", paneId))

    suspend fun setPaneWidth(paneId: String, cols: Int): PaneWidthStatus =
        callPaneWidth(JSONObject().put("action", "set").put("pane_id", paneId).put("cols", cols))

    suspend fun restorePaneWidth(paneId: String): PaneWidthStatus =
        callPaneWidth(JSONObject().put("action", "restore").put("pane_id", paneId))

    suspend fun readAgentChat(
        paneId: String,
        limit: Int = 60,
        ifNoneMatch: String? = null,
    ): SmartAgentChatResult {
        val smart = tunnel.requestAgentChat(paneId = paneId, limit = limit, ifNoneMatch = ifNoneMatch)
        if (smart.notModified) {
            return SmartAgentChatResult(notModified = true, etag = smart.etag, snapshot = null)
        }
        val body = smart.body ?: throw IllegalStateException("远端返回空对话数据")
        return SmartAgentChatResult(
            notModified = false,
            etag = smart.etag,
            snapshot = AgentChatParser.parse(JSONObject(body)),
        )
    }

    private suspend fun callPaneWidth(req: JSONObject): PaneWidthStatus {
        val raw = tunnel.requestNdjson(req.toString(), timeoutMs = 8_000L, target = "pane-width")
        val resp = JSONObject(raw)
        if (!resp.optBoolean("ok", false)) {
            throw IllegalStateException(resp.optString("error").ifBlank { "调整终端宽度失败" })
        }
        return PaneWidthStatus(
            cols = resp.optInt("cols", 0),
            desktopCols = resp.optInt("desktop_cols", 0),
            mobileActive = resp.optBoolean("mobile_active", false),
        )
    }

    fun close() {
        tunnel.close()
    }

    private suspend fun call(method: String, params: JSONObject): JSONObject {
        val id = "m${seq.getAndIncrement()}"
        val req = JSONObject()
            .put("id", id)
            .put("method", method)
            .put("params", params)
        val rawLine = tunnel.requestNdjson(req.toString())
        return JSONObject(rawLine)
    }
}
