import SwiftUI

struct MenuBarView: View {
    @ObservedObject var runtime: RelayRuntime
    @State private var showingSettings = false
    @State private var showingQRCode = false
    @State private var draftProfileName = ""
    @State private var draftDynamicMode = false
    @State private var draftURL = ""
    @State private var draftDiscoveryURL = ""
    @State private var draftDiscoveryToken = ""
    @State private var draftSecret = ""
    @State private var draftPin = ""
    @State private var draftHostID = ""
    @State private var draftHostName = ""
    @State private var testingDiscovery = false
    @State private var discoveryTestMessage: String?
    @State private var discoveryTestSuccess = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection
            profileSwitcherBar

            if case .available(let info) = runtime.updateState {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundColor(.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("发现新版本 v\(info.version)")
                            .font(.caption.weight(.semibold))
                        Text("当前 v\(AppUpdater.currentVersion)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button("一键更新") {
                        runtime.installAvailableUpdate()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(8)
                .background(Color.accentColor.opacity(0.12))
                .cornerRadius(8)
            } else if case .downloading(let label) = runtime.updateState {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(label)
                        .font(.caption)
                    Spacer()
                }
                .padding(8)
                .background(Color.accentColor.opacity(0.10))
                .cornerRadius(8)
            }

            if let toast = runtime.toastMessage {
                Text(toast)
                    .font(.caption)
                    .foregroundColor(.green)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.green.opacity(0.12))
                    .cornerRadius(6)
            }

            if let err = runtime.lastError {
                Text(err)
                    .font(.caption)
                    .foregroundColor(.red)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.12))
                    .cornerRadius(6)
            }

            if showingSettings || !runtime.config.isConfigured {
                settingsEditor
            } else if showingQRCode, let uri = SettingsStore.buildPairingURI(config: runtime.config) {
                Divider()
                PairingQRCodePanel(
                    pairingURI: uri,
                    onCopy: { runtime.copyPairingLink() },
                    onClose: { showingQRCode = false }
                )
                Divider()
                footerSection
            } else {
                Divider()
                localSharingSection
                Divider()
                onlineHostsSection
                Divider()
                footerSection
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)

            VStack(alignment: .leading, spacing: 1) {
                Text("Tether")
                    .font(.headline)
                Text(statusSubtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Button {
                if !showingSettings { loadDraft() }
                showingSettings.toggle()
            } label: {
                Image(systemName: showingSettings ? "xmark.circle.fill" : "gearshape")
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .help("中继与房间配置")
        }
    }

    // MARK: - Profile Switcher (Strict Isolation)

    private var profileSwitcherBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(runtime.profiles) { profile in
                    let isActive = profile.id == runtime.activeProfileID
                    Button {
                        if isActive { return }
                        runtime.switchProfile(to: profile.id)
                        if showingSettings { loadDraft() }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: profile.usesDynamicDiscovery ? "network" : "globe")
                                .font(.caption2)
                            Text(profile.displayProfileName)
                                .font(.caption.weight(isActive ? .semibold : .regular))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(isActive ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.06))
                        .foregroundColor(isActive ? .accentColor : .primary)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(isActive ? Color.accentColor.opacity(0.6) : Color.clear, lineWidth: 1)
                        )
                        .cornerRadius(6)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    let defaultName = runtime.profiles.count == 1 ? "公司内网" : "配置 \(runtime.profiles.count + 1)"
                    _ = runtime.createNewProfile(named: defaultName)
                    loadDraft()
                    showingSettings = true
                } label: {
                    Image(systemName: "plus")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.06))
                        .foregroundColor(.secondary)
                        .cornerRadius(6)
                }
                .buttonStyle(.plain)
                .help("新建独立中继配置（如公司内网 / 外网隔离）")
            }
        }
    }

    // MARK: - Local Sharing

    private var localSharingSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(
                get: { runtime.config.shareLocalHerdr },
                set: { runtime.toggleShareLocalHerdr($0) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("共享本机 Herdr")
                        .font(.subheadline.weight(.medium))
                    Text(localSharingSubtitle)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            .toggleStyle(.switch)

            if !runtime.localHerdrRunning {
                Text("提示：未检测到本机 ~/.config/herdr/herdr.sock，请先在本机启动一次 herdr")
                    .font(.caption2)
                    .foregroundColor(.orange)
            }
        }
    }

    // MARK: - Online Hosts

    private var onlineHostsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("在线电脑 (\(runtime.onlineHosts.count))")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                Spacer()
                Picker("", selection: Binding(
                    get: { runtime.config.preferredTerminal },
                    set: { value in
                        runtime.updatePreferredTerminal(value)
                    }
                )) {
                    ForEach(TerminalApp.installedApps) { app in
                        Text(app.rawValue).tag(app.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(width: 105)
            }

            if runtime.onlineHosts.isEmpty {
                VStack(spacing: 4) {
                    Text("当前房间暂无在线机器")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Text("在另一台 Mac 导入配对链接并开启「共享本机 Herdr」即可出现在这里")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            } else {
                VStack(spacing: 6) {
                    ForEach(runtime.onlineHosts) { host in
                        let isHerdrHost = host.hostID.hasPrefix("herdr-")
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 4) {
                                    Text(host.name)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(1)
                                    if host.hostID == runtime.config.hostID {
                                        Text("本机")
                                            .font(.caption2)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.accentColor.opacity(0.15))
                                            .cornerRadius(4)
                                    } else if !isHerdrHost {
                                        Text("旧版 Host")
                                            .font(.caption2)
                                            .foregroundColor(.orange)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.orange.opacity(0.15))
                                            .cornerRadius(4)
                                    }
                                }
                                Text(isHerdrHost ? host.hostID : "\(host.hostID) · 需开启本应用「共享本机 Herdr」")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if isHerdrHost {
                                Button {
                                    runtime.uploadClipboardImageToRemote(targetHost: host)
                                } label: {
                                    Image(systemName: "photo")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(runtime.uploadingClipboardImage)
                                .help("将剪贴板图片上传并插入 \(host.name) 的当前 Pane（全局快捷键 ⌥⌘V）")

                                Button {
                                    runtime.openRemoteDesktop(host: host)
                                } label: {
                                    Image(systemName: "display")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help("打开 \(host.name) 的实时硬件 H.264 远程桌面")

                                Button("SSH") {
                                    runtime.openNativeHerdrSSH(host: host)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .help("原生 herdr --remote SSH 直连（自动写入 ~/.ssh/config，支持压缩与 herdr machine add）")
                            }
                            Button("隧道") {
                                runtime.openRemoteHerdr(host: host)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!isHerdrHost)
                            .help("免 SSH 配置直接通过本地 Socket 隧道打开 \(host.name) 的 Herdr")
                        }
                        .padding(8)
                        .background(Color.primary.opacity(0.05))
                        .cornerRadius(8)
                    }

                    if let target = runtime.preferredUploadTargetHost {
                        Button {
                            runtime.uploadClipboardImageToRemote(targetHost: target)
                        } label: {
                            HStack(spacing: 6) {
                                if runtime.uploadingClipboardImage {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Image(systemName: "photo.on.rectangle.angled")
                                }
                                Text(runtime.uploadingClipboardImage ? "正在上传剪贴板图片..." : "传剪贴板图片到 \(target.name)")
                                    .lineLimit(1)
                                Spacer()
                                Text("⌥⌘V")
                                    .font(.caption.monospaced())
                                    .foregroundColor(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .controlSize(.small)
                        .disabled(runtime.uploadingClipboardImage)
                    }
                }
            }
        }
    }

    // MARK: - Footer

    private var footerSection: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Button {
                    showingQRCode.toggle()
                } label: {
                    Label("二维码", systemImage: "qrcode")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.small)

                Button {
                    runtime.copyPairingLink()
                } label: {
                    Label("复制链接", systemImage: "doc.on.doc")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.small)

                Button {
                    runtime.importPairingFromClipboard()
                } label: {
                    Label("粘贴导入", systemImage: "arrow.down.doc")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.small)
            }

            HStack {
                Toggle("开机自启", isOn: Binding(
                    get: { runtime.launchAtLogin },
                    set: { runtime.toggleLaunchAtLogin($0) }
                ))
                .font(.caption)
                .toggleStyle(.checkbox)

                Spacer()

                Button {
                    runtime.checkForUpdates(silent: false)
                } label: {
                    if case .checking = runtime.updateState {
                        Text("检查中...")
                    } else {
                        Text("检查更新 (v\(AppUpdater.currentVersion))")
                    }
                }
                .font(.caption)
                .buttonStyle(.plain)
                .foregroundColor(.accentColor)

                Text("·")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Button("退出") {
                    runtime.shutdown()
                    NSApp.terminate(nil)
                }
                .font(.caption)
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
            }
        }
    }

    // MARK: - Settings Editor

    private var settingsEditor: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Divider()
                HStack {
                    Text("中继配置 · \(runtime.config.displayProfileName)")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    if runtime.profiles.count > 1 {
                        Button("删除") {
                            runtime.deleteProfile(id: runtime.config.id)
                            loadDraft()
                        }
                        .controlSize(.mini)
                        .foregroundColor(.red)
                    }
                    Button("粘贴配对链接") {
                        runtime.importPairingFromClipboard()
                        loadDraft()
                        if runtime.config.isConfigured { showingSettings = false }
                    }
                    .controlSize(.mini)
                }

                Group {
                    Text("配置名称（各配置严格隔离，不会跨网回退）")
                        .font(.caption2).foregroundColor(.secondary)
                    TextField("例如：个人外网 / 公司内网", text: $draftProfileName)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)

                    Picker("地址方式", selection: $draftDynamicMode) {
                        Text("固定地址").tag(false)
                        Text("动态查询 IP").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)

                    if draftDynamicMode {
                        Text("查询接口 URL (HTTP GET)")
                            .font(.caption2).foregroundColor(.secondary)
                        TextField("https://your-resolver.internal/api/v1/resolve/...", text: $draftDiscoveryURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)

                        Text("查询密钥 (Bearer Token，可选)")
                            .font(.caption2).foregroundColor(.secondary)
                        SecureField("填入只读查询密钥，自动作为 Bearer 发送", text: $draftDiscoveryToken)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)

                        HStack {
                            Text("中继地址模板 (支持 {ip} 占位符)")
                                .font(.caption2).foregroundColor(.secondary)
                            Spacer()
                            Button(testingDiscovery ? "解析中..." : "测试解析") {
                                runDiscoveryTest()
                            }
                            .controlSize(.mini)
                            .disabled(testingDiscovery || draftDiscoveryURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        TextField("wss://{ip}:8001 或 ws://{ip}:8001", text: $draftURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)

                        if let msg = discoveryTestMessage {
                            Text(msg)
                                .font(.caption2)
                                .foregroundColor(discoveryTestSuccess ? .green : .red)
                                .lineLimit(2)
                        }
                    } else {
                        Text("中继地址 (Relay URL)")
                            .font(.caption2).foregroundColor(.secondary)
                        TextField("wss://你的服务器:8001 或 .../r/<roomId>", text: $draftURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                    }

                    Text("共享密码 / 房间密钥 (Secret)")
                        .font(.caption2).foregroundColor(.secondary)
                    SecureField("TB_SECRET 或房间密钥", text: $draftSecret)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)

                    Text("自签证书指纹 (TLS Pin，有域名 HTTPS 或 ws:// 可留空)")
                        .font(.caption2).foregroundColor(.secondary)
                    TextField("64位十六进制 SHA-256 指纹", text: $draftPin)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)

                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("本机名称").font(.caption2).foregroundColor(.secondary)
                            TextField("Home Mac", text: $draftHostName)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("本机 Host ID").font(.caption2).foregroundColor(.secondary)
                            TextField("herdr-mac", text: $draftHostID)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                        }
                    }
                }

                HStack(spacing: 8) {
                    Button("新建独立房间") {
                        saveDraft()
                        runtime.createNewRoomAndCopyLink()
                        loadDraft()
                    }
                    .controlSize(.small)

                    Spacer()

                    if runtime.config.isConfigured {
                        Button("取消") { showingSettings = false }
                            .controlSize(.small)
                    }

                    Button("保存并连接") {
                        saveDraft()
                        showingSettings = false
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.top, 4)
            }
        }
        .frame(maxHeight: 460)
        .onAppear { loadDraft() }
    }

    // MARK: - Helpers

    private func loadDraft() {
        draftProfileName = runtime.config.profileName
        draftDynamicMode = runtime.config.usesDynamicDiscovery
        draftURL = runtime.config.relayURL.isEmpty && runtime.config.usesDynamicDiscovery ? "wss://{ip}:8001" : runtime.config.relayURL
        draftDiscoveryURL = runtime.config.discoveryURL
        draftDiscoveryToken = runtime.config.discoveryToken
        draftSecret = runtime.config.secret
        draftPin = runtime.config.tlsPin
        draftHostID = runtime.config.hostID
        draftHostName = runtime.config.hostName
        discoveryTestMessage = nil
    }

    private func saveDraft() {
        var updated = runtime.config
        let trimmedName = draftProfileName.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.profileName = trimmedName.isEmpty ? "默认" : trimmedName
        updated.relayURL = draftURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if draftDynamicMode {
            updated.discoveryURL = draftDiscoveryURL.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.discoveryToken = draftDiscoveryToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if updated.relayURL.isEmpty {
                updated.relayURL = "wss://{ip}:8001"
            }
        } else {
            updated.discoveryURL = ""
            updated.discoveryToken = ""
        }
        updated.secret = draftSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.tlsPin = draftPin.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.hostID = draftHostID.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.hostName = draftHostName.trimmingCharacters(in: .whitespacesAndNewlines)
        runtime.saveAndReconnect(updated)
    }

    private func runDiscoveryTest() {
        let disc = draftDiscoveryURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let tok = draftDiscoveryToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let tmpl = draftURL.trimmingCharacters(in: .whitespacesAndNewlines)
        testingDiscovery = true
        discoveryTestMessage = nil
        Task {
            do {
                let resolved = try await SettingsStore.testDiscovery(discoveryURL: disc, token: tok, template: tmpl)
                await MainActor.run {
                    testingDiscovery = false
                    discoveryTestSuccess = true
                    discoveryTestMessage = "解析成功 -> \(resolved)"
                }
            } catch {
                await MainActor.run {
                    testingDiscovery = false
                    discoveryTestSuccess = false
                    discoveryTestMessage = "解析失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private var statusColor: Color {
        switch runtime.connectionState {
        case .connected: return .green
        case .connecting: return .orange
        case .unconfigured: return .gray
        case .disconnected: return .red
        }
    }

    private var statusSubtitle: String {
        let profileTag = runtime.config.displayProfileName
        switch runtime.connectionState {
        case .unconfigured:
            return "\(profileTag) · 未配置中继"
        case .connecting:
            return runtime.config.usesDynamicDiscovery ? "\(profileTag) · 正在解析并连接..." : "\(profileTag) · 正在连接中继..."
        case .connected:
            let mode = runtime.config.isMultiTenantRoom ? "多租户房间" : (runtime.config.usesDynamicDiscovery ? "动态中继" : "私有中继")
            if let resolved = runtime.resolvedRelayURL,
               runtime.config.usesDynamicDiscovery,
               let host = URL(string: resolved)?.host {
                return "\(profileTag) · \(host)"
            }
            if let name = runtime.relayName {
                return "\(profileTag) · \(name) · \(mode)"
            }
            return "\(profileTag) · \(mode)"
        case .disconnected(let reason):
            return "\(profileTag) · \(reason)"
        }
    }

    private var localSharingSubtitle: String {
        if runtime.hostSharingActive {
            return "已上线：\(runtime.config.hostName) (\(runtime.config.hostID))"
        }
        return "开启后其他电脑可直接用 Herdr 连入本机"
    }
}
