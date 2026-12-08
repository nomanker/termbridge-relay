import Foundation
import Security

/// URLSession delegate implementing leaf X.509 SHA-256 certificate pinning
/// for self-signed `wss://` Relay servers (matching Android `TlsPinning.kt`).
final class PinnedSessionDelegate: NSObject, URLSessionDelegate, URLSessionWebSocketDelegate {
    private let expectedPin: String
    private let onOpen: (() -> Void)?
    private let onClose: ((Int, String) -> Void)?

    init(
        expectedPin: String,
        onOpen: (() -> Void)? = nil,
        onClose: ((Int, String) -> Void)? = nil
    ) {
        self.expectedPin = expectedPin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.onOpen = onOpen
        self.onClose = onClose
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        if expectedPin.isEmpty {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        guard let chain = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate],
              let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        let derData = SecCertificateCopyData(leaf) as Data
        let actualPin = Auth.sha256Hex(derData)
        if Auth.constantTimeEqualsHex(actualPin, expectedPin) {
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
        } else {
            AppDiagnostics.shared.error("TLS", "pin mismatch expected=\(expectedPin.prefix(8)) actual=\(actualPin.prefix(8))")
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        onOpen?()
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        let reasonText = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        onClose?(closeCode.rawValue, reasonText)
    }
}

enum PinnedWebSocketFactory {
    static func makeRequest(config: PairingConfig, resolvedUrl: String? = nil) throws -> URLRequest {
        let trimmed = (resolvedUrl ?? config.relayUrl).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else {
            throw NSError(domain: "Relay", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的 Relay 地址"])
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        if Auth.isRoomPath(trimmed) {
            req.setValue(config.secret.trimmingCharacters(in: .whitespacesAndNewlines), forHTTPHeaderField: Auth.roomKeyHeader)
        }
        return req
    }
}
