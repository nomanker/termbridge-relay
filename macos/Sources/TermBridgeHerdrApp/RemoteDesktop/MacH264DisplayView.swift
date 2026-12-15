import AVFoundation
import AppKit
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

    var videoWidth: CGFloat = 1280
    var videoHeight: CGFloat = 800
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
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(displayLayer)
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
        let shouldLock = controlEnabled
            && inputMode == .remote
            && (window?.isKeyWindow == true)
            && (window?.firstResponder === self)
            && NSApp.isActive
        Task { @MainActor in
            if shouldLock {
                MacLocalIMEGuard.shared.lockToASCII()
            } else {
                MacLocalIMEGuard.shared.restoreIfNeeded()
            }
        }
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
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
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
        let vw = bounds.width
        let vh = bounds.height
        guard vw > 1, vh > 1 else { return nil }

        // AppKit origin is bottom-left; Mac CGEvent origin is top-left -> flip Y
        let topLeftX = pt.x
        let topLeftY = vh - pt.y

        let vidW = max(1, videoWidth)
        let vidH = max(1, videoHeight)
        let vidAspect = vidW / vidH
        let viewAspect = vw / vh

        let contentRect: CGRect
        if vidAspect > viewAspect {
            let h = vw / vidAspect
            contentRect = CGRect(x: 0, y: (vh - h) / 2, width: vw, height: h)
        } else {
            let w = vh * vidAspect
            contentRect = CGRect(x: (vw - w) / 2, y: 0, width: w, height: vh)
        }

        guard contentRect.width > 1, contentRect.height > 1 else { return nil }
        let nx = Double((topLeftX - contentRect.minX) / contentRect.width)
        let ny = Double((topLeftY - contentRect.minY) / contentRect.height)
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
        guard controlEnabled, let (nx, ny) = normalizedPoint(for: event) else { return }
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1.5 : 16.0
        let dx = Int((event.scrollingDeltaX * scale).rounded())
        let dy = Int((event.scrollingDeltaY * scale).rounded())
        if dx != 0 || dy != 0 {
            onMouseEvent?(.scroll, nx, ny, 0, dx, dy)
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
