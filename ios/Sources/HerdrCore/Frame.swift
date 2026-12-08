import Foundation

/// Wire-compatible binary frame codec matching TermbridgeRelay.Protocol.Frame.
public enum FrameType: UInt8 {
    case control = 0x00
    case streamOpen = 0x10
    case streamData = 0x11
    case streamClose = 0x12
    case streamError = 0x13
    case streamHalfClose = 0x14
    case streamOpenOk = 0x15
}

public enum DecodedFrame: Equatable {
    case control([String: MsgValue])
    case streamOpen(streamId: UInt32, target: String)
    case streamData(streamId: UInt32, data: Data)
    case streamClose(streamId: UInt32)
    case streamError(streamId: UInt32, reason: String)
    case streamHalfClose(streamId: UInt32)
    case streamOpenOk(streamId: UInt32)
    case unknown(type: UInt8, payload: Data)
}

public enum FrameError: Error, LocalizedError {
    case empty
    case truncated
    case invalidControlPayload

    public var errorDescription: String? {
        switch self {
        case .empty: return "Empty frame"
        case .truncated: return "Truncated binary frame"
        case .invalidControlPayload: return "Control frame payload must be a map"
        }
    }
}

public enum Frame {
    public static func encodeControl(_ map: [String: MsgValue]) -> Data {
        var out = Data([FrameType.control.rawValue])
        out.append(MessagePack.encode(.map(map)))
        return out
    }

    public static func encodeStreamOpen(streamId: UInt32, target: String) -> Data {
        var out = Data([FrameType.streamOpen.rawValue])
        appendUInt32(streamId, to: &out)
        out.append(Data(target.utf8))
        return out
    }

    public static func encodeStreamData(streamId: UInt32, data: Data) -> Data {
        var out = Data([FrameType.streamData.rawValue])
        appendUInt32(streamId, to: &out)
        out.append(data)
        return out
    }

    public static func encodeStreamClose(streamId: UInt32) -> Data {
        var out = Data([FrameType.streamClose.rawValue])
        appendUInt32(streamId, to: &out)
        return out
    }

    public static func encodeStreamHalfClose(streamId: UInt32) -> Data {
        var out = Data([FrameType.streamHalfClose.rawValue])
        appendUInt32(streamId, to: &out)
        return out
    }

    public static func encodeStreamOpenOk(streamId: UInt32) -> Data {
        var out = Data([FrameType.streamOpenOk.rawValue])
        appendUInt32(streamId, to: &out)
        return out
    }

    public static func encodeStreamError(streamId: UInt32, reason: String) -> Data {
        var out = Data([FrameType.streamError.rawValue])
        appendUInt32(streamId, to: &out)
        out.append(Data(reason.utf8))
        return out
    }

    public static func encodeEnvelope(clientId: UInt32, inner: Data) -> Data {
        var out = Data()
        appendUInt32(clientId, to: &out)
        out.append(inner)
        return out
    }

    public static func decodeEnvelope(_ bytes: Data) throws -> (clientId: UInt32, inner: Data) {
        guard bytes.count >= 5 else { throw FrameError.truncated }
        let cid = readUInt32(bytes, offset: 0)
        return (cid, Data(bytes.dropFirst(4)))
    }

    public static func decode(_ bytes: Data) throws -> DecodedFrame {
        guard let first = bytes.first else { throw FrameError.empty }
        guard let kind = FrameType(rawValue: first) else {
            return .unknown(type: first, payload: Data(bytes.dropFirst()))
        }

        switch kind {
        case .control:
            let val = try MessagePack.decode(Data(bytes.dropFirst()))
            guard case .map(let map) = val else {
                throw FrameError.invalidControlPayload
            }
            return .control(map)
        case .streamOpen:
            guard bytes.count >= 5 else { throw FrameError.truncated }
            let sid = readUInt32(bytes, offset: 1)
            let target = String(data: Data(bytes.dropFirst(5)), encoding: .utf8) ?? ""
            return .streamOpen(streamId: sid, target: target)
        case .streamData:
            guard bytes.count >= 5 else { throw FrameError.truncated }
            let sid = readUInt32(bytes, offset: 1)
            return .streamData(streamId: sid, data: Data(bytes.dropFirst(5)))
        case .streamClose:
            guard bytes.count >= 5 else { throw FrameError.truncated }
            return .streamClose(streamId: readUInt32(bytes, offset: 1))
        case .streamError:
            guard bytes.count >= 5 else { throw FrameError.truncated }
            let sid = readUInt32(bytes, offset: 1)
            let reason = String(data: Data(bytes.dropFirst(5)), encoding: .utf8) ?? ""
            return .streamError(streamId: sid, reason: reason)
        case .streamHalfClose:
            guard bytes.count >= 5 else { throw FrameError.truncated }
            return .streamHalfClose(streamId: readUInt32(bytes, offset: 1))
        case .streamOpenOk:
            guard bytes.count >= 5 else { throw FrameError.truncated }
            return .streamOpenOk(streamId: readUInt32(bytes, offset: 1))
        }
    }

    private static func appendUInt32(_ value: UInt32, to out: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { out.append(contentsOf: $0) }
    }

    private static func readUInt32(_ data: Data, offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return (UInt32(data[i]) << 24)
            | (UInt32(data[i + 1]) << 16)
            | (UInt32(data[i + 2]) << 8)
            | UInt32(data[i + 3])
    }
}
