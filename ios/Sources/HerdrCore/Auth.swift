import CryptoKit
import Foundation

public enum Auth {
    public static let roomKeyHeader = "X-Termbridge-Room-Key"

    public static func hmacSha256Hex(secret: String, nonce: String) -> String {
        let key = SymmetricKey(data: Data(secret.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(nonce.utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func isRoomPath(_ relayURL: String) -> Bool {
        guard let url = URL(string: relayURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return false
        }
        return url.path.range(of: #"^/r/[a-fA-F0-9]{64}$"#, options: .regularExpression) != nil
    }

    public static func constantTimeEqualsHex(_ a: String, _ b: String) -> Bool {
        let ba = Array(a.lowercased().utf8)
        let bb = Array(b.lowercased().utf8)
        guard ba.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ba.count {
            diff |= ba[i] ^ bb[i]
        }
        return diff == 0
    }
}
