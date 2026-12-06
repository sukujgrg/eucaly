import AppKit
import SwiftUI

/// Single accent path for operator chrome. Reads the current chrome theme token.
@MainActor
enum AccentColorProvider {
    static var nsColor: NSColor {
        ChromeThemeProvider.shared.color(.accent)
    }

    static var color: Color {
        Color(nsColor: nsColor)
    }

    static var onAccentNSColor: NSColor {
        ChromeThemeProvider.shared.color(.onAccent)
    }

    static var onAccent: Color {
        Color(nsColor: onAccentNSColor)
    }
}
