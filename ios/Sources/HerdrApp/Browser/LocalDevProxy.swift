import Foundation
import Network

/// Local loopback-only SOCKS5 proxy bound to `127.0.0.1:0` (ephemeral port).
/// Enforces `DevUrlPolicy.target(host:port:)` locally and forwards allowed loopback
/// connections (`dev:<port>` / `dev6:<port>`) over Relay via `DevTunnelClient`.
final class LocalDevProxy {
    private let config: PairingConfig
    private let hostId: String
    private let queue = DispatchQueue(label: "dev.termbridge.herdr.devproxy", qos: .userInitiated)
    private let maxConnections = 16

    private var listener: NWListener?
    private var activeSessions: [ObjectIdentifier: SocksSession] = [:]
    private let lock = NSLock()
    private var stopped = false

    private(set) var port: UInt16 = 0

    init(config: PairingConfig, hostId: String) {
        self.config = config
        self.hostId = hostId
    }

    func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        params.allowLocalEndpointReuse = true
        let tcpListener = try NWListener(using: params)
        self.listener = tcpListener

        return try await withCheckedThrowingContinuation { cont in
            var resumed = false
            tcpListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if !resumed, let p = tcpListener.port?.rawValue {
                        resumed = true
                        self.port = p
                        cont.resume(returning: p)
                    }
                case .failed(let err):
                    if !resumed {
                        resumed = true
                        cont.resume(throwing: err)
                    }
                case .cancelled:
                    if !resumed {
                        resumed = true
                        cont.resume(throwing: NSError(domain: "LocalDevProxy", code: -1, userInfo: [NSLocalizedDescriptionKey: "本地代理已取消"]))
                    }
                default:
                    break
                }
            }

            tcpListener.newConnectionHandler = { [weak self] conn in
                self?.acceptConnection(conn)
            }
            tcpListener.start(queue: queue)
        }
    }

    func stop() {
        lock.lock()
        stopped = true
        let sessions = Array(activeSessions.values)
        activeSessions.removeAll()
        lock.unlock()

        listener?.cancel()
        listener = nil
        for s in sessions {
            s.close()
        }
    }

    private func acceptConnection(_ conn: NWConnection) {
        lock.lock()
        if stopped || activeSessions.count >= maxConnections {
            lock.unlock()
            conn.cancel()
            return
        }
        let session = SocksSession(conn: conn, config: config, hostId: hostId, queue: queue) { [weak self] s in
            guard let self else { return }
            self.lock.lock()
            self.activeSessions.removeValue(forKey: ObjectIdentifier(s))
            self.lock.unlock()
        }
        activeSessions[ObjectIdentifier(session)] = session
        lock.unlock()
        session.start()
    }
}

private final class SocksSession {
    private let conn: NWConnection
    private let config: PairingConfig
    private let hostId: String
    private let queue: DispatchQueue
    private let onFinished: (SocksSession) -> Void

    private var tunnel: DevTunnelClient?
    private var closed = false
    private let lock = NSLock()
    private var handshakeBuffer = Data()

    init(
        conn: NWConnection,
        config: PairingConfig,
        hostId: String,
        queue: DispatchQueue,
        onFinished: @escaping (SocksSession) -> Void
    ) {
        self.conn = conn
        self.config = config
        self.hostId = hostId
        self.queue = queue
        self.onFinished = onFinished
    }

    func start() {
        conn.stateUpdateHandler = { [weak self] st in
            switch st {
            case .ready:
                self?.readGreeting()
            case .failed, .cancelled:
                self?.close()
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    func close() {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        let t = tunnel
        tunnel = nil
        lock.unlock()

        t?.close()
        conn.cancel()
        onFinished(self)
    }

    private func readGreeting() {
        receiveExact(minBytes: 2) { [weak self] data in
            guard let self, let data, data.count >= 2, data[0] == 0x05 else {
                self?.close()
                return
            }
            let nMethods = Int(data[1])
            let remaining = max(0, (2 + nMethods) - data.count)
            self.ensureBuffered(extra: remaining, existing: data) { [weak self] full in
                guard let self, let full, full.count >= 2 + nMethods else {
                    self?.close()
                    return
                }
                let methods = full[2..<(2 + nMethods)]
                let supportsNoAuth = methods.contains(0x00)
                if !supportsNoAuth {
                    self.sendRaw(Data([0x05, 0xFF])) { self.close() }
                    return
                }
                let leftover = Data(full[(2 + nMethods)...])
                self.handshakeBuffer = leftover
                self.sendRaw(Data([0x05, 0x00])) {
                    self.readConnectRequest()
                }
            }
        }
    }

    private func readConnectRequest() {
        let initial = handshakeBuffer
        handshakeBuffer = Data()
        ensureBuffered(extra: max(0, 4 - initial.count), existing: initial) { [weak self] hdr in
            guard let self, let hdr, hdr.count >= 4, hdr[0] == 0x05, hdr[1] == 0x01 else {
                self?.replyAndClose(code: 0x07)
                return
            }
            let atyp = hdr[3]
            switch atyp {
            case 0x01: // IPv4 (4 bytes + 2 port)
                let needed = max(0, 10 - hdr.count)
                self.ensureBuffered(extra: needed, existing: hdr) { [weak self] full in
                    guard let self, let full, full.count >= 10 else { self?.close(); return }
                    let host = "\(full[4]).\(full[5]).\(full[6]).\(full[7])"
                    let port = (Int(full[8]) << 8) | Int(full[9])
                    let trailing = Data(full[10...])
                    self.openTarget(host: host, port: port, trailing: trailing)
                }

            case 0x03: // Domain (1 len + len + 2 port)
                let neededLen = max(0, 5 - hdr.count)
                self.ensureBuffered(extra: neededLen, existing: hdr) { [weak self] withLen in
                    guard let self, let withLen, withLen.count >= 5 else { self?.close(); return }
                    let dLen = Int(withLen[4])
                    let totalLen = 5 + dLen + 2
                    self.ensureBuffered(extra: max(0, totalLen - withLen.count), existing: withLen) { [weak self] full in
                        guard let self, let full, full.count >= totalLen else { self?.close(); return }
                        let host = String(data: full[5..<(5 + dLen)], encoding: .utf8) ?? ""
                        let port = (Int(full[5 + dLen]) << 8) | Int(full[6 + dLen])
                        let trailing = Data(full[totalLen...])
                        self.openTarget(host: host, port: port, trailing: trailing)
                    }
                }

            case 0x04: // IPv6 (16 bytes + 2 port)
                let totalLen = 4 + 16 + 2
                self.ensureBuffered(extra: max(0, totalLen - hdr.count), existing: hdr) { [weak self] full in
                    guard let self, let full, full.count >= totalLen else { self?.close(); return }
                    var groups: [String] = []
                    for i in 0..<8 {
                        let hi = UInt16(full[4 + i * 2])
                        let lo = UInt16(full[5 + i * 2])
                        groups.append(String(format: "%x", (hi << 8) | lo))
                    }
                    let host = groups.joined(separator: ":")
                    let port = (Int(full[20]) << 8) | Int(full[21])
                    let trailing = Data(full[totalLen...])
                    self.openTarget(host: host, port: port, trailing: trailing)
                }

            default:
                self.replyAndClose(code: 0x08)
            }
        }
    }

    private func openTarget(host: String, port: Int, trailing: Data) {
        guard let target = DevUrlPolicy.target(host: host, port: port) else {
            // Strictly reject non-loopback destinations locally (SOCKS5 0x02 = not allowed)
            replyAndClose(code: 0x02)
            return
        }

        var opened = false
        let client = DevTunnelClient(
            config: config,
            hostId: hostId,
            target: target,
            onOpen: { [weak self] in
                guard let self else { return }
                opened = true
                let reply = Data([0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0, 0])
                self.sendRaw(reply) {
                    if !trailing.isEmpty {
                        self.tunnel?.send(trailing)
                    }
                    self.pumpFromSocket()
                }
            },
            onData: { [weak self] chunk in
                self?.sendRaw(chunk) {}
            },
            onHalfClose: { [weak self] in
                guard let self else { return }
                self.conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
            },
            onError: { [weak self] _ in
                guard let self else { return }
                if !opened {
                    self.replyAndClose(code: 0x05)
                } else {
                    self.close()
                }
            },
            onClose: { [weak self] in
                self?.close()
            }
        )

        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        tunnel = client
        lock.unlock()

        client.connect()

        // 20s open timeout matching Android LocalDevProxy
        queue.asyncAfter(deadline: .now() + 20.0) { [weak self] in
            guard let self else { return }
            if !opened && !self.isClosed() {
                self.replyAndClose(code: 0x05)
            }
        }
    }

    private func pumpFromSocket() {
        guard !isClosed() else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, err in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.tunnel?.send(data)
            }
            if err != nil {
                self.close()
                return
            }
            if isComplete {
                self.tunnel?.halfClose()
                return
            }
            self.pumpFromSocket()
        }
    }

    private func replyAndClose(code: UInt8) {
        let reply = Data([0x05, code, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
        sendRaw(reply) { [weak self] in
            self?.close()
        }
    }

    private func sendRaw(_ data: Data, completion: @escaping () -> Void) {
        guard !isClosed() else { return }
        conn.send(content: data, completion: .contentProcessed { [weak self] err in
            if err != nil {
                self?.close()
                return
            }
            completion()
        })
    }

    private func receiveExact(minBytes: Int, completion: @escaping (Data?) -> Void) {
        conn.receive(minimumIncompleteLength: minBytes, maximumLength: 4096) { data, _, isComplete, err in
            if err != nil || (isComplete && (data?.isEmpty ?? true)) {
                completion(nil)
                return
            }
            completion(data)
        }
    }

    private func ensureBuffered(extra: Int, existing: Data, completion: @escaping (Data?) -> Void) {
        guard extra > 0 else {
            completion(existing)
            return
        }
        receiveExact(minBytes: extra) { [weak self] more in
            guard let self, let more, !more.isEmpty else {
                completion(nil)
                return
            }
            var combined = existing
            combined.append(more)
            self.ensureBuffered(extra: max(0, extra - more.count), existing: combined, completion: completion)
        }
    }

    private func isClosed() -> Bool {
        lock.lock()
        let v = closed
        lock.unlock()
        return v
    }
}
