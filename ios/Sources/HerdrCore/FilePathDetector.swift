import Foundation
import SwiftUI

public struct DetectedFile: Identifiable, Equatable {
    public let remotePath: String
    public let fileName: String
    public let shortDir: String
    public var id: String { remotePath }

    public init(remotePath: String, fileName: String, shortDir: String) {
        self.remotePath = remotePath
        self.fileName = fileName
        self.shortDir = shortDir
    }
}

/// Detects downloadable Mac file paths & web URLs in Herdr output and attaches
/// inline clickable links (`tbfile://download?path=...` and `https://...`) to
/// SwiftUI [AttributedString] runs.
public enum FilePathDetector {
    private static let fileRegex = try! NSRegularExpression(
        pattern: #"(?:file://)?(?:~/|/(?:Users|tmp|var|opt|Applications|Library)/)[^\s"'`<>()\[\]{}]+"#
    )
    private static let urlRegex = try! NSRegularExpression(
        pattern: #"https?://[^\s"'`<>()\[\]{}]+"#
    )
    private static let extRegex = try! NSRegularExpression(pattern: #"\.[a-zA-Z0-9]{1,12}$"#)
    private static let lineAnchorRegex = try! NSRegularExpression(pattern: #"(?:#L\d+(?:-L?\d+)?|:\d+(?::\d+)?)$"#)
    private static let trailingPunct = CharacterSet(charactersIn: ".,;:!?) ]}>、，。）】")

    public static func detect(_ rawAnsiOrText: String, maxResults: Int = 30) -> [DetectedFile] {
        let plain = AnsiParser.stripAnsi(rawAnsiOrText)
        let ns = plain as NSString
        let matches = fileRegex.matches(in: plain, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return [] }

        var seen = Set<String>()
        var result: [DetectedFile] = []

        for match in matches.reversed() {
            let raw = ns.substring(with: match.range)
            guard let cleaned = cleanPath(raw), seen.insert(cleaned).inserted else { continue }
            let fileName = (cleaned as NSString).lastPathComponent
            let parent = (cleaned as NSString).deletingLastPathComponent
            let parts = parent.split(separator: "/").map(String.init)
            let shortDir = parts.count <= 2 ? parent : "…/\(parts.suffix(2).joined(separator: "/"))"
            result.append(DetectedFile(remotePath: cleaned, fileName: fileName, shortDir: shortDir))
            if result.count >= maxResults { break }
        }
        return result
    }

    public static func attachLinks(to source: AttributedString) -> AttributedString {
        let plain = String(source.characters)
        guard !plain.isEmpty else { return source }
        var out = source
        let ns = plain as NSString
        let fullRange = NSRange(location: 0, length: ns.length)

        let linkColor = Color(red: 0.345, green: 0.651, blue: 1.000)

        for match in fileRegex.matches(in: plain, range: fullRange) {
            let raw = ns.substring(with: match.range)
            guard let cleaned = cleanPath(raw),
                  let swiftRange = Range(trimmedNSRange(raw: raw, nsRange: match.range), in: plain),
                  let lower = AttributedString.Index(swiftRange.lowerBound, within: out),
                  let upper = AttributedString.Index(swiftRange.upperBound, within: out) else {
                continue
            }
            var comps = URLComponents()
            comps.scheme = "tbfile"
            comps.host = "download"
            comps.queryItems = [URLQueryItem(name: "path", value: cleaned)]
            if let url = comps.url {
                out[lower..<upper].link = url
                out[lower..<upper].foregroundColor = linkColor
                out[lower..<upper].underlineStyle = .single
            }
        }

        for match in urlRegex.matches(in: plain, range: fullRange) {
            let raw = ns.substring(with: match.range)
            let trimmedRange = trimmedNSRange(raw: raw, nsRange: match.range)
            let cleanUrlStr = ns.substring(with: trimmedRange)
            guard let url = URL(string: cleanUrlStr),
                  let swiftRange = Range(trimmedRange, in: plain),
                  let lower = AttributedString.Index(swiftRange.lowerBound, within: out),
                  let upper = AttributedString.Index(swiftRange.upperBound, within: out) else {
                continue
            }
            out[lower..<upper].link = url
            out[lower..<upper].foregroundColor = linkColor
            out[lower..<upper].underlineStyle = .single
        }

        return out
    }

    public static func extractRemotePath(fromLink url: URL) -> String? {
        guard url.scheme == "tbfile", url.host == "download",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        return comps.queryItems?.first(where: { $0.name == "path" })?.value
    }

    private static func cleanPath(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("file://") {
            s = String(s.dropFirst("file://".count))
        }
        s = trimTrailingPunct(s)
        let ns = s as NSString
        s = lineAnchorRegex.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: ns.length), withTemplate: "")
        while s.hasSuffix("/") { s.removeLast() }
        guard s.count >= 4 else { return nil }
        let fileName = (s as NSString).lastPathComponent
        guard !fileName.isEmpty,
              !fileName.lowercased().hasSuffix(".sock"),
              extRegex.firstMatch(in: fileName, range: NSRange(location: 0, length: (fileName as NSString).length)) != nil else {
            return nil
        }
        return s
    }

    private static func trimTrailingPunct(_ s: String) -> String {
        var scalars = s.unicodeScalars
        while let last = scalars.last, trailingPunct.contains(last) {
            scalars.removeLast()
        }
        return String(scalars)
    }

    private static func trimmedNSRange(raw: String, nsRange: NSRange) -> NSRange {
        let trimmed = trimTrailingPunct(raw)
        let diff = (raw as NSString).length - (trimmed as NSString).length
        return NSRange(location: nsRange.location, length: max(0, nsRange.length - diff))
    }
}
