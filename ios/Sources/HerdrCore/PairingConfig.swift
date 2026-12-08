import Foundation

public struct PairingConfig: Codable, Equatable {
    public var relayUrl: String
    public var secret: String
    public var tlsPin: String
    public var preferredHostId: String

    public init(
        relayUrl: String = "",
        secret: String = "",
        tlsPin: String = "",
        preferredHostId: String = ""
    ) {
        self.relayUrl = relayUrl
        self.secret = secret
        self.tlsPin = tlsPin
        self.preferredHostId = preferredHostId
    }

    public var isValid: Bool {
        !relayUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var normalizedPin: String {
        tlsPin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public func toPairingUri() -> String {
        var items = [
            URLQueryItem(name: "v", value: "1"),
            URLQueryItem(name: "relay", value: relayUrl.trimmingCharacters(in: .whitespacesAndNewlines)),
            URLQueryItem(name: "secret", value: secret.trimmingCharacters(in: .whitespacesAndNewlines)),
        ]
        if !normalizedPin.isEmpty {
            items.append(URLQueryItem(name: "pin", value: normalizedPin))
        }
        let host = preferredHostId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !host.isEmpty {
            items.append(URLQueryItem(name: "host", value: host))
        }
        var comps = URLComponents()
        comps.scheme = "termbridge"
        comps.host = "pair"
        comps.queryItems = items
        return comps.string ?? ""
    }

    public static func parsePairingUri(_ raw: String) throws -> PairingConfig {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate: String
        if let range = trimmed.range(of: #"termbridge://pair\?[^\s]+"#, options: [.regularExpression, .caseInsensitive]) {
            candidate = String(trimmed[range])
        } else {
            candidate = trimmed
        }

        guard let comps = URLComponents(string: candidate),
              comps.scheme?.lowercased() == "termbridge",
              comps.host?.lowercased() == "pair" else {
            throw PairingError.invalid("不是有效的 termbridge://pair 配对链接")
        }

        var fields: [String: String] = [:]
        for item in comps.queryItems ?? [] {
            fields[item.name] = item.value ?? ""
        }

        guard fields["v"] == "1" else {
            throw PairingError.invalid("不支持的配对协议版本: \(fields["v"] ?? "")")
        }

        let relay = (fields["relay"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = (fields["secret"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let pin = (fields["pin"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hostId = (fields["host"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        guard let relayURL = URL(string: relay),
              let scheme = relayURL.scheme?.lowercased(),
              (scheme == "wss" || scheme == "ws"),
              let host = relayURL.host, !host.isEmpty else {
            throw PairingError.invalid("Relay 地址必须是 ws:// 或 wss://")
        }
        guard (1...256).contains(secret.count) else {
            throw PairingError.invalid("配对密钥长度无效")
        }
        if !pin.isEmpty && pin.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) == nil {
            throw PairingError.invalid("TLS 指纹必须是 64 位十六进制 SHA-256")
        }
        if !hostId.isEmpty && hostId.range(of: #"^[a-zA-Z0-9._:-]{1,128}$"#, options: .regularExpression) == nil {
            throw PairingError.invalid("Host ID 格式无效")
        }

        return PairingConfig(
            relayUrl: relay,
            secret: secret,
            tlsPin: pin,
            preferredHostId: hostId
        )
    }
}

public enum PairingError: Error, LocalizedError {
    case invalid(String)
    public var errorDescription: String? {
        if case .invalid(let msg) = self { return msg }
        return nil
    }
}

public enum PairingStore {
    private static let key = "termbridge_herdr_ios_pairing_v1"

    public static func load() -> PairingConfig {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode(PairingConfig.self, from: data) else {
            return PairingConfig()
        }
        return decoded
    }

    public static func save(_ config: PairingConfig) {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    public static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}
