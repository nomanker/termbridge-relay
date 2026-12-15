import Foundation

public struct AgentChatToolCall: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let summary: String
    public let args: String?
    public let output: String?
    public let done: Bool

    public init(
        id: String,
        name: String,
        summary: String,
        args: String? = nil,
        output: String? = nil,
        done: Bool = false
    ) {
        self.id = id
        self.name = name
        self.summary = summary
        self.args = args
        self.output = output
        self.done = done
    }
}

public enum AgentChatBlock: Equatable, Hashable, Sendable {
    case text(String)
    case toolCall(AgentChatToolCall)
}

public struct AgentChatMessage: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let role: String // "user" | "assistant" | "system"
    public let ts: String?
    public let blocks: [AgentChatBlock]

    public init(id: String, role: String, ts: String? = nil, blocks: [AgentChatBlock]) {
        self.id = id
        self.role = role
        self.ts = ts
        self.blocks = blocks
    }
}

public struct AgentChatSnapshot: Equatable, Sendable {
    public let supported: Bool
    public let provider: String
    public let state: String // "ready" | "pending" | "unsupported" | "unavailable"
    public let agentStatus: String // "idle" | "working" | "blocked" | "unknown"
    public let reason: String?
    public let hasMore: Bool
    public let total: Int
    public let messages: [AgentChatMessage]

    public init(
        supported: Bool,
        provider: String,
        state: String,
        agentStatus: String,
        reason: String?,
        hasMore: Bool,
        total: Int,
        messages: [AgentChatMessage]
    ) {
        self.supported = supported
        self.provider = provider
        self.state = state
        self.agentStatus = agentStatus
        self.reason = reason
        self.hasMore = hasMore
        self.total = total
        self.messages = messages
    }
}

public enum AssistantDisplayGroup: Identifiable, Equatable, Sendable {
    case text(id: String, text: String)
    case tools(id: String, tools: [AgentChatToolCall])

    public var id: String {
        switch self {
        case .text(let id, _): return id
        case .tools(let id, _): return id
        }
    }
}

public enum AgentChatParser {
    public static func isChatCapableAgent(_ agent: String?) -> Bool {
        guard let raw = agent?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return false
        }
        return raw == "agy" || raw == "antigravity" || raw == "antigravity-cli" || raw == "codex"
    }

    public static func groupAssistantBlocks(_ blocks: [AgentChatBlock], messageId: String = "m") -> [AssistantDisplayGroup] {
        var groups: [AssistantDisplayGroup] = []
        var pendingTools: [AgentChatToolCall] = []

        func flushTools() {
            guard !pendingTools.isEmpty else { return }
            let firstId = pendingTools[0].id
            groups.append(.tools(id: "\(messageId)-tools-\(firstId)", tools: pendingTools))
            pendingTools.removeAll(keepingCapacity: true)
        }

        for (idx, block) in blocks.enumerated() {
            switch block {
            case .text(let text):
                flushTools()
                groups.append(.text(id: "\(messageId)-text-\(idx)", text: text))
            case .toolCall(let tool):
                pendingTools.append(tool)
            }
        }
        flushTools()
        return groups
    }

    public static func parse(jsonData: Data) throws -> AgentChatSnapshot {
        guard let root = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw HerdrParserError.malformed("无效的 agent-chat JSON 响应")
        }
        if let ok = root["ok"] as? Bool, !ok {
            let err = nonNullString(root["error"]) ?? nonNullString(root["reason"]) ?? "读取对话失败"
            throw HerdrParserError.apiError(err)
        }

        let supported = (root["supported"] as? Bool) ?? false
        let provider = nonNullString(root["provider"]) ?? ""
        let state = nonNullString(root["state"]) ?? (supported ? "ready" : "unsupported")
        let agentStatus = nonNullString(root["agent_status"]) ?? "unknown"
        let reason = nonNullString(root["reason"])
        let hasMore = (root["has_more"] as? Bool) ?? false
        let rawMessages = (root["messages"] as? [[String: Any]]) ?? []
        let total = (root["total"] as? NSNumber)?.intValue ?? rawMessages.count

        var parsedMessages: [AgentChatMessage] = []
        parsedMessages.reserveCapacity(rawMessages.count)

        for (i, msgObj) in rawMessages.enumerated() {
            let msgId = nonNullString(msgObj["id"]) ?? "m-\(i)"
            let role = nonNullString(msgObj["role"]) ?? "assistant"
            let ts = nonNullString(msgObj["ts"])
            let rawBlocks = (msgObj["blocks"] as? [[String: Any]]) ?? []

            var blocks: [AgentChatBlock] = []
            blocks.reserveCapacity(rawBlocks.count)

            for (j, blk) in rawBlocks.enumerated() {
                let type = (blk["type"] as? String) ?? ""
                switch type {
                case "text":
                    if let text = blk["text"] as? String,
                       !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        blocks.append(.text(text))
                    }
                case "tool_call":
                    let tcId = nonNullString(blk["id"]) ?? "tc-\(i)-\(j)"
                    let name = nonNullString(blk["name"]) ?? "tool"
                    let summary = nonNullString(blk["summary"]) ?? name
                    let args = nonNullString(blk["args"])
                    let output = nonNullString(blk["output"])
                    let done = (blk["done"] as? Bool) ?? false
                    blocks.append(.toolCall(AgentChatToolCall(
                        id: tcId,
                        name: name,
                        summary: summary,
                        args: args,
                        output: output,
                        done: done
                    )))
                default:
                    break
                }
            }

            if !blocks.isEmpty {
                parsedMessages.append(AgentChatMessage(id: msgId, role: role, ts: ts, blocks: blocks))
            }
        }

        return AgentChatSnapshot(
            supported: supported,
            provider: provider,
            state: state,
            agentStatus: agentStatus,
            reason: reason,
            hasMore: hasMore,
            total: total,
            messages: parsedMessages
        )
    }

    private static func nonNullString(_ value: Any?) -> String? {
        guard let str = value as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased() == "null" {
            return nil
        }
        return str
    }
}
