import CryptoKit
import Foundation

struct RelayConfig: Equatable, Codable {
    var relayURL: String
    var secret: String
    var tlsPin: String
    var hostID: String
    var hostName: String
    var shareLocalHerdr: Bool
    var preferredTerminal: String

    static func defaultConfig() -> RelayConfig {
        let host = ProcessInfo.processInfo.hostName
            .replacingOccurrences(of: ".local", with: "", options: .caseInsensitive)
        let cleanID = host.lowercased()
            .replacingOccurrences(of: "[^a-z0-9._-]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return RelayConfig(
            relayURL: "",
            secret: "",
            tlsPin: "",
            hostID: "herdr-\(cleanID.isEmpty ? "mac" : cleanID)",
            hostName: host.isEmpty ? "My Mac" : host,
            shareLocalHerdr: false,
            preferredTerminal: TerminalApp.defaultInstalled().rawValue
        )
    }

    var normalizedPin: String {
        tlsPin.replacingOccurrences(of: "[^a-fA-F0-9]", with: "", options: .regularExpression).lowercased()
    }

    var isConfigured: Bool {
        !relayURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var isMultiTenantRoom: Bool {
        guard let url = URL(string: relayURL) else { return false }
        return url.path.range(of: #"^/r/[a-fA-F0-9]{64}$"#, options: .regularExpression) != nil
    }
}

enum SettingsStore {
    private static let defaultsKey = "termbridge_herdr_config_v1"

    static func load() -> RelayConfig {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode(RelayConfig.self, from: data) {
            return decoded
        }
        var cfg = RelayConfig.defaultConfig()
        importFromTermbridgeCLI(into: &cfg)
        return cfg
    }

    static func save(_ config: RelayConfig) {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    /// Reads `~/.termbridge/settings.json` (`middle`, `secret`, `tlsPin`) as initial defaults.
    static func importFromTermbridgeCLI(into config: inout RelayConfig) {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".termbridge/settings.json")
        guard let data = try? Data(contentsOf: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        if let middle = json["middle"] as? String, !middle.isEmpty {
            config.relayURL = normalizeMiddle(middle)
        }
        if let secret = json["secret"] as? String, !secret.isEmpty {
            config.secret = secret
        }
        if let pin = json["tlsPin"] as? String, !pin.isEmpty {
            config.tlsPin = pin.lowercased()
        }
    }

    static func normalizeMiddle(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("ws://") || trimmed.lowercased().hasPrefix("wss://") {
            return trimmed
        }
        if trimmed.range(of: #":\d+$"#, options: .regularExpression) != nil {
            return "ws://\(trimmed)"
        }
        return "ws://\(trimmed):8001"
    }

    /// Generates a new cryptographically isolated `/r/<roomId>` room on the current relay server.
    static func generateNewRoom(from currentRelayURL: String) throws -> (relayURL: String, secret: String) {
        let trimmed = currentRelayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: normalizeMiddle(trimmed)),
              components.host != nil else {
            throw NSError(domain: "TermBridgeHerdr", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "请先填写腾讯云 Relay 地址（如 wss://你的服务器:8001）"
            ])
        }

        var randomBytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes)
        guard status == errSecSuccess else {
            throw NSError(domain: "TermBridgeHerdr", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "无法生成随机密钥"
            ])
        }

        let secret = Data(randomBytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")

        let digest = SHA256.hash(data: Data(secret.utf8))
        let roomID = digest.map { String(format: "%02x", $0) }.joined()

        components.path = "/r/\(roomID)"
        components.query = nil
        guard let urlString = components.string else {
            throw NSError(domain: "TermBridgeHerdr", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "无法生成房间地址"
            ])
        }
        return (urlString, secret)
    }

    static func buildPairingURI(config: RelayConfig) -> String? {
        guard config.isConfigured, !config.secret.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "termbridge"
        components.host = "pair"
        var items = [
            URLQueryItem(name: "v", value: "1"),
            URLQueryItem(name: "relay", value: normalizeMiddle(config.relayURL)),
            URLQueryItem(name: "secret", value: config.secret),
        ]
        let pin = config.normalizedPin
        if !pin.isEmpty {
            items.append(URLQueryItem(name: "pin", value: pin))
        }
        components.queryItems = items
        return components.string
    }

    static func parsePairingURI(_ raw: String) -> (relayURL: String, secret: String, tlsPin: String?)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              components.scheme == "termbridge",
              components.host == "pair",
              let items = components.queryItems else {
            return nil
        }
        let dict = Dictionary(uniqueKeysWithValues: items.compactMap { item -> (String, String)? in
            guard let v = item.value else { return nil }
            return (item.name, v)
        })
        guard dict["v"] == "1",
              let relay = dict["relay"], !relay.isEmpty,
              let secret = dict["secret"], !secret.isEmpty else {
            return nil
        }
        return (relay, secret, dict["pin"])
    }
}
