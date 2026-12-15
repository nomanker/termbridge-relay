import AVFoundation
import AppKit
import ApplicationServices
import Carbon
import CoreMedia
import Foundation

enum MacDesktopInputMode: String, CaseIterable {
    case remote
    case local

    var label: String {
        switch self {
        case .remote: return "远端输入"
        case .local: return "本机输入"
        }
    }

    var helpText: String {
        switch self {
        case .remote:
            return "远端输入法模式：聚焦画面时临时切本机为英文 ABC，按 Shift 与按键直通远端 Mac 输入法（离开窗口自动恢复本机输入法）"
        case .local:
            return "本机输入法模式：直接用本机输入法在画面里打中文并自动上屏到远端 Mac（零延迟选词）"
        }
    }
}

/// Temporarily switches the local macOS keyboard input source to ASCII (`ABC`)
/// while a remote desktop canvas owns keyboard focus in `.remote` mode, and
/// reliably restores the user's previous IME (e.g. Doubao / Apple Pinyin / Sogou)
/// whenever focus leaves, the window closes, or the app resigns active.
@MainActor
final class MacLocalIMEGuard {
    static let shared = MacLocalIMEGuard()

    private var savedSourceID: String?
    private var isLocked = false
    private var observersInstalled = false

    private init() {
        installAppObservers()
    }

    private func installAppObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let nc = NotificationCenter.default
        nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.restoreIfNeeded() }
        }
        nc.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.restoreIfNeeded() }
        }
    }

    func lockToASCII() {
        guard let currentRef = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return }
        let currentID = inputSourceID(currentRef)
        let isASCII = inputSourceIsASCIICapable(currentRef)

        if !isASCII {
            if savedSourceID == nil, let currentID {
                savedSourceID = currentID
            }
            if let asciiRef = TISCopyCurrentASCIICapableKeyboardInputSource()?.takeRetainedValue() {
                TISSelectInputSource(asciiRef)
                isLocked = true
            }
        } else if savedSourceID != nil {
            isLocked = true
        }
    }

    func restoreIfNeeded() {
        guard let targetID = savedSourceID else {
            isLocked = false
            return
        }
        savedSourceID = nil
        isLocked = false

        let filter: [CFString: Any] = [
            kTISPropertyInputSourceID: targetID as CFString,
        ]
        guard let listRef = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue(),
              let sources = listRef as? [TISInputSource],
              let target = sources.first else {
            return
        }
        TISSelectInputSource(target)
    }

    private func inputSourceID(_ source: TISInputSource) -> String? {
        guard let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }

    private func inputSourceIsASCIICapable(_ source: TISInputSource) -> Bool {
        guard let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsASCIICapable) else { return false }
        let cfBool = Unmanaged<CFBoolean>.fromOpaque(ptr).takeUnretainedValue()
        return CFBooleanGetValue(cfBool)
    }
}

/// Intercepts macOS system Dock swipe HID events (`kIOHIDEventTypeDockSwipe` = 23)
/// ONLY while a Tether Remote Desktop canvas is active, controlling, and under the
/// mouse cursor, so 3-finger / 4-finger Spaces, Mission Control, App Exposé,
/// Show Desktop, and Launchpad gestures control the REMOTE Mac instead of the local Mac.
/// Requires Accessibility permission on the local Mac; degrades gracefully when absent.
@MainActor
final class MacDockGestureTap {
    static let shared = MacDockGestureTap()

    private weak var activeView: MacH264DisplayView?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    private init() {}

    func setActiveView(_ view: MacH264DisplayView?) {
        activeView = view
        if view != nil {
            ensureTapInstalled()
        } else {
            tearDownTap()
        }
    }

    private func ensureTapInstalled() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
            return
        }
        guard AXIsProcessTrusted() else { return }

        // Event type 29 = NSEvent.EventType.gesture (carries DockSwipe hidType 23)
        let mask: CGEventMask = (1 << 29)
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let interceptor = Unmanaged<MacDockGestureTap>.fromOpaque(refcon).takeUnretainedValue()
                return interceptor.handleTapEvent(type: type, event: event)
            },
            userInfo: userInfo
        ) else {
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        runLoopSource = source
    }

    private func tearDownTap() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
    }

    private func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        // Only consume system Dock swipes (hidType == 23: Spaces / Mission Control / Exposé / Show Desktop / Launchpad)
        guard type.rawValue == 29 else {
            return Unmanaged.passUnretained(event)
        }
        let hidType = event.getIntegerValueField(CGEventField(rawValue: 110)!)
        guard hidType == 23 else {
            return Unmanaged.passUnretained(event)
        }

        guard let view = activeView, view.shouldInterceptSystemDockGestures() else {
            return Unmanaged.passUnretained(event)
        }

        // Consume the local Dock swipe so local macOS doesn't switch Spaces/Mission Control;
        // MacH264DisplayView's NSTouch multi-touch handler dispatches the matching remote gesture.
        return nil
    }
}

/// Native macOS hardware H.264 display surface (`AVSampleBufferDisplayLayer`)
/// with full Mac mouse hover, left/right click & drag, smooth trackpad scrolling,
/// remote hardware keyboard / Shift-IME passthrough, and optional local IME direct typing.
final class MacH264DisplayView: NSView, NSTextInputClient {
    var onFirstFrameRendered: (() -> Void)?
    var onNeedKeyframe: (() -> Void)?
    var onMouseEvent: ((MacMouseAction, Double, Double, UInt8, Int, Int) -> Void)?
    var onKeyCode: ((String) -> Void)?
    var onText: ((String) -> Void)?
    var onRawKey: ((UInt16, UInt32) -> Void)?
    var onKeyEvent: ((UInt16, Bool, UInt32, Bool) -> Void)?
    var onReleaseAll: (() -> Void)?
    var onMarkedTextChanged: ((String?) -> Void)?
    var onZoomChanged: ((CGFloat) -> Void)?
    var onBeforeRemotePaste: (() -> Void)?

    var videoWidth: CGFloat = 1280 {
        didSet {
            if abs(oldValue - videoWidth) > 0.5 {
                updateDisplayLayerFrame()
            }
        }
    }
    var videoHeight: CGFloat = 800 {
        didSet {
            if abs(oldValue - videoHeight) > 0.5 {
                updateDisplayLayerFrame()
            }
        }
    }
    var controlEnabled: Bool = true {
        didSet {
            if !controlEnabled {
                releaseRemoteKeys()
                clearLocalMarkedText()
            }
            updateLocalIMELock()
        }
    }
    var inputMode: MacDesktopInputMode = .remote {
        didSet {
            if oldValue != inputMode {
                releaseRemoteKeys()
                clearLocalMarkedText()
                updateLocalIMELock()
            }
        }
    }
    var remoteSupportsKeyEvents: Bool = false

    private let displayLayer = AVSampleBufferDisplayLayer()
    private let decodeQueue = DispatchQueue(label: "dev.termbridge.herdr.mac.h264", qos: .userInteractive)
    private var formatDesc: CMVideoFormatDescription?
    private var lastSps: Data?
    private var lastPps: Data?
    private var awaitingKeyframe = true
    private var firstFrameNotified = false
    private var lastMoveTime: TimeInterval = 0
    private var trackingArea: NSTrackingArea?
    private var windowObservers: [NSObjectProtocol] = []
    private var lastClickWindowPoint: NSPoint?

    // Zoom / Pan state (pinch-to-zoom, smart magnify, Option+scroll pan)
    private(set) var zoomScale: CGFloat = 1.0
    private var panOffset: CGPoint = .zero

    // Indirect trackpad multi-touch (3-finger / 4-finger swipe & pinch)
    private var multiTouchStartCentroid: CGPoint?
    private var multiTouchStartRadius: CGFloat?
    private var multiTouchTriggered = false
    private var remoteMagnifyAccum: CGFloat = 0

    // Remote keyboard state
    private var pressedNonCmdKeys = Set<UInt16>()

    // Local NSTextInputClient IME state
    private var markedTextStorage = NSMutableAttributedString()
    private var markedRangeStorage = NSRange(location: NSNotFound, length: 0)
    private var selectedRangeStorage = NSRange(location: 0, length: 0)
    private var didHandleInIME = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(displayLayer)
        allowedTouchTypes = [.indirect]
        wantsRestingTouches = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    deinit {
        for obs in windowObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        windowObservers.removeAll()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for obs in windowObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        windowObservers.removeAll()

        if let win = window {
            let nc = NotificationCenter.default
            windowObservers.append(
                nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: win, queue: .main) { [weak self] _ in
                    self?.updateLocalIMELock()
                }
            )
            windowObservers.append(
                nc.addObserver(forName: NSWindow.didResignKeyNotification, object: win, queue: .main) { [weak self] _ in
                    self?.releaseRemoteKeys()
                    self?.clearLocalMarkedText()
                    self?.updateLocalIMELock()
                }
            )
            windowObservers.append(
                nc.addObserver(forName: NSWindow.willCloseNotification, object: win, queue: .main) { [weak self] _ in
                    self?.releaseRemoteKeys()
                    self?.clearLocalMarkedText()
                    Task { @MainActor in MacLocalIMEGuard.shared.restoreIfNeeded() }
                }
            )
            updateLocalIMELock()
        } else {
            releaseRemoteKeys()
            clearLocalMarkedText()
            Task { @MainActor in MacLocalIMEGuard.shared.restoreIfNeeded() }
        }
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            updateLocalIMELock()
        }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            releaseRemoteKeys()
            clearLocalMarkedText()
            updateLocalIMELock()
        }
        return ok
    }

    func updateLocalIMELock() {
        let isFocusedAndControlling = controlEnabled
            && (window?.isKeyWindow == true)
            && NSApp.isActive
        let shouldLockIME = isFocusedAndControlling
            && inputMode == .remote
            && (window?.firstResponder === self)
        Task { @MainActor in
            if shouldLockIME {
                MacLocalIMEGuard.shared.lockToASCII()
            } else {
                MacLocalIMEGuard.shared.restoreIfNeeded()
            }
            MacDockGestureTap.shared.setActiveView(isFocusedAndControlling ? self : nil)
        }
    }

    func shouldInterceptSystemDockGestures() -> Bool {
        guard controlEnabled,
              NSApp.isActive,
              let win = window,
              win.isKeyWindow else {
            return false
        }
        let mouseScreen = NSEvent.mouseLocation
        let rectInWindow = convert(bounds, to: nil)
        let rectOnScreen = win.convertToScreen(rectInWindow)
        return rectOnScreen.contains(mouseScreen)
    }

    func releaseRemoteKeys() {
        pressedNonCmdKeys.removeAll()
        onReleaseAll?()
    }

    private func clearLocalMarkedText() {
        if markedTextStorage.length > 0 {
            markedTextStorage = NSMutableAttributedString()
            markedRangeStorage = NSRange(location: NSNotFound, length: 0)
            selectedRangeStorage = NSRange(location: 0, length: 0)
            inputContext?.discardMarkedText()
            onMarkedTextChanged?(nil)
        }
    }

    override func layout() {
        super.layout()
        updateDisplayLayerFrame()
    }

    func resetZoom() {
        zoomScale = 1.0
        panOffset = .zero
        updateDisplayLayerFrame()
        onZoomChanged?(zoomScale)
    }

    func adjustZoom(by factor: CGFloat, anchorInView: NSPoint? = nil) {
        let oldScale = zoomScale
        let nextScale = max(1.0, min(4.0, oldScale * factor))
        applyZoom(nextScale, anchorInView: anchorInView)
    }

    private func applyZoom(_ nextScale: CGFloat, anchorInView: NSPoint?) {
        let clamped = max(1.0, min(4.0, nextScale))
        if clamped <= 1.001 {
            zoomScale = 1.0
            panOffset = .zero
        } else {
            let oldFrame = displayLayer.frame
            let ratio = clamped / max(0.01, zoomScale)
            if let anchor = anchorInView, oldFrame.width > 1, oldFrame.height > 1 {
                panOffset.x += (anchor.x - oldFrame.midX) * (1.0 - ratio)
                panOffset.y += (anchor.y - oldFrame.midY) * (1.0 - ratio)
            } else {
                panOffset.x *= ratio
                panOffset.y *= ratio
            }
            zoomScale = clamped
        }
        updateDisplayLayerFrame()
        onZoomChanged?(zoomScale)
    }

    private func baseFitSize() -> CGSize {
        let vw = bounds.width
        let vh = bounds.height
        guard vw > 1, vh > 1 else { return bounds.size }
        let vidAspect = max(1, videoWidth) / max(1, videoHeight)
        let viewAspect = vw / vh
        if vidAspect > viewAspect {
            return CGSize(width: vw, height: vw / vidAspect)
        } else {
            return CGSize(width: vh * vidAspect, height: vh)
        }
    }

    private func updateDisplayLayerFrame() {
        let vw = bounds.width
        let vh = bounds.height
        guard vw > 1, vh > 1 else { return }

        let base = baseFitSize()
        let scaledW = base.width * zoomScale
        let scaledH = base.height * zoomScale

        let maxPanX = max(0, (scaledW - vw) / 2)
        let maxPanY = max(0, (scaledH - vh) / 2)
        panOffset.x = min(maxPanX, max(-maxPanX, panOffset.x))
        panOffset.y = min(maxPanY, max(-maxPanY, panOffset.y))

        let frame = CGRect(
            x: (vw - scaledW) / 2 + panOffset.x,
            y: (vh - scaledH) / 2 + panOffset.y,
            width: scaledW,
            height: scaledH
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = frame
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    func reset() {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.formatDesc = nil
            self.lastSps = nil
            self.lastPps = nil
            self.awaitingKeyframe = true
            self.firstFrameNotified = false
            DispatchQueue.main.async {
                self.displayLayer.flush()
            }
        }
    }

    func enqueueFrame(isKey: Bool, tsMs: UInt64, annexB: Data) {
        decodeQueue.async { [weak self] in
            self?.processFrame(isKey: isKey, tsMs: tsMs, annexB: annexB)
        }
    }

    // MARK: - Mouse & Trackpad Events

    private func normalizedPoint(for event: NSEvent) -> (Double, Double)? {
        let pt = convert(event.locationInWindow, from: nil)
        let f = displayLayer.frame
        guard f.width > 1, f.height > 1 else { return nil }
        // AppKit origin is bottom-left (f.maxY is top of video); Mac CGEvent origin is top-left
        let nx = Double((pt.x - f.minX) / f.width)
        let ny = Double((f.maxY - pt.y) / f.height)
        return (min(1.0, max(0.0, nx)), min(1.0, max(0.0, ny)))
    }

    override func mouseMoved(with event: NSEvent) {
        guard controlEnabled else { return }
        let now = CACurrentMediaTime()
        guard now - lastMoveTime >= 0.016 else { return }
        lastMoveTime = now
        if let (nx, ny) = normalizedPoint(for: event) {
            onMouseEvent?(.move, nx, ny, 0, 0, 0)
        }
    }

    override func mouseDown(with event: NSEvent) {
        lastClickWindowPoint = event.locationInWindow
        window?.makeFirstResponder(self)
        updateLocalIMELock()
        guard controlEnabled, let (nx, ny) = normalizedPoint(for: event) else { return }
        if event.clickCount == 2 {
            onMouseEvent?(.doubleClick, nx, ny, 1, 0, 0)
        } else {
            onMouseEvent?(.leftDown, nx, ny, 1, 0, 0)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard controlEnabled else { return }
        let now = CACurrentMediaTime()
        guard now - lastMoveTime >= 0.016 else { return }
        lastMoveTime = now
        if let (nx, ny) = normalizedPoint(for: event) {
            onMouseEvent?(.move, nx, ny, 1, 0, 0)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard controlEnabled, let (nx, ny) = normalizedPoint(for: event) else { return }
        if event.clickCount != 2 {
            onMouseEvent?(.leftUp, nx, ny, 0, 0, 0)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        lastClickWindowPoint = event.locationInWindow
        window?.makeFirstResponder(self)
        updateLocalIMELock()
        guard controlEnabled, let (nx, ny) = normalizedPoint(for: event) else { return }
        onMouseEvent?(.rightDown, nx, ny, 2, 0, 0)
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard controlEnabled else { return }
        let now = CACurrentMediaTime()
        guard now - lastMoveTime >= 0.016 else { return }
        lastMoveTime = now
        if let (nx, ny) = normalizedPoint(for: event) {
            onMouseEvent?(.move, nx, ny, 2, 0, 0)
        }
    }

    override func rightMouseUp(with event: NSEvent) {
        guard controlEnabled, let (nx, ny) = normalizedPoint(for: event) else { return }
        onMouseEvent?(.rightUp, nx, ny, 0, 0, 0)
    }

    override func scrollWheel(with event: NSEvent) {
        // When zoomed in, Option + two-finger scroll pans the local zoomed viewport
        if zoomScale > 1.01 && event.modifierFlags.contains(.option) {
            let gain: CGFloat = event.hasPreciseScrollingDeltas ? 1.5 : 16.0
            panOffset.x += event.scrollingDeltaX * gain
            panOffset.y -= event.scrollingDeltaY * gain
            updateDisplayLayerFrame()
            return
        }
        guard controlEnabled, let (nx, ny) = normalizedPoint(for: event) else { return }
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1.5 : 16.0
        let dx = Int((event.scrollingDeltaX * scale).rounded())
        let dy = Int((event.scrollingDeltaY * scale).rounded())
        if dx != 0 || dy != 0 {
            onMouseEvent?(.scroll, nx, ny, 0, dx, dy)
        }
    }

    // MARK: - Trackpad Pinch Zoom & 3/4-Finger Native macOS Gestures

    override func magnify(with event: NSEvent) {
        // Holding Command + 2-finger pinch zooms inside the remote Mac app (Cmd+ / Cmd-)
        if controlEnabled && event.modifierFlags.contains(.command) {
            if event.phase == .began { remoteMagnifyAccum = 0 }
            remoteMagnifyAccum += event.magnification
            if remoteMagnifyAccum >= 0.14 {
                remoteMagnifyAccum = 0
                onKeyCode?("zoom_in")
            } else if remoteMagnifyAccum <= -0.14 {
                remoteMagnifyAccum = 0
                onKeyCode?("zoom_out")
            }
            if event.phase == .ended || event.phase == .cancelled {
                remoteMagnifyAccum = 0
            }
            return
        }

        let pt = convert(event.locationInWindow, from: nil)
        let factor = max(0.5, min(2.0, 1.0 + event.magnification))
        let next = zoomScale * factor
        if event.phase == .ended && next < 1.05 {
            resetZoom()
        } else {
            applyZoom(next, anchorInView: pt)
        }
    }

    override func smartMagnify(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if zoomScale > 1.05 {
            resetZoom()
        } else {
            applyZoom(2.0, anchorInView: pt)
        }
    }

    override func touchesBegan(with event: NSEvent) {
        updateMultiTouchState(with: event, isStart: true)
    }

    override func touchesMoved(with event: NSEvent) {
        updateMultiTouchState(with: event, isStart: false)
    }

    override func touchesEnded(with event: NSEvent) {
        let remaining = event.touches(matching: .touching, in: self)
        if remaining.count < 3 {
            multiTouchStartCentroid = nil
            multiTouchStartRadius = nil
            multiTouchTriggered = false
        }
    }

    override func touchesCancelled(with event: NSEvent) {
        multiTouchStartCentroid = nil
        multiTouchStartRadius = nil
        multiTouchTriggered = false
    }

    private func updateMultiTouchState(with event: NSEvent, isStart: Bool) {
        let touches = Array(event.touches(matching: .touching, in: self))
        guard touches.count >= 3 else {
            multiTouchStartCentroid = nil
            multiTouchStartRadius = nil
            multiTouchTriggered = false
            return
        }

        var sumX: CGFloat = 0
        var sumY: CGFloat = 0
        for t in touches {
            sumX += t.normalizedPosition.x
            sumY += t.normalizedPosition.y
        }
        let n = CGFloat(touches.count)
        let centroid = CGPoint(x: sumX / n, y: sumY / n)

        var radiusSum: CGFloat = 0
        for t in touches {
            let dx = t.normalizedPosition.x - centroid.x
            let dy = t.normalizedPosition.y - centroid.y
            radiusSum += hypot(dx, dy)
        }
        let avgRadius = radiusSum / n

        if isStart || multiTouchStartCentroid == nil {
            multiTouchStartCentroid = centroid
            multiTouchStartRadius = max(0.02, avgRadius)
            multiTouchTriggered = false
            return
        }

        guard let startC = multiTouchStartCentroid,
              let startR = multiTouchStartRadius else { return }

        let dx = centroid.x - startC.x
        let dy = centroid.y - startC.y
        let radiusRatio = avgRadius / startR

        // 4+ finger pinch / spread -> native macOS Launchpad / Show Desktop on remote Mac
        if touches.count >= 4 && controlEnabled && !multiTouchTriggered && hypot(dx, dy) < 0.10 {
            if radiusRatio >= 1.24 {
                multiTouchTriggered = true
                onKeyCode?("show_desktop")
                return
            } else if radiusRatio <= 0.78 {
                multiTouchTriggered = true
                onKeyCode?("launchpad")
                return
            }
        }

        // 3-finger pinch/spread zooms local view smoothly when centroid is steady
        if touches.count == 3 && !multiTouchTriggered && hypot(dx, dy) < 0.08 && abs(radiusRatio - 1.0) > 0.14 {
            let anchor = convert(event.locationInWindow, from: nil)
            applyZoom(zoomScale * radiusRatio, anchorInView: anchor)
            multiTouchStartRadius = max(0.02, avgRadius)
            return
        }

        guard controlEnabled, !multiTouchTriggered else { return }

        // 3-finger / 4-finger directional swipe -> remote macOS Spaces / Mission Control / App Expose
        if abs(dx) > 0.13 && abs(dx) > abs(dy) * 1.35 {
            multiTouchTriggered = true
            onKeyCode?(dx > 0 ? "space_left" : "space_right")
        } else if abs(dy) > 0.13 && abs(dy) > abs(dx) * 1.35 {
            multiTouchTriggered = true
            onKeyCode?(dy > 0 ? "mission_control" : "app_expose")
        }
    }

    // MARK: - Keyboard & IME Events

    private func flagsMask(from modifierFlags: NSEvent.ModifierFlags) -> UInt32 {
        let mods = modifierFlags.intersection(.deviceIndependentFlagsMask)
        var mask: UInt32 = 0
        if mods.contains(.command) { mask |= 1 }
        if mods.contains(.shift) { mask |= 2 }
        if mods.contains(.option) { mask |= 4 }
        if mods.contains(.control) { mask |= 8 }
        if mods.contains(.capsLock) { mask |= 16 }
        return mask
    }

    private func modifierIsDown(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool? {
        let mods = flags.intersection(.deviceIndependentFlagsMask)
        switch keyCode {
        case 56, 60: return mods.contains(.shift)
        case 59, 62: return mods.contains(.control)
        case 58, 61: return mods.contains(.option)
        case 55, 54: return mods.contains(.command)
        case 57: return mods.contains(.capsLock)
        default: return nil
        }
    }

    override func flagsChanged(with event: NSEvent) {
        guard controlEnabled, window?.firstResponder === self else {
            super.flagsChanged(with: event)
            return
        }
        guard inputMode == .remote, remoteSupportsKeyEvents else {
            super.flagsChanged(with: event)
            return
        }
        guard let isDown = modifierIsDown(keyCode: event.keyCode, flags: event.modifierFlags) else {
            return
        }
        let mask = flagsMask(from: event.modifierFlags)
        onKeyEvent?(event.keyCode, isDown, mask, true)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard controlEnabled, window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        // Let Cmd+Q / Cmd+M / Cmd+H still work locally on the viewer app
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods == .command {
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if chars == "q" || chars == "m" || chars == "h" {
                return super.performKeyEquivalent(with: event)
            }
        }

        // Flush local clipboard to remote right BEFORE Cmd+V lands on remote Mac
        if mods.contains(.command) && event.keyCode == 9 {
            onBeforeRemotePaste?()
        }

        if inputMode == .remote && remoteSupportsKeyEvents {
            let mask = flagsMask(from: event.modifierFlags)
            if mods.contains(.command) {
                // AppKit does not deliver keyUp for non-modifier keys while Command is held;
                // emit an atomic down+up pair so the key never sticks on the remote Mac.
                onKeyEvent?(event.keyCode, true, mask, false)
                onKeyEvent?(event.keyCode, false, mask, false)
            } else {
                pressedNonCmdKeys.insert(event.keyCode)
                onKeyEvent?(event.keyCode, true, mask, false)
            }
            return true
        }

        handleLegacyKeyEvent(event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard controlEnabled else { return }

        if inputMode == .local {
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if mods.contains(.command) || mods.contains(.control) {
                handleLegacyKeyEvent(event)
                return
            }
            didHandleInIME = false
            interpretKeyEvents([event])
            if !didHandleInIME && markedTextStorage.length == 0 {
                handleLegacyKeyEvent(event)
            }
            return
        }

        // Remote IME passthrough mode: forward real hardware CGKeyCode so remote Mac's
        // IME (Doubao / Apple Pinyin / Sogou / Rime) and shortcuts behave natively.
        if remoteSupportsKeyEvents {
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let mask = flagsMask(from: event.modifierFlags)
            if mods.contains(.command) {
                onKeyEvent?(event.keyCode, true, mask, false)
                onKeyEvent?(event.keyCode, false, mask, false)
            } else {
                pressedNonCmdKeys.insert(event.keyCode)
                onKeyEvent?(event.keyCode, true, mask, false)
            }
        } else {
            // Backwards-compatible fallback for v0.11.2 / v0.11.3 remote hosts
            onRawKey?(event.keyCode, flagsMask(from: event.modifierFlags))
        }
    }

    override func keyUp(with event: NSEvent) {
        guard controlEnabled else { return }
        guard inputMode == .remote && remoteSupportsKeyEvents else { return }
        pressedNonCmdKeys.remove(event.keyCode)
        let mask = flagsMask(from: event.modifierFlags)
        onKeyEvent?(event.keyCode, false, mask, false)
    }

    private func handleLegacyKeyEvent(_ event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let hasCmd = mods.contains(.command)
        let hasCtrl = mods.contains(.control)
        let hasOpt = mods.contains(.option)
        let hasShift = mods.contains(.shift)

        // Special named shortcuts (compatible with v0.11.0+ hosts)
        if hasCmd && !hasCtrl && !hasOpt && !hasShift {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c": onKeyCode?("cmd_c"); return
            case "v": onKeyCode?("cmd_v"); return
            case "x": onKeyCode?("cmd_x"); return
            case "a": onKeyCode?("cmd_a"); return
            case "z": onKeyCode?("cmd_z"); return
            case "s": onKeyCode?("cmd_s"); return
            case "f": onKeyCode?("cmd_f"); return
            case "w": onKeyCode?("cmd_w"); return
            case "t": onKeyCode?("cmd_t"); return
            case "r": onKeyCode?("cmd_r"); return
            case "l": onKeyCode?("cmd_l"); return
            default: break
            }
            if event.keyCode == 48 {
                onKeyCode?("cmd_tab")
                return
            }
        }

        if hasCtrl && !hasCmd && !hasOpt && !hasShift {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c": onKeyCode?("ctrl_c"); return
            case "d": onKeyCode?("ctrl_d"); return
            case "l": onKeyCode?("ctrl_l"); return
            default: break
            }
            if event.keyCode == 123 { onKeyCode?("space_left"); return }
            if event.keyCode == 124 { onKeyCode?("space_right"); return }
            if event.keyCode == 126 { onKeyCode?("mission_control"); return }
        }

        // Plain non-modifier special keys
        if !hasCmd && !hasCtrl && !hasOpt {
            switch event.keyCode {
            case 36, 76: onKeyCode?("enter"); return
            case 48: onKeyCode?("tab"); return
            case 51: onKeyCode?("backspace"); return
            case 117: onKeyCode?("delete"); return
            case 53: onKeyCode?("esc"); return
            case 123: onKeyCode?("left"); return
            case 124: onKeyCode?("right"); return
            case 125: onKeyCode?("down"); return
            case 126: onKeyCode?("up"); return
            default: break
            }
            if let chars = event.characters, !chars.isEmpty {
                let firstScalar = chars.unicodeScalars.first?.value ?? 0
                if firstScalar >= 0x20 && firstScalar != 0x7F {
                    onText?(chars)
                    return
                }
            }
        }

        // Fallback: raw macOS CGKeyCode + modifier bitmask (for v0.11.2+ hosts)
        onRawKey?(event.keyCode, flagsMask(from: event.modifierFlags))
    }

    // MARK: - NSTextInputClient (Local IME Direct Typing)

    func insertText(_ string: Any, replacementRange: NSRange) {
        didHandleInIME = true
        let text: String
        if let s = string as? String {
            text = s
        } else if let attr = string as? NSAttributedString {
            text = attr.string
        } else {
            return
        }
        markedTextStorage = NSMutableAttributedString()
        markedRangeStorage = NSRange(location: NSNotFound, length: 0)
        selectedRangeStorage = NSRange(location: 0, length: 0)
        onMarkedTextChanged?(nil)
        if !text.isEmpty {
            onText?(text)
        }
    }

    override func doCommand(by selector: Selector) {
        didHandleInIME = true
        switch selector {
        case #selector(NSResponder.insertNewline(_:)),
             #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            onKeyCode?("enter")
        case #selector(NSResponder.insertTab(_:)),
             #selector(NSResponder.insertTabIgnoringFieldEditor(_:)):
            onKeyCode?("tab")
        case #selector(NSResponder.deleteBackward(_:)):
            onKeyCode?("backspace")
        case #selector(NSResponder.deleteForward(_:)):
            onKeyCode?("delete")
        case #selector(NSResponder.cancelOperation(_:)):
            onKeyCode?("esc")
        case #selector(NSResponder.moveLeft(_:)):
            onKeyCode?("left")
        case #selector(NSResponder.moveRight(_:)):
            onKeyCode?("right")
        case #selector(NSResponder.moveUp(_:)):
            onKeyCode?("up")
        case #selector(NSResponder.moveDown(_:)):
            onKeyCode?("down")
        default:
            didHandleInIME = false
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        didHandleInIME = true
        let text: String
        if let s = string as? String {
            text = s
        } else if let attr = string as? NSAttributedString {
            text = attr.string
        } else {
            text = ""
        }
        markedTextStorage = NSMutableAttributedString(string: text)
        if text.isEmpty {
            markedRangeStorage = NSRange(location: NSNotFound, length: 0)
            selectedRangeStorage = NSRange(location: 0, length: 0)
            onMarkedTextChanged?(nil)
        } else {
            markedRangeStorage = NSRange(location: 0, length: markedTextStorage.length)
            selectedRangeStorage = selectedRange
            onMarkedTextChanged?(text)
        }
    }

    func unmarkText() {
        markedTextStorage = NSMutableAttributedString()
        markedRangeStorage = NSRange(location: NSNotFound, length: 0)
        selectedRangeStorage = NSRange(location: 0, length: 0)
        onMarkedTextChanged?(nil)
    }

    func selectedRange() -> NSRange {
        selectedRangeStorage
    }

    func markedRange() -> NSRange {
        markedRangeStorage
    }

    func hasMarkedText() -> Bool {
        markedTextStorage.length > 0
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        nil
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        []
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let win = window else { return .zero }
        let anchorInWindow = lastClickWindowPoint ?? NSPoint(x: bounds.midX, y: 60)
        let localRect = NSRect(x: anchorInWindow.x, y: anchorInWindow.y, width: 1, height: 18)
        return win.convertToScreen(localRect)
    }

    func characterIndex(for point: NSPoint) -> Int {
        0
    }

    // MARK: - Hardware H.264 Decode Pipeline

    private func processFrame(isKey: Bool, tsMs: UInt64, annexB: Data) {
        let nalus = MacDesktopProtocol.splitAnnexBNALUs(annexB)
        guard !nalus.isEmpty else { return }

        var newSps: Data?
        var newPps: Data?
        var sliceNalus: [Data] = []
        var hasIdr = isKey

        for nalu in nalus {
            guard let first = nalu.first else { continue }
            let nalType = first & 0x1F
            switch nalType {
            case 7: newSps = nalu
            case 8: newPps = nalu
            case 5:
                hasIdr = true
                sliceNalus.append(nalu)
            case 1:
                sliceNalus.append(nalu)
            default:
                break
            }
        }

        if let sps = newSps, let pps = newPps {
            if sps != lastSps || pps != lastPps || formatDesc == nil {
                if let desc = createFormatDescription(sps: sps, pps: pps) {
                    formatDesc = desc
                    lastSps = sps
                    lastPps = pps
                }
            }
        }

        if awaitingKeyframe {
            guard hasIdr, formatDesc != nil else { return }
            awaitingKeyframe = false
        }

        guard let desc = formatDesc, !sliceNalus.isEmpty else { return }

        var avcc = Data()
        for nalu in sliceNalus {
            var bigLen = UInt32(nalu.count).bigEndian
            withUnsafeBytes(of: &bigLen) { avcc.append(contentsOf: $0) }
            avcc.append(nalu)
        }

        guard let sb = createSampleBuffer(avcc: avcc, formatDesc: desc, tsMs: tsMs, isKey: hasIdr) else {
            return
        }

        let notifyFirst = !firstFrameNotified
        if notifyFirst { firstFrameNotified = true }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.displayLayer.status == .failed {
                self.displayLayer.flush()
                self.decodeQueue.async { self.awaitingKeyframe = true }
                self.onNeedKeyframe?()
                return
            }
            self.displayLayer.enqueue(sb)
            if notifyFirst {
                self.onFirstFrameRendered?()
            }
        }
    }

    private func createFormatDescription(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var desc: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return kCMFormatDescriptionError_InvalidParameter
                }
                let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [sps.count, pps.count]
                return pointers.withUnsafeBufferPointer { ptrBuf in
                    sizes.withUnsafeBufferPointer { sizeBuf in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: ptrBuf.baseAddress!,
                            parameterSetSizes: sizeBuf.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &desc
                        )
                    }
                }
            }
        }
        return status == noErr ? desc : nil
    }

    private func createSampleBuffer(
        avcc: Data,
        formatDesc: CMVideoFormatDescription,
        tsMs: UInt64,
        isKey: Bool
    ) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        let len = avcc.count
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: len,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: len,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == noErr, let block = blockBuffer else { return nil }

        guard avcc.withUnsafeBytes({ raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: len
            )
        }) == noErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime.invalid,
            presentationTimeStamp: CMTime(value: Int64(tsMs), timescale: 1000),
            decodeTimeStamp: CMTime.invalid
        )
        var sampleSize = len
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sb = sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) as? [NSMutableDictionary],
           let dict = attachments.first {
            dict[kCMSampleAttachmentKey_DisplayImmediately] = kCFBooleanTrue
            if !isKey {
                dict[kCMSampleAttachmentKey_NotSync] = kCFBooleanTrue
            }
        }
        return sb
    }
}
