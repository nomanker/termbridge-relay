import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// Persistent stdin/stdout binary-framed hardware JPEG encoder for VNC Tight JPEG transcoding.
// Wire format matches Elixir Port `{:packet, 4}`:
//   Request:  [len:u32be][width:u32be][height:u32be][quality:u8][pixelOrder:u8][pixels:w*h*4]
//             pixelOrder: 0 = RGBX (bytes R,G,B,X), 1 = BGRX (bytes B,G,R,X)
//   Response: [len:u32be][status:u8][payload...]
//             status 0 = JPEG bytes, status 1 = UTF-8 error message

@inline(__always)
func readExact(fd: Int32, count: Int) -> Data? {
    if count == 0 { return Data() }
    var data = Data(count: count)
    let ok = data.withUnsafeMutableBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return false }
        var offset = 0
        while offset < count {
            let n = read(fd, base.advanced(by: offset), count - offset)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                return false
            }
            offset += n
        }
        return true
    }
    return ok ? data : nil
}

@inline(__always)
func writeAll(fd: Int32, bytes: UnsafeRawPointer, count: Int) -> Bool {
    var offset = 0
    while offset < count {
        let n = write(fd, bytes.advanced(by: offset), count - offset)
        if n <= 0 {
            if n < 0 && errno == EINTR { continue }
            return false
        }
        offset += n
    }
    return true
}

func writePacket(status: UInt8, payload: Data) -> Bool {
    let totalLen = UInt32(1 + payload.count).bigEndian
    var header = Data(count: 5)
    withUnsafeBytes(of: totalLen) { header.replaceSubrange(0..<4, with: $0) }
    header[4] = status
    let headerOk = header.withUnsafeBytes { raw in
        writeAll(fd: STDOUT_FILENO, bytes: raw.baseAddress!, count: 5)
    }
    if !headerOk { return false }
    if payload.isEmpty { return true }
    return payload.withUnsafeBytes { raw in
        writeAll(fd: STDOUT_FILENO, bytes: raw.baseAddress!, count: payload.count)
    }
}

func readU32BE(_ data: Data, at offset: Int) -> UInt32 {
    return (UInt32(data[offset]) << 24)
        | (UInt32(data[offset + 1]) << 16)
        | (UInt32(data[offset + 2]) << 8)
        | UInt32(data[offset + 3])
}

let colorSpace = CGColorSpaceCreateDeviceRGB()
let jpegUTI = UTType.jpeg.identifier as CFString

func encodeJpeg(width: Int, height: Int, quality: Int, pixelOrder: UInt8, pixels: Data) -> Result<Data, Error> {
    let expected = width * height * 4
    guard width > 0, height > 0, width <= 8192, height <= 8192, pixels.count >= expected else {
        return .failure(NSError(domain: "VncJpegEncoder", code: 1, userInfo: [NSLocalizedDescriptionKey: "invalid dimensions or buffer size"]))
    }

    let bitmapInfo: CGBitmapInfo
    if pixelOrder == 1 {
        // Memory layout [B, G, R, X] -> 32-bit little-endian word 0xXXRRGGBB
        bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    } else {
        // Memory layout [R, G, B, X] -> 32-bit big-endian word 0xRRGGBBXX
        bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
    }

    guard let provider = CGDataProvider(data: pixels as CFData) else {
        return .failure(NSError(domain: "VncJpegEncoder", code: 2, userInfo: [NSLocalizedDescriptionKey: "CGDataProvider init failed"]))
    }

    guard let image = CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: bitmapInfo,
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    ) else {
        return .failure(NSError(domain: "VncJpegEncoder", code: 3, userInfo: [NSLocalizedDescriptionKey: "CGImage init failed"]))
    }

    guard let out = CFDataCreateMutable(kCFAllocatorDefault, 0),
          let dest = CGImageDestinationCreateWithData(out, jpegUTI, 1, nil) else {
        return .failure(NSError(domain: "VncJpegEncoder", code: 4, userInfo: [NSLocalizedDescriptionKey: "CGImageDestination init failed"]))
    }

    let q = min(max(Double(quality) / 100.0, 0.1), 0.95)
    let options: [CFString: Any] = [
        kCGImageDestinationLossyCompressionQuality: q,
    ]
    CGImageDestinationAddImage(dest, image, options as CFDictionary)
    guard CGImageDestinationFinalize(dest) else {
        return .failure(NSError(domain: "VncJpegEncoder", code: 5, userInfo: [NSLocalizedDescriptionKey: "JPEG finalize failed"]))
    }

    return .success(out as Data)
}

// Main packet loop
while true {
    let shouldContinue = autoreleasepool { () -> Bool in
        guard let lenData = readExact(fd: STDIN_FILENO, count: 4) else {
            return false
        }
        let packetLen = Int(readU32BE(lenData, at: 0))
        if packetLen < 10 || packetLen > 64 * 1024 * 1024 {
            _ = writePacket(status: 1, payload: Data("invalid packet length".utf8))
            return false
        }
        guard let body = readExact(fd: STDIN_FILENO, count: packetLen) else {
            return false
        }

        let width = Int(readU32BE(body, at: 0))
        let height = Int(readU32BE(body, at: 4))
        let quality = Int(body[8])
        let pixelOrder = body[9]
        let pixels = body.subdata(in: 10..<body.count)

        switch encodeJpeg(width: width, height: height, quality: quality, pixelOrder: pixelOrder, pixels: pixels) {
        case .success(let jpeg):
            return writePacket(status: 0, payload: jpeg)
        case .failure(let err):
            return writePacket(status: 1, payload: Data(err.localizedDescription.utf8))
        }
    }
    if !shouldContinue {
        break
    }
}
