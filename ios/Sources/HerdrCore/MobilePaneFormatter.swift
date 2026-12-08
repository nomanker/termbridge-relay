import Foundation
import SwiftUI

public enum PaneBlock: Identifiable, Equatable {
    case divider(id: Int)
    case taskItem(id: Int, text: AttributedString)
    case textGroup(id: Int, text: AttributedString)

    public var id: Int {
        switch self {
        case .divider(let id): return id
        case .taskItem(let id, _): return id
        case .textGroup(let id, _): return id
        }
    }
}

public struct MobilePaneDocument: Equatable {
    public let blocks: [PaneBlock]
    public let footerHint: String?

    public init(blocks: [PaneBlock], footerHint: String? = nil) {
        self.blocks = blocks
        self.footerHint = footerHint
    }
}

/// Adapts wide desktop Herdr screens (180+ cols) into a crisp mobile layout:
/// - Converts repeated box-drawing rules (`────...`) into native single-line dividers
/// - Strips trailing padding spaces & collapses excess blank lines
/// - Hides the duplicate bottom desktop prompt box (`─── / > / ───`)
/// - Extracts bottom status hints into a clean single-line sub-toolbar pill
public enum MobilePaneFormatter {
    private static let horizontalRulePattern = #"^[\s┌┐└┘├┤┬┴┼╭╮╰╯]*[─━═╌┄┈\-_=]{8,}[\s┌┐└┘├┤┬┴┼╭╮╰╯]*$"#
    private static let emptyPromptPattern = #"^\s*[>›❯]\s*$"#
    private static let shortcutHintPattern = #"^\s*\?\s+for shortcuts\b.*$"#
    private static let modelFooterPattern = #"^\s*(?:auto\s*·|gpt-[\w.-]+\b|claude[\w.-]*\b|ctx\s+[█▓▒░·]|esc to (?:cancel|interrupt)\b|press up to edit queued messages\b).*$"#
    private static let runningTaskPattern = #"^\s*[●○◉⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]\s+\[\d{2}:\d{2}:\d{2}\]\s+.+"#

    public static func format(_ rawAnsi: String) -> MobilePaneDocument {
        let normalized = rawAnsi.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "")
        var lines: [(ansi: String, plain: String)] = normalized
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { sub in
                let trimmedRight = trimTrailingSpaces(String(sub))
                return (trimmedRight, AnsiParser.stripAnsi(trimmedRight))
            }

        while let last = lines.last, last.plain.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }

        var footerParts: [String] = []
        var scan = 0
        while let last = lines.last, scan < 4 {
            let plain = last.plain.trimmingCharacters(in: .whitespaces)
            if plain.isEmpty {
                lines.removeLast()
            } else if matches(plain, pattern: shortcutHintPattern, caseInsensitive: true) {
                lines.removeLast()
                scan += 1
            } else if matches(plain, pattern: modelFooterPattern, caseInsensitive: true) {
                footerParts.insert(plain, at: 0)
                lines.removeLast()
                scan += 1
            } else {
                break
            }
        }

        stripEmptyBottomPromptBox(&lines)

        while let last = lines.last,
              last.plain.trimmingCharacters(in: .whitespaces).isEmpty || matches(last.plain, pattern: horizontalRulePattern) {
            lines.removeLast()
        }

        var blocks: [PaneBlock] = []
        var textBuf: [String] = []
        var consecutiveBlanks = 0
        var nextId = 0

        func flushText() {
            while let first = textBuf.first, AnsiParser.stripAnsi(first).trimmingCharacters(in: .whitespaces).isEmpty {
                textBuf.removeFirst()
            }
            while let last = textBuf.last, AnsiParser.stripAnsi(last).trimmingCharacters(in: .whitespaces).isEmpty {
                textBuf.removeLast()
            }
            guard !textBuf.isEmpty else { return }
            let parsed = AnsiParser.parse(textBuf.joined(separator: "\n"))
            let linked = FilePathDetector.attachLinks(to: parsed)
            blocks.append(.textGroup(id: nextId, text: linked))
            nextId += 1
            textBuf.removeAll(keepingCapacity: true)
        }

        for item in lines {
            let trimmedPlain = item.plain.trimmingCharacters(in: .whitespaces)
            if trimmedPlain.isEmpty {
                consecutiveBlanks += 1
                if consecutiveBlanks == 1 && !textBuf.isEmpty {
                    textBuf.append("")
                }
            } else if matches(item.plain, pattern: horizontalRulePattern) {
                consecutiveBlanks = 0
                flushText()
                if case .divider = blocks.last {
                    // skip duplicate adjacent divider
                } else if !blocks.isEmpty {
                    blocks.append(.divider(id: nextId))
                    nextId += 1
                }
            } else if matches(item.plain, pattern: runningTaskPattern) {
                consecutiveBlanks = 0
                flushText()
                let trimmedStart = item.ansi.drop(while: { $0 == " " || $0 == "\t" })
                blocks.append(.taskItem(id: nextId, text: AnsiParser.parse(String(trimmedStart))))
                nextId += 1
            } else {
                consecutiveBlanks = 0
                textBuf.append(item.ansi)
            }
        }
        flushText()

        while case .divider = blocks.last {
            blocks.removeLast()
        }

        let footerHint = footerParts
            .joined(separator: " · ")
            .replacingOccurrences(of: #"\s{2,}"#, with: " · ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)

        return MobilePaneDocument(
            blocks: blocks,
            footerHint: footerHint.isEmpty ? nil : footerHint
        )
    }

    private static func stripEmptyBottomPromptBox(_ lines: inout [(ansi: String, plain: String)]) {
        let searchStart = max(0, lines.count - 16)
        var promptIdx = -1
        for i in stride(from: lines.count - 1, through: searchStart, by: -1) {
            if matches(lines[i].plain, pattern: emptyPromptPattern) {
                promptIdx = i
                break
            }
        }
        guard promptIdx >= 0 else { return }

        var startIdx = promptIdx
        var i = promptIdx - 1
        while i >= 0 && lines[i].plain.trimmingCharacters(in: .whitespaces).isEmpty { i -= 1 }
        if i >= 0 && matches(lines[i].plain, pattern: horizontalRulePattern) {
            startIdx = i
        }

        var endIdx = promptIdx
        var j = promptIdx + 1
        while j < lines.count && lines[j].plain.trimmingCharacters(in: .whitespaces).isEmpty { j += 1 }
        if j < lines.count && matches(lines[j].plain, pattern: horizontalRulePattern) {
            endIdx = j
        }

        if startIdx < promptIdx || endIdx > promptIdx {
            lines.removeSubrange(startIdx...endIdx)
        }
    }

    private static func trimTrailingSpaces(_ s: String) -> String {
        var end = s.endIndex
        while end > s.startIndex {
            let prev = s.index(before: end)
            if s[prev] == " " || s[prev] == "\t" {
                end = prev
            } else {
                break
            }
        }
        return String(s[..<end])
    }

    private static func matches(_ text: String, pattern: String, caseInsensitive: Bool = false) -> Bool {
        var opts: String.CompareOptions = [.regularExpression]
        if caseInsensitive { opts.insert(.caseInsensitive) }
        return text.range(of: pattern, options: opts) != nil
    }
}
