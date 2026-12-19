import Foundation

/// Dedicated WebSocket binary stream client for Remote Desktop (`"desktop"` H.264 or `"vnc"`).
/// Completely isolated from `HerdrTunnelClient` so video/RFB traffic never interferes with Herdr RPCs.
final class DesktopTunnelClient {
    private let config: PairingConfig
    private let hostId: String
    private let target: String
    private let onOpen: () -> Void
    private let onData: (Data) -> Void
    private let onError: (String) -> Void
    private let onClose: (String) -> Void

    private let streamId: UInt32 = 1
    private let instanceId = UUID().uuidString
    private let lock = NSLock()

    private var session: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var sendQueue: [Data] = []
    private var isSending = false
    private var didSendStreamOpen = false
    private var streamOpened = false
    private var closed = false

    init(
        config: PairingConfig,
        hostId: String,
        target: String = "desktop",
        onOpen: @escaping () -> Void,
        onData: @escaping (Data) -> Void,
        onError: @escaping (String) -> Void,
        onClose: @escaping (String) -> Void
    ) {
        self.config = config
        self.hostId = hostId
        self.target = target
        self.onOpen = onOpen
        self.onData = onData
        self.onError = onError
        self.onClose = onClose
    }

    func connect() {
        Task { [weak self] in
            await self?.startSocket()
        }
    }

    func send(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        let chunkSize = 65_536
        var frames: [Data] = []
        var offset = 0
        while offset < bytes.count {
            let end = min(bytes.count, offset + chunkSize)
            let chunk = Data(bytes[offset..<end])
            frames.append(Frame.encodeStreamData(streamId: streamId, data: chunk))
            offset = end
        }

        lock.lock()
        guard !closed, streamOpened, let ws = wsTask else {
            lock.unlock()
            return
        }
        sendQueue.append(contentsOf: frames)
        let shouldStart = !isSending
        if shouldStart { isSending = true }
        lock.unlock()

        if shouldStart {
            drainSendQueue(ws: ws)
        }
    }

    func close(reason: String = "closed") {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        streamOpened = false
        sendQueue.removeAll()
        let ws = wsTask
        let sess = session
        let rx = receiveTask
        let ping = pingTask
        wsTask = nil
        session = nil
        receiveTask = nil
        pingTask = nil
        lock.unlock()

        ping?.cancel()
        rx?.cancel()
        if let ws {
            ws.send(.data(Frame.encodeStreamClose(streamId: streamId))) { _ in }
            ws.cancel(with: .normalClosure, reason: nil)
        }
        sess?.invalidateAndCancel()
        onClose(reason)
    }

    private func drainSendQueue(ws: URLSessionWebSocketTask) {
        lock.lock()
        if closed || sendQueue.isEmpty {
            isSending = false
            lock.unlock()
            return
        }
        let next = sendQueue.removeFirst()
        lock.unlock()

        ws.send(.data(next)) { [weak self] err in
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
            let resolvedUrl = try await EndpointResolver.shared.resolve(config: config)
            if isClosed() { return }
            let req = try PinnedWebSocketFactory.makeRequest(config: config, resolvedUrl: resolvedUrl)
            let delegate = PinnedSessionDelegate(expectedPin: config.normalizedPin)
            let cfg = URLSessionConfiguration.ephemeral
            cfg.waitsForConnectivity = false
            let urlSession = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
            let ws = urlSession.webSocketTask(with: req)
            ws.maximumMessageSize = 16 * 1024 * 1024

            let shouldAbort: Bool = lock.withLock {
                if closed { return true }
                session = urlSession
                wsTask = ws
                return false
            }
            if shouldAbort {
                ws.cancel(with: .normalClosure, reason: nil)
                urlSession.invalidateAndCancel()
                return
            }

            ws.resume()
            AppDiagnostics.shared.info("DESKTOP", "connecting target=\(target) host=\(hostId)")

            let pTask = Task<Void, Never> { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 25_000_000_000)
                    if Task.isCancelled { break }
                    ws.sendPing { _ in }
                }
                _ = self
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
            await EndpointResolver.shared.invalidate(profileId: config.id)
            failAndClose(error.localizedDescription)
        }
    }

    private func receiveLoop(ws: URLSessionWebSocketTask) async {
        while !Task.isCancelled && !isClosed() {
            do {
                let message = try await ws.receive()
                if case .data(let data) = message {
                    await handleIncoming(ws: ws, data: data)
                }
            } catch {
                if !isClosed() {
                    failAndClose("连接断开: \(error.localizedDescription)")
                }
                return
            }
        }
    }

    private func handleIncoming(ws: URLSessionWebSocketTask, data: Data) async {
        guard let decoded = try? Frame.decode(data) else { return }
        switch decoded {
        case .control(let msg):
            switch msg["t"]?.stringValue {
            case "auth_challenge":
                let nonce = msg["nonce"]?.stringValue ?? ""
                let required = msg["required"]?.boolValue ?? true
                if required && !nonce.isEmpty {
                    let mac = Auth.hmacSha256Hex(
                        secret: config.secret.trimmingCharacters(in: .whitespacesAndNewlines),
                        nonce: nonce
                    )
                    try? await ws.send(.data(Frame.encodeControl(["t": .string("auth_response"), "mac": .string(mac)])))
                }
                let hello = Frame.encodeControl([
                    "t": .string("hello"),
                    "role": .string("client"),
                    "hostId": .string(hostId),
                    "name": .string("iOS Desktop"),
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
                    try? await ws.send(.data(Frame.encodeStreamOpen(streamId: streamId, target: target)))
                }

            case "host_list_result":
                let shouldOpen: Bool = lock.withLock {
                    if didSendStreamOpen { return false }
                    didSendStreamOpen = true
                    return true
                }
                if shouldOpen {
                    try? await ws.send(.data(Frame.encodeStreamOpen(streamId: streamId, target: target)))
                }

            case "error":
                let detail = msg["message"]?.stringValue ?? msg["code"]?.stringValue ?? "Relay 错误"
                failAndClose(detail)

            default:
                break
            }

        case .streamOpenOk(let sid) where sid == streamId:
            lock.withLock { streamOpened = true }
            AppDiagnostics.shared.info("DESKTOP", "stream open ok target=\(target) host=\(hostId)")
            onOpen()

        case .streamData(let sid, let chunk) where sid == streamId:
            onData(chunk)

        case .streamError(let sid, let reason) where sid == streamId:
            AppDiagnostics.shared.error("DESKTOP", "stream error target=\(target): \(reason)")
            failAndClose(reason)

        case .streamClose(let sid), .streamHalfClose(let sid):
            if sid == streamId {
                close(reason: "远端关闭了桌面通道")
            }

        default:
            break
        }
    }

    private func isClosed() -> Bool {
        lock.lock()
        let v = closed
        lock.unlock()
        return v
    }

    private func failAndClose(_ msg: String) {
        onError(msg)
        close(reason: msg)
    }
}
