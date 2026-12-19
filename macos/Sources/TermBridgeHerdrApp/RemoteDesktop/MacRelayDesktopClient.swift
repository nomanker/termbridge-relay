import CoreGraphics
import CryptoKit
import Foundation
import Security

// MARK: - Minimal Wire-Compatible MessagePack + Relay Frame Codec

private enum MacMsgValue {
    case null
    case bool(Bool)
    case int(Int64)
    case string(String)
    case array([MacMsgValue])
    case map([String: MacMsgValue])

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }
}

private enum MacMsgPack {
    static func encode(_ value: MacMsgValue) -> Data {
        var out = Data()
        write(value, to: &out)
        return out
    }

    private static func write(_ value: MacMsgValue, to out: inout Data) {
        switch value {
        case .null:
            out.append(0xC0)
        case .bool(let b):
            out.append(b ? 0xC3 : 0xC2)
        case .int(let n):
            if n >= 0 && n <= 127 {
                out.append(UInt8(n))
            } else if n >= -32 && n < 0 {
                out.append(UInt8(bitPattern: Int8(n)))
            } else {
                out.append(0xD3)
                var big = n.bigEndian
                withUnsafeBytes(of: &big) { out.append(contentsOf: $0) }
            }
        case .string(let s):
            let utf8 = Data(s.utf8)
            let count = utf8.count
            if count <= 31 {
                out.append(0xA0 | UInt8(count))
            } else if count <= 0xFF {
                out.append(0xD9)
                out.append(UInt8(count))
            } else if count <= 0xFFFF {
                out.append(0xDA)
                var big = UInt16(count).bigEndian
                withUnsafeBytes(of: &big) { out.append(contentsOf: $0) }
            } else {
                out.append(0xDB)
                var big = UInt32(count).bigEndian
                withUnsafeBytes(of: &big) { out.append(contentsOf: $0) }
            }
            out.append(utf8)
        case .array(let arr):
            if arr.count <= 15 {
                out.append(0x90 | UInt8(arr.count))
            } else {
                out.append(0xDC)
                var big = UInt16(arr.count).bigEndian
                withUnsafeBytes(of: &big) { out.append(contentsOf: $0) }
            }
            for item in arr { write(item, to: &out) }
        case .map(let dict):
            if dict.count <= 15 {
                out.append(0x80 | UInt8(dict.count))
            } else {
                out.append(0xDE)
                var big = UInt16(dict.count).bigEndian
                withUnsafeBytes(of: &big) { out.append(contentsOf: $0) }
            }
            for (k, v) in dict {
                write(.string(k), to: &out)
                write(v, to: &out)
            }
        }
    }

    static func decode(_ data: Data) -> MacMsgValue? {
        var idx = data.startIndex
        return read(from: data, idx: &idx)
    }

    private static func read(from data: Data, idx: inout Data.Index) -> MacMsgValue? {
        guard idx < data.endIndex else { return nil }
        let b = data[idx]
        idx = data.index(after: idx)

        if b <= 0x7F { return .int(Int64(b)) }
        if b >= 0xE0 { return .int(Int64(Int8(bitPattern: b))) }
        if b >= 0xA0 && b <= 0xBF { return readString(from: data, idx: &idx, len: Int(b & 0x1F)) }
        if b >= 0x90 && b <= 0x9F { return readArray(from: data, idx: &idx, count: Int(b & 0x0F)) }
        if b >= 0x80 && b <= 0x8F { return readMap(from: data, idx: &idx, count: Int(b & 0x0F)) }

        switch b {
        case 0xC0: return .null
        case 0xC2: return .bool(false)
        case 0xC3: return .bool(true)
        case 0xC4:
            guard let n = readUInt8(data, &idx) else { return nil }
            return skipBytes(data, &idx, len: Int(n))
        case 0xC5:
            guard let n = readUInt16(data, &idx) else { return nil }
            return skipBytes(data, &idx, len: Int(n))
        case 0xC6:
            guard let n = readUInt32(data, &idx) else { return nil }
            return skipBytes(data, &idx, len: Int(n))
        case 0xCA:
            return skipBytes(data, &idx, len: 4)
        case 0xCB:
            return skipBytes(data, &idx, len: 8)
        case 0xCC:
            guard let v = readUInt8(data, &idx) else { return nil }
            return .int(Int64(v))
        case 0xCD:
            guard let v = readUInt16(data, &idx) else { return nil }
            return .int(Int64(v))
        case 0xCE:
            guard let v = readUInt32(data, &idx) else { return nil }
            return .int(Int64(v))
        case 0xCF:
            guard let v = readUInt64(data, &idx) else { return nil }
            return .int(Int64(bitPattern: v))
        case 0xD0:
            guard let v = readUInt8(data, &idx) else { return nil }
            return .int(Int64(Int8(bitPattern: v)))
        case 0xD1:
            guard let v = readUInt16(data, &idx) else { return nil }
            return .int(Int64(Int16(bitPattern: v)))
        case 0xD2:
            guard let v = readUInt32(data, &idx) else { return nil }
            return .int(Int64(Int32(bitPattern: v)))
        case 0xD3:
            guard let v = readUInt64(data, &idx) else { return nil }
            return .int(Int64(bitPattern: v))
        case 0xD9:
            guard let n = readUInt8(data, &idx) else { return nil }
            return readString(from: data, idx: &idx, len: Int(n))
        case 0xDA:
            guard let n = readUInt16(data, &idx) else { return nil }
            return readString(from: data, idx: &idx, len: Int(n))
        case 0xDB:
            guard let n = readUInt32(data, &idx) else { return nil }
            return readString(from: data, idx: &idx, len: Int(n))
        case 0xDC:
            guard let n = readUInt16(data, &idx) else { return nil }
            return readArray(from: data, idx: &idx, count: Int(n))
        case 0xDD:
            guard let n = readUInt32(data, &idx) else { return nil }
            return readArray(from: data, idx: &idx, count: Int(n))
        case 0xDE:
            guard let n = readUInt16(data, &idx) else { return nil }
            return readMap(from: data, idx: &idx, count: Int(n))
        case 0xDF:
            guard let n = readUInt32(data, &idx) else { return nil }
            return readMap(from: data, idx: &idx, count: Int(n))
        default:
            return nil
        }
    }

    private static func readUInt8(_ data: Data, _ idx: inout Data.Index) -> UInt8? {
        guard idx < data.endIndex else { return nil }
        let v = data[idx]
        idx = data.index(after: idx)
        return v
    }

    private static func readUInt16(_ data: Data, _ idx: inout Data.Index) -> UInt16? {
        guard data.distance(from: idx, to: data.endIndex) >= 2 else { return nil }
        let b0 = UInt16(data[idx])
        let b1 = UInt16(data[data.index(after: idx)])
        idx = data.index(idx, offsetBy: 2)
        return (b0 << 8) | b1
    }

    private static func readUInt32(_ data: Data, _ idx: inout Data.Index) -> UInt32? {
        guard data.distance(from: idx, to: data.endIndex) >= 4 else { return nil }
        let i0 = idx
        let v = (UInt32(data[i0]) << 24)
            | (UInt32(data[data.index(i0, offsetBy: 1)]) << 16)
            | (UInt32(data[data.index(i0, offsetBy: 2)]) << 8)
            | UInt32(data[data.index(i0, offsetBy: 3)])
        idx = data.index(i0, offsetBy: 4)
        return v
    }

    private static func readUInt64(_ data: Data, _ idx: inout Data.Index) -> UInt64? {
        guard let hi = readUInt32(data, &idx), let lo = readUInt32(data, &idx) else { return nil }
        return (UInt64(hi) << 32) | UInt64(lo)
    }

    private static func skipBytes(_ data: Data, _ idx: inout Data.Index, len: Int) -> MacMsgValue? {
        guard data.distance(from: idx, to: data.endIndex) >= len else { return nil }
        idx = data.index(idx, offsetBy: len)
        return .null
    }

    private static func readString(from data: Data, idx: inout Data.Index, len: Int) -> MacMsgValue? {
        guard data.distance(from: idx, to: data.endIndex) >= len else { return nil }
        let end = data.index(idx, offsetBy: len)
        let str = String(data: data[idx..<end], encoding: .utf8) ?? ""
        idx = end
        return .string(str)
    }

    private static func readArray(from data: Data, idx: inout Data.Index, count: Int) -> MacMsgValue? {
        var arr: [MacMsgValue] = []
        arr.reserveCapacity(min(count, 1024))
        for _ in 0..<count {
            guard let item = read(from: data, idx: &idx) else { return nil }
            arr.append(item)
        }
        return .array(arr)
    }

    private static func readMap(from data: Data, idx: inout Data.Index, count: Int) -> MacMsgValue? {
        var dict: [String: MacMsgValue] = [:]
        dict.reserveCapacity(min(count, 256))
        for _ in 0..<count {
            guard let kVal = read(from: data, idx: &idx),
                  let vVal = read(from: data, idx: &idx) else { return nil }
            if let k = kVal.stringValue {
                dict[k] = vVal
            }
        }
        return .map(dict)
    }
}

private enum MacRelayFrame {
    static let typeControl: UInt8 = 0x00
    static let typeStreamOpen: UInt8 = 0x10
    static let typeStreamData: UInt8 = 0x11
    static let typeStreamClose: UInt8 = 0x12
    static let typeStreamError: UInt8 = 0x13
    static let typeStreamHalfClose: UInt8 = 0x14
    static let typeStreamOpenOk: UInt8 = 0x15

    static func encodeControl(_ map: [String: MacMsgValue]) -> Data {
        var out = Data([typeControl])
        out.append(MacMsgPack.encode(.map(map)))
        return out
    }

    static func encodeStreamOpen(streamId: UInt32, target: String) -> Data {
        var out = Data([typeStreamOpen])
        var big = streamId.bigEndian
        withUnsafeBytes(of: &big) { out.append(contentsOf: $0) }
        out.append(Data(target.utf8))
        return out
    }

    static func encodeStreamData(streamId: UInt32, data: Data) -> Data {
        var out = Data([typeStreamData])
        var big = streamId.bigEndian
        withUnsafeBytes(of: &big) { out.append(contentsOf: $0) }
        out.append(data)
        return out
    }

    static func encodeStreamClose(streamId: UInt32) -> Data {
        var out = Data([typeStreamClose])
        var big = streamId.bigEndian
        withUnsafeBytes(of: &big) { out.append(contentsOf: $0) }
        return out
    }

    static func readUInt32(_ data: Data, offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return (UInt32(data[i]) << 24)
            | (UInt32(data[i + 1]) << 16)
            | (UInt32(data[i + 2]) << 8)
            | UInt32(data[i + 3])
    }
}

// MARK: - H.264 Desktop Protocol & Models

struct MacDesktopHello {
    let width: Int
    let height: Int
    let fps: Int
    let bitrateKbps: Int
    let preset: String
    let accessibility: Bool
    let keyEvents: Bool
    let clipboard: Bool
    let audio: Bool
    let audioSampleRate: Int
    let audioChannels: Int
    let mic: Bool
    let micVirtualDevice: String
    let micRoute: String
}

struct MacDesktopStats {
    let fps: Int
    let kbps: Int
    let avgFrameKb: Double
    let width: Int
    let height: Int
    let accessibility: Bool
}

enum MacMouseAction: UInt8 {
    case move = 0
    case leftDown = 1
    case leftUp = 2
    case rightDown = 3
    case rightUp = 4
    case scroll = 5
    case leftClick = 6
    case rightClick = 7
    case doubleClick = 8
}

enum MacDesktopProtocol {
    static let msgHello: UInt8 = 0x01
    static let msgKeyframe: UInt8 = 0x02
    static let msgDelta: UInt8 = 0x03
    static let msgStatus: UInt8 = 0x04
    static let msgClipboard: UInt8 = 0x05
    static let msgAudio: UInt8 = 0x06
    static let msgCaret: UInt8 = 0x07

    static let cmdConfig: UInt8 = 0x10
    static let cmdRequestKeyframe: UInt8 = 0x11
    static let cmdMouse: UInt8 = 0x12
    static let cmdKey: UInt8 = 0x13
    static let cmdClipboard: UInt8 = 0x14
    static let cmdMicAudio: UInt8 = 0x15

    static let clipboardKindText: UInt8 = 1
    static let clipboardKindImage: UInt8 = 2

    static func encodePacket(type: UInt8, payload: Data = Data()) -> Data {
        let bodyLen = UInt32(1 + payload.count)
        var out = Data(capacity: 5 + payload.count)
        var bigLen = bodyLen.bigEndian
        withUnsafeBytes(of: &bigLen) { out.append(contentsOf: $0) }
        out.append(type)
        out.append(payload)
        return out
    }

    static func encodeConfig(
        preset: String,
        maxWidth: Int,
        fps: Int,
        bitrateKbps: Int,
        clipboardSync: Bool? = nil,
        audio: Bool? = nil
    ) -> Data {
        var obj: [String: Any] = [
            "preset": preset,
            "maxWidth": maxWidth,
            "fps": fps,
            "bitrateKbps": bitrateKbps,
        ]
        if let clipboardSync {
            obj["clipboardSync"] = clipboardSync
        }
        if let audio {
            obj["audio"] = audio
        }
        let payload = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
        return encodePacket(type: cmdConfig, payload: payload)
    }

    static func encodeAudioToggle(_ enabled: Bool) -> Data {
        let payload = (try? JSONSerialization.data(withJSONObject: ["audio": enabled])) ?? Data()
        return encodePacket(type: cmdConfig, payload: payload)
    }

    static func encodeMicRoute(_ route: String) -> Data {
        let payload = (try? JSONSerialization.data(withJSONObject: ["micRoute": route])) ?? Data()
        return encodePacket(type: cmdConfig, payload: payload)
    }

    static func encodeMicAudio(tsMs: UInt64, aac: Data) -> Data {
        var payload = Data(capacity: 8 + aac.count)
        var tsBE = tsMs.bigEndian
        withUnsafeBytes(of: &tsBE) { payload.append(contentsOf: $0) }
        payload.append(aac)
        return encodePacket(type: cmdMicAudio, payload: payload)
    }

    static func encodeClipboardSyncToggle(_ enabled: Bool) -> Data {
        let payload = (try? JSONSerialization.data(withJSONObject: ["clipboardSync": enabled])) ?? Data()
        return encodePacket(type: cmdConfig, payload: payload)
    }

    static func encodeClipboard(kind: UInt8, data: Data) -> Data {
        var payload = Data(capacity: 1 + data.count)
        payload.append(kind)
        payload.append(data)
        return encodePacket(type: cmdClipboard, payload: payload)
    }

    static func encodeRequestKeyframe() -> Data {
        encodePacket(type: cmdRequestKeyframe)
    }

    static func encodeMouse(
        action: MacMouseAction,
        xNorm: Double,
        yNorm: Double,
        buttons: UInt8 = 0,
        scrollDx: Int = 0,
        scrollDy: Int = 0
    ) -> Data {
        let cx = min(1.0, max(0.0, xNorm))
        let cy = min(1.0, max(0.0, yNorm))
        let xi = UInt16((cx * 65535.0).rounded())
        let yi = UInt16((cy * 65535.0).rounded())
        let dx = Int16(min(32000, max(-32000, scrollDx)))
        let dy = Int16(min(32000, max(-32000, scrollDy)))

        var payload = Data(capacity: 10)
        payload.append(action.rawValue)
        var bx = xi.bigEndian
        var by = yi.bigEndian
        var bdx = dx.bigEndian
        var bdy = dy.bigEndian
        withUnsafeBytes(of: &bx) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &by) { payload.append(contentsOf: $0) }
        payload.append(buttons)
        withUnsafeBytes(of: &bdx) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &bdy) { payload.append(contentsOf: $0) }
        return encodePacket(type: cmdMouse, payload: payload)
    }

    static func encodeText(_ text: String) -> Data {
        let payload = (try? JSONSerialization.data(withJSONObject: ["t": "text", "text": text])) ?? Data()
        return encodePacket(type: cmdKey, payload: payload)
    }

    static func encodeKey(_ code: String) -> Data {
        let payload = (try? JSONSerialization.data(withJSONObject: ["t": "key", "key": code])) ?? Data()
        return encodePacket(type: cmdKey, payload: payload)
    }

    static func encodeRawKey(keyCode: UInt16, flagsMask: UInt32) -> Data {
        let obj: [String: Any] = ["t": "raw_key", "keyCode": Int(keyCode), "flags": Int(flagsMask)]
        let payload = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
        return encodePacket(type: cmdKey, payload: payload)
    }

    static func encodeKeyEvent(keyCode: UInt16, down: Bool, flagsMask: UInt32, isFlag: Bool) -> Data {
        let obj: [String: Any] = [
            "t": "key_event",
            "keyCode": Int(keyCode),
            "down": down,
            "flags": Int(flagsMask),
            "isFlag": isFlag,
        ]
        let payload = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
        return encodePacket(type: cmdKey, payload: payload)
    }

    static func encodeReleaseAll() -> Data {
        let payload = (try? JSONSerialization.data(withJSONObject: ["t": "release_all"])) ?? Data()
        return encodePacket(type: cmdKey, payload: payload)
    }

    static func encodeSwitchIME() -> Data {
        let payload = (try? JSONSerialization.data(withJSONObject: ["t": "switch_ime"])) ?? Data()
        return encodePacket(type: cmdKey, payload: payload)
    }

    static func encodeSwitchApp(reverse: Bool) -> Data {
        let payload = (try? JSONSerialization.data(withJSONObject: ["t": "switch_app", "reverse": reverse])) ?? Data()
        return encodePacket(type: cmdKey, payload: payload)
    }

    static func encodeSwitchAppEnd() -> Data {
        let payload = (try? JSONSerialization.data(withJSONObject: ["t": "switch_app_end"])) ?? Data()
        return encodePacket(type: cmdKey, payload: payload)
    }

    static func splitAnnexBNALUs(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        let count = bytes.count
        guard count >= 4 else { return [] }

        var starts: [(offset: Int, codeLen: Int)] = []
        var i = 0
        while i + 2 < count {
            if bytes[i] == 0 && bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 {
                    starts.append((i, 3))
                    i += 3
                    continue
                } else if i + 3 < count && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                    starts.append((i, 4))
                    i += 4
                    continue
                }
            }
            i += 1
        }
        guard !starts.isEmpty else { return [] }

        var nalus: [Data] = []
        nalus.reserveCapacity(starts.count)
        for idx in 0..<starts.count {
            let start = starts[idx].offset + starts[idx].codeLen
            let end = (idx + 1 < starts.count) ? starts[idx + 1].offset : count
            if end > start {
                nalus.append(Data(bytes[start..<end]))
            }
        }
        return nalus
    }
}

// MARK: - TLS Leaf SHA-256 Pinning Delegate

private final class MacPinnedSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    private let expectedPin: String
    private let lock = NSLock()
    private var _lastTrustFailure: String?

    var lastTrustFailure: String? {
        lock.withLock { _lastTrustFailure }
    }

    init(expectedPin: String) {
        self.expectedPin = expectedPin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleChallenge(challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleChallenge(challenge, completionHandler: completionHandler)
    }

    private func handleChallenge(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if expectedPin.isEmpty {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard let chain = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate],
              let leaf = chain.first else {
            lock.withLock { _lastTrustFailure = "无法读取服务端 TLS 证书链" }
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let der = SecCertificateCopyData(leaf) as Data
        let digest = SHA256.hash(data: der)
        let actualPin = digest.map { String(format: "%02x", $0) }.joined()
        if actualPin == expectedPin {
            lock.withLock { _lastTrustFailure = nil }
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
        } else {
            lock.withLock { _lastTrustFailure = "TLS 证书指纹不匹配，请检查设置中的 TLS Pin" }
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

// MARK: - Mac Relay Desktop H.264 Stream Client

final class MacRelayDesktopClient {
    private let config: RelayConfig
    private let initialResolvedURL: String?
    private let hostID: String
    private let initialPreset: (preset: String, maxWidth: Int, fps: Int, bitrateKbps: Int)
    private let initialClipboardSync: Bool
    private let initialAudio: Bool

    private let onHello: (MacDesktopHello) -> Void
    private let onFrame: (_ isKey: Bool, _ tsMs: UInt64, _ annexB: Data) -> Void
    private let onStats: (MacDesktopStats) -> Void
    private let onClipboard: (_ kind: UInt8, _ data: Data) -> Void
    private let onAudio: (_ tsMs: UInt64, _ aac: Data) -> Void
    private let onCaret: (_ rectNorm: CGRect?) -> Void
    private let onPermissionRequired: (_ message: String, _ accessibility: Bool) -> Void
    private let onError: (String) -> Void
    private let onClose: (String) -> Void

    private enum SendQueueItem {
        case normal(Data)
        case mouseMove(Data)
        case mouseScroll(xNorm: Double, yNorm: Double, dx: Int, dy: Int, frame: Data)

        var frameData: Data {
            switch self {
            case .normal(let d), .mouseMove(let d): return d
            case .mouseScroll(_, _, _, _, let d): return d
            }
        }
    }

    private let streamId: UInt32 = 1
    private let instanceId = UUID().uuidString
    private let lock = NSLock()
    private let maxPacketBytes = 4 * 1024 * 1024

    private var session: URLSession?
    private var sessionDelegate: MacPinnedSessionDelegate?
    private var wsTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var sendQueue: [SendQueueItem] = []
    private var isSending = false
    private var didSendStreamOpen = false
    private var streamOpened = false
    private var closed = false
    private var rxBuf = Data()

    init(
        config: RelayConfig,
        resolvedRelayURL: String?,
        hostID: String,
        initialPreset: (preset: String, maxWidth: Int, fps: Int, bitrateKbps: Int),
        initialClipboardSync: Bool = true,
        initialAudio: Bool = true,
        onHello: @escaping (MacDesktopHello) -> Void,
        onFrame: @escaping (_ isKey: Bool, _ tsMs: UInt64, _ annexB: Data) -> Void,
        onStats: @escaping (MacDesktopStats) -> Void,
        onClipboard: @escaping (_ kind: UInt8, _ data: Data) -> Void = { _, _ in },
        onAudio: @escaping (_ tsMs: UInt64, _ aac: Data) -> Void = { _, _ in },
        onCaret: @escaping (_ rectNorm: CGRect?) -> Void = { _ in },
        onPermissionRequired: @escaping (_ message: String, _ accessibility: Bool) -> Void,
        onError: @escaping (String) -> Void,
        onClose: @escaping (String) -> Void
    ) {
        self.config = config
        self.initialResolvedURL = resolvedRelayURL
        self.hostID = hostID
        self.initialPreset = initialPreset
        self.initialClipboardSync = initialClipboardSync
        self.initialAudio = initialAudio
        self.onHello = onHello
        self.onFrame = onFrame
        self.onStats = onStats
        self.onClipboard = onClipboard
        self.onAudio = onAudio
        self.onCaret = onCaret
        self.onPermissionRequired = onPermissionRequired
        self.onError = onError
        self.onClose = onClose
    }

    func connect() {
        Task { [weak self] in
            await self?.startSocket()
        }
    }

    func close(reason: String = "closed") {
        let resources: (URLSessionWebSocketTask?, URLSession?, Task<Void, Never>?, Task<Void, Never>?, Bool) = lock.withLock {
            if closed { return (nil, nil, nil, nil, false) }
            closed = true
            streamOpened = false
            sendQueue.removeAll()
            rxBuf.removeAll(keepingCapacity: false)
            let res = (wsTask, session, receiveTask, pingTask, true)
            wsTask = nil
            session = nil
            sessionDelegate = nil
            receiveTask = nil
            pingTask = nil
            return res
        }
        guard resources.4 else { return }
        resources.3?.cancel()
        resources.2?.cancel()
        if let ws = resources.0 {
            ws.send(.data(MacRelayFrame.encodeStreamClose(streamId: streamId))) { _ in }
            ws.cancel(with: .normalClosure, reason: nil)
        }
        resources.1?.invalidateAndCancel()
        onClose(reason)
    }

    func sendConfig(
        preset: String,
        maxWidth: Int,
        fps: Int,
        bitrateKbps: Int,
        clipboardSync: Bool? = nil,
        audio: Bool? = nil
    ) {
        sendPacket(MacDesktopProtocol.encodeConfig(
            preset: preset,
            maxWidth: maxWidth,
            fps: fps,
            bitrateKbps: bitrateKbps,
            clipboardSync: clipboardSync,
            audio: audio
        ))
    }

    func sendAudioEnabled(_ enabled: Bool) {
        sendPacket(MacDesktopProtocol.encodeAudioToggle(enabled))
    }

    func sendMicRoute(_ route: String) {
        sendPacket(MacDesktopProtocol.encodeMicRoute(route))
    }

    func sendMicAudio(tsMs: UInt64, aac: Data) {
        guard !aac.isEmpty else { return }
        let pkt = MacDesktopProtocol.encodeMicAudio(tsMs: tsMs, aac: aac)
        let frame = MacRelayFrame.encodeStreamData(streamId: streamId, data: pkt)
        let startWs: URLSessionWebSocketTask? = lock.withLock {
            guard !closed, streamOpened, let ws = wsTask else { return nil }
            // Drop stale mic frames if network is congested so voice never lags behind
            if sendQueue.count >= 28 { return nil }
            sendQueue.append(.normal(frame))
            if isSending { return nil }
            isSending = true
            return ws
        }
        if let ws = startWs {
            drainSendQueue(ws: ws)
        }
    }

    func sendClipboardSyncEnabled(_ enabled: Bool) {
        sendPacket(MacDesktopProtocol.encodeClipboardSyncToggle(enabled))
    }

    func sendClipboard(kind: UInt8, data: Data) {
        guard !data.isEmpty else { return }
        sendPacket(MacDesktopProtocol.encodeClipboard(kind: kind, data: data))
    }

    func sendRequestKeyframe() {
        sendPacket(MacDesktopProtocol.encodeRequestKeyframe())
    }

    func sendMouse(
        action: MacMouseAction,
        xNorm: Double,
        yNorm: Double,
        buttons: UInt8 = 0,
        scrollDx: Int = 0,
        scrollDy: Int = 0
    ) {
        let pkt = MacDesktopProtocol.encodeMouse(
            action: action,
            xNorm: xNorm,
            yNorm: yNorm,
            buttons: buttons,
            scrollDx: scrollDx,
            scrollDy: scrollDy
        )
        if action == .move {
            let frame = MacRelayFrame.encodeStreamData(streamId: streamId, data: pkt)
            let startWs: URLSessionWebSocketTask? = lock.withLock {
                guard !closed, streamOpened, let ws = wsTask else { return nil }
                if case .mouseMove = sendQueue.last {
                    sendQueue[sendQueue.count - 1] = .mouseMove(frame)
                } else {
                    sendQueue.append(.mouseMove(frame))
                }
                if isSending { return nil }
                isSending = true
                return ws
            }
            if let ws = startWs {
                drainSendQueue(ws: ws)
            }
            return
        }
        if action == .scroll {
            let startWs: URLSessionWebSocketTask? = lock.withLock {
                guard !closed, streamOpened, let ws = wsTask else { return nil }
                if case .mouseScroll(_, _, let prevDx, let prevDy, _) = sendQueue.last {
                    let mergedDx = max(-32000, min(32000, prevDx + scrollDx))
                    let mergedDy = max(-32000, min(32000, prevDy + scrollDy))
                    let mergedPkt = MacDesktopProtocol.encodeMouse(
                        action: .scroll,
                        xNorm: xNorm,
                        yNorm: yNorm,
                        buttons: 0,
                        scrollDx: mergedDx,
                        scrollDy: mergedDy
                    )
                    let mergedFrame = MacRelayFrame.encodeStreamData(streamId: streamId, data: mergedPkt)
                    sendQueue[sendQueue.count - 1] = .mouseScroll(
                        xNorm: xNorm,
                        yNorm: yNorm,
                        dx: mergedDx,
                        dy: mergedDy,
                        frame: mergedFrame
                    )
                } else {
                    let frame = MacRelayFrame.encodeStreamData(streamId: streamId, data: pkt)
                    sendQueue.append(.mouseScroll(
                        xNorm: xNorm,
                        yNorm: yNorm,
                        dx: scrollDx,
                        dy: scrollDy,
                        frame: frame
                    ))
                }
                if isSending { return nil }
                isSending = true
                return ws
            }
            if let ws = startWs {
                drainSendQueue(ws: ws)
            }
            return
        }
        sendPacket(pkt)
    }

    func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        sendPacket(MacDesktopProtocol.encodeText(text))
    }

    func sendKey(_ code: String) {
        guard !code.isEmpty else { return }
        sendPacket(MacDesktopProtocol.encodeKey(code))
    }

    func sendRawKey(keyCode: UInt16, flagsMask: UInt32) {
        sendPacket(MacDesktopProtocol.encodeRawKey(keyCode: keyCode, flagsMask: flagsMask))
    }

    func sendKeyEvent(keyCode: UInt16, down: Bool, flagsMask: UInt32, isFlag: Bool) {
        sendPacket(MacDesktopProtocol.encodeKeyEvent(keyCode: keyCode, down: down, flagsMask: flagsMask, isFlag: isFlag))
    }

    func sendReleaseAll() {
        sendPacket(MacDesktopProtocol.encodeReleaseAll())
    }

    func sendSwitchIME() {
        sendPacket(MacDesktopProtocol.encodeSwitchIME())
    }

    func sendSwitchApp(reverse: Bool) {
        sendPacket(MacDesktopProtocol.encodeSwitchApp(reverse: reverse))
    }

    func sendSwitchAppEnd() {
        sendPacket(MacDesktopProtocol.encodeSwitchAppEnd())
    }

    private func sendPacket(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        let chunkSize = 65_536
        var frames: [Data] = []
        var offset = 0
        while offset < bytes.count {
            let end = min(bytes.count, offset + chunkSize)
            frames.append(MacRelayFrame.encodeStreamData(streamId: streamId, data: Data(bytes[offset..<end])))
            offset = end
        }

        let startWs: URLSessionWebSocketTask? = lock.withLock {
            guard !closed, streamOpened, let ws = wsTask else { return nil }
            sendQueue.append(contentsOf: frames.map { .normal($0) })
            if isSending { return nil }
            isSending = true
            return ws
        }
        if let ws = startWs {
            drainSendQueue(ws: ws)
        }
    }

    private func drainSendQueue(ws: URLSessionWebSocketTask) {
        let next: Data? = lock.withLock {
            if closed || sendQueue.isEmpty {
                isSending = false
                return nil
            }
            return sendQueue.removeFirst().frameData
        }
        guard let frame = next else { return }
        ws.send(.data(frame)) { [weak self] err in
            guard let self else { return }
            if let err {
                self.failAndClose("发送失败: \(err.localizedDescription)")
                return
            }
            self.drainSendQueue(ws: ws)
        }
    }

    private func startSocket() async {
        do {
            let resolvedURLString: String
            if let existing = initialResolvedURL, !existing.isEmpty {
                resolvedURLString = existing
            } else if config.usesDynamicDiscovery {
                resolvedURLString = try await SettingsStore.testDiscovery(
                    discoveryURL: config.discoveryURL,
                    token: config.discoveryToken,
                    template: config.effectiveRelayTemplate
                )
            } else {
                resolvedURLString = config.effectiveRelayTemplate
            }

            if isClosed() { return }
            guard let url = URL(string: resolvedURLString) else {
                failAndClose("无效的 Relay 地址")
                return
            }

            var req = URLRequest(url: url)
            req.timeoutInterval = 12
            if url.path.range(of: #"^/r/[a-fA-F0-9]{64}$"#, options: .regularExpression) != nil {
                req.setValue(config.secret.trimmingCharacters(in: .whitespacesAndNewlines), forHTTPHeaderField: "X-Termbridge-Room-Key")
            }

            let delegate = MacPinnedSessionDelegate(expectedPin: config.normalizedPin)
            let cfg = URLSessionConfiguration.ephemeral
            cfg.waitsForConnectivity = false
            let urlSession = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
            let ws = urlSession.webSocketTask(with: req)
            ws.maximumMessageSize = 16 * 1024 * 1024

            let aborted: Bool = lock.withLock {
                if closed { return true }
                session = urlSession
                sessionDelegate = delegate
                wsTask = ws
                return false
            }
            if aborted {
                ws.cancel(with: .normalClosure, reason: nil)
                urlSession.invalidateAndCancel()
                return
            }

            ws.resume()

            let pTask = Task<Void, Never> {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 25_000_000_000)
                    if Task.isCancelled { break }
                    ws.sendPing { _ in }
                }
            }
            let rTask = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.receiveLoop(ws: ws)
            }
            lock.withLock {
                pingTask = pTask
                receiveTask = rTask
            }
        } catch {
            failAndClose(error.localizedDescription)
        }
    }

    private func receiveLoop(ws: URLSessionWebSocketTask) async {
        while !Task.isCancelled && !isClosed() {
            do {
                let message = try await ws.receive()
                if case .data(let data) = message {
                    await handleRelayFrame(ws: ws, data: data)
                }
            } catch {
                if !isClosed() {
                    let trustReason = lock.withLock { sessionDelegate?.lastTrustFailure }
                    if let trustReason {
                        failAndClose(trustReason)
                    } else {
                        let nsErr = error as NSError
                        if nsErr.domain == NSURLErrorDomain,
                           (nsErr.code == NSURLErrorSecureConnectionFailed || nsErr.code == NSURLErrorServerCertificateUntrusted),
                           config.normalizedPin.isEmpty {
                            failAndClose("SSL 连接失败：\(error.localizedDescription)（若使用自签名证书，请在设置中填写 TLS Pin）")
                        } else {
                            failAndClose("连接断开: \(error.localizedDescription)")
                        }
                    }
                }
                return
            }
        }
    }

    private func handleRelayFrame(ws: URLSessionWebSocketTask, data: Data) async {
        guard let first = data.first else { return }
        switch first {
        case MacRelayFrame.typeControl:
            guard case .map(let msg)? = MacMsgPack.decode(Data(data.dropFirst())) else { return }
            switch msg["t"]?.stringValue {
            case "auth_challenge":
                let nonce = msg["nonce"]?.stringValue ?? ""
                let required = msg["required"]?.boolValue ?? true
                if required && !nonce.isEmpty {
                    let key = SymmetricKey(data: Data(config.secret.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
                    let authCode = HMAC<SHA256>.authenticationCode(for: Data(nonce.utf8), using: key)
                    let mac = authCode.map { String(format: "%02x", $0) }.joined()
                    try? await ws.send(.data(MacRelayFrame.encodeControl([
                        "t": .string("auth_response"),
                        "mac": .string(mac),
                    ])))
                }
                let hello = MacRelayFrame.encodeControl([
                    "t": .string("hello"),
                    "role": .string("client"),
                    "hostId": .string(hostID),
                    "name": .string("macOS Desktop"),
                    "wantsHosts": .bool(false),
                    "wantsTopology": .bool(false),
                    "clientInstanceId": .string(instanceId),
                ])
                try? await ws.send(.data(hello))
                let shouldOpen: Bool = lock.withLock {
                    if didSendStreamOpen { return false }
                    didSendStreamOpen = true
                    return true
                }
                if shouldOpen {
                    try? await ws.send(.data(MacRelayFrame.encodeStreamOpen(streamId: streamId, target: "desktop")))
                }

            case "host_list_result":
                let shouldOpen: Bool = lock.withLock {
                    if didSendStreamOpen { return false }
                    didSendStreamOpen = true
                    return true
                }
                if shouldOpen {
                    try? await ws.send(.data(MacRelayFrame.encodeStreamOpen(streamId: streamId, target: "desktop")))
                }

            case "error":
                let detail = msg["message"]?.stringValue ?? msg["code"]?.stringValue ?? "Relay 错误"
                failAndClose(detail)

            default:
                break
            }

        case MacRelayFrame.typeStreamOpenOk:
            guard data.count >= 5, MacRelayFrame.readUInt32(data, offset: 1) == streamId else { return }
            lock.withLock { streamOpened = true }
            sendConfig(
                preset: initialPreset.preset,
                maxWidth: initialPreset.maxWidth,
                fps: initialPreset.fps,
                bitrateKbps: initialPreset.bitrateKbps,
                clipboardSync: initialClipboardSync,
                audio: initialAudio
            )

        case MacRelayFrame.typeStreamData:
            guard data.count >= 5, MacRelayFrame.readUInt32(data, offset: 1) == streamId else { return }
            handleStreamBytes(Data(data.dropFirst(5)))

        case MacRelayFrame.typeStreamError:
            guard data.count >= 5, MacRelayFrame.readUInt32(data, offset: 1) == streamId else { return }
            let reason = String(data: Data(data.dropFirst(5)), encoding: .utf8) ?? "远端桌面通道错误"
            let friendly = reason.lowercased().contains("unsupported tunnel target")
                ? "远端 Mac 端版本较旧，请先将远端 Mac 升级至 v0.11.0+ 以支持硬件 H.264 远程桌面"
                : reason
            failAndClose(friendly)

        case MacRelayFrame.typeStreamClose, MacRelayFrame.typeStreamHalfClose:
            guard data.count >= 5, MacRelayFrame.readUInt32(data, offset: 1) == streamId else { return }
            close(reason: "远端关闭了桌面会话")

        default:
            break
        }
    }

    private func handleStreamBytes(_ chunk: Data) {
        let packets: [(UInt8, Data)]? = lock.withLock {
            rxBuf.append(chunk)
            var out: [(UInt8, Data)] = []
            var offset = 0
            let total = rxBuf.count
            while total - offset >= 4 {
                let pktLen = Int(MacRelayFrame.readUInt32(rxBuf, offset: offset))
                guard pktLen >= 1 && pktLen <= maxPacketBytes else {
                    rxBuf.removeAll(keepingCapacity: false)
                    return nil
                }
                guard total - offset >= 4 + pktLen else { break }
                let typeIdx = rxBuf.startIndex + offset + 4
                let pType = rxBuf[typeIdx]
                let pStart = typeIdx + 1
                let pEnd = rxBuf.startIndex + offset + 4 + pktLen
                let payload = pEnd > pStart ? Data(rxBuf[pStart..<pEnd]) : Data()
                out.append((pType, payload))
                offset += 4 + pktLen
            }
            if offset > 0 {
                if offset >= total {
                    rxBuf.removeAll(keepingCapacity: true)
                } else {
                    rxBuf = Data(rxBuf[(rxBuf.startIndex + offset)...])
                }
            }
            return out
        }

        guard let packets else {
            failAndClose("H.264 视频流帧头异常")
            return
        }

        for (type, payload) in packets {
            switch type {
            case MacDesktopProtocol.msgHello:
                if let j = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] {
                    let w = (j["width"] as? NSNumber)?.intValue ?? 1280
                    let h = (j["height"] as? NSNumber)?.intValue ?? 800
                    let hello = MacDesktopHello(
                        width: w,
                        height: h,
                        fps: (j["fps"] as? NSNumber)?.intValue ?? 30,
                        bitrateKbps: (j["bitrateKbps"] as? NSNumber)?.intValue ?? 1000,
                        preset: (j["preset"] as? String) ?? "hd",
                        accessibility: (j["accessibility"] as? Bool) ?? true,
                        keyEvents: (j["keyEvents"] as? Bool) ?? false,
                        clipboard: (j["clipboard"] as? Bool) ?? false,
                        audio: (j["audio"] as? Bool) ?? false,
                        audioSampleRate: (j["audioSampleRate"] as? NSNumber)?.intValue ?? 48_000,
                        audioChannels: (j["audioChannels"] as? NSNumber)?.intValue ?? 1,
                        mic: (j["mic"] as? Bool) ?? false,
                        micVirtualDevice: (j["micVirtualDevice"] as? String) ?? "",
                        micRoute: (j["micRoute"] as? String) ?? "speaker"
                    )
                    onHello(hello)
                }

            case MacDesktopProtocol.msgClipboard:
                guard payload.count >= 2 else { continue }
                let kind = payload[payload.startIndex]
                let body = Data(payload.dropFirst())
                if !body.isEmpty {
                    onClipboard(kind, body)
                }

            case MacDesktopProtocol.msgAudio:
                guard payload.count > 8 else { continue }
                var tsBig: UInt64 = 0
                _ = withUnsafeMutableBytes(of: &tsBig) { dst in
                    payload.copyBytes(to: dst, from: payload.startIndex..<payload.index(payload.startIndex, offsetBy: 8))
                }
                let tsMs = UInt64(bigEndian: tsBig)
                let aac = Data(payload.dropFirst(8))
                if !aac.isEmpty {
                    onAudio(tsMs, aac)
                }

            case MacDesktopProtocol.msgCaret:
                guard payload.count >= 9 else { continue }
                let s = payload.startIndex
                let valid = payload[s] != 0
                if !valid {
                    onCaret(nil)
                } else {
                    let x = (UInt16(payload[s + 1]) << 8) | UInt16(payload[s + 2])
                    let y = (UInt16(payload[s + 3]) << 8) | UInt16(payload[s + 4])
                    let w = (UInt16(payload[s + 5]) << 8) | UInt16(payload[s + 6])
                    let h = (UInt16(payload[s + 7]) << 8) | UInt16(payload[s + 8])
                    let rect = CGRect(
                        x: Double(x) / 65535.0,
                        y: Double(y) / 65535.0,
                        width: Double(w) / 65535.0,
                        height: Double(h) / 65535.0
                    )
                    onCaret(rect)
                }

            case MacDesktopProtocol.msgKeyframe, MacDesktopProtocol.msgDelta:
                guard payload.count > 8 else { continue }
                var tsBig: UInt64 = 0
                _ = withUnsafeMutableBytes(of: &tsBig) { dst in
                    payload.copyBytes(to: dst, from: payload.startIndex..<payload.index(payload.startIndex, offsetBy: 8))
                }
                let tsMs = UInt64(bigEndian: tsBig)
                let annexB = Data(payload.dropFirst(8))
                onFrame(type == MacDesktopProtocol.msgKeyframe, tsMs, annexB)

            case MacDesktopProtocol.msgStatus:
                guard let j = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
                      let kind = j["t"] as? String else { continue }
                switch kind {
                case "stats":
                    let st = MacDesktopStats(
                        fps: (j["fps"] as? NSNumber)?.intValue ?? 0,
                        kbps: (j["kbps"] as? NSNumber)?.intValue ?? 0,
                        avgFrameKb: (j["avgFrameKb"] as? NSNumber)?.doubleValue ?? 0,
                        width: (j["w"] as? NSNumber)?.intValue ?? 0,
                        height: (j["h"] as? NSNumber)?.intValue ?? 0,
                        accessibility: (j["accessibility"] as? Bool) ?? true
                    )
                    onStats(st)
                case "permission_required":
                    let msg = (j["message"] as? String) ?? "请在远端 Mac 开启屏幕录制权限"
                    let ax = (j["accessibility"] as? Bool) ?? true
                    onPermissionRequired(msg, ax)
                case "error":
                    let msg = (j["message"] as? String) ?? "远端桌面推流错误"
                    onError(msg)
                default:
                    break
                }

            default:
                break
            }
        }
    }

    private func isClosed() -> Bool {
        lock.withLock { closed }
    }

    private func failAndClose(_ msg: String) {
        onError(msg)
        close(reason: msg)
    }
}
