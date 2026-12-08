import SwiftUI
import UIKit

struct PairingView: View {
    @ObservedObject var controller: AppController

    @State private var relayUrl = ""
    @State private var secret = ""
    @State private var tlsPin = ""
    @State private var preferredHost = ""
    @State private var showSecret = false
    @State private var showQRScanner = false
    @State private var showDiagLogs = false
    @State private var errorText: String? = nil

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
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
            .onAppear {
                relayUrl = controller.config.relayUrl
                secret = controller.config.secret
                tlsPin = controller.config.tlsPin
                preferredHost = controller.config.preferredHostId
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

    private var quickPairCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("快速配对")
                .font(.headline)
                .foregroundColor(HerdrColors.textPrimary)
            Text("打开 Mac 版 TermBridge Herdr → 点击「二维码」或「复制链接」，即可自动导入中继地址、密钥与自签证书指纹。")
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
            Text("手动配置")
                .font(.headline)
                .foregroundColor(HerdrColors.textPrimary)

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
                let url = relayUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                let sec = secret.trimmingCharacters(in: .whitespacesAndNewlines)
                let pin = tlsPin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !url.hasPrefix("wss://") && !url.hasPrefix("ws://") {
                    errorText = "Relay URL 必须以 wss:// 或 ws:// 开头"
                } else if sec.isEmpty {
                    errorText = "请填写 Secret"
                } else if !pin.isEmpty && pin.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) == nil {
                    errorText = "TLS 指纹必须是 64 位十六进制 SHA-256"
                } else {
                    errorText = nil
                    controller.applyConfig(
                        PairingConfig(
                            relayUrl: url,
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

            if controller.config.isValid {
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
            relayUrl = parsed.relayUrl
            secret = parsed.secret
            tlsPin = parsed.tlsPin
            preferredHost = parsed.preferredHostId
            errorText = nil
            controller.applyConfig(parsed)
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
