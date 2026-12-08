import SwiftUI

enum HerdrColors {
    static let background = Color(red: 0.051, green: 0.067, blue: 0.090)       // #0D1117
    static let surface = Color(red: 0.086, green: 0.106, blue: 0.133)          // #161B22
    static let surfaceElevated = Color(red: 0.129, green: 0.149, blue: 0.176)  // #21262D
    static let border = Color(red: 0.188, green: 0.212, blue: 0.239)           // #30363D
    static let textPrimary = Color(red: 0.902, green: 0.929, blue: 0.953)      // #E6EDF3
    static let textSecondary = Color(red: 0.545, green: 0.580, blue: 0.620)    // #8B949E
    static let accent = Color(red: 0.345, green: 0.651, blue: 1.000)           // #58A6FF
    static let green = Color(red: 0.247, green: 0.725, blue: 0.314)            // #3FB950
    static let amber = Color(red: 0.824, green: 0.600, blue: 0.133)            // #D29922
    static let red = Color(red: 0.973, green: 0.318, blue: 0.286)              // #F85149
    static let purple = Color(red: 0.737, green: 0.549, blue: 1.000)           // #BC8CFF

    static func formatPaneStatus(_ raw: String) -> (String, Color) {
        switch raw.lowercased() {
        case "working", "running", "thinking": return ("运行中", amber)
        case "waiting", "needs_input", "approval", "confirm": return ("待确认", accent)
        case "done", "completed": return ("已完成", green)
        case "error", "failed": return ("异常", red)
        case "idle", "ready", "unknown", "": return ("空闲", textSecondary)
        default: return (raw, textSecondary)
        }
    }
}
