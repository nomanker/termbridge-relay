package dev.termbridge.herdr.data

import android.content.Context
import dev.termbridge.herdr.herdr.HerdrPane
import dev.termbridge.herdr.herdr.HerdrWorkspace
import org.json.JSONArray
import org.json.JSONObject

data class CachedHostSnapshot(
    val profileId: String,
    val hostId: String,
    val hostName: String,
    val updatedAtMs: Long,
    val workspaces: List<HerdrWorkspace>,
) {
    val key: String
        get() = keyOf(profileId, hostId)

    companion object {
        fun keyOf(profileId: String, hostId: String): String = "$profileId::$hostId"
    }
}

data class RecentTabEntry(
    val profileId: String,
    val profileName: String,
    val hostId: String,
    val hostName: String,
    val workspaceId: String,
    val workspaceLabel: String,
    val paneId: String,
    val tabId: String?,
    val title: String,
    val agent: String?,
    val lastOpenedMs: Long,
) {
    val identityKey: String
        get() = "$profileId::$hostId::$paneId"

    fun toPlaceholderPane(): HerdrPane = HerdrPane(
        paneId = paneId,
        tabId = tabId,
        workspaceId = workspaceId,
        workspaceLabel = workspaceLabel,
        title = title,
        subtitle = null,
        agent = agent,
        status = "idle",
        cwd = null,
        cols = 80,
        rows = 24,
        revision = 0L,
    )
}

data class OrbDockState(
    val dockRight: Boolean = true,
    val yFraction: Float = 0.60f,
)

/**
 * Persists lightweight cross-environment catalog snapshots (workspace & tab metadata only —
 * never secrets or terminal text), recent tabs, and the floating radial orb dock position.
 */
class QuickSwitchStore(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    companion object {
        private const val PREFS_NAME = "termbridge_quick_switch_v1"
        private const val KEY_SNAPSHOTS = "snapshots_json"
        private const val KEY_RECENT = "recent_tabs_json"
        private const val KEY_DOCK_RIGHT = "orb_dock_right"
        private const val KEY_DOCK_Y = "orb_dock_y"
        private const val MAX_SNAPSHOTS = 24
        private const val MAX_RECENT = 6
    }

    fun loadDockState(): OrbDockState = OrbDockState(
        dockRight = prefs.getBoolean(KEY_DOCK_RIGHT, true),
        yFraction = prefs.getFloat(KEY_DOCK_Y, 0.60f).coerceIn(0.18f, 0.82f),
    )

    fun saveDockState(state: OrbDockState) {
        prefs.edit()
            .putBoolean(KEY_DOCK_RIGHT, state.dockRight)
            .putFloat(KEY_DOCK_Y, state.yFraction.coerceIn(0.18f, 0.82f))
            .apply()
    }

    fun loadSnapshots(): Map<String, CachedHostSnapshot> {
        val raw = prefs.getString(KEY_SNAPSHOTS, null) ?: return emptyMap()
        return runCatching {
            val arr = JSONArray(raw)
            val result = LinkedHashMap<String, CachedHostSnapshot>()
            for (i in 0 until arr.length()) {
                val obj = arr.optJSONObject(i) ?: continue
                val snap = decodeSnapshot(obj) ?: continue
                result[snap.key] = snap
            }
            result
        }.getOrDefault(emptyMap())
    }

    fun saveSnapshots(map: Map<String, CachedHostSnapshot>) {
        val trimmed = map.values
            .sortedByDescending { it.updatedAtMs }
            .take(MAX_SNAPSHOTS)
        val arr = JSONArray()
        for (item in trimmed) {
            arr.put(encodeSnapshot(item))
        }
        prefs.edit().putString(KEY_SNAPSHOTS, arr.toString()).apply()
    }

    fun loadRecentTabs(): List<RecentTabEntry> {
        val raw = prefs.getString(KEY_RECENT, null) ?: return emptyList()
        return runCatching {
            val arr = JSONArray(raw)
            val list = mutableListOf<RecentTabEntry>()
            for (i in 0 until arr.length()) {
                val obj = arr.optJSONObject(i) ?: continue
                decodeRecent(obj)?.let { list.add(it) }
            }
            list.take(MAX_RECENT)
        }.getOrDefault(emptyList())
    }

    fun saveRecentTabs(list: List<RecentTabEntry>) {
        val arr = JSONArray()
        for (item in list.take(MAX_RECENT)) {
            arr.put(encodeRecent(item))
        }
        prefs.edit().putString(KEY_RECENT, arr.toString()).apply()
    }

    private fun encodeSnapshot(snap: CachedHostSnapshot): JSONObject {
        val wsArr = JSONArray()
        for (ws in snap.workspaces) {
            val panesArr = JSONArray()
            for (p in ws.panes) {
                panesArr.put(
                    JSONObject()
                        .put("paneId", p.paneId)
                        .put("tabId", p.tabId ?: JSONObject.NULL)
                        .put("workspaceId", p.workspaceId)
                        .put("workspaceLabel", p.workspaceLabel)
                        .put("title", p.title)
                        .put("agent", p.agent ?: JSONObject.NULL)
                        .put("status", p.status)
                )
            }
            wsArr.put(
                JSONObject()
                    .put("workspaceId", ws.workspaceId)
                    .put("label", ws.label)
                    .put("panes", panesArr)
            )
        }
        return JSONObject()
            .put("profileId", snap.profileId)
            .put("hostId", snap.hostId)
            .put("hostName", snap.hostName)
            .put("updatedAtMs", snap.updatedAtMs)
            .put("workspaces", wsArr)
    }

    private fun decodeSnapshot(obj: JSONObject): CachedHostSnapshot? {
        val profileId = obj.optString("profileId").ifBlank { return null }
        val hostId = obj.optString("hostId").ifBlank { return null }
        val hostName = obj.optString("hostName").ifBlank { hostId }
        val updatedAtMs = obj.optLong("updatedAtMs", 0L)
        val wsArr = obj.optJSONArray("workspaces") ?: JSONArray()
        val workspaces = mutableListOf<HerdrWorkspace>()
        for (i in 0 until wsArr.length()) {
            val wsObj = wsArr.optJSONObject(i) ?: continue
            val wsId = wsObj.optString("workspaceId").ifBlank { continue }
            val wsLabel = wsObj.optString("label").ifBlank { wsId }
            val panesArr = wsObj.optJSONArray("panes") ?: JSONArray()
            val panes = mutableListOf<HerdrPane>()
            for (j in 0 until panesArr.length()) {
                val pObj = panesArr.optJSONObject(j) ?: continue
                val paneId = pObj.optString("paneId").ifBlank { continue }
                val tabId = pObj.optString("tabId").takeIf { it.isNotBlank() && it != "null" }
                val title = pObj.optString("title").ifBlank { paneId }
                val agent = pObj.optString("agent").takeIf { it.isNotBlank() && it != "null" }
                val status = pObj.optString("status").ifBlank { "idle" }
                panes.add(
                    HerdrPane(
                        paneId = paneId,
                        tabId = tabId,
                        workspaceId = wsId,
                        workspaceLabel = wsLabel,
                        title = title,
                        subtitle = null,
                        agent = agent,
                        status = status,
                        cwd = null,
                        cols = 80,
                        rows = 24,
                        revision = 0L,
                    )
                )
            }
            if (panes.isNotEmpty()) {
                workspaces.add(HerdrWorkspace(workspaceId = wsId, label = wsLabel, panes = panes))
            }
        }
        return CachedHostSnapshot(
            profileId = profileId,
            hostId = hostId,
            hostName = hostName,
            updatedAtMs = updatedAtMs,
            workspaces = workspaces,
        )
    }

    private fun encodeRecent(r: RecentTabEntry): JSONObject = JSONObject()
        .put("profileId", r.profileId)
        .put("profileName", r.profileName)
        .put("hostId", r.hostId)
        .put("hostName", r.hostName)
        .put("workspaceId", r.workspaceId)
        .put("workspaceLabel", r.workspaceLabel)
        .put("paneId", r.paneId)
        .put("tabId", r.tabId ?: JSONObject.NULL)
        .put("title", r.title)
        .put("agent", r.agent ?: JSONObject.NULL)
        .put("lastOpenedMs", r.lastOpenedMs)

    private fun decodeRecent(obj: JSONObject): RecentTabEntry? {
        val profileId = obj.optString("profileId").ifBlank { return null }
        val hostId = obj.optString("hostId").ifBlank { return null }
        val paneId = obj.optString("paneId").ifBlank { return null }
        return RecentTabEntry(
            profileId = profileId,
            profileName = obj.optString("profileName").ifBlank { "默认" },
            hostId = hostId,
            hostName = obj.optString("hostName").ifBlank { hostId },
            workspaceId = obj.optString("workspaceId").ifBlank { "default" },
            workspaceLabel = obj.optString("workspaceLabel").ifBlank { "Workspace" },
            paneId = paneId,
            tabId = obj.optString("tabId").takeIf { it.isNotBlank() && it != "null" },
            title = obj.optString("title").ifBlank { paneId },
            agent = obj.optString("agent").takeIf { it.isNotBlank() && it != "null" },
            lastOpenedMs = obj.optLong("lastOpenedMs", 0L),
        )
    }
}
