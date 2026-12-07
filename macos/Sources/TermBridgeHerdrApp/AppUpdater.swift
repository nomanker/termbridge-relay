import AppKit
import Foundation

struct ReleaseUpdateInfo: Equatable {
    let version: String
    let tagName: String
    let downloadURL: URL
    let releaseNotesURL: URL?
}

enum UpdateCheckState: Equatable {
    case idle
    case checking
    case upToDate
    case available(ReleaseUpdateInfo)
    case downloading(String)
    case failed(String)
}

enum AppUpdater {
    private static let latestReleaseAPI = URL(string: "https://api.github.com/repos/nomanker/termbridge-relay/releases/latest")!

    static var currentVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0.0.0"
    }

    static var currentArch: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    static func checkForUpdates() async throws -> ReleaseUpdateInfo? {
        var request = URLRequest(url: latestReleaseAPI)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("TermBridgeHerdr/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 12

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "AppUpdater", code: code, userInfo: [
                NSLocalizedDescriptionKey: "GitHub 接口返回 HTTP \(code)"
            ])
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tagName = json["tag_name"] as? String,
              let assets = json["assets"] as? [[String: Any]] else {
            throw NSError(domain: "AppUpdater", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "无法解析 Release 信息"
            ])
        }

        let remoteVersion = tagName.hasPrefix("v") ? String(tagName.dropFirst()) : tagName
        guard isNewerVersion(remote: remoteVersion, current: currentVersion) else {
            return nil
        }

        let expectedAsset = "TermBridge-Herdr-macos-\(currentArch).zip"
        guard let asset = assets.first(where: { ($0["name"] as? String) == expectedAsset }),
              let urlStr = asset["browser_download_url"] as? String,
              let downloadURL = URL(string: urlStr) else {
            throw NSError(domain: "AppUpdater", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Release \(tagName) 中暂未找到 \(expectedAsset)（可能仍在构建中，请稍候 1 分钟再试）"
            ])
        }

        let notesURL = (json["html_url"] as? String).flatMap(URL.init(string:))
        return ReleaseUpdateInfo(
            version: remoteVersion,
            tagName: tagName,
            downloadURL: downloadURL,
            releaseNotesURL: notesURL
        )
    }

    /// Downloads the release zip, unpacks it, validates the app bundle, spawns a
    /// detached swap script targeting the current `.app` location, and exits so
    /// the new version launches automatically.
    static func downloadAndInstall(_ info: ReleaseUpdateInfo) async throws {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app" else {
            throw NSError(domain: "AppUpdater", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "仅支持在 .app 安装包内自动覆盖更新"
            ])
        }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tb-macos-update-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let zipURL = workDir.appendingPathComponent("update.zip")
        var req = URLRequest(url: info.downloadURL)
        req.setValue("TermBridgeHerdr/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 120

        let (tempDownloadURL, response) = try await URLSession.shared.download(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "AppUpdater", code: code, userInfo: [
                NSLocalizedDescriptionKey: "下载更新包失败（HTTP \(code)）"
            ])
        }

        if FileManager.default.fileExists(atPath: zipURL.path) {
            try FileManager.default.removeItem(at: zipURL)
        }
        try FileManager.default.moveItem(at: tempDownloadURL, to: zipURL)

        let extractDir = workDir.appendingPathComponent("extracted")
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zipURL.path, extractDir.path]
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else {
            throw NSError(domain: "AppUpdater", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "解压更新包失败"
            ])
        }

        let newAppURL = extractDir.appendingPathComponent("TermBridge Herdr.app")
        let newExecURL = newAppURL.appendingPathComponent("Contents/MacOS/TermBridgeHerdrApp")
        guard FileManager.default.isExecutableFile(atPath: newExecURL.path) else {
            throw NSError(domain: "AppUpdater", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "更新包内容不完整"
            ])
        }

        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
        #!/usr/bin/env bash
        set -euo pipefail
        for _ in $(seq 1 40); do
          if ! kill -0 \(pid) 2>/dev/null; then break; fi
          sleep 0.25
        done
        rm -rf "$1"
        cp -R "$2" "$1"
        xattr -dr com.apple.quarantine "$1" 2>/dev/null || true
        open -a "$1"
        rm -rf "$3"
        """
        let scriptURL = workDir.appendingPathComponent("apply-update.sh")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/bash")
        launcher.arguments = [scriptURL.path, bundleURL.path, newAppURL.path, workDir.path]
        launcher.standardOutput = FileHandle.nullDevice
        launcher.standardError = FileHandle.nullDevice
        try launcher.run()
    }

    static func isNewerVersion(remote: String, current: String) -> Bool {
        let rParts = remote.split(separator: ".").map { Int($0) ?? 0 }
        let cParts = current.split(separator: ".").map { Int($0) ?? 0 }
        let count = max(rParts.count, cParts.count)
        for i in 0..<count {
            let rv = i < rParts.count ? rParts[i] : 0
            let cv = i < cParts.count ? cParts[i] : 0
            if rv != cv { return rv > cv }
        }
        return false
    }
}
