package dev.termbridge.herdr.herdr

import org.json.JSONArray
import org.json.JSONObject

data class HerdrWorkspace(
    val workspaceId: String,
    val label: String,
    val panes: List<HerdrPane>,
)

data class HerdrPane(
    val paneId: String,
    val tabId: String? = null,
    val workspaceId: String,
    val workspaceLabel: String,
    val title: String,
    val subtitle: String? = null,
    val agent: String?,
    val status: String,
    val cwd: String?,
    val cols: Int,
    val rows: Int,
    val revision: Long,
) {
    val displayTitle: String
        get() = title.ifBlank { agent ?: workspaceLabel.ifBlank { paneId } }

    val shortCwd: String?
        get() = cwd?.let { path ->
            val clean = path.trimEnd('/')
            val parts = clean.split('/').filter { it.isNotEmpty() }
            if (parts.size <= 2) clean else "…/${parts.takeLast(2).joinToString("/")}"
        }
}

data class HerdrSnapshot(
    val protocol: Int,
    val workspaces: List<HerdrWorkspace>,
) {
    val totalPanes: Int
        get() = workspaces.sumOf { it.panes.size }
}

data class PaneReadResult(
    val text: String,
    val revision: Long,
)

object HerdrParser {
    fun parseSnapshot(responseJson: JSONObject): HerdrSnapshot {
        checkOk(responseJson)
        val result = responseJson.optJSONObject("result")
            ?: throw IllegalStateException("Herdr 响应缺少 result")
        val snapshot = result.optJSONObject("snapshot")
            ?: throw IllegalStateException("Herdr 响应缺少 snapshot")

        val protocol = snapshot.optInt("protocol", 1)

        val workspaceLabels = LinkedHashMap<String, String>()
        val workspacesArr = snapshot.optJSONArray("workspaces") ?: JSONArray()
        for (i in 0 until workspacesArr.length()) {
            val ws = workspacesArr.optJSONObject(i) ?: continue
            val id = ws.optString("workspace_id").ifBlank { continue }
            val label = ws.optString("label").ifBlank { id }
            workspaceLabels[id] = label
        }

        val tabsById = HashMap<String, JSONObject>()
        val tabsArr = snapshot.optJSONArray("tabs") ?: JSONArray()
        for (i in 0 until tabsArr.length()) {
            val tab = tabsArr.optJSONObject(i) ?: continue
            val tid = tab.optString("tab_id").ifBlank { continue }
            tabsById[tid] = tab
        }

        val agentsByPane = HashMap<String, JSONObject>()
        val agentsArr = snapshot.optJSONArray("agents") ?: JSONArray()
        for (i in 0 until agentsArr.length()) {
            val a = agentsArr.optJSONObject(i) ?: continue
            val pid = a.optString("pane_id").ifBlank { continue }
            agentsByPane[pid] = a
        }

        val sizesByPane = HashMap<String, Pair<Int, Int>>()
        val layoutsArr = snapshot.optJSONArray("layouts") ?: JSONArray()
        for (i in 0 until layoutsArr.length()) {
            val layout = layoutsArr.optJSONObject(i) ?: continue
            val layoutPanes = layout.optJSONArray("panes") ?: continue
            for (j in 0 until layoutPanes.length()) {
                val lp = layoutPanes.optJSONObject(j) ?: continue
                val pid = lp.optString("pane_id").ifBlank { continue }
                val rect = lp.optJSONObject("rect") ?: continue
                val w = rect.optInt("width", 80)
                val h = rect.optInt("height", 24)
                sizesByPane[pid] = w to h
            }
        }

        val grouped = LinkedHashMap<String, MutableList<HerdrPane>>()
        for (wsId in workspaceLabels.keys) {
            grouped[wsId] = mutableListOf()
        }

        val panesArr = snapshot.optJSONArray("panes") ?: JSONArray()
        for (i in 0 until panesArr.length()) {
            val p = panesArr.optJSONObject(i) ?: continue
            val paneId = p.optString("pane_id").ifBlank { continue }
            val wsId = p.optString("workspace_id").ifBlank { "default" }
            val wsLabel = workspaceLabels[wsId] ?: wsId
            val tabId = p.optString("tab_id").takeIf { it.isNotBlank() }
            val tabInfo = tabId?.let { tabsById[it] }
            val agentInfo = agentsByPane[paneId]

            val cwd = firstNonBlank(
                p.optString("foreground_cwd"),
                agentInfo?.optString("foreground_cwd"),
                p.optString("cwd"),
                agentInfo?.optString("cwd"),
            )
            val agent = firstNonBlank(
                p.optString("display_agent"),
                p.optString("agent"),
                agentInfo?.optString("agent"),
            )
            val tabLabel = firstNonBlank(
                tabInfo?.optString("label"),
                tabInfo?.optString("title"),
                tabInfo?.optString("name"),
            )
            val terminalTitle = firstNonBlank(
                p.optString("terminal_title_stripped"),
            )
            val explicitName = firstNonBlank(
                tabLabel,
                p.optString("label"),
                p.optString("title"),
                agentInfo?.optString("name"),
                terminalTitle,
            )
            val status = firstNonBlank(
                agentInfo?.optString("agent_status"),
                p.optString("agent_status"),
                tabInfo?.optString("agent_status"),
            ) ?: "idle"
            val (cols, rows) = sizesByPane[paneId] ?: (80 to 24)
            val revision = p.optLong("revision", 0L)
            val resolvedTitle = explicitName ?: agent ?: "shell"
            val subtitle = terminalTitle?.takeIf {
                it.isNotBlank() && !it.equals(resolvedTitle, ignoreCase = true)
            }

            val pane = HerdrPane(
                paneId = paneId,
                tabId = tabId,
                workspaceId = wsId,
                workspaceLabel = wsLabel,
                title = resolvedTitle,
                subtitle = subtitle,
                agent = agent,
                status = status,
                cwd = cwd,
                cols = cols,
                rows = rows,
                revision = revision,
            )
            grouped.getOrPut(wsId) { mutableListOf() }.add(pane)
        }

        val workspaces = grouped.entries
            .filter { it.value.isNotEmpty() }
            .map { (wsId, panes) ->
                HerdrWorkspace(
                    workspaceId = wsId,
                    label = workspaceLabels[wsId] ?: wsId,
                    panes = panes,
                )
            }

        return HerdrSnapshot(protocol = protocol, workspaces = workspaces)
    }

    fun parsePaneRead(responseJson: JSONObject): PaneReadResult {
        checkOk(responseJson)
        val result = responseJson.optJSONObject("result")
            ?: throw IllegalStateException("Herdr pane.read 缺少 result")
        val read = result.optJSONObject("read")
            ?: throw IllegalStateException("Herdr pane.read 缺少 read")
        val text = read.optString("text", "")
        val revision = read.optLong("revision", 0L)
        return PaneReadResult(text = text, revision = revision)
    }

    fun checkOk(responseJson: JSONObject) {
        if (responseJson.has("ok") && !responseJson.optBoolean("ok", true)) {
            val errObj = responseJson.optJSONObject("error")
            val errMsg = errObj?.optString("message")?.ifBlank { null }
                ?: responseJson.optString("error").ifBlank { null }
                ?: "Herdr API 返回错误"
            throw IllegalStateException(errMsg)
        }
        val errObj = responseJson.optJSONObject("error")
        if (errObj != null) {
            val msg = errObj.optString("message").ifBlank { errObj.toString() }
            throw IllegalStateException(msg)
        }
    }

    private fun firstNonBlank(vararg values: String?): String? =
        values.firstOrNull { !it.isNullOrBlank() }?.trim()
}
