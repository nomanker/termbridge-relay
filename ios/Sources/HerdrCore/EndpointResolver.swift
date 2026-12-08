import Foundation

public enum EndpointResolverError: Error, LocalizedError {
    case invalidConfig(String)
    case httpError(Int)
    case parseFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidConfig(let m): return m
        case .httpError(let code): return "动态地址查询失败 (HTTP \(code))"
        case .parseFailed(let m): return m
        }
    }
}

/// Generic HTTP(S) dynamic Relay endpoint resolver shared by all iOS clients.
///
/// Supports optional `Authorization: Bearer <token>`, flexible JSON / plain-text
/// IP or WS URL extraction, `{ip}`/`{host}`/`{port}` template substitution, and
/// non-RFC1918 enterprise routable IPs. Strictly isolated per profile with zero
/// fallback across profiles.
public actor EndpointResolver {
    public static let shared = EndpointResolver()

    private struct CacheEntry {
        let key: String
        let resolvedUrl: String
        let expiresAt: Date
    }

    private var cache: [String: CacheEntry] = [:]
    private let cacheTTL: TimeInterval = 5.0

    public func invalidate(profileId: String) {
        cache.removeValue(forKey: profileId)
    }

    public func invalidateAll() {
        cache.removeAll()
    }

    public func resolve(config: PairingConfig, forceRefresh: Bool = false) async throws -> String {
        let discUrl = config.discoveryUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if discUrl.isEmpty {
            let staticUrl = config.relayUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !staticUrl.isEmpty else {
                throw EndpointResolverError.invalidConfig("未配置 Relay 地址")
            }
            return staticUrl
        }

        let token = config.discoveryToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let template = config.effectiveRelayTemplate
        let cacheKey = "\(discUrl)|\(template)|\(token.hashValue)"
        let now = Date()

        if !forceRefresh, let entry = cache[config.id], entry.key == cacheKey, entry.expiresAt > now {
            return entry.resolvedUrl
        }

        guard let url = URL(string: discUrl),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host, !host.isEmpty else {
            throw EndpointResolverError.invalidConfig("动态查询地址必须是 http:// 或 https://")
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("application/json, text/plain", forHTTPHeaderField: "Accept")
        req.setValue("TermBridge-Herdr-iOS/0.10", forHTTPHeaderField: "User-Agent")
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw EndpointResolverError.parseFailed("无效的 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            throw EndpointResolverError.httpError(http.statusCode)
        }

        let body = String(data: data, encoding: .utf8) ?? ""
        let resolved = try Self.resolveFromBody(body, template: template)
        cache[config.id] = CacheEntry(
            key: cacheKey,
            resolvedUrl: resolved,
            expiresAt: Date().addingTimeInterval(cacheTTL)
        )
        return resolved
    }

    public static func resolveFromBody(_ rawBody: String, template: String) throws -> String {
        let trimmed = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw EndpointResolverError.parseFailed("动态地址服务返回内容为空")
        }

        var extracted: String?
        var portHint: Int?

        if let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) {
            if let str = obj as? String {
                extracted = str.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if let dict = obj as? [String: Any] {
                var candidates: [[String: Any]] = [dict]
                for nestedKey in ["data", "result", "device"] {
                    if let sub = dict[nestedKey] as? [String: Any] {
                        candidates.append(sub)
                    }
                }
                for d in candidates where portHint == nil {
                    if let p = d["port"] as? Int, (1...65535).contains(p) {
                        portHint = p
                    } else if let ps = d["port"] as? String,
                              let p = Int(ps.trimmingCharacters(in: .whitespaces)),
                              (1...65535).contains(p) {
                        portHint = p
                    }
                }
                let wsKeys = ["relay_url", "relayUrl", "relay", "ws_url", "wsUrl", "url"]
                for d in candidates where extracted == nil {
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
                for d in candidates where extracted == nil {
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
            let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;"))
            let tokens = trimmed.components(separatedBy: separators).filter { !$0.isEmpty }
            extracted = tokens.first { tok in
                tok.lowercased().hasPrefix("ws://") ||
                    tok.lowercased().hasPrefix("wss://") ||
                    isValidHostToken(tok)
            }
        }

        guard let value = extracted?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            throw EndpointResolverError.parseFailed("动态地址响应中未找到 IP 或 Relay 地址")
        }

        return try applyTemplate(extracted: value, portHint: portHint, template: template.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public static func applyTemplate(extracted: String, portHint: Int?, template: String) throws -> String {
        if extracted.lowercased().hasPrefix("ws://") || extracted.lowercased().hasPrefix("wss://") {
            return preserveRoomPath(wsUrl: extracted, template: template)
        }

        guard isValidHostToken(extracted) else {
            throw EndpointResolverError.parseFailed("动态地址解析结果不是有效的 IP 或主机名: \(extracted)")
        }

        let formattedHost = (extracted.contains(":") && !extracted.hasPrefix("[")) ? "[\(extracted)]" : extracted
        let candidate: String

        if template.isEmpty {
            candidate = "wss://\(formattedHost):\(portHint ?? 8001)"
        } else if template.range(of: #"\{(ip|host)\}"#, options: [.regularExpression, .caseInsensitive]) != nil {
            var replaced = template.replacingOccurrences(
                of: #"\{(ip|host)\}"#,
                with: formattedHost,
                options: [.regularExpression, .caseInsensitive]
            )
            if let p = portHint {
                replaced = replaced.replacingOccurrences(
                    of: #"\{port\}"#,
                    with: "\(p)",
                    options: [.regularExpression, .caseInsensitive]
                )
            }
            candidate = replaced
        } else if template.lowercased().hasPrefix("ws://") || template.lowercased().hasPrefix("wss://"),
                  var comps = URLComponents(string: template) {
            comps.host = extracted.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            if comps.port == nil, let p = portHint {
                comps.port = p
            }
            candidate = comps.string ?? "wss://\(formattedHost):\(portHint ?? 8001)"
        } else {
            candidate = "wss://\(formattedHost):\(portHint ?? 8001)"
        }

        guard let parsed = URL(string: candidate),
              let scheme = parsed.scheme?.lowercased(),
              (scheme == "ws" || scheme == "wss"),
              let host = parsed.host, !host.isEmpty else {
            throw EndpointResolverError.parseFailed("拼接后的 Relay 地址无效: \(candidate)")
        }
        return candidate
    }

    private static func preserveRoomPath(wsUrl: String, template: String) -> String {
        let sanitizedTemplate = template
            .replacingOccurrences(of: "{ip}", with: "placeholder.invalid", options: .caseInsensitive)
            .replacingOccurrences(of: "{host}", with: "placeholder.invalid", options: .caseInsensitive)
        guard let tComps = URLComponents(string: sanitizedTemplate),
              var uComps = URLComponents(string: wsUrl) else {
            return wsUrl
        }
        let tPath = tComps.path
        let uPath = uComps.path
        if tPath.range(of: #"^/r/[a-fA-F0-9]{64}$"#, options: .regularExpression) != nil &&
            (uPath.isEmpty || uPath == "/") {
            uComps.path = tPath
            return uComps.string ?? wsUrl
        }
        return wsUrl
    }

    private static func isValidHostToken(_ token: String) -> Bool {
        let clean = token.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !clean.isEmpty, clean.count <= 253 else { return false }
        if clean.rangeOfCharacter(from: CharacterSet(charactersIn: "/?#@ \t\r\n")) != nil {
            return false
        }
        if clean.range(of: #"^(\d{1,3}\.){3}\d{1,3}$"#, options: .regularExpression) != nil {
            return clean.split(separator: ".").allSatisfy { part in
                guard let n = Int(part) else { return false }
                return (0...255).contains(n)
            }
        }
        if clean.contains(":") {
            return clean.range(of: #"^[0-9a-fA-F:.]+$"#, options: .regularExpression) != nil
        }
        return clean.range(
            of: #"^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$"#,
            options: .regularExpression
        ) != nil
    }
}
