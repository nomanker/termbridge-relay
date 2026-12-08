import Foundation

public struct HerdrWorkspace: Identifiable, Equatable {
    public let workspaceId: String
    public let label: String
    public let panes: [HerdrPane]
    public var id: String { workspaceId }

    public init(workspaceId: String, label: String, panes: [HerdrPane]) {
        self.workspaceId = workspaceId
        self.label = label
        self.panes = panes
    }
}

public struct HerdrPane: Identifiable, Equatable {
    public let paneId: String
    public let tabId: String?
    public let workspaceId: String
    public let workspaceLabel: String
    public var title: String
    public let subtitle: String?
    public let agent: String?
    public let status: String
    public let cwd: String?
    public let cols: Int
    public let rows: Int
    public let revision: Int64

    public var id: String { paneId }

    public var displayTitle: String {
        if !title.isEmpty { return title }
        if let agent, !agent.isEmpty { return agent }
        return workspaceLabel.isEmpty ? paneId : workspaceLabel
    }

    public var shortCwd: String? {
        guard let cwd, !cwd.isEmpty else { return nil }
        let clean = cwd.hasSuffix("/") ? String(cwd.dropLast()) : cwd
        let parts = clean.split(separator: "/").map(String.init)
        if parts.count <= 2 { return clean }
        return "…/\(parts.suffix(2).joined(separator: "/"))"
    }

    public init(
        paneId: String,
        tabId: String? = nil,
        workspaceId: String,
        workspaceLabel: String,
        title: String,
        subtitle: String? = nil,
        agent: String?,
        status: String,
        cwd: String?,
        cols: Int,
        rows: Int,
        revision: Int64
    ) {
        self.paneId = paneId
        self.tabId = tabId
        self.workspaceId = workspaceId
        self.workspaceLabel = workspaceLabel
        self.title = title
        self.subtitle = subtitle
        self.agent = agent
        self.status = status
        self.cwd = cwd
        self.cols = cols
        self.rows = rows
        self.revision = revision
    }
}

public struct HerdrSnapshot: Equatable {
    public let protocolVersion: Int
    public let workspaces: [HerdrWorkspace]

    public init(protocolVersion: Int, workspaces: [HerdrWorkspace]) {
        self.protocolVersion = protocolVersion
        self.workspaces = workspaces
    }
}

public struct PaneReadResult: Equatable {
    public let text: String
    public let revision: Int64

    public init(text: String, revision: Int64) {
        self.text = text
        self.revision = revision
    }
}

public enum HerdrParserError: Error, LocalizedError {
    case apiError(String)
    case malformed(String)

    public var errorDescription: String? {
        switch self {
        case .apiError(let m): return m
        case .malformed(let m): return m
        }
    }
}

public enum HerdrParser {
    public static func parseSnapshot(jsonData: Data) throws -> HerdrSnapshot {
        guard let root = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw HerdrParserError.malformed("无效的 Herdr JSON 响应")
        }
        try checkOk(root)
        guard let result = root["result"] as? [String: Any],
              let snapshot = result["snapshot"] as? [String: Any] else {
            throw HerdrParserError.malformed("Herdr 响应缺少 snapshot")
        }

        let proto = snapshot["protocol"] as? Int ?? 1

        var workspaceOrder: [String] = []
        var workspaceLabels: [String: String] = [:]
        if let wsArr = snapshot["workspaces"] as? [[String: Any]] {
            for ws in wsArr {
                guard let id = ws["workspace_id"] as? String, !id.isEmpty else { continue }
                let label = (ws["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
                workspaceOrder.append(id)
                workspaceLabels[id] = label
            }
        }

        var tabsById: [String: [String: Any]] = [:]
        if let tabsArr = snapshot["tabs"] as? [[String: Any]] {
            for tab in tabsArr {
                if let tid = tab["tab_id"] as? String, !tid.isEmpty {
                    tabsById[tid] = tab
                }
            }
        }

        var agentsByPane: [String: [String: Any]] = [:]
        if let agentsArr = snapshot["agents"] as? [[String: Any]] {
            for a in agentsArr {
                if let pid = a["pane_id"] as? String, !pid.isEmpty {
                    agentsByPane[pid] = a
                }
            }
        }

        var sizesByPane: [String: (Int, Int)] = [:]
        if let layoutsArr = snapshot["layouts"] as? [[String: Any]] {
            for layout in layoutsArr {
                if let lpanes = layout["panes"] as? [[String: Any]] {
                    for lp in lpanes {
                        guard let pid = lp["pane_id"] as? String,
                              let rect = lp["rect"] as? [String: Any] else { continue }
                        sizesByPane[pid] = (rect["width"] as? Int ?? 80, rect["height"] as? Int ?? 24)
                    }
                }
            }
        }

        var grouped: [String: [HerdrPane]] = [:]
        if let panesArr = snapshot["panes"] as? [[String: Any]] {
            for p in panesArr {
                guard let paneId = p["pane_id"] as? String, !paneId.isEmpty else { continue }
                let wsId = (p["workspace_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "default"
                if workspaceLabels[wsId] == nil {
                    workspaceOrder.append(wsId)
                    workspaceLabels[wsId] = wsId
                }
                let wsLabel = workspaceLabels[wsId] ?? wsId
                let tabId = (p["tab_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                let tabInfo = tabId.flatMap { tabsById[$0] }
                let agentInfo = agentsByPane[paneId]

                let cwd = firstNonBlank([
                    p["foreground_cwd"] as? String,
                    agentInfo?["foreground_cwd"] as? String,
                    p["cwd"] as? String,
                    agentInfo?["cwd"] as? String,
                ])
                let agent = firstNonBlank([
                    p["display_agent"] as? String,
                    p["agent"] as? String,
                    agentInfo?["agent"] as? String,
                ])
                let tabLabel = firstNonBlank([
                    tabInfo?["label"] as? String,
                    tabInfo?["title"] as? String,
                    tabInfo?["name"] as? String,
                ])
                let terminalTitle = firstNonBlank([
                    p["terminal_title_stripped"] as? String,
                ])
                let resolvedTitle = firstNonBlank([
                    tabLabel,
                    p["label"] as? String,
                    p["title"] as? String,
                    agentInfo?["name"] as? String,
                    terminalTitle,
                    agent,
                ]) ?? "shell"
                let subtitle = terminalTitle.flatMap { t in
                    t.caseInsensitiveCompare(resolvedTitle) == .orderedSame ? nil : t
                }
                let status = firstNonBlank([
                    agentInfo?["agent_status"] as? String,
                    p["agent_status"] as? String,
                    tabInfo?["agent_status"] as? String,
                ]) ?? "idle"
                let (cols, rows) = sizesByPane[paneId] ?? (80, 24)
                let revision = (p["revision"] as? NSNumber)?.int64Value ?? 0

                let pane = HerdrPane(
                    paneId: paneId,
                    tabId: tabId,
                    workspaceId: wsId,
                    workspaceLabel: wsLabel,
                    title: resolvedTitle,
                    subtitle: subtitle,
                    agent: agent,
                    status: status,
                    cwd: cwd,
                    cols: cols,
                    rows: rows,
                    revision: revision
                )
                grouped[wsId, default: []].append(pane)
            }
        }

        let workspaces = workspaceOrder.compactMap { wsId -> HerdrWorkspace? in
            guard let panes = grouped[wsId], !panes.isEmpty else { return nil }
            return HerdrWorkspace(workspaceId: wsId, label: workspaceLabels[wsId] ?? wsId, panes: panes)
        }

        return HerdrSnapshot(protocolVersion: proto, workspaces: workspaces)
    }

    public static func parsePaneRead(jsonData: Data) throws -> PaneReadResult {
        guard let root = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw HerdrParserError.malformed("无效的 pane.read 响应")
        }
        try checkOk(root)
        guard let result = root["result"] as? [String: Any],
              let read = result["read"] as? [String: Any] else {
            throw HerdrParserError.malformed("pane.read 响应缺少 read")
        }
        let text = read["text"] as? String ?? ""
        let rev = (read["revision"] as? NSNumber)?.int64Value ?? 0
        return PaneReadResult(text: text, revision: rev)
    }

    public static func checkOk(_ root: [String: Any]) throws {
        if let ok = root["ok"] as? Bool, !ok {
            if let err = root["error"] as? [String: Any], let msg = err["message"] as? String, !msg.isEmpty {
                throw HerdrParserError.apiError(msg)
            }
            if let msg = root["error"] as? String, !msg.isEmpty {
                throw HerdrParserError.apiError(msg)
            }
            throw HerdrParserError.apiError("Herdr API 返回错误")
        }
        if let err = root["error"] as? [String: Any] {
            let msg = (err["message"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Herdr API 错误"
            throw HerdrParserError.apiError(msg)
        }
    }

    private static func firstNonBlank(_ candidates: [String?]) -> String? {
        for c in candidates {
            if let trimmed = c?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }
}
