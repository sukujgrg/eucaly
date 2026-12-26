import AppKit
import XCTest
@testable import eucaly

@MainActor
final class SettingsWindowTests: XCTestCase {
    func testEmptyOutputsKeepNavigationBelowStatusAcrossResizeAndTabChanges() throws {
        let fixture = NativeSettingsFixture()
        defer { fixture.close() }
        fixture.controller.show(pane: .outputs)
        fixture.store.edit { $0.destinations.removeAll() }
        let outputs = fixture.controller.settings.outputs
        outputs.reload()
        let window = try XCTUnwrap(fixture.controller.window)
        for size in [NSSize(width: 780, height: 580), .init(width: 1020, height: 760)] {
            window.setContentSize(size)
            for pane in [NativeSettingsController.Pane.general, .outputs] {
                fixture.controller.settings.select(pane)
            }
            window.layoutIfNeeded()
            outputs.view.layoutSubtreeIfNeeded()
            let status = try XCTUnwrap(outputs.statusLabel.superview)
            let statusFrame = status.convert(status.bounds, to: outputs.view)
            let list = try XCTUnwrap(outputs.table.enclosingScrollView)
            let listFrame = list.convert(list.bounds, to: outputs.view)
            let notice = try XCTUnwrap(descendants(NSTextField.self, in: outputs.view).first {
                $0.stringValue == "Add an output to get started."
            })
            let noticeFrame = notice.convert(notice.bounds, to: outputs.view)
            XCTAssertLessThan(statusFrame.height, 40, "The live status must not absorb spare window height")
            // Status sits above the list with the shared chrome's 14pt gap.
            XCTAssertEqual(abs(listFrame.maxY - statusFrame.minY), 14, accuracy: 1)
            XCTAssertGreaterThan(listFrame.height, outputs.view.bounds.height / 2)
            XCTAssertLessThan(noticeFrame.height, 40, "The empty message must keep its natural height")
            XCTAssertTrue(outputs.addOutputMenu.isEnabled)
            XCTAssertFalse(outputs.removeOutput.isEnabled)
        }
    }

    func testNativeWindowSharesPanesAndRetainsItsSizeAcrossCloseAndReopen() throws {
        let fixture = NativeSettingsFixture()
        defer { fixture.close() }
        let controller = fixture.controller
        let window = try XCTUnwrap(controller.window)
        controller.show(pane: .outputs)
        XCTAssertTrue(window.contentViewController === controller.settings)
        XCTAssertEqual(controller.settings.tabStyle, .toolbar)
        XCTAssertEqual(controller.settings.tabViewItems.map(\.label), ["General", "Outputs", "Profiles", "Workspaces", "Remote"])
        XCTAssertTrue(window.styleMask.contains(.resizable))
        XCTAssertEqual(window.contentMinSize, NSSize(width: 780, height: 580))
        XCTAssertTrue(controller.settings.outputs.isPresented)
        XCTAssertFalse(controller.settings.profiles.isPresented)
        XCTAssertEqual(fixture.defaults.string(forKey: "settingsTab"), "projection")
        window.setContentSize(.init(width: 1000, height: 720)); window.layoutIfNeeded()
        // AppKit can constrain the requested height to fit the runner's screen.
        let resizedContentSize = try XCTUnwrap(window.contentView).bounds.size
        XCTAssertEqual(resizedContentSize.width, 1000)
        XCTAssertGreaterThan(resizedContentSize.height, 0)
        XCTAssertEqual(controller.settings.outputs.view.bounds.size, resizedContentSize)
        let editor = try XCTUnwrap(controller.settings.outputs.destinationEditor)
        window.makeFirstResponder(editor.nameField)
        try XCTUnwrap(editor.nameField.currentEditor()).string = "Named before close"
        window.performClose(nil)
        XCTAssertFalse(controller.settings.outputs.isPresented)
        XCTAssertEqual(fixture.store.document.destinations[0].name, "Named before close")
        controller.showWindow(nil)
        window.layoutIfNeeded()
        XCTAssertTrue(controller.window === window)
        XCTAssertTrue(controller.settings.outputs.isPresented)
        XCTAssertEqual(window.contentView?.bounds.size, resizedContentSize)
        XCTAssertEqual(controller.settings.outputs.view.bounds.size, resizedContentSize)
        controller.settings.select(.profiles)
        XCTAssertFalse(controller.settings.outputs.isPresented)
        XCTAssertTrue(controller.settings.profiles.isPresented)
        XCTAssertEqual(fixture.defaults.string(forKey: "settingsTab"), "profiles")
        controller.settings.select(.general)
        XCTAssertFalse(controller.settings.outputs.isPresented)
        XCTAssertFalse(controller.settings.profiles.isPresented)
        XCTAssertEqual(fixture.defaults.string(forKey: "settingsTab"), "general")
        XCTAssertFalse(descendants(NSButton.self, in: controller.settings.view).contains { $0.title == "Save" })
    }

    func testGeneralAppearancePickerSelectsThemeAndPersistsThemeID() throws {
        let fixture = NativeSettingsFixture(savedPane: "themes")
        defer { fixture.close() }
        let previousShared = ChromeThemeProvider.shared
        ChromeThemeProvider.replaceSharedForTesting(fixture.themes)
        defer { ChromeThemeProvider.replaceSharedForTesting(previousShared) }

        XCTAssertEqual(fixture.controller.settings.selectedPane, .general)
        fixture.controller.show(pane: .general)
        let general = fixture.controller.settings.general
        XCTAssertEqual(fixture.themes.themeID, .system)
        XCTAssertEqual(general.themePopup.itemTitles, ["System", "Eucaly", "Ironbark", "Harbor", "Phosphor"])
        XCTAssertEqual(general.themePopup.titleOfSelectedItem, "System")

        general.themePopup.selectItem(withTitle: "Eucaly")
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(general.themePopup.action), to: general.themePopup.target, from: general.themePopup))
        XCTAssertEqual(fixture.themes.themeID, .eucaly)
        XCTAssertEqual(fixture.defaults.string(forKey: ChromeThemeProvider.defaultsKey), "eucaly")
        XCTAssertEqual(fixture.themes.surfaceStyle, .tokenSurface)

        let light = try XCTUnwrap(NSAppearance(named: .aqua))
        var accent: NSColor?
        light.performAsCurrentDrawingAppearance { accent = AccentColorProvider.nsColor.usingColorSpace(.deviceRGB) }
        let expected = try XCTUnwrap(ChromeTheme.eucaly.tokens.light.accent.usingColorSpace(.deviceRGB))
        XCTAssertEqual(try XCTUnwrap(accent).greenComponent, expected.greenComponent, accuracy: 0.001)
    }

    func testSettingsTabsUseUnifiedPresentationModeAndMountedDetailLifecycle() throws {
        let fixture = NativeSettingsFixture(savedPane: "projection")
        defer { fixture.close() }
        let settings = fixture.controller.settings

        XCTAssertEqual(settings.outputs.presentationMode, .hidden)
        XCTAssertEqual(settings.profiles.presentationMode, .hidden)
        XCTAssertEqual(settings.workspaces.presentationMode, .hidden)

        fixture.controller.show(pane: .outputs)
        XCTAssertEqual(settings.outputs.presentationMode, .presented)
        XCTAssertEqual(settings.profiles.presentationMode, .hidden)
        XCTAssertEqual(settings.workspaces.presentationMode, .hidden)
        XCTAssertNotNil(settings.outputs.destinationEditor)

        // Transition Outputs detail: destination -> empty -> destination.
        let savedDestinations = fixture.store.document.destinations
        fixture.store.edit { $0.destinations.removeAll() }
        settings.outputs.reload()
        XCTAssertNil(settings.outputs.destinationEditor)
        fixture.store.edit { $0.destinations = savedDestinations }
        settings.outputs.reload()
        XCTAssertNotNil(settings.outputs.destinationEditor)

        settings.select(.profiles)
        XCTAssertEqual(settings.outputs.presentationMode, .hidden)
        XCTAssertEqual(settings.profiles.presentationMode, .presented)
        XCTAssertNotNil(settings.profiles.profileEditor)

        settings.select(.workspaces)
        XCTAssertEqual(settings.profiles.presentationMode, .hidden)
        XCTAssertEqual(settings.workspaces.presentationMode, .presented)
        XCTAssertFalse(settings.remote.isPresented)

        settings.select(.remote)
        XCTAssertEqual(settings.workspaces.presentationMode, .hidden)
        XCTAssertTrue(settings.remote.isPresented)
        XCTAssertEqual(fixture.defaults.string(forKey: "settingsTab"), "remote")

        fixture.controller.close()
        XCTAssertEqual(settings.outputs.presentationMode, .hidden)
        XCTAssertEqual(settings.profiles.presentationMode, .hidden)
        XCTAssertEqual(settings.workspaces.presentationMode, .hidden)
        XCTAssertFalse(settings.remote.isPresented)
    }

    func testGeneralControlsApplyPreferencesAndUseTheSharedUpdater() async throws {
        let fixture = NativeSettingsFixture()
        defer { fixture.close() }
        fixture.controller.show(pane: .general)
        let general = fixture.controller.settings.general
        general.automaticUpdates.performClick(nil)
        XCTAssertFalse(fixture.driver.state.automaticallyChecksForUpdates)
        general.checkUpdatesButton.performClick(nil)
        XCTAssertEqual(fixture.driver.checks, 1)
        XCTAssertFalse(general.checkUpdatesButton.isEnabled)
        fixture.driver.state.canCheckForUpdates = true
        XCTAssertTrue(general.checkUpdatesButton.isEnabled)
        let clear = try XCTUnwrap(descendants(NSButton.self, in: general.view).first { $0.title == "Clear Cache" })
        XCTAssertEqual(clear.accessibilityLabel(), "Clear thumbnail cache")
        for size in [NSSize(width: 780, height: 580), .init(width: 1020, height: 760)] {
            fixture.controller.window?.setContentSize(size)
            fixture.controller.window?.layoutIfNeeded(); general.view.layoutSubtreeIfNeeded()
            let choose = general.chooseLibraryButton
            let controlX = choose.superview!.convert(choose.alignmentRect(forFrame: choose.frame), to: general.view).minX
            for action in [general.chooseLibraryButton, general.checkUpdatesButton, clear] {
                let frame = action.superview!.convert(action.alignmentRect(forFrame: action.frame), to: general.view)
                XCTAssertEqual(frame.minX, controlX, accuracy: 1)
                XCTAssertLessThan(action.frame.width, 180, "General actions must retain their natural width as Settings grows")
            }
        }
        clear.performClick(nil)
        XCTAssertEqual(fixture.cache.clears, 1)
        for _ in 0..<40 {
            if general.cacheLabel.stringValue.contains("0 thumbnails") { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(general.cacheLabel.stringValue.contains("0 thumbnails"))
        XCTAssertEqual(general.cacheLabel.accessibilityValue(), general.cacheLabel.stringValue)
    }

    func testLibraryPreferencesRetainBookmarkAndPathAndShowRestorationNotice() throws {
        let fixture = NativeSettingsFixture()
        defer { fixture.close() }
        fixture.defaults.set("/tmp/Missing Library", forKey: "libraryRootPath")
        fixture.defaults.set("invalid-bookmark", forKey: "libraryRootBookmark")
        fixture.controller.show(pane: .general)
        let general = fixture.controller.settings.general
        XCTAssertEqual(general.libraryName.stringValue, "Missing Library")
        XCTAssertFalse(general.libraryNotice.isHidden)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("eucaly-settings-library-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        general.useLibraryFolder(folder)
        XCTAssertEqual(fixture.defaults.string(forKey: "libraryRootPath"), folder.path)
        let bookmark = try XCTUnwrap(fixture.defaults.string(forKey: "libraryRootBookmark"))
        XCTAssertNotNil(SecurityScopedBookmarks.resolve(bookmark))
        XCTAssertEqual(general.libraryName.stringValue, folder.lastPathComponent)
        XCTAssertTrue(general.libraryNotice.isHidden)
        fixture.controller.settings.select(.outputs)
        fixture.controller.settings.select(.general)
        XCTAssertTrue(general.libraryNotice.isHidden)
        XCTAssertEqual(fixture.defaults.string(forKey: "libraryRootBookmark"), bookmark)
    }

    func testUseLibraryFolderWhileNotPresentedDoesNotShowFalseRestoreAccessWarning() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("eucaly-settings-not-presented-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // Scenario 1: useLibraryFolder called before General is ever presented.
        do {
            let fixture = NativeSettingsFixture(savedPane: "projection")
            defer { fixture.close() }
            let general = fixture.controller.settings.general
            general.useLibraryFolder(folder)
            fixture.controller.show(pane: .general)
            XCTAssertEqual(general.libraryName.stringValue, folder.lastPathComponent)
            XCTAssertTrue(general.libraryNotice.isHidden,
                "Presenting General after useLibraryFolder while unpresented must not show a false restore-access warning")
            XCTAssertTrue(general.libraryNotice.stringValue.isEmpty)
        }

        // Scenario 2: General presented, switched away (!isPresented), folder updated, then presented again.
        do {
            let fixture = NativeSettingsFixture(savedPane: "general")
            defer { fixture.close() }
            fixture.controller.show(pane: .general)
            let general = fixture.controller.settings.general
            fixture.controller.settings.select(.outputs)
            general.useLibraryFolder(folder)
            XCTAssertTrue(general.libraryNotice.isHidden,
                "Rendering preferences while unpresented must not show a false restore-access warning before bookmark resolution runs")
            XCTAssertTrue(general.libraryNotice.stringValue.isEmpty)
            fixture.controller.settings.select(.general)
            XCTAssertEqual(general.libraryName.stringValue, folder.lastPathComponent)
            XCTAssertTrue(general.libraryNotice.isHidden,
                "Returning to General after useLibraryFolder while unpresented must resolve the saved bookmark cleanly")
            XCTAssertTrue(general.libraryNotice.stringValue.isEmpty)
        }
    }

    func testGeneralNoLongerContainsThumbnailControlsAndKeepsSavedPreferences() throws {
        let fixture = NativeSettingsFixture()
        defer { fixture.close() }
        fixture.defaults.set(1.2345, forKey: "thumbnailScale")
        fixture.defaults.set(1.4, forKey: "thumbnailFontScale")
        fixture.controller.show(pane: .general)
        let view = fixture.controller.settings.general.view
        XCTAssertTrue(descendants(OutputSettingsNumberRow.self, in: view).isEmpty)
        XCTAssertFalse(descendants(NSTextField.self, in: view).contains { $0.stringValue == "Thumbnails" })
        fixture.controller.close()
        XCTAssertEqual(fixture.defaults.double(forKey: "thumbnailScale"), 1.2345, accuracy: 0.000001)
        XCTAssertEqual(fixture.defaults.double(forKey: "thumbnailFontScale"), 1.4, accuracy: 0.000001)
    }

    func testSavedOutputPaneIsRestoredWithoutStartingDiscoveryUntilShown() throws {
        let fixture = NativeSettingsFixture(savedPane: "receiver")
        defer { fixture.close() }
        XCTAssertEqual(fixture.controller.settings.selectedPane, .outputs)
        XCTAssertFalse(fixture.controller.settings.outputs.isPresented)
        fixture.controller.showWindow(nil)
        XCTAssertTrue(fixture.controller.settings.outputs.isPresented)
    }

    func testWorkspacePaneRestoresAndSharesSettingsWithoutPreparingClosedWorkspaces() throws {
        let fixture = NativeSettingsFixture(savedPane: "workspaces")
        defer { fixture.close() }
        let controller = fixture.controller
        let window = try XCTUnwrap(controller.window)
        let manager = controller.settings.workspaces
        let other = try XCTUnwrap(fixture.store.addWorkspace(name: "Online"))
        let saved = fixture.store.document
        XCTAssertEqual(controller.settings.selectedPane, .workspaces)
        XCTAssertFalse(manager.isPresented)
        XCTAssertFalse(controller.settings.outputs.isPresented)
        controller.showWindow(nil)
        XCTAssertTrue(manager.isPresented)
        manager.selectWorkspace(other)
        XCTAssertNil(fixture.outputs.preparedSession(workspace: other))
        XCTAssertEqual(fixture.store.document, saved)
        XCTAssertTrue(fixture.workspaces.controllers.isEmpty)
        controller.show(pane: .outputs)
        XCTAssertFalse(manager.isPresented)
        XCTAssertTrue(controller.settings.outputs.isPresented)
        controller.show(pane: .workspaces)
        XCTAssertTrue(controller.window === window)
        XCTAssertTrue(controller.settings.workspaces === manager)
        XCTAssertEqual(manager.selectedID, other)
        XCTAssertEqual(fixture.defaults.string(forKey: "settingsTab"), "workspaces")
        controller.close()
        XCTAssertFalse(manager.isPresented)
        controller.showWindow(nil)
        XCTAssertTrue(manager.isPresented)
        XCTAssertEqual(manager.selectedID, other)
        XCTAssertEqual(fixture.store.document, saved)
        XCTAssertFalse(fixture.outputs.isRunning)
    }

    func testWorkspaceRenameSheetBlocksPaneChangesAndClosingSettingsCancelsRename() async throws {
        let fixture = NativeSettingsFixture()
        defer { fixture.close() }
        let controller = fixture.controller
        let other = try XCTUnwrap(fixture.store.addWorkspace(name: "Online"))
        controller.show(pane: .workspaces)
        let manager = controller.settings.workspaces
        manager.selectWorkspace(other)
        manager.renameButton.performClick(nil)
        let field = try XCTUnwrap(manager.renameField)
        if let editor = field.currentEditor() { editor.string = "Unconfirmed name" }
        else { field.stringValue = "Unconfirmed name" }
        XCTAssertNotNil(controller.window?.attachedSheet)
        controller.show(pane: .outputs)
        XCTAssertEqual(controller.settings.selectedPane, .workspaces)
        controller.settings.select(.general)
        XCTAssertEqual(controller.settings.selectedPane, .workspaces)
        controller.close()
        for _ in 0..<30 {
            if manager.renameField == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(manager.renameField)
        XCTAssertFalse(manager.isPresented)
        XCTAssertEqual(fixture.store.workspaceName(other), "Online")
        controller.show(pane: .workspaces)
        XCTAssertTrue(manager.isPresented)
        manager.renameButton.performClick(nil)
        XCTAssertEqual(manager.renameField?.stringValue, "Online")
    }

    func testClosingSettingsCommitsActiveMonitorNameSheetField() throws {
        let fixture = NativeSettingsFixture()
        defer { fixture.close() }
        fixture.controller.show(pane: .outputs)
        let target = ProjectionMonitorTarget(identity: UUID().uuidString, name: "Test display")
        let monitor = ProjectionMonitor(id: 1, identity: target.identity, name: target.name, frame: .init(x: 0, y: 0, width: 1920, height: 1080))
        let monitorDisplays = ProjectionDisplayManager(displays: { [monitor] })
        OutputMonitorSettingsController.present(displays: monitorDisplays, from: fixture.controller.window)
        let sheet = try XCTUnwrap(fixture.controller.window?.attachedSheet)
        let controller = try XCTUnwrap(sheet.contentViewController as? OutputMonitorSettingsController)
        let field = try XCTUnwrap(descendants(NSTextField.self, in: controller.view).first { $0.isEditable })
        XCTAssertTrue(sheet.makeFirstResponder(field))
        try XCTUnwrap(field.currentEditor()).string = "New monitor name"
        fixture.controller.close()
        XCTAssertEqual(monitorDisplays.nickname(for: target), "New monitor name", "Closing Settings ends editing, so a no-Save name edit must commit")
    }

    func testSettingsTerminationCommitsActiveMonitorNameSheetField() throws {
        let fixture = NativeSettingsFixture()
        defer { fixture.close() }
        fixture.controller.show(pane: .outputs)
        let target = ProjectionMonitorTarget(identity: UUID().uuidString, name: "Test display")
        let monitor = ProjectionMonitor(id: 1, identity: target.identity, name: target.name, frame: .init(x: 0, y: 0, width: 1920, height: 1080))
        let monitorDisplays = ProjectionDisplayManager(displays: { [monitor] })
        OutputMonitorSettingsController.present(displays: monitorDisplays, from: fixture.controller.window)
        let sheet = try XCTUnwrap(fixture.controller.window?.attachedSheet)
        let controller = try XCTUnwrap(sheet.contentViewController as? OutputMonitorSettingsController)
        let field = try XCTUnwrap(descendants(NSTextField.self, in: controller.view).first { $0.isEditable })
        XCTAssertTrue(sheet.makeFirstResponder(field))
        try XCTUnwrap(field.currentEditor()).string = "New monitor name"
        fixture.controller.finishPresentation()
        XCTAssertEqual(monitorDisplays.nickname(for: target), "New monitor name", "Closing Settings ends editing, so a no-Save name edit must commit")
    }

    func testThumbnailMenuPreservesFractionalPreferencesAndAppliesEachSettingIndependently() throws {
        let fixture = NativeSettingsFixture()
        defer { fixture.close() }
        fixture.defaults.set(1.2345, forKey: "thumbnailScale")
        fixture.defaults.set(1.4, forKey: "thumbnailFontScale")
        let controller = ThumbnailSettingsMenuController(defaults: fixture.defaults)
        let menu = try XCTUnwrap(controller.chrome.menu)
        controller.refresh()
        XCTAssertTrue(controller.chrome.menu === menu, "Unchanged preferences retain the native menu")
        XCTAssertEqual(fixture.defaults.double(forKey: "thumbnailScale"), 1.2345, accuracy: 0.000001)
        let sizeMenu = try XCTUnwrap(menu.items[0].submenu)
        XCTAssertEqual(sizeMenu.items.first?.state, .on)
        XCTAssertTrue(try XCTUnwrap(sizeMenu.items.first?.title).contains("Current"))
        let size = try XCTUnwrap(sizeMenu.items.first { $0.title == 0.8.formatted(.percent) })
        NSApp.sendAction(try XCTUnwrap(size.action), to: size.target, from: size)
        XCTAssertEqual(fixture.defaults.double(forKey: "thumbnailScale"), 0.8, accuracy: 0.001)
        XCTAssertEqual(fixture.defaults.double(forKey: "thumbnailFontScale"), 1.4, accuracy: 0.001)
        let fontMenu = try XCTUnwrap(controller.chrome.menu?.items[1].submenu)
        let font = try XCTUnwrap(fontMenu.items.first { $0.title == 1.5.formatted(.percent) })
        NSApp.sendAction(try XCTUnwrap(font.action), to: font.target, from: font)
        XCTAssertEqual(fixture.defaults.double(forKey: "thumbnailFontScale"), 1.5, accuracy: 0.001)
        XCTAssertEqual(fixture.defaults.double(forKey: "thumbnailScale"), 0.8, accuracy: 0.001)
        XCTAssertEqual(fixture.store.document.destinations.count, 1)
        XCTAssertFalse(fixture.outputs.isRunning)
    }

    func testThumbnailMenuRetainsAllFormerSliderStepsAndStableFallbacks() throws {
        let fixture = NativeSettingsFixture()
        defer { fixture.close() }
        let controller = ThumbnailSettingsMenuController(defaults: fixture.defaults)
        let menu = try XCTUnwrap(controller.chrome.menu)
        let sizeMenu = try XCTUnwrap(menu.items[0].submenu)
        let fontMenu = try XCTUnwrap(menu.items[1].submenu)
        XCTAssertEqual(sizeMenu.items.map(\.title), stride(from: 60, through: 160, by: 10).map { (Double($0) / 100).formatted(.percent) })
        XCTAssertEqual(fontMenu.items.map(\.title), stride(from: 30, through: 200, by: 10).map { (Double($0) / 100).formatted(.percent) })
        let font = try XCTUnwrap(fontMenu.items.first { $0.title == 0.4.formatted(.percent) })
        NSApp.sendAction(try XCTUnwrap(font.action), to: font.target, from: font)
        XCTAssertEqual(fixture.defaults.double(forKey: "thumbnailFontScale"), 0.4, accuracy: 0.001)
        controller.render(size: .nan, fontSize: .infinity)
        let fallback = controller.chrome.menu
        controller.render(size: .nan, fontSize: .infinity)
        XCTAssertTrue(controller.chrome.menu === fallback, "Non-finite preferences must use the same stable fallback in every rendering path")
        XCTAssertEqual(fixture.defaults.double(forKey: "thumbnailFontScale"), 0.4, "Rendering never rewrites saved preferences")
    }

    private func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { child in (child as? T).map { [$0] } ?? [] } + view.subviews.flatMap { descendants(type, in: $0) }
    }
}

@MainActor
private final class NativeSettingsFixture {
    let suite = "NativeSettingsWindow.\(UUID())"
    let defaults: UserDefaults
    let themes: ChromeThemeProvider
    let store: OutputProfileStore
    let outputs: OutputCoordinator
    let workspaces: OutputWorkspaceWindows
    let driver = NativeSettingsUpdateDriver()
    let cache = NativeSettingsCache()
    let controller: SettingsWindowController
    init(savedPane: String = "general") {
        defaults = UserDefaults(suiteName: suite)!
        defaults.set(savedPane, forKey: "settingsTab")
        themes = ChromeThemeProvider(defaults: defaults)
        store = OutputProfileStore(defaults: defaults)
        outputs = OutputCoordinator(profiles: store, displays: ProjectionDisplayManager(displays: { [] }), driverFactory: { FakeOutputDriver() })
        workspaces = makeWorkspaceWindows(outputs: outputs, defaults: defaults)
        let updates = AppUpdateViewModel(driver: driver), cache = self.cache
        let general = GeneralSettingsController(updates: updates, defaults: defaults, themes: themes,
            readCacheStats: { cache.stats }, clearCache: { cache.clears += 1 })
        controller = SettingsWindowController(
            outputs: outputs,
            workspaces: workspaces,
            updates: updates,
            defaults: defaults,
            general: general,
            themes: themes
        )
        // Keep native lifecycle/editing behavior without offscreen transforms.
        controller.window?.animationBehavior = .none
        controller.window?.setFrameOrigin(.init(x: -10000, y: -10000))
    }
    func close() {
        controller.close(); outputs.stop(); store.flush()
        for window in workspaces.windows.values { window.close() }
        defaults.removePersistentDomain(forName: suite)
    }
}

@MainActor
private final class NativeSettingsUpdateDriver: AppUpdateDriving {
    var state = AppUpdateState(canCheckForUpdates: true) { didSet { onStateChange?(state) } }
    var onStateChange: ((AppUpdateState) -> Void)?
    var checks = 0
    func start() {}
    func checkForUpdates() { checks += 1; state.canCheckForUpdates = false }
    func setAutomaticChecks(_ enabled: Bool) { state.automaticallyChecksForUpdates = enabled }
}

@MainActor
private final class NativeSettingsCache {
    var clears = 0
    var stats: CacheManager.CacheStats {
        .init(memoryThumbnails: clears == 0 ? 4 : 0, diskThumbnails: clears == 0 ? 12 : 0, diskSizeMB: clears == 0 ? 1.5 : 0)
    }
}
