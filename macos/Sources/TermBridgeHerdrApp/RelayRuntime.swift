import AppKit
import Foundation
import ServiceManagement

struct OnlineHost: Identifiable, Equatable {
    let hostID: String
    let name: String
    var id: String { hostID }
}

enum ConnectionState: Equatable {
    case unconfigured
    case connecting
    case connected
    case disconnected(String)
}

@MainActor
final class RelayRuntime: ObservableObject {
    @Published var profiles: [RelayConfig]
    @Published var activeProfileID: String
    @Published var config: RelayConfig
    @Published var connectionState: ConnectionState = .unconfigured
    @Published var relayName: String?
    @Published var resolvedRelayURL: String?
    @Published var onlineHosts: [OnlineHost] = []
    @Published var localHerdrRunning: Bool = false
    @Published var hostSharingActive: Bool = false
    @Published var activeHostProfileIDs: Set<String> = []
    @Published var lastError: String?
    @Published var toastMessage: String?
    @Published var launchAtLogin: Bool = false
    @Published var activeRemoteHostID: String?
    @Published var uploadingClipboardImage: Bool = false
    @Published var updateState: UpdateCheckState = .idle

    private var monitorProcess: Process?
    private var monitorStdinPipe: Pipe?
    private var hostProcesses: [String: Process] = [:]
    private var hostStdinPipes: [String: Pipe] = [:]
    private var hostConfigSignatures: [String: String] = [:]
    private var cliSocketOwnerProfileID: String?
    private var herdrCheckTimer: Timer?
    private var hotKey: GlobalHotKey?
    private var stdoutBuffer = Data()

    init() {
        let store = SettingsStore.loadStore()
        self.profiles = store.profiles
        self.activeProfileID = store.activeProfileID
        self.config = store.activeProfile
        self.launchAtLogin = (SMAppService.mainApp.status == .enabled)
        refreshLocalHerdrStatus()
        startHerdrWatcher()
        applyConfig(restartAll: true)
        self.hotKey = GlobalHotKey { [weak self] in
            self?.uploadClipboardImageToRemote()
        }
        checkForUpdates(silent: true)
    }

    // MARK: - Bundled Elixir Release Discovery

    var relayBinDirectory: URL? {
        if let res = Bundle.main.resourceURL?.appendingPathComponent("relay/bin"),
           FileManager.default.isExecutableFile(atPath: res.appendingPathComponent("termbridge_relay").path) {
            return res
        }
        // Development fallback when launched via `swift run` from macos/
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        for rel in [
            "_build/prod/rel/termbridge_relay/bin",
            "../_build/prod/rel/termbridge_relay/bin",
        ] {
            let candidate = cwd.appendingPathComponent(rel).standardizedFileURL
            if FileManager.default.isExecutableFile(atPath: candidate.appendingPathComponent("termbridge_relay").path) {
                return candidate
            }
        }
        return nil
    }

    var localHerdrSocketPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/herdr/herdr.sock").path
    }

    // MARK: - Actions & Multi-Profile Isolation

    func saveAndReconnect(_ updated: RelayConfig) {
        if let idx = profiles.firstIndex(where: { $0.id == updated.id }) {
            profiles[idx] = updated
        } else {
            profiles.append(updated)
        }
        activeProfileID = updated.id
        config = updated
        persistStore()
        lastError = nil
        resolvedRelayURL = nil
        relayName = nil
        activeRemoteHostID = nil
        applyConfig(restartAll: true)
    }

    func switchProfile(to profileID: String) {
        guard profileID != activeProfileID,
              let target = profiles.first(where: { $0.id == profileID }) else { return }
        activeProfileID = target.id
        config = target
        persistStore()
        lastError = nil
        resolvedRelayURL = nil
        relayName = nil
        activeRemoteHostID = nil
        onlineHosts = []
        applyConfig(restartAll: true)
        showToast("已切换到「\(target.displayProfileName)」")
    }

    func createNewProfile(named name: String = "公司内网") -> RelayConfig {
        var fresh = RelayConfig.defaultConfig(profileName: name)
        fresh.hostID = config.hostID
        fresh.hostName = config.hostName
        fresh.preferredTerminal = config.preferredTerminal
        profiles.append(fresh)
        activeProfileID = fresh.id
        config = fresh
        persistStore()
        lastError = nil
        resolvedRelayURL = nil
        relayName = nil
        onlineHosts = []
        applyConfig(restartAll: true)
        return fresh
    }

    func deleteProfile(id: String) {
        guard profiles.count > 1,
              let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles.remove(at: idx)
        let next = profiles[min(idx, profiles.count - 1)]
        activeProfileID = next.id
        config = next
        persistStore()
        lastError = nil
        resolvedRelayURL = nil
        relayName = nil
        onlineHosts = []
        applyConfig(restartAll: true)
        showToast("已删除配置，当前使用「\(next.displayProfileName)」")
    }

    func updatePreferredTerminal(_ terminalRaw: String) {
        var updated = config
        updated.preferredTerminal = terminalRaw
        config = updated
        if let idx = profiles.firstIndex(where: { $0.id == updated.id }) {
            profiles[idx] = updated
        }
        persistStore()
    }

    private func persistStore() {
        SettingsStore.saveStore(ProfileStoreState(profiles: profiles, activeProfileID: activeProfileID))
    }

    func toggleShareLocalHerdr(_ enabled: Bool) {
        config.shareLocalHerdr = enabled
        if let idx = profiles.firstIndex(where: { $0.id == config.id }) {
            profiles[idx] = config
        }
        persistStore()
        syncAllHostBridges()
    }

    func toggleLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        } catch {
            lastError = "设置开机自启失败：\(error.localizedDescription)"
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        }
    }

    func openRemoteHerdr(host: OnlineHost) {
        guard let binDir = relayBinDirectory else {
            lastError = "未找到内置 Elixir 引擎（relay/bin）"
            return
        }
        let tbHerdr = binDir.appendingPathComponent("tb-herdr")
        let terminal = TerminalApp(rawValue: config.preferredTerminal) ?? TerminalApp.defaultInstalled()
        do {
            try TerminalLauncher.launchRemoteHerdr(
                tbHerdrBin: tbHerdr,
                config: config,
                targetHostID: host.hostID,
                targetHostName: host.name,
                terminal: terminal
            )
            activeRemoteHostID = host.hostID
            showToast("已在 \(terminal.rawValue) 中打开 \(host.name)（按 ⌥⌘V 可贴图）")
        } catch {
            lastError = error.localizedDescription
        }
    }

    func openNativeHerdrSSH(host: OnlineHost) {
        guard config.isConfigured else {
            lastError = "请先配置中继连接"
            return
        }
        guard host.hostID.hasPrefix("herdr-") else {
            lastError = "目标主机不是 Herdr Host（需开启「共享本机 Herdr」）"
            return
        }
        let terminal = TerminalApp(rawValue: config.preferredTerminal) ?? TerminalApp.defaultInstalled()
        do {
            let alias = try SshConfigManager.syncHost(host, allHosts: onlineHosts, profileID: config.id)
            try TerminalLauncher.launchNativeHerdrSSH(
                sshAlias: alias,
                targetHostName: host.name,
                terminal: terminal
            )
            activeRemoteHostID = host.hostID
            showToast("已写入 ~/.ssh/config (\(alias)) 并用原生 herdr --remote 打开")
        } catch {
            lastError = "原生 SSH 启动失败：\(error.localizedDescription)"
        }
    }

    func openRemoteDesktop(host: OnlineHost) {
        guard config.isConfigured else {
            lastError = "请先配置中继连接"
            return
        }
        guard host.hostID.hasPrefix("herdr-") else {
            lastError = "目标主机不是 Herdr Host（需开启「共享本机 Herdr」）"
            return
        }
        MacRemoteDesktopWindowManager.shared.open(
            config: config,
            resolvedRelayURL: resolvedRelayURL,
            host: host
        )
    }

    /// Resolves the target remote Herdr host for `Cmd+Option+V` clipboard image paste.
    var preferredUploadTargetHost: OnlineHost? {
        let herdrHosts = onlineHosts.filter { $0.hostID.hasPrefix("herdr-") }
        if let activeID = activeRemoteHostID,
           let match = herdrHosts.first(where: { $0.hostID == activeID }) {
            return match
        }
        // Prefer another remote Mac first; fall back to local host if testing single-machine.
        return herdrHosts.first(where: { $0.hostID != config.hostID }) ?? herdrHosts.first
    }

    /// Reads an image from the local macOS clipboard, uploads it over the Relay
    /// `upload` stream to the remote Herdr host, and injects the remote path
    /// directly into the remote Herdr's currently focused pane via `herdr.sock`.
    func uploadClipboardImageToRemote(targetHost: OnlineHost? = nil) {
        guard !uploadingClipboardImage else { return }
        guard config.isConfigured else {
            NSSound.beep()
            lastError = "请先配置中继连接"
            return
        }
        guard let host = targetHost ?? preferredUploadTargetHost else {
            NSSound.beep()
            lastError = "没有可用的在线 Herdr 主机"
            return
        }
        guard let binDir = relayBinDirectory else {
            NSSound.beep()
            lastError = "未找到内置 Elixir 引擎（relay/bin）"
            return
        }
        guard let tempURL = ClipboardImageReader.extractToTempFile() else {
            NSSound.beep()
            lastError = "剪贴板里没有图片（请先截屏或复制图片）"
            return
        }

        uploadingClipboardImage = true
        lastError = nil
        let tbUpload = binDir.appendingPathComponent("tb-upload")
        let env = relayEnvironment()
        let targetID = host.hostID
        let targetName = host.name

        Task.detached(priority: .userInitiated) { [weak self] in
            defer { try? FileManager.default.removeItem(at: tempURL) }

            let proc = Process()
            proc.executableURL = tbUpload
            proc.arguments = ["--host", targetID, "--file", tempURL.path]
            proc.environment = env

            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            do {
                try proc.run()
                proc.waitUntilExit()
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let outStr = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let lastLine = outStr.split(separator: "\n").last.map(String.init) ?? ""

                if let lineData = lastLine.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                   let ok = json["ok"] as? Bool {
                    if ok, let path = json["path"] as? String {
                        let pasted = (json["pasted"] as? Bool) ?? false
                        let paneID = json["pane_id"] as? String
                        await MainActor.run {
                            guard let self else { return }
                            self.uploadingClipboardImage = false
                            self.activeRemoteHostID = targetID
                            NSSound(named: "Pop")?.play()
                            if pasted, let paneID {
                                self.showToast("已将图片路径写入 \(targetName) (\(paneID))")
                            } else {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(path, forType: .string)
                                self.showToast("已上传到 \(targetName)，远端路径已复制")
                            }
                        }
                    } else {
                        let errMsg = (json["error"] as? String) ?? "远端主机拒绝上传"
                        await MainActor.run {
                            guard let self else { return }
                            self.uploadingClipboardImage = false
                            NSSound.beep()
                            self.lastError = "图片上传失败：\(errMsg)"
                        }
                    }
                } else {
                    let errStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    await MainActor.run {
                        guard let self else { return }
                        self.uploadingClipboardImage = false
                        NSSound.beep()
                        self.lastError = "图片上传失败：\(errStr.isEmpty ? "exit \(proc.terminationStatus)" : errStr)"
                    }
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    self.uploadingClipboardImage = false
                    NSSound.beep()
                    self.lastError = "启动上传失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func createNewRoomAndCopyLink() {
        do {
            let room = try SettingsStore.generateNewRoom(from: config.relayURL)
            var updated = config
            updated.relayURL = room.relayURL
            updated.secret = room.secret
            saveAndReconnect(updated)
            copyPairingLink()
            showToast("已创建隔离房间并复制配对链接")
        } catch {
            lastError = error.localizedDescription
        }
    }

    func copyPairingLink() {
        guard let uri = SettingsStore.buildPairingURI(config: config) else {
            lastError = "请先配置中继地址和密钥"
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(uri, forType: .string)
        showToast("已复制配对链接，发给另一台 Mac 导入即可")
    }

    func importPairingFromClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string),
              let parsed = SettingsStore.parsePairingURI(text) else {
            lastError = "剪贴板中没有有效的 termbridge://pair 配对链接"
            return
        }

        // Non-destructive multi-profile merge: update matching profile or add a new one
        let targetName = parsed.profileName
        let matchedIdx: Int? = {
            if let name = targetName,
               let idx = profiles.firstIndex(where: { $0.displayProfileName.caseInsensitiveCompare(name) == .orderedSame }) {
                return idx
            }
            if !config.isConfigured {
                return profiles.firstIndex(where: { $0.id == config.id })
            }
            if let idx = profiles.firstIndex(where: {
                $0.relayURL == parsed.relayURL && $0.discoveryURL == parsed.discoveryURL
            }) {
                return idx
            }
            return nil
        }()

        var updated: RelayConfig
        if let idx = matchedIdx {
            updated = profiles[idx]
        } else {
            updated = RelayConfig.defaultConfig(profileName: targetName ?? (parsed.discoveryURL.isEmpty ? "配置 \(profiles.count + 1)" : "动态中继"))
            updated.hostID = config.hostID
            updated.hostName = config.hostName
            updated.preferredTerminal = config.preferredTerminal
        }

        if let name = targetName {
            updated.profileName = name
        }
        updated.relayURL = parsed.relayURL
        updated.discoveryURL = parsed.discoveryURL
        updated.discoveryToken = parsed.discoveryToken
        updated.secret = parsed.secret
        if let pin = parsed.tlsPin {
            updated.tlsPin = pin
        } else {
            updated.tlsPin = ""
        }
        saveAndReconnect(updated)
        showToast("已导入到「\(updated.displayProfileName)」并重新连接")
    }

    func checkForUpdates(silent: Bool = false) {
        if case .checking = updateState { return }
        if case .downloading = updateState { return }
        if !silent {
            updateState = .checking
            lastError = nil
        }
        Task { [weak self] in
            do {
                let info = try await AppUpdater.checkForUpdates()
                await MainActor.run {
                    guard let self else { return }
                    if let info {
                        self.updateState = .available(info)
                    } else if !silent {
                        self.updateState = .upToDate
                        self.showToast("当前已是最新版本 v\(AppUpdater.currentVersion)")
                    }
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    if !silent {
                        self.updateState = .failed(error.localizedDescription)
                        self.lastError = "检查更新失败：\(error.localizedDescription)"
                    }
                }
            }
        }
    }

    func installAvailableUpdate() {
        guard case .available(let info) = updateState else { return }
        updateState = .downloading("正在下载 v\(info.version)...")
        lastError = nil
        Task { [weak self] in
            do {
                try await AppUpdater.downloadAndInstall(info)
                await MainActor.run {
                    guard let self else { return }
                    self.shutdown()
                    NSApp.terminate(nil)
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    self.updateState = .available(info)
                    self.lastError = "更新失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func shutdown() {
        MacRemoteDesktopWindowManager.shared.closeAll()
        hotKey?.unregister()
        hotKey = nil
        herdrCheckTimer?.invalidate()
        stopAllHostBridges()
        stopMonitor()
    }

    // MARK: - Subprocess Management

    private func applyConfig(restartAll: Bool) {
        if restartAll {
            stopMonitor()
        }

        // Keep every profile with `shareLocalHerdr == true` online in its own Relay room
        // even when viewing or switching to another profile tab!
        syncAllHostBridges()

        guard config.isConfigured else {
            connectionState = .unconfigured
            onlineHosts = []
            return
        }

        startMonitor()
    }

    private func startMonitor() {
        guard let binDir = relayBinDirectory else {
            connectionState = .disconnected("缺少内置 Elixir Release")
            return
        }

        stopMonitor()
        connectionState = .connecting
        onlineHosts = []
        stdoutBuffer.removeAll()

        let proc = Process()
        proc.executableURL = binDir.appendingPathComponent("tb-monitor")
        var env = relayEnvironment()
        env["TB_EXIT_ON_STDIN_EOF"] = "1"
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            Task { @MainActor [weak self] in
                self?.consumeMonitorChunk(chunk)
            }
        }

        proc.terminationHandler = { [weak self] p in
            outPipe.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor [weak self] in
                guard let self, self.monitorProcess === p else { return }
                self.monitorProcess = nil
                if case .connected = self.connectionState {
                    self.connectionState = .disconnected("监控进程已退出")
                }
            }
        }

        do {
            try proc.run()
            monitorProcess = proc
            monitorStdinPipe = inPipe
        } catch {
            connectionState = .disconnected("启动失败：\(error.localizedDescription)")
        }
    }

    private func stopMonitor() {
        try? monitorStdinPipe?.fileHandleForWriting.close()
        monitorStdinPipe = nil
        if let proc = monitorProcess {
            monitorProcess = nil
            if proc.isRunning { proc.terminate() }
        }
    }

    private func hostSignature(for profile: RelayConfig) -> String {
        [
            profile.effectiveRelayTemplate,
            profile.discoveryURL.trimmingCharacters(in: .whitespacesAndNewlines),
            profile.discoveryToken.trimmingCharacters(in: .whitespacesAndNewlines),
            profile.secret,
            profile.normalizedPin,
            profile.hostID,
            profile.hostName,
        ].joined(separator: "\u{1F}")
    }

    private func syncAllHostBridges() {
        let desiredProfiles = profiles.filter { $0.shareLocalHerdr && $0.isConfigured }
        let desiredByID = Dictionary(uniqueKeysWithValues: desiredProfiles.map { ($0.id, $0) })

        // 1. Stop any running host bridge that was removed, disabled, or whose connection config changed
        for runningID in Array(hostProcesses.keys) {
            guard let desired = desiredByID[runningID] else {
                stopHostBridge(for: runningID)
                continue
            }
            if hostConfigSignatures[runningID] != hostSignature(for: desired) {
                stopHostBridge(for: runningID)
            }
        }

        // 2. Start host bridges for every profile that has sharing enabled and isn't already running
        for profile in desiredProfiles {
            if let existing = hostProcesses[profile.id], existing.isRunning {
                continue
            }
            startHostBridge(for: profile)
        }

        refreshHostSharingState()
    }

    private func refreshHostSharingState() {
        activeHostProfileIDs = Set(hostProcesses.compactMap { id, proc in
            proc.isRunning ? id : nil
        })
        hostSharingActive = activeHostProfileIDs.contains(activeProfileID)
    }

    private func startHostBridge(for profile: RelayConfig) {
        guard profile.isConfigured else { return }
        guard let binDir = relayBinDirectory else {
            lastError = "缺少内置 Elixir Release"
            return
        }

        stopHostBridge(for: profile.id)

        let proc = Process()
        proc.executableURL = binDir.appendingPathComponent("tb-host")
        var env = relayEnvironment(for: profile, tmpSubdir: "host-\(profile.id)")
        env["TB_HOST_ID"] = profile.hostID
        env["TB_HOST_NAME"] = profile.hostName
        env["TB_HERDR_SOCKET"] = localHerdrSocketPath
        env["TB_EXIT_ON_STDIN_EOF"] = "1"

        // Only one concurrent tb-host should bind ~/.config/termbridge-relay/cli.sock
        // so multiple active Relay profiles never fight over the local CLI daemon socket.
        let ownsCliSocket: Bool
        if let currentOwner = cliSocketOwnerProfileID,
           currentOwner != profile.id,
           let ownerProc = hostProcesses[currentOwner],
           ownerProc.isRunning {
            env["TB_CLI_SOCKET"] = "off"
            ownsCliSocket = false
        } else {
            ownsCliSocket = true
        }

        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            let encoder = execDir.appendingPathComponent("VncJpegEncoder").path
            if FileManager.default.isExecutableFile(atPath: encoder) {
                env["TB_VNC_JPEG_ENCODER"] = encoder
            }
            let desktopHelper = execDir.appendingPathComponent("DesktopStreamHelper").path
            if FileManager.default.isExecutableFile(atPath: desktopHelper) {
                env["TB_DESKTOP_STREAM_HELPER"] = desktopHelper
            }
        }
        proc.environment = env

        let inPipe = Pipe()
        proc.standardInput = inPipe
        let logHandle = Self.openHostLogFileHandle()
        proc.standardOutput = logHandle ?? FileHandle.nullDevice
        proc.standardError = logHandle ?? FileHandle.nullDevice

        let profileID = profile.id
        proc.terminationHandler = { [weak self] p in
            Task { @MainActor [weak self] in
                guard let self, self.hostProcesses[profileID] === p else { return }
                self.hostProcesses.removeValue(forKey: profileID)
                self.hostStdinPipes.removeValue(forKey: profileID)
                self.hostConfigSignatures.removeValue(forKey: profileID)
                if self.cliSocketOwnerProfileID == profileID {
                    self.cliSocketOwnerProfileID = nil
                }
                self.refreshHostSharingState()
            }
        }

        do {
            try proc.run()
            try? logHandle?.close()
            hostProcesses[profileID] = proc
            hostStdinPipes[profileID] = inPipe
            hostConfigSignatures[profileID] = hostSignature(for: profile)
            if ownsCliSocket {
                cliSocketOwnerProfileID = profileID
            }
            refreshHostSharingState()
        } catch {
            try? logHandle?.close()
            lastError = "启动本机共享（\(profile.displayProfileName)）失败：\(error.localizedDescription)"
            refreshHostSharingState()
        }
    }

    private static func openHostLogFileHandle() -> FileHandle? {
        let fm = FileManager.default
        let logDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/TermBridgeHerdr", isDirectory: true)
        try? fm.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logURL = logDir.appendingPathComponent("host.log")
        if !fm.fileExists(atPath: logURL.path) {
            fm.createFile(atPath: logURL.path, contents: nil)
        }
        guard let fh = try? FileHandle(forWritingTo: logURL) else { return nil }
        fh.seekToEndOfFile()
        return fh
    }

    private func stopHostBridge(for profileID: String) {
        if let pipe = hostStdinPipes.removeValue(forKey: profileID) {
            try? pipe.fileHandleForWriting.close()
        }
        hostConfigSignatures.removeValue(forKey: profileID)
        if let proc = hostProcesses.removeValue(forKey: profileID) {
            if proc.isRunning { proc.terminate() }
        }
        if cliSocketOwnerProfileID == profileID {
            cliSocketOwnerProfileID = nil
        }
        refreshHostSharingState()
    }

    private func stopAllHostBridges() {
        for id in Array(hostProcesses.keys) {
            stopHostBridge(for: id)
        }
    }

    private func relayEnvironment(for target: RelayConfig? = nil, tmpSubdir: String? = nil) -> [String: String] {
        let cfg = target ?? config
        var env = ProcessInfo.processInfo.environment
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["LC_ALL"] = env["LC_ALL"] ?? "en_US.UTF-8"
        env["RELAY_URL"] = cfg.effectiveRelayTemplate
        env["TB_DISCOVERY_URL"] = cfg.discoveryURL.trimmingCharacters(in: .whitespacesAndNewlines)
        env["TB_DISCOVERY_TOKEN"] = cfg.discoveryToken.trimmingCharacters(in: .whitespacesAndNewlines)
        env["TB_SECRET"] = cfg.secret
        env["TB_TLS_PIN"] = cfg.normalizedPin
        env["RELEASE_DISTRIBUTION"] = "none"
        // Writable RELEASE_TMP inside user temp dir (App bundle is read-only)
        var tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("termbridge-herdr-erl")
        if let sub = tmpSubdir, !sub.isEmpty {
            tmpDir = tmpDir.appendingPathComponent(sub)
        }
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        env["RELEASE_TMP"] = tmpDir.path
        return env
    }

    private func consumeMonitorChunk(_ chunk: Data) {
        stdoutBuffer.append(chunk)
        while let range = stdoutBuffer.range(of: Data([0x0A])) {
            let lineData = stdoutBuffer.subdata(in: 0..<range.lowerBound)
            stdoutBuffer.removeSubrange(0..<range.upperBound)
            guard !lineData.isEmpty,
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let event = json["event"] as? String else {
                continue
            }
            handleMonitorEvent(event, payload: json)
        }
    }

    private func handleMonitorEvent(_ event: String, payload: [String: Any]) {
        switch event {
        case "connecting":
            connectionState = .connecting
        case "resolved":
            if let url = payload["relayUrl"] as? String, !url.isEmpty {
                resolvedRelayURL = url
            }
        case "connected":
            if let url = payload["relayUrl"] as? String, !url.isEmpty {
                resolvedRelayURL = url
            }
            connectionState = .connected
            lastError = nil
        case "disconnected":
            let reason = payload["reason"] as? String ?? "连接已断开"
            connectionState = .disconnected(reason)
            onlineHosts = []
        case "error":
            if let msg = payload["message"] as? String {
                lastError = msg
            }
        case "hosts":
            if let name = payload["relayName"] as? String, !name.isEmpty {
                relayName = name
            }
            if let list = payload["hosts"] as? [[String: Any]] {
                onlineHosts = list.compactMap { item in
                    guard let id = item["hostId"] as? String, id.hasPrefix("herdr-") else { return nil }
                    let name = (item["name"] as? String) ?? id
                    return OnlineHost(hostID: id, name: name)
                }
            }
        default:
            break
        }
    }

    private func startHerdrWatcher() {
        herdrCheckTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshLocalHerdrStatus()
            }
        }
    }

    func refreshLocalHerdrStatus() {
        localHerdrRunning = FileManager.default.fileExists(atPath: localHerdrSocketPath)
    }

    private func showToast(_ text: String) {
        toastMessage = text
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if toastMessage == text {
                toastMessage = nil
            }
        }
    }
}
