import AppKit
import SwiftUI

/// Pane chrome fill: system material or opaque surface token, by explicit surface style.
struct ChromePaneBackground: View {
    var cornerRadius: CGFloat
    @ObservedObject private var themes: ChromeThemeProvider

    @MainActor
    init(cornerRadius: CGFloat, themes: ChromeThemeProvider? = nil) {
        self.cornerRadius = cornerRadius
        _themes = ObservedObject(wrappedValue: themes ?? ChromeThemeProvider.shared)
    }

    var body: some View {
        Group {
            switch themes.surfaceStyle {
            case .systemMaterial:
                VisualEffectView(material: .contentBackground, blendingMode: .withinWindow)
            case .tokenSurface:
                themes.swiftUIColor(.surface)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}
