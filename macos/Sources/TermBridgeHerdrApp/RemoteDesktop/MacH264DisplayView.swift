import AVFoundation
import AppKit
import CoreMedia
import Foundation

/// Native macOS hardware H.264 display surface (`AVSampleBufferDisplayLayer`)
/// with full Mac mouse hover, left/right click & drag, smooth trackpad scrolling,
/// and keyboard / shortcut forwarding.
final class MacH264DisplayView: NSView {
    var onFirstFrameRendered: (() -> Void)?
    var onNeedKeyframe: (() -> Void)?
    var onMouseEvent: ((MacMouseAction, Double, Double, UInt8, Int, Int) -> Void)?
    var onKeyCode: ((String) -> Void)?
    var onText: ((String) -> Void)?
    var onRawKey: ((UInt16, UInt32) -> Void)?

    var videoWidth: CGFloat = 1280
    var videoHeight: CGFloat = 800
    var controlEnabled: Bool = true

    private let displayLayer = AVSampleBufferDisplayLayer()
    private let decodeQueue = DispatchQueue(label: "dev.termbridge.herdr.mac.h264", qos: .userInteractive)
    private var formatDesc: CMVideoFormatDescription?
    private var lastSps: Data?
    private var lastPps: Data?
    private var awaitingKeyframe = true
    private var firstFrameNotified = false
    private var lastMoveTime: TimeInterval = 0
    private var trackingArea: NSTrackingArea?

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
        window?.makeFirstResponder(self)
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
        window?.makeFirstResponder(self)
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

    // MARK: - Keyboard Events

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
        handleKeyEvent(event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard controlEnabled else { return }
        handleKeyEvent(event)
    }

    private func handleKeyEvent(_ event: NSEvent) {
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
        var mask: UInt32 = 0
        if hasCmd { mask |= 1 }
        if hasShift { mask |= 2 }
        if hasOpt { mask |= 4 }
        if hasCtrl { mask |= 8 }
        onRawKey?(event.keyCode, mask)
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
