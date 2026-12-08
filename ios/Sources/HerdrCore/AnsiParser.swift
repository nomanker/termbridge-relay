import Foundation
import SwiftUI

/// Parses ANSI SGR escape sequences (16-color, 256-color xterm, 24-bit TrueColor,
/// bold, dim, italic, underline, strikethrough, inverse) into SwiftUI [AttributedString],
/// while stripping non-SGR CSI/OSC sequences cleanly.
public enum AnsiParser {
    public static let defaultForeground = Color(red: 0.902, green: 0.929, blue: 0.953)
    public static let defaultBackground = Color(red: 0.051, green: 0.067, blue: 0.090)

    private static let standard16: [Color] = [
        Color(red: 0.282, green: 0.310, blue: 0.345), // 0 black
        Color(red: 1.000, green: 0.482, blue: 0.447), // 1 red
        Color(red: 0.247, green: 0.725, blue: 0.314), // 2 green
        Color(red: 0.824, green: 0.600, blue: 0.133), // 3 yellow
        Color(red: 0.345, green: 0.651, blue: 1.000), // 4 blue
        Color(red: 0.737, green: 0.549, blue: 1.000), // 5 magenta
        Color(red: 0.224, green: 0.773, blue: 0.812), // 6 cyan
        Color(red: 0.694, green: 0.729, blue: 0.769), // 7 white
        Color(red: 0.431, green: 0.463, blue: 0.506), // 8 bright black
        Color(red: 1.000, green: 0.631, blue: 0.596), // 9 bright red
        Color(red: 0.337, green: 0.827, blue: 0.392), // 10 bright green
        Color(red: 0.890, green: 0.702, blue: 0.255), // 11 bright yellow
        Color(red: 0.475, green: 0.753, blue: 1.000), // 12 bright blue
        Color(red: 0.824, green: 0.659, blue: 1.000), // 13 bright magenta
        Color(red: 0.337, green: 0.831, blue: 0.867), // 14 bright cyan
        Color(red: 0.941, green: 0.965, blue: 0.988), // 15 bright white
    ]

    private struct SgrState {
        var fg: Color? = nil
        var bg: Color? = nil
        var bold = false
        var dim = false
        var italic = false
        var underline = false
        var strikethrough = false
        var inverse = false

        mutating func reset() {
            fg = nil
            bg = nil
            bold = false
            dim = false
            italic = false
            underline = false
            strikethrough = false
            inverse = false
        }

        func apply(to run: inout AttributedString) {
            var resolvedFg = fg
            var resolvedBg = bg
            if inverse {
                let ofg = resolvedFg ?? AnsiParser.defaultForeground
                let obg = resolvedBg ?? AnsiParser.defaultBackground
                resolvedFg = obg
                resolvedBg = ofg
            }
            if dim {
                resolvedFg = (resolvedFg ?? AnsiParser.defaultForeground).opacity(0.62)
            }
            if let resolvedFg {
                run.foregroundColor = resolvedFg
            }
            if let resolvedBg {
                run.backgroundColor = resolvedBg
            }
            if bold && italic {
                run.inlinePresentationIntent = [.stronglyEmphasized, .emphasized]
            } else if bold {
                run.inlinePresentationIntent = .stronglyEmphasized
            } else if italic {
                run.inlinePresentationIntent = .emphasized
            }
            if underline {
                run.underlineStyle = .single
            }
            if strikethrough {
                run.strikethroughStyle = .single
            }
        }
    }

    public static func parse(_ input: String) -> AttributedString {
        if input.isEmpty { return AttributedString("") }
        var result = AttributedString()
        var state = SgrState()
        var chunk = ""

        func flush() {
            guard !chunk.isEmpty else { return }
            var piece = AttributedString(chunk)
            state.apply(to: &piece)
            result.append(piece)
            chunk.removeAll(keepingCapacity: true)
        }

        let scalars = Array(input.unicodeScalars)
        let n = scalars.count
        var i = 0
        while i < n {
            let s = scalars[i]
            if s.value == 0x1B && i + 1 < n {
                let next = scalars[i + 1]
                if next == "[" {
                    var j = i + 2
                    while j < n && !(scalars[j].value >= 0x40 && scalars[j].value <= 0x7E) {
                        j += 1
                    }
                    if j < n {
                        if scalars[j] == "m" {
                            flush()
                            let params = String(String.UnicodeScalarView(scalars[(i + 2)..<j]))
                            applySgr(&state, params: params)
                        }
                        i = j + 1
                        continue
                    }
                } else if next == "]" {
                    var j = i + 2
                    while j < n {
                        if scalars[j].value == 0x07 {
                            j += 1
                            break
                        }
                        if scalars[j].value == 0x1B && j + 1 < n && scalars[j + 1] == "\\" {
                            j += 2
                            break
                        }
                        j += 1
                    }
                    i = j
                    continue
                } else if next == "(" || next == ")" || next == "*" || next == "+" {
                    i = min(n, i + 3)
                    continue
                } else {
                    i = min(n, i + 2)
                    continue
                }
            }
            if s != "\r" {
                chunk.unicodeScalars.append(s)
            }
            i += 1
        }
        flush()
        return result
    }

    public static func stripAnsi(_ input: String) -> String {
        String(parse(input).characters)
    }

    public static func trimTrailingBlankLines(_ raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while lines.count > 1 && stripAnsi(lines.last ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    private static func applySgr(_ state: inout SgrState, params: String) {
        if params.isEmpty {
            state.reset()
            return
        }
        let codes = params.split(whereSeparator: { $0 == ";" || $0 == ":" }).map { Int($0) ?? 0 }
        var idx = 0
        while idx < codes.count {
            let code = codes[idx]
            switch code {
            case 0: state.reset()
            case 1: state.bold = true
            case 2: state.dim = true
            case 3: state.italic = true
            case 4: state.underline = true
            case 7: state.inverse = true
            case 9: state.strikethrough = true
            case 21, 22:
                state.bold = false
                state.dim = false
            case 23: state.italic = false
            case 24: state.underline = false
            case 27: state.inverse = false
            case 29: state.strikethrough = false
            case 30...37: state.fg = standard16[code - 30]
            case 39: state.fg = nil
            case 40...47: state.bg = standard16[code - 40]
            case 49: state.bg = nil
            case 90...97: state.fg = standard16[8 + (code - 90)]
            case 100...107: state.bg = standard16[8 + (code - 100)]
            case 38, 48:
                let isFg = code == 38
                if idx + 1 < codes.count {
                    let mode = codes[idx + 1]
                    if mode == 5, idx + 2 < codes.count {
                        let resolved = xterm256Color(codes[idx + 2])
                        if isFg { state.fg = resolved } else { state.bg = resolved }
                        idx += 2
                    } else if mode == 2, idx + 4 < codes.count {
                        let r = Double(max(0, min(255, codes[idx + 2]))) / 255.0
                        let g = Double(max(0, min(255, codes[idx + 3]))) / 255.0
                        let b = Double(max(0, min(255, codes[idx + 4]))) / 255.0
                        let resolved = Color(red: r, green: g, blue: b)
                        if isFg { state.fg = resolved } else { state.bg = resolved }
                        idx += 4
                    }
                }
            default:
                break
            }
            idx += 1
        }
    }

    private static func xterm256Color(_ index: Int) -> Color {
        let n = max(0, min(255, index))
        if n < 16 { return standard16[n] }
        if n <= 231 {
            let cube = n - 16
            let r = cube / 36
            let g = (cube % 36) / 6
            let b = cube % 6
            let levels: [Double] = [0, 95, 135, 175, 215, 255]
            return Color(red: levels[r] / 255.0, green: levels[g] / 255.0, blue: levels[b] / 255.0)
        }
        let gray = Double(8 + (n - 232) * 10) / 255.0
        return Color(red: gray, green: gray, blue: gray)
    }
}
