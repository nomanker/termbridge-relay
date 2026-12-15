import XCTest
@testable import HerdrCore

final class HerdrCoreTests: XCTestCase {
    func testMessagePackAndFrameRoundTrip() throws {
        let control: [String: MsgValue] = [
            "t": .string("hello"),
            "role": .string("client"),
            "hostId": .string("herdr-mac-01"),
            "wantsHosts": .bool(true),
            "count": .int(42),
            "items": .array([.string("a"), .string("b")]),
        ]
        let encoded = Frame.encodeControl(control)
        XCTAssertEqual(encoded.first, FrameType.control.rawValue)

        let decoded = try Frame.decode(encoded)
        guard case .control(let map) = decoded else {
            return XCTFail("Expected control frame")
        }
        XCTAssertEqual(map["t"]?.stringValue, "hello")
        XCTAssertEqual(map["hostId"]?.stringValue, "herdr-mac-01")
        XCTAssertEqual(map["wantsHosts"]?.boolValue, true)
        XCTAssertEqual(map["count"]?.intValue, 42)
        XCTAssertEqual(map["items"]?.arrayValue?.compactMap(\.stringValue), ["a", "b"])

        let open = try Frame.decode(Frame.encodeStreamOpen(streamId: 7, target: "herdr"))
        XCTAssertEqual(open, .streamOpen(streamId: 7, target: "herdr"))

        let ok = try Frame.decode(Frame.encodeStreamOpenOk(streamId: 7))
        XCTAssertEqual(ok, .streamOpenOk(streamId: 7))

        let half = try Frame.decode(Frame.encodeStreamHalfClose(streamId: 7))
        XCTAssertEqual(half, .streamHalfClose(streamId: 7))
    }

    func testAuthHmacAndRoomPath() {
        let mac = Auth.hmacSha256Hex(secret: "key", nonce: "The quick brown fox jumps over the lazy dog")
        XCTAssertEqual(mac, "f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8")

        let room = String(repeating: "a", count: 64)
        XCTAssertTrue(Auth.isRoomPath("wss://relay.example.com:8001/r/\(room)"))
        XCTAssertFalse(Auth.isRoomPath("wss://relay.example.com:8001"))
    }

    func testPairingUriParseAndRoundTrip() throws {
        let pin = String(repeating: "0123456789abcdef", count: 4)
        let pasted = "配对链接: termbridge://pair?v=1&relay=wss%3A%2F%2Frelay.example.com%3A8001&secret=my-test-secret&pin=\(pin)&host=herdr-mac1"
        let cfg = try PairingConfig.parsePairingUri(pasted)
        XCTAssertEqual(cfg.relayUrl, "wss://relay.example.com:8001")
        XCTAssertEqual(cfg.secret, "my-test-secret")
        XCTAssertEqual(cfg.tlsPin, pin)
        XCTAssertEqual(cfg.preferredHostId, "herdr-mac1")

        var roundTrip = try PairingConfig.parsePairingUri(cfg.toPairingUri())
        roundTrip.id = cfg.id
        XCTAssertEqual(cfg, roundTrip)
    }

    func testDynamicEndpointResolverAndProfileUri() throws {
        let room = String(repeating: "a", count: 64)
        XCTAssertEqual(
            try EndpointResolver.resolveFromBody(#"{"ip":"198.51.100.42","port":8001}"#, template: "wss://{ip}:8001/r/\(room)"),
            "wss://198.51.100.42:8001/r/\(room)"
        )
        XCTAssertEqual(
            try EndpointResolver.resolveFromBody(#"{"ok":true,"data":{"ip":"203.0.113.9"}}"#, template: "wss://placeholder:8001"),
            "wss://203.0.113.9:8001"
        )
        XCTAssertEqual(
            try EndpointResolver.resolveFromBody("203.0.113.9\n", template: "ws://{host}:8001"),
            "ws://203.0.113.9:8001"
        )

        let orig = PairingConfig(
            profileName: "公司内网",
            relayUrl: "wss://{ip}:8001",
            discoveryUrl: "https://resolver.example.invalid/api/v1/resolve/node-a",
            discoveryToken: "read_tok_example_123",
            secret: "room-secret",
            tlsPin: String(repeating: "b", count: 64)
        )
        let parsed = try PairingConfig.parsePairingUri(orig.toPairingUri())
        XCTAssertTrue(parsed.usesDynamicDiscovery)
        XCTAssertEqual(parsed.profileName, "公司内网")
        XCTAssertEqual(parsed.relayUrl, "wss://{ip}:8001")
        XCTAssertEqual(parsed.discoveryUrl, "https://resolver.example.invalid/api/v1/resolve/node-a")
        XCTAssertEqual(parsed.discoveryToken, "read_tok_example_123")
        XCTAssertEqual(parsed.secret, "room-secret")
    }

    func testHerdrSnapshotUsesTabLabelAsPrimaryTitle() throws {
        let raw = """
        {
          "id": "i1",
          "ok": true,
          "result": {
            "snapshot": {
              "protocol": 2,
              "workspaces": [{"workspace_id": "w9", "label": "project"}],
              "tabs": [{"tab_id": "w9:t6", "workspace_id": "w9", "label": "修改服务端", "agent_status": "working"}],
              "panes": [{
                "pane_id": "w9:p6",
                "workspace_id": "w9",
                "tab_id": "w9:t6",
                "terminal_title_stripped": "Refactor Relay | project",
                "cwd": "/Users/dev/workspace/termbridge-relay",
                "agent": "agy",
                "revision": 88
              }],
              "agents": [{"pane_id": "w9:p6", "agent": "agy", "agent_status": "working"}],
              "layouts": [{"panes": [{"pane_id": "w9:p6", "rect": {"width": 160, "height": 48}}]}]
            }
          }
        }
        """
        let snap = try HerdrParser.parseSnapshot(jsonData: Data(raw.utf8))
        XCTAssertEqual(snap.workspaces.count, 1)
        let pane = snap.workspaces[0].panes[0]
        XCTAssertEqual(pane.title, "修改服务端")
        XCTAssertEqual(pane.subtitle, "Refactor Relay | project")
        XCTAssertEqual(pane.status, "working")
        XCTAssertEqual(pane.cols, 160)
    }

    func testAnsiMobileFormatterAndFilePathDetector() {
        let wideRule = String(repeating: "─", count: 180)
        let raw = [
            "\u{1B}[1;32m完成\u{1B}[0m 查看 /Users/dev/out/demo.mp4",
            wideRule,
            ">   ",
            wideRule,
            "● [00:10:51] mix test running",
            "? for shortcuts",
            "auto · Gemini 4 Neon · 1 task(s)",
        ].joined(separator: "\n")

        let doc = MobilePaneFormatter.format(raw)
        XCTAssertEqual(doc.footerHint, "auto · Gemini 4 Neon · 1 task(s)")
        XCTAssertTrue(doc.blocks.contains { if case .taskItem = $0 { return true }; return false })

        let files = FilePathDetector.detect(raw)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].remotePath, "/Users/dev/out/demo.mp4")

        XCTAssertEqual(
            AppDiagnostics.sanitize("uri secret=abc123 pin=0123456789abcdef0123456789abcdef tb1_secretkey"),
            "uri secret=[REDACTED] pin=[REDACTED] tb1_[REDACTED]"
        )
    }

    func testAgentChatParserAndToolGrouping() throws {
        let raw = """
        {
          "ok": true,
          "supported": true,
          "provider": "agy",
          "state": "ready",
          "agent_status": "working",
          "reason": "null",
          "has_more": true,
          "total": 42,
          "messages": [
            {
              "id": "m-1",
              "role": "user",
              "blocks": [{"type": "text", "text": "修复测试"}]
            },
            {
              "id": "m-2",
              "role": "assistant",
              "blocks": [
                {"type": "tool_call", "id": "t1", "name": "read_file", "summary": "read_file(a.swift)", "done": true},
                {"type": "tool_call", "id": "t2", "name": "edit_file", "summary": "edit_file(a.swift)", "args": "null", "done": false},
                {"type": "text", "text": "已完成修改"},
                {"type": "text", "text": "   "}
              ]
            },
            {
              "id": "m-empty",
              "role": "assistant",
              "blocks": [{"type": "text", "text": "  "}]
            }
          ]
        }
        """
        let snap = try AgentChatParser.parse(jsonData: Data(raw.utf8))
        XCTAssertTrue(snap.supported)
        XCTAssertEqual(snap.provider, "agy")
        XCTAssertEqual(snap.agentStatus, "working")
        XCTAssertNil(snap.reason)
        XCTAssertTrue(snap.hasMore)
        XCTAssertEqual(snap.total, 42)
        XCTAssertEqual(snap.messages.count, 2)

        let groups = AgentChatParser.groupAssistantBlocks(snap.messages[1].blocks, messageId: "m-2")
        XCTAssertEqual(groups.count, 2)
        if case .tools(_, let tools) = groups[0] {
            XCTAssertEqual(tools.count, 2)
            XCTAssertEqual(tools[0].name, "read_file")
            XCTAssertNil(tools[1].args)
        } else {
            XCTFail("Expected collapsed tool group first")
        }
        if case .text(_, let text) = groups[1] {
            XCTAssertEqual(text, "已完成修改")
        } else {
            XCTFail("Expected text group second")
        }

        XCTAssertTrue(AgentChatParser.isChatCapableAgent("AGY"))
        XCTAssertTrue(AgentChatParser.isChatCapableAgent("codex"))
        XCTAssertFalse(AgentChatParser.isChatCapableAgent("zsh"))
    }

    func testDevUrlPolicyLoopbackWhitelist() {
        XCTAssertEqual(DevUrlPolicy.target(host: "localhost", port: 5173), "dev:5173")
        XCTAssertEqual(DevUrlPolicy.target(host: "127.0.0.1", port: 8080), "dev:8080")
        XCTAssertEqual(DevUrlPolicy.target(host: "0.0.0.0", port: 3000), "dev:3000")
        XCTAssertEqual(DevUrlPolicy.target(host: "[::1]", port: 8765), "dev6:8765")
        XCTAssertEqual(DevUrlPolicy.target(host: "::", port: 80), "dev6:80")
        XCTAssertNil(DevUrlPolicy.target(host: "example.com", port: 80))
        XCTAssertNil(DevUrlPolicy.target(host: "192.168.1.1", port: 80))
        XCTAssertNil(DevUrlPolicy.target(host: "localhost", port: 0))

        XCTAssertEqual(DevUrlPolicy.normalize("http://0.0.0.0:3000/a%20b?x=1#top"), "http://localhost:3000/a%20b?x=1#top")
        XCTAssertEqual(DevUrlPolicy.normalize("http://[::]:8765/app"), "http://[::1]:8765/app")
        XCTAssertNil(DevUrlPolicy.normalize("http://user:pass@localhost:3000/"))
        XCTAssertNil(DevUrlPolicy.normalize("https://github.com/nomanker"))
        XCTAssertEqual(DevUrlPolicy.origin("http://localhost:5173/foo"), "http://localhost:5173")
        XCTAssertEqual(DevUrlPolicy.origin("http://localhost/foo"), "http://localhost:80")
    }

    func testDesktopH264CodecAndAnnexBSplit() {
        let mouse = DesktopH264Protocol.encodeMouse(action: .leftClick, xNorm: 0.5, yNorm: 0.25, buttons: 1, scrollDx: -10, scrollDy: 20)
        var deframer = DesktopH264PacketDeframer()
        let p1 = deframer.append(mouse.prefix(3))
        XCTAssertEqual(p1?.count, 0)
        let p2 = deframer.append(mouse.dropFirst(3))
        XCTAssertEqual(p2?.count, 1)
        XCTAssertEqual(p2?[0].0, DesktopH264Protocol.cmdMouse)
        XCTAssertEqual(p2?[0].1.count, 10)

        let annexB = Data([0, 0, 0, 1, 0x67, 0x42, 0, 0, 0, 1, 0x68, 0xCE, 0, 0, 1, 0x65, 0x88, 0x99])
        let nalus = DesktopH264Protocol.splitAnnexBNALUs(annexB)
        XCTAssertEqual(nalus.count, 3)
        XCTAssertEqual(nalus[0], Data([0x67, 0x42]))
        XCTAssertEqual(nalus[1], Data([0x68, 0xCE]))
        XCTAssertEqual(nalus[2], Data([0x65, 0x88, 0x99]))
    }
}
