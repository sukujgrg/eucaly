import AppKit
import XCTest
@testable import eucaly

@MainActor
final class ChromeThemeTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var provider: ChromeThemeProvider!
    private var previousShared: ChromeThemeProvider!

    override func setUp() async throws {
        suiteName = "ChromeThemeTests.\(UUID())"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        provider = ChromeThemeProvider(defaults: defaults)
        previousShared = ChromeThemeProvider.shared
        ChromeThemeProvider.replaceSharedForTesting(provider)
    }

    override func tearDown() async throws {
        ChromeThemeProvider.replaceSharedForTesting(previousShared)
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        provider = nil
        previousShared = nil
    }

    func testCatalogListsBuiltInThemes() {
        XCTAssertEqual(
            ChromeTheme.catalog.map(\.id),
            [.system, .eucaly, .ironbark, .harbor, .phosphor]
        )
        XCTAssertEqual(
            ChromeTheme.catalog.map(\.displayName),
            ["System", "Eucaly", "Ironbark", "Harbor", "Phosphor"]
        )
    }

    func testEveryCatalogThemeSuppliesEveryRoleForBothSchemes() {
        for theme in ChromeTheme.catalog {
            for scheme in ChromeColorScheme.allCases {
                let colors = theme.tokens.colors(for: scheme)
                for role in ChromeColorRole.allCases {
                    XCTAssertNotNil(colors.color(role), "\(theme.id) \(scheme) \(role)")
                }
            }
        }
    }

    func testSurfaceStyleIsExplicitPerThemeKind() {
        XCTAssertEqual(ChromeThemeID.system.surfaceStyle, .systemMaterial)
        for id in [ChromeThemeID.eucaly, .ironbark, .harbor, .phosphor] {
            XCTAssertEqual(id.surfaceStyle, .tokenSurface, "\(id)")
        }
        XCTAssertEqual(provider.surfaceStyle, .systemMaterial)
        provider.select(.phosphor)
        XCTAssertEqual(provider.surfaceStyle, .tokenSurface)
    }

    func testInvalidPersistedIDFallsBackToSystem() {
        defaults.set("not-a-theme", forKey: ChromeThemeProvider.defaultsKey)
        let restored = ChromeThemeProvider(defaults: defaults)
        XCTAssertEqual(restored.themeID, .system)
        XCTAssertEqual(ChromeThemeID(persisted: nil), .system)
        XCTAssertEqual(ChromeThemeID(persisted: "eucaly"), .eucaly)
    }

    func testSelectPersistsThemeID() {
        provider.select(.eucaly)
        XCTAssertEqual(defaults.string(forKey: ChromeThemeProvider.defaultsKey), "eucaly")
        let restored = ChromeThemeProvider(defaults: defaults)
        XCTAssertEqual(restored.themeID, .eucaly)
    }

    func testDynamicColorsAdaptAcrossLightAndDarkAppearances() throws {
        let light = try XCTUnwrap(NSAppearance(named: .aqua))
        let dark = try XCTUnwrap(NSAppearance(named: .darkAqua))
        XCTAssertEqual(ChromeColorScheme.resolving(from: light), .light)
        XCTAssertEqual(ChromeColorScheme.resolving(from: dark), .dark)

        provider.select(.eucaly)
        let dynamicAccent = provider.color(.accent)
        let dynamicSurface = provider.color(.surface)

        func resolvedRGB(_ color: NSColor, under appearance: NSAppearance) -> NSColor? {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.deviceRGB)
            }
            return resolved
        }

        let lightAccent = try XCTUnwrap(resolvedRGB(dynamicAccent, under: light))
        let darkAccent = try XCTUnwrap(resolvedRGB(dynamicAccent, under: dark))
        XCTAssertNotEqual(lightAccent.redComponent, darkAccent.redComponent)
        XCTAssertEqual(
            lightAccent.greenComponent,
            try XCTUnwrap(ChromeTheme.eucaly.tokens.light.accent.usingColorSpace(.deviceRGB)).greenComponent,
            accuracy: 0.001
        )
        XCTAssertEqual(
            darkAccent.greenComponent,
            try XCTUnwrap(ChromeTheme.eucaly.tokens.dark.accent.usingColorSpace(.deviceRGB)).greenComponent,
            accuracy: 0.001
        )

        let lightSurface = try XCTUnwrap(resolvedRGB(dynamicSurface, under: light))
        let darkSurface = try XCTUnwrap(resolvedRGB(dynamicSurface, under: dark))
        XCTAssertGreaterThan(lightSurface.brightnessComponent, darkSurface.brightnessComponent)
    }

    func testAccentColorProviderMatchesAccentToken() throws {
        let light = try XCTUnwrap(NSAppearance(named: .aqua))
        provider.select(.system)
        XCTAssertEqual(AccentColorProvider.nsColor, .controlAccentColor)

        provider.select(.eucaly)
        var actual: NSColor?
        light.performAsCurrentDrawingAppearance {
            actual = AccentColorProvider.nsColor.usingColorSpace(.deviceRGB)
        }
        let expected = try XCTUnwrap(ChromeTheme.eucaly.tokens.light.accent.usingColorSpace(.deviceRGB))
        XCTAssertEqual(try XCTUnwrap(actual).greenComponent, expected.greenComponent, accuracy: 0.001)
    }

    func testChromeThemeChangeNotificationPostsOnSelect() {
        let expectation = expectation(description: "chrome theme changed")
        let observer = NotificationCenter.default.addObserver(
            forName: .chromeThemeDidChange,
            object: provider,
            queue: .main
        ) { _ in expectation.fulfill() }
        defer { NotificationCenter.default.removeObserver(observer) }
        provider.select(.eucaly)
        wait(for: [expectation], timeout: 1)
    }
}
