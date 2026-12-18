import Foundation

/// Manages a delimited block inside `~/.ssh/config` so macOS native `ssh`,
/// `herdr --remote <alias>`, and `herdr machine add <alias>` can connect directly
/// to remote Macs over Tether's encrypted WebSocket Relay with SSH compression (`-C`)
/// and connection multiplexing (`ControlMaster`), without writing any secrets into
/// `~/.ssh/config`.
enum SshConfigManager {
    private static let beginMarker = "# >>> Tether Managed SSH Hosts (auto-updated by Tether) >>>"
    private static let endMarker = "# <<< Tether Managed SSH Hosts <<<"

    struct ManagedHostEntry {
        let alias: String
        let hostID: String
        let profileID: String
        let proxyPath: String
    }

    static func alias(for host: OnlineHost) -> String {
        let rawName = host.name.lowercased()
        var slug = ""
        var lastWasDash = false
        for scalar in rawName.unicodeScalars {
            if (scalar.value >= 97 && scalar.value <= 122) || (scalar.value >= 48 && scalar.value <= 57) {
                slug.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash && !slug.isEmpty {
                slug.append("-")
                lastWasDash = true
            }
        }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))

        // Always append a short stable suffix from hostID if slug is empty or too short
        let idSuffix = host.hostID
            .replacingOccurrences(of: "herdr-", with: "")
            .lowercased()
            .filter { $0.isLetter || $0.isNumber }
        let shortId = String(idSuffix.prefix(6))

        if slug.isEmpty {
            return "tether-\(shortId.isEmpty ? "mac" : shortId)"
        }
        let clipped = String(slug.prefix(24)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return "tether-\(clipped)"
    }

    static func proxyExecutablePath() -> String {
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/TetherSshProxy")
            .path
        if FileManager.default.isExecutableFile(atPath: bundled) {
            return bundled
        }
        return "/Applications/TermBridge Herdr.app/Contents/MacOS/TetherSshProxy"
    }

    /// Upserts one host entry (or all given hosts) into `~/.ssh/config` and returns
    /// the SSH host alias for the target host.
    @discardableResult
    static func syncHost(_ host: OnlineHost, allHosts: [OnlineHost] = [], profileID: String) throws -> String {
        let fm = FileManager.default
        let sshDir = fm.homeDirectoryForCurrentUser.appendingPathComponent(".ssh", isDirectory: true)
        if !fm.fileExists(atPath: sshDir.path) {
            try fm.createDirectory(at: sshDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        let configURL = sshDir.appendingPathComponent("config")
        let existing = (try? String(contentsOf: configURL, encoding: .utf8)) ?? ""

        let proxyPath = proxyExecutablePath()
        var entries = parseExistingManagedEntries(from: existing)

        // Ensure target host + any other online Herdr hosts are present/updated
        var hostsToSync: [OnlineHost] = allHosts.filter { $0.hostID.hasPrefix("herdr-") }
        if !hostsToSync.contains(where: { $0.hostID == host.hostID }) {
            hostsToSync.append(host)
        }

        // Resolve unique aliases across synced hosts
        var usedAliases = Set<String>()
        var targetAlias = alias(for: host)
        for h in hostsToSync {
            var candidate = alias(for: h)
            if usedAliases.contains(candidate) {
                let tail = String(h.hostID.suffix(4)).lowercased().filter { $0.isLetter || $0.isNumber }
                candidate = "\(candidate)-\(tail)"
            }
            usedAliases.insert(candidate)
            let entry = ManagedHostEntry(
                alias: candidate,
                hostID: h.hostID,
                profileID: profileID,
                proxyPath: proxyPath
            )
            entries.removeAll { $0.hostID == h.hostID || $0.alias == candidate }
            entries.append(entry)
            if h.hostID == host.hostID {
                targetAlias = candidate
            }
        }

        entries.sort { $0.alias < $1.alias }
        let block = renderManagedBlock(entries)
        let updated = upsertManagedBlock(block, into: existing)

        try updated.write(to: configURL, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        return targetAlias
    }

    private static func renderManagedBlock(_ entries: [ManagedHostEntry]) -> String {
        var lines: [String] = [beginMarker]
        for e in entries {
            let escapedProxy = e.proxyPath.replacingOccurrences(of: "\"", with: "\\\"")
            let profileArg = e.profileID.isEmpty ? "" : " --profile \(e.profileID)"
            lines.append("Host \(e.alias)")
            lines.append("  HostName \(e.hostID).tether.local")
            lines.append("  HostKeyAlias \(e.hostID).tether.local")
            lines.append("  Compression yes")
            lines.append("  ServerAliveInterval 15")
            lines.append("  ServerAliveCountMax 3")
            lines.append("  ControlMaster auto")
            lines.append("  ControlPath ~/.ssh/tether-cm-%C")
            lines.append("  ControlPersist 10m")
            lines.append("  StrictHostKeyChecking accept-new")
            lines.append("  ProxyCommand \"\(escapedProxy)\" --host \(e.hostID)\(profileArg)")
            lines.append("")
        }
        lines.append(endMarker)
        return lines.joined(separator: "\n")
    }

    private static func parseExistingManagedEntries(from content: String) -> [ManagedHostEntry] {
        guard let startRange = content.range(of: beginMarker),
              let endRange = content.range(of: endMarker, range: startRange.upperBound..<content.endIndex) else {
            return []
        }
        let body = String(content[startRange.upperBound..<endRange.lowerBound])
        var results: [ManagedHostEntry] = []
        var curAlias: String?
        var curHostID: String?
        var curProfileID: String = ""
        var curProxy: String = proxyExecutablePath()

        func flush() {
            if let a = curAlias, let h = curHostID {
                results.append(ManagedHostEntry(alias: a, hostID: h, profileID: curProfileID, proxyPath: curProxy))
            }
            curAlias = nil
            curHostID = nil
            curProfileID = ""
        }

        for rawLine in body.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Host ") {
                flush()
                curAlias = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("ProxyCommand ") {
                if let hostRange = line.range(of: "--host ") {
                    let rest = line[hostRange.upperBound...]
                    curHostID = rest.split(separator: " ").first.map(String.init)
                }
                if let profRange = line.range(of: "--profile ") {
                    let rest = line[profRange.upperBound...]
                    curProfileID = rest.split(separator: " ").first.map(String.init) ?? ""
                }
                if let firstQ = line.firstIndex(of: "\""),
                   let secondQ = line[line.index(after: firstQ)...].firstIndex(of: "\"") {
                    curProxy = String(line[line.index(after: firstQ)..<secondQ])
                }
            }
        }
        flush()
        return results
    }

    private static func upsertManagedBlock(_ block: String, into existing: String) -> String {
        if let startRange = existing.range(of: beginMarker),
           let endRange = existing.range(of: endMarker, range: startRange.upperBound..<existing.endIndex) {
            var out = existing
            out.replaceSubrange(startRange.lowerBound..<endRange.upperBound, with: block)
            if !out.hasSuffix("\n") { out.append("\n") }
            return out
        }
        let trimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return block + "\n"
        }
        // Prepend above user blocks so `Host tether-*` takes precedence over any trailing `Host *`
        return block + "\n\n" + existing + (existing.hasSuffix("\n") ? "" : "\n")
    }
}
