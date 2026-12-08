import Foundation
import UIKit

/// Opt-in read-only reverse diagnostic host registered on the Relay room under
/// `diag-ios-<device>` so `tb-diag` on Mac can inspect sanitized iOS app logs
/// across NAT / 5G without needing a cable.
@MainActor
final class PhoneDiagHostClient {
    let hostId: String
    let hostName: String
    private let hostInstanceId = UUID().uuidString

    private var activeConfig: PairingConfig?
    private var enabled = false
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var generation = 0
    private var connected = false

    init() {
        let model = UIDevice.current.model.lowercased()
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        self.hostId = "diag-ios-\(model.isEmpty ? "iphone" : model)"
        self.hostName = "\(UIDevice.current.name) (诊断)"
    }

    func configure(config: PairingConfig, enabled: Bool) {
        self.enabled = enabled
        guard enabled && config.isValid else {
            stop()
            return
        }
        generation += 1
        let gen = generation
        activeConfig = config
        connected = false
        reconnectTask?.cancel()
        closeSocket()
        Task { await openSocket(config: config, gen: gen, attempt: 0) }
    }

    func ensureConnectedNow() {
        guard enabled, let cfg = activeConfig, cfg.isValid else { return }
        if connected && task != nil { return }
        generation += 1
        let gen = generation
        reconnectTask?.cancel()
        closeSocket()
        Task { await openSocket(config: cfg, gen: gen, attempt: 0) }
    }

    func stop() {
        generation += 1
        activeConfig = nil
        connected = false
        reconnectTask?.cancel()
        closeSocket()
    }

    private func closeSocket() {
        receiveTask?.cancel()
        receiveTask = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
    }

    private func openSocket(config: PairingConfig, gen: Int, attempt: Int) async {
        guard gen == generation && enabled else { return }
        guard let resolvedUrl = try? await EndpointResolver.shared.resolve(config: config, forceRefresh: attempt > 0),
              gen == generation && enabled,
              let req = try? PinnedWebSocketFactory.makeRequest(config: config, resolvedUrl: resolvedUrl) else {
            if gen == generation && enabled {
                reconnectTask?.cancel()
                reconnectTask = Task { [weak self] in
                    let delay = min(15.0, 2.0 * Double(attempt + 1))
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard let self, self.generation == gen, self.enabled, self.activeConfig == config else { return }
                        Task { await self.openSocket(config: config, gen: gen, attempt: attempt + 1) }
                    }
                }
            }
            return
        }
        let delegate = PinnedSessionDelegate(expectedPin: config.normalizedPin)
        let cfg = URLSessionConfiguration.ephemeral
        let urlSession = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        let ws = urlSession.webSocketTask(with: req)
        session = urlSession
        task = ws
        ws.resume()

        receiveTask = Task { [weak self] in
            await self?.receiveLoop(ws: ws, config: config, gen: gen, attempt: attempt)
        }
    }

    private func receiveLoop(ws: URLSessionWebSocketTask, config: PairingConfig, gen: Int, attempt: Int) async {
        while !Task.isCancelled && gen == generation {
            do {
                let message = try await ws.receive()
                if case .data(let data) = message {
                    await handleData(ws: ws, config: config, data: data)
                }
            } catch {
                guard gen == generation else { return }
                connected = false
                let code = ws.closeCode.rawValue
                if code == 4001 || code == 4002 || code == 4003 || code == 4007 { return }
                reconnectTask?.cancel()
                reconnectTask = Task { [weak self] in
                    let delay = min(15.0, 2.0 * Double(attempt + 1))
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard let self, self.generation == gen, self.enabled, self.activeConfig == config else { return }
                        self.closeSocket()
                        Task { await self.openSocket(config: config, gen: gen, attempt: attempt + 1) }
                    }
                }
                return
            }
        }
    }

    private func handleData(ws: URLSessionWebSocketTask, config: PairingConfig, data: Data) async {
        if !connected {
            if let bare = try? Frame.decode(data),
               case .control(let msg) = bare,
               msg["t"]?.stringValue == "auth_challenge" {
                let nonce = msg["nonce"]?.stringValue ?? ""
                let required = msg["required"]?.boolValue ?? true
                if required && !nonce.isEmpty {
                    let mac = Auth.hmacSha256Hex(secret: config.secret.trimmingCharacters(in: .whitespacesAndNewlines), nonce: nonce)
                    try? await ws.send(.data(Frame.encodeControl(["t": .string("auth_response"), "mac": .string(mac)])))
                }
                let hello = Frame.encodeControl([
                    "t": .string("hello"),
                    "role": .string("host"),
                    "hostId": .string(hostId),
                    "name": .string(hostName),
                    "hostInstanceId": .string(hostInstanceId),
                    "replaceExisting": .bool(true),
                ])
                try? await ws.send(.data(hello))
                return
            }
        }

        guard let (clientId, inner) = try? Frame.decodeEnvelope(data),
              let decoded = try? Frame.decode(inner) else { return }

        if clientId == 0, case .control(let msg) = decoded, msg["t"]?.stringValue == "host_register_ok" {
            connected = true
            AppDiagnostics.shared.info("DIAG", "reverse diag host online as \(hostId)")
            return
        }

        switch decoded {
        case .streamOpen(let sid, let target):
            if target == "diag" {
                try? await ws.send(.data(Frame.encodeEnvelope(clientId: clientId, inner: Frame.encodeStreamOpenOk(streamId: sid))))
                let appVer = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.9.0"
                let device = "\(UIDevice.current.model) (\(UIDevice.current.systemName) \(UIDevice.current.systemVersion))"
                var payload = AppDiagnostics.shared.buildSnapshotData(
                    appVersion: appVer,
                    deviceDescription: device,
                    osVersion: UIDevice.current.systemVersion,
                    limit: 250
                )
                payload.append(0x0A)
                let chunkSize = 32 * 1024
                var offset = 0
                while offset < payload.count {
                    let end = min(payload.count, offset + chunkSize)
                    let chunk = Data(payload[offset..<end])
                    try? await ws.send(.data(Frame.encodeEnvelope(clientId: clientId, inner: Frame.encodeStreamData(streamId: sid, data: chunk))))
                    offset = end
                }
                try? await ws.send(.data(Frame.encodeEnvelope(clientId: clientId, inner: Frame.encodeStreamHalfClose(streamId: sid))))
                try? await ws.send(.data(Frame.encodeEnvelope(clientId: clientId, inner: Frame.encodeStreamClose(streamId: sid))))
            } else {
                let err = Frame.encodeStreamError(streamId: sid, reason: "only read-only diag stream is allowed")
                try? await ws.send(.data(Frame.encodeEnvelope(clientId: clientId, inner: err)))
            }

        case .control(let msg) where msg["t"]?.stringValue == "session_list":
            let reply = Frame.encodeControl(["t": .string("session_list_result"), "sessions": .array([])])
            try? await ws.send(.data(Frame.encodeEnvelope(clientId: clientId, inner: reply)))

        default:
            break
        }
    }
}
