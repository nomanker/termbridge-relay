import Foundation

public struct PairingConfig: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var profileName: String
    public var relayUrl: String
    public var discoveryUrl: String
    public var discoveryToken: String
    public var secret: String
    public var tlsPin: String
    public var preferredHostId: String

    enum CodingKeys: String, CodingKey {
        case id, profileName, relayUrl, discoveryUrl, discoveryToken, secret, tlsPin, preferredHostId
    }

    public init(
        id: String = UUID().uuidString,
        profileName: String = "默认",
        relayUrl: String = "",
        discoveryUrl: String = "",
        discoveryToken: String = "",
        secret: String = "",
        tlsPin: String = "",
        preferredHostId: String = ""
    ) {
        self.id = id
        self.profileName = profileName
        self.relayUrl = relayUrl
        self.discoveryUrl = discoveryUrl
        self.discoveryToken = discoveryToken
        self.secret = secret
        self.tlsPin = tlsPin
        self.preferredHostId = preferredHostId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.profileName = (try? c.decode(String.self, forKey: .profileName)) ?? "默认"
        self.relayUrl = (try? c.decode(String.self, forKey: .relayUrl)) ?? ""
        self.discoveryUrl = (try? c.decode(String.self, forKey: .discoveryUrl)) ?? ""
        self.discoveryToken = (try? c.decode(String.self, forKey: .discoveryToken)) ?? ""
        self.secret = (try? c.decode(String.self, forKey: .secret)) ?? ""
        self.tlsPin = (try? c.decode(String.self, forKey: .tlsPin)) ?? ""
        self.preferredHostId = (try? c.decode(String.self, forKey: .preferredHostId)) ?? ""
    }

    public var usesDynamicDiscovery: Bool {
        !discoveryUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var displayProfileName: String {
        let trimmed = profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未命名" : trimmed
    }

    public var effectiveRelayTemplate: String {
        let trimmed = relayUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return usesDynamicDiscovery ? "wss://{ip}:8001" : ""
    }

    public var isValid: Bool {
        (!relayUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || usesDynamicDiscovery) &&
            !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var normalizedPin: String {
        tlsPin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public func toPairingUri() -> String {
        var items = [
            URLQueryItem(name: "v", value: "1"),
            URLQueryItem(name: "relay", value: effectiveRelayTemplate),
            URLQueryItem(name: "secret", value: secret.trimmingCharacters(in: .whitespacesAndNewlines)),
        ]
        if !normalizedPin.isEmpty {
            items.append(URLQueryItem(name: "pin", value: normalizedPin))
        }
        let host = preferredHostId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !host.isEmpty {
            items.append(URLQueryItem(name: "host", value: host))
        }
        let pname = profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pname.isEmpty && pname != "默认" {
            items.append(URLQueryItem(name: "profile", value: pname))
        }
        let disc = discoveryUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if !disc.isEmpty {
            items.append(URLQueryItem(name: "discover", value: disc))
            let tok = discoveryToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !tok.isEmpty {
                items.append(URLQueryItem(name: "dtoken", value: tok))
            }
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

        let relayRaw = (fields["relay"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let discover = (fields["discover"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let dtoken = (fields["dtoken"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = (fields["profile"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = (fields["secret"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let pin = (fields["pin"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hostId = (fields["host"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        if !discover.isEmpty {
            guard let dURL = URL(string: discover),
                  let dScheme = dURL.scheme?.lowercased(),
                  (dScheme == "http" || dScheme == "https"),
                  let dHost = dURL.host, !dHost.isEmpty else {
                throw PairingError.invalid("动态查询地址必须是 http:// 或 https://")
            }
        }

        let relay = (relayRaw.isEmpty && !discover.isEmpty) ? "wss://{ip}:8001" : relayRaw
        let parseCandidate = discover.isEmpty ? relay : relay
            .replacingOccurrences(of: "{ip}", with: "placeholder.invalid", options: .caseInsensitive)
            .replacingOccurrences(of: "{host}", with: "placeholder.invalid", options: .caseInsensitive)

        guard let relayURL = URL(string: parseCandidate),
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
            profileName: profile.isEmpty ? (discover.isEmpty ? "默认" : "动态中继") : profile,
            relayUrl: relay,
            discoveryUrl: discover,
            discoveryToken: dtoken,
            secret: secret,
            tlsPin: pin,
            preferredHostId: hostId
        )
    }
}

public struct ProfileStoreState: Codable, Equatable, Sendable {
    public var profiles: [PairingConfig]
    public var activeProfileId: String

    public init(profiles: [PairingConfig], activeProfileId: String) {
        self.profiles = profiles
        self.activeProfileId = activeProfileId
    }

    public var activeProfile: PairingConfig {
        profiles.first(where: { $0.id == activeProfileId }) ?? profiles.first ?? PairingConfig()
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
    private static let legacyV1Key = "termbridge_herdr_ios_pairing_v1"
    private static let storeV2Key = "termbridge_herdr_ios_profiles_v2"
    private static let preferChatKey = "termbridge_herdr_ios_prefer_chat_v1"

    public static var preferChatMode: Bool {
        get { UserDefaults.standard.bool(forKey: preferChatKey) }
        set { UserDefaults.standard.set(newValue, forKey: preferChatKey) }
    }

    public static func loadStore() -> ProfileStoreState {
        if let data = UserDefaults.standard.data(forKey: storeV2Key),
           var decoded = try? JSONDecoder().decode(ProfileStoreState.self, from: data),
           !decoded.profiles.isEmpty {
            if !decoded.profiles.contains(where: { $0.id == decoded.activeProfileId }) {
                decoded.activeProfileId = decoded.profiles[0].id
            }
            return decoded
        }

        // Seamless migration from single-profile v1 settings
        var legacy = PairingConfig()
        if let data = UserDefaults.standard.data(forKey: legacyV1Key),
           let decoded = try? JSONDecoder().decode(PairingConfig.self, from: data) {
            legacy = decoded
        }
        if legacy.profileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            legacy.profileName = "默认"
        }
        let state = ProfileStoreState(profiles: [legacy], activeProfileId: legacy.id)
        if legacy.isValid {
            saveStore(state)
        }
        return state
    }

    public static func saveStore(_ state: ProfileStoreState) {
        let list = state.profiles.isEmpty ? [PairingConfig()] : state.profiles
        let activeId = list.contains(where: { $0.id == state.activeProfileId }) ? state.activeProfileId : list[0].id
        let cleanState = ProfileStoreState(profiles: list, activeProfileId: activeId)
        if let data = try? JSONEncoder().encode(cleanState) {
            UserDefaults.standard.set(data, forKey: storeV2Key)
        }
        if let activeData = try? JSONEncoder().encode(cleanState.activeProfile) {
            UserDefaults.standard.set(activeData, forKey: legacyV1Key)
        }
    }

    public static func load() -> PairingConfig {
        loadStore().activeProfile
    }

    public static func save(_ config: PairingConfig) {
        var store = loadStore()
        if let idx = store.profiles.firstIndex(where: { $0.id == config.id }) {
            store.profiles[idx] = config
        } else {
            store.profiles.append(config)
        }
        store.activeProfileId = config.id
        saveStore(store)
    }

    public static func clear() {
        UserDefaults.standard.removeObject(forKey: storeV2Key)
        UserDefaults.standard.removeObject(forKey: legacyV1Key)
    }
}
