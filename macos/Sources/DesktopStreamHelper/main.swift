import AVFoundation
import AppKit
import ApplicationServices
import AudioToolbox
import Carbon
import CoreAudio
import CoreGraphics
import CoreMedia
import CoreVideo
import CryptoKit
import Foundation
import ScreenCaptureKit
import VideoToolbox

// Low-latency macOS hardware H.264 desktop streamer + CGEvent input injector.
// Framed binary protocol on stdin/stdout matching Elixir Port `{:packet, 4}`:
//   Each packet: [len:u32be][type:u8][payload...]
//
// Downstream (Helper -> Elixir -> Android):
//   0x01 HELLO JSON
//   0x02 H264_KEYFRAME  [tsMs:u64be][annexB SPS+PPS+IDR...]
//   0x03 H264_DELTA     [tsMs:u64be][annexB P-frame...]
//   0x04 STATUS/STATS/ERROR JSON
//
// Upstream (Android -> Elixir -> Helper):
//   0x10 CONFIG JSON    {"preset":"smooth","maxWidth":1280,"fps":30,"bitrateKbps":1000}
//   0x11 REQUEST_KEYFRAME
//   0x12 MOUSE          [action:u8][xNorm:u16be][yNorm:u16be][buttons:u8][scrollDx:i16be][scrollDy:i16be]
//   0x13 KEY/TEXT JSON  {"t":"text","text":"..."} | {"t":"key","key":"..."}

private let MSG_HELLO: UInt8 = 0x01
private let MSG_KEYFRAME: UInt8 = 0x02
private let MSG_DELTA: UInt8 = 0x03
private let MSG_STATUS: UInt8 = 0x04
private let MSG_CLIPBOARD: UInt8 = 0x05
private let MSG_AUDIO: UInt8 = 0x06
private let MSG_CARET: UInt8 = 0x07

private let CMD_CONFIG: UInt8 = 0x10
private let CMD_REQ_KEYFRAME: UInt8 = 0x11
private let CMD_MOUSE: UInt8 = 0x12
private let CMD_KEY: UInt8 = 0x13
private let CMD_CLIPBOARD: UInt8 = 0x14
private let CMD_MIC_AUDIO: UInt8 = 0x15

private let AUDIO_SAMPLE_RATE: Int = 48_000
private let AUDIO_CHANNELS: Int = 1
private let AUDIO_BITRATE_BPS: UInt32 = 32_000
private let AUDIO_FRAME_SAMPLES: Int = 1024

private let CLIPBOARD_KIND_TEXT: UInt8 = 1
private let CLIPBOARD_KIND_IMAGE: UInt8 = 2
private let CLIPBOARD_MAX_TEXT_BYTES = 512 * 1024
private let CLIPBOARD_MAX_IMAGE_BYTES = 1_500 * 1024

private let ANNEX_B_START = Data([0x00, 0x00, 0x00, 0x01])

// --- Binary I/O ---

private let stdoutLock = NSLock()
private let helperLogLock = NSLock()
private let helperLogPath = "/tmp/tether-desktop-helper.log"

private func helperLog(_ msg: String) {
    helperLogLock.lock()
    defer { helperLogLock.unlock() }
    let ts = ISO8601DateFormatter().string(from: Date())
    let line = "[\(ts)] [pid=\(getpid())] \(msg)\n"
    guard let data = line.data(using: .utf8) else { return }
    let fm = FileManager.default
    if let attrs = try? fm.attributesOfItem(atPath: helperLogPath),
       let size = attrs[.size] as? UInt64,
       size > 256 * 1024 {
        try? fm.removeItem(atPath: helperLogPath)
    }
    if let fh = FileHandle(forWritingAtPath: helperLogPath) {
        fh.seekToEndOfFile()
        fh.write(data)
        try? fh.close()
    } else {
        fm.createFile(atPath: helperLogPath, contents: data)
    }
}

@inline(__always)
private func readExact(fd: Int32, count: Int) -> Data? {
    if count == 0 { return Data() }
    var data = Data(count: count)
    let ok = data.withUnsafeMutableBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return false }
        var offset = 0
        while offset < count {
            let n = read(fd, base.advanced(by: offset), count - offset)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                return false
            }
            offset += n
        }
        return true
    }
    return ok ? data : nil
}

@inline(__always)
private func writeAll(fd: Int32, bytes: UnsafeRawPointer, count: Int) -> Bool {
    var offset = 0
    while offset < count {
        let n = write(fd, bytes.advanced(by: offset), count - offset)
        if n <= 0 {
            if n < 0 && errno == EINTR { continue }
            return false
        }
        offset += n
    }
    return true
}

private func sendPacket(type: UInt8, payload: Data) {
    stdoutLock.lock()
    defer { stdoutLock.unlock() }
    var totalLen = UInt32(1 + payload.count).bigEndian
    var header = Data(count: 5)
    withUnsafeBytes(of: &totalLen) { header.replaceSubrange(0..<4, with: $0) }
    header[4] = type
    let okHeader = header.withUnsafeBytes { raw in
        writeAll(fd: STDOUT_FILENO, bytes: raw.baseAddress!, count: 5)
    }
    if !okHeader { _exit(0) }
    if !payload.isEmpty {
        let okBody = payload.withUnsafeBytes { raw in
            writeAll(fd: STDOUT_FILENO, bytes: raw.baseAddress!, count: payload.count)
        }
        if !okBody { _exit(0) }
    }
}

private func sendJson(type: UInt8, dict: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: dict, options: []) {
        sendPacket(type: type, payload: data)
    }
}

private func readU32BE(_ data: Data, at offset: Int) -> UInt32 {
    return (UInt32(data[offset]) << 24)
        | (UInt32(data[offset + 1]) << 16)
        | (UInt32(data[offset + 2]) << 8)
        | UInt32(data[offset + 3])
}

private func readU16BE(_ data: Data, at offset: Int) -> UInt16 {
    return (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
}

private func readI16BE(_ data: Data, at offset: Int) -> Int16 {
    return Int16(bitPattern: readU16BE(data, at: offset))
}

// --- Hardware VideoToolbox H.264 Encoder ---

private final class H264Encoder {
    private let encodeQueue = DispatchQueue(label: "termbridge.desktop.vt.encode", qos: .userInteractive)
    private var session: VTCompressionSession?
    private let width: Int
    private let height: Int
    private let fps: Int
    private let bitrateKbps: Int
    private let onEncoded: (Bool, UInt64, Data) -> Void
    private var forceNextKey = true
    private var closed = false
    private var inFlightFrames = 0
    private let closedLock = NSLock()

    init?(width: Int, height: Int, fps: Int, bitrateKbps: Int, onEncoded: @escaping (Bool, UInt64, Data) -> Void) {
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrateKbps = bitrateKbps
        self.onEncoded = onEncoded

        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
        ]
        var sess: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &sess
        )
        guard status == noErr, let created = sess else {
            return nil
        }
        self.session = created

        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Main_AutoLevel)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 4))
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 4.0))

        let bps = max(250_000, bitrateKbps * 1000)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bps))
        let maxBytesPerSec = Int(Double(bps) / 8.0 * 1.45)
        let limits: [NSNumber] = [NSNumber(value: maxBytesPerSec), NSNumber(value: 1)]
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)

        VTCompressionSessionPrepareToEncodeFrames(created)
    }

    private func isClosed() -> Bool {
        closedLock.lock()
        let v = closed
        closedLock.unlock()
        return v
    }

    func requestKeyframe() {
        encodeQueue.async { [weak self] in
            guard let self, !self.isClosed() else { return }
            self.forceNextKey = true
        }
    }

    func encode(pixelBuffer: CVPixelBuffer, pts: CMTime, tsMs: UInt64) {
        closedLock.lock()
        if closed || inFlightFrames >= 2 {
            closedLock.unlock()
            return
        }
        inFlightFrames += 1
        closedLock.unlock()

        encodeQueue.async { [weak self] in
            guard let self else { return }
            guard !self.isClosed(), let sess = self.session else {
                self.decrementInFlight()
                return
            }
            let needKey = self.forceNextKey
            self.forceNextKey = false

            var frameProps: CFDictionary? = nil
            if needKey {
                frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            }

            let callback = self.onEncoded
            let st = VTCompressionSessionEncodeFrame(
                sess,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: pts,
                duration: CMTime.invalid,
                frameProperties: frameProps,
                infoFlagsOut: nil
            ) { [weak self] status, _, sampleBuffer in
                guard let self else { return }
                self.decrementInFlight()
                guard !self.isClosed() else { return }
                guard status == noErr, let sample = sampleBuffer else { return }
                guard let (isKey, annexB) = Self.extractAnnexB(from: sample), !annexB.isEmpty else { return }
                callback(isKey, tsMs, annexB)
            }
            if st != noErr {
                self.decrementInFlight()
            }
        }
    }

    private func decrementInFlight() {
        closedLock.lock()
        if inFlightFrames > 0 { inFlightFrames -= 1 }
        closedLock.unlock()
    }

    func close() {
        closedLock.lock()
        if closed {
            closedLock.unlock()
            return
        }
        closed = true
        closedLock.unlock()

        encodeQueue.sync {
            if let s = self.session {
                // Drain in-flight async frames before invalidating so vtencoder-callback-queue
                // never touches an invalidated VTCompressionSession (prevents SIGSEGV in FigSimpleMutexLock).
                VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(s)
                self.session = nil
            }
        }
    }

    deinit {
        close()
    }

    private static func extractAnnexB(from sampleBuffer: CMSampleBuffer) -> (Bool, Data)? {
        var isKey = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKey = !notSync
        }

        var out = Data()
        if isKey, let desc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var paramCount: Int = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                desc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &paramCount,
                nalUnitHeaderLengthOut: nil
            )
            for idx in 0..<paramCount {
                var ptr: UnsafePointer<UInt8>?
                var size: Int = 0
                let st = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    desc,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
                if st == noErr, let p = ptr, size > 0 {
                    out.append(ANNEX_B_START)
                    out.append(p, count: size)
                }
            }
        }

        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        var totalLen: Int = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            block,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLen,
            dataPointerOut: &dataPtr
        ) == noErr, let base = dataPtr else { return nil }

        let rawPtr = UnsafeRawPointer(base)
        var offset = 0
        while offset + 4 <= totalLen {
            var naluLenBE: UInt32 = 0
            memcpy(&naluLenBE, rawPtr.advanced(by: offset), 4)
            let naluLen = Int(UInt32(bigEndian: naluLenBE))
            offset += 4
            if naluLen <= 0 || offset + naluLen > totalLen {
                break
            }
            out.append(ANNEX_B_START)
            out.append(rawPtr.advanced(by: offset).assumingMemoryBound(to: UInt8.self), count: naluLen)
            offset += naluLen
        }
        return (isKey, out)
    }
}

// --- macOS CGEvent Input Injector ---

private final class InputInjector {
    private let queue = DispatchQueue(label: "termbridge.desktop.input")
    private let eventSource = CGEventSource(stateID: .hidSystemState)
    private var displayBounds: CGRect = CGDisplayBounds(CGMainDisplayID())
    private var leftDown = false
    private var rightDown = false
    private var lastCursorPoint = CGPoint(x: -9999, y: -9999)
    private var heldModifiers = Set<CGKeyCode>()
    private var heldKeys = Set<CGKeyCode>()
    private let appSwitcher = RemoteAppSwitcher()
    var onRemoteCopyTriggered: (() -> Void)?
    var onInputMayMoveCaret: (() -> Void)?

    func updateDisplayBounds(_ rect: CGRect) {
        queue.async { self.displayBounds = rect }
    }

    func releaseAllSync() {
        queue.sync {
            self.releaseAllLocked()
        }
    }

    private func modifierFlags(combining mask: UInt32 = 0) -> CGEventFlags {
        var raw: UInt64 = 0
        let hasLCmd = heldModifiers.contains(55)
        let hasRCmd = heldModifiers.contains(54)
        if hasLCmd || hasRCmd || (mask & 1) != 0 {
            raw |= CGEventFlags.maskCommand.rawValue
            if hasLCmd || (!hasRCmd && (mask & 1) != 0) { raw |= 0x00000008 } // NX_DEVICELCMDKEYMASK
            if hasRCmd { raw |= 0x00000010 } // NX_DEVICERCMDKEYMASK
        }
        let hasLShift = heldModifiers.contains(56)
        let hasRShift = heldModifiers.contains(60)
        if hasLShift || hasRShift || (mask & 2) != 0 {
            raw |= CGEventFlags.maskShift.rawValue
            if hasLShift || (!hasRShift && (mask & 2) != 0) { raw |= 0x00000002 } // NX_DEVICELSHIFTKEYMASK
            if hasRShift { raw |= 0x00000004 } // NX_DEVICERSHIFTKEYMASK
        }
        let hasLOpt = heldModifiers.contains(58)
        let hasROpt = heldModifiers.contains(61)
        if hasLOpt || hasROpt || (mask & 4) != 0 {
            raw |= CGEventFlags.maskAlternate.rawValue
            if hasLOpt || (!hasROpt && (mask & 4) != 0) { raw |= 0x00000020 } // NX_DEVICELALTKEYMASK
            if hasROpt { raw |= 0x00000040 } // NX_DEVICERALTKEYMASK
        }
        let hasLCtrl = heldModifiers.contains(59)
        let hasRCtrl = heldModifiers.contains(62)
        if hasLCtrl || hasRCtrl || (mask & 8) != 0 {
            raw |= CGEventFlags.maskControl.rawValue
            if hasLCtrl || (!hasRCtrl && (mask & 8) != 0) { raw |= 0x00000001 } // NX_DEVICELCTLKEYMASK
            if hasRCtrl { raw |= 0x00002000 } // NX_DEVICERCTLKEYMASK
        }
        if heldModifiers.contains(57) || (mask & 16) != 0 {
            raw |= CGEventFlags.maskAlphaShift.rawValue
        }
        return CGEventFlags(rawValue: raw)
    }

    private func releaseAllLocked() {
        for code in heldKeys {
            if let up = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: false) {
                up.flags = []
                up.post(tap: .cghidEventTap)
            }
        }
        heldKeys.removeAll()

        let modsToRelease = heldModifiers
        heldModifiers.removeAll()
        for code in modsToRelease {
            if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: false) {
                ev.type = .flagsChanged
                ev.flags = []
                ev.post(tap: .cghidEventTap)
            }
        }
    }

    func handleMousePacket(_ payload: Data) {
        guard payload.count >= 10 else { return }
        let action = payload[0]
        let xNorm = Double(readU16BE(payload, at: 1)) / 65535.0
        let yNorm = Double(readU16BE(payload, at: 3)) / 65535.0
        let scrollDx = Int32(readI16BE(payload, at: 6))
        let scrollDy = Int32(readI16BE(payload, at: 8))

        queue.async {
            let bounds = self.displayBounds
            let px = bounds.origin.x + max(0.0, min(1.0, xNorm)) * bounds.size.width
            let py = bounds.origin.y + max(0.0, min(1.0, yNorm)) * bounds.size.height
            let pt = CGPoint(x: px, y: py)

            let modFlags = self.modifierFlags()
            switch action {
            case 0: // move / drag
                self.lastCursorPoint = pt
                let type: CGEventType = self.leftDown ? .leftMouseDragged : (self.rightDown ? .rightMouseDragged : .mouseMoved)
                let btn: CGMouseButton = self.rightDown ? .right : .left
                if let ev = CGEvent(mouseEventSource: self.eventSource, mouseType: type, mouseCursorPosition: pt, mouseButton: btn) {
                    ev.flags = modFlags
                    ev.post(tap: .cghidEventTap)
                }

            case 1: // left down
                self.lastCursorPoint = pt
                self.leftDown = true
                if let ev = CGEvent(mouseEventSource: self.eventSource, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left) {
                    ev.flags = modFlags
                    ev.post(tap: .cghidEventTap)
                }

            case 2: // left up
                self.lastCursorPoint = pt
                self.leftDown = false
                if let ev = CGEvent(mouseEventSource: self.eventSource, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) {
                    ev.flags = modFlags
                    ev.post(tap: .cghidEventTap)
                }
                self.onInputMayMoveCaret?()

            case 3: // right down
                self.lastCursorPoint = pt
                self.rightDown = true
                if let ev = CGEvent(mouseEventSource: self.eventSource, mouseType: .rightMouseDown, mouseCursorPosition: pt, mouseButton: .right) {
                    ev.flags = modFlags
                    ev.post(tap: .cghidEventTap)
                }

            case 4: // right up
                self.lastCursorPoint = pt
                self.rightDown = false
                if let ev = CGEvent(mouseEventSource: self.eventSource, mouseType: .rightMouseUp, mouseCursorPosition: pt, mouseButton: .right) {
                    ev.flags = modFlags
                    ev.post(tap: .cghidEventTap)
                }

            case 5: // scroll
                // Only emit mouseMoved if pointer actually moved (> 1.5px), avoiding flooding
                // mouse-tracking TUI apps like Herdr/tmux/Vim with redundant motion events during scrolling.
                if hypot(pt.x - self.lastCursorPoint.x, pt.y - self.lastCursorPoint.y) > 1.5 {
                    self.lastCursorPoint = pt
                    CGEvent(mouseEventSource: self.eventSource, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
                }
                if let scroll = CGEvent(
                    scrollWheelEvent2Source: self.eventSource,
                    units: .pixel,
                    wheelCount: 2,
                    wheel1: scrollDy,
                    wheel2: scrollDx,
                    wheel3: 0
                ) {
                    scroll.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                    scroll.post(tap: .cghidEventTap)
                }

            case 6: // atomic left click
                self.lastCursorPoint = pt
                CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
                let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left)
                down?.setIntegerValueField(.mouseEventClickState, value: 1)
                down?.post(tap: .cghidEventTap)
                let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left)
                up?.setIntegerValueField(.mouseEventClickState, value: 1)
                up?.post(tap: .cghidEventTap)
                self.onInputMayMoveCaret?()

            case 7: // atomic right click
                self.lastCursorPoint = pt
                CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .right)?.post(tap: .cghidEventTap)
                CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown, mouseCursorPosition: pt, mouseButton: .right)?.post(tap: .cghidEventTap)
                CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp, mouseCursorPosition: pt, mouseButton: .right)?.post(tap: .cghidEventTap)

            case 8: // double click
                self.lastCursorPoint = pt
                CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
                for count in 1...2 {
                    let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left)
                    down?.setIntegerValueField(.mouseEventClickState, value: Int64(count))
                    down?.post(tap: .cghidEventTap)
                    let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left)
                    up?.setIntegerValueField(.mouseEventClickState, value: Int64(count))
                    up?.post(tap: .cghidEventTap)
                }
                self.onInputMayMoveCaret?()

            default:
                break
            }
        }
    }

    func handleKeyJson(_ payload: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let kind = obj["t"] as? String else { return }

        queue.async {
            if kind == "text", let text = obj["text"] as? String, !text.isEmpty {
                self.injectUnicodeString(text)
                self.onInputMayMoveCaret?()
            } else if kind == "key", let key = obj["key"] as? String {
                self.injectSpecialKey(key)
                self.onInputMayMoveCaret?()
            } else if kind == "raw_key", let keyCode = (obj["keyCode"] as? NSNumber)?.uint16Value {
                let mask = (obj["flags"] as? NSNumber)?.uint32Value ?? 0
                let flags = self.modifierFlags(combining: mask)
                self.postKey(code: CGKeyCode(keyCode), flags: flags)
                self.onInputMayMoveCaret?()
            } else if kind == "key_event", let keyCode = (obj["keyCode"] as? NSNumber)?.uint16Value {
                let down = (obj["down"] as? Bool) ?? true
                let mask = (obj["flags"] as? NSNumber)?.uint32Value ?? 0
                let isFlag = (obj["isFlag"] as? Bool) ?? false
                let code = CGKeyCode(keyCode)

                if isFlag {
                    if down {
                        self.heldModifiers.insert(code)
                    } else {
                        self.heldModifiers.remove(code)
                    }
                    // Use exact flags from heldModifiers + client mask (for CapsLock / mixed state).
                    let flags = self.modifierFlags(combining: down ? mask : 0)
                    if let ev = CGEvent(keyboardEventSource: self.eventSource, virtualKey: code, keyDown: down) {
                        ev.type = .flagsChanged
                        ev.flags = flags
                        ev.post(tap: .cghidEventTap)
                    }
                } else {
                    if down {
                        self.heldKeys.insert(code)
                    } else {
                        self.heldKeys.remove(code)
                    }
                    let flags = self.modifierFlags(combining: mask)
                    if let ev = CGEvent(keyboardEventSource: self.eventSource, virtualKey: code, keyDown: down) {
                        ev.flags = flags
                        ev.post(tap: .cghidEventTap)
                    }
                    if down && flags.contains(.maskCommand) && (code == 8 || code == 7) {
                        self.onRemoteCopyTriggered?()
                    }
                }
            } else if kind == "release_all" {
                self.releaseAllLocked()
            } else if kind == "switch_ime" {
                self.releaseAllLocked()
                self.switchToNextInputSource()
            } else if kind == "switch_app" {
                let reverse = (obj["reverse"] as? Bool) ?? false
                self.appSwitcher.step(reverse: reverse, autoCommit: false)
                self.onInputMayMoveCaret?()
            } else if kind == "switch_app_end" {
                self.appSwitcher.endCycle()
                self.onInputMayMoveCaret?()
            }
        }
    }

    private func switchToNextInputSource() {
        DispatchQueue.main.async {
            let filter: [CFString: Any] = [
                kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource as Any,
                kTISPropertyInputSourceIsSelectCapable: kCFBooleanTrue as Any,
                kTISPropertyInputSourceIsEnabled: kCFBooleanTrue as Any,
            ]
            guard let listRef = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue(),
                  let rawSources = listRef as? [TISInputSource] else {
                return
            }

            let sources: [TISInputSource] = rawSources.filter { src in
                guard let typePtr = TISGetInputSourceProperty(src, kTISPropertyInputSourceType) else { return false }
                let srcType = Unmanaged<CFString>.fromOpaque(typePtr).takeUnretainedValue()
                return srcType == kTISTypeKeyboardLayout || srcType == kTISTypeKeyboardInputMode
            }
            guard sources.count > 1 else { return }

            let current = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
            let currentID: String? = {
                guard let ptr = TISGetInputSourceProperty(current, kTISPropertyInputSourceID) else { return nil }
                return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
            }()

            let ids: [String] = sources.map { src in
                guard let ptr = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { return "" }
                return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
            }

            let idx = currentID.flatMap { ids.firstIndex(of: $0) } ?? -1
            let nextIdx = (idx + 1) % sources.count
            TISSelectInputSource(sources[nextIdx])
        }
    }

    private func injectUnicodeString(_ text: String) {
        // Post in small Character-safe UTF-16 chunks with clean empty flags so remote
        // macOS apps accept Chinese/English text regardless of the remote Mac's active IME.
        for ch in text {
            var units = Array(String(ch).utf16)
            if let down = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: true) {
                down.flags = []
                down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                down.post(tap: .cghidEventTap)
            }
            if let up = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: false) {
                up.flags = []
                up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                up.post(tap: .cghidEventTap)
            }
        }
    }

    private func postKey(code: CGKeyCode, flags: CGEventFlags = []) {
        if let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true) {
            down.flags = flags
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) {
            up.flags = flags
            up.post(tap: .cghidEventTap)
        }
    }

    private func injectSpecialKey(_ key: String) {
        switch key {
        case "enter", "return": postKey(code: 36)
        case "tab": postKey(code: 48)
        case "space": postKey(code: 49)
        case "backspace": postKey(code: 51)
        case "delete": postKey(code: 117)
        case "esc", "escape": postKey(code: 53)
        case "left": postKey(code: 123)
        case "right": postKey(code: 124)
        case "down": postKey(code: 125)
        case "up": postKey(code: 126)
        case "cmd_c":
            postKey(code: 8, flags: .maskCommand)
            onRemoteCopyTriggered?()
        case "cmd_v": postKey(code: 9, flags: .maskCommand)
        case "cmd_x":
            postKey(code: 7, flags: .maskCommand)
            onRemoteCopyTriggered?()
        case "cmd_a": postKey(code: 0, flags: .maskCommand)
        case "cmd_z": postKey(code: 6, flags: .maskCommand)
        case "cmd_s": postKey(code: 1, flags: .maskCommand)
        case "cmd_f": postKey(code: 3, flags: .maskCommand)
        case "cmd_w": postKey(code: 13, flags: .maskCommand)
        case "cmd_t": postKey(code: 17, flags: .maskCommand)
        case "cmd_r": postKey(code: 15, flags: .maskCommand)
        case "cmd_l": postKey(code: 37, flags: .maskCommand)
        case "cmd_tab": appSwitcher.step(reverse: false, autoCommit: true)
        case "ctrl_c": postKey(code: 8, flags: .maskControl)
        case "ctrl_d": postKey(code: 2, flags: .maskControl)
        case "ctrl_l": postKey(code: 37, flags: .maskControl)
        case "space_left": postKey(code: 123, flags: .maskControl)
        case "space_right": postKey(code: 124, flags: .maskControl)
        case "mission_control": postKey(code: 126, flags: .maskControl)
        case "app_expose": postKey(code: 125, flags: .maskControl)
        case "show_desktop": postKey(code: 103)
        case "launchpad":
            DispatchQueue.main.async {
                let candidates = [
                    "/System/Applications/Launchpad.app",
                    "/System/Applications/Apps.app",
                ]
                for path in candidates where FileManager.default.fileExists(atPath: path) {
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                    break
                }
            }
        case "zoom_in": postKey(code: 24, flags: .maskCommand)
        case "zoom_out": postKey(code: 27, flags: .maskCommand)
        case "zoom_reset": postKey(code: 29, flags: .maskCommand)
        default: break
        }
    }
}

// --- Reliable MRU App Switcher (macOS 14+/26 ignores synthetic CGEvent Cmd+Tab) ---

private final class RemoteAppSwitcher {
    private var mruPids: [pid_t] = []
    private var cycleSnapshot: [pid_t]?
    private var cycleIndex: Int = 0
    private var lastStepAt: TimeInterval = 0

    init() {
        DispatchQueue.main.async {
            self.seedInitialOrder()
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let self,
                      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.activationPolicy == .regular else { return }
                // Don't scramble MRU order while user is mid-cycle holding Cmd/Alt
                if self.cycleSnapshot == nil {
                    self.recordActivation(pid: app.processIdentifier)
                }
            }
        }
    }

    func step(reverse: Bool, autoCommit: Bool) {
        DispatchQueue.main.async {
            let now = CACurrentMediaTime()
            if now - self.lastStepAt > 2.5 {
                self.cycleSnapshot = nil
            }
            self.lastStepAt = now

            let list: [pid_t]
            if let existing = self.cycleSnapshot, existing.count >= 2 {
                list = existing
                let delta = reverse ? -1 : 1
                self.cycleIndex = (self.cycleIndex + delta + list.count) % list.count
            } else {
                let fresh = self.buildCurrentMRUList()
                guard fresh.count >= 2 else { return }
                list = fresh
                self.cycleSnapshot = fresh
                self.cycleIndex = reverse ? (fresh.count - 1) : 1
            }

            let targetPid = list[self.cycleIndex]
            self.activateApp(pid: targetPid)

            if autoCommit {
                self.cycleSnapshot = nil
                self.recordActivation(pid: targetPid)
            }
        }
    }

    func endCycle() {
        DispatchQueue.main.async {
            if let snap = self.cycleSnapshot, self.cycleIndex < snap.count {
                let chosen = snap[self.cycleIndex]
                self.cycleSnapshot = nil
                self.recordActivation(pid: chosen)
            } else {
                self.cycleSnapshot = nil
            }
        }
    }

    private func seedInitialOrder() {
        if let front = NSWorkspace.shared.frontmostApplication, front.activationPolicy == .regular {
            recordActivation(pid: front.processIdentifier)
        }
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && !app.isTerminated {
            if !mruPids.contains(app.processIdentifier) {
                mruPids.append(app.processIdentifier)
            }
        }
    }

    private func recordActivation(pid: pid_t) {
        mruPids.removeAll { $0 == pid }
        mruPids.insert(pid, at: 0)
    }

    private func buildCurrentMRUList() -> [pid_t] {
        let liveApps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated
        }
        let liveSet = Set(liveApps.map { $0.processIdentifier })

        var ordered: [pid_t] = []
        if let front = NSWorkspace.shared.frontmostApplication,
           liveSet.contains(front.processIdentifier) {
            ordered.append(front.processIdentifier)
        }
        for pid in mruPids where liveSet.contains(pid) && !ordered.contains(pid) {
            ordered.append(pid)
        }
        for app in liveApps where !ordered.contains(app.processIdentifier) {
            ordered.append(app.processIdentifier)
        }
        mruPids = ordered
        return ordered
    }

    private func activateApp(pid: pid_t) {
        if let app = NSRunningApplication(processIdentifier: pid), app.isHidden {
            app.unhide()
        }
        let axApp = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }
}

// --- Bidirectional Host Clipboard Sync ---

private final class HostClipboardBridge {
    private static let concealedTypes: Set<String> = [
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.TransientType",
        "org.nspasteboard.AutoGeneratedType",
        "com.agilebits.onepassword",
        "de.petermaurer.TransientPasteboardType",
    ]

    private var enabled = false
    private var timer: DispatchSourceTimer?
    private var lastChangeCount: Int = -1
    private var lastSignature: String?

    func setEnabled(_ enable: Bool) {
        DispatchQueue.main.async {
            if self.enabled == enable { return }
            self.enabled = enable
            if enable {
                self.lastChangeCount = NSPasteboard.general.changeCount
                self.startPolling()
            } else {
                self.stopPolling()
            }
        }
    }

    func pollSoonAfterCopy() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            self?.checkAndPushIfChanged()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.40) { [weak self] in
            self?.checkAndPushIfChanged()
        }
    }

    /// Synchronously applies clipboard received from the viewer BEFORE subsequent
    /// Cmd+V key events run on InputInjector's serial queue.
    func applyFromViewer(_ payload: Data) {
        guard payload.count >= 2 else { return }
        let kind = payload[0]
        let body = Data(payload.dropFirst())
        guard !body.isEmpty else { return }

        if kind == CLIPBOARD_KIND_TEXT && body.count > CLIPBOARD_MAX_TEXT_BYTES { return }
        if kind == CLIPBOARD_KIND_IMAGE && body.count > CLIPBOARD_MAX_IMAGE_BYTES * 2 { return }

        let sig = "\(kind):\(sha256Hex(body))"
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            defer { sem.signal() }
            if self.lastSignature == sig {
                return
            }
            let pb = NSPasteboard.general
            if kind == CLIPBOARD_KIND_TEXT {
                guard let str = String(data: body, encoding: .utf8), !str.isEmpty else { return }
                pb.clearContents()
                pb.setString(str, forType: .string)
            } else if kind == CLIPBOARD_KIND_IMAGE {
                guard let img = NSImage(data: body), let tiff = img.tiffRepresentation else { return }
                pb.clearContents()
                pb.setData(tiff, forType: .tiff)
                if body.starts(with: [0x89, 0x50, 0x4E, 0x47]) {
                    pb.setData(body, forType: .png)
                }
            } else {
                return
            }
            self.lastSignature = sig
            self.lastChangeCount = pb.changeCount
        }
        _ = sem.wait(timeout: .now() + 1.5)
    }

    private func startPolling() {
        stopPolling()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 0.3, repeating: 0.3)
        t.setEventHandler { [weak self] in
            self?.checkAndPushIfChanged()
        }
        t.resume()
        timer = t
    }

    private func stopPolling() {
        timer?.cancel()
        timer = nil
    }

    private func checkAndPushIfChanged() {
        guard enabled else { return }
        let pb = NSPasteboard.general
        let count = pb.changeCount
        guard count != lastChangeCount else { return }
        lastChangeCount = count

        guard let (kind, data) = readClipboardPayload(from: pb) else { return }
        let sig = "\(kind):\(sha256Hex(data))"
        if sig == lastSignature { return }
        lastSignature = sig

        var packet = Data(capacity: 1 + data.count)
        packet.append(kind)
        packet.append(data)
        sendPacket(type: MSG_CLIPBOARD, payload: packet)
    }

    private func readClipboardPayload(from pb: NSPasteboard) -> (UInt8, Data)? {
        let types = pb.types ?? []
        for t in types where Self.concealedTypes.contains(t.rawValue) {
            return nil
        }

        let hasFileURL = types.contains(.fileURL)
        let plainText = pb.string(forType: .string)
        let hasImage = types.contains(.png) || types.contains(.tiff)

        if hasImage && !hasFileURL && (plainText == nil || plainText!.isEmpty) {
            if let imgBytes = encodePasteboardImage(pb) {
                return (CLIPBOARD_KIND_IMAGE, imgBytes)
            }
        }
        if let text = plainText, !text.isEmpty {
            let utf8 = Data(text.utf8)
            if utf8.count <= CLIPBOARD_MAX_TEXT_BYTES {
                return (CLIPBOARD_KIND_TEXT, utf8)
            }
        }
        return nil
    }

    private func encodePasteboardImage(_ pb: NSPasteboard) -> Data? {
        if let png = pb.data(forType: .png), !png.isEmpty, png.count <= CLIPBOARD_MAX_IMAGE_BYTES {
            return png
        }
        guard let raw = pb.data(forType: .png) ?? pb.data(forType: .tiff),
              let rep = NSBitmapImageRep(data: raw) else {
            return nil
        }
        if let png = rep.representation(using: .png, properties: [:]), png.count <= CLIPBOARD_MAX_IMAGE_BYTES {
            return png
        }
        if let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82]), jpg.count <= CLIPBOARD_MAX_IMAGE_BYTES {
            return jpg
        }
        // Downscale oversized Retina screenshots to max 1920px JPEG
        let maxSide: CGFloat = 1920
        let w = CGFloat(rep.pixelsWide)
        let h = CGFloat(rep.pixelsHigh)
        guard w > 0, h > 0 else { return nil }
        let scale = min(1.0, maxSide / max(w, h))
        let dstW = max(1, Int((w * scale).rounded()))
        let dstH = max(1, Int((h * scale).rounded()))
        guard let resized = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: dstW,
            pixelsHigh: dstH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: resized) {
            NSGraphicsContext.current = ctx
            ctx.imageInterpolation = .high
            NSImage(cgImage: rep.cgImage!, size: NSSize(width: dstW, height: dstH))
                .draw(in: NSRect(x: 0, y: 0, width: dstW, height: dstH))
        }
        NSGraphicsContext.restoreGraphicsState()
        if let jpg = resized.representation(using: .jpeg, properties: [.compressionFactor: 0.78]), jpg.count <= CLIPBOARD_MAX_IMAGE_BYTES {
            return jpg
        }
        return nil
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// --- Low-Bandwidth Native AAC-LC Audio Encoder (48 kHz Mono @ 32 kbps = 4 KB/s, 0 KB/s silent) ---

private final class AACAudioEncoder {
    private let queue = DispatchQueue(label: "termbridge.desktop.aac.encode", qos: .userInitiated)
    private var converter: AudioConverterRef?
    private var pcmRing: [Float] = []
    private var maxOutputPacketSize: Int = 768
    private var silentBlocks: Int = 100
    private var closed = false
    private let onEncoded: (UInt64, Data) -> Void

    init?(onEncoded: @escaping (UInt64, Data) -> Void) {
        self.onEncoded = onEncoded
        var inDesc = AudioStreamBasicDescription(
            mSampleRate: Float64(AUDIO_SAMPLE_RATE),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * AUDIO_CHANNELS),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(4 * AUDIO_CHANNELS),
            mChannelsPerFrame: UInt32(AUDIO_CHANNELS),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var outDesc = AudioStreamBasicDescription(
            mSampleRate: Float64(AUDIO_SAMPLE_RATE),
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(AUDIO_FRAME_SAMPLES),
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(AUDIO_CHANNELS),
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var conv: AudioConverterRef?
        let st = AudioConverterNew(&inDesc, &outDesc, &conv)
        guard st == noErr, let created = conv else {
            helperLog("AACAudioEncoder AudioConverterNew failed: \(st)")
            return nil
        }
        var br = AUDIO_BITRATE_BPS
        _ = AudioConverterSetProperty(
            created,
            kAudioConverterEncodeBitRate,
            UInt32(MemoryLayout<UInt32>.size),
            &br
        )
        var maxPkt: UInt32 = 0
        var maxPktSize = UInt32(MemoryLayout<UInt32>.size)
        if AudioConverterGetProperty(created, kAudioConverterPropertyMaximumOutputPacketSize, &maxPktSize, &maxPkt) == noErr,
           maxPkt > 0 {
            self.maxOutputPacketSize = Int(maxPkt)
        }
        self.converter = created
        self.pcmRing.reserveCapacity(AUDIO_FRAME_SAMPLES * 4)
    }

    func ingest(sampleBuffer: CMSampleBuffer, tsMs: UInt64) {
        guard let monoSamples = Self.extractMonoFloat32(from: sampleBuffer), !monoSamples.isEmpty else {
            return
        }
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            self.pcmRing.append(contentsOf: monoSamples)
            // Keep latency bounded if audio ever backs up (> 200ms)
            if self.pcmRing.count > AUDIO_FRAME_SAMPLES * 10 {
                self.pcmRing.removeFirst(self.pcmRing.count - AUDIO_FRAME_SAMPLES * 4)
            }
            while self.pcmRing.count >= AUDIO_FRAME_SAMPLES {
                let block = Array(self.pcmRing[0..<AUDIO_FRAME_SAMPLES])
                self.pcmRing.removeFirst(AUDIO_FRAME_SAMPLES)
                self.encodeBlock(block, tsMs: tsMs)
            }
        }
    }

    func close() {
        queue.sync {
            if self.closed { return }
            self.closed = true
            self.pcmRing.removeAll(keepingCapacity: false)
            if let c = self.converter {
                AudioConverterDispose(c)
                self.converter = nil
            }
        }
    }

    deinit {
        close()
    }

    private func encodeBlock(_ block: [Float], tsMs: UInt64) {
        guard let conv = converter else { return }

        // Silence gate (~-64 dBFS threshold, 20-block / ~420ms hangover): 0 KB/s when quiet!
        var peak: Float = 0
        for s in block {
            let a = abs(s)
            if a > peak { peak = a }
        }
        if peak >= 0.0006 {
            silentBlocks = 0
        } else {
            silentBlocks += 1
            if silentBlocks > 20 {
                return
            }
        }

        final class InputBox {
            var samples: [Float]
            var consumed = false
            init(_ s: [Float]) { self.samples = s }
        }
        let box = InputBox(block)

        var outBytes = [UInt8](repeating: 0, count: max(512, maxOutputPacketSize))
        var outPacketCount: UInt32 = 1
        var outPacketDesc = AudioStreamPacketDescription()

        let status: OSStatus = outBytes.withUnsafeMutableBytes { rawOut in
            var outBufList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(AUDIO_CHANNELS),
                    mDataByteSize: UInt32(rawOut.count),
                    mData: rawOut.baseAddress
                )
            )
            let userData = Unmanaged.passUnretained(box).toOpaque()
            return AudioConverterFillComplexBuffer(
                conv,
                { _, ioNumberDataPackets, ioData, _, inUserData in
                    guard let ptr = inUserData else {
                        ioNumberDataPackets.pointee = 0
                        return -1
                    }
                    let b = Unmanaged<InputBox>.fromOpaque(ptr).takeUnretainedValue()
                    if b.consumed {
                        ioNumberDataPackets.pointee = 0
                        return 100 // no more data for this call
                    }
                    b.consumed = true
                    let frames = min(Int(ioNumberDataPackets.pointee), b.samples.count)
                    ioNumberDataPackets.pointee = UInt32(frames)
                    let byteCount = UInt32(frames * MemoryLayout<Float>.size)
                    b.samples.withUnsafeMutableBytes { rawIn in
                        let abl = UnsafeMutableAudioBufferListPointer(ioData)
                        abl[0].mNumberChannels = UInt32(AUDIO_CHANNELS)
                        abl[0].mDataByteSize = byteCount
                        abl[0].mData = rawIn.baseAddress
                    }
                    return noErr
                },
                userData,
                &outPacketCount,
                &outBufList,
                &outPacketDesc
            )
        }

        guard (status == noErr || status == 100), outPacketCount > 0 else { return }
        let encodedLen = Int(outPacketDesc.mDataByteSize)
        guard encodedLen > 0, encodedLen <= outBytes.count else { return }
        onEncoded(tsMs, Data(outBytes[0..<encodedLen]))
    }

    private static func extractMonoFloat32(from sampleBuffer: CMSampleBuffer) -> [Float]? {
        guard let fmt = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) else {
            return nil
        }
        let asbd = asbdPtr.pointee
        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0 else { return nil }
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let channels = max(1, Int(asbd.mChannelsPerFrame))

        var blockBuffer: CMBlockBuffer?
        var ablSize: Int = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &ablSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard ablSize > 0 else { return nil }
        let rawAbl = UnsafeMutableRawPointer.allocate(byteCount: ablSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawAbl.deallocate() }
        let ablPtr = rawAbl.bindMemory(to: AudioBufferList.self, capacity: 1)
        let st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: ablSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard st == noErr else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard !buffers.isEmpty else { return nil }

        var mono = [Float](repeating: 0, count: numFrames)
        if isFloat && asbd.mBitsPerChannel == 32 {
            if isNonInterleaved {
                let bufCount = min(channels, buffers.count)
                let gain: Float = 1.0 / Float(bufCount)
                for c in 0..<bufCount {
                    guard let data = buffers[c].mData else { continue }
                    let count = min(numFrames, Int(buffers[c].mDataByteSize) / 4)
                    let fptr = data.assumingMemoryBound(to: Float.self)
                    for i in 0..<count {
                        mono[i] += fptr[i] * gain
                    }
                }
            } else {
                guard let data = buffers[0].mData else { return nil }
                let totalFloats = Int(buffers[0].mDataByteSize) / 4
                let availFrames = min(numFrames, totalFloats / channels)
                let fptr = data.assumingMemoryBound(to: Float.self)
                let gain: Float = 1.0 / Float(channels)
                for i in 0..<availFrames {
                    var sum: Float = 0
                    for c in 0..<channels {
                        sum += fptr[i * channels + c]
                    }
                    mono[i] = sum * gain
                }
            }
            return mono
        } else if !isFloat && asbd.mBitsPerChannel == 16 {
            guard let data = buffers[0].mData else { return nil }
            let i16ptr = data.assumingMemoryBound(to: Int16.self)
            let gain: Float = 1.0 / (32768.0 * Float(channels))
            let availFrames = min(numFrames, Int(buffers[0].mDataByteSize) / (2 * channels))
            for i in 0..<availFrames {
                var sum: Float = 0
                for c in 0..<channels {
                    sum += Float(i16ptr[i * channels + c])
                }
                mono[i] = sum * gain
            }
            return mono
        }
        return nil
    }
}

// --- Real-Time Remote Caret Tracker (AXBoundsForRange -> MSG_CARET for local IME following) ---

private final class RemoteCaretTracker {
    private let queue = DispatchQueue(label: "termbridge.desktop.caret", qos: .utility)
    private var displayBounds: CGRect = CGDisplayBounds(CGMainDisplayID())
    private var pendingWork: DispatchWorkItem?
    private var lastSent: (Bool, UInt16, UInt16, UInt16, UInt16)?

    func updateDisplayBounds(_ rect: CGRect) {
        queue.async { self.displayBounds = rect }
    }

    func scheduleCheck() {
        queue.async {
            self.pendingWork?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.queryAndEmit()
            }
            self.pendingWork = item
            self.queue.asyncAfter(deadline: .now() + 0.055, execute: item)
        }
    }

    private func queryAndEmit() {
        guard AXIsProcessTrusted() else { return }
        let bounds = self.displayBounds
        guard bounds.width > 1, bounds.height > 1 else { return }

        guard let front = NSWorkspace.shared.frontmostApplication else {
            emitIfChanged(valid: false, x: 0, y: 0, w: 0, h: 0)
            return
        }
        let appAX = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(appAX, 0.08)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appAX, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedObj = focusedRef,
              CFGetTypeID(focusedObj) == AXUIElementGetTypeID() else {
            emitIfChanged(valid: false, x: 0, y: 0, w: 0, h: 0)
            return
        }
        let elem = focusedObj as! AXUIElement

        var caretRect: CGRect?

        // 1. Exact text caret rectangle via AXSelectedTextRange + AXBoundsForRange
        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(elem, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let rangeVal = rangeRef {
            var boundsRef: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
                elem,
                kAXBoundsForRangeParameterizedAttribute as CFString,
                rangeVal,
                &boundsRef
            ) == .success,
               let bVal = boundsRef,
               CFGetTypeID(bVal) == AXValueGetTypeID() {
                var r = CGRect.zero
                if AXValueGetValue(bVal as! AXValue, .cgRect, &r),
                   r.height > 0 && r.height < 200 && r.width < 600,
                   bounds.intersects(r) {
                    caretRect = r
                }
            }
        }

        // 2. Fallback: compact focused text field frame (e.g. search bar / chat input < 140pt tall)
        if caretRect == nil {
            var roleRef: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(elem, kAXRoleAttribute as CFString, &roleRef)
            let role = (roleRef as? String) ?? ""
            let isTextRole = (role == kAXTextFieldRole || role == kAXTextAreaRole || role == kAXComboBoxRole || role == "AXSearchField")
            if isTextRole {
                var posRef: CFTypeRef?
                var sizeRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(elem, kAXPositionAttribute as CFString, &posRef) == .success,
                   AXUIElementCopyAttributeValue(elem, kAXSizeAttribute as CFString, &sizeRef) == .success,
                   let pObj = posRef, let sObj = sizeRef,
                   CFGetTypeID(pObj) == AXValueGetTypeID(),
                   CFGetTypeID(sObj) == AXValueGetTypeID() {
                    var p = CGPoint.zero
                    var s = CGSize.zero
                    if AXValueGetValue(pObj as! AXValue, .cgPoint, &p),
                       AXValueGetValue(sObj as! AXValue, .cgSize, &s),
                       s.height > 8 && s.height <= 140,
                       bounds.contains(CGPoint(x: p.x + 8, y: p.y + s.height / 2)) {
                        caretRect = CGRect(x: p.x + min(24, s.width * 0.1), y: p.y + max(0, s.height - 22), width: 2, height: min(22, s.height))
                    }
                }
            }
        }

        guard let r = caretRect else {
            emitIfChanged(valid: false, x: 0, y: 0, w: 0, h: 0)
            return
        }

        let nx = max(0.0, min(1.0, (r.origin.x - bounds.origin.x) / bounds.width))
        let ny = max(0.0, min(1.0, (r.origin.y - bounds.origin.y) / bounds.height))
        let nw = max(0.0, min(1.0, r.width / bounds.width))
        let nh = max(0.0, min(1.0, r.height / bounds.height))
        let xi = UInt16((nx * 65535.0).rounded())
        let yi = UInt16((ny * 65535.0).rounded())
        let wi = UInt16((nw * 65535.0).rounded())
        let hi = UInt16((nh * 65535.0).rounded())
        emitIfChanged(valid: true, x: xi, y: yi, w: wi, h: hi)
    }

    private func emitIfChanged(valid: Bool, x: UInt16, y: UInt16, w: UInt16, h: UInt16) {
        if let prev = lastSent {
            if !valid && !prev.0 { return }
            if valid && prev.0
                && abs(Int(x) - Int(prev.1)) < 120
                && abs(Int(y) - Int(prev.2)) < 120
                && abs(Int(h) - Int(prev.4)) < 120 {
                return
            }
        }
        lastSent = (valid, x, y, w, h)
        var payload = Data(capacity: 9)
        payload.append(valid ? 1 : 0)
        var bx = x.bigEndian
        var by = y.bigEndian
        var bw = w.bigEndian
        var bh = h.bigEndian
        withUnsafeBytes(of: &bx) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &by) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &bw) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &bh) { payload.append(contentsOf: $0) }
        sendPacket(type: MSG_CARET, payload: payload)
    }
}

// --- Remote Mic AAC-LC Audio Receiver (Viewer Mic -> Remote Mac Virtual Mic / Speaker) ---

private final class RemoteMicAudioPlayer {
    struct AudioDevInfo {
        let id: AudioDeviceID
        let name: String
        let outputStreams: Int
        let inputStreams: Int
        let isVirtual: Bool
    }

    private let queue = DispatchQueue(label: "termbridge.desktop.mic.player", qos: .userInteractive)
    private let stateLock = NSLock()
    private var engine = AVAudioEngine()
    private var playerNode = AVAudioPlayerNode()

    private var compressedFormat: AVAudioFormat?
    private var pcmFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var started = false
    private var pendingBuffers = 0
    private let maxPendingBuffers = 6

    private var _virtualDevice: AudioDevInfo?
    private var _route: String = "speaker" // "virtual" or "speaker"

    var virtualDeviceName: String {
        stateLock.withLock { _virtualDevice?.name ?? "" }
    }

    var activeRoute: String {
        stateLock.withLock { _route }
    }

    init() {
        let virt = Self.findPreferredVirtualLoopbackDevice()
        stateLock.withLock {
            self._virtualDevice = virt
            self._route = (virt != nil) ? "virtual" : "speaker"
        }
        if let virt {
            helperLog("remote mic virtual loopback device detected: \(virt.name) (id=\(virt.id))")
        } else {
            helperLog("no virtual audio loopback device found; remote mic defaults to speaker")
        }
    }

    func setRoute(_ requested: String) {
        queue.async { [weak self] in
            guard let self else { return }
            let virt = Self.findPreferredVirtualLoopbackDevice()
            let clean = requested.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            let resolved: String
            if clean == "virtual" && virt != nil {
                resolved = "virtual"
            } else if clean == "speaker" {
                resolved = "speaker"
            } else {
                resolved = (virt != nil) ? "virtual" : "speaker"
            }
            let changed: Bool = self.stateLock.withLock {
                let prev = self._route
                let prevId = self._virtualDevice?.id
                self._virtualDevice = virt
                self._route = resolved
                return prev != resolved || prevId != virt?.id
            }
            if changed && self.started {
                self.stopLocked()
                self.configureLocked()
            }
            helperLog("remote mic route set to \(resolved) (virtual=\(virt?.name ?? "none"))")
        }
    }

    func enqueue(aacData: Data) {
        guard !aacData.isEmpty else { return }
        queue.async { [weak self] in
            self?.decodeAndPlayLocked(aacData)
        }
    }

    func stop() {
        queue.sync {
            self.stopLocked()
        }
    }

    private func configureLocked() {
        stopLocked()

        let (route, virtDev): (String, AudioDevInfo?) = stateLock.withLock { (_route, _virtualDevice) }

        var inDesc = AudioStreamBasicDescription(
            mSampleRate: Double(AUDIO_SAMPLE_RATE),
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(AUDIO_FRAME_SAMPLES),
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(AUDIO_CHANNELS),
            mBitsPerChannel: 0,
            mReserved: 0
        )
        guard let inFmt = AVAudioFormat(streamDescription: &inDesc),
              let outFmt = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Double(AUDIO_SAMPLE_RATE),
                channels: UInt32(AUDIO_CHANNELS),
                interleaved: false
              ),
              let conv = AVAudioConverter(from: inFmt, to: outFmt) else {
            return
        }

        engine = AVAudioEngine()
        playerNode = AVAudioPlayerNode()

        // Bind AVAudioEngine's output HAL unit to the virtual loopback device when route == "virtual"
        if route == "virtual", let dev = virtDev, let outputUnit = engine.outputNode.audioUnit {
            var devId = dev.id
            let st = AudioUnitSetProperty(
                outputUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devId,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if st != noErr {
                helperLog("warning: failed to bind remote mic output to \(dev.name) (status=\(st)), falling back to default output")
            }
        }

        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: outFmt)

        do {
            try engine.start()
            playerNode.play()
            self.compressedFormat = inFmt
            self.pcmFormat = outFmt
            self.converter = conv
            self.pendingBuffers = 0
            self.started = true
        } catch {
            helperLog("RemoteMicAudioPlayer start failed: \(error.localizedDescription)")
            stopLocked()
        }
    }

    private func decodeAndPlayLocked(_ aacData: Data) {
        if !started {
            configureLocked()
        }
        guard started,
              let inFmt = compressedFormat,
              let outFmt = pcmFormat,
              let conv = converter else { return }

        if pendingBuffers >= maxPendingBuffers {
            return
        }

        let inBuf = AVAudioCompressedBuffer(
            format: inFmt,
            packetCapacity: 1,
            maximumPacketSize: max(aacData.count, 1024)
        )
        inBuf.packetCount = 1
        inBuf.byteLength = UInt32(aacData.count)
        aacData.copyBytes(to: inBuf.data.assumingMemoryBound(to: UInt8.self), count: aacData.count)
        if let descs = inBuf.packetDescriptions {
            descs[0].mStartOffset = 0
            descs[0].mVariableFramesInPacket = 0
            descs[0].mDataByteSize = UInt32(aacData.count)
        }

        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: AVAudioFrameCount(AUDIO_FRAME_SAMPLES)) else { return }
        var supplied = false
        var err: NSError?
        let status = conv.convert(to: outBuf, error: &err) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return inBuf
        }
        guard status != .error, err == nil, outBuf.frameLength > 0 else { return }

        if !engine.isRunning {
            try? engine.start()
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }

        pendingBuffers += 1
        playerNode.scheduleBuffer(outBuf) { [weak self] in
            self?.queue.async {
                if let self, self.pendingBuffers > 0 {
                    self.pendingBuffers -= 1
                }
            }
        }
    }

    private func stopLocked() {
        started = false
        pendingBuffers = 0
        playerNode.stop()
        if engine.isRunning {
            engine.stop()
        }
        converter = nil
        compressedFormat = nil
        pcmFormat = nil
    }

    private static func findPreferredVirtualLoopbackDevice() -> AudioDevInfo? {
        let devices = listCoreAudioDevices()
        let loopback = devices.filter { dev in
            guard dev.outputStreams > 0 && dev.inputStreams > 0 else { return false }
            let low = dev.name.lowercased()
            return dev.isVirtual
                || low.contains("blackhole")
                || low.contains("vb-cable")
                || low.contains("soundflower")
                || low.contains("orayvirtual")
                || low.contains("loopback")
                || low.contains("virtual")
        }
        if let bh = loopback.first(where: { $0.name.lowercased().contains("blackhole") }) {
            return bh
        }
        return loopback.first
    }

    private static func listCoreAudioDevices() -> [AudioDevInfo] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return []
        }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &ids) == noErr else {
            return []
        }
        return ids.compactMap { id in
            guard let name = deviceName(id) else { return nil }
            let outCount = streamCount(id, scope: kAudioObjectPropertyScopeOutput)
            let inCount = streamCount(id, scope: kAudioObjectPropertyScopeInput)
            let transport = transportType(id)
            let isVirt = (transport == kAudioDeviceTransportTypeVirtual || transport == kAudioDeviceTransportTypeAggregate)
            return AudioDevInfo(id: id, name: name, outputStreams: outCount, inputStreams: inCount, isVirtual: isVirt)
        }
    }

    private static func deviceName(_ id: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &name) == noErr,
              let cfStr = name?.takeRetainedValue() else {
            return nil
        }
        return cfStr as String
    }

    private static func streamCount(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr else { return 0 }
        return Int(size) / MemoryLayout<AudioStreamID>.size
    }

    private static func transportType(_ id: AudioDeviceID) -> UInt32 {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &transport)
        return transport
    }
}

// --- ScreenCaptureKit Stream Controller ---

private final class DesktopStreamController: NSObject, SCStreamOutput, SCStreamDelegate {
    private let videoQueue = DispatchQueue(label: "termbridge.desktop.capture", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "termbridge.desktop.audio.capture", qos: .userInitiated)
    private let stateLock = NSLock()
    private let input = InputInjector()
    private let clipboard = HostClipboardBridge()
    private let caretTracker = RemoteCaretTracker()
    private let micPlayer = RemoteMicAudioPlayer()

    override init() {
        super.init()
        input.onRemoteCopyTriggered = { [weak self] in
            self?.clipboard.pollSoonAfterCopy()
        }
        input.onInputMayMoveCaret = { [weak self] in
            self?.caretTracker.scheduleCheck()
        }
    }

    private var scStream: SCStream?
    private var encoder: H264Encoder?
    private var audioEncoder: AACAudioEncoder?
    private var lastKeyframePayload: Data?
    private var rebuildGeneration: UInt64 = 0
    private var activeRebuildTask: Task<Void, Never>?
    private var consecutiveRecoveries: Int = 0
    private var receivedExplicitConfig: Bool = false

    private var preset: String = "smooth"
    private var maxWidth: Int = 1280
    private var fps: Int = 30
    private var bitrateKbps: Int = 1000
    private var audioEnabled: Bool = false

    private var encWidth: Int = 1280
    private var encHeight: Int = 800

    // Telemetry counters
    private var windowStartMs: UInt64 = DesktopStreamController.nowMs()
    private var windowFrames: Int = 0
    private var windowBytes: Int = 0

    func scheduleFallbackStart() {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            let shouldStart: Bool = self.stateLock.withLock {
                return !self.receivedExplicitConfig && self.rebuildGeneration == 0
            }
            if shouldStart {
                helperLog("no explicit config within 350ms, starting default smooth stream")
                self.startOrReconfigure(preset: "smooth", maxWidth: 1280, fps: 30, bitrateKbps: 1000, explicit: false)
            }
        }
    }

    func startOrReconfigure(
        preset: String?,
        maxWidth: Int?,
        fps: Int?,
        bitrateKbps: Int?,
        audio: Bool? = nil,
        explicit: Bool = true
    ) {
        let (gen, previousTask): (UInt64, Task<Void, Never>?) = stateLock.withLock {
            if explicit { self.receivedExplicitConfig = true }
            if let p = preset, !p.isEmpty { self.preset = p }
            if let mw = maxWidth { self.maxWidth = max(480, min(2560, mw)) }
            if let f = fps { self.fps = max(10, min(60, f)) }
            if let br = bitrateKbps { self.bitrateKbps = max(250, min(6000, br)) }
            if let a = audio { self.audioEnabled = a }
            self.rebuildGeneration &+= 1
            return (self.rebuildGeneration, self.activeRebuildTask)
        }

        let task = Task { [weak self] in
            await previousTask?.value
            guard let self else { return }
            let currentGen = self.stateLock.withLock { self.rebuildGeneration }
            guard currentGen == gen else { return }
            await self.rebuildStream(expectedGeneration: gen)
        }
        stateLock.withLock {
            self.activeRebuildTask = task
        }
    }

    func requestKeyframe() {
        stateLock.lock()
        let cached = lastKeyframePayload
        let enc = encoder
        stateLock.unlock()

        if let cachedPacket = cached {
            sendPacket(type: MSG_KEYFRAME, payload: cachedPacket)
        }
        enc?.requestKeyframe()
    }

    func handleMouse(_ payload: Data) {
        input.handleMousePacket(payload)
    }

    func handleKey(_ payload: Data) {
        input.handleKeyJson(payload)
    }

    func handleClipboard(_ payload: Data) {
        clipboard.applyFromViewer(payload)
    }

    func handleMicAudio(_ payload: Data) {
        guard payload.count > 8 else { return }
        let aac = payload.subdata(in: 8..<payload.count)
        micPlayer.enqueue(aacData: aac)
    }

    func setMicRoute(_ route: String) {
        micPlayer.setRoute(route)
    }

    func setClipboardSyncEnabled(_ enabled: Bool) {
        clipboard.setEnabled(enabled)
    }

    func releaseAllInputs() {
        input.releaseAllSync()
        micPlayer.stop()
    }

    private func rebuildStream(expectedGeneration: UInt64) async {
        // Check macOS Screen Recording permission first
        if !CGPreflightScreenCaptureAccess() {
            helperLog("screen recording permission missing")
            _ = CGRequestScreenCaptureAccess()
            let axOk = AXIsProcessTrusted()
            sendJson(type: MSG_STATUS, dict: [
                "t": "permission_required",
                "screen": false,
                "accessibility": axOk,
                "message": "请在 Mac「系统设置 → 隐私与安全性 → 屏幕录制」中勾选 Tether（授权后重进远程桌面即可）",
            ])
            return
        }

        // Stop previous capture session cleanly
        let (oldStream, oldEncoder, oldAudioEncoder, targetMaxW, targetFps, targetBr, activePreset, targetAudio) = stateLock.withLock {
            let s = scStream
            let e = encoder
            let ae = audioEncoder
            scStream = nil
            encoder = nil
            audioEncoder = nil
            lastKeyframePayload = nil
            return (s, e, ae, maxWidth, fps, bitrateKbps, preset, audioEnabled)
        }

        if let old = oldStream {
            try? await old.stopCapture()
        }
        oldEncoder?.close()
        oldAudioEncoder?.close()

        let stillLatestBeforeStart = stateLock.withLock { self.rebuildGeneration == expectedGeneration }
        guard stillLatestBeforeStart else { return }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let mainId = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == mainId }) ?? content.displays.first else {
                helperLog("no shareable display found")
                sendJson(type: MSG_STATUS, dict: [
                    "t": "error",
                    "message": "Mac 未检测到可用显示器",
                ])
                return
            }

            let bounds = CGDisplayBounds(display.displayID)
            input.updateDisplayBounds(bounds)
            caretTracker.updateDisplayBounds(bounds)

            // Display dimensions in points -> scale to target pixel width (always even for H.264)
            let dispW = max(1, Int(display.width))
            let dispH = max(1, Int(display.height))
            let nativeScale = max(1.0, Double(CGDisplayModeCopyPixelWidthCompat(display.displayID)) / Double(dispW))
            let nativeW = Int(Double(dispW) * nativeScale)
            let outW = max(320, (min(nativeW, targetMaxW) / 2) * 2)
            let outH = max(240, (Int((Double(outW) * Double(dispH) / Double(dispW)).rounded()) / 2) * 2)

            guard let newEncoder = H264Encoder(
                width: outW,
                height: outH,
                fps: targetFps,
                bitrateKbps: targetBr,
                onEncoded: { [weak self] isKey, tsMs, annexB in
                    self?.emitEncodedFrame(isKey: isKey, tsMs: tsMs, annexB: annexB)
                }
            ) else {
                helperLog("H264Encoder init failed for \(outW)x\(outH)")
                sendJson(type: MSG_STATUS, dict: [
                    "t": "error",
                    "message": "VideoToolbox 硬件 H.264 编码器初始化失败",
                ])
                return
            }

            let filter = SCContentFilter(display: display, excludingWindows: [])
            let cfg = SCStreamConfiguration()
            cfg.width = outW
            cfg.height = outH
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(targetFps))
            cfg.showsCursor = true
            cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            cfg.queueDepth = 3
            cfg.capturesAudio = targetAudio
            if targetAudio {
                cfg.sampleRate = AUDIO_SAMPLE_RATE
                cfg.channelCount = 2
                cfg.excludesCurrentProcessAudio = true
            }

            let newAudioEncoder: AACAudioEncoder? = targetAudio ? AACAudioEncoder { [weak self] tsMs, aacBytes in
                self?.emitEncodedAudio(tsMs: tsMs, aacBytes: aacBytes)
            } : nil

            let stream = SCStream(filter: filter, configuration: cfg, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
            if targetAudio && newAudioEncoder != nil {
                try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
            }
            try await stream.startCapture()

            let committed: Bool = stateLock.withLock {
                guard self.rebuildGeneration == expectedGeneration else { return false }
                self.scStream = stream
                self.encoder = newEncoder
                self.audioEncoder = newAudioEncoder
                self.encWidth = outW
                self.encHeight = outH
                self.consecutiveRecoveries = 0
                return true
            }
            if !committed {
                try? await stream.stopCapture()
                newEncoder.close()
                newAudioEncoder?.close()
                return
            }

            helperLog("started stream gen=\(expectedGeneration) \(outW)x\(outH) fps=\(targetFps) br=\(targetBr)k preset=\(activePreset) audio=\(targetAudio && newAudioEncoder != nil)")

            let axOk = AXIsProcessTrusted()
            if !axOk {
                let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(opts)
            }

            sendJson(type: MSG_HELLO, dict: [
                "v": 1,
                "codec": "h264",
                "preset": activePreset,
                "width": outW,
                "height": outH,
                "displayWidth": dispW,
                "displayHeight": dispH,
                "fps": targetFps,
                "bitrateKbps": targetBr,
                "screenPermission": true,
                "accessibility": axOk,
                "keyEvents": true,
                "clipboard": true,
                "audio": true,
                "audioEnabled": targetAudio && newAudioEncoder != nil,
                "audioCodec": "aac",
                "audioSampleRate": AUDIO_SAMPLE_RATE,
                "audioChannels": AUDIO_CHANNELS,
                "audioBitrateKbps": Int(AUDIO_BITRATE_BPS / 1000),
                "caret": true,
                "mic": true,
                "micVirtualDevice": micPlayer.virtualDeviceName,
                "micRoute": micPlayer.activeRoute,
            ])
            caretTracker.scheduleCheck()
        } catch {
            helperLog("SCStream start failed: \(error.localizedDescription)")
            sendJson(type: MSG_STATUS, dict: [
                "t": "error",
                "message": "ScreenCaptureKit 启动失败: \(error.localizedDescription)",
            ])
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        if type == .audio {
            let tsMs = Self.nowMs()
            stateLock.lock()
            let aEnc = audioEncoder
            stateLock.unlock()
            aEnc?.ingest(sampleBuffer: sampleBuffer, tsMs: tsMs)
            return
        }
        guard type == .screen else { return }
        // Only encode complete frames with actual pixel updates (0 KB/s when idle!)
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let tsMs = Self.nowMs()

        stateLock.lock()
        let enc = encoder
        stateLock.unlock()
        enc?.encode(pixelBuffer: pixelBuffer, pts: pts, tsMs: tsMs)
    }

    private func emitEncodedAudio(tsMs: UInt64, aacBytes: Data) {
        var payload = Data(capacity: 8 + aacBytes.count)
        var tsBE = tsMs.bigEndian
        withUnsafeBytes(of: &tsBE) { payload.append(contentsOf: $0) }
        payload.append(aacBytes)
        sendPacket(type: MSG_AUDIO, payload: payload)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let (isCurrent, attempt): (Bool, Int) = stateLock.withLock {
            guard self.scStream === stream else { return (false, 0) }
            self.consecutiveRecoveries += 1
            return (true, self.consecutiveRecoveries)
        }
        guard isCurrent else {
            helperLog("ignored didStopWithError from superseded SCStream: \(error.localizedDescription)")
            return
        }

        helperLog("active SCStream stopped with error (attempt \(attempt)/3): \(error.localizedDescription)")
        if attempt <= 3 {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self else { return }
                let shouldRetry = self.stateLock.withLock { self.scStream === stream }
                if shouldRetry {
                    helperLog("auto-recovering SCStream (attempt \(attempt)/3)...")
                    self.startOrReconfigure(preset: nil, maxWidth: nil, fps: nil, bitrateKbps: nil, explicit: false)
                }
            }
            return
        }

        sendJson(type: MSG_STATUS, dict: [
            "t": "error",
            "message": "屏幕采集已中断: \(error.localizedDescription)",
        ])
    }

    private func emitEncodedFrame(isKey: Bool, tsMs: UInt64, annexB: Data) {
        var payload = Data(capacity: 8 + annexB.count)
        var tsBE = tsMs.bigEndian
        withUnsafeBytes(of: &tsBE) { payload.append(contentsOf: $0) }
        payload.append(annexB)

        if isKey {
            stateLock.lock()
            lastKeyframePayload = payload
            stateLock.unlock()
        }

        sendPacket(type: isKey ? MSG_KEYFRAME : MSG_DELTA, payload: payload)

        // Update periodic telemetry (~every 2 seconds)
        let now = Self.nowMs()
        var statsToSend: [String: Any]?
        stateLock.lock()
        windowFrames += 1
        windowBytes += payload.count
        let elapsed = now >= windowStartMs ? (now - windowStartMs) : 0
        if elapsed >= 2000 {
            let fpsNow = Double(windowFrames) * 1000.0 / Double(elapsed)
            let kbpsNow = Double(windowBytes * 8) / Double(elapsed)
            let avgKb = windowFrames > 0 ? (Double(windowBytes) / Double(windowFrames) / 1024.0) : 0.0
            statsToSend = [
                "t": "stats",
                "fps": Int(fpsNow.rounded()),
                "kbps": Int(kbpsNow.rounded()),
                "avgFrameKb": (avgKb * 10.0).rounded() / 10.0,
                "w": encWidth,
                "h": encHeight,
                "preset": preset,
                "accessibility": AXIsProcessTrusted(),
            ]
            windowStartMs = now
            windowFrames = 0
            windowBytes = 0
        }
        stateLock.unlock()

        if let stats = statsToSend {
            sendJson(type: MSG_STATUS, dict: stats)
        }
    }

    private func CGDisplayModeCopyPixelWidthCompat(_ displayID: CGDirectDisplayID) -> Int {
        if let mode = CGDisplayCopyDisplayMode(displayID) {
            return mode.pixelWidth
        }
        return Int(CGDisplayPixelsWide(displayID))
    }

    private static func nowMs() -> UInt64 {
        return UInt64(Date().timeIntervalSince1970 * 1000.0)
    }
}

// --- Entry Point & Stdin Command Loop ---

// Run strictly as a headless background helper so macOS Dock NEVER spawns
// or bounces a second Tether icon when DesktopStreamHelper accesses AppKit
// (NSPasteboard, NSImage, ScreenCaptureKit, TIS input sources).
private let helperApp: NSApplication = {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    return app
}()

private let controller = DesktopStreamController()

signal(SIGPIPE, SIG_IGN)
signal(SIGTERM, SIG_IGN)
private let sigtermSource: DispatchSourceSignal = {
    let src = DispatchSource.makeSignalSource(signal: SIGTERM, queue: DispatchQueue.global(qos: .userInteractive))
    src.setEventHandler {
        helperLog("received SIGTERM, releasing inputs and exiting cleanly")
        controller.releaseAllInputs()
        _exit(0)
    }
    src.resume()
    return src
}()

helperLog("DesktopStreamHelper booted")
// Wait briefly (350ms) for the viewer's initial CMD_CONFIG so we don't spin up
// and immediately tear down a redundant default stream on every connect.
controller.scheduleFallbackStart()

DispatchQueue.global(qos: .userInitiated).async {
    while true {
        guard let lenData = readExact(fd: STDIN_FILENO, count: 4) else {
            helperLog("stdin EOF, releasing inputs and exiting cleanly")
            controller.releaseAllInputs()
            _exit(0)
        }
        let packetLen = Int(readU32BE(lenData, at: 0))
        if packetLen < 1 || packetLen > 4 * 1024 * 1024 {
            controller.releaseAllInputs()
            _exit(0)
        }
        guard let body = readExact(fd: STDIN_FILENO, count: packetLen) else {
            controller.releaseAllInputs()
            _exit(0)
        }
        let msgType = body[0]
        let payload = body.count > 1 ? body.subdata(in: 1..<body.count) : Data()

        switch msgType {
        case CMD_CONFIG:
            if let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] {
                if let clipSync = obj["clipboardSync"] as? Bool {
                    controller.setClipboardSyncEnabled(clipSync)
                }
                if let micRoute = obj["micRoute"] as? String {
                    controller.setMicRoute(micRoute)
                }
                if obj["preset"] != nil || obj["maxWidth"] != nil || obj["fps"] != nil || obj["bitrateKbps"] != nil || obj["audio"] != nil {
                    controller.startOrReconfigure(
                        preset: obj["preset"] as? String,
                        maxWidth: obj["maxWidth"] as? Int,
                        fps: obj["fps"] as? Int,
                        bitrateKbps: obj["bitrateKbps"] as? Int,
                        audio: obj["audio"] as? Bool
                    )
                }
            }
        case CMD_REQ_KEYFRAME:
            controller.requestKeyframe()
        case CMD_MOUSE:
            controller.handleMouse(payload)
        case CMD_KEY:
            controller.handleKey(payload)
        case CMD_CLIPBOARD:
            controller.handleClipboard(payload)
        case CMD_MIC_AUDIO:
            controller.handleMicAudio(payload)
        default:
            break
        }
    }
}

helperApp.run()
