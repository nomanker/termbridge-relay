import Foundation

/// Minimal, zero-dependency MessagePack encoder/decoder compatible with
/// TermbridgeRelay Elixir (Msgpax) & JS (@msgpack/msgpack).
public enum MessagePackError: Error, LocalizedError {
    case truncated
    case unsupportedFormat(UInt8)
    case nonStringMapKey
    case invalidUTF8

    public var errorDescription: String? {
        switch self {
        case .truncated: return "Truncated MessagePack payload"
        case .unsupportedFormat(let b): return String(format: "Unsupported MsgPack byte 0x%02x", b)
        case .nonStringMapKey: return "Expected string map key"
        case .invalidUTF8: return "Invalid UTF-8 string"
        }
    }
}

public enum MsgValue: Equatable {
    case `nil`
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case binary(Data)
    case array([MsgValue])
    case map([String: MsgValue])

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var intValue: Int64? {
        switch self {
        case .int(let i): return i
        case .uint(let u): return Int64(clamping: u)
        default: return nil
        }
    }

    public var arrayValue: [MsgValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var mapValue: [String: MsgValue]? {
        if case .map(let m) = self { return m }
        return nil
    }
}

public enum MessagePack {
    public static func encode(_ value: MsgValue) -> Data {
        var out = Data()
        pack(value, into: &out)
        return out
    }

    public static func decode(_ data: Data) throws -> MsgValue {
        var offset = 0
        return try unpack(data, offset: &offset)
    }

    private static func pack(_ value: MsgValue, into out: inout Data) {
        switch value {
        case .nil:
            out.append(0xC0)
        case .bool(let b):
            out.append(b ? 0xC3 : 0xC2)
        case .int(let i):
            if i >= 0 && i <= 0x7F {
                out.append(UInt8(i))
            } else if i < 0 && i >= -32 {
                out.append(UInt8(bitPattern: Int8(i)))
            } else if i >= Int64(Int8.min) && i <= Int64(Int8.max) {
                out.append(0xD0)
                out.append(UInt8(bitPattern: Int8(i)))
            } else if i >= Int64(Int16.min) && i <= Int64(Int16.max) {
                out.append(0xD1)
                appendBigEndian(Int16(i), to: &out)
            } else if i >= Int64(Int32.min) && i <= Int64(Int32.max) {
                out.append(0xD2)
                appendBigEndian(Int32(i), to: &out)
            } else {
                out.append(0xD3)
                appendBigEndian(i, to: &out)
            }
        case .uint(let u):
            if u <= 0x7F {
                out.append(UInt8(u))
            } else if u <= UInt64(UInt8.max) {
                out.append(0xCC)
                out.append(UInt8(u))
            } else if u <= UInt64(UInt16.max) {
                out.append(0xCD)
                appendBigEndian(UInt16(u), to: &out)
            } else if u <= UInt64(UInt32.max) {
                out.append(0xCE)
                appendBigEndian(UInt32(u), to: &out)
            } else {
                out.append(0xCF)
                appendBigEndian(u, to: &out)
            }
        case .double(let d):
            out.append(0xCB)
            appendBigEndian(d.bitPattern, to: &out)
        case .string(let s):
            let utf8 = Data(s.utf8)
            let len = utf8.count
            if len <= 31 {
                out.append(0xA0 | UInt8(len))
            } else if len <= 0xFF {
                out.append(0xD9)
                out.append(UInt8(len))
            } else if len <= 0xFFFF {
                out.append(0xDA)
                appendBigEndian(UInt16(len), to: &out)
            } else {
                out.append(0xDB)
                appendBigEndian(UInt32(len), to: &out)
            }
            out.append(utf8)
        case .binary(let bin):
            let len = bin.count
            if len <= 0xFF {
                out.append(0xC4)
                out.append(UInt8(len))
            } else if len <= 0xFFFF {
                out.append(0xC5)
                appendBigEndian(UInt16(len), to: &out)
            } else {
                out.append(0xC6)
                appendBigEndian(UInt32(len), to: &out)
            }
            out.append(bin)
        case .array(let arr):
            let len = arr.count
            if len <= 15 {
                out.append(0x90 | UInt8(len))
            } else if len <= 0xFFFF {
                out.append(0xDC)
                appendBigEndian(UInt16(len), to: &out)
            } else {
                out.append(0xDD)
                appendBigEndian(UInt32(len), to: &out)
            }
            for item in arr { pack(item, into: &out) }
        case .map(let dict):
            let len = dict.count
            if len <= 15 {
                out.append(0x80 | UInt8(len))
            } else if len <= 0xFFFF {
                out.append(0xDE)
                appendBigEndian(UInt16(len), to: &out)
            } else {
                out.append(0xDF)
                appendBigEndian(UInt32(len), to: &out)
            }
            for (k, v) in dict {
                pack(.string(k), into: &out)
                pack(v, into: &out)
            }
        }
    }

    private static func unpack(_ data: Data, offset: inout Int) throws -> MsgValue {
        let byte = try readUInt8(data, offset: &offset)
        switch byte {
        case 0x00...0x7F:
            return .int(Int64(byte))
        case 0x80...0x8F:
            return try unpackMap(data, count: Int(byte & 0x0F), offset: &offset)
        case 0x90...0x9F:
            return try unpackArray(data, count: Int(byte & 0x0F), offset: &offset)
        case 0xA0...0xBF:
            return try unpackString(data, count: Int(byte & 0x1F), offset: &offset)
        case 0xC0:
            return .nil
        case 0xC2:
            return .bool(false)
        case 0xC3:
            return .bool(true)
        case 0xC4:
            let n = Int(try readUInt8(data, offset: &offset))
            return .binary(try readSlice(data, count: n, offset: &offset))
        case 0xC5:
            let n = Int(try readUInt16(data, offset: &offset))
            return .binary(try readSlice(data, count: n, offset: &offset))
        case 0xC6:
            let n = Int(try readUInt32(data, offset: &offset))
            return .binary(try readSlice(data, count: n, offset: &offset))
        case 0xC7:
            let n = Int(try readUInt8(data, offset: &offset))
            _ = try readUInt8(data, offset: &offset)
            _ = try readSlice(data, count: n, offset: &offset)
            return .nil
        case 0xC8:
            let n = Int(try readUInt16(data, offset: &offset))
            _ = try readUInt8(data, offset: &offset)
            _ = try readSlice(data, count: n, offset: &offset)
            return .nil
        case 0xC9:
            let n = Int(try readUInt32(data, offset: &offset))
            _ = try readUInt8(data, offset: &offset)
            _ = try readSlice(data, count: n, offset: &offset)
            return .nil
        case 0xCA:
            let bits = try readUInt32(data, offset: &offset)
            return .double(Double(Float(bitPattern: bits)))
        case 0xCB:
            let bits = try readUInt64(data, offset: &offset)
            return .double(Double(bitPattern: bits))
        case 0xCC:
            return .uint(UInt64(try readUInt8(data, offset: &offset)))
        case 0xCD:
            return .uint(UInt64(try readUInt16(data, offset: &offset)))
        case 0xCE:
            return .uint(UInt64(try readUInt32(data, offset: &offset)))
        case 0xCF:
            return .uint(try readUInt64(data, offset: &offset))
        case 0xD0:
            return .int(Int64(Int8(bitPattern: try readUInt8(data, offset: &offset))))
        case 0xD1:
            return .int(Int64(Int16(bitPattern: try readUInt16(data, offset: &offset))))
        case 0xD2:
            return .int(Int64(Int32(bitPattern: try readUInt32(data, offset: &offset))))
        case 0xD3:
            return .int(Int64(bitPattern: try readUInt64(data, offset: &offset)))
        case 0xD4:
            _ = try readUInt8(data, offset: &offset)
            _ = try readSlice(data, count: 1, offset: &offset)
            return .nil
        case 0xD5:
            _ = try readUInt8(data, offset: &offset)
            _ = try readSlice(data, count: 2, offset: &offset)
            return .nil
        case 0xD6:
            _ = try readUInt8(data, offset: &offset)
            _ = try readSlice(data, count: 4, offset: &offset)
            return .nil
        case 0xD7:
            _ = try readUInt8(data, offset: &offset)
            _ = try readSlice(data, count: 8, offset: &offset)
            return .nil
        case 0xD8:
            _ = try readUInt8(data, offset: &offset)
            _ = try readSlice(data, count: 16, offset: &offset)
            return .nil
        case 0xD9:
            let n = Int(try readUInt8(data, offset: &offset))
            return try unpackString(data, count: n, offset: &offset)
        case 0xDA:
            let n = Int(try readUInt16(data, offset: &offset))
            return try unpackString(data, count: n, offset: &offset)
        case 0xDB:
            let n = Int(try readUInt32(data, offset: &offset))
            return try unpackString(data, count: n, offset: &offset)
        case 0xDC:
            let n = Int(try readUInt16(data, offset: &offset))
            return try unpackArray(data, count: n, offset: &offset)
        case 0xDD:
            let n = Int(try readUInt32(data, offset: &offset))
            return try unpackArray(data, count: n, offset: &offset)
        case 0xDE:
            let n = Int(try readUInt16(data, offset: &offset))
            return try unpackMap(data, count: n, offset: &offset)
        case 0xDF:
            let n = Int(try readUInt32(data, offset: &offset))
            return try unpackMap(data, count: n, offset: &offset)
        case 0xE0...0xFF:
            return .int(Int64(Int8(bitPattern: byte)))
        default:
            throw MessagePackError.unsupportedFormat(byte)
        }
    }

    private static func unpackString(_ data: Data, count: Int, offset: inout Int) throws -> MsgValue {
        let slice = try readSlice(data, count: count, offset: &offset)
        guard let str = String(data: slice, encoding: .utf8) else {
            throw MessagePackError.invalidUTF8
        }
        return .string(str)
    }

    private static func unpackArray(_ data: Data, count: Int, offset: inout Int) throws -> MsgValue {
        var arr: [MsgValue] = []
        arr.reserveCapacity(min(count, 256))
        for _ in 0..<count {
            arr.append(try unpack(data, offset: &offset))
        }
        return .array(arr)
    }

    private static func unpackMap(_ data: Data, count: Int, offset: inout Int) throws -> MsgValue {
        var dict: [String: MsgValue] = [:]
        dict.reserveCapacity(min(count, 64))
        for _ in 0..<count {
            let keyVal = try unpack(data, offset: &offset)
            let val = try unpack(data, offset: &offset)
            if case .string(let k) = keyVal {
                dict[k] = val
            } else {
                throw MessagePackError.nonStringMapKey
            }
        }
        return .map(dict)
    }

    private static func readUInt8(_ data: Data, offset: inout Int) throws -> UInt8 {
        guard offset < data.count else { throw MessagePackError.truncated }
        let b = data[data.startIndex + offset]
        offset += 1
        return b
    }

    private static func readUInt16(_ data: Data, offset: inout Int) throws -> UInt16 {
        let s = try readSlice(data, count: 2, offset: &offset)
        return (UInt16(s[s.startIndex]) << 8) | UInt16(s[s.startIndex + 1])
    }

    private static func readUInt32(_ data: Data, offset: inout Int) throws -> UInt32 {
        let s = try readSlice(data, count: 4, offset: &offset)
        return (UInt32(s[s.startIndex]) << 24)
            | (UInt32(s[s.startIndex + 1]) << 16)
            | (UInt32(s[s.startIndex + 2]) << 8)
            | UInt32(s[s.startIndex + 3])
    }

    private static func readUInt64(_ data: Data, offset: inout Int) throws -> UInt64 {
        let s = try readSlice(data, count: 8, offset: &offset)
        var v: UInt64 = 0
        for i in 0..<8 {
            v = (v << 8) | UInt64(s[s.startIndex + i])
        }
        return v
    }

    private static func readSlice(_ data: Data, count: Int, offset: inout Int) throws -> Data {
        guard count >= 0, offset + count <= data.count else {
            throw MessagePackError.truncated
        }
        let start = data.startIndex + offset
        offset += count
        return data[start..<(start + count)]
    }

    private static func appendBigEndian<T: FixedWidthInteger>(_ value: T, to out: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { out.append(contentsOf: $0) }
    }
}
