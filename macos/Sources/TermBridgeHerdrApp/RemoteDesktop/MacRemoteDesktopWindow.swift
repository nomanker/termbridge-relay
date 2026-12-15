import AppKit
import SwiftUI

private struct MacDesktopPreset: Identifiable {
    let id: String
    let label: String
    let maxWidth: Int
    let fps: Int
    let bitrateKbps: Int
}

private let MAC_DESKTOP_PRESETS: [MacDesktopPreset] = [
    MacDesktopPreset(id: "eco", label: "省流", maxWidth: 960, fps: 24, bitrateKbps: 500),
    MacDesktopPreset(id: "smooth", label: "流畅", maxWidth: 1280, fps: 30, bitrateKbps: 1000),
    MacDesktopPreset(id: "hd", label: "高清", maxWidth: 1920, fps: 30, bitrateKbps: 2400),
    MacDesktopPreset(id: "uhd", label: "超清", maxWidth: 2560, fps: 30, bitrateKbps: 4500),
]

@MainActor
final class MacRemoteDesktopWindowManager {
    static let shared = MacRemoteDesktopWindowManager()

    private var controllers: [String: MacRemoteDesktopWindowController] = [:]

    func open(config: RelayConfig, resolvedRelayURL: String?, host: OnlineHost) {
        if let existing = controllers[host.hostID], let win = existing.window, win.isVisible {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let wc = MacRemoteDesktopWindowController(
            config: config,
            resolvedRelayURL: resolvedRelayURL,
            host: host
        ) { [weak self] closedHostID in
            self?.controllers.removeValue(forKey: closedHostID)
        }
        controllers[host.hostID] = wc
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func closeAll() {
        let all = Array(controllers.values)
        controllers.removeAll()
        for wc in all {
            wc.shutdown()
            wc.close()
        }
    }
}

@MainActor
private final class MacRemoteDesktopWindowController: NSWindowController, NSWindowDelegate {
    private let hostID: String
    private let vm: MacRemoteDesktopViewModel
    private let onClosed: (String) -> Void

    init(
        config: RelayConfig,
        resolvedRelayURL: String?,
        host: OnlineHost,
        onClosed: @escaping (String) -> Void
    ) {
        self.hostID = host.hostID
        self.onClosed = onClosed
        self.vm = MacRemoteDesktopViewModel(
            config: config,
            resolvedRelayURL: resolvedRelayURL,
            host: host
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "远程桌面 · \(host.name)"
        window.minSize = NSSize(width: 640, height: 420)
        window.backgroundColor = .black
        window.collectionBehavior = [.fullScreenPrimary]
        window.center()

        super.init(window: window)
        window.delegate = self

        let rootView = MacRemoteDesktopView(vm: vm)
        window.contentView = NSHostingView(rootView: rootView)
        vm.start()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func shutdown() {
        vm.stop()
        MacLocalIMEGuard.shared.restoreIfNeeded()
        MacDockGestureTap.shared.setActiveView(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        vm.focusCanvasIfAppropriate()
    }

    func windowWillClose(_ notification: Notification) {
        vm.stop()
        MacLocalIMEGuard.shared.restoreIfNeeded()
        MacDockGestureTap.shared.setActiveView(nil)
        onClosed(hostID)
    }
}

@MainActor
private final class MacRemoteDesktopViewModel: ObservableObject {
    let config: RelayConfig
    let resolvedRelayURL: String?
    let host: OnlineHost

    @Published var presetIndex: Int = 2 // Default HD (1920px) for Mac-to-Mac
    @Published var controlEnabled: Bool = true
    @Published var inputMode: MacDesktopInputMode = .remote
    @Published var remoteSupportsKeyEvents: Bool = false
    @Published var composingText: String? = nil
    @Published var zoomPercent: Int = 100
    @Published var statusColor: Color = .orange
    @Published var statusText: String = "H.264 连接中..."
    @Published var overlayMessage: String? = "正在建立 H.264 硬件实时流..."
    @Published var overlaySpinner: Bool = true
    @Published var accessibilityGranted: Bool = true
    @Published var showTextInputBar: Bool = false
    @Published var textDraft: String = ""

    weak var displayView: MacH264DisplayView? {
        didSet {
            displayView?.controlEnabled = controlEnabled
            displayView?.inputMode = inputMode
            displayView?.remoteSupportsKeyEvents = remoteSupportsKeyEvents
            focusCanvasIfAppropriate()
        }
    }

    private var client: MacRelayDesktopClient?
    private var firstFrameRendered = false
    private var stopped = false

    init(config: RelayConfig, resolvedRelayURL: String?, host: OnlineHost) {
        self.config = config
        self.resolvedRelayURL = resolvedRelayURL
        self.host = host
    }

    func start() {
        stopped = false
        connectClient()
    }

    func reconnect() {
        displayView?.reset()
        connectClient()
    }

    func stop() {
        stopped = true
        client?.close(reason: "window closed")
        client = nil
    }

    func selectPreset(_ idx: Int) {
        guard MAC_DESKTOP_PRESETS.indices.contains(idx) else { return }
        presetIndex = idx
        let p = MAC_DESKTOP_PRESETS[idx]
        client?.sendConfig(preset: p.id, maxWidth: p.maxWidth, fps: p.fps, bitrateKbps: p.bitrateKbps)
        statusText = "切换画质: \(p.label)..."
    }

    func toggleControl() {
        controlEnabled.toggle()
        displayView?.controlEnabled = controlEnabled
    }

    func toggleInputMode() {
        inputMode = (inputMode == .remote) ? .local : .remote
        displayView?.inputMode = inputMode
        if inputMode == .remote {
            composingText = nil
        }
        focusCanvasIfAppropriate()
    }

    func focusCanvasIfAppropriate() {
        guard !showTextInputBar, let view = displayView, let win = view.window else { return }
        if win.firstResponder !== view {
            win.makeFirstResponder(view)
        }
        view.updateLocalIMELock()
    }

    func sendMouse(_ action: MacMouseAction, _ nx: Double, _ ny: Double, _ buttons: UInt8, _ sdx: Int, _ sdy: Int) {
        guard controlEnabled else { return }
        client?.sendMouse(action: action, xNorm: nx, yNorm: ny, buttons: buttons, scrollDx: sdx, scrollDy: sdy)
    }

    func sendKey(_ code: String) {
        guard controlEnabled else { return }
        client?.sendKey(code)
    }

    func sendText(_ text: String) {
        guard controlEnabled, !text.isEmpty else { return }
        client?.sendText(text)
    }

    func sendRawKey(_ keyCode: UInt16, _ flagsMask: UInt32) {
        guard controlEnabled else { return }
        client?.sendRawKey(keyCode: keyCode, flagsMask: flagsMask)
    }

    func sendKeyEvent(_ keyCode: UInt16, _ down: Bool, _ flagsMask: UInt32, _ isFlag: Bool) {
        guard controlEnabled else { return }
        client?.sendKeyEvent(keyCode: keyCode, down: down, flagsMask: flagsMask, isFlag: isFlag)
    }

    func sendReleaseAll() {
        client?.sendReleaseAll()
    }

    func switchRemoteIME() {
        guard controlEnabled else { return }
        client?.sendSwitchIME()
    }

    func resetZoom() {
        displayView?.resetZoom()
        zoomPercent = 100
    }

    func zoomIn() {
        displayView?.adjustZoom(by: 1.25)
    }

    func zoomOut() {
        displayView?.adjustZoom(by: 0.8)
    }

    func pasteLocalClipboardText() {
        guard controlEnabled else { return }
        if let str = NSPasteboard.general.string(forType: .string), !str.isEmpty {
            client?.sendText(str)
        }
    }

    func requestKeyframe() {
        client?.sendRequestKeyframe()
    }

    func handleFirstFrameRendered() {
        firstFrameRendered = true
        overlayMessage = nil
        overlaySpinner = false
        statusColor = accessibilityGranted ? .green : .orange
        statusText = accessibilityGranted
            ? "H.264 实时 · \(MAC_DESKTOP_PRESETS[presetIndex].label)"
            : "观看模式（请在远端 Mac 辅助功能勾选 Tether）"
    }

    private func connectClient() {
        client?.close(reason: "reconnect")
        client = nil
        firstFrameRendered = false
        overlayMessage = "正在建立 H.264 硬件实时流..."
        overlaySpinner = true
        statusColor = .orange
        statusText = "H.264 连接中..."

        let p = MAC_DESKTOP_PRESETS[presetIndex]
        let stream = MacRelayDesktopClient(
            config: config,
            resolvedRelayURL: resolvedRelayURL,
            hostID: host.hostID,
            initialPreset: (p.id, p.maxWidth, p.fps, p.bitrateKbps),
            onHello: { [weak self] hello in
                Task { @MainActor [weak self] in
                    guard let self, !self.stopped else { return }
                    self.displayView?.videoWidth = CGFloat(max(1, hello.width))
                    self.displayView?.videoHeight = CGFloat(max(1, hello.height))
                    self.accessibilityGranted = hello.accessibility
                    self.remoteSupportsKeyEvents = hello.keyEvents
                    self.displayView?.remoteSupportsKeyEvents = hello.keyEvents
                    self.focusCanvasIfAppropriate()
                    if !self.firstFrameRendered {
                        self.statusText = "H.264 \(hello.width)×\(hello.height) 等待首帧..."
                    }
                }
            },
            onFrame: { [weak self] isKey, tsMs, annexB in
                self?.displayView?.enqueueFrame(isKey: isKey, tsMs: tsMs, annexB: annexB)
            },
            onStats: { [weak self] st in
                Task { @MainActor [weak self] in
                    guard let self, !self.stopped else { return }
                    self.accessibilityGranted = st.accessibility
                    if st.width > 0 && st.height > 0 {
                        self.displayView?.videoWidth = CGFloat(st.width)
                        self.displayView?.videoHeight = CGFloat(st.height)
                    }
                    let kb = String(format: "%.1fKB", st.avgFrameKb)
                    let base = "H.264 · \(st.fps)fps · \(kb) · \(st.kbps)kbps"
                    self.statusText = st.accessibility ? base : "\(base) · 远端未开辅助功能"
                    self.statusColor = st.accessibility ? .green : .orange
                }
            },
            onPermissionRequired: { [weak self] msg, ax in
                Task { @MainActor [weak self] in
                    guard let self, !self.stopped else { return }
                    self.accessibilityGranted = ax
                    self.statusColor = .orange
                    self.statusText = "需要远端 Mac 开启屏幕录制权限"
                    self.overlayMessage = msg
                    self.overlaySpinner = false
                }
            },
            onError: { [weak self] msg in
                Task { @MainActor [weak self] in
                    guard let self, !self.stopped else { return }
                    self.statusColor = .red
                    self.statusText = "连接失败"
                    self.overlayMessage = msg
                    self.overlaySpinner = false
                }
            },
            onClose: { [weak self] reason in
                Task { @MainActor [weak self] in
                    guard let self, !self.stopped else { return }
                    if self.overlayMessage == nil {
                        self.statusColor = .orange
                        self.statusText = "已断开"
                        self.overlayMessage = reason
                        self.overlaySpinner = false
                    }
                }
            }
        )
        client = stream
        stream.connect()
    }
}

private struct MacRemoteDesktopView: View {
    @ObservedObject var vm: MacRemoteDesktopViewModel

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()

            ZStack {
                MacH264CanvasRepresentable(vm: vm)
                    .background(Color.black)

                if let composing = vm.composingText, !composing.isEmpty {
                    VStack {
                        Spacer()
                        HStack(spacing: 6) {
                            Image(systemName: "character.textbox")
                                .font(.caption)
                                .foregroundColor(.accentColor)
                            Text(composing)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundColor(.white)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.82))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(Color.white.opacity(0.18), lineWidth: 1)
                        )
                        .cornerRadius(8)
                        .padding(.bottom, 16)
                    }
                    .allowsHitTesting(false)
                }

                if let msg = vm.overlayMessage {
                    VStack(spacing: 12) {
                        if vm.overlaySpinner {
                            ProgressView()
                                .controlSize(.regular)
                        } else {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.title)
                                .foregroundColor(.orange)
                        }
                        Text(msg)
                            .font(.body)
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 460)

                        if !vm.overlaySpinner {
                            Button("重试连接") {
                                vm.reconnect()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(28)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black.opacity(0.78))
                }
            }

            if vm.showTextInputBar {
                Divider()
                HStack(spacing: 8) {
                    TextField("输入中文/长文本发送到远端 Mac（回车发送）...", text: $vm.textDraft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            let t = vm.textDraft
                            vm.textDraft = ""
                            vm.sendText(t)
                        }
                    Button("发送") {
                        let t = vm.textDraft
                        vm.textDraft = ""
                        vm.sendText(t)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    Button("粘贴本机剪贴板") {
                        vm.pasteLocalClipboardText()
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(NSColor.windowBackgroundColor))
            }
        }
        .preferredColorScheme(.dark)
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(vm.statusColor)
                .frame(width: 8, height: 8)
            Text(vm.host.name)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Text(vm.statusText)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)

            Spacer()

            Picker("", selection: Binding(
                get: { vm.presetIndex },
                set: { vm.selectPreset($0) }
            )) {
                ForEach(Array(MAC_DESKTOP_PRESETS.enumerated()), id: \.offset) { idx, p in
                    Text(p.label).tag(idx)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(width: 196)

            if vm.zoomPercent > 100 {
                Button("\(vm.zoomPercent)%") {
                    vm.resetZoom()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("当前缩放比例（点击还原 100%；按住 Option + 双指滑动可平移画面）")
            }

            Button(vm.controlEnabled ? "控制中" : "仅观看") {
                vm.toggleControl()
            }
            .buttonStyle(.bordered)
            .tint(vm.controlEnabled ? .green : .orange)
            .controlSize(.small)

            Button {
                vm.toggleInputMode()
            } label: {
                Label(
                    vm.inputMode.label,
                    systemImage: vm.inputMode == .remote ? "globe" : "character.textbox"
                )
            }
            .buttonStyle(.bordered)
            .tint(vm.inputMode == .remote ? .blue : .purple)
            .controlSize(.small)
            .help(vm.inputMode.helpText)

            Menu("快捷键") {
                Button("切换远端输入法") { vm.switchRemoteIME() }
                Divider()
                Button("Esc") { vm.sendKey("esc") }
                Button("⌘ Tab") { vm.sendKey("cmd_tab") }
                Button("← 切换桌面") { vm.sendKey("space_left") }
                Button("切换桌面 →") { vm.sendKey("space_right") }
                Button("调度中心") { vm.sendKey("mission_control") }
                Button("应用窗口 (Exposé)") { vm.sendKey("app_expose") }
                Button("显示桌面") { vm.sendKey("show_desktop") }
                Button("启动台 (Launchpad)") { vm.sendKey("launchpad") }
                Divider()
                Button("放大画面 (+)") { vm.zoomIn() }
                Button("缩小画面 (-)") { vm.zoomOut() }
                Button("还原 100%") { vm.resetZoom() }
                Divider()
                Button("粘贴本机剪贴板文字") { vm.pasteLocalClipboardText() }
            }
            .controlSize(.small)
            .frame(width: 72)

            Button {
                vm.showTextInputBar.toggle()
            } label: {
                Image(systemName: "keyboard")
            }
            .buttonStyle(.bordered)
            .tint(vm.showTextInputBar ? .accentColor : nil)
            .controlSize(.small)
            .help("中文输入 / 粘贴文字发送条")

            Button {
                vm.reconnect()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("重新连接")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(NSColor.windowBackgroundColor))
    }
}

private struct MacH264CanvasRepresentable: NSViewRepresentable {
    @ObservedObject var vm: MacRemoteDesktopViewModel

    func makeNSView(context: Context) -> MacH264DisplayView {
        let view = MacH264DisplayView()
        view.controlEnabled = vm.controlEnabled
        view.inputMode = vm.inputMode
        view.remoteSupportsKeyEvents = vm.remoteSupportsKeyEvents
        view.onFirstFrameRendered = { [weak vm] in
            Task { @MainActor in vm?.handleFirstFrameRendered() }
        }
        view.onNeedKeyframe = { [weak vm] in
            Task { @MainActor in vm?.requestKeyframe() }
        }
        view.onMouseEvent = { [weak vm] action, nx, ny, buttons, dx, dy in
            Task { @MainActor in vm?.sendMouse(action, nx, ny, buttons, dx, dy) }
        }
        view.onKeyCode = { [weak vm] code in
            Task { @MainActor in vm?.sendKey(code) }
        }
        view.onText = { [weak vm] text in
            Task { @MainActor in vm?.sendText(text) }
        }
        view.onRawKey = { [weak vm] keyCode, mask in
            Task { @MainActor in vm?.sendRawKey(keyCode, mask) }
        }
        view.onKeyEvent = { [weak vm] keyCode, down, mask, isFlag in
            Task { @MainActor in vm?.sendKeyEvent(keyCode, down, mask, isFlag) }
        }
        view.onReleaseAll = { [weak vm] in
            Task { @MainActor in vm?.sendReleaseAll() }
        }
        view.onMarkedTextChanged = { [weak vm] text in
            Task { @MainActor in vm?.composingText = text }
        }
        view.onZoomChanged = { [weak vm] scale in
            Task { @MainActor in vm?.zoomPercent = Int((scale * 100).rounded()) }
        }
        vm.displayView = view
        return view
    }

    func updateNSView(_ nsView: MacH264DisplayView, context: Context) {
        nsView.controlEnabled = vm.controlEnabled
        nsView.inputMode = vm.inputMode
        nsView.remoteSupportsKeyEvents = vm.remoteSupportsKeyEvents
    }
}
