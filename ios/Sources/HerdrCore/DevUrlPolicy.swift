import Foundation

/// Strict loopback-only URL & target policy matching Android `DevUrlPolicy.kt`.
/// Never performs DNS lookups; only explicit loopback hostnames/IPs are allowed.
public enum DevUrlPolicy {
    public static func target(host: String, port: Int) -> String? {
        guard (1...65535).contains(port) else { return nil }
        let clean = stripBrackets(host).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch clean {
        case "localhost", "127.0.0.1", "0.0.0.0":
            return "dev:\(port)"
        case "::1", "0:0:0:0:0:0:0:1", "::":
            return "dev6:\(port)"
        default:
            return nil
        }
    }

    public static func normalize(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let schemeEnd = trimmed.range(of: "://") else {
            return nil
        }
        let scheme = String(trimmed[..<schemeEnd.lowerBound]).lowercased()
        guard scheme == "http" || scheme == "https" else { return nil }

        let afterScheme = trimmed[schemeEnd.upperBound...]
        let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        let authority = String(afterScheme[..<authorityEnd])
        let suffix = String(afterScheme[authorityEnd...])

        guard !authority.isEmpty, !authority.contains("@") else { return nil }

        let parsedHost: String
        let explicitPort: Int?

        if authority.hasPrefix("[") {
            guard let closeIdx = authority.firstIndex(of: "]") else { return nil }
            let inside = String(authority[authority.index(after: authority.startIndex)..<closeIdx])
            let rest = authority[authority.index(after: closeIdx)...]
            if rest.isEmpty {
                parsedHost = inside
                explicitPort = nil
            } else if rest.hasPrefix(":") {
                let portStr = String(rest.dropFirst())
                guard !portStr.isEmpty, let p = Int(portStr), (1...65535).contains(p) else { return nil }
                parsedHost = inside
                explicitPort = p
            } else {
                return nil
            }
        } else {
            let parts = authority.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            if parts.count == 1 {
                parsedHost = String(parts[0])
                explicitPort = nil
            } else if parts.count == 2 {
                let portStr = String(parts[1])
                guard !portStr.isEmpty, let p = Int(portStr), (1...65535).contains(p) else { return nil }
                parsedHost = String(parts[0])
                explicitPort = p
            } else {
                return nil
            }
        }

        let effectivePort = explicitPort ?? (scheme == "https" ? 443 : 80)
        guard target(host: parsedHost, port: effectivePort) != nil else { return nil }

        let cleanLower = parsedHost.lowercased()
        let rewrittenAuthorityHost: String
        switch cleanLower {
        case "0.0.0.0":
            rewrittenAuthorityHost = "localhost"
        case "::":
            rewrittenAuthorityHost = "[::1]"
        case "::1", "0:0:0:0:0:0:0:1":
            rewrittenAuthorityHost = "[\(cleanLower)]"
        default:
            rewrittenAuthorityHost = cleanLower
        }

        let portSuffix: String
        if let p = explicitPort {
            portSuffix = ":\(p)"
        } else {
            portSuffix = ""
        }
        return "\(scheme)://\(rewrittenAuthorityHost)\(portSuffix)\(suffix)"
    }

    public static func origin(_ raw: String?) -> String? {
        guard let raw, let normalized = normalize(raw),
              let schemeEnd = normalized.range(of: "://") else {
            return nil
        }
        let scheme = String(normalized[..<schemeEnd.lowerBound]).lowercased()
        let afterScheme = normalized[schemeEnd.upperBound...]
        let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        let authority = String(afterScheme[..<authorityEnd])

        let host: String
        let port: Int
        if authority.hasPrefix("["), let closeIdx = authority.firstIndex(of: "]") {
            host = String(authority[...closeIdx]).lowercased()
            let rest = authority[authority.index(after: closeIdx)...]
            if rest.hasPrefix(":"), let p = Int(rest.dropFirst()) {
                port = p
            } else {
                port = (scheme == "https") ? 443 : 80
            }
        } else if let colon = authority.lastIndex(of: ":"), let p = Int(authority[authority.index(after: colon)...]) {
            host = String(authority[..<colon]).lowercased()
            port = p
        } else {
            host = authority.lowercased()
            port = (scheme == "https") ? 443 : 80
        }
        return "\(scheme)://\(host):\(port)"
    }

    public static func isHttpUrl(_ raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }

    private static func stripBrackets(_ host: String) -> String {
        if host.hasPrefix("[") && host.hasSuffix("]") && host.count >= 2 {
            return String(host.dropFirst().dropLast())
        }
        return host
    }
}
