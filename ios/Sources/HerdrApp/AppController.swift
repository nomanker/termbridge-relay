import Combine
import Foundation
import Network
import SwiftUI
import UIKit

enum AppScreen {
    case pairing
    case workspaces
    case pane
}

enum PaneReadMode {
    case live
    case history
}

enum AttachmentStatus {
    case uploading
    case ready
    case failed
}

struct PendingAttachment: Identifiable {
    let id = UUID()
    let displayName: String
    let thumbnail: UIImage?
    var status: AttachmentStatus = .uploading
    var remotePath: String? = nil
    var error: String? = nil
    var encodedBytes: Data? = nil
    var mime: String = "image/jpeg"
}

enum RemoteDownloadState {
    case downloading(Double?)
    case done(URL, String)
    case failed(String)
}

struct DesktopLaunchRequest: Identifiable, Equatable {
    let id = UUID()
    let config: PairingConfig
    let hostId: String
    let hostName: String
    var preferVnc: Bool = false
}

struct DevBrowserLaunchRequest: Identifiable, Equatable {
    let id = UUID()
    let config: PairingConfig
    let hostId: String
    let hostName: String
    let initialUrl: String
}

struct PaneViewerState {
    let host: RemoteHost
    var pane: HerdrPane
    var mode: PaneReadMode = .live
    var historyLines: Int = 200
    var compactMobile: Bool = true
    var mobileDocument = MobilePaneDocument(blocks: [])
    var detectedFiles: [DetectedFile] = []
    var downloads: [String: RemoteDownloadState] = [:]
    var rawAttributed = AttributedString("")
    var rawText: String = ""
    var revision: Int64 = -1
    var loading: Bool = true
    var sending: Bool = false
    var error: String? = nil
    var wrapLines: Bool = true
    var fontSize: CGFloat = 13.0
    var attachments: [PendingAttachment] = []
    var mobileWidthActive: Bool = false
    var mobileWidthCols: Int? = nil
    var desktopCols: Int? = nil
    var mobileWidthUpdating: Bool = false

    // Agent Chat mode state (v0.10.8 - v0.10.14)
    var chatMode: Bool = false
    var chatSnapshot: AgentChatSnapshot? = nil
    var chatLimit: Int = 24
    var chatLoading: Bool = false
    var pendingChatMessage: String? = nil
}

@MainActor
final class AppController: ObservableObject {
    @Published var screen: AppScreen = .pairing
    @Published var profiles: [PairingConfig] = [PairingConfig()]
    @Published var activeProfileId: String = ""
    @Published var config: PairingConfig = PairingConfig()
    @Published var discovery = RelayDiscoveryState()
    @Published var selectedHostId: String? = nil
    @Published var snapshot: HerdrSnapshot? = nil
    @Published var snapshotLoading: Bool = false
    @Published var snapshotError: String? = nil
    @Published var paneViewer: PaneViewerState? = nil
    @Published var remoteDiagEnabled: Bool = true
    @Published var latestReleaseTag: String? = nil
    @Published var latestReleaseURL: URL? = nil

    // Feature parity state (v0.10.12 - v0.11.0)
    @Published var preferChatMode: Bool = false
    @Published var lastOpenedPaneId: String? = nil
    @Published var cachedHostSnapshots: [String: CachedHostSnapshot] = [:]
    @Published var recentTabs: [RecentTabEntry] = []
    @Published var previewingProfileIds: Set<String> = []
    @Published var desktopLaunch: DesktopLaunchRequest? = nil
    @Published var devBrowserLaunch: DevBrowserLaunchRequest? = nil

    private let discoveryClient = RelayDiscoveryClient()
    private let diagHostClient = PhoneDiagHostClient()
    private var activeTunnel: HerdrTunnelClient?
    private var snapshotPollTask: Task<Void, Never>?
    private var panePollTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private let pathMonitor = NWPathMonitor()
    private var lastPathSummary: String? = nil
    private var inForeground: Bool = true
    private var lastSnapshotEtag: String? = nil
    private var lastPaneEtag: String? = nil
    private var lastChatEtag: String? = nil
    private var paneIdleStreak: Int = 0

    var diagHostId: String { diagHostClient.hostId }

    var herdrHosts: [RemoteHost] {
        discovery.hosts.filter { $0.isHerdrTunnel }
    }

    var selectedHost: RemoteHost? {
        discovery.hosts.first { $0.hostId == selectedHostId }
    }

    static var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.11.0"
    }

    init() {
        let store = PairingStore.loadStore()
        let saved = store.activeProfile
        self.profiles = store.profiles
        self.activeProfileId = store.activeProfileId
        self.config = saved
        self.screen = saved.isValid ? .workspaces : .pairing
        self.selectedHostId = saved.preferredHostId.isEmpty ? nil : saved.preferredHostId
        self.remoteDiagEnabled = AppDiagnostics.shared.isRemoteDiagEnabled
        self.preferChatMode = PairingStore.preferChatMode
        self.cachedHostSnapshots = QuickSwitchStore.loadSnapshots()
        self.recentTabs = QuickSwitchStore.loadRecentTabs()

        AppDiagnostics.shared.configure { [weak self] in
            guard let self else { return [:] }
            return [
                "screen": "\(self.screen)",
                "inForeground": self.inForeground,
                "connectionState": "\(self.discovery.connectionState)",
                "relayName": self.discovery.relayName,
                "onlineHosts": self.discovery.hosts.count,
                "selectedHostId": self.selectedHostId ?? "",
                "activePaneId": self.paneViewer?.pane.paneId ?? "",
                "chatMode": self.paneViewer?.chatMode ?? false,
                "diagHostId": self.diagHostClient.hostId,
                "lastDiscoveryError": self.discovery.error ?? "",
                "lastPaneError": self.paneViewer?.error ?? "",
            ]
        }
        AppDiagnostics.shared.info("APP", "initialized v\(Self.appVersion) (\(UIDevice.current.model) iOS \(UIDevice.current.systemVersion))")

        discoveryClient.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] disc in
                self?.handleDiscoveryUpdate(disc)
            }
            .store(in: &cancellables)

        startNetworkMonitor()

        if saved.isValid {
            discoveryClient.connect(config: saved)
            diagHostClient.configure(config: saved, enabled: remoteDiagEnabled)
            startSnapshotPolling()
        }
        checkGitHubRelease(silent: true)
    }

    // MARK: - Profile Management

    func applyConfig(_ newConfig: PairingConfig) {
        let cleaned = PairingConfig(
            id: newConfig.id,
            profileName: newConfig.profileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "默认" : newConfig.profileName.trimmingCharacters(in: .whitespacesAndNewlines),
            relayUrl: newConfig.relayUrl.trimmingCharacters(in: .whitespacesAndNewlines),
            discoveryUrl: newConfig.discoveryUrl.trimmingCharacters(in: .whitespacesAndNewlines),
            discoveryToken: newConfig.discoveryToken.trimmingCharacters(in: .whitespacesAndNewlines),
            secret: newConfig.secret.trimmingCharacters(in: .whitespacesAndNewlines),
            tlsPin: newConfig.normalizedPin,
            preferredHostId: newConfig.preferredHostId.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        var nextProfiles = profiles
        if let idx = nextProfiles.firstIndex(where: { $0.id == cleaned.id }) {
            nextProfiles[idx] = cleaned
        } else {
            nextProfiles.append(cleaned)
        }
        let nextStore = ProfileStoreState(profiles: nextProfiles, activeProfileId: cleaned.id)
        PairingStore.saveStore(nextStore)
        activateStore(nextStore, goToWorkspaces: true)
    }

    func importPairingConfig(_ parsed: PairingConfig) {
        let matchedIdx: Int? = {
            if !parsed.profileName.isEmpty && parsed.profileName != "默认",
               let idx = profiles.firstIndex(where: { $0.displayProfileName.caseInsensitiveCompare(parsed.profileName) == .orderedSame }) {
                return idx
            }
            if !config.isValid {
                return profiles.firstIndex(where: { $0.id == config.id })
            }
            return profiles.firstIndex(where: {
                $0.relayUrl == parsed.relayUrl && $0.discoveryUrl == parsed.discoveryUrl
            })
        }()

        var target = parsed
        if let idx = matchedIdx {
            let existing = profiles[idx]
            target.id = existing.id
            if parsed.profileName.isEmpty || parsed.profileName == "默认" {
                target.profileName = existing.profileName
            }
        } else if parsed.profileName.isEmpty || parsed.profileName == "默认" {
            target.profileName = parsed.usesDynamicDiscovery ? "动态中继" : "配置 \(profiles.count + 1)"
        }
        applyConfig(target)
    }

    func switchProfile(to profileId: String) {
        guard profileId != activeProfileId,
              let target = profiles.first(where: { $0.id == profileId }) else { return }
        let nextStore = ProfileStoreState(profiles: profiles, activeProfileId: target.id)
        PairingStore.saveStore(nextStore)
        activateStore(nextStore, goToWorkspaces: target.isValid && screen != .pairing)
    }

    func createNewProfile(defaultName: String = "公司内网") {
        let fresh = PairingConfig(profileName: defaultName)
        let nextStore = ProfileStoreState(profiles: profiles + [fresh], activeProfileId: fresh.id)
        PairingStore.saveStore(nextStore)
        activateStore(nextStore, goToWorkspaces: false)
    }

    func deleteProfile(_ profileId: String) {
        guard profiles.count > 1,
              let idx = profiles.firstIndex(where: { $0.id == profileId }) else {
            disconnectAndReset()
            return
        }
        var remaining = profiles
        remaining.remove(at: idx)
        let nextActive = remaining[min(idx, remaining.count - 1)]
        let nextStore = ProfileStoreState(profiles: remaining, activeProfileId: nextActive.id)
        PairingStore.saveStore(nextStore)
        activateStore(nextStore, goToWorkspaces: false)
    }

    private func activateStore(_ nextStore: ProfileStoreState, goToWorkspaces: Bool) {
        let active = nextStore.activeProfile
        Task { await EndpointResolver.shared.invalidateAll() }
        stopSnapshotPolling()
        stopPanePolling()
        closeActiveTunnel()
        diagHostClient.stop()
        discoveryClient.disconnect()

        profiles = nextStore.profiles
        activeProfileId = nextStore.activeProfileId
        config = active
        if goToWorkspaces && active.isValid {
            screen = .workspaces
        } else if !active.isValid {
            screen = .pairing
        }
        selectedHostId = active.preferredHostId.isEmpty ? nil : active.preferredHostId
        snapshot = nil
        snapshotError = nil
        snapshotLoading = false
        paneViewer = nil
        lastOpenedPaneId = nil
        lastSnapshotEtag = nil
        lastPaneEtag = nil
        lastChatEtag = nil

        if active.isValid {
            discoveryClient.connect(config: active)
            diagHostClient.configure(config: active, enabled: remoteDiagEnabled)
            startSnapshotPolling()
        }
    }

    func openPairing() {
        stopPanePolling()
        screen = .pairing
    }

    func closePairingIfConfigured() {
        if config.isValid {
            screen = .workspaces
            startSnapshotPolling()
        }
    }

    func disconnectAndReset() {
        Task { await EndpointResolver.shared.invalidateAll() }
        PairingStore.clear()
        stopSnapshotPolling()
        stopPanePolling()
        closeActiveTunnel()
        diagHostClient.stop()
        discoveryClient.disconnect()
        let fresh = PairingConfig()
        profiles = [fresh]
        activeProfileId = fresh.id
        config = fresh
        selectedHostId = nil
        snapshot = nil
        snapshotError = nil
        paneViewer = nil
        lastOpenedPaneId = nil
        screen = .pairing
    }

    func setRemoteDiagEnabled(_ enabled: Bool) {
        remoteDiagEnabled = enabled
        AppDiagnostics.shared.isRemoteDiagEnabled = enabled
        diagHostClient.configure(config: config, enabled: enabled)
    }

    func onScenePhaseChanged(_ active: Bool) {
        inForeground = active
        AppDiagnostics.shared.info("LIFE", active ? "app foreground" : "app background")
        if !active {
            stopPanePolling()
            stopSnapshotPolling()
            return
        }
        guard config.isValid else { return }
        discoveryClient.reconnectNowIfNeeded(reason: "foreground")
        diagHostClient.ensureConnectedNow()
        startSnapshotPolling()
        if screen == .pane, let viewer = paneViewer {
            if viewer.chatMode || viewer.mode == .live {
                startPanePolling(hostId: viewer.host.hostId, paneId: viewer.pane.paneId)
            }
        } else if selectedHostId != nil {
            refreshSnapshotNow()
        }
    }

    // MARK: - Remote Desktop & Dev Browser Launchers

    func openDesktop(host: RemoteHost? = nil, preferVnc: Bool = false) {
        guard let target = host ?? selectedHost else { return }
        desktopLaunch = DesktopLaunchRequest(
            config: config,
            hostId: target.hostId,
            hostName: target.name,
            preferVnc: preferVnc
        )
    }

    func openDevBrowser(host: RemoteHost? = nil, initialUrl: String = "") {
        guard let target = host ?? selectedHost ?? paneViewer?.host else { return }
        devBrowserLaunch = DevBrowserLaunchRequest(
            config: config,
            hostId: target.hostId,
            hostName: target.name,
            initialUrl: initialUrl
        )
    }

    func openUrl(_ rawUrl: String) {
        if let normalized = DevUrlPolicy.normalize(rawUrl) {
            openDevBrowser(initialUrl: normalized)
            return
        }
        if let url = URL(string: rawUrl) {
            UIApplication.shared.open(url)
        }
    }

    // MARK: - Hosts, Workspaces & Swipe-to-Close

    func selectHost(_ host: RemoteHost) {
        guard host.isHerdrTunnel else { return }
        if selectedHostId == host.hostId && snapshot != nil {
            refreshSnapshotNow()
            return
        }
        closeActiveTunnel()
        selectedHostId = host.hostId
        lastSnapshotEtag = nil
        snapshot = cachedHostSnapshots["\(activeProfileId)::\(host.hostId)"]?.toHerdrSnapshot()
        snapshotError = nil
        snapshotLoading = snapshot == nil
        refreshSnapshotNow()
    }

    func refreshSnapshotNow() {
        guard let hostId = selectedHostId else { return }
        Task { await loadSnapshot(hostId: hostId, showSpinner: snapshot == nil) }
    }

    func createWorkspace(label: String, cwd: String, openAfterCreate: Bool = true) {
        guard let hostId = selectedHostId else { return }
        Task {
            do {
                let tunnel = await getOrCreateTunnel(hostId: hostId)
                let createdRef = try await tunnel.createWorkspace(label: label, cwd: cwd)
                let snap = try await tunnel.snapshot()
                guard selectedHostId == hostId else { return }
                applySnapshot(snap, hostId: hostId)
                if openAfterCreate {
                    let target = snap.workspaces.flatMap(\.panes)
                        .first { $0.paneId == createdRef || (createdRef != nil && $0.tabId == createdRef) }
                        ?? snap.workspaces.last?.panes.last
                    if let target {
                        openPane(target)
                    }
                }
            } catch {
                closeActiveTunnel()
                snapshotError = "新建工作区失败: \(error.localizedDescription)"
            }
        }
    }

    func renameWorkspace(workspaceId: String, newLabel: String) {
        let cleaned = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, let hostId = selectedHostId else { return }
        Task {
            do {
                let tunnel = await getOrCreateTunnel(hostId: hostId)
                try await tunnel.renameWorkspace(workspaceId: workspaceId, label: cleaned)
                lastSnapshotEtag = nil
                await loadSnapshot(hostId: hostId, showSpinner: false)
            } catch {
                closeActiveTunnel()
                snapshotError = "重命名工作区失败: \(error.localizedDescription)"
            }
        }
    }

    func closeWorkspace(workspaceId: String) {
        guard let hostId = selectedHostId else { return }
        Task {
            do {
                let tunnel = await getOrCreateTunnel(hostId: hostId)
                try await tunnel.closeWorkspace(workspaceId: workspaceId)
                lastSnapshotEtag = nil
                await loadSnapshot(hostId: hostId, showSpinner: false)
            } catch {
                closeActiveTunnel()
                snapshotError = "关闭工作区失败: \(error.localizedDescription)"
            }
        }
    }

    func createTab(workspaceId: String, label: String, cwd: String, openAfterCreate: Bool = true) {
        guard let hostId = selectedHostId else { return }
        let existingIds = Set(snapshot?.workspaces.flatMap(\.panes).map(\.paneId) ?? [])
        Task {
            do {
                let tunnel = await getOrCreateTunnel(hostId: hostId)
                let createdRef = try await tunnel.createTab(workspaceId: workspaceId, label: label, cwd: cwd)
                let snap = try await tunnel.snapshot()
                guard selectedHostId == hostId else { return }
                applySnapshot(snap, hostId: hostId)
                if openAfterCreate {
                    let wsPanes = snap.workspaces.first(where: { $0.workspaceId == workspaceId })?.panes ?? []
                    let target = wsPanes.first { $0.paneId == createdRef || (createdRef != nil && $0.tabId == createdRef) }
                        ?? wsPanes.first { !existingIds.contains($0.paneId) }
                        ?? wsPanes.last
                    if let target {
                        openPane(target)
                    }
                }
            } catch {
                closeActiveTunnel()
                snapshotError = "新建 Tab 失败: \(error.localizedDescription)"
            }
        }
    }

    func renameTab(pane: HerdrPane, newLabel: String) {
        let cleaned = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, let hostId = paneViewer?.host.hostId ?? selectedHostId else { return }
        Task {
            do {
                let tunnel = await getOrCreateTunnel(hostId: hostId)
                try await tunnel.renameTabOrPane(tabId: pane.tabId, paneId: pane.paneId, label: cleaned)
                if var v = paneViewer,
                   (v.pane.paneId == pane.paneId || (pane.tabId != nil && v.pane.tabId == pane.tabId)) {
                    v.pane.title = cleaned
                    paneViewer = v
                }
                lastSnapshotEtag = nil
                await loadSnapshot(hostId: hostId, showSpinner: false)
            } catch {
                closeActiveTunnel()
                let err = "重命名 Tab 失败: \(error.localizedDescription)"
                snapshotError = err
                paneViewer?.error = err
            }
        }
    }

    func closeTab(pane: HerdrPane) {
        guard let hostId = selectedHostId else { return }
        Task {
            do {
                let tunnel = await getOrCreateTunnel(hostId: hostId)
                try await tunnel.closeTabOrPane(tabId: pane.tabId, paneId: pane.paneId)
                lastSnapshotEtag = nil
                await loadSnapshot(hostId: hostId, showSpinner: false)
            } catch {
                closeActiveTunnel()
                snapshotError = "关闭 Tab 失败: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Pane & Agent Chat Mode

    func isChatCapablePane(_ pane: HerdrPane) -> Bool {
        AgentChatParser.isChatCapableAgent(pane.agent)
    }

    func openPane(_ pane: HerdrPane) {
        guard let host = selectedHost else { return }
        lastPaneEtag = nil
        lastChatEtag = nil
        paneIdleStreak = 0
        lastOpenedPaneId = pane.paneId

        let openInChat = preferChatMode && isChatCapablePane(pane)
        recordRecent(profile: config, host: host, pane: pane)

        screen = .pane
        paneViewer = PaneViewerState(
            host: host,
            pane: pane,
            historyLines: 200,
            loading: !openInChat,
            chatMode: openInChat,
            chatLimit: 24,
            chatLoading: openInChat
        )
        startPanePolling(hostId: host.hostId, paneId: pane.paneId)
        refreshPaneWidthStatus(hostId: host.hostId, paneId: pane.paneId)
    }

    func closePane() {
        stopPanePolling()
        paneViewer = nil
        screen = .workspaces
        if let hostId = selectedHostId {
            Task { await loadSnapshot(hostId: hostId, showSpinner: false) }
        }
    }

    func toggleChatMode() {
        guard var v = paneViewer else { return }
        let nextChat = !v.chatMode
        if nextChat || isChatCapablePane(v.pane) {
            preferChatMode = nextChat
            PairingStore.preferChatMode = nextChat
        }
        lastPaneEtag = nil
        lastChatEtag = nil
        paneIdleStreak = 0
        v.chatMode = nextChat
        v.chatLoading = nextChat && v.chatSnapshot == nil
        v.loading = !nextChat && v.rawText.isEmpty
        v.error = nil
        paneViewer = v

        if nextChat {
            if panePollTask == nil {
                startPanePolling(hostId: v.host.hostId, paneId: v.pane.paneId)
            } else {
                refreshPaneNow()
            }
        } else {
            if v.mode == .live && panePollTask == nil {
                startPanePolling(hostId: v.host.hostId, paneId: v.pane.paneId)
            } else {
                refreshPaneNow()
            }
        }
    }

    func loadMoreChatMessages() {
        guard var v = paneViewer else { return }
        let nextLimit: Int
        if v.chatLimit < 60 {
            nextLimit = 60
        } else if v.chatLimit < 120 {
            nextLimit = 120
        } else {
            nextLimit = 200
        }
        lastChatEtag = nil
        v.chatLimit = nextLimit
        v.chatLoading = true
        v.error = nil
        paneViewer = v
        Task {
            _ = await fetchAgentChatOnce(hostId: v.host.hostId, paneId: v.pane.paneId, limit: nextLimit)
        }
    }

    func toggleCompactMobile() {
        lastPaneEtag = nil
        paneIdleStreak = 0
        paneViewer?.compactMobile.toggle()
        refreshPaneNow()
    }

    func toggleMobileWidth(targetCols: Int) {
        guard let v = paneViewer, !v.mobileWidthUpdating else { return }
        let hostId = v.host.hostId
        let paneId = v.pane.paneId
        let enableMobile = !v.mobileWidthActive
        paneViewer?.mobileWidthUpdating = true
        paneViewer?.error = nil

        Task {
            do {
                let tunnel = await getOrCreateTunnel(hostId: hostId)
                let clamped = min(68, max(40, targetCols))
                let status = enableMobile
                    ? try await tunnel.setPaneWidth(paneId: paneId, cols: clamped)
                    : try await tunnel.restorePaneWidth(paneId: paneId)
                lastPaneEtag = nil
                paneIdleStreak = 0
                if var cur = paneViewer, cur.pane.paneId == paneId {
                    cur.mobileWidthActive = status.mobileActive
                    cur.mobileWidthCols = status.cols > 0 ? status.cols : nil
                    cur.desktopCols = status.desktopCols > 0 ? status.desktopCols : nil
                    cur.mobileWidthUpdating = false
                    cur.error = nil
                    paneViewer = cur
                }
                try? await Task.sleep(nanoseconds: 180_000_000)
                refreshPaneNow()
                try? await Task.sleep(nanoseconds: 420_000_000)
                refreshPaneNow()
            } catch {
                let raw = error.localizedDescription
                let friendly = raw.lowercased().contains("unsupported tunnel target")
                    ? "Mac 端版本较旧，请先将 Mac 版更新至 v0.10.6+"
                    : "切换手机宽度失败: \(raw)"
                if var cur = paneViewer, cur.pane.paneId == paneId {
                    cur.mobileWidthUpdating = false
                    cur.error = friendly
                    paneViewer = cur
                }
            }
        }
    }

    private func refreshPaneWidthStatus(hostId: String, paneId: String) {
        Task {
            let tunnel = await getOrCreateTunnel(hostId: hostId)
            if let status = try? await tunnel.getPaneWidthStatus(paneId: paneId),
               var cur = paneViewer, cur.pane.paneId == paneId {
                cur.mobileWidthActive = status.mobileActive
                cur.mobileWidthCols = status.cols > 0 ? status.cols : nil
                cur.desktopCols = status.desktopCols > 0 ? status.desktopCols : nil
                paneViewer = cur
            }
        }
    }

    func toggleWrapLines() {
        paneViewer?.wrapLines.toggle()
    }

    func adjustFontSize(_ delta: CGFloat) {
        guard var v = paneViewer else { return }
        v.fontSize = min(20, max(9.5, v.fontSize + delta))
        paneViewer = v
    }

    func togglePaneMode() {
        guard var v = paneViewer else { return }
        lastPaneEtag = nil
        paneIdleStreak = 0
        v.chatMode = false
        v.mode = (v.mode == .live) ? .history : .live
        v.historyLines = (v.mode == .history) ? max(v.historyLines, 800) : 200
        v.loading = true
        v.error = nil
        paneViewer = v
        if v.mode == .history {
            stopPanePolling()
            Task { await fetchPaneOnce(hostId: v.host.hostId, paneId: v.pane.paneId, mode: .history, lines: v.historyLines) }
        } else {
            startPanePolling(hostId: v.host.hostId, paneId: v.pane.paneId)
        }
    }

    func loadMoreHistory() {
        guard var v = paneViewer else { return }
        lastPaneEtag = nil
        let next = v.historyLines < 800 ? 800 : (v.historyLines < 1600 ? 1600 : 3000)
        v.mode = .history
        v.historyLines = next
        v.loading = true
        v.error = nil
        paneViewer = v
        stopPanePolling()
        Task { _ = await fetchPaneOnce(hostId: v.host.hostId, paneId: v.pane.paneId, mode: .history, lines: next) }
    }

    func refreshPaneNow() {
        guard let v = paneViewer else { return }
        lastPaneEtag = nil
        lastChatEtag = nil
        paneIdleStreak = 0
        if v.chatMode {
            Task { _ = await fetchAgentChatOnce(hostId: v.host.hostId, paneId: v.pane.paneId, limit: v.chatLimit) }
        } else {
            Task { _ = await fetchPaneOnce(hostId: v.host.hostId, paneId: v.pane.paneId, mode: v.mode, lines: v.historyLines) }
        }
    }

    // MARK: - Radial Quick Switcher (Cross-Environment Jump & Background Preview)

    func refreshProfilePreview(profileId: String, force: Bool = false) {
        guard let target = profiles.first(where: { $0.id == profileId }), target.isValid else { return }
        if previewingProfileIds.contains(profileId) { return }
        if !force {
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let freshest = cachedHostSnapshots.values
                .filter { $0.profileId == profileId }
                .map(\.updatedAtMs)
                .max() ?? 0
            if freshest > 0 && nowMs - freshest < 20_000 {
                return
            }
        }

        previewingProfileIds.insert(profileId)
        Task {
            defer { previewingProfileIds.remove(profileId) }
            let hosts = await RelayDiscoveryClient.fetchHostsOnce(config: target, timeoutSeconds: 5.0)
            if !hosts.isEmpty {
                let onlineIds = Set(hosts.map(\.hostId))
                cachedHostSnapshots = QuickSwitchStore.pruneOfflineHosts(profileId: profileId, onlineHostIds: onlineIds)
            }
            for host in hosts.prefix(3) {
                let tempTunnel = HerdrTunnelClient(config: target, hostId: host.hostId, enablePing: false)
                if let snap = try? await tempTunnel.snapshot() {
                    cachedHostSnapshots = QuickSwitchStore.upsertHostSnapshot(
                        profileId: profileId,
                        hostId: host.hostId,
                        hostName: host.name,
                        snapshot: snap
                    )
                }
                await tempTunnel.close()
            }
        }
    }

    func jumpToTab(profileId: String, hostId: String, hostName: String, pane: HerdrPane) {
        guard let targetProfile = profiles.first(where: { $0.id == profileId }) else { return }

        // Fast path: same profile and same active host
        if profileId == activeProfileId,
           hostId == selectedHostId,
           selectedHost != nil {
            let freshPane = snapshot?.workspaces.flatMap(\.panes).first(where: { $0.paneId == pane.paneId }) ?? pane
            openPane(freshPane)
            return
        }

        let switchingProfile = (profileId != activeProfileId)
        stopPanePolling()
        closeActiveTunnel()
        lastPaneEtag = nil
        lastChatEtag = nil
        lastSnapshotEtag = nil
        paneIdleStreak = 0

        if switchingProfile {
            Task { await EndpointResolver.shared.invalidateAll() }
            stopSnapshotPolling()
            diagHostClient.stop()
            discoveryClient.disconnect()
            let nextStore = ProfileStoreState(profiles: profiles, activeProfileId: targetProfile.id)
            PairingStore.saveStore(nextStore)
            activeProfileId = targetProfile.id
            config = targetProfile
        }

        let targetHost = RemoteHost(hostId: hostId, name: hostName.isEmpty ? hostId : hostName)
        selectedHostId = hostId
        snapshot = cachedHostSnapshots["\(profileId)::\(hostId)"]?.toHerdrSnapshot()
        snapshotError = nil
        snapshotLoading = false

        let openInChat = preferChatMode && isChatCapablePane(pane)
        lastOpenedPaneId = pane.paneId
        recordRecent(profile: targetProfile, host: targetHost, pane: pane)

        screen = .pane
        paneViewer = PaneViewerState(
            host: targetHost,
            pane: pane,
            historyLines: 200,
            loading: !openInChat,
            chatMode: openInChat,
            chatLimit: 24,
            chatLoading: openInChat
        )

        if switchingProfile && targetProfile.isValid {
            discoveryClient.connect(config: targetProfile)
            diagHostClient.configure(config: targetProfile, enabled: remoteDiagEnabled)
            startSnapshotPolling()
        }

        startPanePolling(hostId: hostId, paneId: pane.paneId)
        refreshPaneWidthStatus(hostId: hostId, paneId: pane.paneId)
        Task { await loadSnapshot(hostId: hostId, showSpinner: false) }
    }

    private func recordRecent(profile: PairingConfig, host: RemoteHost, pane: HerdrPane) {
        let entry = RecentTabEntry(
            profileId: profile.id,
            profileName: profile.displayProfileName,
            hostId: host.hostId,
            hostName: host.name,
            workspaceId: pane.workspaceId,
            workspaceLabel: pane.workspaceLabel,
            paneId: pane.paneId,
            tabId: pane.tabId,
            title: pane.displayTitle,
            agent: pane.agent,
            lastOpenedMs: Int64(Date().timeIntervalSince1970 * 1000)
        )
        recentTabs = QuickSwitchStore.recordRecentTab(entry)
    }

    // MARK: - Messaging & Keys

    func sendComposerMessage(_ text: String, pressEnter: Bool = true) {
        guard let v = paneViewer else { return }
        let uploading = v.attachments.filter { $0.status == .uploading }.count
        if uploading > 0 {
            paneViewer?.error = "还有 \(uploading) 张图片正在上传，请稍候 1 秒"
            return
        }

        let ready = v.attachments.filter { $0.status == .ready && !($0.remotePath ?? "").isEmpty }
        let pathsPart = ready.compactMap(\.remotePath).joined(separator: " ")
        let finalPayload: String
        if !pathsPart.isEmpty && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finalPayload = "\(pathsPart) \(text)"
        } else if !pathsPart.isEmpty {
            finalPayload = pathsPart
        } else {
            finalPayload = text
        }

        let sentIds = Set(ready.map(\.id))
        paneViewer?.sending = true
        paneViewer?.error = nil
        paneViewer?.attachments.removeAll { sentIds.contains($0.id) }
        if v.chatMode && !finalPayload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            paneViewer?.pendingChatMessage = finalPayload
            lastChatEtag = nil
        }

        let hostId = v.host.hostId
        let paneId = v.pane.paneId
        let mode = v.mode
        let lines = v.historyLines
        let inChat = v.chatMode
        let chatLimit = v.chatLimit

        Task {
            do {
                let tunnel = await getOrCreateTunnel(hostId: hostId)
                try await tunnel.sendText(paneId: paneId, text: finalPayload, pressEnter: pressEnter)
                paneIdleStreak = 0
                if inChat {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    _ = await fetchAgentChatOnce(hostId: hostId, paneId: paneId, limit: chatLimit)
                } else {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    _ = await fetchPaneOnce(hostId: hostId, paneId: paneId, mode: mode, lines: lines)
                }
            } catch {
                closeActiveTunnel()
                paneViewer?.pendingChatMessage = nil
                paneViewer?.error = error.localizedDescription
            }
            paneViewer?.sending = false
        }
    }

    func sendKey(_ key: String) {
        guard let v = paneViewer else { return }
        paneViewer?.sending = true
        paneViewer?.error = nil
        let hostId = v.host.hostId
        let paneId = v.pane.paneId
        let mode = v.mode
        let lines = v.historyLines
        Task {
            do {
                let tunnel = await getOrCreateTunnel(hostId: hostId)
                try await tunnel.sendKeys(paneId: paneId, keys: [key])
                paneIdleStreak = 0
                try? await Task.sleep(nanoseconds: 120_000_000)
                _ = await fetchPaneOnce(hostId: hostId, paneId: paneId, mode: mode, lines: lines)
            } catch {
                closeActiveTunnel()
                paneViewer?.error = error.localizedDescription
            }
            paneViewer?.sending = false
        }
    }

    // MARK: - Image Attachments

    func attachImage(_ image: UIImage, name: String = "photo.jpg") {
        guard let v = paneViewer else { return }
        let (data, mime) = encodeImage(image)
        guard !data.isEmpty else {
            paneViewer?.error = "无法编码所选图片"
            return
        }
        let thumb = scaleImage(image, maxDimension: 160)
        let att = PendingAttachment(
            displayName: name,
            thumbnail: thumb,
            status: .uploading,
            encodedBytes: data,
            mime: mime
        )
        paneViewer?.attachments.append(att)
        if (paneViewer?.attachments.count ?? 0) > 6 {
            paneViewer?.attachments.removeFirst()
        }
        paneViewer?.error = nil
        runAttachmentUpload(hostId: v.host.hostId, attachmentId: att.id, bytes: data, mime: mime, name: name)
    }

    func removeAttachment(_ id: UUID) {
        paneViewer?.attachments.removeAll { $0.id == id }
    }

    func retryAttachment(_ id: UUID) {
        guard let v = paneViewer,
              let att = v.attachments.first(where: { $0.id == id }),
              let bytes = att.encodedBytes else { return }
        updateAttachment(id) { $0.status = .uploading; $0.error = nil }
        paneViewer?.error = nil
        runAttachmentUpload(hostId: v.host.hostId, attachmentId: id, bytes: bytes, mime: att.mime, name: att.displayName)
    }

    private func runAttachmentUpload(hostId: String, attachmentId: UUID, bytes: Data, mime: String, name: String) {
        Task {
            var lastErr: Error?
            for attempt in 0...1 {
                do {
                    let tunnel = await getOrCreateTunnel(hostId: hostId)
                    let path = try await tunnel.uploadImage(bytes: bytes, mime: mime, name: name)
                    updateAttachment(attachmentId) {
                        $0.status = .ready
                        $0.remotePath = path
                        $0.error = nil
                        $0.encodedBytes = nil
                    }
                    return
                } catch {
                    lastErr = error
                    closeActiveTunnel()
                    if attempt == 0 {
                        try? await Task.sleep(nanoseconds: 450_000_000)
                    }
                }
            }
            let msg = lastErr?.localizedDescription ?? "上传失败"
            updateAttachment(attachmentId) {
                $0.status = .failed
                $0.error = msg
            }
            paneViewer?.error = "图片上传失败（点红色缩略图可重试）: \(msg)"
        }
    }

    private func updateAttachment(_ id: UUID, mutate: (inout PendingAttachment) -> Void) {
        guard var v = paneViewer, let idx = v.attachments.firstIndex(where: { $0.id == id }) else { return }
        mutate(&v.attachments[idx])
        paneViewer = v
    }

    // MARK: - Remote File Download

    func downloadRemoteFile(_ remotePath: String) {
        guard let v = paneViewer else { return }
        let cleaned = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        if case .downloading = v.downloads[cleaned] { return }

        let hostId = v.host.hostId
        let activeCfg = config
        paneViewer?.downloads[cleaned] = .downloading(nil)

        Task {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tb-downloads", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let tmpURL = dir.appendingPathComponent("dl-\(UUID().uuidString.prefix(8)).tmp")

            var lastErr: Error?
            for attempt in 0...1 {
                let dlTunnel = HerdrTunnelClient(config: activeCfg, hostId: hostId, enablePing: false)
                do {
                    let meta = try await dlTunnel.downloadFile(remotePath: cleaned, destURL: tmpURL) { [weak self] rec, tot in
                        let prog = tot > 0 ? min(1.0, max(0.0, Double(rec) / Double(tot))) : nil
                        Task { @MainActor [weak self] in
                            self?.paneViewer?.downloads[cleaned] = .downloading(prog)
                        }
                    }
                    await dlTunnel.close()
                    let safeName = meta.name.replacingOccurrences(of: #"[/\\:*?"<>|]"#, with: "_", options: .regularExpression)
                    let finalURL = dir.appendingPathComponent(safeName.isEmpty ? "download.bin" : safeName)
                    try? FileManager.default.removeItem(at: finalURL)
                    try FileManager.default.moveItem(at: tmpURL, to: finalURL)
                    paneViewer?.downloads[cleaned] = .done(finalURL, meta.name)
                    return
                } catch {
                    await dlTunnel.close()
                    lastErr = error
                    try? FileManager.default.removeItem(at: tmpURL)
                    if attempt == 0 {
                        try? await Task.sleep(nanoseconds: 500_000_000)
                    }
                }
            }
            paneViewer?.downloads[cleaned] = .failed(lastErr?.localizedDescription ?? "下载失败")
        }
    }

    // MARK: - Update Check (GitHub Releases)

    func checkGitHubRelease(silent: Bool) {
        Task {
            guard let url = URL(string: "https://github.com/nomanker/termbridge-relay/releases/latest") else { return }
            var req = URLRequest(url: url)
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue("TermBridgeHerdr-iOS/\(Self.appVersion)", forHTTPHeaderField: "User-Agent")
            req.timeoutInterval = 12
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return }
                let tag: String?
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let t = json["tag_name"] as? String, !t.isEmpty {
                    tag = t
                } else if let finalURL = http.url?.absoluteString,
                          let range = finalURL.range(of: "/releases/tag/") {
                    tag = String(finalURL[range.upperBound...])
                        .components(separatedBy: CharacterSet(charactersIn: "?#/"))
                        .first
                } else {
                    tag = nil
                }
                guard let tag, !tag.isEmpty else { return }
                let remoteVer = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
                if Self.isNewer(remote: remoteVer, current: Self.appVersion) {
                    latestReleaseTag = tag
                    latestReleaseURL = URL(string: "https://github.com/nomanker/termbridge-relay/releases/tag/\(tag)")
                } else if !silent {
                    latestReleaseTag = nil
                }
            } catch {
                // ignore silently
            }
        }
    }

    // MARK: - Polling & Discovery

    private func handleDiscoveryUpdate(_ disc: RelayDiscoveryState) {
        let prevSelected = selectedHostId
        let prevSnap = snapshot
        discovery = disc

        let herdr = disc.hosts.filter(\.isHerdrTunnel)
        if disc.connectionState == .connected {
            let onlineIds = Set(herdr.map(\.hostId))
            cachedHostSnapshots = QuickSwitchStore.pruneOfflineHosts(
                profileId: activeProfileId,
                onlineHostIds: onlineIds
            )
        }

        let stillOnline = prevSelected != nil && herdr.contains { $0.hostId == prevSelected }

        let nextSelected: String?
        if stillOnline {
            nextSelected = prevSelected
        } else if !herdr.isEmpty {
            let pref = config.preferredHostId
            nextSelected = herdr.first { $0.hostId == pref }?.hostId ?? herdr.first?.hostId
        } else {
            nextSelected = nil
        }

        let hostChanged = nextSelected != prevSelected
        if hostChanged {
            closeActiveTunnel()
            selectedHostId = nextSelected
            lastSnapshotEtag = nil
            snapshot = nextSelected.flatMap { cachedHostSnapshots["\(activeProfileId)::\($0)"]?.toHerdrSnapshot() }
            snapshotError = nil
        }

        if let hostId = nextSelected, (hostChanged || prevSnap == nil) {
            Task { await loadSnapshot(hostId: hostId, showSpinner: prevSnap == nil && snapshot == nil) }
        }
    }

    private func startSnapshotPolling() {
        snapshotPollTask?.cancel()
        snapshotPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                guard !Task.isCancelled, let self else { break }
                if self.screen == .workspaces,
                   self.discovery.connectionState == .connected,
                   let hostId = self.selectedHostId {
                    await self.loadSnapshot(hostId: hostId, showSpinner: false)
                }
            }
        }
    }

    private func stopSnapshotPolling() {
        snapshotPollTask?.cancel()
        snapshotPollTask = nil
    }

    private func startPanePolling(hostId: String, paneId: String) {
        panePollTask?.cancel()
        paneIdleStreak = 0
        panePollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let v = self.paneViewer, v.pane.paneId == paneId else { break }
                let changed: Bool
                if v.chatMode {
                    changed = await self.fetchAgentChatOnce(hostId: hostId, paneId: paneId, limit: v.chatLimit)
                } else if v.mode == .live {
                    changed = await self.fetchPaneOnce(hostId: hostId, paneId: paneId, mode: .live, lines: v.historyLines)
                } else {
                    break
                }
                if changed {
                    self.paneIdleStreak = 0
                } else {
                    self.paneIdleStreak = min(self.paneIdleStreak + 1, 100)
                }
                let delayNs: UInt64
                if self.paneIdleStreak == 0 {
                    delayNs = v.chatMode ? 850_000_000 : 650_000_000
                } else if self.paneIdleStreak < 5 {
                    delayNs = v.chatMode ? 1_400_000_000 : 1_100_000_000
                } else if self.paneIdleStreak < 12 {
                    delayNs = 2_200_000_000
                } else {
                    delayNs = 3_200_000_000
                }
                try? await Task.sleep(nanoseconds: delayNs)
            }
        }
    }

    private func stopPanePolling() {
        panePollTask?.cancel()
        panePollTask = nil
    }

    private func applySnapshot(_ snap: HerdrSnapshot, hostId: String) {
        snapshot = snap
        snapshotLoading = false
        snapshotError = nil
        let hostName = discovery.hosts.first(where: { $0.hostId == hostId })?.name ?? hostId
        cachedHostSnapshots = QuickSwitchStore.upsertHostSnapshot(
            profileId: activeProfileId,
            hostId: hostId,
            hostName: hostName,
            snapshot: snap
        )
        if var v = paneViewer,
           let fresh = snap.workspaces.flatMap(\.panes).first(where: { $0.paneId == v.pane.paneId }) {
            v.pane = fresh
            paneViewer = v
        }
    }

    private func loadSnapshot(hostId: String, showSpinner: Bool) async {
        if showSpinner {
            lastSnapshotEtag = nil
            snapshotLoading = true
            snapshotError = nil
        }
        do {
            let tunnel = await getOrCreateTunnel(hostId: hostId)
            let smart = try await tunnel.snapshotSmart(ifNoneMatch: showSpinner ? nil : lastSnapshotEtag)
            if let etag = smart.etag { lastSnapshotEtag = etag }
            if smart.notModified {
                snapshotLoading = false
                snapshotError = nil
                return
            }
            guard let snap = smart.snapshot, selectedHostId == hostId else { return }
            applySnapshot(snap, hostId: hostId)
        } catch {
            closeActiveTunnel()
            guard selectedHostId == hostId else { return }
            snapshotLoading = false
            snapshotError = error.localizedDescription
        }
    }

    @discardableResult
    private func fetchAgentChatOnce(hostId: String, paneId: String, limit: Int) async -> Bool {
        do {
            let tunnel = await getOrCreateTunnel(hostId: hostId)
            let smart = try await tunnel.readAgentChatSmart(paneId: paneId, limit: limit, ifNoneMatch: lastChatEtag)
            if let etag = smart.etag { lastChatEtag = etag }
            if smart.notModified {
                if paneViewer?.chatLoading == true {
                    paneViewer?.chatLoading = false
                    paneViewer?.error = nil
                }
                return false
            }
            guard let chatSnap = smart.snapshot,
                  var current = paneViewer,
                  current.pane.paneId == paneId,
                  current.chatMode else {
                return false
            }

            // Reconcile optimistic pending user message against last 4 turns
            if let pending = current.pendingChatMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !pending.isEmpty {
                let matched = chatSnap.messages.suffix(4).contains { msg in
                    guard msg.role.lowercased() == "user" else { return false }
                    return msg.blocks.contains { blk in
                        if case .text(let t) = blk {
                            let tt = t.trimmingCharacters(in: .whitespacesAndNewlines)
                            return tt.contains(pending) || pending.contains(tt)
                        }
                        return false
                    }
                }
                if matched {
                    current.pendingChatMessage = nil
                }
            }

            // Detect Mac file paths mentioned in the last 10 chat messages
            let recentText = chatSnap.messages.suffix(10)
                .flatMap(\.blocks)
                .compactMap { blk -> String? in
                    if case .text(let t) = blk { return t }
                    return nil
                }
                .joined(separator: "\n")
            let detected = FilePathDetector.detect(recentText)
            if !detected.isEmpty {
                current.detectedFiles = detected
            }

            current.chatSnapshot = chatSnap
            current.chatLoading = false
            current.error = nil
            paneViewer = current
            return true
        } catch {
            let raw = error.localizedDescription
            let friendly = raw.lowercased().contains("unsupported tunnel target")
                ? "Mac 端版本较旧，请先将 Mac 版更新至 v0.10.8+"
                : raw
            closeActiveTunnel()
            guard paneViewer?.pane.paneId == paneId else { return false }
            paneViewer?.chatLoading = false
            paneViewer?.error = friendly
            return false
        }
    }

    @discardableResult
    private func fetchPaneOnce(hostId: String, paneId: String, mode: PaneReadMode, lines: Int) async -> Bool {
        do {
            let tunnel = await getOrCreateTunnel(hostId: hostId)
            let stripAnsi = (mode == .history)
            let smart: SmartPaneReadResult
            if mode == .live {
                if let recent = try? await tunnel.readPaneSmart(
                    paneId: paneId,
                    source: "recent",
                    stripAnsi: stripAnsi,
                    lines: lines,
                    ifNoneMatch: lastPaneEtag
                ) {
                    smart = recent
                } else {
                    smart = try await tunnel.readPaneSmart(
                        paneId: paneId,
                        source: "visible",
                        stripAnsi: stripAnsi,
                        lines: nil,
                        ifNoneMatch: lastPaneEtag
                    )
                }
            } else {
                smart = try await tunnel.readPaneSmart(
                    paneId: paneId,
                    source: "recent",
                    stripAnsi: true,
                    lines: lines,
                    ifNoneMatch: lastPaneEtag
                )
            }
            if let etag = smart.etag { lastPaneEtag = etag }
            if smart.notModified {
                if paneViewer?.loading == true {
                    paneViewer?.loading = false
                    paneViewer?.error = nil
                }
                return false
            }
            guard let result = smart.read else { return false }

            let cleaned = AnsiParser.trimTrailingBlankLines(result.text)
            guard var current = paneViewer,
                  current.pane.paneId == paneId,
                  !current.chatMode,
                  current.mode == mode else { return false }

            if cleaned == current.rawText && result.revision == current.revision && !current.loading {
                return false
            }

            let rawParsed = FilePathDetector.attachLinks(to: AnsiParser.parse(cleaned))
            let mobileDoc = MobilePaneFormatter.format(cleaned)
            let detected = FilePathDetector.detect(cleaned)

            current.rawAttributed = rawParsed
            current.mobileDocument = mobileDoc
            current.detectedFiles = detected
            current.rawText = cleaned
            current.revision = result.revision
            current.loading = false
            current.error = nil
            paneViewer = current
            return true
        } catch {
            closeActiveTunnel()
            guard paneViewer?.pane.paneId == paneId else { return false }
            paneViewer?.loading = false
            paneViewer?.error = error.localizedDescription
            return false
        }
    }

    private func getOrCreateTunnel(hostId: String) async -> HerdrTunnelClient {
        if let existing = activeTunnel, existing.hostId == hostId, await !existing.isClosed {
            return existing
        }
        closeActiveTunnel()
        let tunnel = HerdrTunnelClient(config: config, hostId: hostId)
        activeTunnel = tunnel
        return tunnel
    }

    private func closeActiveTunnel() {
        let old = activeTunnel
        activeTunnel = nil
        if let old {
            Task { await old.close() }
        }
    }

    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let summary = "\(path.status)-\(path.usesInterfaceType(.wifi))-\(path.usesInterfaceType(.cellular))"
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.lastPathSummary == nil {
                    self.lastPathSummary = summary
                    return
                }
                if self.lastPathSummary != summary {
                    self.lastPathSummary = summary
                    if path.status == .satisfied && self.inForeground && self.config.isValid {
                        AppDiagnostics.shared.info("NET", "network switched -> \(summary)")
                        self.discoveryClient.reconnectNowIfNeeded(reason: "network switch", force: true)
                        self.diagHostClient.ensureConnectedNow()
                        self.closeActiveTunnel()
                        if self.screen == .pane {
                            self.refreshPaneNow()
                        } else if self.selectedHostId != nil {
                            self.refreshSnapshotNow()
                        }
                    }
                }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "dev.termbridge.herdr.netmon"))
    }

    private func encodeImage(_ image: UIImage) -> (Data, String) {
        let resized = scaleImage(image, maxDimension: 2048)
        if let jpg = resized.jpegData(compressionQuality: 0.88) {
            return (jpg, "image/jpeg")
        }
        if let png = resized.pngData() {
            return (png, "image/png")
        }
        return (Data(), "image/jpeg")
    }

    private func scaleImage(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension else { return image }
        let ratio = maxDimension / longest
        let target = CGSize(width: max(1, (size.width * ratio).rounded()), height: max(1, (size.height * ratio).rounded()))
        let renderer = UIGraphicsImageRenderer(size: target)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    private static func isNewer(remote: String, current: String) -> Bool {
        let r = remote.split(separator: ".").map { Int($0) ?? 0 }
        let c = current.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(r.count, c.count) {
            let rv = i < r.count ? r[i] : 0
            let cv = i < c.count ? c[i] : 0
            if rv != cv { return rv > cv }
        }
        return false
    }
}
