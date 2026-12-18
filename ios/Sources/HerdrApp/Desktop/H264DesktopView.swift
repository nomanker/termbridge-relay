import SwiftUI
import UIKit

private struct H264QualityPreset {
    let id: String
    let label: String
    let maxWidth: Int
    let fps: Int
    let bitrateKbps: Int
}

private let H264_PRESETS: [H264QualityPreset] = [
    H264QualityPreset(id: "eco", label: "省流", maxWidth: 960, fps: 24, bitrateKbps: 500),
    H264QualityPreset(id: "smooth", label: "流畅", maxWidth: 1280, fps: 30, bitrateKbps: 1000),
    H264QualityPreset(id: "hd", label: "高清", maxWidth: 1920, fps: 30, bitrateKbps: 2400),
]

private struct H264Shortcut: Identifiable {
    let label: String
    let code: String
    var id: String { code }
}

private let H264_SHORTCUTS: [H264Shortcut] = [
    H264Shortcut(label: "Esc", code: "esc"),
    H264Shortcut(label: "Tab", code: "tab"),
    H264Shortcut(label: "⌫", code: "backspace"),
    H264Shortcut(label: "Enter", code: "enter"),
    H264Shortcut(label: "⌘C", code: "cmd_c"),
    H264Shortcut(label: "⌘V", code: "cmd_v"),
    H264Shortcut(label: "⌘A", code: "cmd_a"),
    H264Shortcut(label: "⌘Z", code: "cmd_z"),
    H264Shortcut(label: "⌘Tab", code: "cmd_tab"),
    H264Shortcut(label: "←桌面", code: "space_left"),
    H264Shortcut(label: "桌面→", code: "space_right"),
    H264Shortcut(label: "调度中心", code: "mission_control"),
]

/// Unified Remote Desktop modal container: starts with Hardware H.264 by default
/// and seamlessly falls back to embedded noVNC on older Mac hosts or manual switch.
struct RemoteDesktopContainerView: View {
    let request: DesktopLaunchRequest
    let onDismiss: () -> Void

    @State private var useVnc: Bool
    @State private var fallbackNotice: String? = nil

    init(request: DesktopLaunchRequest, onDismiss: @escaping () -> Void) {
        self.request = request
        self.onDismiss = onDismiss
        _useVnc = State(initialValue: request.preferVnc)
    }

    var body: some View {
        if useVnc {
            RemoteDesktopVncView(
                config: request.config,
                hostId: request.hostId,
                hostName: request.hostName,
                initialNotice: fallbackNotice,
                onDismiss: onDismiss
            )
        } else {
            H264DesktopView(
                config: request.config,
                hostId: request.hostId,
                hostName: request.hostName,
                onSwitchToVnc: { reason in
                    fallbackNotice = reason
                    useVnc = true
                },
                onDismiss: onDismiss
            )
        }
    }
}

struct H264DesktopView: View {
    let config: PairingConfig
    let hostId: String
    let hostName: String
    let onSwitchToVnc: (String?) -> Void
    let onDismiss: () -> Void

    @StateObject private var vm: H264DesktopViewModel
    @State private var showKeyboardBar = false
    @State private var textInput = ""

    init(
        config: PairingConfig,
        hostId: String,
        hostName: String,
        onSwitchToVnc: @escaping (String?) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.config = config
        self.hostId = hostId
        self.hostName = hostName
        self.onSwitchToVnc = onSwitchToVnc
        self.onDismiss = onDismiss
        _vm = StateObject(wrappedValue: H264DesktopViewModel(
            config: config,
            hostId: hostId,
            onUnsupported: { onSwitchToVnc("旧版 Mac 端不支持 H.264，已自动切回 VNC") }
        ))
    }

    var body: some View {
        VStack(spacing: 0) {
            topHud
            Divider().background(HerdrColors.border)

            ZStack {
                H264InteractiveCanvas(vm: vm)
                    .background(Color.black)

                if let overlay = vm.overlayMessage {
                    VStack(spacing: 14) {
                        if vm.overlaySpinner {
                            ProgressView().tint(HerdrColors.accent).scaleEffect(1.15)
                        } else {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.title)
                                .foregroundColor(HerdrColors.amber)
                        }
                        Text(overlay)
                            .font(.subheadline)
                            .foregroundColor(HerdrColors.textPrimary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)

                        if vm.overlayShowActions {
                            HStack(spacing: 12) {
                                Button("重试连接") {
                                    vm.reconnect()
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(HerdrColors.accent)

                                Button("改用 VNC") {
                                    vm.stop()
                                    onSwitchToVnc(nil)
                                }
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
                keyboardPanel
            }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear { vm.start() }
        .onDisappear { vm.stop() }
    }

    private var topHud: some View {
        HStack(spacing: 6) {
            Button {
                vm.stop()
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
                    Text(hostName)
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

            hudPill(H264_PRESETS[vm.presetIndex].label, active: false) {
                vm.cyclePreset()
            }

            hudPill(vm.audioEnabled ? "声音" : "静音", active: vm.audioEnabled) {
                vm.toggleAudio()
            }

            hudPill(vm.dragMouseMode ? "拖曳" : "点按", active: vm.dragMouseMode) {
                vm.dragMouseMode.toggle()
            }

            hudPill("键盘", active: showKeyboardBar) {
                showKeyboardBar.toggle()
            }

            hudPill("1:1", active: false) {
                vm.resetZoomTrigger += 1
            }

            hudPill("VNC", active: false) {
                vm.stop()
                onSwitchToVnc(nil)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(HerdrColors.surface)
    }

    private func hudPill(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(active ? HerdrColors.accent : HerdrColors.textPrimary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4.5)
                .background(active ? HerdrColors.accent.opacity(0.22) : HerdrColors.surfaceElevated)
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(active ? HerdrColors.accent.opacity(0.7) : HerdrColors.border, lineWidth: 1)
                )
                .cornerRadius(7)
        }
        .buttonStyle(.plain)
    }

    private var keyboardPanel: some View {
        VStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(H264_SHORTCUTS) { sc in
                        Button {
                            vm.sendKey(sc.code)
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
                TextField("输入文字发送到 Mac（支持中文）...", text: $textInput)
                    .font(.subheadline)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(HerdrColors.background)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(HerdrColors.border, lineWidth: 1))
                    .cornerRadius(10)
                    .submitLabel(.send)
                    .onSubmit {
                        submitText()
                    }

                Button("发送") {
                    submitText()
                }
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

@MainActor
final class H264DesktopViewModel: ObservableObject {
    let config: PairingConfig
    let hostId: String
    private let onUnsupported: () -> Void

    @Published var presetIndex: Int = 1 // smooth default
    @Published var audioEnabled: Bool = true
    @Published var dragMouseMode: Bool = false
    @Published var resetZoomTrigger: Int = 0
    @Published var statusColor: Color = HerdrColors.amber
    @Published var statusSubtitle: String = "H.264 连接中..."
    @Published var overlayMessage: String? = "正在建立 H.264 硬件实时流..."
    @Published var overlaySpinner: Bool = true
    @Published var overlayShowActions: Bool = false
    @Published var videoWidth: CGFloat = 1280
    @Published var videoHeight: CGFloat = 800
    @Published var accessibilityGranted: Bool = true

    weak var displayView: H264DisplayView?
    private var client: DesktopH264StreamClient?
    private let audioPlayer = DesktopAudioPlayer()
    private var firstFrameRendered = false
    private var stopped = false

    init(config: PairingConfig, hostId: String, onUnsupported: @escaping () -> Void) {
        self.config = config
        self.hostId = hostId
        self.onUnsupported = onUnsupported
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
        audioPlayer.stop()
        client?.close()
        client = nil
    }

    func cyclePreset() {
        presetIndex = (presetIndex + 1) % H264_PRESETS.count
        let p = H264_PRESETS[presetIndex]
        client?.sendConfig(preset: p.id, maxWidth: p.maxWidth, fps: p.fps, bitrateKbps: p.bitrateKbps, audio: audioEnabled)
        statusSubtitle = "切换画质: \(p.label)..."
    }

    func toggleAudio() {
        audioEnabled.toggle()
        client?.sendAudioEnabled(audioEnabled)
        if !audioEnabled {
            audioPlayer.stop()
        }
    }

    func sendMouse(
        action: DesktopH264MouseAction,
        xNorm: Double,
        yNorm: Double,
        buttons: UInt8 = 0,
        scrollDx: Int = 0,
        scrollDy: Int = 0
    ) {
        client?.sendMouse(action: action, xNorm: xNorm, yNorm: yNorm, buttons: buttons, scrollDx: scrollDx, scrollDy: scrollDy)
    }

    func sendText(_ text: String) {
        client?.sendText(text)
    }

    func sendKey(_ code: String) {
        client?.sendKey(code)
    }

    func requestKeyframe() {
        client?.sendRequestKeyframe()
    }

    private func connectClient() {
        client?.close()
        client = nil
        firstFrameRendered = false
        overlayMessage = "正在建立 H.264 硬件实时流..."
        overlaySpinner = true
        overlayShowActions = false
        statusColor = HerdrColors.amber
        statusSubtitle = "H.264 连接中..."

        let p = H264_PRESETS[presetIndex]
        let stream = DesktopH264StreamClient(
            config: config,
            hostId: hostId,
            initialPreset: (p.id, p.maxWidth, p.fps, p.bitrateKbps),
            initialAudio: audioEnabled,
            onHello: { [weak self] hello in
                Task { @MainActor [weak self] in
                    guard let self, !self.stopped else { return }
                    self.videoWidth = CGFloat(max(1, hello.width))
                    self.videoHeight = CGFloat(max(1, hello.height))
                    self.accessibilityGranted = hello.accessibility
                    if hello.audio && self.audioEnabled {
                        self.audioPlayer.start(sampleRate: hello.audioSampleRate, channels: hello.audioChannels)
                    } else {
                        self.audioPlayer.stop()
                    }
                    if !self.firstFrameRendered {
                        self.statusSubtitle = "H.264 \(hello.width)×\(hello.height) 等待首帧..."
                    }
                }
            },
            onFrame: { [weak self] isKey, tsMs, annexB in
                self?.displayView?.enqueueFrame(isKey: isKey, tsMs: tsMs, annexB: annexB)
            },
            onAudio: { [weak self] _, aac in
                guard let self else { return }
                self.audioPlayer.enqueue(aacData: aac)
            },
            onStats: { [weak self] stats in
                Task { @MainActor [weak self] in
                    guard let self, !self.stopped else { return }
                    self.accessibilityGranted = stats.accessibility
                    if stats.width > 0 && stats.height > 0 {
                        self.videoWidth = CGFloat(stats.width)
                        self.videoHeight = CGFloat(stats.height)
                    }
                    let kbText = String(format: "%.1fKB", stats.avgFrameKb)
                    let base = "H.264 · \(stats.fps)fps · \(kbText) · \(stats.kbps)kbps"
                    self.statusSubtitle = stats.accessibility ? base : "\(base) · 仅观看"
                    self.statusColor = stats.accessibility ? HerdrColors.green : HerdrColors.amber
                }
            },
            onPermissionRequired: { [weak self] message, ax in
                Task { @MainActor [weak self] in
                    guard let self, !self.stopped else { return }
                    self.accessibilityGranted = ax
                    self.statusColor = HerdrColors.amber
                    self.statusSubtitle = "需要 Mac 屏幕录制权限"
                    self.overlayMessage = message
                    self.overlaySpinner = false
                    self.overlayShowActions = true
                }
            },
            onUnsupported: { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.stopped else { return }
                    self.stop()
                    self.onUnsupported()
                }
            },
            onError: { [weak self] msg in
                Task { @MainActor [weak self] in
                    guard let self, !self.stopped else { return }
                    self.statusColor = HerdrColors.red
                    self.statusSubtitle = "连接失败"
                    self.overlayMessage = msg
                    self.overlaySpinner = false
                    self.overlayShowActions = true
                }
            },
            onClose: { [weak self] reason in
                Task { @MainActor [weak self] in
                    guard let self, !self.stopped else { return }
                    if self.overlayMessage == nil {
                        self.statusColor = HerdrColors.amber
                        self.statusSubtitle = "已断开"
                        self.overlayMessage = reason
                        self.overlaySpinner = false
                        self.overlayShowActions = true
                    }
                }
            }
        )
        client = stream
        stream.connect()
    }

    func handleFirstFrameRendered() {
        firstFrameRendered = true
        overlayMessage = nil
        overlaySpinner = false
        overlayShowActions = false
        statusColor = accessibilityGranted ? HerdrColors.green : HerdrColors.amber
        statusSubtitle = accessibilityGranted
            ? "H.264 实时 · \(H264_PRESETS[presetIndex].label)"
            : "观看模式（请在 Mac 辅助功能勾选 Tether）"
    }
}

/// UIKit container hosting `H264DisplayView` with pinch-zoom, pan, tap/double-tap/long-press,
/// 2-finger scroll, and 1-finger drag-mouse gestures mapped to normalized Mac coordinates.
private struct H264InteractiveCanvas: UIViewRepresentable {
    @ObservedObject var vm: H264DesktopViewModel

    func makeCoordinator() -> Coordinator {
        Coordinator(vm: vm)
    }

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .black
        container.clipsToBounds = true
        container.isMultipleTouchEnabled = true

        let display = H264DisplayView()
        display.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(display)
        NSLayoutConstraint.activate([
            display.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            display.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            display.topAnchor.constraint(equalTo: container.topAnchor),
            display.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        display.onFirstFrameRendered = { [weak vm] in
            Task { @MainActor in vm?.handleFirstFrameRendered() }
        }
        display.onNeedKeyframe = { [weak vm] in
            Task { @MainActor in vm?.requestKeyframe() }
        }

        let coord = context.coordinator
        coord.containerView = container
        coord.displayView = display
        vm.displayView = display

        let doubleTap = UITapGestureRecognizer(target: coord, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        container.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: coord, action: #selector(Coordinator.handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        container.addGestureRecognizer(singleTap)

        let longPress = UILongPressGestureRecognizer(target: coord, action: #selector(Coordinator.handleLongPress(_:)))
        longPress.minimumPressDuration = 0.42
        container.addGestureRecognizer(longPress)

        let pinch = UIPinchGestureRecognizer(target: coord, action: #selector(Coordinator.handlePinch(_:)))
        pinch.delegate = coord
        container.addGestureRecognizer(pinch)

        let panOne = UIPanGestureRecognizer(target: coord, action: #selector(Coordinator.handleOneFingerPan(_:)))
        panOne.minimumNumberOfTouches = 1
        panOne.maximumNumberOfTouches = 1
        panOne.delegate = coord
        container.addGestureRecognizer(panOne)

        let panTwo = UIPanGestureRecognizer(target: coord, action: #selector(Coordinator.handleTwoFingerPan(_:)))
        panTwo.minimumNumberOfTouches = 2
        panTwo.maximumNumberOfTouches = 2
        panTwo.delegate = coord
        container.addGestureRecognizer(panTwo)

        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        let coord = context.coordinator
        if coord.lastResetTrigger != vm.resetZoomTrigger {
            coord.lastResetTrigger = vm.resetZoomTrigger
            coord.resetTransform()
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let vm: H264DesktopViewModel
        weak var containerView: UIView?
        weak var displayView: H264DisplayView?

        var zoom: CGFloat = 1.0
        var panX: CGFloat = 0.0
        var panY: CGFloat = 0.0
        var lastResetTrigger: Int = 0

        private var dragActive = false
        private var lastMoveTime: TimeInterval = 0

        init(vm: H264DesktopViewModel) {
            self.vm = vm
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            (gestureRecognizer is UIPinchGestureRecognizer && otherGestureRecognizer is UIPanGestureRecognizer)
                || (gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer is UIPinchGestureRecognizer)
        }

        func resetTransform() {
            zoom = 1.0
            panX = 0.0
            panY = 0.0
            applyTransform(animated: true)
        }

        private func applyTransform(animated: Bool = false) {
            guard let container = containerView, let display = displayView else { return }
            let w = container.bounds.width
            let h = container.bounds.height
            let maxPanX = max(0, (w * zoom - w) / 2.0)
            let maxPanY = max(0, (h * zoom - h) / 2.0)
            panX = min(maxPanX, max(-maxPanX, panX))
            panY = min(maxPanY, max(-maxPanY, panY))

            let tx = CGAffineTransform(translationX: panX, y: panY).scaledBy(x: zoom, y: zoom)
            if animated {
                UIView.animate(withDuration: 0.18) { display.transform = tx }
            } else {
                display.transform = tx
            }
        }

        /// Maps a point in `containerView` into normalized `[0, 1]` Mac desktop coordinates.
        private func normalizedPoint(from containerPoint: CGPoint) -> (Double, Double)? {
            guard let container = containerView, let display = displayView else { return nil }
            let local = display.convert(containerPoint, from: container)
            let vw = display.bounds.width
            let vh = display.bounds.height
            guard vw > 1, vh > 1 else { return nil }

            let videoW = max(1, vm.videoWidth)
            let videoH = max(1, vm.videoHeight)
            let videoAspect = videoW / videoH
            let viewAspect = vw / vh

            let contentRect: CGRect
            if videoAspect > viewAspect {
                let h = vw / videoAspect
                contentRect = CGRect(x: 0, y: (vh - h) / 2, width: vw, height: h)
            } else {
                let w = vh * videoAspect
                contentRect = CGRect(x: (vw - w) / 2, y: 0, width: w, height: vh)
            }

            let nx = Double((local.x - contentRect.minX) / contentRect.width)
            let ny = Double((local.y - contentRect.minY) / contentRect.height)
            return (min(1.0, max(0.0, nx)), min(1.0, max(0.0, ny)))
        }

        @objc func handleSingleTap(_ g: UITapGestureRecognizer) {
            guard g.state == .ended,
                  let container = containerView,
                  let (nx, ny) = normalizedPoint(from: g.location(in: container)) else { return }
            Task { @MainActor in
                vm.sendMouse(action: .leftClick, xNorm: nx, yNorm: ny)
            }
        }

        @objc func handleDoubleTap(_ g: UITapGestureRecognizer) {
            guard g.state == .ended,
                  let container = containerView,
                  let (nx, ny) = normalizedPoint(from: g.location(in: container)) else { return }
            Task { @MainActor in
                vm.sendMouse(action: .doubleClick, xNorm: nx, yNorm: ny)
            }
        }

        @objc func handleLongPress(_ g: UILongPressGestureRecognizer) {
            guard g.state == .began,
                  let container = containerView,
                  let (nx, ny) = normalizedPoint(from: g.location(in: container)) else { return }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            Task { @MainActor in
                vm.sendMouse(action: .rightClick, xNorm: nx, yNorm: ny)
            }
        }

        @objc func handlePinch(_ g: UIPinchGestureRecognizer) {
            guard let container = containerView else { return }
            if g.state == .changed {
                let oldZoom = zoom
                let newZoom = min(4.5, max(1.0, zoom * g.scale))
                let ratio = newZoom / max(0.01, oldZoom)
                let center = CGPoint(x: container.bounds.midX, y: container.bounds.midY)
                let focal = g.location(in: container)
                panX = (panX - (focal.x - center.x)) * ratio + (focal.x - center.x)
                panY = (panY - (focal.y - center.y)) * ratio + (focal.y - center.y)
                zoom = newZoom
                g.scale = 1.0
                applyTransform()
            }
        }

        @objc func handleOneFingerPan(_ g: UIPanGestureRecognizer) {
            guard let container = containerView else { return }
            let inDragMode = MainActor.assumeIsolated { vm.dragMouseMode }
            if !inDragMode {
                if zoom > 1.05 && g.state == .changed {
                    let delta = g.translation(in: container)
                    panX += delta.x
                    panY += delta.y
                    g.setTranslation(.zero, in: container)
                    applyTransform()
                }
                return
            }

            guard let (nx, ny) = normalizedPoint(from: g.location(in: container)) else { return }
            switch g.state {
            case .began:
                dragActive = true
                lastMoveTime = CACurrentMediaTime()
                Task { @MainActor in
                    vm.sendMouse(action: .leftDown, xNorm: nx, yNorm: ny, buttons: 1)
                }
            case .changed:
                let now = CACurrentMediaTime()
                if dragActive && now - lastMoveTime >= 0.016 {
                    lastMoveTime = now
                    Task { @MainActor in
                        vm.sendMouse(action: .move, xNorm: nx, yNorm: ny, buttons: 1)
                    }
                }
            case .ended, .cancelled, .failed:
                if dragActive {
                    dragActive = false
                    Task { @MainActor in
                        vm.sendMouse(action: .leftUp, xNorm: nx, yNorm: ny, buttons: 0)
                    }
                }
            default:
                break
            }
        }

        @objc func handleTwoFingerPan(_ g: UIPanGestureRecognizer) {
            guard let container = containerView, g.state == .changed else { return }
            let delta = g.translation(in: container)
            g.setTranslation(.zero, in: container)
            if zoom > 1.05 {
                panX += delta.x
                panY += delta.y
                applyTransform()
            } else if let (nx, ny) = normalizedPoint(from: g.location(in: container)) {
                let sdx = Int((delta.x * 1.6).rounded())
                let sdy = Int((delta.y * 1.6).rounded())
                if sdx != 0 || sdy != 0 {
                    Task { @MainActor in
                        vm.sendMouse(action: .scroll, xNorm: nx, yNorm: ny, scrollDx: sdx, scrollDy: sdy)
                    }
                }
            }
        }
    }
}
