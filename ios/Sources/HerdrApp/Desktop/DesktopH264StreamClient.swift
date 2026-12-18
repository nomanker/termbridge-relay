import Foundation

/// Framed binary H.264 desktop stream client talking to macOS `DesktopStreamHelper`
/// over the Relay `"desktop"` target.
final class DesktopH264StreamClient {
    private let config: PairingConfig
    private let hostId: String
    private let onHello: (DesktopH264Hello) -> Void
    private let onFrame: (_ isKey: Bool, _ tsMs: UInt64, _ annexB: Data) -> Void
    private let onAudio: (_ tsMs: UInt64, _ aac: Data) -> Void
    private let onStats: (DesktopH264Stats) -> Void
    private let onPermissionRequired: (_ message: String, _ accessibility: Bool) -> Void
    private let onUnsupported: (String) -> Void
    private let onError: (String) -> Void
    private let onClose: (String) -> Void

    private var tunnel: DesktopTunnelClient?
    private var deframer = DesktopH264PacketDeframer()
    private let deframerLock = NSLock()
    private var initialPreset: (preset: String, maxWidth: Int, fps: Int, bitrateKbps: Int)?
    private var initialAudio: Bool

    init(
        config: PairingConfig,
        hostId: String,
        initialPreset: (preset: String, maxWidth: Int, fps: Int, bitrateKbps: Int)? = nil,
        initialAudio: Bool = true,
        onHello: @escaping (DesktopH264Hello) -> Void,
        onFrame: @escaping (_ isKey: Bool, _ tsMs: UInt64, _ annexB: Data) -> Void,
        onAudio: @escaping (_ tsMs: UInt64, _ aac: Data) -> Void = { _, _ in },
        onStats: @escaping (DesktopH264Stats) -> Void,
        onPermissionRequired: @escaping (_ message: String, _ accessibility: Bool) -> Void,
        onUnsupported: @escaping (String) -> Void,
        onError: @escaping (String) -> Void,
        onClose: @escaping (String) -> Void
    ) {
        self.config = config
        self.hostId = hostId
        self.initialPreset = initialPreset
        self.initialAudio = initialAudio
        self.onHello = onHello
        self.onFrame = onFrame
        self.onAudio = onAudio
        self.onStats = onStats
        self.onPermissionRequired = onPermissionRequired
        self.onUnsupported = onUnsupported
        self.onError = onError
        self.onClose = onClose
    }

    func connect() {
        let client = DesktopTunnelClient(
            config: config,
            hostId: hostId,
            target: "desktop",
            onOpen: { [weak self] in
                guard let self else { return }
                if let p = self.initialPreset {
                    self.sendConfig(
                        preset: p.preset,
                        maxWidth: p.maxWidth,
                        fps: p.fps,
                        bitrateKbps: p.bitrateKbps,
                        audio: self.initialAudio
                    )
                }
            },
            onData: { [weak self] chunk in
                self?.handleChunk(chunk)
            },
            onError: { [weak self] msg in
                guard let self else { return }
                let lower = msg.lowercased()
                if lower.contains("unsupported tunnel target") || lower.contains("helper unavailable") {
                    self.onUnsupported(msg)
                } else {
                    self.onError(msg)
                }
            },
            onClose: { [weak self] reason in
                self?.onClose(reason)
            }
        )
        tunnel = client
        client.connect()
    }

    func close() {
        let t = tunnel
        tunnel = nil
        t?.close(reason: "closed")
    }

    func sendConfig(preset: String, maxWidth: Int, fps: Int, bitrateKbps: Int, audio: Bool? = nil) {
        tunnel?.send(DesktopH264Protocol.encodeConfig(preset: preset, maxWidth: maxWidth, fps: fps, bitrateKbps: bitrateKbps, audio: audio))
    }

    func sendAudioEnabled(_ enabled: Bool) {
        tunnel?.send(DesktopH264Protocol.encodeAudioToggle(enabled))
    }

    func sendRequestKeyframe() {
        tunnel?.send(DesktopH264Protocol.encodeRequestKeyframe())
    }

    func sendMouse(
        action: DesktopH264MouseAction,
        xNorm: Double,
        yNorm: Double,
        buttons: UInt8 = 0,
        scrollDx: Int = 0,
        scrollDy: Int = 0
    ) {
        tunnel?.send(DesktopH264Protocol.encodeMouse(
            action: action,
            xNorm: xNorm,
            yNorm: yNorm,
            buttons: buttons,
            scrollDx: scrollDx,
            scrollDy: scrollDy
        ))
    }

    func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        tunnel?.send(DesktopH264Protocol.encodeText(text))
    }

    func sendKey(_ code: String) {
        guard !code.isEmpty else { return }
        tunnel?.send(DesktopH264Protocol.encodeKey(code))
    }

    private func handleChunk(_ chunk: Data) {
        deframerLock.lock()
        let packets = deframer.append(chunk)
        deframerLock.unlock()

        guard let packets else {
            onError("H.264 视频流帧头异常")
            close()
            return
        }

        for (type, payload) in packets {
            switch type {
            case DesktopH264Protocol.msgHello:
                if let hello = DesktopH264Protocol.parseHello(payload) {
                    AppDiagnostics.shared.info("H264", "hello \(hello.width)x\(hello.height) fps=\(hello.fps) br=\(hello.bitrateKbps)k ax=\(hello.accessibility)")
                    onHello(hello)
                }

            case DesktopH264Protocol.msgKeyframe, DesktopH264Protocol.msgDelta:
                guard payload.count > 8 else { continue }
                var tsBig: UInt64 = 0
                _ = withUnsafeMutableBytes(of: &tsBig) { dst in
                    payload.copyBytes(to: dst, from: payload.startIndex..<payload.index(payload.startIndex, offsetBy: 8))
                }
                let tsMs = UInt64(bigEndian: tsBig)
                let annexB = Data(payload.dropFirst(8))
                onFrame(type == DesktopH264Protocol.msgKeyframe, tsMs, annexB)

            case DesktopH264Protocol.msgAudio:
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

            case DesktopH264Protocol.msgStatus:
                guard let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
                      let kind = json["t"] as? String else { continue }
                switch kind {
                case "stats":
                    onStats(DesktopH264Protocol.parseStats(json))
                case "permission_required":
                    let msg = (json["message"] as? String) ?? "请在 Mac 系统设置中开启屏幕录制权限"
                    let ax = (json["accessibility"] as? Bool) ?? true
                    onPermissionRequired(msg, ax)
                case "error":
                    let msg = (json["message"] as? String) ?? "Mac 桌面推流错误"
                    onError(msg)
                default:
                    break
                }

            default:
                break
            }
        }
    }
}
