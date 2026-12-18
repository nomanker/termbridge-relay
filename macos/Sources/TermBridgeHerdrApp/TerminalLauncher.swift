import AppKit
import Foundation

enum TerminalApp: String, CaseIterable, Identifiable {
    case ghostty = "Ghostty"
    case iterm = "iTerm2"
    case wezterm = "WezTerm"
    case kitty = "Kitty"
    case terminal = "Terminal"

    var id: String { rawValue }

    var appPath: String {
        switch self {
        case .ghostty: return "/Applications/Ghostty.app"
        case .iterm: return "/Applications/iTerm.app"
        case .wezterm: return "/Applications/WezTerm.app"
        case .kitty: return "/Applications/kitty.app"
        case .terminal: return "/System/Applications/Utilities/Terminal.app"
        }
    }

    var isInstalled: Bool {
        FileManager.default.fileExists(atPath: appPath)
    }

    static var installedApps: [TerminalApp] {
        let found = allCases.filter(\.isInstalled)
        return found.isEmpty ? [.terminal] : found
    }

    static func defaultInstalled() -> TerminalApp {
        for candidate in [TerminalApp.ghostty, .iterm, .wezterm, .kitty, .terminal] {
            if candidate.isInstalled { return candidate }
        }
        return .terminal
    }
}

enum TerminalLauncher {
    /// Writes a self-deleting chmod-600 launcher script so secrets never appear
    /// in shell history or `ps` arguments, then opens it in the selected terminal.
    static func launchRemoteHerdr(
        tbHerdrBin: URL,
        config: RelayConfig,
        targetHostID: String,
        targetHostName: String,
        terminal: TerminalApp
    ) throws {
        let scriptURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tb-herdr-launch-\(UUID().uuidString.prefix(8)).sh")

        let script = """
        #!/usr/bin/env bash
        rm -f "$0"
        set -euo pipefail
        unset HERDR HERDR_SESSION HERDR_PANE_ID HERDR_WORKSPACE_ID HERDR_TAB_ID HERDR_SOCKET_PATH
        export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
        export RELAY_URL=\(shellQuote(config.effectiveRelayTemplate))
        export TB_DISCOVERY_URL=\(shellQuote(config.discoveryURL.trimmingCharacters(in: .whitespacesAndNewlines)))
        export TB_DISCOVERY_TOKEN=\(shellQuote(config.discoveryToken.trimmingCharacters(in: .whitespacesAndNewlines)))
        export TB_SECRET=\(shellQuote(config.secret))
        export TB_TLS_PIN=\(shellQuote(config.normalizedPin))
        printf '\\033]0;Herdr · %s\\007' \(shellQuote(targetHostName))
        echo "正在通过中继连接到 \(targetHostName) (\(targetHostID))..."
        exec \(shellQuote(tbHerdrBin.path)) --host \(shellQuote(targetHostID)) --exec
        """

        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        try openScript(scriptURL, in: terminal)
    }

    /// Launches native `herdr --remote <sshAlias>` using the SSH host entry configured
    /// in `~/.ssh/config` (backed by `TetherSshProxy` over Tether's encrypted Relay with
    /// OpenSSH `-C` compression and `ControlPersist` multiplexing).
    static func launchNativeHerdrSSH(
        sshAlias: String,
        targetHostName: String,
        terminal: TerminalApp
    ) throws {
        let scriptURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tether-ssh-launch-\(UUID().uuidString.prefix(8)).sh")

        let script = """
        #!/usr/bin/env bash
        rm -f "$0"
        set -euo pipefail
        unset HERDR HERDR_SESSION HERDR_PANE_ID HERDR_WORKSPACE_ID HERDR_TAB_ID HERDR_SOCKET_PATH
        export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
        printf '\\033]0;Herdr SSH · %s\\007' \(shellQuote(targetHostName))
        echo "正在通过原生 SSH 隧道连接到 \(targetHostName) (\(sshAlias))..."
        echo "提示：如需永久加入本机 Herdr 左侧多机栏，运行：herdr machine add \(sshAlias)"
        exec herdr --remote \(shellQuote(sshAlias))
        """

        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        try openScript(scriptURL, in: terminal)
    }

    private static func openScript(_ scriptURL: URL, in terminal: TerminalApp) throws {
        switch terminal {
        case .iterm:
            let appleScript = """
            tell application "iTerm"
                activate
                create window with default profile command "/bin/bash '\(escapeAppleScript(scriptURL.path))'"
            end tell
            """
            try runAppleScript(appleScript)

        case .terminal:
            let appleScript = """
            tell application "Terminal"
                activate
                do script "/bin/bash '\(escapeAppleScript(scriptURL.path))'"
            end tell
            """
            try runAppleScript(appleScript)

        case .ghostty:
            try runOpen(app: "Ghostty", args: ["-e", "/bin/bash", scriptURL.path])

        case .wezterm:
            try runOpen(app: "WezTerm", args: ["start", "--", "/bin/bash", scriptURL.path])

        case .kitty:
            try runOpen(app: "kitty", args: ["/bin/bash", scriptURL.path])
        }
    }

    private static func runOpen(app: String, args: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-na", app, "--args"] + args
        try proc.run()
    }

    private static func runAppleScript(_ source: String) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", source]
        let stderr = Pipe()
        proc.standardError = stderr
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errText = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw NSError(domain: "TermBridgeHerdr", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: errText.isEmpty ? "无法启动终端应用（请在系统设置允许自动化权限）" : errText.trimmingCharacters(in: .whitespacesAndNewlines)
            ])
        }
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    private static func escapeAppleScript(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}
