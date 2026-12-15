import Foundation

struct DownloadedFileMeta {
    let name: String
    let size: Int64
    let mime: String
}

struct SmartSnapshotResult {
    let notModified: Bool
    let etag: String?
    let snapshot: HerdrSnapshot?
}

struct SmartPaneReadResult {
    let notModified: Bool
    let etag: String?
    let read: PaneReadResult?
}

struct SmartAgentChatResult {
    let notModified: Bool
    let etag: String?
    let snapshot: AgentChatSnapshot?
}

struct PaneWidthStatus {
    let cols: Int
    let desktopCols: Int
    let mobileActive: Bool
}

enum TunnelError: Error, LocalizedError {
    case closed(String)
    case timeout(String)
    case remote(String)

    var errorDescription: String? {
        switch self {
        case .closed(let m): return m
        case .timeout(let m): return m
        case .remote(let m): return m
        }
    }
}

/// Persistent WebSocket bound to a specific `herdr-*` host, multiplexing
/// `herdr` NDJSON RPCs, chunked `upload` image transfers, and streaming `download`
/// file transfers over the Elixir Relay binary stream protocol.
actor HerdrTunnelClient {
    let hostId: String
    private let config: PairingConfig
    private let enablePing: Bool
    private let instanceId = UUID().uuidString

    private var session: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var seq: UInt64 = 1
    private var nextStreamId: UInt32 = 1
    private var closed = false
    private var isReady = false
    private var smartRpcSupported = true
    private var readyWaiters: [CheckedContinuation<Void, Error>] = []

    private struct PendingRpc {
        var openWaiter: CheckedContinuation<Void, Error>?
        var responseWaiter: CheckedContinuation<String, Error>?
        var buffer = Data()
        var opened = false
    }

    private struct PendingSmartRpc {
        var openWaiter: CheckedContinuation<Void, Error>?
        var rawWaiter: CheckedContinuation<Data, Error>?
        var buffer = Data()
        var opened = false
    }

    private final class PendingDownload {
        let destURL: URL
        let onProgress: @Sendable (Int64, Int64) -> Void
        var openWaiter: CheckedContinuation<Void, Error>?
        var doneWaiter: CheckedContinuation<DownloadedFileMeta, Error>?
        var opened = false
        var headerParsed = false
        var headerBuf = Data()
        var meta: DownloadedFileMeta?
        var fileHandle: FileHandle?
        var received: Int64 = 0

        init(destURL: URL, onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
            self.destURL = destURL
            self.onProgress = onProgress
        }
    }

    private var pendingRpcs: [UInt32: PendingRpc] = [:]
    private var pendingSmartRpcs: [UInt32: PendingSmartRpc] = [:]
    private var pendingDownloads: [UInt32: PendingDownload] = [:]
    private var inputTail: Task<Void, Never>?

    init(config: PairingConfig, hostId: String, enablePing: Bool = true) {
        self.config = config
        self.hostId = hostId
        self.enablePing = enablePing
        Task { await self.startSocket() }
    }

    var isClosed: Bool { closed }

    func close() {
        guard !closed else { return }
        failAll(TunnelError.closed("隧道已关闭"))
        pingTask?.cancel()
        pingTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        session?.invalidateAndCancel()
        session = nil
    }

    // MARK: - High-level Herdr RPCs

    func snapshot() async throws -> HerdrSnapshot {
        let data = try await callHerdr(method: "session.snapshot", params: [:])
        return try HerdrParser.parseSnapshot(jsonData: data)
    }

    func snapshotSmart(ifNoneMatch: String?) async throws -> SmartSnapshotResult {
        let (notMod, etag, data) = try await callHerdrSmart(method: "session.snapshot", params: [:], ifNoneMatch: ifNoneMatch)
        if notMod {
            return SmartSnapshotResult(notModified: true, etag: etag, snapshot: nil)
        }
        guard let data else { throw TunnelError.remote("Herdr 返回空 snapshot") }
        return SmartSnapshotResult(notModified: false, etag: etag, snapshot: try HerdrParser.parseSnapshot(jsonData: data))
    }

    func readPaneSmart(
        paneId: String,
        source: String,
        stripAnsi: Bool,
        lines: Int?,
        ifNoneMatch: String?
    ) async throws -> SmartPaneReadResult {
        var params: [String: Any] = [
            "pane_id": paneId,
            "source": source,
            "format": stripAnsi ? "text" : "ansi",
            "strip_ansi": stripAnsi,
        ]
        if let lines, source == "recent" {
            params["lines"] = lines
        }
        let (notMod, etag, data) = try await callHerdrSmart(method: "pane.read", params: params, ifNoneMatch: ifNoneMatch)
        if notMod {
            return SmartPaneReadResult(notModified: true, etag: etag, read: nil)
        }
        guard let data else { throw TunnelError.remote("Herdr 返回空终端内容") }
        return SmartPaneReadResult(notModified: false, etag: etag, read: try HerdrParser.parsePaneRead(jsonData: data))
    }

    func readVisible(paneId: String) async throws -> PaneReadResult {
        let data = try await callHerdr(method: "pane.read", params: [
            "pane_id": paneId,
            "source": "visible",
            "format": "ansi",
            "strip_ansi": false,
        ])
        return try HerdrParser.parsePaneRead(jsonData: data)
    }

    func readRecentAnsi(paneId: String, lines: Int = 300) async throws -> PaneReadResult {
        let data = try await callHerdr(method: "pane.read", params: [
            "pane_id": paneId,
            "source": "recent",
            "format": "ansi",
            "strip_ansi": false,
            "lines": lines,
        ])
        return try HerdrParser.parsePaneRead(jsonData: data)
    }

    func readRecent(paneId: String, lines: Int = 600) async throws -> PaneReadResult {
        let data = try await callHerdr(method: "pane.read", params: [
            "pane_id": paneId,
            "source": "recent",
            "format": "text",
            "strip_ansi": true,
            "lines": lines,
        ])
        return try HerdrParser.parsePaneRead(jsonData: data)
    }

    func sendText(paneId: String, text: String, pressEnter: BooleanLiteralType = true) async throws {
        if !text.isEmpty {
            let d = try await callHerdr(method: "pane.send_input", params: ["pane_id": paneId, "text": text])
            if let root = try JSONSerialization.jsonObject(with: d) as? [String: Any] {
                try HerdrParser.checkOk(root)
            }
        }
        if pressEnter {
            let d = try await callHerdr(method: "pane.send_input", params: ["pane_id": paneId, "keys": ["enter"]])
            if let root = try JSONSerialization.jsonObject(with: d) as? [String: Any] {
                try HerdrParser.checkOk(root)
            }
        }
    }

    func sendKeys(paneId: String, keys: [String]) async throws {
        guard !keys.isEmpty else { return }
        let d = try await callHerdr(method: "pane.send_input", params: ["pane_id": paneId, "keys": keys])
        if let root = try JSONSerialization.jsonObject(with: d) as? [String: Any] {
            try HerdrParser.checkOk(root)
        }
    }

    func createWorkspace(label: String? = nil, cwd: String? = nil) async throws -> String? {
        var params: [String: Any] = ["focus": false]
        if let l = label?.trimmingCharacters(in: .whitespacesAndNewlines), !l.isEmpty {
            params["label"] = l
        }
        if let c = cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty {
            params["cwd"] = c
        }
        let d = try await callHerdr(method: "workspace.create", params: params)
        if let root = try JSONSerialization.jsonObject(with: d) as? [String: Any] {
            try HerdrParser.checkOk(root)
            if let result = root["result"] as? [String: Any] {
                if let pane = result["pane"] as? [String: Any], let pid = pane["pane_id"] as? String, !pid.isEmpty {
                    return pid
                }
                if let pid = result["pane_id"] as? String, !pid.isEmpty {
                    return pid
                }
            }
        }
        return nil
    }

    func renameWorkspace(workspaceId: String, label: String) async throws {
        let d = try await callHerdr(method: "workspace.rename", params: [
            "workspace_id": workspaceId,
            "label": label.trimmingCharacters(in: .whitespacesAndNewlines),
        ])
        if let root = try JSONSerialization.jsonObject(with: d) as? [String: Any] {
            try HerdrParser.checkOk(root)
        }
    }

    func createTab(workspaceId: String, label: String? = nil, cwd: String? = nil) async throws -> String? {
        var params: [String: Any] = [
            "workspace_id": workspaceId,
            "focus": false,
        ]
        if let l = label?.trimmingCharacters(in: .whitespacesAndNewlines), !l.isEmpty {
            params["label"] = l
        }
        if let c = cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty {
            params["cwd"] = c
        }
        let d = try await callHerdr(method: "tab.create", params: params)
        if let root = try JSONSerialization.jsonObject(with: d) as? [String: Any] {
            try HerdrParser.checkOk(root)
            if let result = root["result"] as? [String: Any] {
                if let pane = result["pane"] as? [String: Any], let pid = pane["pane_id"] as? String, !pid.isEmpty {
                    return pid
                }
                if let pid = result["pane_id"] as? String, !pid.isEmpty {
                    return pid
                }
                if let tab = result["tab"] as? [String: Any], let tid = tab["tab_id"] as? String, !tid.isEmpty {
                    return tid
                }
            }
        }
        return nil
    }

    func renameTabOrPane(tabId: String?, paneId: String, label: String) async throws {
        let cleaned = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let d: Data
        if let tabId, !tabId.isEmpty {
            d = try await callHerdr(method: "tab.rename", params: [
                "tab_id": tabId,
                "label": cleaned,
            ])
        } else {
            d = try await callHerdr(method: "pane.rename", params: [
                "pane_id": paneId,
                "label": cleaned,
            ])
        }
        if let root = try JSONSerialization.jsonObject(with: d) as? [String: Any] {
            try HerdrParser.checkOk(root)
        }
    }

    func closeWorkspace(workspaceId: String) async throws {
        let d = try await callHerdr(method: "workspace.close", params: [
            "workspace_id": workspaceId,
        ])
        if let root = try JSONSerialization.jsonObject(with: d) as? [String: Any] {
            try HerdrParser.checkOk(root)
        }
    }

    func closeTabOrPane(tabId: String?, paneId: String) async throws {
        let d: Data
        if let tabId, !tabId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            d = try await callHerdr(method: "tab.close", params: [
                "tab_id": tabId,
            ])
        } else {
            d = try await callHerdr(method: "pane.close", params: [
                "pane_id": paneId,
            ])
        }
        if let root = try JSONSerialization.jsonObject(with: d) as? [String: Any] {
            try HerdrParser.checkOk(root)
        }
    }

    func readAgentChatSmart(
        paneId: String,
        limit: Int = 24,
        ifNoneMatch: String? = nil
    ) async throws -> SmartAgentChatResult {
        try await awaitReady()
        guard let ws = wsTask, !closed else { throw TunnelError.closed("隧道已断开") }

        var reqObj: [String: Any] = [
            "pane_id": paneId,
            "limit": limit,
            "gzip": true,
        ]
        if let etag = ifNoneMatch, !etag.isEmpty {
            reqObj["if_none_match"] = etag
        }
        var reqData = try JSONSerialization.data(withJSONObject: reqObj)
        reqData.append(0x0A)

        let streamId = allocateStreamId()
        pendingSmartRpcs[streamId] = PendingSmartRpc()
        defer { pendingSmartRpcs.removeValue(forKey: streamId) }

        try await ws.send(.data(Frame.encodeStreamOpen(streamId: streamId, target: "agent-chat")))
        try await waitForSmartOpen(streamId: streamId)
        try await ws.send(.data(Frame.encodeStreamData(streamId: streamId, data: reqData)))
        try await ws.send(.data(Frame.encodeStreamHalfClose(streamId: streamId)))

        let raw = try await waitForSmartRaw(streamId: streamId)
        let nl = raw.firstIndex(of: 0x0A)
        let headerSlice = nl.map { raw[..<$0] } ?? raw[...]
        guard let header = try JSONSerialization.jsonObject(with: Data(headerSlice)) as? [String: Any] else {
            throw TunnelError.remote("无效的 agent-chat 响应头")
        }
        if let err = header["error"] as? String, !err.isEmpty {
            throw TunnelError.remote(err)
        }
        let etag = (header["etag"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if (header["not_modified"] as? Bool) == true {
            return SmartAgentChatResult(notModified: true, etag: etag, snapshot: nil)
        }
        let bodyData: Data
        if let nl, raw.index(after: nl) < raw.endIndex {
            bodyData = Data(raw[raw.index(after: nl)...])
        } else {
            bodyData = Data()
        }
        let decoded = ((header["gzip"] as? Bool) == true) ? try GzipDecoder.gunzip(bodyData) : bodyData
        return SmartAgentChatResult(
            notModified: false,
            etag: etag,
            snapshot: try AgentChatParser.parse(jsonData: decoded)
        )
    }

    // MARK: - Upload & Download Streams

    func uploadImage(bytes: Data, mime: String, name: String) async throws -> String {
        try await awaitReady()
        guard let ws = wsTask, !closed else { throw TunnelError.closed("隧道已断开") }

        let streamId = allocateStreamId()
        pendingRpcs[streamId] = PendingRpc()
        defer { pendingRpcs.removeValue(forKey: streamId) }

        try await ws.send(.data(Frame.encodeStreamOpen(streamId: streamId, target: "upload")))
        try await waitForRpcOpen(streamId: streamId)

        let headerDict: [String: Any] = ["mime": mime, "name": name]
        var headerData = try JSONSerialization.data(withJSONObject: headerDict)
        headerData.append(0x0A)
        try await ws.send(.data(Frame.encodeStreamData(streamId: streamId, data: headerData)))

        let chunkSize = 64 * 1024
        var offset = 0
        while offset < bytes.count {
            let end = min(bytes.count, offset + chunkSize)
            let chunk = Data(bytes[offset..<end])
            try await ws.send(.data(Frame.encodeStreamData(streamId: streamId, data: chunk)))
            offset = end
        }
        try await ws.send(.data(Frame.encodeStreamHalfClose(streamId: streamId)))

        let line = try await waitForRpcResponse(streamId: streamId)
        guard let json = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            throw TunnelError.remote("远端上传响应格式无效")
        }
        guard (json["ok"] as? Bool) == true, let path = json["path"] as? String, !path.isEmpty else {
            let msg = (json["error"] as? String) ?? "远端保存图片失败"
            throw TunnelError.remote(msg)
        }
        return path
    }

    func downloadFile(
        remotePath: String,
        destURL: URL,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> DownloadedFileMeta {
        try await awaitReady()
        guard let ws = wsTask, !closed else { throw TunnelError.closed("隧道已断开") }

        let streamId = allocateStreamId()
        let dl = PendingDownload(destURL: destURL, onProgress: onProgress)
        pendingDownloads[streamId] = dl
        defer { pendingDownloads.removeValue(forKey: streamId) }

        try await ws.send(.data(Frame.encodeStreamOpen(streamId: streamId, target: "download")))
        try await waitForDownloadOpen(streamId: streamId)

        var reqData = try JSONSerialization.data(withJSONObject: ["path": remotePath])
        reqData.append(0x0A)
        try await ws.send(.data(Frame.encodeStreamData(streamId: streamId, data: reqData)))
        try await ws.send(.data(Frame.encodeStreamHalfClose(streamId: streamId)))

        return try await waitForDownloadDone(streamId: streamId)
    }

    func getPaneWidthStatus(paneId: String) async throws -> PaneWidthStatus {
        try await callPaneWidth(["action": "status", "pane_id": paneId])
    }

    func setPaneWidth(paneId: String, cols: Int) async throws -> PaneWidthStatus {
        try await callPaneWidth(["action": "set", "pane_id": paneId, "cols": cols])
    }

    func restorePaneWidth(paneId: String) async throws -> PaneWidthStatus {
        try await callPaneWidth(["action": "restore", "pane_id": paneId])
    }

    private func callPaneWidth(_ body: [String: Any]) async throws -> PaneWidthStatus {
        try await awaitReady()
        guard let ws = wsTask, !closed else { throw TunnelError.closed("隧道已断开") }

        var reqData = try JSONSerialization.data(withJSONObject: body)
        reqData.append(0x0A)

        let streamId = allocateStreamId()
        pendingRpcs[streamId] = PendingRpc()
        defer { pendingRpcs.removeValue(forKey: streamId) }

        try await ws.send(.data(Frame.encodeStreamOpen(streamId: streamId, target: "pane-width")))
        try await waitForRpcOpen(streamId: streamId)
        try await ws.send(.data(Frame.encodeStreamData(streamId: streamId, data: reqData)))
        try await ws.send(.data(Frame.encodeStreamHalfClose(streamId: streamId)))

        let line = try await waitForRpcResponse(streamId: streamId)
        guard let json = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            throw TunnelError.remote("调整终端宽度响应无效")
        }
        guard (json["ok"] as? Bool) == true else {
            throw TunnelError.remote((json["error"] as? String) ?? "调整终端宽度失败")
        }
        return PaneWidthStatus(
            cols: (json["cols"] as? NSNumber)?.intValue ?? 0,
            desktopCols: (json["desktop_cols"] as? NSNumber)?.intValue ?? 0,
            mobileActive: (json["mobile_active"] as? Bool) ?? false
        )
    }

    // MARK: - Internal RPC Engine

    private func callHerdr(method: String, params: [String: Any]) async throws -> Data {
        try await awaitReady()
        guard let ws = wsTask, !closed else { throw TunnelError.closed("隧道已断开") }

        let id = "i\(seq)"
        seq += 1
        var reqData = try JSONSerialization.data(withJSONObject: [
            "id": id,
            "method": method,
            "params": params,
        ])
        reqData.append(0x0A)

        let streamId = allocateStreamId()
        pendingRpcs[streamId] = PendingRpc()
        defer { pendingRpcs.removeValue(forKey: streamId) }

        try await ws.send(.data(Frame.encodeStreamOpen(streamId: streamId, target: "herdr")))
        try await waitForRpcOpen(streamId: streamId)
        try await ws.send(.data(Frame.encodeStreamData(streamId: streamId, data: reqData)))
        try await ws.send(.data(Frame.encodeStreamHalfClose(streamId: streamId)))

        let line = try await waitForRpcResponse(streamId: streamId)
        return Data(line.utf8)
    }

    private func callHerdrSmart(method: String, params: [String: Any], ifNoneMatch: String?) async throws -> (Bool, String?, Data?) {
        if !smartRpcSupported {
            let data = try await callHerdr(method: method, params: params)
            return (false, nil, data)
        }
        try await awaitReady()
        guard let ws = wsTask, !closed else { throw TunnelError.closed("隧道已断开") }

        let id = "i\(seq)"
        seq += 1
        var envelope: [String: Any] = [
            "req": ["id": id, "method": method, "params": params],
            "gzip": true,
        ]
        if let etag = ifNoneMatch, !etag.isEmpty {
            envelope["if_none_match"] = etag
        }
        var envData = try JSONSerialization.data(withJSONObject: envelope)
        envData.append(0x0A)

        let streamId = allocateStreamId()
        pendingSmartRpcs[streamId] = PendingSmartRpc()
        defer { pendingSmartRpcs.removeValue(forKey: streamId) }

        try await ws.send(.data(Frame.encodeStreamOpen(streamId: streamId, target: "herdr-smart")))
        do {
            try await waitForSmartOpen(streamId: streamId)
        } catch {
            if error.localizedDescription.lowercased().contains("unsupported tunnel target") {
                smartRpcSupported = false
                let data = try await callHerdr(method: method, params: params)
                return (false, nil, data)
            }
            throw error
        }

        try await ws.send(.data(Frame.encodeStreamData(streamId: streamId, data: envData)))
        try await ws.send(.data(Frame.encodeStreamHalfClose(streamId: streamId)))

        let raw = try await waitForSmartRaw(streamId: streamId)
        let nl = raw.firstIndex(of: 0x0A)
        let headerSlice = nl.map { raw[..<$0] } ?? raw[...]
        guard let header = try JSONSerialization.jsonObject(with: Data(headerSlice)) as? [String: Any] else {
            throw TunnelError.remote("无效的 smart RPC 响应头")
        }
        if let err = header["error"] as? String, !err.isEmpty {
            throw TunnelError.remote(err)
        }
        let etag = (header["etag"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if (header["not_modified"] as? Bool) == true {
            return (true, etag, nil)
        }
        let bodyData: Data
        if let nl, raw.index(after: nl) < raw.endIndex {
            bodyData = Data(raw[raw.index(after: nl)...])
        } else {
            bodyData = Data()
        }
        let decoded = ((header["gzip"] as? Bool) == true) ? try GzipDecoder.gunzip(bodyData) : bodyData
        return (false, etag, decoded)
    }

    private func allocateStreamId() -> UInt32 {
        let id = nextStreamId
        nextStreamId &+= 1
        if nextStreamId == 0 { nextStreamId = 1 }
        return id
    }

    private func startSocket() async {
        do {
            let resolvedUrl = try await EndpointResolver.shared.resolve(config: config)
            if closed { return }
            let req = try PinnedWebSocketFactory.makeRequest(config: config, resolvedUrl: resolvedUrl)
            let delegate = PinnedSessionDelegate(expectedPin: config.normalizedPin)
            let cfg = URLSessionConfiguration.ephemeral
            cfg.waitsForConnectivity = false
            let urlSession = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
            let ws = urlSession.webSocketTask(with: req)
            ws.maximumMessageSize = 16 * 1024 * 1024
            session = urlSession
            wsTask = ws
            ws.resume()

            if enablePing {
                pingTask = Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 20_000_000_000)
                        if Task.isCancelled { break }
                        ws.sendPing { _ in }
                    }
                }
            }

            receiveTask = Task { [weak self] in
                await self?.receiveLoop(ws: ws)
            }
        } catch {
            await EndpointResolver.shared.invalidate(profileId: config.id)
            failAll(error)
        }
    }

    private func receiveLoop(ws: URLSessionWebSocketTask) async {
        while !Task.isCancelled && !closed {
            do {
                let message = try await ws.receive()
                if case .data(let data) = message {
                    await handleIncoming(ws: ws, data: data)
                }
            } catch {
                AppDiagnostics.shared.warn("TUNNEL", "closed host=\(hostId) err=\(error.localizedDescription)")
                failAll(TunnelError.closed("隧道已断开: \(error.localizedDescription)"))
                return
            }
        }
    }

    private func handleIncoming(ws: URLSessionWebSocketTask, data: Data) async {
        guard let decoded = try? Frame.decode(data) else { return }
        switch decoded {
        case .control(let msg):
            await handleControl(ws: ws, msg: msg)

        case .streamOpenOk(let sid):
            if var rpc = pendingRpcs[sid] {
                rpc.opened = true
                let w = rpc.openWaiter
                rpc.openWaiter = nil
                pendingRpcs[sid] = rpc
                w?.resume()
            }
            if var smart = pendingSmartRpcs[sid] {
                smart.opened = true
                let w = smart.openWaiter
                smart.openWaiter = nil
                pendingSmartRpcs[sid] = smart
                w?.resume()
            }
            if let dl = pendingDownloads[sid] {
                dl.opened = true
                let w = dl.openWaiter
                dl.openWaiter = nil
                w?.resume()
            }

        case .streamError(let sid, let reason):
            let err = TunnelError.remote("Herdr 通道错误: \(reason)")
            if let rpc = pendingRpcs.removeValue(forKey: sid) {
                rpc.openWaiter?.resume(throwing: err)
                rpc.responseWaiter?.resume(throwing: err)
            }
            if let smart = pendingSmartRpcs.removeValue(forKey: sid) {
                smart.openWaiter?.resume(throwing: err)
                smart.rawWaiter?.resume(throwing: err)
            }
            if let dl = pendingDownloads.removeValue(forKey: sid) {
                cleanupDownload(dl, deleteFile: true)
                dl.openWaiter?.resume(throwing: err)
                dl.doneWaiter?.resume(throwing: err)
            }

        case .streamData(let sid, let chunk):
            if let dl = pendingDownloads[sid] {
                appendDownloadChunk(dl, sid: sid, chunk: chunk)
                return
            }
            if var smart = pendingSmartRpcs[sid] {
                smart.buffer.append(chunk)
                pendingSmartRpcs[sid] = smart
                return
            }
            if var rpc = pendingRpcs[sid] {
                rpc.buffer.append(chunk)
                if let nl = rpc.buffer.firstIndex(of: 0x0A),
                   let line = String(data: rpc.buffer[..<nl], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !line.isEmpty,
                   let waiter = rpc.responseWaiter {
                    rpc.responseWaiter = nil
                    pendingRpcs[sid] = rpc
                    waiter.resume(returning: line)
                    try? await ws.send(.data(Frame.encodeStreamClose(streamId: sid)))
                } else {
                    pendingRpcs[sid] = rpc
                }
            }

        case .streamHalfClose(let sid), .streamClose(let sid):
            if let dl = pendingDownloads.removeValue(forKey: sid) {
                finishDownload(dl)
                return
            }
            if var smart = pendingSmartRpcs[sid] {
                let w = smart.rawWaiter
                smart.rawWaiter = nil
                pendingSmartRpcs[sid] = smart
                if !smart.buffer.isEmpty {
                    w?.resume(returning: smart.buffer)
                } else {
                    let err = TunnelError.remote("Herdr 返回空响应")
                    smart.openWaiter?.resume(throwing: err)
                    w?.resume(throwing: err)
                }
                return
            }
            if var rpc = pendingRpcs[sid] {
                let text = String(data: rpc.buffer, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let waiter = rpc.responseWaiter
                rpc.responseWaiter = nil
                pendingRpcs[sid] = rpc
                if !text.isEmpty {
                    let firstLine = text.split(separator: "\n").first.map(String.init) ?? text
                    waiter?.resume(returning: firstLine)
                } else {
                    let err = TunnelError.remote("Herdr 返回空响应")
                    rpc.openWaiter?.resume(throwing: err)
                    waiter?.resume(throwing: err)
                }
            }

        default:
            break
        }
    }

    private func handleControl(ws: URLSessionWebSocketTask, msg: [String: MsgValue]) async {
        switch msg["t"]?.stringValue {
        case "auth_challenge":
            let nonce = msg["nonce"]?.stringValue ?? ""
            let required = msg["required"]?.boolValue ?? true
            if required && !nonce.isEmpty {
                let mac = Auth.hmacSha256Hex(secret: config.secret.trimmingCharacters(in: .whitespacesAndNewlines), nonce: nonce)
                try? await ws.send(.data(Frame.encodeControl(["t": .string("auth_response"), "mac": .string(mac)])))
            }
            let hello = Frame.encodeControl([
                "t": .string("hello"),
                "role": .string("client"),
                "hostId": .string(hostId),
                "name": .string("iOS Herdr"),
                "wantsHosts": .bool(true),
                "wantsTopology": .bool(false),
                "clientInstanceId": .string(instanceId),
            ])
            try? await ws.send(.data(hello))

        case "host_list_result":
            if !isReady {
                isReady = true
                AppDiagnostics.shared.info("TUNNEL", "ready host=\(hostId)")
                let waiters = readyWaiters
                readyWaiters.removeAll()
                for w in waiters { w.resume() }
            }

        case "error":
            let detail = msg["message"]?.stringValue ?? msg["code"]?.stringValue ?? "Relay 错误"
            failAll(TunnelError.remote(detail))

        default:
            break
        }
    }

    private func appendDownloadChunk(_ dl: PendingDownload, sid: UInt32, chunk: Data) {
        if !dl.headerParsed {
            if let nl = chunk.firstIndex(of: 0x0A) {
                dl.headerBuf.append(chunk[..<nl])
                dl.headerParsed = true
                guard let headerLine = String(data: dl.headerBuf, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      let json = try? JSONSerialization.jsonObject(with: Data(headerLine.utf8)) as? [String: Any] else {
                    failDownload(sid: sid, dl: dl, err: TunnelError.remote("下载响应头无效"))
                    return
                }
                guard (json["ok"] as? Bool) == true else {
                    let msg = (json["error"] as? String) ?? "远端拒绝下载该文件"
                    failDownload(sid: sid, dl: dl, err: TunnelError.remote(msg))
                    return
                }
                let meta = DownloadedFileMeta(
                    name: (json["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? dl.destURL.lastPathComponent,
                    size: (json["size"] as? NSNumber)?.int64Value ?? -1,
                    mime: (json["mime"] as? String) ?? "application/octet-stream"
                )
                dl.meta = meta
                FileManager.default.createFile(atPath: dl.destURL.path, contents: nil)
                dl.fileHandle = try? FileHandle(forWritingTo: dl.destURL)

                let bodyStart = chunk.index(after: nl)
                if bodyStart < chunk.endIndex {
                    let body = Data(chunk[bodyStart...])
                    dl.fileHandle?.write(body)
                    dl.received += Int64(body.count)
                    dl.onProgress(dl.received, meta.size)
                }
            } else {
                dl.headerBuf.append(chunk)
            }
        } else {
            dl.fileHandle?.write(chunk)
            dl.received += Int64(chunk.count)
            dl.onProgress(dl.received, dl.meta?.size ?? -1)
        }
    }

    private func finishDownload(_ dl: PendingDownload) {
        cleanupDownload(dl, deleteFile: false)
        if let meta = dl.meta {
            dl.doneWaiter?.resume(returning: meta)
            dl.doneWaiter = nil
        } else {
            let raw = String(data: dl.headerBuf, encoding: .utf8) ?? ""
            let msg = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])?["error"] as? String
            dl.doneWaiter?.resume(throwing: TunnelError.remote(msg ?? "远端返回空下载响应"))
            dl.doneWaiter = nil
        }
    }

    private func failDownload(sid: UInt32, dl: PendingDownload, err: Error) {
        pendingDownloads.removeValue(forKey: sid)
        cleanupDownload(dl, deleteFile: true)
        dl.openWaiter?.resume(throwing: err)
        dl.openWaiter = nil
        dl.doneWaiter?.resume(throwing: err)
        dl.doneWaiter = nil
    }

    private func cleanupDownload(_ dl: PendingDownload, deleteFile: Bool) {
        try? dl.fileHandle?.close()
        dl.fileHandle = nil
        if deleteFile {
            try? FileManager.default.removeItem(at: dl.destURL)
        }
    }

    private func awaitReady() async throws {
        if closed { throw TunnelError.closed("隧道已断开") }
        if isReady { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            if closed {
                cont.resume(throwing: TunnelError.closed("隧道已断开"))
            } else if isReady {
                cont.resume()
            } else {
                readyWaiters.append(cont)
            }
        }
    }

    private func waitForRpcOpen(streamId: UInt32) async throws {
        if pendingRpcs[streamId]?.opened == true { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            if pendingRpcs[streamId]?.opened == true {
                cont.resume()
            } else if var rpc = pendingRpcs[streamId] {
                rpc.openWaiter = cont
                pendingRpcs[streamId] = rpc
            } else {
                cont.resume(throwing: TunnelError.closed("流已取消"))
            }
        }
    }

    private func waitForRpcResponse(streamId: UInt32) async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            if var rpc = pendingRpcs[streamId] {
                if let nl = rpc.buffer.firstIndex(of: 0x0A),
                   let line = String(data: rpc.buffer[..<nl], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !line.isEmpty {
                    cont.resume(returning: line)
                } else {
                    rpc.responseWaiter = cont
                    pendingRpcs[streamId] = rpc
                }
            } else {
                cont.resume(throwing: TunnelError.closed("流已关闭"))
            }
        }
    }

    private func waitForDownloadOpen(streamId: UInt32) async throws {
        if pendingDownloads[streamId]?.opened == true { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            if pendingDownloads[streamId]?.opened == true {
                cont.resume()
            } else if let dl = pendingDownloads[streamId] {
                dl.openWaiter = cont
            } else {
                cont.resume(throwing: TunnelError.closed("下载流已取消"))
            }
        }
    }

    private func waitForDownloadDone(streamId: UInt32) async throws -> DownloadedFileMeta {
        try await withCheckedThrowingContinuation { cont in
            if let dl = pendingDownloads[streamId] {
                dl.doneWaiter = cont
            } else {
                cont.resume(throwing: TunnelError.closed("下载流已关闭"))
            }
        }
    }

    private func waitForSmartOpen(streamId: UInt32) async throws {
        if pendingSmartRpcs[streamId]?.opened == true { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            if pendingSmartRpcs[streamId]?.opened == true {
                cont.resume()
            } else if var smart = pendingSmartRpcs[streamId] {
                smart.openWaiter = cont
                pendingSmartRpcs[streamId] = smart
            } else {
                cont.resume(throwing: TunnelError.closed("流已取消"))
            }
        }
    }

    private func waitForSmartRaw(streamId: UInt32) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            if var smart = pendingSmartRpcs[streamId] {
                smart.rawWaiter = cont
                pendingSmartRpcs[streamId] = smart
            } else {
                cont.resume(throwing: TunnelError.closed("流已关闭"))
            }
        }
    }

    private func failAll(_ error: Error) {
        closed = true
        let rWaiters = readyWaiters
        readyWaiters.removeAll()
        for w in rWaiters { w.resume(throwing: error) }

        let rpcs = pendingRpcs
        pendingRpcs.removeAll()
        for (_, rpc) in rpcs {
            rpc.openWaiter?.resume(throwing: error)
            rpc.responseWaiter?.resume(throwing: error)
        }

        let smarts = pendingSmartRpcs
        pendingSmartRpcs.removeAll()
        for (_, s) in smarts {
            s.openWaiter?.resume(throwing: error)
            s.rawWaiter?.resume(throwing: error)
        }

        let dls = pendingDownloads
        pendingDownloads.removeAll()
        for (_, dl) in dls {
            cleanupDownload(dl, deleteFile: true)
            dl.openWaiter?.resume(throwing: error)
            dl.doneWaiter?.resume(throwing: error)
        }
    }
}
