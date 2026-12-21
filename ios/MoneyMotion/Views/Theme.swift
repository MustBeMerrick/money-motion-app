import SwiftUI

/// Brand palette: the same values as the CSS variables in app/globals.css.
enum Theme {
    static let bg = Color(hex: 0x0B1220) // Deep Navy
    static let surfaceHex: UInt32 = 0x111A2E
    static let surface = Color(hex: surfaceHex) // Navy Blue
    static let surface2 = Color(hex: 0x1E2A3B) // Slate
    static let line = Color(hex: 0x1B2437)
    static let line2 = Color(hex: 0x27354A)

    static let ink = Color(hex: 0xF4F6F8) // Off White
    static let ink2 = Color(hex: 0xAAB6C2) // Cool Gray
    static let ink3 = Color(hex: 0x8FA3B8) // Steel Blue

    static let forest = Color(hex: 0x1E7A3C)
    static let lime = Color(hex: 0x7ED957)
    static let accent = Color(hex: 0xC6FF5E) // Accent Lime
    static let neg = Color(hex: 0xF87171)
    static let warn = Color(hex: 0xFBBF24)
    static let info = Color(hex: 0x38BDF8)

    /// CSS `color-mix(in srgb, <hex> <amount>, var(--surface))`. Surface if
    /// the hex doesn't parse.
    static func blend(_ hex: String, _ amount: Double) -> Color {
        let digits = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return surface }
        func channel(_ shift: UInt32) -> Double {
            let c = Double(value >> shift & 0xFF), base = Double(surfaceHex >> shift & 0xFF)
            return (c * amount + base * (1 - amount)) / 255
        }
        return Color(.sRGB, red: channel(16), green: channel(8), blue: channel(0))
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double(hex >> 16 & 0xFF) / 255,
            green: Double(hex >> 8 & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }

    /// "#7ED957", as accounts store it. nil if it isn't a 6-digit hex color.
    init?(hex: String) {
        let digits = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }
        self.init(hex: value)
    }

    /// Black or off-white, whichever reads better on top of this color (WCAG
    /// contrast; same crossover as readableInk in app/page.tsx).
    var readableInk: Color {
        let c = resolve(in: EnvironmentValues())
        let luminance = 0.2126 * c.linearRed + 0.7152 * c.linearGreen + 0.0722 * c.linearBlue
        return luminance > 0.1791 ? .black : Theme.ink
    }
}
