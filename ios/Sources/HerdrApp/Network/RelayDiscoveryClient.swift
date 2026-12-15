import Foundation

struct RemoteHost: Identifiable, Equatable {
    let hostId: String
    let name: String
    var id: String { hostId }
    var isHerdrTunnel: Bool { hostId.hasPrefix("herdr-") }
    var isDiagNode: Bool { hostId.hasPrefix("diag-") }
}

enum ConnectionState: Equatable {
    case disconnected
    case connecting
    case connected
    case error
}

struct RelayDiscoveryState: Equatable {
    var connectionState: ConnectionState = .disconnected
    var relayName: String = ""
    var resolvedRelayUrl: String = ""
    var hosts: [RemoteHost] = []
    var error: String? = nil
}

@MainActor
final class RelayDiscoveryClient: ObservableObject {
    @Published private(set) var state = RelayDiscoveryState()

    private let deviceName: String
    private let instanceId = UUID().uuidString
    private var activeConfig: PairingConfig?
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var generation: Int = 0
    private var hasEverConnected = false

    init(deviceName: String = "iOS Herdr") {
        self.deviceName = deviceName
    }

    func connect(config: PairingConfig) {
        guard config.isValid else {
            disconnect()
            return
        }
        generation += 1
        let gen = generation
        activeConfig = config
        hasEverConnected = false
        reconnectTask?.cancel()
        closeSocket()
        let desc = config.usesDynamicDiscovery ? "\(config.displayProfileName) (dynamic)" : config.relayUrl
        AppDiagnostics.shared.info("DISCOVERY", "connecting to \(desc)")
        state.connectionState = .connecting
        state.relayName = ""
        state.resolvedRelayUrl = ""
        state.hosts = []
        state.error = nil
        Task {
            await EndpointResolver.shared.invalidate(profileId: config.id)
            await openSocket(config: config, gen: gen, attempt: 0)
        }
    }

    func reconnectNowIfNeeded(reason: String, force: Bool = false) {
        guard let cfg = activeConfig, cfg.isValid else { return }
        if !force && state.connectionState == .connected && task != nil { return }
        AppDiagnostics.shared.info("DISCOVERY", "immediate reconnect (\(reason), force=\(force))")
        generation += 1
        let gen = generation
        hasEverConnected = false
        reconnectTask?.cancel()
        closeSocket()
        state.connectionState = .connecting
        state.error = nil
        Task {
            if force {
                await EndpointResolver.shared.invalidate(profileId: cfg.id)
            }
            await openSocket(config: cfg, gen: gen, attempt: 0)
        }
    }

    func disconnect() {
        generation += 1
        activeConfig = nil
        hasEverConnected = false
        reconnectTask?.cancel()
        closeSocket()
        state = RelayDiscoveryState(connectionState: .disconnected)
    }

    private func closeSocket() {
        pingTask?.cancel()
        pingTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
    }

    private func openSocket(config: PairingConfig, gen: Int, attempt: Int) async {
        guard gen == generation else { return }
        let resolvedUrl: String
        do {
            resolvedUrl = try await EndpointResolver.shared.resolve(config: config, forceRefresh: attempt > 0)
        } catch {
            guard gen == generation else { return }
            handleDisconnect(config: config, gen: gen, attempt: attempt, code: -1, reason: error.localizedDescription)
            return
        }
        guard gen == generation else { return }
        state.resolvedRelayUrl = resolvedUrl

        do {
            let req = try PinnedWebSocketFactory.makeRequest(config: config, resolvedUrl: resolvedUrl)
            let delegate = PinnedSessionDelegate(expectedPin: config.normalizedPin)
            let cfg = URLSessionConfiguration.ephemeral
            cfg.waitsForConnectivity = false
            let urlSession = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
            let wsTask = urlSession.webSocketTask(with: req)
            wsTask.maximumMessageSize = 16 * 1024 * 1024
            session = urlSession
            task = wsTask
            wsTask.resume()

            startPingLoop(wsTask: wsTask, gen: gen)
            receiveTask = Task { [weak self] in
                await self?.receiveLoop(wsTask: wsTask, config: config, gen: gen, attempt: attempt)
            }
        } catch {
            state.connectionState = .error
            state.error = error.localizedDescription
        }
    }

    private func startPingLoop(wsTask: URLSessionWebSocketTask, gen: Int) {
        pingTask?.cancel()
        pingTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                if Task.isCancelled { break }
                wsTask.sendPing { _ in }
            }
        }
    }

    private func receiveLoop(wsTask: URLSessionWebSocketTask, config: PairingConfig, gen: Int, attempt: Int) async {
        while !Task.isCancelled && gen == generation {
            do {
                let message = try await wsTask.receive()
                if case .data(let data) = message {
                    await handleFrame(wsTask: wsTask, config: config, data: data)
                }
            } catch {
                guard gen == generation else { return }
                let closeCode = wsTask.closeCode.rawValue
                let reason = wsTask.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? error.localizedDescription
                handleDisconnect(config: config, gen: gen, attempt: attempt, code: closeCode, reason: reason)
                return
            }
        }
    }

    private func handleFrame(wsTask: URLSessionWebSocketTask, config: PairingConfig, data: Data) async {
        guard let decoded = try? Frame.decode(data),
              case .control(let msg) = decoded,
              let type = msg["t"]?.stringValue else {
            return
        }

        switch type {
        case "auth_challenge":
            let nonce = msg["nonce"]?.stringValue ?? ""
            let required = msg["required"]?.boolValue ?? true
            if required && !nonce.isEmpty {
                let mac = Auth.hmacSha256Hex(secret: config.secret.trimmingCharacters(in: .whitespacesAndNewlines), nonce: nonce)
                let authFrame = Frame.encodeControl(["t": .string("auth_response"), "mac": .string(mac)])
                try? await wsTask.send(.data(authFrame))
            }
            let helloFrame = Frame.encodeControl([
                "t": .string("hello"),
                "role": .string("client"),
                "hostId": .string(""),
                "name": .string(deviceName),
                "wantsHosts": .bool(true),
                "wantsTopology": .bool(true),
                "clientInstanceId": .string(instanceId),
            ])
            try? await wsTask.send(.data(helloFrame))

        case "host_list_result":
            let rawHosts = msg["hosts"]?.arrayValue ?? []
            var parsed: [RemoteHost] = []
            for item in rawHosts {
                guard let m = item.mapValue,
                      let id = m["hostId"]?.stringValue, !id.isEmpty else { continue }
                if id.hasPrefix("diag-") { continue }
                let name = m["name"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? id
                parsed.append(RemoteHost(hostId: id, name: name))
            }
            parsed.sort { a, b in
                if a.isHerdrTunnel != b.isHerdrTunnel { return a.isHerdrTunnel }
                return a.name.lowercased() < b.name.lowercased()
            }
            if !hasEverConnected {
                hasEverConnected = true
                AppDiagnostics.shared.info("DISCOVERY", "connected; \(parsed.count) host(s) online")
            }
            state.connectionState = .connected
            state.hosts = parsed
            state.error = nil

        case "relay_topology":
            if let nodes = msg["nodes"]?.arrayValue {
                for node in nodes {
                    if let m = node.mapValue,
                       m["role"]?.stringValue == "relay",
                       let name = m["name"]?.stringValue, !name.isEmpty {
                        state.relayName = name
                        break
                    }
                }
            }

        case "error":
            let reason = msg["message"]?.stringValue ?? msg["code"]?.stringValue ?? "Relay 错误"
            state.error = reason

        default:
            break
        }
    }

    private func handleDisconnect(config: PairingConfig, gen: Int, attempt: Int, code: Int, reason: String) {
        let nextAttempt = hasEverConnected ? 0 : attempt + 1
        hasEverConnected = false
        Task { await EndpointResolver.shared.invalidate(profileId: config.id) }
        AppDiagnostics.shared.warn("DISCOVERY", "disconnected code=\(code) reason=\(reason)")

        if code == 4007 {
            state.connectionState = .disconnected
            state.error = "连接已被新实例接管"
            return
        }
        let fatalReject = (code == 4001 || code == 4002 || code == 4003)
        state.connectionState = fatalReject ? .error : .connecting
        if code == 4001 || code == 4003 {
            state.error = "认证失败（密钥错误）"
        } else if code == 4002 {
            state.error = "握手被拒绝: \(reason)"
        } else {
            state.error = reason.isEmpty ? "连接断开，正在重连..." : reason
        }
        if fatalReject { return }

        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            let backoffSec = min(8.0, 1.0 * Double(nextAttempt + 1))
            try? await Task.sleep(nanoseconds: UInt64(backoffSec * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.generation == gen, self.activeConfig == config else { return }
                self.closeSocket()
                Task { await self.openSocket(config: config, gen: gen, attempt: nextAttempt) }
            }
        }
    }

    /// One-shot host list query for non-disruptive background profile preview in Radial Quick Switcher.
    static func fetchHostsOnce(config: PairingConfig, timeoutSeconds: Double = 5.0) async -> [RemoteHost] {
        guard config.isValid else { return [] }
        guard let resolvedUrl = try? await EndpointResolver.shared.resolve(config: config),
              let req = try? PinnedWebSocketFactory.makeRequest(config: config, resolvedUrl: resolvedUrl) else {
            return []
        }

        let delegate = PinnedSessionDelegate(expectedPin: config.normalizedPin)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false
        let urlSession = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        let wsTask = urlSession.webSocketTask(with: req)
        wsTask.maximumMessageSize = 4 * 1024 * 1024
        wsTask.resume()

        defer {
            wsTask.cancel(with: .normalClosure, reason: nil)
            urlSession.invalidateAndCancel()
        }

        let instanceId = UUID().uuidString
        let deadline = Date().addingTimeInterval(timeoutSeconds)

        let receiveTask = Task<[RemoteHost], Never> {
            while !Task.isCancelled && Date() < deadline {
                guard let msg = try? await wsTask.receive(),
                      case .data(let data) = msg,
                      let decoded = try? Frame.decode(data),
                      case .control(let map) = decoded,
                      let type = map["t"]?.stringValue else {
                    break
                }
                switch type {
                case "auth_challenge":
                    let nonce = map["nonce"]?.stringValue ?? ""
                    let required = map["required"]?.boolValue ?? true
                    if required && !nonce.isEmpty {
                        let mac = Auth.hmacSha256Hex(
                            secret: config.secret.trimmingCharacters(in: .whitespacesAndNewlines),
                            nonce: nonce
                        )
                        try? await wsTask.send(.data(Frame.encodeControl([
                            "t": .string("auth_response"),
                            "mac": .string(mac),
                        ])))
                    }
                    try? await wsTask.send(.data(Frame.encodeControl([
                        "t": .string("hello"),
                        "role": .string("client"),
                        "hostId": .string(""),
                        "name": .string("iOS QuickSwitch"),
                        "wantsHosts": .bool(true),
                        "wantsTopology": .bool(false),
                        "clientInstanceId": .string(instanceId),
                    ])))
                case "host_list_result":
                    let rawHosts = map["hosts"]?.arrayValue ?? []
                    var parsed: [RemoteHost] = []
                    for item in rawHosts {
                        guard let m = item.mapValue,
                              let id = m["hostId"]?.stringValue, !id.isEmpty,
                              id.hasPrefix("herdr-") else { continue }
                        let name = m["name"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? id
                        parsed.append(RemoteHost(hostId: id, name: name))
                    }
                    parsed.sort { $0.name.lowercased() < $1.name.lowercased() }
                    return parsed
                case "error":
                    return []
                default:
                    continue
                }
            }
            return []
        }

        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            wsTask.cancel(with: .normalClosure, reason: nil)
            receiveTask.cancel()
        }
        let hosts = await receiveTask.value
        timeoutTask.cancel()
        return hosts
    }
}
