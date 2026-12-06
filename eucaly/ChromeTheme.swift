import AppKit
import Combine
import SwiftUI

/// Jobs chrome colors fill for operator windows (not projection Profiles).
enum ChromeColorRole: String, CaseIterable, Equatable, Sendable {
    case surface
    case onSurface
    case accent
    case onAccent
}

/// Light or dark table for a theme. Drawn scheme follows system appearance.
enum ChromeColorScheme: String, CaseIterable, Equatable, Sendable {
    case light
    case dark

    static func resolving(from appearance: NSAppearance?) -> ChromeColorScheme {
        let resolved = appearance ?? NSApp.effectiveAppearance
        return resolved.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    }
}

/// How a chrome surface is owned: system material vs opaque token fill.
enum ChromeSurfaceStyle: Equatable, Sendable {
    case systemMaterial
    case tokenSurface
}

/// Persisted chrome theme identity. Invalid stored values become `.system`.
enum ChromeThemeID: String, CaseIterable, Equatable, Sendable {
    case system
    case eucaly
    case ironbark
    case harbor
    case phosphor

    var displayName: String {
        switch self {
        case .system: return "System"
        case .eucaly: return "Eucaly"
        case .ironbark: return "Ironbark"
        case .harbor: return "Harbor"
        case .phosphor: return "Phosphor"
        }
    }

    var surfaceStyle: ChromeSurfaceStyle {
        switch self {
        case .system: return .systemMaterial
        case .eucaly, .ironbark, .harbor, .phosphor: return .tokenSurface
        }
    }

    init(persisted raw: String?) {
        guard let raw, let id = ChromeThemeID(rawValue: raw) else {
            self = .system
            return
        }
        self = id
    }
}

struct ChromeSchemeColors: Equatable {
    var surface: NSColor
    var onSurface: NSColor
    var accent: NSColor
    var onAccent: NSColor

    func color(_ role: ChromeColorRole) -> NSColor {
        switch role {
        case .surface: return surface
        case .onSurface: return onSurface
        case .accent: return accent
        case .onAccent: return onAccent
        }
    }
}

struct ChromeColorTokens: Equatable {
    var light: ChromeSchemeColors
    var dark: ChromeSchemeColors

    func colors(for scheme: ChromeColorScheme) -> ChromeSchemeColors {
        switch scheme {
        case .light: return light
        case .dark: return dark
        }
    }
}

struct ChromeTheme: Equatable, Identifiable {
    var id: ChromeThemeID
    var tokens: ChromeColorTokens

    var displayName: String { id.displayName }
    var surfaceStyle: ChromeSurfaceStyle { id.surfaceStyle }

    static let catalog: [ChromeTheme] = [.system, .eucaly, .ironbark, .harbor, .phosphor]

    static let system = ChromeTheme(
        id: .system,
        tokens: ChromeColorTokens(
            light: ChromeSchemeColors(
                surface: .windowBackgroundColor,
                onSurface: .labelColor,
                accent: .controlAccentColor,
                onAccent: .alternateSelectedControlTextColor
            ),
            dark: ChromeSchemeColors(
                surface: .windowBackgroundColor,
                onSurface: .labelColor,
                accent: .controlAccentColor,
                onAccent: .alternateSelectedControlTextColor
            )
        )
    )

    /// Calm green-leaning accent with neutral surfaces for both schemes.
    static let eucaly = ChromeTheme(
        id: .eucaly,
        tokens: ChromeColorTokens(
            light: ChromeSchemeColors(
                surface: NSColor(srgbRed: 0.94, green: 0.96, blue: 0.94, alpha: 1),
                onSurface: NSColor(srgbRed: 0.12, green: 0.16, blue: 0.13, alpha: 1),
                accent: NSColor(srgbRed: 0.18, green: 0.52, blue: 0.36, alpha: 1),
                onAccent: NSColor(srgbRed: 0.98, green: 0.99, blue: 0.98, alpha: 1)
            ),
            dark: ChromeSchemeColors(
                surface: NSColor(srgbRed: 0.11, green: 0.14, blue: 0.12, alpha: 1),
                onSurface: NSColor(srgbRed: 0.90, green: 0.93, blue: 0.91, alpha: 1),
                accent: NSColor(srgbRed: 0.38, green: 0.74, blue: 0.54, alpha: 1),
                onAccent: NSColor(srgbRed: 0.06, green: 0.10, blue: 0.07, alpha: 1)
            )
        )
    )

    /// Warm bark surfaces with amber accent.
    static let ironbark = ChromeTheme(
        id: .ironbark,
        tokens: ChromeColorTokens(
            light: ChromeSchemeColors(
                surface: NSColor(srgbRed: 0.97, green: 0.94, blue: 0.90, alpha: 1),
                onSurface: NSColor(srgbRed: 0.22, green: 0.14, blue: 0.10, alpha: 1),
                accent: NSColor(srgbRed: 0.72, green: 0.42, blue: 0.18, alpha: 1),
                onAccent: NSColor(srgbRed: 1.00, green: 0.98, blue: 0.95, alpha: 1)
            ),
            dark: ChromeSchemeColors(
                surface: NSColor(srgbRed: 0.14, green: 0.11, blue: 0.09, alpha: 1),
                onSurface: NSColor(srgbRed: 0.94, green: 0.90, blue: 0.85, alpha: 1),
                accent: NSColor(srgbRed: 0.90, green: 0.58, blue: 0.28, alpha: 1),
                onAccent: NSColor(srgbRed: 0.10, green: 0.07, blue: 0.04, alpha: 1)
            )
        )
    )

    /// Cool coastal blue-gray.
    static let harbor = ChromeTheme(
        id: .harbor,
        tokens: ChromeColorTokens(
            light: ChromeSchemeColors(
                surface: NSColor(srgbRed: 0.93, green: 0.95, blue: 0.97, alpha: 1),
                onSurface: NSColor(srgbRed: 0.12, green: 0.18, blue: 0.24, alpha: 1),
                accent: NSColor(srgbRed: 0.22, green: 0.45, blue: 0.62, alpha: 1),
                onAccent: NSColor(srgbRed: 0.97, green: 0.98, blue: 1.00, alpha: 1)
            ),
            dark: ChromeSchemeColors(
                surface: NSColor(srgbRed: 0.10, green: 0.13, blue: 0.17, alpha: 1),
                onSurface: NSColor(srgbRed: 0.88, green: 0.92, blue: 0.96, alpha: 1),
                accent: NSColor(srgbRed: 0.45, green: 0.70, blue: 0.88, alpha: 1),
                onAccent: NSColor(srgbRed: 0.05, green: 0.08, blue: 0.12, alpha: 1)
            )
        )
    )

    /// Techy phosphor cyan on near-black / paper-white surfaces.
    static let phosphor = ChromeTheme(
        id: .phosphor,
        tokens: ChromeColorTokens(
            light: ChromeSchemeColors(
                surface: NSColor(srgbRed: 0.96, green: 0.97, blue: 0.98, alpha: 1),
                onSurface: NSColor(srgbRed: 0.08, green: 0.12, blue: 0.16, alpha: 1),
                accent: NSColor(srgbRed: 0.00, green: 0.62, blue: 0.72, alpha: 1),
                onAccent: NSColor(srgbRed: 0.94, green: 1.00, blue: 1.00, alpha: 1)
            ),
            dark: ChromeSchemeColors(
                surface: NSColor(srgbRed: 0.05, green: 0.07, blue: 0.09, alpha: 1),
                onSurface: NSColor(srgbRed: 0.82, green: 0.95, blue: 0.96, alpha: 1),
                accent: NSColor(srgbRed: 0.10, green: 0.92, blue: 0.88, alpha: 1),
                onAccent: NSColor(srgbRed: 0.02, green: 0.08, blue: 0.09, alpha: 1)
            )
        )
    )

    static func theme(id: ChromeThemeID) -> ChromeTheme {
        switch id {
        case .system: return .system
        case .eucaly: return .eucaly
        case .ironbark: return .ironbark
        case .harbor: return .harbor
        case .phosphor: return .phosphor
        }
    }
}

extension Notification.Name {
    static let chromeThemeDidChange = Notification.Name("chromeThemeDidChange")
}

/// Resolves operator chrome tokens. One theme id; scheme follows aqua/darkAqua.
@MainActor
final class ChromeThemeProvider: ObservableObject {
    static let defaultsKey = "chromeTheme"

    private(set) static var shared = ChromeThemeProvider(defaults: .standard)

    let defaults: UserDefaults
    @Published private(set) var themeID: ChromeThemeID

    var theme: ChromeTheme { ChromeTheme.theme(id: themeID) }
    var surfaceStyle: ChromeSurfaceStyle { themeID.surfaceStyle }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.themeID = ChromeThemeID(persisted: defaults.string(forKey: Self.defaultsKey))
    }

    static func replaceSharedForTesting(_ provider: ChromeThemeProvider) {
        shared = provider
    }

    func select(_ id: ChromeThemeID) {
        guard id != themeID else {
            defaults.set(id.rawValue, forKey: Self.defaultsKey)
            return
        }
        themeID = id
        defaults.set(id.rawValue, forKey: Self.defaultsKey)
        objectWillChange.send()
        NotificationCenter.default.post(name: .chromeThemeDidChange, object: self)
    }

    func reloadFromDefaults() {
        let next = ChromeThemeID(persisted: defaults.string(forKey: Self.defaultsKey))
        guard next != themeID else { return }
        themeID = next
        objectWillChange.send()
        NotificationCenter.default.post(name: .chromeThemeDidChange, object: self)
    }

    func color(
        _ role: ChromeColorRole,
        scheme: ChromeColorScheme? = nil,
        appearance: NSAppearance? = nil
    ) -> NSColor {
        let resolvedScheme = scheme ?? .resolving(from: appearance)
        return theme.tokens.colors(for: resolvedScheme).color(role)
    }

    func swiftUIColor(
        _ role: ChromeColorRole,
        scheme: ChromeColorScheme? = nil,
        appearance: NSAppearance? = nil
    ) -> Color {
        Color(nsColor: color(role, scheme: scheme, appearance: appearance))
    }
}
