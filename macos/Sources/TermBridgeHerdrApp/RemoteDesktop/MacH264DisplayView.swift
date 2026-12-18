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
        case .local:
            return "本机输入模式（推荐）：直接用本机输入法（豆包/拼音）在画面内打中文和英文并自动上屏到远端 Mac，不抢本机输入法、零延迟选词"
        case .remote:
            return "远端原生键码模式：直接透传硬件按键给远端 Mac（适合纯英文 ABC 或游戏/远端快捷键）"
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

/// Intercepts macOS HID keyboard (`keyDown`, `keyUp`, `flagsChanged`) and Dock swipe
/// (`kIOHIDEventTypeDockSwipe` = 23) events at `.cghidEventTap` (`.headInsertEventTap`)
/// ONLY while a Tether Remote Desktop window is key, active, and controlling.
///
/// Running at `.cghidEventTap` BEFORE WindowServer/Dock/IMKit ensures:
/// - `Shift`, `Caps Lock` (中/英), `Ctrl+Space`, `Cmd+Space`, and `Fn/Globe` NEVER switch
///   the local Mac's IME (e.g. DoubaoIme / Apple Pinyin); they switch the REMOTE Mac's IME.
/// - Both `Cmd+Tab` AND `Option/Alt+Tab` open the REMOTE Mac's native `⌘Tab` app switcher
///   instead of switching local apps (or being ignored).
/// - 3-finger / 4-finger trackpad swipes control the REMOTE Mac's Spaces / Mission Control.
/// - `Cmd+Q`, `Cmd+H`, `Cmd+M` remain local escape hatches so the viewer is never trapped.
@MainActor
final class MacRemoteInputTap {
    static let shared = MacRemoteInputTap()

    private weak var activeView: MacH264DisplayView?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapHeldModifiers = Set<UInt16>()
    private var switchingRemoteAppViaCmd = false
    private var switchingRemoteAppViaOpt = false
    private var lastImeSwitchAt: TimeInterval = 0

    var isTapActive: Bool { eventTap != nil }
    var isOptionHeld: Bool { tapHeldModifiers.contains(58) || tapHeldModifiers.contains(61) }
    var isCommandHeld: Bool { tapHeldModifiers.contains(55) || tapHeldModifiers.contains(54) }

    private init() {}

    func setActiveView(_ view: MacH264DisplayView?) {
        let changed = (activeView !== view)
        activeView = view
        if changed {
            resetTransientState()
        }
        if view != nil {
            ensureTapInstalled()
        } else {
            tearDownTap()
        }
    }

    func resetTransientState() {
        tapHeldModifiers.removeAll()
        if switchingRemoteAppViaCmd || switchingRemoteAppViaOpt {
            switchingRemoteAppViaCmd = false
            switchingRemoteAppViaOpt = false
            activeView?.onSwitchAppEnd?()
        }
    }

    private func ensureTapInstalled() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
            return
        }
        guard AXIsProcessTrusted() else { return }

        // Intercept keyDown (10), keyUp (11), flagsChanged (12), and gesture (29)
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
            | (1 << 29)
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let interceptor = Unmanaged<MacRemoteInputTap>.fromOpaque(refcon).takeUnretainedValue()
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
        resetTransientState()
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

    private func flagsMask(from cgFlags: CGEventFlags) -> UInt32 {
        var mask: UInt32 = 0
        if cgFlags.contains(.maskCommand) || isCommandHeld { mask |= 1 }
        if cgFlags.contains(.maskShift) || tapHeldModifiers.contains(56) || tapHeldModifiers.contains(60) { mask |= 2 }
        if cgFlags.contains(.maskAlternate) || isOptionHeld { mask |= 4 }
        if cgFlags.contains(.maskControl) || tapHeldModifiers.contains(59) || tapHeldModifiers.contains(62) { mask |= 8 }
        if cgFlags.contains(.maskAlphaShift) { mask |= 16 }
        return mask
    }

    private func modifierBitIsSet(keyCode: UInt16, cgFlags: CGEventFlags) -> Bool? {
        switch keyCode {
        case 56, 60: return cgFlags.contains(.maskShift)
        case 59, 62: return cgFlags.contains(.maskControl)
        case 58, 61: return cgFlags.contains(.maskAlternate)
        case 55, 54: return cgFlags.contains(.maskCommand)
        case 57: return cgFlags.contains(.maskAlphaShift)
        default: return nil
        }
    }

    private func triggerDebouncedRemoteIMESwitch(on view: MacH264DisplayView) {
        let now = CACurrentMediaTime()
        guard now - lastImeSwitchAt >= 0.28 else { return }
        lastImeSwitchAt = now
        view.onSwitchIME?()
    }

    private func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        // 1. System Dock swipe gestures (hidType == 23: Spaces / Mission Control / Exposé / Show Desktop / Launchpad)
        if type.rawValue == 29 {
            let hidType = event.getIntegerValueField(CGEventField(rawValue: 110)!)
            guard hidType == 23,
                  let view = activeView,
                  view.shouldInterceptSystemDockGestures() else {
                return Unmanaged.passUnretained(event)
            }
            return nil
        }

        // 2. Keyboard interception (keyDown / keyUp / flagsChanged)
        guard type == .keyDown || type == .keyUp || type == .flagsChanged else {
            return Unmanaged.passUnretained(event)
        }
        guard let view = activeView, view.shouldInterceptKeyboard() else {
            if switchingRemoteAppViaCmd || switchingRemoteAppViaOpt {
                switchingRemoteAppViaCmd = false
                switchingRemoteAppViaOpt = false
                activeView?.onSwitchAppEnd?()
            }
            return Unmanaged.passUnretained(event)
        }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let cgFlags = event.flags
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let hasCmd = cgFlags.contains(.maskCommand)
        let hasCtrl = cgFlags.contains(.maskControl)
        let hasOpt = cgFlags.contains(.maskAlternate)
        let hasShift = cgFlags.contains(.maskShift)

        // Always keep Cmd+Q (12), Cmd+H (4), Cmd+M (46) local as escape hatches
        if (type == .keyDown || type == .keyUp),
           hasCmd && !hasCtrl && !hasOpt && !hasShift,
           (keyCode == 12 || keyCode == 4 || keyCode == 46) {
            if type == .keyDown {
                resetTransientState()
                view.releaseRemoteKeys()
            }
            return Unmanaged.passUnretained(event)
        }

        // Both Cmd+Tab AND Option/Alt+Tab switch apps on the REMOTE Mac via AXUIElement MRU switcher
        // (macOS 14+/26 ignores synthetic CGEvent Cmd+Tab, so we use explicit switch_app RPC)
        if keyCode == 48 && (type == .keyDown || type == .keyUp) {
            let isDown = (type == .keyDown)
            if hasCmd && !hasCtrl && !hasOpt {
                if isDown {
                    switchingRemoteAppViaCmd = true
                    view.onSwitchApp?(hasShift)
                }
                return nil
            }
            if hasOpt && !hasCmd && !hasCtrl {
                if isDown {
                    switchingRemoteAppViaOpt = true
                    view.onSwitchApp?(hasShift)
                }
                return nil
            }
        }

        // End remote app-switch cycle when Cmd or Option is released
        if type == .flagsChanged {
            if switchingRemoteAppViaCmd && (keyCode == 55 || keyCode == 54) && !hasCmd {
                switchingRemoteAppViaCmd = false
                view.onSwitchAppEnd?()
                if view.inputMode == .local {
                    return Unmanaged.passUnretained(event)
                }
            }
            if switchingRemoteAppViaOpt && (keyCode == 58 || keyCode == 61) && !hasOpt {
                switchingRemoteAppViaOpt = false
                view.onSwitchAppEnd?()
                if view.inputMode == .local {
                    return Unmanaged.passUnretained(event)
                }
            }
        }

        // Cmd + Space (keyCode 49 + Command) -> forward to remote Mac Spotlight, never local Spotlight
        if keyCode == 49 && hasCmd && !hasCtrl && !hasOpt && (type == .keyDown || type == .keyUp) {
            let isDown = (type == .keyDown)
            if view.remoteSupportsKeyEvents {
                view.onKeyEvent?(49, isDown, 1 | (hasShift ? 2 : 0), false)
            } else if isDown {
                view.onRawKey?(49, 1 | (hasShift ? 2 : 0))
            }
            return nil
        }

        // In Local IME mode (default): let Shift, pinyin, and all normal keys flow untouched
        // to AppKit NSTextInputClient so local DoubaoIme/Apple Pinyin works with 0ms latency
        // and ZERO tug-of-war with the local Mac!
        if view.inputMode == .local {
            return Unmanaged.passUnretained(event)
        }

        // --- Remote IME Passthrough Mode (default): consume locally so local IME/system NEVER triggers ---

        // Caps Lock (中/英键, keyCode 57) -> switch remote Mac IME, never toggle local Caps Lock / local IME
        if keyCode == 57 {
            if type == .flagsChanged || (type == .keyDown && !isRepeat) {
                triggerDebouncedRemoteIMESwitch(on: view)
            }
            return nil
        }

        // Fn / Globe key (keyCode 179) -> switch remote Mac IME
        if keyCode == 179 {
            if type == .keyDown && !isRepeat || type == .flagsChanged {
                triggerDebouncedRemoteIMESwitch(on: view)
            }
            return nil
        }

        // Ctrl + Space (keyCode 49 + Control) -> switch remote Mac IME, never switch local IME
        if keyCode == 49 && hasCtrl && !hasCmd && !hasOpt {
            if type == .keyDown && !isRepeat {
                triggerDebouncedRemoteIMESwitch(on: view)
            }
            return nil
        }

        // Cmd + Space (keyCode 49 + Command) -> forward to remote Mac (Spotlight / remote IME), never local Spotlight
        if keyCode == 49 && hasCmd && !hasCtrl && !hasOpt {
            let isDown = (type == .keyDown)
            if view.remoteSupportsKeyEvents {
                view.onKeyEvent?(49, isDown, 1 | (hasShift ? 2 : 0), false)
            } else if isDown {
                view.onRawKey?(49, 1 | (hasShift ? 2 : 0))
            }
            return nil
        }

        // Modifier keys (Shift 56/60, Ctrl 59/62, Opt 58/61, Cmd 55/54):
        // Consumed at HID tap so local DoubaoIme/Pinyin NEVER sees Shift!
        if type == .flagsChanged {
            guard let isDown = modifierBitIsSet(keyCode: keyCode, cgFlags: cgFlags) else {
                return nil
            }
            if isDown {
                tapHeldModifiers.insert(keyCode)
            } else {
                tapHeldModifiers.remove(keyCode)
            }
            if view.remoteSupportsKeyEvents {
                let mask = flagsMask(from: cgFlags)
                view.onKeyEvent?(keyCode, isDown, mask, true)
            }
            return nil
        }

        // Regular keyDown / keyUp -> forward directly to remote Mac & consume locally
        let isDown = (type == .keyDown)
        if isDown && hasCmd && keyCode == 9 {
            // Flush local clipboard synchronously BEFORE Cmd+V arrives on remote Mac
            view.onBeforeRemotePaste?()
        }

        let mask = flagsMask(from: cgFlags)
        if view.remoteSupportsKeyEvents {
            view.onKeyEvent?(keyCode, isDown, mask, false)
        } else if isDown {
            view.onRawKey?(keyCode, mask)
        }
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
    var onSwitchIME: (() -> Void)?
    var onSwitchApp: ((Bool) -> Void)?
    var onSwitchAppEnd: (() -> Void)?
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
                stopScrollCoalescing()
            }
            updateLocalIMELock()
        }
    }
    var inputMode: MacDesktopInputMode = .local {
        didSet {
            if oldValue != inputMode {
                releaseRemoteKeys()
                clearLocalMarkedText()
                updateLocalIMELock()
            }
        }
    }
    var remoteSupportsKeyEvents: Bool = false
    /// Remote text caret rect in top-left normalized coordinates `[0, 1]`, pushed by host `RemoteCaretTracker`
    /// via `MSG_CARET` so the local native IME candidate popup follows the remote cursor accurately.
    var remoteCaretNormalized: CGRect?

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
    private var lastMouseWindowPoint: NSPoint?

    // 60Hz fractional-preserving scroll coalescer (prevents 120Hz trackpad flooding into TUI/Herdr)
    private var pendingScrollDx: CGFloat = 0
    private var pendingScrollDy: CGFloat = 0
    private var pendingScrollNorm: (Double, Double)?
    private var scrollFlushTimer: Timer?
    private var scrollIdleTicks: Int = 0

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
        scrollFlushTimer?.invalidate()
        scrollFlushTimer = nil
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
            && !isLocalTextInputFocused()
        Task { @MainActor in
            // Never fight third-party macOS IMEs (e.g. DoubaoIme's listenOnly HID tap)
            // by force-switching the user's local input source back and forth.
            MacLocalIMEGuard.shared.restoreIfNeeded()
            MacRemoteInputTap.shared.setActiveView(isFocusedAndControlling ? self : nil)
        }
    }

    func isLocalTextInputFocused() -> Bool {
        guard let responder = window?.firstResponder else { return false }
        return responder is NSTextView || responder is NSTextField
    }

    func shouldInterceptKeyboard() -> Bool {
        guard controlEnabled,
              NSApp.isActive,
              let win = window,
              win.isKeyWindow else {
            return false
        }
        return !isLocalTextInputFocused()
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
        stopScrollCoalescing()
        remoteCaretNormalized = nil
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
        lastMouseWindowPoint = event.locationInWindow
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
        lastMouseWindowPoint = event.locationInWindow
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
        lastMouseWindowPoint = event.locationInWindow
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
        lastMouseWindowPoint = event.locationInWindow
        // When zoomed in, Option + two-finger scroll pans the local zoomed viewport
        let optHeld = event.modifierFlags.contains(.option) || MacRemoteInputTap.shared.isOptionHeld
        if zoomScale > 1.01 && optHeld {
            let gain: CGFloat = event.hasPreciseScrollingDeltas ? 1.5 : 16.0
            panOffset.x += event.scrollingDeltaX * gain
            panOffset.y -= event.scrollingDeltaY * gain
            updateDisplayLayerFrame()
            return
        }
        guard controlEnabled, let (nx, ny) = normalizedPoint(for: event) else { return }
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1.5 : 16.0
        pendingScrollDx += event.scrollingDeltaX * scale
        pendingScrollDy += event.scrollingDeltaY * scale
        pendingScrollNorm = (nx, ny)
        scrollIdleTicks = 0

        let isEnding = (event.phase == .ended || event.phase == .cancelled || event.momentumPhase == .ended)
        if isEnding {
            flushPendingScroll(clearRemainder: true)
            stopScrollCoalescing()
            return
        }

        if scrollFlushTimer == nil {
            // Flush immediately on the very first tick for 0ms start latency, then coalesce at 60Hz (16ms)
            flushPendingScroll(clearRemainder: false)
            let timer = Timer.scheduledTimer(withTimeInterval: 0.016, repeats: true) { [weak self] _ in
                self?.onScrollFlushTick()
            }
            RunLoop.main.add(timer, forMode: .common)
            scrollFlushTimer = timer
        }
    }

    private func onScrollFlushTick() {
        if !flushPendingScroll(clearRemainder: false) {
            scrollIdleTicks += 1
            if scrollIdleTicks >= 3 {
                stopScrollCoalescing()
            }
        } else {
            scrollIdleTicks = 0
        }
    }

    @discardableResult
    private func flushPendingScroll(clearRemainder: Bool) -> Bool {
        guard controlEnabled, let (nx, ny) = pendingScrollNorm else { return false }
        let sendDx: Int
        let sendDy: Int
        if clearRemainder {
            sendDx = Int(pendingScrollDx.rounded())
            sendDy = Int(pendingScrollDy.rounded())
            pendingScrollDx = 0
            pendingScrollDy = 0
        } else {
            sendDx = Int(pendingScrollDx.rounded(.towardZero))
            sendDy = Int(pendingScrollDy.rounded(.towardZero))
            pendingScrollDx -= CGFloat(sendDx)
            pendingScrollDy -= CGFloat(sendDy)
        }
        guard sendDx != 0 || sendDy != 0 else { return false }
        onMouseEvent?(.scroll, nx, ny, 0, sendDx, sendDy)
        return true
    }

    private func stopScrollCoalescing() {
        scrollFlushTimer?.invalidate()
        scrollFlushTimer = nil
        pendingScrollDx = 0
        pendingScrollDy = 0
        pendingScrollNorm = nil
        scrollIdleTicks = 0
    }

    // MARK: - Trackpad Pinch Zoom & 3/4-Finger Native macOS Gestures

    override func magnify(with event: NSEvent) {
        // Holding Command + 2-finger pinch zooms inside the remote Mac app (Cmd+ / Cmd-)
        let cmdHeld = event.modifierFlags.contains(.command) || MacRemoteInputTap.shared.isCommandHeld
        if controlEnabled && cmdHeld {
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
        guard controlEnabled, !isLocalTextInputFocused() else {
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

        // Fallback Option/Alt+Tab -> remote AXUIElement MRU app switch (works even without local Accessibility!)
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 48 && mods.contains(.option) && !mods.contains(.command) && !mods.contains(.control) {
            onSwitchApp?(mods.contains(.shift))
            return
        }

        if inputMode == .local {
            if mods.contains(.command) && event.keyCode == 9 {
                onBeforeRemotePaste?()
            }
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
                onSwitchApp?(hasShift)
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
        // 1. Prefer live remote text caret coordinates pushed via MSG_CARET (zoom & pan aware!)
        if let caret = remoteCaretNormalized {
            let f = displayLayer.frame
            if f.width > 1 && f.height > 1 {
                let viewX = f.minX + caret.origin.x * f.width
                let caretH = max(16.0, min(64.0, caret.height * f.height))
                // Host coordinates are top-left normalized; AppKit view origin is bottom-left.
                let viewTopY = f.maxY - caret.origin.y * f.height
                let viewBottomY = viewTopY - caretH
                let clampedX = min(bounds.maxX - 12, max(bounds.minX + 12, viewX))
                let clampedY = min(bounds.maxY - 24, max(bounds.minY + 12, viewBottomY))
                let caretInView = NSRect(
                    x: clampedX,
                    y: clampedY,
                    width: max(1.0, caret.width * f.width),
                    height: caretH
                )
                let caretInWin = convert(caretInView, to: nil)
                return win.convertToScreen(caretInWin)
            }
        }
        // 2. Fallback for TUI terminals (like Herdr) or apps without AXBoundsForRange:
        // anchor near the last click or cursor position inside the remote desktop canvas.
        let anchorInWindow = lastClickWindowPoint ?? lastMouseWindowPoint ?? NSPoint(x: bounds.midX, y: 60)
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
