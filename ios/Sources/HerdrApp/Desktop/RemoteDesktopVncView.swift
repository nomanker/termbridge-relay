import Security
import SwiftUI
import UIKit
import WebKit

private struct VncShortcut: Identifiable {
    let label: String
    let code: String
    var id: String { code }
}

private let VNC_SHORTCUTS: [VncShortcut] = [
    VncShortcut(label: "Esc", code: "esc"),
    VncShortcut(label: "Tab", code: "tab"),
    VncShortcut(label: "⌫", code: "backspace"),
    VncShortcut(label: "Enter", code: "enter"),
    VncShortcut(label: "⌘C", code: "cmd_c"),
    VncShortcut(label: "⌘V", code: "cmd_v"),
    VncShortcut(label: "⌘A", code: "cmd_a"),
    VncShortcut(label: "←桌面", code: "space_left"),
    VncShortcut(label: "桌面→", code: "space_right"),
    VncShortcut(label: "调度中心", code: "mission_control"),
]

struct RemoteDesktopVncView: View {
    let config: PairingConfig
    let hostId: String
    let hostName: String
    let initialNotice: String?
    let onDismiss: () -> Void

    @StateObject private var vm: VncDesktopViewModel
    @State private var showKeyboardBar = false
    @State private var textInput = ""

    init(
        config: PairingConfig,
        hostId: String,
        hostName: String,
        initialNotice: String? = nil,
        onDismiss: @escaping () -> Void
    ) {
        self.config = config
        self.hostId = hostId
        self.hostName = hostName
        self.initialNotice = initialNotice
        self.onDismiss = onDismiss
        _vm = StateObject(wrappedValue: VncDesktopViewModel(config: config, hostId: hostId, hostName: hostName))
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider().background(HerdrColors.border)

            if let notice = initialNotice, vm.showNotice {
                Text(notice)
                    .font(.caption)
                    .foregroundColor(HerdrColors.amber)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(HerdrColors.amber.opacity(0.14))
            }

            ZStack {
                NoVncWebViewRepresentable(vm: vm)
                    .background(Color.black)

                if let overlay = vm.overlayMessage {
                    VStack(spacing: 14) {
                        if vm.overlaySpinner {
                            ProgressView().tint(HerdrColors.accent)
                        }
                        Text(overlay)
                            .font(.subheadline)
                            .foregroundColor(HerdrColors.textPrimary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)

                        if vm.overlayShowActions {
                            HStack(spacing: 12) {
                                Button("重新连接") { vm.reconnect() }
                                    .buttonStyle(.borderedProminent)
                                    .tint(HerdrColors.accent)

                                Button("清除密码重登") { vm.clearSavedCredsAndReconnect() }
                                    .buttonStyle(.bordered)
                                    .tint(HerdrColors.textPrimary)
                            }
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black.opacity(0.78))
                }
            }

            if showKeyboardBar {
                Divider().background(HerdrColors.border)
                keyboardBar
            }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .sheet(isPresented: $vm.showCredentialsPrompt) {
            VncCredentialsSheet(vm: vm)
        }
        .onAppear {
            if initialNotice != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                    vm.showNotice = false
                }
            }
        }
        .onDisappear { vm.shutdown() }
    }

    private var topBar: some View {
        HStack(spacing: 6) {
            Button {
                vm.shutdown()
                onDismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.headline)
                    .foregroundColor(HerdrColors.textPrimary)
                    .padding(7)
            }

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Circle().fill(vm.statusColor).frame(width: 7, height: 7)
                    Text(vm.desktopName.isEmpty ? hostName : vm.desktopName)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(HerdrColors.textPrimary)
                        .lineLimit(1)
                }
                Text(vm.statusSubtitle)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(HerdrColors.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            pill(vm.viewOnly ? "仅看" : "触控", active: !vm.viewOnly) {
                vm.toggleViewOnly()
            }
            pill(vm.fitScreen ? "适应" : "放大", active: !vm.fitScreen) {
                vm.toggleScaleMode()
            }
            pill("键盘", active: showKeyboardBar) {
                showKeyboardBar.toggle()
            }
            pill("重连", active: false) {
                vm.reconnect()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(HerdrColors.surface)
    }

    private func pill(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(active ? HerdrColors.accent : HerdrColors.textPrimary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4.5)
                .background(active ? HerdrColors.accent.opacity(0.22) : HerdrColors.surfaceElevated)
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(active ? HerdrColors.accent.opacity(0.7) : HerdrColors.border, lineWidth: 1))
                .cornerRadius(7)
        }
        .buttonStyle(.plain)
    }

    private var keyboardBar: some View {
        VStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(VNC_SHORTCUTS) { sc in
                        Button {
                            vm.sendSpecialKey(sc.code)
                        } label: {
                            Text(sc.label)
                                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                .foregroundColor(HerdrColors.textPrimary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(HerdrColors.surfaceElevated)
                                .cornerRadius(7)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
            }

            HStack(spacing: 8) {
                TextField("输入文字发送到 Mac...", text: $textInput)
                    .font(.subheadline)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(HerdrColors.background)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(HerdrColors.border, lineWidth: 1))
                    .cornerRadius(10)
                    .submitLabel(.send)
                    .onSubmit { submitText() }

                Button("发送") { submitText() }
                    .buttonStyle(.borderedProminent)
                    .tint(HerdrColors.accent)
            }
            .padding(.horizontal, 10)
        }
        .padding(.vertical, 8)
        .background(HerdrColors.surface)
    }

    private func submitText() {
        let txt = textInput
        guard !txt.isEmpty else { return }
        textInput = ""
        vm.sendText(txt)
    }
}

private struct VncCredentialsSheet: View {
    @ObservedObject var vm: VncDesktopViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Mac 屏幕共享认证") {
                    if vm.needsUsername {
                        TextField("Mac 用户名", text: $vm.credUsername)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    SecureField("Mac 登录密码", text: $vm.credPassword)
                    Toggle("在本机记住该 Mac 登录密码", isOn: $vm.rememberCreds)
                }
            }
            .navigationTitle("输入 Mac 凭据")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("登录") {
                        vm.submitCredentials()
                        dismiss()
                    }
                    .disabled(vm.credPassword.isEmpty)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

@MainActor
final class VncDesktopViewModel: ObservableObject {
    let config: PairingConfig
    let hostId: String
    let hostName: String

    @Published var desktopName: String = ""
    @Published var statusColor: Color = HerdrColors.amber
    @Published var statusSubtitle: String = "VNC 连接中..."
    @Published var overlayMessage: String? = "正在连接 Mac 远程桌面 (VNC)..."
    @Published var overlaySpinner: Bool = true
    @Published var overlayShowActions: Bool = false
    @Published var viewOnly: Bool = false
    @Published var fitScreen: Bool = true
    @Published var showNotice: Bool = true

    @Published var showCredentialsPrompt: Bool = false
    @Published var needsUsername: Bool = true
    @Published var credUsername: String = ""
    @Published var credPassword: String = ""
    @Published var rememberCreds: Bool = true

    weak var webView: WKWebView?
    private var tunnel: DesktopTunnelClient?
    private var savedAttempted = false
    private var rxBuffer = Data()
    private let rxLock = NSLock()
    private var rxFlushScheduled = false

    private var credKey: String { "\(config.id):\(hostId)" }

    init(config: PairingConfig, hostId: String, hostName: String) {
        self.config = config
        self.hostId = hostId
        self.hostName = hostName
        if let saved = VncKeychain.load(key: credKey) {
            self.credUsername = saved.username
            self.credPassword = saved.password
        }
    }

    func onPageReady() {
        AppDiagnostics.shared.info("VNC", "noVNC page ready host=\(hostId)")
        connectTunnel()
    }

    func reconnect() {
        evalJs("window.__vnc && window.__vnc.disconnect && window.__vnc.disconnect();")
        connectTunnel()
    }

    func clearSavedCredsAndReconnect() {
        VncKeychain.delete(key: credKey)
        credUsername = ""
        credPassword = ""
        savedAttempted = false
        reconnect()
    }

    func shutdown() {
        tunnel?.close(reason: "closed")
        tunnel = nil
    }

    func toggleViewOnly() {
        viewOnly.toggle()
        evalJs("window.__vnc && window.__vnc.setViewOnly && window.__vnc.setViewOnly(\(viewOnly ? "true" : "false"));")
    }

    func toggleScaleMode() {
        fitScreen.toggle()
        evalJs("window.__vnc && window.__vnc.setScaleMode && window.__vnc.setScaleMode(\(fitScreen ? "true" : "false"));")
    }

    func sendSpecialKey(_ code: String) {
        let safe = jsString(code)
        evalJs("window.__vnc && window.__vnc.sendSpecialKey && window.__vnc.sendSpecialKey(\(safe));")
    }

    func sendText(_ text: String) {
        let safe = jsString(text)
        evalJs("window.__vnc && window.__vnc.sendText && window.__vnc.sendText(\(safe));")
    }

    func submitCredentials() {
        if rememberCreds {
            VncKeychain.save(key: credKey, username: credUsername, password: credPassword)
        }
        let u = jsString(credUsername)
        let p = jsString(credPassword)
        evalJs("window.__vnc && window.__vnc.sendCredentials && window.__vnc.sendCredentials(\(u), \(p));")
    }

    func handleBridgeCall(fn: String, args: [Any]) {
        switch fn {
        case "onPageReady":
            onPageReady()
        case "sendBase64":
            if let b64 = args.first as? String, let data = Data(base64Encoded: b64) {
                tunnel?.send(data)
            }
        case "requestClose":
            tunnel?.close(reason: "js requested close")
        case "onLog":
            let level = (args.first as? String) ?? "I"
            let msg = (args.count > 1 ? "\(args[1])" : "")
            if level == "E" {
                AppDiagnostics.shared.error("VNC_JS", msg)
            } else if level == "W" {
                AppDiagnostics.shared.warn("VNC_JS", msg)
            } else {
                AppDiagnostics.shared.info("VNC", msg)
            }
        case "onStatus":
            let st = (args.first as? String) ?? ""
            let detail = (args.count > 1 ? "\(args[1])" : "")
            handleStatus(state: st, detail: detail)
        case "onCredentialsRequired":
            let typesJson = (args.first as? String) ?? "[]"
            needsUsername = typesJson.contains("username")
            if !savedAttempted, let saved = VncKeychain.load(key: credKey), !saved.password.isEmpty {
                savedAttempted = true
                credUsername = saved.username
                credPassword = saved.password
                submitCredentials()
            } else {
                showCredentialsPrompt = true
            }
        case "onSecurityFailure":
            let reason = (args.first as? String) ?? "认证失败"
            savedAttempted = true
            statusColor = HerdrColors.red
            statusSubtitle = "认证失败"
            overlayMessage = "Mac 登录认证失败: \(reason)"
            overlaySpinner = false
            overlayShowActions = true
        case "onDesktopName":
            if let name = args.first as? String, !name.isEmpty {
                desktopName = name
            }
        default:
            break
        }
    }

    private func handleStatus(state: String, detail: String) {
        switch state {
        case "connected":
            statusColor = HerdrColors.green
            statusSubtitle = detail.isEmpty ? "VNC 已连接" : detail
            overlayMessage = nil
            overlaySpinner = false
            overlayShowActions = false
        case "connecting":
            statusColor = HerdrColors.amber
            statusSubtitle = detail.isEmpty ? "VNC 连接中..." : detail
        case "error", "disconnected":
            statusColor = HerdrColors.red
            statusSubtitle = state == "error" ? "VNC 错误" : "已断开"
            overlayMessage = detail.isEmpty ? "远程桌面连接已断开" : detail
            overlaySpinner = false
            overlayShowActions = true
        default:
            if !detail.isEmpty { statusSubtitle = detail }
        }
    }

    private func connectTunnel() {
        tunnel?.close(reason: "reconnect")
        tunnel = nil
        rxLock.lock()
        rxBuffer.removeAll()
        rxFlushScheduled = false
        rxLock.unlock()

        overlayMessage = "正在连接 Mac 远程桌面 (VNC)..."
        overlaySpinner = true
        overlayShowActions = false
        statusColor = HerdrColors.amber
        statusSubtitle = "VNC 连接中..."

        evalJs("window.__vnc && window.__vnc.start && window.__vnc.start();")

        let client = DesktopTunnelClient(
            config: config,
            hostId: hostId,
            target: "vnc",
            onOpen: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.evalJs("window.__vnc && window.__vnc.onOpen && window.__vnc.onOpen();")
                }
            },
            onData: { [weak self] chunk in
                self?.enqueueRx(chunk)
            },
            onError: { [weak self] msg in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let safe = self.jsString(msg)
                    self.evalJs("window.__vnc && window.__vnc.onError && window.__vnc.onError(\(safe));")
                    self.statusColor = HerdrColors.red
                    self.statusSubtitle = "连接失败"
                    self.overlayMessage = msg
                    self.overlaySpinner = false
                    self.overlayShowActions = true
                }
            },
            onClose: { [weak self] reason in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let safe = self.jsString(reason)
                    self.evalJs("window.__vnc && window.__vnc.onClose && window.__vnc.onClose(\(safe));")
                }
            }
        )
        tunnel = client
        client.connect()
    }

    /// Coalesces incoming VNC chunks up to 192 KiB per main-thread JS dispatch.
    private func enqueueRx(_ chunk: Data) {
        rxLock.lock()
        rxBuffer.append(chunk)
        let shouldSchedule = !rxFlushScheduled
        if shouldSchedule { rxFlushScheduled = true }
        rxLock.unlock()

        if shouldSchedule {
            DispatchQueue.main.async { [weak self] in
                self?.flushRxBatch()
            }
        }
    }

    private func flushRxBatch() {
        let maxBatch = 192 * 1024
        rxLock.lock()
        guard !rxBuffer.isEmpty else {
            rxFlushScheduled = false
            rxLock.unlock()
            return
        }
        let batch: Data
        let hasMore: Bool
        if rxBuffer.count <= maxBatch {
            batch = rxBuffer
            rxBuffer = Data()
            rxFlushScheduled = false
            hasMore = false
        } else {
            batch = Data(rxBuffer.prefix(maxBatch))
            rxBuffer = Data(rxBuffer.dropFirst(maxBatch))
            hasMore = true
        }
        rxLock.unlock()

        let b64 = batch.base64EncodedString()
        evalJs("window.__vnc && window.__vnc.onData && window.__vnc.onData('\(b64)');")

        if hasMore {
            DispatchQueue.main.async { [weak self] in
                self?.flushRxBatch()
            }
        }
    }

    private func evalJs(_ js: String) {
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    private func jsString(_ str: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [str]),
           let arrStr = String(data: data, encoding: .utf8),
           arrStr.count >= 2 {
            return String(arrStr.dropFirst().dropLast())
        }
        return "\"\""
    }
}

private struct NoVncWebViewRepresentable: UIViewRepresentable {
    @ObservedObject var vm: VncDesktopViewModel

    func makeCoordinator() -> Coordinator {
        Coordinator(vm: vm)
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.setURLSchemeHandler(NoVncSchemeHandler(), forURLScheme: "tbnovnc")

        let bridgeShim = """
        window.VncBridge = {
          onLog: function(l, m) { webkit.messageHandlers.VncBridge.postMessage({fn:'onLog', args:[l, String(m)]}); },
          sendBase64: function(b) { webkit.messageHandlers.VncBridge.postMessage({fn:'sendBase64', args:[b]}); },
          requestClose: function() { webkit.messageHandlers.VncBridge.postMessage({fn:'requestClose', args:[]}); },
          onStatus: function(s, d) { webkit.messageHandlers.VncBridge.postMessage({fn:'onStatus', args:[s, d || '']}); },
          onCredentialsRequired: function(t) { webkit.messageHandlers.VncBridge.postMessage({fn:'onCredentialsRequired', args:[t]}); },
          onSecurityFailure: function(r) { webkit.messageHandlers.VncBridge.postMessage({fn:'onSecurityFailure', args:[r]}); },
          onDesktopName: function(n) { webkit.messageHandlers.VncBridge.postMessage({fn:'onDesktopName', args:[n]}); },
          onPageReady: function() { webkit.messageHandlers.VncBridge.postMessage({fn:'onPageReady', args:[]}); }
        };
        """
        cfg.userContentController.addUserScript(WKUserScript(source: bridgeShim, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        cfg.userContentController.add(context.coordinator, name: "VncBridge")

        let web = WKWebView(frame: .zero, configuration: cfg)
        web.isOpaque = false
        web.backgroundColor = .black
        web.scrollView.isScrollEnabled = false
        web.scrollView.bounces = false
        vm.webView = web

        if let url = URL(string: "tbnovnc://app/index.html") {
            web.load(URLRequest(url: url))
        }
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKScriptMessageHandler {
        let vm: VncDesktopViewModel
        init(vm: VncDesktopViewModel) { self.vm = vm }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any],
                  let fn = body["fn"] as? String else { return }
            let args = (body["args"] as? [Any]) ?? []
            Task { @MainActor in
                vm.handleBridgeCall(fn: fn, args: args)
            }
        }
    }
}

private final class NoVncSchemeHandler: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(NSError(domain: "NoVnc", code: 404))
            return
        }
        var rel = url.path
        if rel.hasPrefix("/") { rel.removeFirst() }
        if rel.isEmpty { rel = "index.html" }

        guard let base = Bundle.main.resourceURL?.appendingPathComponent("novnc") else {
            urlSchemeTask.didFailWithError(NSError(domain: "NoVnc", code: 404))
            return
        }
        let fileURL = base.appendingPathComponent(rel).standardizedFileURL
        guard fileURL.path.hasPrefix(base.standardizedFileURL.path),
              let data = try? Data(contentsOf: fileURL) else {
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
            urlSchemeTask.didReceive(resp)
            urlSchemeTask.didFinish()
            return
        }

        let mime: String
        switch fileURL.pathExtension.lowercased() {
        case "html": mime = "text/html; charset=utf-8"
        case "js": mime = "application/javascript; charset=utf-8"
        case "css": mime = "text/css; charset=utf-8"
        case "svg": mime = "image/svg+xml"
        case "png": mime = "image/png"
        case "json": mime = "application/json"
        default: mime = "application/octet-stream"
        }

        let resp = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": mime,
                "Content-Length": "\(data.count)",
                "Access-Control-Allow-Origin": "*",
            ]
        )!
        urlSchemeTask.didReceive(resp)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

private enum VncKeychain {
    private static let service = "dev.termbridge.herdr.ios.vnc"

    static func save(key: String, username: String, password: String) {
        let payload: [String: String] = ["u": username, "p": password]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        delete(key: key)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func load(key: String) -> (username: String, password: String)? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return nil
        }
        return (obj["u"] ?? "", obj["p"] ?? "")
    }

    static func delete(key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
