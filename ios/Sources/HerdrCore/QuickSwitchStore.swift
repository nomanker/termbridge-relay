import Foundation

public struct CachedPaneSummary: Codable, Identifiable, Equatable, Sendable {
    public let paneId: String
    public let tabId: String?
    public let workspaceId: String
    public let workspaceLabel: String
    public let title: String
    public let agent: String?
    public let status: String

    public var id: String { paneId }

    public var displayTitle: String {
        if !title.isEmpty { return title }
        if let agent, !agent.isEmpty { return agent }
        return workspaceLabel.isEmpty ? paneId : workspaceLabel
    }

    public func toHerdrPane() -> HerdrPane {
        HerdrPane(
            paneId: paneId,
            tabId: tabId,
            workspaceId: workspaceId,
            workspaceLabel: workspaceLabel,
            title: title,
            subtitle: nil,
            agent: agent,
            status: status,
            cwd: nil,
            cols: 80,
            rows: 24,
            revision: 0
        )
    }

    public init(
        paneId: String,
        tabId: String?,
        workspaceId: String,
        workspaceLabel: String,
        title: String,
        agent: String?,
        status: String
    ) {
        self.paneId = paneId
        self.tabId = tabId
        self.workspaceId = workspaceId
        self.workspaceLabel = workspaceLabel
        self.title = title
        self.agent = agent
        self.status = status
    }
}

public struct CachedWorkspaceSummary: Codable, Identifiable, Equatable, Sendable {
    public let workspaceId: String
    public let label: String
    public let panes: [CachedPaneSummary]

    public var id: String { workspaceId }

    public init(workspaceId: String, label: String, panes: [CachedPaneSummary]) {
        self.workspaceId = workspaceId
        self.label = label
        self.panes = panes
    }
}

public struct CachedHostSnapshot: Codable, Identifiable, Equatable, Sendable {
    public let profileId: String
    public let hostId: String
    public let hostName: String
    public let updatedAtMs: Int64
    public let workspaces: [CachedWorkspaceSummary]

    public var id: String { "\(profileId)::\(hostId)" }
    public var key: String { id }

    public func toHerdrSnapshot() -> HerdrSnapshot {
        HerdrSnapshot(
            protocolVersion: 1,
            workspaces: workspaces.map { ws in
                HerdrWorkspace(
                    workspaceId: ws.workspaceId,
                    label: ws.label,
                    panes: ws.panes.map { $0.toHerdrPane() }
                )
            }
        )
    }

    public init(
        profileId: String,
        hostId: String,
        hostName: String,
        updatedAtMs: Int64,
        workspaces: [CachedWorkspaceSummary]
    ) {
        self.profileId = profileId
        self.hostId = hostId
        self.hostName = hostName
        self.updatedAtMs = updatedAtMs
        self.workspaces = workspaces
    }
}

public struct RecentTabEntry: Codable, Identifiable, Equatable, Sendable {
    public let profileId: String
    public let profileName: String
    public let hostId: String
    public let hostName: String
    public let workspaceId: String
    public let workspaceLabel: String
    public let paneId: String
    public let tabId: String?
    public let title: String
    public let agent: String?
    public let lastOpenedMs: Int64

    public var id: String { "\(profileId)::\(hostId)::\(paneId)" }

    public init(
        profileId: String,
        profileName: String,
        hostId: String,
        hostName: String,
        workspaceId: String,
        workspaceLabel: String,
        paneId: String,
        tabId: String?,
        title: String,
        agent: String?,
        lastOpenedMs: Int64
    ) {
        self.profileId = profileId
        self.profileName = profileName
        self.hostId = hostId
        self.hostName = hostName
        self.workspaceId = workspaceId
        self.workspaceLabel = workspaceLabel
        self.paneId = paneId
        self.tabId = tabId
        self.title = title
        self.agent = agent
        self.lastOpenedMs = lastOpenedMs
    }
}

public enum QuickSwitchStore {
    private static let snapshotsKey = "termbridge_quick_switch_v1_snapshots"
    private static let recentKey = "termbridge_quick_switch_v1_recent"
    private static let maxSnapshots = 24
    private static let maxRecent = 6

    public static func loadSnapshots(defaults: UserDefaults = .standard) -> [String: CachedHostSnapshot] {
        guard let data = defaults.data(forKey: snapshotsKey),
              let arr = try? JSONDecoder().decode([CachedHostSnapshot].self, from: data) else {
            return [:]
        }
        var dict: [String: CachedHostSnapshot] = [:]
        for item in arr {
            dict[item.key] = item
        }
        return dict
    }

    public static func saveSnapshots(_ snapshots: [String: CachedHostSnapshot], defaults: UserDefaults = .standard) {
        let trimmed = Array(snapshots.values.sorted { $0.updatedAtMs > $1.updatedAtMs }.prefix(maxSnapshots))
        if let data = try? JSONEncoder().encode(trimmed) {
            defaults.set(data, forKey: snapshotsKey)
        }
    }

    @discardableResult
    public static func upsertHostSnapshot(
        profileId: String,
        hostId: String,
        hostName: String,
        snapshot: HerdrSnapshot,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        defaults: UserDefaults = .standard
    ) -> [String: CachedHostSnapshot] {
        var map = loadSnapshots(defaults: defaults)
        let cached = CachedHostSnapshot(
            profileId: profileId,
            hostId: hostId,
            hostName: hostName,
            updatedAtMs: nowMs,
            workspaces: snapshot.workspaces.map { ws in
                CachedWorkspaceSummary(
                    workspaceId: ws.workspaceId,
                    label: ws.label,
                    panes: ws.panes.map { p in
                        CachedPaneSummary(
                            paneId: p.paneId,
                            tabId: p.tabId,
                            workspaceId: p.workspaceId,
                            workspaceLabel: p.workspaceLabel,
                            title: p.displayTitle,
                            agent: p.agent,
                            status: p.status
                        )
                    }
                )
            }
        )
        map[cached.key] = cached
        saveSnapshots(map, defaults: defaults)
        return loadSnapshots(defaults: defaults)
    }

    @discardableResult
    public static func pruneOfflineHosts(
        profileId: String,
        onlineHostIds: Set<String>,
        defaults: UserDefaults = .standard
    ) -> [String: CachedHostSnapshot] {
        var map = loadSnapshots(defaults: defaults)
        let before = map.count
        map = map.filter { _, value in
            value.profileId != profileId || onlineHostIds.contains(value.hostId)
        }
        if map.count != before {
            saveSnapshots(map, defaults: defaults)
        }
        return map
    }

    public static func loadRecentTabs(defaults: UserDefaults = .standard) -> [RecentTabEntry] {
        guard let data = defaults.data(forKey: recentKey),
              let arr = try? JSONDecoder().decode([RecentTabEntry].self, from: data) else {
            return []
        }
        return arr
    }

    @discardableResult
    public static func recordRecentTab(_ entry: RecentTabEntry, defaults: UserDefaults = .standard) -> [RecentTabEntry] {
        var list = loadRecentTabs(defaults: defaults)
        list.removeAll { $0.id == entry.id }
        list.insert(entry, at: 0)
        if list.count > maxRecent {
            list = Array(list.prefix(maxRecent))
        }
        if let data = try? JSONEncoder().encode(list) {
            defaults.set(data, forKey: recentKey)
        }
        return list
    }
}
