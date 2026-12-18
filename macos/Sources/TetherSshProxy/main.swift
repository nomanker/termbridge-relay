import CryptoKit
import Darwin
import Foundation
import Security

// MARK: - TetherSshProxy
//
// Ultra-lightweight (<15ms startup) native OpenSSH ProxyCommand helper that tunnels
// raw SSH bytes (`stdin` <-> `stdout`) over Tether's encrypted WebSocket Relay to a
// remote Mac's `HostBridge` `"ssh"` stream (`127.0.0.1:22`).
//
// Reads active Relay credentials directly from Tether's UserDefaults (`dev.termbridge.herdr-menu`)
// so NO secrets, room URLs, or TLS pins ever need to be written into `~/.ssh/config`.
//
// Usage in ~/.ssh/config:
//   ProxyCommand "/Applications/TermBridge Herdr.app/Contents/MacOS/TetherSshProxy" --host <hostID> [--profile <profileID>]

private func errPrint(_ message: String) {
    let line = "[TetherSshProxy] \(message)\n"
    if let data = line.data(using: .utf8) {
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                _ = Darwin.write(STDERR_FILENO, base, raw.count)
            }
        }
    }
}

private func writeAllStdout(_ data: Data) -> Bool {
    guard !data.isEmpty else { return true }
    return data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return true }
        var written = 0
        while written < raw.count {
            let n = Darwin.write(STDOUT_FILENO, base.advanced(by: written), raw.count - written)
            if n > 0 {
                written += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }
}

// MARK: - Minimal Relay Config Loader (mirrors SettingsStore without AppKit/SwiftUI)

private struct StoredRelayConfig: Codable {
    var id: String?
    var profileName: String?
    var relayURL: String
    var discoveryURL: String?
    var discoveryToken: String?
    var secret: String
    var tlsPin: String?
    var hostID: String?

    var normalizedPin: String {
        var s = (tlsPin ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("sha256:") {
            s = String(s.dropFirst("sha256:".count))
        } else if s.hasPrefix("sha-256:") {
            s = String(s.dropFirst("sha-256:".count))
        }
        return s.replacingOccurrences(of: ":", with: "")
    }

    var effectiveRelayTemplate: String {
        let trimmed = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        if trimmed.hasPrefix("ws://") || trimmed.hasPrefix("wss://") { return trimmed }
        if trimmed.hasPrefix("https://") { return "wss://" + trimmed.dropFirst("https://".count) }
        if trimmed.hasPrefix("http://") { return "ws://" + trimmed.dropFirst("http://".count) }
        return "wss://" + trimmed
    }

    var usesDynamicDiscovery: Bool {
        !(discoveryURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

private struct StoredProfileStore: Codable {
    var profiles: [StoredRelayConfig]
    var activeProfileID: String
}

private func readTetherDefaultsData(forKey key: String) -> Data? {
    let domain = "dev.termbridge.herdr-menu" as CFString
    if let val = CFPreferencesCopyAppValue(key as CFString, domain) as? Data {
        return val
    }
    if let d = UserDefaults.standard.data(forKey: key) {
        return d
    }
    return UserDefaults(suiteName: "dev.termbridge.herdr-menu")?.data(forKey: key)
}

private func loadRelayConfig(profileID: String?) -> StoredRelayConfig? {
    let env = ProcessInfo.processInfo.environment
    if let envURL = env["TB_RELAY_URL"], !envURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return StoredRelayConfig(
            id: "env",
            profileName: "env",
            relayURL: envURL,
            discoveryURL: env["TB_DISCOVERY_URL"],
            discoveryToken: env["TB_DISCOVERY_TOKEN"],
            secret: env["TB_SECRET"] ?? "",
            tlsPin: env["TB_TLS_PIN"],
            hostID: nil
        )
    }

    if let data = readTetherDefaultsData(forKey: "termbridge_herdr_store_v2"),
       let store = try? JSONDecoder().decode(StoredProfileStore.self, from: data),
       !store.profiles.isEmpty {
        if let pid = profileID, !pid.isEmpty,
           let matched = store.profiles.first(where: { $0.id == pid }) {
            return matched
        }
        if let active = store.profiles.first(where: { $0.id == store.activeProfileID }) {
            return active
        }
        return store.profiles.first
    }
    if let data = readTetherDefaultsData(forKey: "termbridge_herdr_config_v1"),
       let legacy = try? JSONDecoder().decode(StoredRelayConfig.self, from: data) {
        return legacy
    }
    return nil
}

private func resolveDiscoveryURL(discoveryURL: String, token: String, template: String) async throws -> String {
    let trimmedURL = discoveryURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmedURL),
          let scheme = url.scheme?.lowercased(),
          scheme == "http" || scheme == "https" else {
        throw NSError(domain: "TetherSshProxy", code: 10, userInfo: [NSLocalizedDescriptionKey: "无效的动态发现地址"])
    }
    var req = URLRequest(url: url)
    req.timeoutInterval = 8
    req.setValue("application/json, text/plain", forHTTPHeaderField: "Accept")
    let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
    if !cleanToken.isEmpty {
        req.setValue("Bearer \(cleanToken)", forHTTPHeaderField: "Authorization")
    }
    let (data, resp) = try await URLSession.shared.data(for: req)
    guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        throw NSError(domain: "TetherSshProxy", code: code, userInfo: [NSLocalizedDescriptionKey: "动态发现接口返回 HTTP \(code)"])
    }
    let body = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    var extracted: String?
    var portHint: Int?

    if let bodyData = body.data(using: .utf8),
       let obj = try? JSONSerialization.jsonObject(with: bodyData) {
        if let s = obj as? String {
            extracted = s.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let dict = obj as? [String: Any] {
            var dicts: [[String: Any]] = [dict]
            for nested in ["data", "result", "device"] {
                if let sub = dict[nested] as? [String: Any] { dicts.append(sub) }
            }
            for d in dicts where portHint == nil {
                if let p = d["port"] as? Int, (1...65535).contains(p) {
                    portHint = p
                } else if let ps = d["port"] as? String, let p = Int(ps.trimmingCharacters(in: .whitespaces)), (1...65535).contains(p) {
                    portHint = p
                }
            }
            for d in dicts where extracted == nil {
                for k in ["relay_url", "relayUrl", "relay", "ws_url", "wsUrl", "url"] {
                    if let v = d[k] as? String {
                        let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                        if t.lowercased().hasPrefix("ws://") || t.lowercased().hasPrefix("wss://") {
                            extracted = t
                            break
                        }
                    }
                }
            }
            for d in dicts where extracted == nil {
                for k in ["ip", "host", "address", "ipv4", "public_ip", "private_ip", "lan_ip", "endpoint", "value"] {
                    if let v = d[k] as? String {
                        let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !t.isEmpty {
                            extracted = t
                            break
                        }
                    }
                }
            }
        }
    } else {
        let tokens = body.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;")))
        extracted = tokens.first(where: { !$0.isEmpty })
    }

    guard let value = extracted, !value.isEmpty else {
        throw NSError(domain: "TetherSshProxy", code: 13, userInfo: [NSLocalizedDescriptionKey: "动态发现响应中未找到 IP/Relay 地址"])
    }
    if value.lowercased().hasPrefix("ws://") || value.lowercased().hasPrefix("wss://") {
        return value
    }
    let formattedHost = (value.contains(":") && !value.hasPrefix("[")) ? "[\(value)]" : value
    let cleanTemplate = template.trimmingCharacters(in: .whitespacesAndNewlines)
    if cleanTemplate.isEmpty {
        return "wss://\(formattedHost):\(portHint ?? 8001)"
    }
    if cleanTemplate.range(of: #"\{(ip|host)\}"#, options: [.regularExpression, .caseInsensitive]) != nil {
        var res = cleanTemplate.replacingOccurrences(of: #"\{(ip|host)\}"#, with: formattedHost, options: [.regularExpression, .caseInsensitive])
        if let p = portHint {
            res = res.replacingOccurrences(of: #"\{port\}"#, with: "\(p)", options: [.regularExpression, .caseInsensitive])
        }
        return res
    }
    if var comps = URLComponents(string: cleanTemplate) {
        comps.host = value.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if comps.port == nil, let p = portHint { comps.port = p }
        if let s = comps.string { return s }
    }
    return "wss://\(formattedHost):\(portHint ?? 8001)"
}

// MARK: - Minimal Wire-Compatible MessagePack + Relay Frame Codec

private enum MsgVal {
    case null
    case bool(Bool)
    case int(Int64)
    case string(String)
    case array([MsgVal])
    case map([String: MsgVal])

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }
}

private enum MsgPack {
    static func encode(_ value: MsgVal) -> Data {
        var out = Data()
        write(value, to: &out)
        return out
    }

    private static func write(_ value: MsgVal, to out: inout Data) {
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

    static func decode(_ data: Data) -> MsgVal? {
        var idx = data.startIndex
        return read(from: data, idx: &idx)
    }

    private static func read(from data: Data, idx: inout Data.Index) -> MsgVal? {
        guard idx < data.endIndex else { return nil }
        let b = data[idx]
        idx = data.index(after: idx)

        if b <= 0x7F { return .int(Int64(b)) }
        if b >= 0xE0 { return .int(Int64(Int8(bitPattern: b))) }
        if b >= 0xA0 && b <= 0xBF { return readString(data, &idx, Int(b & 0x1F)) }
        if b >= 0x90 && b <= 0x9F { return readArray(data, &idx, Int(b & 0x0F)) }
        if b >= 0x80 && b <= 0x8F { return readMap(data, &idx, Int(b & 0x0F)) }

        switch b {
        case 0xC0: return .null
        case 0xC2: return .bool(false)
        case 0xC3: return .bool(true)
        case 0xC4:
            guard let n = readU8(data, &idx) else { return nil }
            return skip(data, &idx, Int(n))
        case 0xC5:
            guard let n = readU16(data, &idx) else { return nil }
            return skip(data, &idx, Int(n))
        case 0xC6:
            guard let n = readU32(data, &idx) else { return nil }
            return skip(data, &idx, Int(n))
        case 0xCA: return skip(data, &idx, 4)
        case 0xCB: return skip(data, &idx, 8)
        case 0xCC:
            guard let v = readU8(data, &idx) else { return nil }
            return .int(Int64(v))
        case 0xCD:
            guard let v = readU16(data, &idx) else { return nil }
            return .int(Int64(v))
        case 0xCE:
            guard let v = readU32(data, &idx) else { return nil }
            return .int(Int64(v))
        case 0xCF:
            guard let hi = readU32(data, &idx), let lo = readU32(data, &idx) else { return nil }
            return .int(Int64(bitPattern: (UInt64(hi) << 32) | UInt64(lo)))
        case 0xD0:
            guard let v = readU8(data, &idx) else { return nil }
            return .int(Int64(Int8(bitPattern: v)))
        case 0xD1:
            guard let v = readU16(data, &idx) else { return nil }
            return .int(Int64(Int16(bitPattern: v)))
        case 0xD2:
            guard let v = readU32(data, &idx) else { return nil }
            return .int(Int64(Int32(bitPattern: v)))
        case 0xD3:
            guard let hi = readU32(data, &idx), let lo = readU32(data, &idx) else { return nil }
            return .int(Int64(bitPattern: (UInt64(hi) << 32) | UInt64(lo)))
        case 0xD9:
            guard let n = readU8(data, &idx) else { return nil }
            return readString(data, &idx, Int(n))
        case 0xDA:
            guard let n = readU16(data, &idx) else { return nil }
            return readString(data, &idx, Int(n))
        case 0xDB:
            guard let n = readU32(data, &idx) else { return nil }
            return readString(data, &idx, Int(n))
        case 0xDC:
            guard let n = readU16(data, &idx) else { return nil }
            return readArray(data, &idx, Int(n))
        case 0xDD:
            guard let n = readU32(data, &idx) else { return nil }
            return readArray(data, &idx, Int(n))
        case 0xDE:
            guard let n = readU16(data, &idx) else { return nil }
            return readMap(data, &idx, Int(n))
        case 0xDF:
            guard let n = readU32(data, &idx) else { return nil }
            return readMap(data, &idx, Int(n))
        default:
            return nil
        }
    }

    private static func readU8(_ data: Data, _ idx: inout Data.Index) -> UInt8? {
        guard idx < data.endIndex else { return nil }
        let v = data[idx]
        idx = data.index(after: idx)
        return v
    }

    private static func readU16(_ data: Data, _ idx: inout Data.Index) -> UInt16? {
        guard data.distance(from: idx, to: data.endIndex) >= 2 else { return nil }
        let b0 = UInt16(data[idx])
        let b1 = UInt16(data[data.index(after: idx)])
        idx = data.index(idx, offsetBy: 2)
        return (b0 << 8) | b1
    }

    private static func readU32(_ data: Data, _ idx: inout Data.Index) -> UInt32? {
        guard data.distance(from: idx, to: data.endIndex) >= 4 else { return nil }
        let i0 = idx
        let v = (UInt32(data[i0]) << 24)
            | (UInt32(data[data.index(i0, offsetBy: 1)]) << 16)
            | (UInt32(data[data.index(i0, offsetBy: 2)]) << 8)
            | UInt32(data[data.index(i0, offsetBy: 3)])
        idx = data.index(i0, offsetBy: 4)
        return v
    }

    private static func skip(_ data: Data, _ idx: inout Data.Index, _ len: Int) -> MsgVal? {
        guard data.distance(from: idx, to: data.endIndex) >= len else { return nil }
        idx = data.index(idx, offsetBy: len)
        return .null
    }

    private static func readString(_ data: Data, _ idx: inout Data.Index, _ len: Int) -> MsgVal? {
        guard data.distance(from: idx, to: data.endIndex) >= len else { return nil }
        let end = data.index(idx, offsetBy: len)
        let str = String(data: data[idx..<end], encoding: .utf8) ?? ""
        idx = end
        return .string(str)
    }

    private static func readArray(_ data: Data, _ idx: inout Data.Index, _ count: Int) -> MsgVal? {
        var arr: [MsgVal] = []
        arr.reserveCapacity(min(count, 256))
        for _ in 0..<count {
            guard let item = read(from: data, idx: &idx) else { return nil }
            arr.append(item)
        }
        return .array(arr)
    }

    private static func readMap(_ data: Data, _ idx: inout Data.Index, _ count: Int) -> MsgVal? {
        var dict: [String: MsgVal] = [:]
        dict.reserveCapacity(min(count, 128))
        for _ in 0..<count {
            guard let k = read(from: data, idx: &idx)?.stringValue,
                  let v = read(from: data, idx: &idx) else { return nil }
            dict[k] = v
        }
        return .map(dict)
    }
}

private enum RelayFrame {
    static let typeControl: UInt8 = 0x00
    static let typeStreamOpen: UInt8 = 0x10
    static let typeStreamData: UInt8 = 0x11
    static let typeStreamClose: UInt8 = 0x12
    static let typeStreamError: UInt8 = 0x13
    static let typeStreamHalfClose: UInt8 = 0x14
    static let typeStreamOpenOk: UInt8 = 0x15

    static func encodeControl(_ map: [String: MsgVal]) -> Data {
        var out = Data([typeControl])
        out.append(MsgPack.encode(.map(map)))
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

    static func encodeStreamHalfClose(streamId: UInt32) -> Data {
        var out = Data([typeStreamHalfClose])
        var big = streamId.bigEndian
        withUnsafeBytes(of: &big) { out.append(contentsOf: $0) }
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

// MARK: - TLS Pinning Delegate

private final class PinnedSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    private let expectedPin: String
    private let lock = NSLock()
    private var _lastTrustFailure: String?

    var lastTrustFailure: String? { lock.withLock { _lastTrustFailure } }

    init(expectedPin: String) {
        self.expectedPin = expectedPin
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        handle(challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        handle(challenge, completionHandler: completionHandler)
    }

    private func handle(_ challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if expectedPin.isEmpty {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            lock.withLock { _lastTrustFailure = "无法读取 Relay TLS 证书链" }
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let der = SecCertificateCopyData(leaf) as Data
        let actual = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
        if actual == expectedPin {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            lock.withLock { _lastTrustFailure = "TLS 证书指纹不匹配，请检查 Tether 中的 TLS Pin 设置" }
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

// MARK: - Serialized Outbound WebSocket Sender

private final class WsSendQueue: @unchecked Sendable {
    private let ws: URLSessionWebSocketTask
    private let lock = NSLock()
    private var queue: [Data] = []
    private var sending = false
    private var closed = false
    private let onError: (String) -> Void

    init(ws: URLSessionWebSocketTask, onError: @escaping (String) -> Void) {
        self.ws = ws
        self.onError = onError
    }

    func enqueue(_ frame: Data) {
        let shouldStart: Bool = lock.withLock {
            guard !closed else { return false }
            queue.append(frame)
            if sending { return false }
            sending = true
            return true
        }
        if shouldStart {
            drain()
        }
    }

    func markClosed() {
        lock.withLock {
            closed = true
            queue.removeAll()
        }
    }

    private func drain() {
        let next: Data? = lock.withLock {
            if closed || queue.isEmpty {
                sending = false
                return nil
            }
            return queue.removeFirst()
        }
        guard let frame = next else { return }
        ws.send(.data(frame)) { [weak self] err in
            guard let self else { return }
            if let err {
                self.onError("发送失败: \(err.localizedDescription)")
                return
            }
            self.drain()
        }
    }
}

// MARK: - Main Entry Point

@main
struct TetherSshProxyMain {
    static func main() async {
        signal(SIGPIPE, SIG_IGN)

        var hostID: String?
        var profileID: String?
        var target = "ssh"

        let args = Array(CommandLine.arguments.dropFirst())
        var idx = 0
        while idx < args.count {
            switch args[idx] {
            case "--host":
                if idx + 1 < args.count { hostID = args[idx + 1]; idx += 2 } else { idx += 1 }
            case "--profile":
                if idx + 1 < args.count { profileID = args[idx + 1]; idx += 2 } else { idx += 1 }
            case "--target":
                if idx + 1 < args.count { target = args[idx + 1]; idx += 2 } else { idx += 1 }
            case "-h", "--help":
                errPrint("Usage: TetherSshProxy --host <hostID> [--profile <profileID>] [--target ssh]")
                exit(0)
            default:
                idx += 1
            }
        }

        guard let targetHostID = hostID?.trimmingCharacters(in: .whitespacesAndNewlines), !targetHostID.isEmpty else {
            errPrint("缺少 --host <hostID> 参数")
            exit(2)
        }

        guard let cfg = loadRelayConfig(profileID: profileID) else {
            errPrint("未找到 Tether 中继配置，请先打开 Tether 并完成配对")
            exit(2)
        }

        let resolvedURLString: String
        do {
            if cfg.usesDynamicDiscovery {
                resolvedURLString = try await resolveDiscoveryURL(
                    discoveryURL: cfg.discoveryURL ?? "",
                    token: cfg.discoveryToken ?? "",
                    template: cfg.effectiveRelayTemplate
                )
            } else {
                resolvedURLString = cfg.effectiveRelayTemplate
            }
        } catch {
            errPrint("解析 Relay 地址失败: \(error.localizedDescription)")
            exit(1)
        }

        guard let url = URL(string: resolvedURLString) else {
            errPrint("无效的 Relay 地址")
            exit(1)
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        if url.path.range(of: #"^/r/[a-fA-F0-9]{64}$"#, options: .regularExpression) != nil {
            req.setValue(cfg.secret.trimmingCharacters(in: .whitespacesAndNewlines), forHTTPHeaderField: "X-Termbridge-Room-Key")
        }

        let delegate = PinnedSessionDelegate(expectedPin: cfg.normalizedPin)
        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.waitsForConnectivity = false
        let urlSession = URLSession(configuration: sessionCfg, delegate: delegate, delegateQueue: nil)
        let ws = urlSession.webSocketTask(with: req)
        ws.maximumMessageSize = 4 * 1024 * 1024
        ws.resume()

        let streamId: UInt32 = 1
        let instanceId = UUID().uuidString
        let sender = WsSendQueue(ws: ws) { msg in
            errPrint(msg)
            ws.cancel(with: .abnormalClosure, reason: nil)
            exit(1)
        }

        let pingTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 25_000_000_000)
                if Task.isCancelled { break }
                ws.sendPing { _ in }
            }
        }

        var stdinStarted = false
        func startStdinPump() {
            guard !stdinStarted else { return }
            stdinStarted = true
            DispatchQueue.global(qos: .userInteractive).async {
                let bufSize = 32_768
                var buf = [UInt8](repeating: 0, count: bufSize)
                while true {
                    let n = Darwin.read(STDIN_FILENO, &buf, bufSize)
                    if n > 0 {
                        let chunk = Data(bytes: buf, count: n)
                        sender.enqueue(RelayFrame.encodeStreamData(streamId: streamId, data: chunk))
                    } else if n == 0 {
                        sender.enqueue(RelayFrame.encodeStreamHalfClose(streamId: streamId))
                        return
                    } else if errno == EINTR {
                        continue
                    } else {
                        sender.enqueue(RelayFrame.encodeStreamClose(streamId: streamId))
                        return
                    }
                }
            }
        }

        while true {
            do {
                let msg = try await ws.receive()
                guard case .data(let data) = msg, let first = data.first else { continue }
                switch first {
                case RelayFrame.typeControl:
                    guard case .map(let ctrl)? = MsgPack.decode(Data(data.dropFirst())) else { continue }
                    switch ctrl["t"]?.stringValue {
                    case "auth_challenge":
                        let nonce = ctrl["nonce"]?.stringValue ?? ""
                        let required = ctrl["required"]?.boolValue ?? true
                        if required && !nonce.isEmpty {
                            let key = SymmetricKey(data: Data(cfg.secret.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
                            let mac = HMAC<SHA256>.authenticationCode(for: Data(nonce.utf8), using: key)
                                .map { String(format: "%02x", $0) }
                                .joined()
                            sender.enqueue(RelayFrame.encodeControl([
                                "t": .string("auth_response"),
                                "mac": .string(mac),
                            ]))
                        }
                        sender.enqueue(RelayFrame.encodeControl([
                            "t": .string("hello"),
                            "role": .string("client"),
                            "hostId": .string(targetHostID),
                            "name": .string("Tether SSH Proxy"),
                            "wantsHosts": .bool(false),
                            "wantsTopology": .bool(false),
                            "clientInstanceId": .string(instanceId),
                        ]))
                        sender.enqueue(RelayFrame.encodeStreamOpen(streamId: streamId, target: target))

                    case "error":
                        let detail = ctrl["message"]?.stringValue ?? ctrl["code"]?.stringValue ?? "Relay 错误"
                        errPrint(detail)
                        pingTask.cancel()
                        sender.markClosed()
                        ws.cancel(with: .normalClosure, reason: nil)
                        exit(1)

                    default:
                        break
                    }

                case RelayFrame.typeStreamOpenOk:
                    guard data.count >= 5, RelayFrame.readUInt32(data, offset: 1) == streamId else { continue }
                    startStdinPump()

                case RelayFrame.typeStreamData:
                    guard data.count >= 5, RelayFrame.readUInt32(data, offset: 1) == streamId else { continue }
                    startStdinPump()
                    let payload = Data(data.dropFirst(5))
                    if !writeAllStdout(payload) {
                        pingTask.cancel()
                        sender.enqueue(RelayFrame.encodeStreamClose(streamId: streamId))
                        ws.cancel(with: .normalClosure, reason: nil)
                        exit(0)
                    }

                case RelayFrame.typeStreamHalfClose, RelayFrame.typeStreamClose:
                    guard data.count >= 5, RelayFrame.readUInt32(data, offset: 1) == streamId else { continue }
                    pingTask.cancel()
                    sender.markClosed()
                    ws.cancel(with: .normalClosure, reason: nil)
                    exit(0)

                case RelayFrame.typeStreamError:
                    guard data.count >= 5, RelayFrame.readUInt32(data, offset: 1) == streamId else { continue }
                    let reason = String(data: Data(data.dropFirst(5)), encoding: .utf8) ?? "远端 SSH 通道错误"
                    if reason.lowercased().contains("unsupported tunnel target") {
                        errPrint("远端 Mac 版本较旧，请先将远端 Mac 的 Tether 升级至 v0.12.0+ 以支持原生 SSH 隧道")
                    } else {
                        errPrint(reason)
                    }
                    pingTask.cancel()
                    sender.markClosed()
                    ws.cancel(with: .normalClosure, reason: nil)
                    exit(1)

                default:
                    break
                }
            } catch {
                pingTask.cancel()
                sender.markClosed()
                if let trustErr = delegate.lastTrustFailure {
                    errPrint(trustErr)
                } else {
                    errPrint("中继连接断开: \(error.localizedDescription)")
                }
                exit(1)
            }
        }
    }
}
