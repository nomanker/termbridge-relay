import SwiftUI
import UIKit

struct PairingView: View {
    @ObservedObject var controller: AppController

    @State private var profileName = ""
    @State private var dynamicMode = false
    @State private var relayUrl = ""
    @State private var discoveryUrl = ""
    @State private var discoveryToken = ""
    @State private var secret = ""
    @State private var tlsPin = ""
    @State private var preferredHost = ""
    @State private var showSecret = false
    @State private var showToken = false
    @State private var showQRScanner = false
    @State private var showDiagLogs = false
    @State private var testingDiscovery = false
    @State private var discoveryTestMsg: String? = nil
    @State private var discoveryTestOk = false
    @State private var errorText: String? = nil

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    profilesCard
                    quickPairCard

                    if let errorText {
                        Text(errorText)
                            .font(.footnote)
                            .foregroundColor(HerdrColors.red)
                    }

                    manualConfigCard
                    diagnosticsCard
                    versionCard
                }
                .padding(16)
            }
            .background(HerdrColors.background.ignoresSafeArea())
            .navigationTitle("TermBridge Herdr")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if controller.config.isValid {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("返回") {
                            controller.closePairingIfConfigured()
                        }
                    }
                }
            }
            .onAppear { loadDraftFromActive() }
            .onChange(of: controller.activeProfileId) { _, _ in
                loadDraftFromActive()
            }
            .sheet(isPresented: $showQRScanner) {
                QRScannerSheet { raw in
                    importPairingLink(raw)
                }
            }
            .sheet(isPresented: $showDiagLogs) {
                DiagnosticsLogSheet()
            }
        }
    }

    private func loadDraftFromActive() {
        let cfg = controller.config
        profileName = cfg.profileName
        dynamicMode = cfg.usesDynamicDiscovery
        relayUrl = cfg.relayUrl.isEmpty && cfg.usesDynamicDiscovery ? "wss://{ip}:8001" : cfg.relayUrl
        discoveryUrl = cfg.discoveryUrl
        discoveryToken = cfg.discoveryToken
        secret = cfg.secret
        tlsPin = cfg.tlsPin
        preferredHost = cfg.preferredHostId
        discoveryTestMsg = nil
        errorText = nil
    }

    private var profilesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("中继环境配置（外网 / 公司内网隔离）")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(HerdrColors.textPrimary)
                Spacer()
                Button {
                    let name = controller.profiles.count == 1 ? "公司内网" : "配置 \(controller.profiles.count + 1)"
                    controller.createNewProfile(defaultName: name)
                } label: {
                    Label("新建", systemImage: "plus")
                        .font(.caption.weight(.semibold))
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(controller.profiles) { profile in
                        let selected = profile.id == controller.activeProfileId
                        Button {
                            controller.switchProfile(to: profile.id)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: profile.usesDynamicDiscovery ? "network" : "globe")
                                    .font(.caption2)
                                Text(profile.usesDynamicDiscovery ? "\(profile.displayProfileName) · 动态" : profile.displayProfileName)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .foregroundColor(selected ? HerdrColors.accent : HerdrColors.textPrimary)
                            .background(selected ? HerdrColors.accent.opacity(0.2) : HerdrColors.surfaceElevated)
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(selected ? HerdrColors.accent : HerdrColors.border, lineWidth: 1)
                            )
                            .cornerRadius(8)
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(HerdrColors.surface)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(HerdrColors.border, lineWidth: 1))
        .cornerRadius(14)
    }

    private var quickPairCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("快速配对（新增/合并配置，不覆盖已有环境）")
                .font(.subheadline.weight(.semibold))
                .foregroundColor(HerdrColors.textPrimary)
            Text("打开 Mac 版 TermBridge Herdr → 点击「二维码」或「复制链接」，支持自动导入固定中继或动态 IP 解析配置。")
                .font(.caption)
                .foregroundColor(HerdrColors.textSecondary)

            HStack(spacing: 10) {
                Button {
                    let clip = UIPasteboard.general.string ?? ""
                    if clip.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        errorText = "剪贴板为空"
                    } else {
                        importPairingLink(clip)
                    }
                } label: {
                    Label("粘贴配对链接", systemImage: "doc.on.clipboard")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .tint(HerdrColors.accent)

                Button {
                    showQRScanner = true
                } label: {
                    Label("扫码配对", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(14)
        .background(HerdrColors.surface)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(HerdrColors.border, lineWidth: 1))
        .cornerRadius(14)
    }

    private var manualConfigCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("当前配置详情")
                .font(.headline)
                .foregroundColor(HerdrColors.textPrimary)

            VStack(alignment: .leading, spacing: 4) {
                Text("配置名称（如：个人外网 / 公司内网）")
                    .font(.caption)
                    .foregroundColor(HerdrColors.textSecondary)
                TextField("个人外网 / 公司内网", text: $profileName)
                    .padding(10)
                    .background(HerdrColors.background)
                    .cornerRadius(10)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(HerdrColors.border, lineWidth: 1))
            }

            Picker("地址方式", selection: $dynamicMode) {
                Text("固定 Relay 地址").tag(false)
                Text("动态查询 IP").tag(true)
            }
            .pickerStyle(.segmented)
            .onChange(of: dynamicMode) { _, isDyn in
                if isDyn && relayUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    relayUrl = "wss://{ip}:8001"
                }
            }

            if dynamicMode {
                VStack(alignment: .leading, spacing: 4) {
                    Text("IP 查询接口 URL (HTTP GET)")
                        .font(.caption)
                        .foregroundColor(HerdrColors.textSecondary)
                    TextField("https://.../api/v1/resolve/...", text: $discoveryUrl)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .padding(10)
                        .background(HerdrColors.background)
                        .cornerRadius(10)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(HerdrColors.border, lineWidth: 1))
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("查询密钥 (Bearer Token，可选)")
                            .font(.caption)
                            .foregroundColor(HerdrColors.textSecondary)
                        Spacer()
                        Button(showToken ? "隐藏" : "显示") {
                            showToken.toggle()
                        }
                        .font(.caption)
                    }
                    Group {
                        if showToken {
                            TextField("Bearer Token", text: $discoveryToken)
                        } else {
                            SecureField("Bearer Token", text: $discoveryToken)
                        }
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(10)
                    .background(HerdrColors.background)
                    .cornerRadius(10)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(HerdrColors.border, lineWidth: 1))
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Relay 地址模板（支持 {ip}，如 wss://{ip}:8001）")
                        .font(.caption)
                        .foregroundColor(HerdrColors.textSecondary)
                    TextField("wss://{ip}:8001", text: $relayUrl)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .padding(10)
                        .background(HerdrColors.background)
                        .cornerRadius(10)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(HerdrColors.border, lineWidth: 1))
                }

                HStack(spacing: 10) {
                    Button(testingDiscovery ? "正在测试..." : "测试 IP 解析") {
                        runDiscoveryTest()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(testingDiscovery || discoveryUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if let msg = discoveryTestMsg {
                        Text(msg)
                            .font(.caption)
                            .foregroundColor(discoveryTestOk ? HerdrColors.green : HerdrColors.red)
                            .lineLimit(2)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Relay URL (wss://... 或 ws://...)")
                        .font(.caption)
                        .foregroundColor(HerdrColors.textSecondary)
                    TextField("wss://example.com:8001", text: $relayUrl)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .padding(10)
                        .background(HerdrColors.background)
                        .cornerRadius(10)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(HerdrColors.border, lineWidth: 1))
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Secret / 房间密钥")
                        .font(.caption)
                        .foregroundColor(HerdrColors.textSecondary)
                    Spacer()
                    Button(showSecret ? "隐藏" : "显示") {
                        showSecret.toggle()
                    }
                    .font(.caption)
                }
                Group {
                    if showSecret {
                        TextField("Secret", text: $secret)
                    } else {
                        SecureField("Secret", text: $secret)
                    }
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(10)
                .background(HerdrColors.background)
                .cornerRadius(10)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(HerdrColors.border, lineWidth: 1))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("TLS 证书指纹（自签证书 64 位 SHA-256，可选）")
                    .font(.caption)
                    .foregroundColor(HerdrColors.textSecondary)
                TextField("64 位 hex 指纹", text: $tlsPin)
                    .font(.system(.footnote, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(10)
                    .background(HerdrColors.background)
                    .cornerRadius(10)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(HerdrColors.border, lineWidth: 1))
            }

            Button {
                let rawUrl = relayUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                let url = rawUrl.isEmpty && dynamicMode ? "wss://{ip}:8001" : rawUrl
                let disc = dynamicMode ? discoveryUrl.trimmingCharacters(in: .whitespacesAndNewlines) : ""
                let tok = dynamicMode ? discoveryToken.trimmingCharacters(in: .whitespacesAndNewlines) : ""
                let sec = secret.trimmingCharacters(in: .whitespacesAndNewlines)
                let pin = tlsPin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

                if dynamicMode && !disc.hasPrefix("http://") && !disc.hasPrefix("https://") {
                    errorText = "IP 查询接口 URL 必须以 http:// 或 https:// 开头"
                } else if !url.hasPrefix("wss://") && !url.hasPrefix("ws://") {
                    errorText = "Relay URL / 模板必须以 wss:// 或 ws:// 开头"
                } else if sec.isEmpty {
                    errorText = "请填写 Secret"
                } else if !pin.isEmpty && pin.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) == nil {
                    errorText = "TLS 指纹必须是 64 位十六进制 SHA-256"
                } else {
                    errorText = nil
                    controller.applyConfig(
                        PairingConfig(
                            id: controller.config.id,
                            profileName: profileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "默认" : profileName.trimmingCharacters(in: .whitespacesAndNewlines),
                            relayUrl: url,
                            discoveryUrl: disc,
                            discoveryToken: tok,
                            secret: sec,
                            tlsPin: pin,
                            preferredHostId: preferredHost.trimmingCharacters(in: .whitespacesAndNewlines)
                        )
                    )
                }
            } label: {
                Text("保存并连接")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(HerdrColors.accent)

            if controller.profiles.count > 1 {
                Button(role: .destructive) {
                    controller.deleteProfile(controller.config.id)
                } label: {
                    Text("删除此配置")
                        .font(.footnote)
                        .frame(maxWidth: .infinity)
                }
            } else if controller.config.isValid {
                Button(role: .destructive) {
                    controller.disconnectAndReset()
                } label: {
                    Text("清除配对并断开")
                        .font(.footnote)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(14)
        .background(HerdrColors.surface)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(HerdrColors.border, lineWidth: 1))
        .cornerRadius(14)
    }

    private func runDiscoveryTest() {
        testingDiscovery = true
        discoveryTestMsg = nil
        let testCfg = PairingConfig(
            id: controller.config.id,
            profileName: profileName,
            relayUrl: relayUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "wss://{ip}:8001" : relayUrl,
            discoveryUrl: discoveryUrl,
            discoveryToken: discoveryToken,
            secret: secret
        )
        Task {
            do {
                let resolved = try await EndpointResolver.shared.resolve(config: testCfg, forceRefresh: true)
                await MainActor.run {
                    testingDiscovery = false
                    discoveryTestOk = true
                    discoveryTestMsg = "解析成功 -> \(resolved)"
                }
            } catch {
                await MainActor.run {
                    testingDiscovery = false
                    discoveryTestOk = false
                    discoveryTestMsg = "解析失败: \(error.localizedDescription)"
                }
            }
        }
    }

    private var diagnosticsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(
                get: { controller.remoteDiagEnabled },
                set: { controller.setRemoteDiagEnabled($0) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("远程诊断日志（只读脱敏）")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(HerdrColors.textPrimary)
                    Text(controller.remoteDiagEnabled
                         ? "允许同房间 Mac 通过 tb-diag 拉取 (\(controller.diagHostId))"
                         : "已关闭远程拉取，仅保留本机查看")
                        .font(.caption)
                        .foregroundColor(HerdrColors.textSecondary)
                }
            }

            Button {
                showDiagLogs = true
            } label: {
                Text("查看 / 复制运行日志")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
        .padding(14)
        .background(HerdrColors.surface)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(HerdrColors.border, lineWidth: 1))
        .cornerRadius(14)
    }

    private var versionCard: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("版本 v\(AppController.appVersion)")
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(HerdrColors.textPrimary)
                if let tag = controller.latestReleaseTag {
                    Text("发现新版本 \(tag)")
                        .font(.caption)
                        .foregroundColor(HerdrColors.green)
                } else {
                    Text("直连 Mac Herdr 公开 API")
                        .font(.caption)
                        .foregroundColor(HerdrColors.textSecondary)
                }
            }
            Spacer()
            if let url = controller.latestReleaseURL {
                Link("查看发布页", destination: url)
                    .font(.footnote.weight(.semibold))
            } else {
                Button("检查更新") {
                    controller.checkGitHubRelease(silent: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(14)
        .background(HerdrColors.surface)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(HerdrColors.border, lineWidth: 1))
        .cornerRadius(14)
    }

    private func importPairingLink(_ raw: String) {
        do {
            let parsed = try PairingConfig.parsePairingUri(raw)
            errorText = nil
            controller.importPairingConfig(parsed)
        } catch {
            errorText = error.localizedDescription
        }
    }
}

private struct DiagnosticsLogSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private var logText: String {
        AppDiagnostics.shared.formatPlainText(
            appVersion: AppController.appVersion,
            deviceDescription: "\(UIDevice.current.model) iOS \(UIDevice.current.systemVersion)"
        )
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(logText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(HerdrColors.textSecondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .background(HerdrColors.background.ignoresSafeArea())
            .navigationTitle("诊断日志（已脱敏）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(copied ? "已复制" : "复制全部") {
                        UIPasteboard.general.string = logText
                        copied = true
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
