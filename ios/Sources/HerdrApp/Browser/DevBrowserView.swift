import AVFoundation
import Network
import SwiftUI
import UIKit
import WebKit

/// Remote localhost preview browser (`DevBrowserActivity` parity).
/// Uses a dedicated non-persistent `WKWebsiteDataStore` with iOS 17+ `ProxyConfiguration(socksv5Proxy:)`
/// pointing at `LocalDevProxy` (`127.0.0.1:<ephemeral>`), keeping authentic `http://localhost:<port>`
/// origins, HMR WebSockets, and strict loopback-only routing isolated from the main app.
struct DevBrowserView: View {
    let request: DevBrowserLaunchRequest
    let onDismiss: () -> Void

    @StateObject private var vm: DevBrowserViewModel

    init(request: DevBrowserLaunchRequest, onDismiss: @escaping () -> Void) {
        self.request = request
        self.onDismiss = onDismiss
        _vm = StateObject(wrappedValue: DevBrowserViewModel(request: request))
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            urlBar
            statusBar
            Divider().background(HerdrColors.border)

            ZStack {
                if let port = vm.proxyPort {
                    DevBrowserWebView(vm: vm, proxyPort: port)
                        .background(HerdrColors.background)
                } else {
                    VStack(spacing: 10) {
                        ProgressView().tint(HerdrColors.accent)
                        Text(vm.statusText)
                            .font(.caption)
                            .foregroundColor(HerdrColors.textSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(HerdrColors.background)
                }
            }
        }
        .background(HerdrColors.background.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .alert("允许网页使用麦克风？", isPresented: Binding(
            get: { vm.pendingMicPrompt != nil },
            set: { if !$0 { vm.resolveMicPrompt(allow: false) } }
        )) {
            Button("拒绝", role: .cancel) { vm.resolveMicPrompt(allow: false) }
            Button("允许") { vm.resolveMicPrompt(allow: true) }
        } message: {
            if let origin = vm.pendingMicPrompt?.origin {
                Text("\(origin) 请求语音输入。")
            }
        }
        .onAppear { vm.startProxy() }
        .onDisappear { vm.shutdown() }
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            Button {
                if vm.canGoBack {
                    vm.goBack()
                } else {
                    vm.shutdown()
                    onDismiss()
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                    Text("返回")
                        .font(.subheadline)
                }
                .foregroundColor(HerdrColors.textPrimary)
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
            }

            Text("电脑开发预览 · \(request.hostName)")
                .font(.subheadline.weight(.semibold))
                .foregroundColor(HerdrColors.textPrimary)
                .lineLimit(1)

            Spacer()

            Button {
                vm.reload()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .foregroundColor(HerdrColors.textPrimary)
                    .padding(7)
            }

            Button {
                vm.shutdown()
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .foregroundColor(HerdrColors.textSecondary)
                    .padding(7)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(HerdrColors.surface)
    }

    private var urlBar: some View {
        HStack(spacing: 8) {
            TextField("http://localhost:8765", text: $vm.urlInput)
                .font(.system(.footnote, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.go)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(HerdrColors.background)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(HerdrColors.border, lineWidth: 1))
                .cornerRadius(10)
                .onSubmit { vm.navigateToInput() }

            Button("打开") {
                vm.navigateToInput()
            }
            .buttonStyle(.borderedProminent)
            .tint(HerdrColors.accent)
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(HerdrColors.surface)
    }

    private var statusBar: some View {
        HStack(spacing: 6) {
            if vm.isLoading {
                ProgressView()
                    .tint(HerdrColors.accent)
                    .scaleEffect(0.65)
            }
            Text(vm.statusText)
                .font(.caption2)
                .foregroundColor(vm.isError ? HerdrColors.red : HerdrColors.textSecondary)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(HerdrColors.surfaceElevated.opacity(0.65))
    }
}

struct PendingMicPermission {
    let origin: String
    let decisionHandler: (WKPermissionDecision) -> Void
}

@MainActor
final class DevBrowserViewModel: ObservableObject {
    let request: DevBrowserLaunchRequest

    @Published var urlInput: String
    @Published var statusText: String = "正在启动本地中转代理..."
    @Published var isLoading: Bool = false
    @Published var isError: Bool = false
    @Published var canGoBack: Bool = false
    @Published var proxyPort: UInt16? = nil
    @Published var pendingMicPrompt: PendingMicPermission? = nil

    weak var webView: WKWebView?
    private var proxy: LocalDevProxy?
    private var initialLoadTriggered = false

    init(request: DevBrowserLaunchRequest) {
        self.request = request
        self.urlInput = request.initialUrl.isEmpty ? "http://localhost:8765" : request.initialUrl
    }

    func startProxy() {
        guard proxy == nil else { return }
        let p = LocalDevProxy(config: request.config, hostId: request.hostId)
        proxy = p
        Task {
            do {
                let boundPort = try await p.start()
                proxyPort = boundPort
                statusText = "通过中转访问这台电脑的 localhost"
                isError = false
                if !request.initialUrl.isEmpty {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        self.triggerInitialLoadIfNeeded()
                    }
                }
            } catch {
                statusText = "本地代理启动失败: \(error.localizedDescription)"
                isError = true
            }
        }
    }

    func triggerInitialLoadIfNeeded() {
        guard !initialLoadTriggered, !request.initialUrl.isEmpty, webView != nil else { return }
        initialLoadTriggered = true
        navigate(to: request.initialUrl)
    }

    func navigateToInput() {
        navigate(to: urlInput)
    }

    func navigate(to raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            statusText = "请输入电脑的 http://localhost:端口 地址"
            isError = true
            return
        }
        let candidate = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        if let normalized = DevUrlPolicy.normalize(candidate), let url = URL(string: normalized) {
            urlInput = normalized
            isError = false
            isLoading = true
            statusText = "正在通过中转加载…"
            webView?.load(URLRequest(url: url))
            return
        }
        if DevUrlPolicy.isHttpUrl(candidate), let external = URL(string: candidate) {
            UIApplication.shared.open(external)
            return
        }
        statusText = "请输入电脑的 http://localhost:端口 地址"
        isError = true
    }

    func goBack() {
        webView?.goBack()
    }

    func reload() {
        webView?.reload()
    }

    func cancelPendingMicPrompt() {
        if let pending = pendingMicPrompt {
            pendingMicPrompt = nil
            pending.decisionHandler(.deny)
        }
    }

    func requestMicPermission(originUrl: String, currentPageUrl: String?, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        guard let reqOrigin = DevUrlPolicy.origin(originUrl),
              let pageOrigin = DevUrlPolicy.origin(currentPageUrl),
              reqOrigin == pageOrigin else {
            decisionHandler(.deny)
            return
        }
        cancelPendingMicPrompt()
        pendingMicPrompt = PendingMicPermission(origin: reqOrigin, decisionHandler: decisionHandler)
    }

    func resolveMicPrompt(allow: Bool) {
        guard let pending = pendingMicPrompt else { return }
        pendingMicPrompt = nil
        guard allow else {
            pending.decisionHandler(.deny)
            return
        }
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            Task { @MainActor [weak self] in
                guard let self else {
                    pending.decisionHandler(.deny)
                    return
                }
                let stillSameOrigin = DevUrlPolicy.origin(self.webView?.url?.absoluteString) == pending.origin
                pending.decisionHandler((granted && stillSameOrigin) ? .grant : .deny)
            }
        }
    }

    func shutdown() {
        cancelPendingMicPrompt()
        webView?.stopLoading()
        proxy?.stop()
        proxy = nil
    }
}

private struct DevBrowserWebView: UIViewRepresentable {
    @ObservedObject var vm: DevBrowserViewModel
    let proxyPort: UInt16

    func makeCoordinator() -> Coordinator {
        Coordinator(vm: vm)
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true

        let store = WKWebsiteDataStore.nonPersistent()
        if let nwPort = NWEndpoint.Port(rawValue: proxyPort) {
            let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
            let proxyCfg = ProxyConfiguration(socksv5Proxy: endpoint)
            store.proxyConfigurations = [proxyCfg]
        }
        cfg.websiteDataStore = store

        let web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.allowsBackForwardNavigationGestures = true
        web.backgroundColor = UIColor(HerdrColors.background)
        vm.webView = web
        vm.triggerInitialLoadIfNeeded()
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let vm: DevBrowserViewModel
        init(vm: DevBrowserViewModel) { self.vm = vm }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            let abs = url.absoluteString
            if abs == "about:blank" {
                decisionHandler(.allow)
                return
            }
            if DevUrlPolicy.normalize(abs) != nil {
                decisionHandler(.allow)
                return
            }
            if navigationAction.targetFrame?.isMainFrame == true, DevUrlPolicy.isHttpUrl(abs) {
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.cancel)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            Task { @MainActor in
                vm.cancelPendingMicPrompt()
                vm.isLoading = true
                vm.isError = false
                vm.statusText = "正在通过中转加载…"
                if let u = webView.url?.absoluteString, !u.isEmpty {
                    vm.urlInput = u
                }
                vm.canGoBack = webView.canGoBack
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in
                vm.isLoading = false
                vm.isError = false
                vm.canGoBack = webView.canGoBack
                if let u = webView.url?.absoluteString, !u.isEmpty {
                    vm.urlInput = u
                }
                let title = (webView.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                vm.statusText = title.isEmpty ? "电脑开发预览 · 已加载" : "电脑开发预览 · \(title)"
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            handleError(error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            handleError(error)
        }

        private func handleError(_ error: Error) {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
            Task { @MainActor in
                vm.isLoading = false
                vm.isError = true
                vm.statusText = "加载失败: \(error.localizedDescription)"
            }
        }

        func webView(
            _ webView: WKWebView,
            requestMediaCapturePermissionFor origin: WKSecurityOrigin,
            initiatedByFrame frame: WKFrameInfo,
            type: WKMediaCaptureType,
            decisionHandler: @escaping (WKPermissionDecision) -> Void
        ) {
            guard type == .microphone else {
                decisionHandler(.deny)
                return
            }
            let portPart = origin.port > 0 ? ":\(origin.port)" : ""
            let originStr = "\(origin.protocol)://\(origin.host)\(portPart)"
            Task { @MainActor in
                vm.requestMicPermission(
                    originUrl: originStr,
                    currentPageUrl: webView.url?.absoluteString,
                    decisionHandler: decisionHandler
                )
            }
        }
    }
}
