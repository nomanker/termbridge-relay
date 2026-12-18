import Foundation

public struct DesktopH264Hello: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let displayWidth: Int
    public let displayHeight: Int
    public let fps: Int
    public let bitrateKbps: Int
    public let preset: String
    public let screenPermission: Bool
    public let accessibility: Bool
    public let audio: Bool
    public let audioSampleRate: Int
    public let audioChannels: Int

    public init(
        width: Int,
        height: Int,
        displayWidth: Int,
        displayHeight: Int,
        fps: Int,
        bitrateKbps: Int,
        preset: String,
        screenPermission: Bool,
        accessibility: Bool,
        audio: Bool = false,
        audioSampleRate: Int = 48_000,
        audioChannels: Int = 1
    ) {
        self.width = width
        self.height = height
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
        self.fps = fps
        self.bitrateKbps = bitrateKbps
        self.preset = preset
        self.screenPermission = screenPermission
        self.accessibility = accessibility
        self.audio = audio
        self.audioSampleRate = audioSampleRate
        self.audioChannels = audioChannels
    }
}

public struct DesktopH264Stats: Equatable, Sendable {
    public let fps: Int
    public let kbps: Int
    public let avgFrameKb: Double
    public let width: Int
    public let height: Int
    public let preset: String
    public let accessibility: Bool

    public init(
        fps: Int,
        kbps: Int,
        avgFrameKb: Double,
        width: Int,
        height: Int,
        preset: String,
        accessibility: Bool
    ) {
        self.fps = fps
        self.kbps = kbps
        self.avgFrameKb = avgFrameKb
        self.width = width
        self.height = height
        self.preset = preset
        self.accessibility = accessibility
    }
}

public enum DesktopH264MouseAction: UInt8, Sendable {
    case move = 0
    case leftDown = 1
    case leftUp = 2
    case rightDown = 3
    case rightUp = 4
    case scroll = 5
    case leftClick = 6
    case rightClick = 7
    case doubleClick = 8
}

/// Binary packet codec for the `"desktop"` hardware H.264 stream (`[len:u32be][type:u8][payload]`).
public enum DesktopH264Protocol {
    public static let msgHello: UInt8 = 0x01
    public static let msgKeyframe: UInt8 = 0x02
    public static let msgDelta: UInt8 = 0x03
    public static let msgStatus: UInt8 = 0x04
    public static let msgAudio: UInt8 = 0x06

    public static let cmdConfig: UInt8 = 0x10
    public static let cmdRequestKeyframe: UInt8 = 0x11
    public static let cmdMouse: UInt8 = 0x12
    public static let cmdKey: UInt8 = 0x13

    public static let maxDownstreamPacketSize = 4 * 1024 * 1024

    public static func encodePacket(type: UInt8, payload: Data = Data()) -> Data {
        let bodyLen = UInt32(1 + payload.count)
        var out = Data(capacity: 5 + payload.count)
        var bigLen = bodyLen.bigEndian
        withUnsafeBytes(of: &bigLen) { out.append(contentsOf: $0) }
        out.append(type)
        out.append(payload)
        return out
    }

    public static func encodeMouse(
        action: DesktopH264MouseAction,
        xNorm: Double,
        yNorm: Double,
        buttons: UInt8 = 0,
        scrollDx: Int = 0,
        scrollDy: Int = 0
    ) -> Data {
        let cx = min(1.0, max(0.0, xNorm))
        let cy = min(1.0, max(0.0, yNorm))
        let xi = UInt16((cx * 65535.0).rounded())
        let yi = UInt16((cy * 65535.0).rounded())
        let dx = Int16(min(32000, max(-32000, scrollDx)))
        let dy = Int16(min(32000, max(-32000, scrollDy)))

        var payload = Data(capacity: 10)
        payload.append(action.rawValue)
        var bx = xi.bigEndian
        var by = yi.bigEndian
        var bdx = dx.bigEndian
        var bdy = dy.bigEndian
        withUnsafeBytes(of: &bx) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &by) { payload.append(contentsOf: $0) }
        payload.append(buttons)
        withUnsafeBytes(of: &bdx) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &bdy) { payload.append(contentsOf: $0) }
        return encodePacket(type: cmdMouse, payload: payload)
    }

    public static func encodeConfig(
        preset: String,
        maxWidth: Int,
        fps: Int,
        bitrateKbps: Int,
        audio: Bool? = nil
    ) -> Data {
        var obj: [String: Any] = [
            "preset": preset,
            "maxWidth": maxWidth,
            "fps": fps,
            "bitrateKbps": bitrateKbps,
        ]
        if let audio {
            obj["audio"] = audio
        }
        let payload = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
        return encodePacket(type: cmdConfig, payload: payload)
    }

    public static func encodeAudioToggle(_ enabled: Bool) -> Data {
        let payload = (try? JSONSerialization.data(withJSONObject: ["audio": enabled])) ?? Data()
        return encodePacket(type: cmdConfig, payload: payload)
    }

    public static func encodeRequestKeyframe() -> Data {
        encodePacket(type: cmdRequestKeyframe)
    }

    public static func encodeText(_ text: String) -> Data {
        let payload = (try? JSONSerialization.data(withJSONObject: ["t": "text", "text": text])) ?? Data()
        return encodePacket(type: cmdKey, payload: payload)
    }

    public static func encodeKey(_ code: String) -> Data {
        let payload = (try? JSONSerialization.data(withJSONObject: ["t": "key", "key": code])) ?? Data()
        return encodePacket(type: cmdKey, payload: payload)
    }

    public static func parseHello(_ payload: Data) -> DesktopH264Hello? {
        guard let j = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return nil }
        let w = (j["width"] as? NSNumber)?.intValue ?? 1280
        let h = (j["height"] as? NSNumber)?.intValue ?? 800
        return DesktopH264Hello(
            width: w,
            height: h,
            displayWidth: (j["displayWidth"] as? NSNumber)?.intValue ?? w,
            displayHeight: (j["displayHeight"] as? NSNumber)?.intValue ?? h,
            fps: (j["fps"] as? NSNumber)?.intValue ?? 30,
            bitrateKbps: (j["bitrateKbps"] as? NSNumber)?.intValue ?? 1000,
            preset: (j["preset"] as? String) ?? "smooth",
            screenPermission: (j["screenPermission"] as? Bool) ?? true,
            accessibility: (j["accessibility"] as? Bool) ?? true,
            audio: (j["audio"] as? Bool) ?? false,
            audioSampleRate: (j["audioSampleRate"] as? NSNumber)?.intValue ?? 48_000,
            audioChannels: (j["audioChannels"] as? NSNumber)?.intValue ?? 1
        )
    }

    public static func parseStats(_ json: [String: Any]) -> DesktopH264Stats {
        DesktopH264Stats(
            fps: (json["fps"] as? NSNumber)?.intValue ?? 0,
            kbps: (json["kbps"] as? NSNumber)?.intValue ?? 0,
            avgFrameKb: (json["avgFrameKb"] as? NSNumber)?.doubleValue ?? 0.0,
            width: (json["w"] as? NSNumber)?.intValue ?? 0,
            height: (json["h"] as? NSNumber)?.intValue ?? 0,
            preset: (json["preset"] as? String) ?? "",
            accessibility: (json["accessibility"] as? Bool) ?? true
        )
    }

    /// Splits Annex-B (`00 00 01` or `00 00 00 01`) H.264 byte stream into raw NALU slices (without start codes).
    public static func splitAnnexBNALUs(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        let count = bytes.count
        guard count >= 4 else { return [] }

        var starts: [(offset: Int, codeLen: Int)] = []
        var i = 0
        while i + 2 < count {
            if bytes[i] == 0 && bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 {
                    starts.append((i, 3))
                    i += 3
                    continue
                } else if i + 3 < count && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                    starts.append((i, 4))
                    i += 4
                    continue
                }
            }
            i += 1
        }
        guard !starts.isEmpty else { return [] }

        var nalus: [Data] = []
        nalus.reserveCapacity(starts.count)
        for idx in 0..<starts.count {
            let naluStart = starts[idx].offset + starts[idx].codeLen
            let naluEnd = (idx + 1 < starts.count) ? starts[idx + 1].offset : count
            if naluEnd > naluStart {
                nalus.append(Data(bytes[naluStart..<naluEnd]))
            }
        }
        return nalus
    }
}

public struct DesktopH264PacketDeframer {
    private var buffer = Data()

    public init() {}

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
    }

    /// Appends incoming chunk and returns all complete `(type, payload)` packets.
    /// Returns `nil` if an invalid packet header length is detected.
    public mutating func append(_ chunk: Data) -> [(UInt8, Data)]? {
        buffer.append(chunk)
        var packets: [(UInt8, Data)] = []
        var offset = 0
        let total = buffer.count

        while total - offset >= 4 {
            let b0 = UInt32(buffer[buffer.startIndex + offset])
            let b1 = UInt32(buffer[buffer.startIndex + offset + 1])
            let b2 = UInt32(buffer[buffer.startIndex + offset + 2])
            let b3 = UInt32(buffer[buffer.startIndex + offset + 3])
            let pktLen = Int((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
            guard pktLen >= 1 && pktLen <= DesktopH264Protocol.maxDownstreamPacketSize else {
                buffer.removeAll(keepingCapacity: false)
                return nil
            }
            guard total - offset >= 4 + pktLen else { break }

            let typeIndex = buffer.startIndex + offset + 4
            let pktType = buffer[typeIndex]
            let payloadStart = typeIndex + 1
            let payloadEnd = buffer.startIndex + offset + 4 + pktLen
            let payload = payloadEnd > payloadStart ? Data(buffer[payloadStart..<payloadEnd]) : Data()
            packets.append((pktType, payload))
            offset += 4 + pktLen
        }

        if offset > 0 {
            if offset >= total {
                buffer.removeAll(keepingCapacity: true)
            } else {
                buffer = Data(buffer[(buffer.startIndex + offset)...])
            }
        }
        return packets
    }
}
