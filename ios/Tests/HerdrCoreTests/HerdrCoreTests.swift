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

        let roundTrip = try PairingConfig.parsePairingUri(cfg.toPairingUri())
        XCTAssertEqual(cfg, roundTrip)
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
}
