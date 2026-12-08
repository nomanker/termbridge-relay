import Foundation

public struct DiagEntry: Identifiable, Equatable {
    public let id = UUID()
    public let timestampMs: Int64
    public let level: String
    public let tag: String
    public let message: String

    public func formattedLine() -> String {
        "\(Self.formatTime(timestampMs)) [\(level)/\(tag)] \(message)"
    }

    public func toDictionary() -> [String: Any] {
        [
            "ts": timestampMs,
            "time": Self.formatTime(timestampMs),
            "level": level,
            "tag": tag,
            "msg": message,
        ]
    }

    private static func formatTime(_ ms: Int64) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "HH:mm:ss.SSS"
        return fmt.string(from: Date(timeIntervalSince1970: Double(ms) / 1000.0))
    }
}

/// Thread-safe, sanitized 300-entry ring buffer for in-app viewing and
/// read-only remote `tb-diag` queries. Never logs secrets, pins, or pane text.
public final class AppDiagnostics {
    public static let shared = AppDiagnostics()

    private static let maxEntries = 300
    private static let diagEnabledKey = "termbridge_herdr_ios_remote_diag"

    private let lock = NSLock()
    private var entries: [DiagEntry] = []
    private let startedAt = Date()
    private var statusProvider: (() -> [String: Any])?

    public var isRemoteDiagEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.diagEnabledKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: Self.diagEnabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.diagEnabledKey)
            info("DIAG", "remote diagnostics \(newValue ? "enabled" : "disabled")")
        }
    }

    public func configure(statusProvider: @escaping () -> [String: Any]) {
        lock.lock()
        self.statusProvider = statusProvider
        lock.unlock()
    }

    public func info(_ tag: String, _ message: String) { record("I", tag, message) }
    public func warn(_ tag: String, _ message: String) { record("W", tag, message) }
    public func error(_ tag: String, _ message: String) { record("E", tag, message) }

    private func record(_ level: String, _ tag: String, _ raw: String) {
        let clean = String(Self.sanitize(raw).prefix(400))
        let entry = DiagEntry(
            timestampMs: Int64(Date().timeIntervalSince1970 * 1000.0),
            level: level,
            tag: tag,
            message: clean
        )
        lock.lock()
        entries.append(entry)
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
        }
        lock.unlock()
    }

    public func recentEntries(limit: Int = 200) -> [DiagEntry] {
        lock.lock()
        defer { lock.unlock() }
        if entries.count <= limit { return entries }
        return Array(entries.suffix(limit))
    }

    public func buildSnapshotData(
        appVersion: String,
        deviceDescription: String,
        osVersion: String,
        limit: Int = 250
    ) -> Data {
        lock.lock()
        let provider = statusProvider
        lock.unlock()

        let logs = recentEntries(limit: limit).map { $0.toDictionary() }
        let payload: [String: Any] = [
            "ok": true,
            "appVersion": appVersion,
            "versionCode": 1,
            "device": deviceDescription,
            "androidSdk": osVersion,
            "uptimeSec": Int64(Date().timeIntervalSince(startedAt)),
            "state": provider?() ?? [:],
            "logCount": logs.count,
            "logs": logs,
        ]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{\"ok\":false}".utf8)
    }

    public func formatPlainText(appVersion: String, deviceDescription: String, limit: Int = 150) -> String {
        var lines = [
            "=== TermBridge Herdr iOS Diagnostics ===",
            "Version: v\(appVersion)",
            "Device: \(deviceDescription)",
            "Uptime: \(Int64(Date().timeIntervalSince(startedAt)))s",
            "--- Logs ---",
        ]
        for e in recentEntries(limit: limit) {
            lines.append(e.formattedLine())
        }
        return lines.joined(separator: "\n")
    }

    public static func sanitize(_ input: String) -> String {
        var out = input
        out = out.replacingOccurrences(of: #"secret=[^\s&]+"#, with: "secret=[REDACTED]", options: [.regularExpression, .caseInsensitive])
        out = out.replacingOccurrences(of: #"dtoken=[^\s&]+"#, with: "dtoken=[REDACTED]", options: [.regularExpression, .caseInsensitive])
        out = out.replacingOccurrences(of: #"Bearer\s+[^\s,;]+"#, with: "Bearer [REDACTED]", options: [.regularExpression, .caseInsensitive])
        out = out.replacingOccurrences(of: #"pin=[a-fA-F0-9]{16,}"#, with: "pin=[REDACTED]", options: [.regularExpression, .caseInsensitive])
        out = out.replacingOccurrences(of: #"tb1_[A-Za-z0-9_-]+"#, with: "tb1_[REDACTED]", options: .regularExpression)
        return out
    }
}
