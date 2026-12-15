import CryptoKit
import Foundation

struct RelayConfig: Identifiable, Equatable, Codable {
    var id: String
    var profileName: String
    var relayURL: String
    var discoveryURL: String
    var discoveryToken: String
    var secret: String
    var tlsPin: String
    var hostID: String
    var hostName: String
    var shareLocalHerdr: Bool
    var preferredTerminal: String

    enum CodingKeys: String, CodingKey {
        case id, profileName, relayURL, discoveryURL, discoveryToken
        case secret, tlsPin, hostID, hostName, shareLocalHerdr, preferredTerminal
    }

    init(
        id: String = UUID().uuidString,
        profileName: String = "默认",
        relayURL: String,
        discoveryURL: String = "",
        discoveryToken: String = "",
        secret: String,
        tlsPin: String,
        hostID: String,
        hostName: String,
        shareLocalHerdr: Bool,
        preferredTerminal: String
    ) {
        self.id = id
        self.profileName = profileName
        self.relayURL = relayURL
        self.discoveryURL = discoveryURL
        self.discoveryToken = discoveryToken
        self.secret = secret
        self.tlsPin = tlsPin
        self.hostID = hostID
        self.hostName = hostName
        self.shareLocalHerdr = shareLocalHerdr
        self.preferredTerminal = preferredTerminal
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = RelayConfig.defaultConfig()
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.profileName = (try? c.decode(String.self, forKey: .profileName)) ?? "默认"
        self.relayURL = (try? c.decode(String.self, forKey: .relayURL)) ?? ""
        self.discoveryURL = (try? c.decode(String.self, forKey: .discoveryURL)) ?? ""
        self.discoveryToken = (try? c.decode(String.self, forKey: .discoveryToken)) ?? ""
        self.secret = (try? c.decode(String.self, forKey: .secret)) ?? ""
        self.tlsPin = (try? c.decode(String.self, forKey: .tlsPin)) ?? ""
        self.hostID = (try? c.decode(String.self, forKey: .hostID)) ?? fallback.hostID
        self.hostName = (try? c.decode(String.self, forKey: .hostName)) ?? fallback.hostName
        self.shareLocalHerdr = (try? c.decode(Bool.self, forKey: .shareLocalHerdr)) ?? false
        self.preferredTerminal = (try? c.decode(String.self, forKey: .preferredTerminal)) ?? fallback.preferredTerminal
    }

    static func defaultConfig(profileName: String = "默认") -> RelayConfig {
        let host = ProcessInfo.processInfo.hostName
            .replacingOccurrences(of: ".local", with: "", options: .caseInsensitive)
        let cleanID = host.lowercased()
            .replacingOccurrences(of: "[^a-z0-9._-]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return RelayConfig(
            id: UUID().uuidString,
            profileName: profileName,
            relayURL: "",
            discoveryURL: "",
            discoveryToken: "",
            secret: "",
            tlsPin: "",
            hostID: "herdr-\(cleanID.isEmpty ? "mac" : cleanID)",
            hostName: host.isEmpty ? "My Mac" : host,
            shareLocalHerdr: false,
            preferredTerminal: TerminalApp.defaultInstalled().rawValue
        )
    }

    var displayProfileName: String {
        let trimmed = profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未命名" : trimmed
    }

    var usesDynamicDiscovery: Bool {
        !discoveryURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var normalizedPin: String {
        var raw = tlsPin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if raw.hasPrefix("sha256:") {
            raw = String(raw.dropFirst("sha256:".count))
        } else if raw.hasPrefix("sha-256:") {
            raw = String(raw.dropFirst("sha-256:".count))
        }
        return raw.replacingOccurrences(of: "[^a-f0-9]", with: "", options: .regularExpression)
    }

    var effectiveRelayTemplate: String {
        let trimmed = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return SettingsStore.normalizeMiddle(trimmed)
        }
        return usesDynamicDiscovery ? "wss://{ip}:8001" : ""
    }

    var isConfigured: Bool {
        !relayURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || usesDynamicDiscovery
    }

    var isMultiTenantRoom: Bool {
        let sample = effectiveRelayTemplate.replacingOccurrences(of: "{ip}", with: "127.0.0.1")
            .replacingOccurrences(of: "{host}", with: "127.0.0.1")
        guard let url = URL(string: sample) else { return false }
        return url.path.range(of: #"^/r/[a-fA-F0-9]{64}$"#, options: .regularExpression) != nil
    }
}

struct ProfileStoreState: Equatable, Codable {
    var profiles: [RelayConfig]
    var activeProfileID: String

    var activeProfile: RelayConfig {
        profiles.first(where: { $0.id == activeProfileID }) ?? profiles.first ?? RelayConfig.defaultConfig()
    }
}

struct ParsedPairingURI {
    let profileName: String?
    let relayURL: String
    let discoveryURL: String
    let discoveryToken: String
    let secret: String
    let tlsPin: String?
}

enum SettingsStore {
    private static let legacyV1Key = "termbridge_herdr_config_v1"
    private static let storeV2Key = "termbridge_herdr_store_v2"

    static func loadStore() -> ProfileStoreState {
        if let data = UserDefaults.standard.data(forKey: storeV2Key),
           var decoded = try? JSONDecoder().decode(ProfileStoreState.self, from: data),
           !decoded.profiles.isEmpty {
            if !decoded.profiles.contains(where: { $0.id == decoded.activeProfileID }) {
                decoded.activeProfileID = decoded.profiles[0].id
            }
            return decoded
        }

        // Seamless migration from single-profile v1 settings or CLI settings.json
        var legacy: RelayConfig
        if let data = UserDefaults.standard.data(forKey: legacyV1Key),
           let decoded = try? JSONDecoder().decode(RelayConfig.self, from: data) {
            legacy = decoded
        } else {
            legacy = RelayConfig.defaultConfig(profileName: "默认")
            importFromTermbridgeCLI(into: &legacy)
        }
        if legacy.profileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            legacy.profileName = "默认"
        }
        let store = ProfileStoreState(profiles: [legacy], activeProfileID: legacy.id)
        saveStore(store)
        return store
    }

    static func saveStore(_ store: ProfileStoreState) {
        if let data = try? JSONEncoder().encode(store) {
            UserDefaults.standard.set(data, forKey: storeV2Key)
        }
        if let activeData = try? JSONEncoder().encode(store.activeProfile) {
            UserDefaults.standard.set(activeData, forKey: legacyV1Key)
        }
    }

    static func load() -> RelayConfig {
        loadStore().activeProfile
    }

    static func save(_ config: RelayConfig) {
        var store = loadStore()
        if let idx = store.profiles.firstIndex(where: { $0.id == config.id }) {
            store.profiles[idx] = config
        } else {
            store.profiles.append(config)
        }
        store.activeProfileID = config.id
        saveStore(store)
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
        if trimmed.isEmpty { return "" }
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
        let normalized = trimmed.isEmpty ? "wss://{ip}:8001" : normalizeMiddle(trimmed)
        let hasIPPlaceholder = normalized.range(of: #"\{(ip|host)\}"#, options: [.regularExpression, .caseInsensitive]) != nil
        let parseCandidate = normalized
            .replacingOccurrences(of: "{ip}", with: "192.0.2.1", options: .caseInsensitive)
            .replacingOccurrences(of: "{host}", with: "192.0.2.1", options: .caseInsensitive)

        guard var components = URLComponents(string: parseCandidate),
              components.host != nil else {
            throw NSError(domain: "TermBridgeHerdr", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "请先填写中继地址（如 wss://你的服务器:8001 或 wss://{ip}:8001）"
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
        guard var urlString = components.string else {
            throw NSError(domain: "TermBridgeHerdr", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "无法生成房间地址"
            ])
        }
        if hasIPPlaceholder {
            urlString = urlString.replacingOccurrences(of: "192.0.2.1", with: "{ip}")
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
            URLQueryItem(name: "relay", value: config.effectiveRelayTemplate),
            URLQueryItem(name: "secret", value: config.secret),
        ]
        let pin = config.normalizedPin
        if !pin.isEmpty {
            items.append(URLQueryItem(name: "pin", value: pin))
        }
        let pname = config.profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pname.isEmpty && pname != "默认" {
            items.append(URLQueryItem(name: "profile", value: pname))
        }
        let disc = config.discoveryURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !disc.isEmpty {
            items.append(URLQueryItem(name: "discover", value: disc))
            let tok = config.discoveryToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !tok.isEmpty {
                items.append(URLQueryItem(name: "dtoken", value: tok))
            }
        }
        components.queryItems = items
        return components.string
    }

    static func parsePairingURI(_ raw: String) -> ParsedPairingURI? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              components.scheme == "termbridge",
              components.host == "pair",
              let items = components.queryItems else {
            return nil
        }
        var dict: [String: String] = [:]
        for item in items {
            if let v = item.value {
                dict[item.name] = v
            }
        }
        guard dict["v"] == "1",
              let secret = dict["secret"], !secret.isEmpty else {
            return nil
        }
        let relay = (dict["relay"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let discover = (dict["discover"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !relay.isEmpty || !discover.isEmpty else { return nil }
        let dtoken = (dict["dtoken"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = dict["profile"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ParsedPairingURI(
            profileName: (profile?.isEmpty == false) ? profile : nil,
            relayURL: relay.isEmpty ? "wss://{ip}:8001" : relay,
            discoveryURL: discover,
            discoveryToken: dtoken,
            secret: secret,
            tlsPin: dict["pin"]
        )
    }

    /// Tests a dynamic discovery endpoint directly from the macOS settings UI.
    static func testDiscovery(discoveryURL: String, token: String, template: String) async throws -> String {
        let trimmedURL = discoveryURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw NSError(domain: "TermBridgeHerdr", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "查询接口必须是 http:// 或 https:// 地址"
            ])
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("application/json, text/plain", forHTTPHeaderField: "Accept")
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanToken.isEmpty {
            req.setValue("Bearer \(cleanToken)", forHTTPHeaderField: "Authorization")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw NSError(domain: "TermBridgeHerdr", code: 11, userInfo: [
                NSLocalizedDescriptionKey: "无效的 HTTP 响应"
            ])
        }
        guard (200...299).contains(http.statusCode) else {
            throw NSError(domain: "TermBridgeHerdr", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "查询接口返回 HTTP \(http.statusCode)"
            ])
        }
        let body = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return try resolveFromBody(body, template: template)
    }

    private static func resolveFromBody(_ body: String, template: String) throws -> String {
        guard !body.isEmpty else {
            throw NSError(domain: "TermBridgeHerdr", code: 12, userInfo: [
                NSLocalizedDescriptionKey: "查询接口返回内容为空"
            ])
        }
        var extracted: String?
        var portHint: Int?

        if let data = body.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) {
            if let str = obj as? String {
                extracted = str.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if let dict = obj as? [String: Any] {
                var dicts: [[String: Any]] = [dict]
                for nestedKey in ["data", "result", "device"] {
                    if let sub = dict[nestedKey] as? [String: Any] {
                        dicts.append(sub)
                    }
                }
                for d in dicts {
                    if portHint == nil {
                        if let p = d["port"] as? Int, (1...65535).contains(p) {
                            portHint = p
                        } else if let ps = d["port"] as? String, let p = Int(ps.trimmingCharacters(in: .whitespaces)), (1...65535).contains(p) {
                            portHint = p
                        }
                    }
                }
                let wsKeys = ["relay_url", "relayUrl", "relay", "ws_url", "wsUrl", "url"]
                for d in dicts where extracted == nil {
                    for k in wsKeys {
                        if let v = d[k] as? String {
                            let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                            if t.lowercased().hasPrefix("ws://") || t.lowercased().hasPrefix("wss://") {
                                extracted = t
                                break
                            }
                        }
                    }
                }
                let hostKeys = ["ip", "host", "address", "ipv4", "public_ip", "private_ip", "lan_ip", "endpoint", "value"]
                for d in dicts where extracted == nil {
                    for k in hostKeys {
                        if let v = d[k] as? String {
                            let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !t.isEmpty {
                                extracted = t
                                break
                            }
                        }
                    }
                }
            }
        } else {
            let tokens = body.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;")))
            extracted = tokens.first(where: { !$0.isEmpty })
        }

        guard let value = extracted, !value.isEmpty else {
            throw NSError(domain: "TermBridgeHerdr", code: 13, userInfo: [
                NSLocalizedDescriptionKey: "响应中未找到 IP 或 Relay 地址"
            ])
        }

        let cleanTemplate = template.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("ws://") || value.lowercased().hasPrefix("wss://") {
            return value
        }
        let formattedHost = (value.contains(":") && !value.hasPrefix("[")) ? "[\(value)]" : value
        if cleanTemplate.isEmpty {
            return "wss://\(formattedHost):\(portHint ?? 8001)"
        }
        let normTemplate = normalizeMiddle(cleanTemplate)
        if normTemplate.range(of: #"\{(ip|host)\}"#, options: [.regularExpression, .caseInsensitive]) != nil {
            var res = normTemplate.replacingOccurrences(of: #"\{(ip|host)\}"#, with: formattedHost, options: [.regularExpression, .caseInsensitive])
            if let p = portHint {
                res = res.replacingOccurrences(of: #"\{port\}"#, with: "\(p)", options: [.regularExpression, .caseInsensitive])
            }
            return res
        }
        if var comps = URLComponents(string: normTemplate) {
            comps.host = value.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            if comps.port == nil, let p = portHint {
                comps.port = p
            }
            if let s = comps.string {
                return s
            }
        }
        return "wss://\(formattedHost):\(portHint ?? 8001)"
    }
}
