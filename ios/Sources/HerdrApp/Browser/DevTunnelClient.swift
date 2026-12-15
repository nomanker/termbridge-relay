import Foundation

/// Per-TCP-connection Relay stream tunnel (`dev:<port>` or `dev6:<port>`)
/// backing `LocalDevProxy` SOCKS5 connections.
final class DevTunnelClient {
    private let config: PairingConfig
    private let hostId: String
    private let target: String
    private let onOpen: () -> Void
    private let onData: (Data) -> Void
    private let onHalfClose: () -> Void
    private let onError: (String) -> Void
    private let onClose: () -> Void

    private let streamId: UInt32 = 1
    private let instanceId = UUID().uuidString
    private let lock = NSLock()

    private var session: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var sendQueue: [Data] = []
    private var isSending = false
    private var streamOpened = false
    private var closed = false

    init(
        config: PairingConfig,
        hostId: String,
        target: String,
        onOpen: @escaping () -> Void,
        onData: @escaping (Data) -> Void,
        onHalfClose: @escaping () -> Void,
        onError: @escaping (String) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.config = config
        self.hostId = hostId
        self.target = target
        self.onOpen = onOpen
        self.onData = onData
        self.onHalfClose = onHalfClose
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
            frames.append(Frame.encodeStreamData(streamId: streamId, data: Data(bytes[offset..<end])))
            offset = end
        }
        enqueueFrames(frames)
    }

    func halfClose() {
        enqueueFrames([Frame.encodeStreamHalfClose(streamId: streamId)])
    }

    func close() {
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
        onClose()
    }

    private func enqueueFrames(_ frames: [Data]) {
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
                self.fail(err.localizedDescription)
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
            fail(error.localizedDescription)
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
                    fail(error.localizedDescription)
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
                    "name": .string("iOS Dev Preview"),
                    "wantsHosts": .bool(true),
                    "wantsTopology": .bool(false),
                    "clientInstanceId": .string(instanceId),
                ])
                try? await ws.send(.data(hello))

            case "host_list_result":
                try? await ws.send(.data(Frame.encodeStreamOpen(streamId: streamId, target: target)))

            case "error":
                let detail = msg["message"]?.stringValue ?? msg["code"]?.stringValue ?? "Relay 错误"
                fail(detail)

            default:
                break
            }

        case .streamOpenOk(let sid) where sid == streamId:
            lock.withLock { streamOpened = true }
            onOpen()

        case .streamData(let sid, let chunk) where sid == streamId:
            onData(chunk)

        case .streamHalfClose(let sid) where sid == streamId:
            onHalfClose()

        case .streamError(let sid, let reason) where sid == streamId:
            fail(reason)

        case .streamClose(let sid) where sid == streamId:
            close()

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

    private func fail(_ msg: String) {
        onError(msg)
        close()
    }
}
