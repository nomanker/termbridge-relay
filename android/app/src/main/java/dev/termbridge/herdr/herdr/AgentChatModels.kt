package dev.termbridge.herdr.herdr

import org.json.JSONObject

sealed class AgentChatBlock {
    data class Text(val text: String) : AgentChatBlock()
    data class ToolCall(
        val id: String,
        val name: String,
        val summary: String,
        val args: String?,
        val output: String?,
        val done: Boolean,
    ) : AgentChatBlock()
}

data class AgentChatMessage(
    val id: String,
    val role: String,
    val ts: String?,
    val blocks: List<AgentChatBlock>,
)

data class AgentChatSnapshot(
    val supported: Boolean,
    val provider: String,
    val state: String, // "ready" | "pending" | "unsupported" | "unavailable"
    val agentStatus: String,
    val reason: String?,
    val messages: List<AgentChatMessage>,
    val hasMore: Boolean,
    val total: Int,
)

data class SmartAgentChatResult(
    val notModified: Boolean,
    val etag: String?,
    val snapshot: AgentChatSnapshot?,
)

object AgentChatParser {
    fun parse(root: JSONObject): AgentChatSnapshot {
        val supported = root.optBoolean("supported", false)
        val provider = root.optString("provider", "")
        val state = root.optString("state", "unsupported")
        val agentStatus = root.optString("agent_status", "unknown")
        val reason = root.optString("reason", "").takeIf { it.isNotBlank() && it != "null" }
        val hasMore = root.optBoolean("has_more", false)
        val total = root.optInt("total", 0)

        val msgsJson = root.optJSONArray("messages")
        val messages = mutableListOf<AgentChatMessage>()
        if (msgsJson != null) {
            for (i in 0 until msgsJson.length()) {
                val m = msgsJson.optJSONObject(i) ?: continue
                val id = m.optString("id", "m-$i")
                val role = m.optString("role", "assistant")
                val ts = m.optString("ts", "").takeIf { it.isNotBlank() && it != "null" }
                val blocksJson = m.optJSONArray("blocks")
                val blocks = mutableListOf<AgentChatBlock>()
                if (blocksJson != null) {
                    for (j in 0 until blocksJson.length()) {
                        val b = blocksJson.optJSONObject(j) ?: continue
                        when (b.optString("type")) {
                            "text" -> {
                                val text = b.optString("text", "")
                                if (text.isNotBlank()) {
                                    blocks.add(AgentChatBlock.Text(text))
                                }
                            }
                            "tool_call" -> {
                                blocks.add(
                                    AgentChatBlock.ToolCall(
                                        id = b.optString("id", "tc-$i-$j"),
                                        name = b.optString("name", "tool"),
                                        summary = b.optString("summary", b.optString("name", "tool")),
                                        args = b.optString("args", "").takeIf { it.isNotBlank() && it != "null" },
                                        output = b.optString("output", "").takeIf { it.isNotBlank() && it != "null" },
                                        done = b.optBoolean("done", false),
                                    )
                                )
                            }
                        }
                    }
                }
                if (blocks.isNotEmpty()) {
                    messages.add(AgentChatMessage(id = id, role = role, ts = ts, blocks = blocks))
                }
            }
        }

        return AgentChatSnapshot(
            supported = supported,
            provider = provider,
            state = state,
            agentStatus = agentStatus,
            reason = reason,
            messages = messages,
            hasMore = hasMore,
            total = total,
        )
    }
}
