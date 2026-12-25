import AppKit
import CoreGraphics
import SwiftUI
import XCTest
@testable import eucaly

@MainActor
final class AppMenuTests: XCTestCase {
    func testSaveLyricsUsesActiveEditorsCurrentEligibility() throws {
        let hub = LocalOutputHarness()
        let focus = MenuFocus()
        let app = AppDelegate()
        app.outputProfiles = hub.outputs.profiles; app.outputs = hub.outputs
        app.workspaceWindows = makeWorkspaceWindows(outputs: hub.outputs, keyWindow: { focus.window })
        let controls = try XCTUnwrap(app.workspaceWindows.open(hub.session.outputSourceID))
        defer { controls.window?.close(); hub.outputs.stopAllOutputs() }
        focus.window = controls.window
        let bridge = OutputWorkspaceCloseConfirmation.ConfirmationView(frame: .zero)
        controls.commands.closeConfirmation = bridge
        let menus = AppMenuController(app: app)
        let save = try XCTUnwrap(menus.mainMenu.item(withTitle: "File")?.submenu?.item(withTitle: "Save Lyrics"))
        for (description, eligible) in [("empty workspace", false), ("media Preview", false), ("clean lyrics", false), ("dirty lyrics", true), ("invalid empty draft", false)] {
            bridge.saveEligibility = { eligible }
            XCTAssertEqual(menus.validateMenuItem(save), eligible, description)
        }
        focus.window = nil
        XCTAssertFalse(menus.validateMenuItem(save))
    }

    func testStandbyOwnerWithoutControlsCanStopFromProjectionKeyboardAndMenu() async throws {
        let monitors = (1...2).map {
            ProjectionMonitor(id: UInt32($0), identity: UUID().uuidString, name: "Monitor \($0)",
                              frame: .init(x: 0, y: 0, width: 1920, height: 1080))
        }
        let displays = ProjectionDisplayManager(displays: { monitors })
        let profiles = OutputProfileStore(monitor: monitors[0].target)
        let owner = try XCTUnwrap(profiles.addWorkspace(name: "Stage"))
        let standby = OutputDestinationConfiguration(name: "Stage", profileID: OutputProfile.confidenceID,
                                                     monitor: monitors[1].target, workspaceID: owner)
        profiles.edit { $0.destinations.append(standby) }
        let focus = MenuFocus()
        let outputs = OutputCoordinator(profiles: profiles, displays: displays, retainsPreparedSessions: true,
                                        keyWindow: { focus.window }, driverFactory: { FakeOutputDriver() })
        let home = outputs.session(workspace: OutputWorkspaceRecord.primaryID)
        let audience = profiles.document.destinations[0].id
        home.setSlides(LyricsParser.parseDocument("Verse\nKeep Home live").slides)
        _ = outputs.makeControlPlane().execute(.show(workspaceID: home.outputSourceID))
        outputs.workspaceWindowReady(home)
        try await Task.sleep(for: .milliseconds(50))

        let projection = PresentationWindow(contentRect: .init(x: -10000, y: -10000, width: 100, height: 100),
                                            styleMask: .borderless, backing: .buffered, defer: false)
        projection.isReleasedWhenClosed = false
        projection.outputCoordinator = outputs; projection.outputDestinationID = standby.id
        focus.window = projection
        defer { outputs.stopAllOutputs(); projection.close() }
        let app = AppDelegate()
        app.outputProfiles = profiles; app.outputs = outputs
        app.workspaceWindows = makeWorkspaceWindows(outputs: outputs)
        let saved = profiles.document
        let menus = AppMenuController(app: app)
        let slides = try XCTUnwrap(menus.mainMenu.item(withTitle: "Slides")?.submenu)
        let stop = try XCTUnwrap(slides.item(withTitle: "Stop Workspace Outputs"))
        XCTAssertTrue(outputs.isOpen(standby.id))
        XCTAssertEqual(outputs.commandWorkspaceID, owner)
        XCTAssertNil(outputs.commandSession)
        XCTAssertTrue(menus.validateMenuItem(stop))
        XCTAssertFalse(menus.validateMenuItem(try XCTUnwrap(slides.item(withTitle: "Show/Hide Slides"))))
        menus.menuNeedsUpdate(menus.outputMenu)
        XCTAssertNil(outputs.preparedSession(workspace: owner), "Menu construction and validation must stay passive.")
        XCTAssertNil(outputs.preparedMedia(workspace: owner)?.program)
        XCTAssertTrue(app.workspaceWindows.controllers.isEmpty)
        XCTAssertEqual(profiles.document, saved)

        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
                                               timestamp: 0, windowNumber: projection.windowNumber, context: nil,
                                               characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertTrue(projection.performKeyEquivalent(with: key))
        XCTAssertFalse(outputs.isOpen(standby.id))
        XCTAssertTrue(outputs.isOpen(audience), "Stopping a workspace must preserve another workspace's program.")
        XCTAssertTrue(home.isPresenting)
        XCTAssertNil(outputs.preparedSession(workspace: owner))

        outputs.openConfidence(standby.id)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(outputs.isOpen(standby.id))
        slides.performActionForItem(at: slides.index(of: stop))
        XCTAssertFalse(outputs.isOpen(standby.id))
        XCTAssertTrue(outputs.isOpen(audience))
        XCTAssertNil(outputs.preparedSession(workspace: owner))
        profiles.edit { $0.destinations.removeAll { $0.id == standby.id } }
        XCTAssertTrue(outputs.deleteWorkspace(owner))
        XCTAssertFalse(menus.validateMenuItem(stop), "A stale projection window must not fall back to focused Home.")
        XCTAssertTrue(projection.performKeyEquivalent(with: key))
        XCTAssertTrue(outputs.isOpen(audience))
    }

    func testSlidesCommandRequiresCurrentInTheControlledWorkspace() throws {
        let focus = MenuFocus()
        let hub = LocalOutputHarness(keyWindow: { focus.window })
        let window = OutputWorkspaceWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.workspaceSession = hub.session
        focus.window = window
        defer { hub.outputs.stopAllOutputs(); window.close() }
        let app = AppDelegate()
        app.outputProfiles = hub.outputs.profiles; app.outputs = hub.outputs
        app.workspaceWindows = makeWorkspaceWindows(outputs: hub.outputs)
        let menus = AppMenuController(app: app)
        let slides = try XCTUnwrap(menus.mainMenu.item(withTitle: "Slides")?.submenu)
        let toggle = try XCTUnwrap(slides.item(withTitle: "Show/Hide Slides"))
        XCTAssertEqual(toggle.keyEquivalent, "\r")
        XCTAssertEqual(toggle.keyEquivalentModifierMask, .command)
        XCTAssertFalse(menus.validateMenuItem(toggle))

        hub.load("Verse\nLoaded Current")
        XCTAssertTrue(menus.validateMenuItem(toggle))
        slides.performActionForItem(at: slides.index(of: toggle))
        XCTAssertTrue(hub.session.isPresenting)

        let otherID = try XCTUnwrap(app.outputProfiles.addWorkspace(name: "Online"))
        let other = hub.outputs.session(workspace: otherID)
        hub.outputs.focusWorkspace(other)
        window.workspaceSession = other
        XCTAssertFalse(menus.validateMenuItem(toggle), "Another workspace's Current cannot enable Command-Return")
        // Virtual PDFs have no materialized slides but still count as Current once accepted.
        let pdfURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("menu-current-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: pdfURL) }
        try writePDF(to: pdfURL, pageCount: 2)
        XCTAssertTrue(other.setPDFSlideSource(.init(url: pdfURL, pageCount: 2)))
        XCTAssertTrue(other.slides.isEmpty)
        XCTAssertTrue(menus.validateMenuItem(toggle))

        hub.outputs.focusWorkspace(hub.session)
        window.workspaceSession = hub.session
        hub.session.clearSlides()
        XCTAssertTrue(hub.session.isPresenting, "Clear retains the output")
        XCTAssertFalse(menus.validateMenuItem(toggle))
        let action = hub.session.outputActionClock.current
        slides.performActionForItem(at: slides.index(of: toggle))
        XCTAssertEqual(hub.session.outputActionClock.current, action)
        XCTAssertTrue(hub.outputs.isOpen(hub.nativeRow))
        hub.session.setBackgroundAudio(url: URL(fileURLWithPath: "/tmp/menu-selected-track.caf"), autoplay: false)
        defer { hub.session.clearBackgroundAudio() }
        for title in ["Stop Workspace Outputs", "Show/Hide Background", "Pause/Play Background Audio", "Clear All Layers"] {
            XCTAssertTrue(menus.validateMenuItem(try XCTUnwrap(slides.item(withTitle: title))))
        }
    }

    func testWorkspaceLimitDisablesCreationButKeepsManagementAvailable() throws {
        let suite = "WorkspaceSettingsMenu." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let hub = LocalOutputHarness()
        let app = AppDelegate(settingsDefaults: defaults)
        app.outputProfiles = hub.outputs.profiles; app.outputs = hub.outputs
        app.workspaceWindows = makeWorkspaceWindows(outputs: hub.outputs, manageWorkspaces: { [weak app] in app?.showSettings(pane: .workspaces) })
        defer { app.settings?.close(); for window in app.workspaceWindows.windows.values { window.close() } }
        for _ in 1..<4 { XCTAssertNotNil(app.outputProfiles.addWorkspace()) }
        let menus = AppMenuController(app: app)
        let file = try XCTUnwrap(menus.mainMenu.item(withTitle: "File")?.submenu)
        XCTAssertFalse(menus.validateMenuItem(try XCTUnwrap(file.item(withTitle: "New Workspace"))))
        let manage = try XCTUnwrap(menus.workspaceMenu.item(withTitle: "Manage Workspaces…"))
        XCTAssertTrue(menus.validateMenuItem(manage)); XCTAssertTrue(manage.keyEquivalent.isEmpty)
        let saved = app.outputProfiles.document
        app.showSettings(pane: .general)
        let window = try XCTUnwrap(app.settings?.window)
        menus.workspaceMenu.performActionForItem(at: menus.workspaceMenu.index(of: manage))
        XCTAssertTrue(app.settings?.window === window)
        XCTAssertEqual(app.settings?.settings.selectedPane, .workspaces)
        XCTAssertEqual(app.settings?.settings.workspaces.isPresented, true)
        XCTAssertTrue(app.workspaceWindows.controllers.isEmpty)
        XCTAssertEqual(app.outputProfiles.document, saved)
        XCTAssertFalse(hub.outputs.isRunning)
        let manageOutputs = try XCTUnwrap(menus.outputMenu.item(withTitle: "Manage Outputs…"))
        menus.outputMenu.performActionForItem(at: menus.outputMenu.index(of: manageOutputs))
        XCTAssertTrue(app.settings?.window === window)
        XCTAssertEqual(app.settings?.settings.selectedPane, .outputs)
        let manageProfiles = try XCTUnwrap(menus.outputMenu.item(withTitle: "Manage Profiles…"))
        menus.outputMenu.performActionForItem(at: menus.outputMenu.index(of: manageProfiles))
        XCTAssertTrue(app.settings?.window === window)
        XCTAssertEqual(app.settings?.settings.selectedPane, .profiles)
        XCTAssertTrue(app.settings?.settings.profiles.isPresented == true)
        XCTAssertFalse(hub.outputs.isRunning)
    }

    func testNativeMenusPreserveEditingResponderChainAndShortcutAssignments() throws {
        let app = AppDelegate()
        let menus = AppMenuController(app: app)
        let edit = try XCTUnwrap(menus.mainMenu.item(withTitle: "Edit")?.submenu)
        for (title, action, key) in [
            ("Undo", Selector(("undo:")), "z"),
            ("Cut", #selector(NSText.cut(_:)), "x"),
            ("Copy", #selector(NSText.copy(_:)), "c"),
            ("Paste", #selector(NSText.paste(_:)), "v"),
            ("Select All", #selector(NSText.selectAll(_:)), "a")
        ] {
            let item = try XCTUnwrap(edit.item(withTitle: title))
            XCTAssertNil(item.target, "Editing actions must reach the active field editor")
            XCTAssertEqual(item.action, action)
            XCTAssertEqual(item.keyEquivalent, key)
            XCTAssertEqual(item.keyEquivalentModifierMask, .command)
        }
        let shortcuts = descendants(menus.mainMenu).filter { !$0.keyEquivalent.isEmpty }
        let grouped = Dictionary(grouping: shortcuts) { $0.keyEquivalent + ":" + String($0.keyEquivalentModifierMask.rawValue) }
        XCTAssertTrue(grouped.values.allSatisfy { $0.count == 1 }, "Every command shortcut must have one owner")
        let file = try XCTUnwrap(menus.mainMenu.item(withTitle: "File")?.submenu)
        XCTAssertEqual(file.item(withTitle: "New Workspace")?.keyEquivalent, "n")
        XCTAssertEqual(file.item(withTitle: "New Workspace")?.keyEquivalentModifierMask, [.command, .shift])
        XCTAssertEqual(file.item(withTitle: "New Lyrics")?.keyEquivalent, "n")
        let fonts = try XCTUnwrap(edit.item(withTitle: "Show Fonts"))
        XCTAssertEqual(fonts.keyEquivalent, "t")
        XCTAssertEqual(fonts.keyEquivalentModifierMask, .command)
        XCTAssertEqual(fonts.action, #selector(NSFontManager.orderFrontFontPanel(_:)))
        XCTAssertTrue(fonts.target === NSFontManager.shared)
        let slides = try XCTUnwrap(menus.mainMenu.item(withTitle: "Slides")?.submenu)
        XCTAssertEqual(Array(slides.items.prefix(2).map(\.title)), ["Show/Hide Slides", "Stop Workspace Outputs"])
        XCTAssertEqual(slides.item(withTitle: "Stop Workspace Outputs")?.keyEquivalent, "\r")
        XCTAssertEqual(slides.item(withTitle: "Stop Workspace Outputs")?.keyEquivalentModifierMask, [.command, .shift])
        for title in ["Clear Background Visual", "Clear Background Audio", "Clear All Layers", "Stop All Outputs"] {
            XCTAssertEqual(slides.item(withTitle: title)?.keyEquivalent, "")
        }
        XCTAssertFalse(shortcuts.contains { ["1", "2", "3", "4", "5"].contains($0.keyEquivalent) })
        XCTAssertEqual(file.item(withTitle: "Close Window")?.action, #selector(NSWindow.performClose(_:)))
        XCTAssertNil(file.item(withTitle: "Quick Open…"))
        XCTAssertFalse(shortcuts.contains { $0.keyEquivalent == "o" && $0.keyEquivalentModifierMask == [.command, .shift] })
        let find = try XCTUnwrap(edit.item(withTitle: "Find")?.submenu)
        let search = try XCTUnwrap(find.item(withTitle: "Search Library…"))
        XCTAssertEqual(search.keyEquivalent, "f")
        XCTAssertEqual(search.keyEquivalentModifierMask, .command)
        XCTAssertTrue(search.target === menus)
        let lyricsFind = try XCTUnwrap(find.item(withTitle: "Find in Lyrics…"))
        XCTAssertTrue(lyricsFind.keyEquivalent.isEmpty)
        XCTAssertNil(lyricsFind.target)
        for (title, key, modifiers) in [("Find Next", "g", NSEvent.ModifierFlags.command),
                                      ("Find Previous", "g", [.command, .shift]),
                                      ("Use Selection for Find", "e", .command)] {
            let item = try XCTUnwrap(find.item(withTitle: title))
            XCTAssertNil(item.target)
            XCTAssertEqual(item.action, #selector(LyricsTextView.performLyricsFindAction(_:)))
            XCTAssertEqual(item.keyEquivalent, key)
            XCTAssertEqual(item.keyEquivalentModifierMask, modifiers)
        }
    }

    func testCommandFDispatchesLibrarySearchAcrossWorkspaceRespondersWithoutChangingCurrent() throws {
        let hub = LocalOutputHarness(), focus = MenuFocus()
        let app = AppDelegate()
        app.outputProfiles = hub.outputs.profiles; app.outputs = hub.outputs
        app.workspaceWindows = makeWorkspaceWindows(outputs: hub.outputs, keyWindow: { focus.window })
        defer { for window in app.workspaceWindows.windows.values { window.close() } }
        let controller = try XCTUnwrap(app.workspaceWindows.open(hub.session.outputSourceID))
        let window = try XCTUnwrap(controller.window)
        focus.window = window
        hub.load("Verse\nKeep Current")
        let savedSlides = hub.session.slides.map(\.id), action = hub.session.outputActionClock.current
        let menus = AppMenuController(app: app)
        let lyrics = LyricsTextView(frame: .init(x: 0, y: 0, width: 200, height: 100))
        lyrics.string = "Unsaved lyrics draft"
        let sidebar = NSOutlineView(frame: .init(x: 0, y: 100, width: 100, height: 100))
        let preview = NSCollectionView(frame: .init(x: 100, y: 100, width: 100, height: 100))
        let current = NSCollectionView(frame: .init(x: 200, y: 100, width: 100, height: 100))
        let field = NSSearchField(frame: .init(x: 0, y: 200, width: 200, height: 28))
        let results = LibrarySearchTableView(frame: .init(x: 0, y: 230, width: 200, height: 100))
        let responders: [NSView] = [lyrics, sidebar, preview, current, field, results]
        responders.forEach { window.contentView?.addSubview($0) }
        let requests = MenuSearchRequests()
        let observation = NotificationCenter.default.addObserver(forName: .showLibrarySearch, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { requests.count += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observation) }
        for responder in responders {
            XCTAssertTrue(window.makeFirstResponder(responder))
            if responder === lyrics { lyrics.setSelectedRange(.init(location: 8, length: 0)) }
            let before = requests.count
            let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "f",
                charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
            XCTAssertTrue(menus.mainMenu.performKeyEquivalent(with: key))
            XCTAssertEqual(requests.count, before + 1)
        }
        XCTAssertEqual(lyrics.string, "Unsaved lyrics draft")
        XCTAssertEqual(lyrics.selectedRange(), .init(location: 8, length: 0))
        XCTAssertEqual(hub.session.slides.map(\.id), savedSlides)
        XCTAssertEqual(hub.session.outputActionClock.current, action)
        XCTAssertFalse(hub.outputs.isRunning)
        let oldShortcut = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.command, .shift], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "O", charactersIgnoringModifiers: "o", isARepeat: false, keyCode: 31))
        XCTAssertFalse(menus.mainMenu.performKeyEquivalent(with: oldShortcut))
        XCTAssertEqual(requests.count, responders.count)
    }

    func testWorkspaceMenuOpensSavedUUIDsAndCreatesWorkspacesWithoutDuplicatingRecords() throws {
        let hub = LocalOutputHarness()
        let app = AppDelegate()
        app.outputProfiles = hub.outputs.profiles
        app.outputs = hub.outputs
        app.workspaceWindows = makeWorkspaceWindows(outputs: hub.outputs)
        defer { for window in app.workspaceWindows.windows.values { window.close() } }
        let secondID = try XCTUnwrap(app.outputProfiles.addWorkspace(name: "Home"))
        let menus = AppMenuController(app: app)
        menus.menuNeedsUpdate(menus.workspaceMenu)
        let saved = menus.workspaceMenu.items.filter { $0.representedObject is UUID }
        XCTAssertEqual(saved.map(\.title), ["Home", "Home"])
        XCTAssertTrue(saved.allSatisfy { $0.image != nil && $0.image?.isTemplate == false })
        XCTAssertEqual(saved.compactMap { $0.representedObject as? UUID }, [hub.session.outputSourceID, secondID])
        let item = try XCTUnwrap(saved.last)
        let index = menus.workspaceMenu.index(of: item)
        menus.workspaceMenu.performActionForItem(at: index)
        let opened = try XCTUnwrap(app.workspaceWindows.controllers[secondID])
        menus.workspaceMenu.performActionForItem(at: index)
        XCTAssertTrue(app.workspaceWindows.controllers[secondID] === opened)
        XCTAssertEqual(app.outputProfiles.document.workspaces.count, 2)
        let file = try XCTUnwrap(menus.mainMenu.item(withTitle: "File")?.submenu)
        file.performActionForItem(at: file.indexOfItem(withTitle: "New Workspace"))
        XCTAssertEqual(app.outputProfiles.document.workspaces.count, 3)
        let newID = try XCTUnwrap(app.outputProfiles.document.workspaces.last?.id)
        XCTAssertNotNil(app.workspaceWindows.controllers[newID])
        XCTAssertTrue(hub.outputs.destinations(workspace: newID).isEmpty)
        XCTAssertEqual(hub.outputs.destination(hub.nativeRow)?.workspaceID, hub.session.outputSourceID)
    }

    func testToolbarAndMenuBarWorkspaceChoicesMatchAndCurrentSelectionIsEnabledAndInert() async throws {
        let hub = LocalOutputHarness(), focus = MenuFocus()
        let app = AppDelegate()
        app.outputProfiles = hub.outputs.profiles; app.outputs = hub.outputs
        let peerID = try XCTUnwrap(app.outputProfiles.addWorkspace(name: "Home"))
        app.workspaceWindows = makeWorkspaceWindows(outputs: hub.outputs, keyWindow: { focus.window })
        defer { for window in app.workspaceWindows.windows.values { window.close() } }
        let home = try XCTUnwrap(app.workspaceWindows.open(hub.session.outputSourceID))
        let homeControls = try XCTUnwrap(app.workspaceWindows.controllers[hub.session.outputSourceID])
        let window = try XCTUnwrap(home.window)
        focus.window = home.window
        let menus = AppMenuController(app: app)
        let toolbar = OutputWorkspaceMenuController(workspaces: app.workspaceWindows, workspaceID: hub.session.outputSourceID)
        let toolbarItems = Array(toolbar.menu.items.dropFirst())
        XCTAssertEqual(toolbarItems.map(\.title), menus.workspaceMenu.items.map(\.title))
        XCTAssertEqual(toolbarItems.map(\.isSeparatorItem), menus.workspaceMenu.items.map(\.isSeparatorItem))
        XCTAssertEqual(toolbarItems.map(\.isEnabled), menus.workspaceMenu.items.map(\.isEnabled))
        XCTAssertEqual(toolbarItems.last?.title, "Manage Workspaces…")
        XCTAssertEqual(toolbarItems.dropLast().last?.isSeparatorItem, true)
        XCTAssertNotNil(menus.workspaceMenu.item(withTitle: "Rename Workspace…"))
        let toolbarChoices = toolbar.menu.items.filter { $0.representedObject is UUID }
        let barChoices = menus.workspaceMenu.items.filter { $0.representedObject is UUID }
        XCTAssertEqual(toolbarChoices.map(\.title), barChoices.map(\.title))
        XCTAssertEqual(toolbarChoices.map(\.subtitle), barChoices.map(\.subtitle))
        XCTAssertEqual(toolbarChoices.map(\.subtitle), ["Stopped", "No outputs"])
        XCTAssertEqual(toolbarChoices.count, 2)
        for (choice, barChoice) in zip(toolbarChoices, barChoices) {
            XCTAssertTrue(menus.validateMenuItem(barChoice))
            XCTAssertTrue(choice.isEnabled, "The current choice is selected, not unavailable")
            XCTAssertEqual(choice.state, barChoice.state)
            XCTAssertNotNil(choice.image); XCTAssertNotNil(barChoice.image)
            XCTAssertEqual(choice.image?.isTemplate, false)
            XCTAssertEqual(barChoice.image?.isTemplate, false)
        }
        let current = try XCTUnwrap(toolbarChoices.first)
        XCTAssertEqual(current.state, .on)
        let saved = app.outputProfiles.document
        let action = hub.session.outputActionClock.current
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(current.action), to: current.target, from: current))
        let barCurrent = try XCTUnwrap(barChoices.first)
        menus.workspaceMenu.performActionForItem(at: menus.workspaceMenu.index(of: barCurrent))
        XCTAssertTrue(app.workspaceWindows.controllers[hub.session.outputSourceID] === homeControls)
        XCTAssertEqual(app.workspaceWindows.controllers.count, 1)
        XCTAssertEqual(app.outputProfiles.document, saved)
        XCTAssertEqual(hub.session.outputActionClock.current, action)
        XCTAssertFalse(hub.outputs.isRunning)
        let peer = try XCTUnwrap(toolbarChoices.last)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(peer.action), to: peer.target, from: peer))
        XCTAssertNotNil(app.workspaceWindows.controllers[peerID])
        XCTAssertEqual(app.workspaceWindows.controllers.count, 2)
        XCTAssertEqual(app.workspaceWindows.windows.count, 1)
        XCTAssertTrue(app.workspaceWindows.windows[peerID] === window)
        XCTAssertNil(homeControls.window)
        XCTAssertFalse(toolbar.validateMenuItem(peer), "A retained sidebar menu cannot act after its controls are parked")
        XCTAssertEqual(app.outputProfiles.document, saved)
    }

    func testClosedWorkspaceDoesNotReceiveCommandsAndRemainsAvailableToReopen() throws {
        let hub = LocalOutputHarness()
        let app = AppDelegate()
        app.outputProfiles = hub.outputs.profiles
        app.outputs = hub.outputs
        let focus = MenuFocus()
        app.workspaceWindows = makeWorkspaceWindows(outputs: hub.outputs, keyWindow: { focus.window })
        defer { for window in app.workspaceWindows.windows.values { window.close() } }
        let menus = AppMenuController(app: app)
        let edit = try XCTUnwrap(menus.mainMenu.item(withTitle: "Edit")?.submenu)
        let find = try XCTUnwrap(edit.item(withTitle: "Find")?.submenu)
        let search = try XCTUnwrap(find.item(withTitle: "Search Library…"))
        XCTAssertFalse(menus.validateMenuItem(search))
        let controller = try XCTUnwrap(app.workspaceWindows.open(hub.session.outputSourceID))
        focus.window = controller.window
        XCTAssertTrue(menus.validateMenuItem(search))
        controller.window?.performClose(nil)
        focus.window = nil
        XCTAssertFalse(menus.validateMenuItem(search))
        menus.menuNeedsUpdate(menus.workspaceMenu)
        let saved = try XCTUnwrap(menus.workspaceMenu.items.first { $0.representedObject as? UUID == hub.session.outputSourceID })
        XCTAssertTrue(menus.validateMenuItem(saved))
    }

    func testWorkspaceActionsValidateSwitchingAndExplicitWindowsBeforeChangingSavedState() async throws {
        let hub = LocalOutputHarness(), focus = MenuFocus()
        let app = AppDelegate()
        app.outputProfiles = hub.outputs.profiles; app.outputs = hub.outputs
        app.workspaceWindows = makeWorkspaceWindows(outputs: hub.outputs, keyWindow: { focus.window })
        defer { for window in app.workspaceWindows.windows.values { window.close() } }
        hub.load("Verse\nKeep Current")
        let id = hub.session.outputSourceID
        let otherID = try XCTUnwrap(app.outputProfiles.addWorkspace(name: "Online"))
        let home = try XCTUnwrap(app.workspaceWindows.open(id))
        let homeControls = try XCTUnwrap(app.workspaceWindows.controllers[id])
        let window = try XCTUnwrap(home.window)
        focus.window = window
        let menus = AppMenuController(app: app)
        let toolbar = OutputWorkspaceMenuController(workspaces: app.workspaceWindows, workspaceID: id)
        let windowMenu = try XCTUnwrap(menus.mainMenu.item(withTitle: "Window")?.submenu)
        for title in ["Show All Tabs", "Show Tab Bar", "Select Next Tab", "Select Previous Tab", "Move Tab to New Window"] {
            XCTAssertNil(windowMenu.item(withTitle: title))
        }
        XCTAssertEqual(window.tabbingMode, .disallowed)
        let newWindow = try XCTUnwrap(windowMenu.item(withTitle: "Open in New Window")?.submenu)
        XCTAssertEqual(newWindow.items.compactMap { $0.representedObject as? UUID }, [id, otherID])
        let switchChoice = try XCTUnwrap(menus.workspaceMenu.items.first { $0.representedObject as? UUID == otherID })
        let rename = try XCTUnwrap(menus.workspaceMenu.item(withTitle: "Rename Workspace…"))
        let retainedRename = try XCTUnwrap(toolbar.menu.item(withTitle: "Rename Workspace…"))
        XCTAssertTrue(menus.validateMenuItem(rename))
        let current = hub.session.slides.map(\.id)
        let assignments = app.outputProfiles.document.destinations
        menus.workspaceMenu.performActionForItem(at: menus.workspaceMenu.index(of: rename))
        let field = try XCTUnwrap(home.renamer.field)
        let sheet = try XCTUnwrap(window.attachedSheet)
        XCTAssertFalse(menus.validateMenuItem(rename))
        XCTAssertFalse(menus.validateMenuItem(switchChoice), "A workspace switch must not replace controls below a modal sheet")
        let file = try XCTUnwrap(menus.mainMenu.item(withTitle: "File")?.submenu)
        XCTAssertFalse(menus.validateMenuItem(try XCTUnwrap(file.item(withTitle: "New Workspace"))))
        menus.workspaceMenu.performActionForItem(at: menus.workspaceMenu.index(of: switchChoice))
        XCTAssertTrue(app.workspaceWindows.windows[id] === window)
        XCTAssertNil(app.workspaceWindows.controllers[otherID])
        for value in ["", " \n ", "House\nOnline", String(repeating: "é", count: 81)] {
            field.stringValue = value; field.currentEditor()?.string = value
            home.renamer.controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: field))
            XCTAssertEqual(sheet.defaultButtonCell?.isEnabled, false)
        }
        field.stringValue = "  House  "; field.currentEditor()?.string = "  House  "
        home.renamer.controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: field))
        XCTAssertEqual(sheet.defaultButtonCell?.isEnabled, true)
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        for _ in 0..<30 {
            if home.renamer.field == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(app.outputProfiles.workspaceName(id), "House")
        XCTAssertEqual(hub.session.slides.map(\.id), current)
        XCTAssertEqual(app.outputProfiles.document.destinations, assignments)
        XCTAssertFalse(hub.outputs.isRunning)
        let saved = app.outputProfiles.document
        menus.workspaceMenu.performActionForItem(at: menus.workspaceMenu.index(of: switchChoice))
        XCTAssertTrue(app.workspaceWindows.windows[otherID] === window)
        XCTAssertNil(homeControls.window)
        XCTAssertFalse(toolbar.validateMenuItem(retainedRename), "Parked controls cannot rename another workspace through an old menu")
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(retainedRename.action), to: retainedRename.target, from: retainedRename))
        XCTAssertEqual(app.outputProfiles.document, saved)
        XCTAssertEqual(app.workspaceWindows.controllers.count, 2)
        XCTAssertEqual(app.workspaceWindows.windows.count, 1)
        XCTAssertTrue(app.workspaceWindows.controllers[id] === homeControls)
        newWindow.delegate?.menuNeedsUpdate?(newWindow)
        let separateHome = try XCTUnwrap(newWindow.items.first { $0.representedObject as? UUID == id })
        XCTAssertTrue(menus.validateMenuItem(separateHome))
        newWindow.performActionForItem(at: newWindow.index(of: separateHome))
        let homeWindow = try XCTUnwrap(homeControls.window)
        focus.window = homeWindow
        XCTAssertFalse(homeWindow === window)
        XCTAssertTrue(app.workspaceWindows.windows[otherID] === window)
        XCTAssertEqual(app.workspaceWindows.windows.count, 2)
        XCTAssertTrue(app.workspaceWindows.controllers[id] === homeControls)
        newWindow.performActionForItem(at: newWindow.index(of: separateHome))
        XCTAssertEqual(app.workspaceWindows.windows.count, 2, "An already-visible workspace must reuse its controls window")
        XCTAssertTrue(homeControls.window === homeWindow)
        XCTAssertEqual(app.outputProfiles.document, saved)
        XCTAssertEqual(hub.session.slides.map(\.id), current)
        let staleOther = try XCTUnwrap(newWindow.items.first { $0.representedObject as? UUID == otherID })
        XCTAssertNil(app.workspaceWindows.deleteWorkspace(otherID))
        XCTAssertFalse(menus.validateMenuItem(staleOther))
        newWindow.performActionForItem(at: newWindow.index(of: staleOther))
        XCTAssertNil(app.workspaceWindows.controllers[otherID])
        toolbar.menuNeedsUpdate(toolbar.menu)
        let toolbarRename = try XCTUnwrap(toolbar.menu.item(withTitle: "Rename Workspace…"))
        toolbar.menu.performActionForItem(at: toolbar.menu.index(of: toolbarRename))
        let unconfirmed = try XCTUnwrap(homeControls.renamer.field)
        unconfirmed.stringValue = "Unconfirmed"; unconfirmed.currentEditor()?.string = "Unconfirmed"
        homeWindow.close()
        for _ in 0..<30 {
            if homeControls.renamer.field == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(homeControls.renamer.field)
        XCTAssertEqual(app.outputProfiles.workspaceName(id), "House")
    }

    func testMenusAndShortcutsDelegateValidationAndExecutionToControlPlane() throws {
        let focus = MenuFocus()
        let hub = LocalOutputHarness(keyWindow: { focus.window })
        let app = AppDelegate()
        app.outputProfiles = hub.outputs.profiles
        app.outputs = hub.outputs
        app.workspaceWindows = makeWorkspaceWindows(outputs: hub.outputs, keyWindow: { focus.window })
        let controls = try XCTUnwrap(app.workspaceWindows.open(hub.session.outputSourceID))
        let window = try XCTUnwrap(controls.window)
        focus.window = window
        defer { window.close(); hub.outputs.stopAllOutputs() }

        let menus = AppMenuController(app: app)
        let slides = try XCTUnwrap(menus.mainMenu.item(withTitle: "Slides")?.submenu)
        let toggle = try XCTUnwrap(slides.item(withTitle: "Show/Hide Slides"))
        let stop = try XCTUnwrap(slides.item(withTitle: "Stop Workspace Outputs"))
        let stopAll = try XCTUnwrap(slides.item(withTitle: "Stop All Outputs"))
        let listen = try XCTUnwrap(menus.outputMenu.item(withTitle: OutputAudioListeningState.title))

        // Control plane badge provider reflects workspaceWindows without preparing unopened peers.
        let peerID = try XCTUnwrap(app.outputProfiles.addWorkspace(name: "Peer"))
        let initialSnapshot = app.controlPlane.snapshot()
        XCTAssertEqual(initialSnapshot.workspaces.map(\.workspaceID), [hub.session.outputSourceID, peerID])
        XCTAssertNil(hub.outputs.preparedSession(workspace: peerID))
        XCTAssertEqual(initialSnapshot.workspaces.first?.badge, app.workspaceWindows.tabBadges.badge(for: hub.session.outputSourceID).rawValue)

        // Empty Current disables Show/Hide Slides and Stop All Outputs via control plane preflight.
        XCTAssertFalse(menus.validateMenuItem(toggle))
        XCTAssertEqual(app.controlPlane.preflight(.toggleSlides(workspaceID: hub.session.outputSourceID)), .emptyCurrent)
        XCTAssertFalse(menus.validateMenuItem(stopAll))
        XCTAssertEqual(app.controlPlane.preflight(.stopAllOutputs), .noRunningOutputs)
        XCTAssertTrue(menus.validateMenuItem(stop))

        // Loading Current enables Show/Hide Slides; performing shows slides and expands Current.
        let flow = hub.outputs.program(hub.session.outputSourceID).flow
        XCTAssertEqual(flow.detailPaneDisclosure.current, .collapsed)
        hub.load("Verse\nControl plane menu test")
        XCTAssertTrue(menus.validateMenuItem(toggle))
        slides.performActionForItem(at: slides.index(of: toggle))
        XCTAssertTrue(hub.session.isPresenting)
        XCTAssertTrue(hub.session.areSlidesVisible)
        XCTAssertEqual(flow.detailPaneDisclosure.current, .expanded)
        XCTAssertTrue(menus.validateMenuItem(stopAll))

        // Toggling again hides slides while keeping output open and Current expanded.
        slides.performActionForItem(at: slides.index(of: toggle))
        XCTAssertTrue(hub.session.isPresenting)
        XCTAssertFalse(hub.session.areSlidesVisible)
        XCTAssertEqual(flow.detailPaneDisclosure.current, .expanded)

        // Collapse Current, then press ⌘Return (shortcut path) -> shows slides and expands Current.
        flow.apply(.clearedCurrent)
        XCTAssertEqual(flow.detailPaneDisclosure.current, .collapsed)
        let commandReturn = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        XCTAssertTrue(window.performKeyEquivalent(with: commandReturn))
        XCTAssertTrue(hub.session.isPresenting)
        XCTAssertTrue(hub.session.areSlidesVisible)
        XCTAssertEqual(flow.detailPaneDisclosure.current, .expanded)

        // Stop All Outputs stops running outputs via control plane.
        slides.performActionForItem(at: slides.index(of: stopAll))
        XCTAssertFalse(hub.outputs.isRunning)
        XCTAssertFalse(menus.validateMenuItem(stopAll))

        // Listen on This Mac defaults on and toggles through control plane when unlocked.
        XCTAssertTrue(menus.validateMenuItem(listen))
        XCTAssertEqual(listen.state, .on)
        menus.outputMenu.performActionForItem(at: menus.outputMenu.index(of: listen))
        XCTAssertTrue(app.controlPlane.snapshot().workspaces.first?.monitorAudioLocally == false)
        XCTAssertTrue(menus.validateMenuItem(listen))
        XCTAssertEqual(listen.state, .off)
        menus.outputMenu.performActionForItem(at: menus.outputMenu.index(of: listen))
        XCTAssertTrue(app.controlPlane.snapshot().workspaces.first?.monitorAudioLocally == true)
        XCTAssertTrue(menus.validateMenuItem(listen))
        XCTAssertEqual(listen.state, .on)
    }

    func testControlPlaneEnforcesPreviewOptionAForSavedFileAndUnsavedLyricsEditors() throws {
        let focus = MenuFocus()
        let hub = LocalOutputHarness(keyWindow: { focus.window })
        let app = AppDelegate()
        app.outputProfiles = hub.outputs.profiles
        app.outputs = hub.outputs
        app.workspaceWindows = makeWorkspaceWindows(outputs: hub.outputs, keyWindow: { focus.window })

        let homeID = hub.session.outputSourceID
        let peerID = try XCTUnwrap(app.outputProfiles.addWorkspace(name: "Peer"))
        let host = try XCTUnwrap(app.workspaceWindows.open(homeID))
        let window = try XCTUnwrap(host.window)
        focus.window = window
        defer {
            for openWindow in app.workspaceWindows.windows.values { openWindow.close() }
            hub.outputs.stopAllOutputs()
        }

        let homeControls = try XCTUnwrap(app.workspaceWindows.controllers[homeID])
        XCTAssertTrue(app.controlPlane === app.workspaceWindows.controlPlane)
        XCTAssertTrue(homeControls.commands.controlPlane === app.workspaceWindows.controlPlane)
        let bridge = OutputWorkspaceCloseConfirmation.ConfirmationView(frame: .zero)
        homeControls.commands.closeConfirmation = bridge

        let flow = try XCTUnwrap(hub.outputs.existingProgram(workspace: homeID)?.flow)
        let savedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("control-plane-editor-\(UUID().uuidString).txt")
        let otherPDFURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("control-plane-other-\(UUID().uuidString).pdf")
        try "Verse 1\nSaved lyrics".write(to: savedURL, atomically: true, encoding: .utf8)
        try writePDF(to: otherPDFURL, pageCount: 2)
        defer {
            try? FileManager.default.removeItem(at: savedURL)
            try? FileManager.default.removeItem(at: otherPDFURL)
        }

        // 1. Saved-file editor: previewSource == .files([savedURL]), editingFileURL == savedURL, isEditingLyrics == true.
        bridge.editorFileURL = { savedURL }
        bridge.editingLyrics = { true }
        bridge.editorPreviewSynced = { false }
        bridge.securityScopedAccess = { true }
        bridge.securityScopedRoot = { savedURL.deletingLastPathComponent() }
        flow.setPreviewSource(.files([savedURL]))
        flow.setPreviewSlides(LyricsParser.parseDocument("Verse 1\nSaved lyrics").slides)

        XCTAssertEqual(app.controlPlane.preflight(.loadPreviewToCurrent(workspaceID: homeID)), .editorPreviewOutOfSync)
        XCTAssertEqual(app.controlPlane.execute(.loadPreviewToCurrent(workspaceID: homeID)), .rejected(.editorPreviewOutOfSync))
        XCTAssertTrue(hub.session.isEmpty, "Unsynced saved-file editor preview must not load into Current")

        bridge.editorPreviewSynced = { true }
        XCTAssertNil(app.controlPlane.preflight(.loadPreviewToCurrent(workspaceID: homeID)))
        XCTAssertTrue(app.controlPlane.execute(.loadPreviewToCurrent(workspaceID: homeID)).isExecuted)
        XCTAssertEqual(hub.session.slideCount, 1)
        XCTAssertEqual(hub.session.currentSlide?.title, "Verse 1")
        XCTAssertNotNil(flow.previewDocument, "Editor-backed load must preserve Preview")

        // 2. An open unsynced lyrics editor on savedURL must NOT block loading a non-matching PDF Preview.
        bridge.editorPreviewSynced = { false }
        flow.setPreviewSource(.files([otherPDFURL]))
        flow.setPreviewPDFSource(PDFSlideSource(url: otherPDFURL, pageCount: 2))
        XCTAssertNil(app.controlPlane.preflight(.loadPreviewToCurrent(workspaceID: homeID)))
        XCTAssertTrue(app.controlPlane.execute(.loadPreviewToCurrent(workspaceID: homeID)).isExecuted)
        XCTAssertEqual(hub.session.slideCount, 2)
        XCTAssertNil(flow.previewDocument, "Non-editor load must clear Preview")

        // 3. Parked workspace (controllers[homeID] retained, window == nil) remains open for Option A.
        bridge.editorFileURL = { savedURL }
        bridge.editingLyrics = { true }
        bridge.editorPreviewSynced = { true }
        flow.setPreviewSource(.files([savedURL]))
        flow.setPreviewSlides(LyricsParser.parseDocument("Verse 2\nParked lyrics").slides)

        _ = try XCTUnwrap(app.workspaceWindows.open(peerID, from: homeID))
        XCTAssertNotNil(app.workspaceWindows.controllers[homeID])
        XCTAssertNil(app.workspaceWindows.controllers[homeID]?.window)
        XCTAssertNil(app.controlPlane.preflight(.loadPreviewToCurrent(workspaceID: homeID)))
        XCTAssertTrue(app.controlPlane.execute(.loadPreviewToCurrent(workspaceID: homeID)).isExecuted)
        XCTAssertEqual(hub.session.currentSlide?.title, "Verse 2")
        XCTAssertNotNil(flow.previewDocument, "Parked editor-backed load must preserve Preview")

        bridge.editorPreviewSynced = { false }
        XCTAssertEqual(app.controlPlane.preflight(.loadPreviewToCurrent(workspaceID: homeID)), .editorPreviewOutOfSync)
        XCTAssertEqual(app.controlPlane.execute(.loadPreviewToCurrent(workspaceID: homeID)), .rejected(.editorPreviewOutOfSync))

        // Re-open Home controls in the window.
        _ = try XCTUnwrap(app.workspaceWindows.open(homeID, from: peerID))
        XCTAssertNotNil(app.workspaceWindows.controllers[homeID]?.window)

        // 4. Unsaved New Lyrics draft: previewSource == .lyrics, editingFileURL == nil, isEditingLyrics == true.
        bridge.editorFileURL = { nil }
        bridge.editingLyrics = { true }
        bridge.editorPreviewSynced = { false }
        bridge.securityScopedAccess = { false }
        flow.setPreviewSource(.lyrics)
        flow.setPreviewSlides(LyricsParser.parseDocument("Chorus\nUnsaved draft").slides)

        XCTAssertEqual(app.controlPlane.preflight(.loadPreviewToCurrent(workspaceID: homeID)), .editorPreviewOutOfSync)
        XCTAssertEqual(app.controlPlane.execute(.loadPreviewToCurrent(workspaceID: homeID)), .rejected(.editorPreviewOutOfSync))
        XCTAssertEqual(hub.session.currentSlide?.title, "Verse 2", "Unsynced draft must not overwrite Current")

        bridge.editorPreviewSynced = { true }
        XCTAssertNil(app.controlPlane.preflight(.loadPreviewToCurrent(workspaceID: homeID)))
        XCTAssertTrue(app.controlPlane.execute(.loadPreviewToCurrent(workspaceID: homeID)).isExecuted)
        XCTAssertEqual(hub.session.currentSlide?.title, "Chorus")
        XCTAssertNotNil(flow.previewDocument)

        // 5. Retiring the confirmation view resets preview-state closures (including securityScopedRootURL) to safe defaults.
        bridge.retire()
        XCTAssertFalse(homeControls.commands.isEditingLyrics)
        XCTAssertTrue(homeControls.commands.isEditorPreviewSynced)
        XCTAssertFalse(homeControls.commands.hasSecurityScopedAccess)
        XCTAssertNil(homeControls.commands.securityScopedRootURL)

        // 6. Closed controls (controllers[homeID] == nil) with .lyrics Preview returns .controlsClosed.
        window.close()
        XCTAssertNil(app.workspaceWindows.controllers[homeID])
        XCTAssertEqual(app.controlPlane.preflight(.loadPreviewToCurrent(workspaceID: homeID)), .controlsClosed)
        XCTAssertEqual(app.controlPlane.execute(.loadPreviewToCurrent(workspaceID: homeID)), .rejected(.controlsClosed))
    }

    func testQuickControlsMountParkAndToolbarToggleSlidesUseControlPlane() throws {
        let suite = "AppMenuQuickControls." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let hub = LocalOutputHarness()
        let windows = makeWorkspaceWindows(outputs: hub.outputs)
        let homeID = hub.session.outputSourceID
        let host = try XCTUnwrap(windows.open(homeID))
        let window = try XCTUnwrap(host.window)
        defer {
            for openWindow in windows.windows.values { openWindow.close() }
            hub.outputs.stopAllOutputs()
        }

        // Verify OutputQuickControlsController mount / park / retire single-writer funnel.
        let quickControls = OutputQuickControlsController(
            outputs: hub.outputs,
            workspaceID: homeID,
            manageOutputs: {},
            controlPlane: windows.controlPlane
        )
        XCTAssertTrue(quickControls.controlPlane === windows.controlPlane)
        XCTAssertNil(quickControls.hostWindow)
        XCTAssertNil(quickControls.mountedToolbar)
        XCTAssertNil(quickControls.mountingState.activeWindow)

        let toolbar = NSToolbar(identifier: "eucaly.test.appmenu.mount.\(UUID())")
        window.toolbar = toolbar
        quickControls.mount(on: window, toolbar: toolbar)
        XCTAssertTrue(quickControls.hostWindow === window)
        XCTAssertTrue(quickControls.mountedToolbar === toolbar)
        XCTAssertTrue(quickControls.mountingState.activeWindow === window)

        quickControls.park(toolbar: toolbar)
        XCTAssertNil(quickControls.hostWindow)
        XCTAssertTrue(quickControls.mountedToolbar === toolbar)
        XCTAssertNil(quickControls.mountingState.activeWindow)

        quickControls.retire()
        XCTAssertTrue(quickControls.mountingState.isRetired)
        XCTAssertNil(quickControls.controlPlane)
        quickControls.mount(on: window, toolbar: toolbar)
        XCTAssertNil(quickControls.hostWindow)
        XCTAssertNil(quickControls.mountedToolbar)

        // Verify PresentationToolbarController.toggleSlides executes directly via WorkspaceControlPlane.
        let toolbarController = PresentationToolbarController(
            session: hub.session,
            updates: AppUpdateViewModel(driver: WorkspaceUpdateDriver()),
            thumbnailDefaults: defaults,
            searchLibrary: {},
            manageOutputs: {},
            controlPlane: windows.controlPlane
        )
        defer { toolbarController.retire() }
        XCTAssertTrue(toolbarController.quickControls.controlPlane === windows.controlPlane)

        let slidesItem = try XCTUnwrap(toolbarController.toolbar(
            toolbarController.toolbar,
            itemForItemIdentifier: PresentationToolbarController.slidesID,
            willBeInsertedIntoToolbar: true
        ))
        let action = try XCTUnwrap(slidesItem.action)

        hub.load("Verse\nToolbar direct execute")
        _ = NSApp.sendAction(action, to: slidesItem.target, from: slidesItem)
        XCTAssertTrue(hub.session.isPresenting)
        XCTAssertTrue(hub.session.areSlidesVisible)
        XCTAssertEqual(windows.controlPlane.workspaceSnapshot(workspace: homeID)?.programPhase, .presenting(.live))
        XCTAssertEqual(hub.outputs.program(homeID).flow.detailPaneDisclosure.current, .expanded)

        _ = NSApp.sendAction(action, to: slidesItem.target, from: slidesItem)
        XCTAssertTrue(hub.session.isPresenting)
        XCTAssertFalse(hub.session.areSlidesVisible)
        XCTAssertEqual(windows.controlPlane.workspaceSnapshot(workspace: homeID)?.programPhase, .presenting(.hidden))
        XCTAssertEqual(hub.outputs.program(homeID).flow.detailPaneDisclosure.current, .expanded)

        XCTAssertTrue(windows.controlPlane.execute(.clear(workspaceID: homeID)).isExecuted)
        XCTAssertEqual(hub.outputs.program(homeID).flow.detailPaneDisclosure.current, .collapsed)
        _ = NSApp.sendAction(action, to: slidesItem.target, from: slidesItem)
        XCTAssertEqual(hub.outputs.program(homeID).flow.detailPaneDisclosure.current, .collapsed,
                       "Rejected toggleSlides must not expand Current")
    }

    func testControlPlaneEventsWireThroughOutputWorkspaceWindowsToRealContentView() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ControlPlaneWiring-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let songURL = root.appendingPathComponent("Song.txt")
        let otherURL = root.appendingPathComponent("Other.txt")
        try "Verse 1\nGrace flows".write(to: songURL, atomically: true, encoding: .utf8)
        try "Verse 1\nNon-editor deck".write(to: otherURL, atomically: true, encoding: .utf8)

        let suite = "ControlPlaneWiring." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(root.path, forKey: "libraryRootPath")
        defer { defaults.removePersistentDomain(forName: suite) }

        let hub = LocalOutputHarness()
        hub.outputs.configurePlaylistLibraryRoot(root)
        let homeID = hub.session.outputSourceID
        let playlist = hub.outputs.playlistStore(workspace: homeID)
        let entryID = try XCTUnwrap(playlist.add(url: songURL, after: nil, titleForURL: { $0.lastPathComponent }))
        let updates = AppUpdateViewModel(driver: WorkspaceUpdateDriver())
        let focus = MenuFocus()
        let windows = OutputWorkspaceWindows(
            outputs: hub.outputs,
            updates: updates,
            autosavesWindowFrames: false,
            keyWindow: { focus.window },
            contentFactory: { session, commands in
                let menu = OutputWorkspaceMenuController(workspaces: commands.workspaceWindows!, workspaceID: session.outputSourceID)
                return OutputWorkspaceWindowController.hostingController(
                    rootView: ContentView(
                        session: session,
                        commands: commands,
                        workspaceMenu: menu,
                        playlistStore: playlist,
                        controlPreferences: defaults
                    )
                    .environmentObject(updates)
                    .defaultAppStorage(defaults)
                )
            }
        )
        defer {
            for openWindow in windows.windows.values { openWindow.close() }
            hub.outputs.stopAllOutputs()
        }

        let host = try XCTUnwrap(windows.open(homeID))
        let window = try XCTUnwrap(host.window)
        focus.window = window
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }

        let controls = try XCTUnwrap(windows.controllers[homeID])
        let flow = hub.outputs.program(homeID).flow

        // 1. Open a clean New Lyrics editor in the real ContentView.
        NotificationCenter.default.post(name: .newLyrics, object: nil)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertTrue(controls.commands.isEditingLyrics)
        XCTAssertFalse(controls.commands.hasUnsavedEditorChanges)

        // 2. Non-editor loadPreviewToCurrent via controlPlane succeeds, collapses Preview, expands Current,
        //    and routes .didLoadPreviewToCurrent synchronously through OutputWorkspaceWindows -> ContentView.
        flow.setPreviewSource(.file(otherURL))
        flow.setPreviewSlides(LyricsParser.parseDocument("Verse 1\nNon-editor deck").slides)
        XCTAssertTrue(windows.controlPlane.execute(.loadPreviewToCurrent(workspaceID: homeID)).isExecuted)
        XCTAssertFalse(controls.commands.isEditorPreviewSynced)
        XCTAssertEqual(flow.detailPaneDisclosure, DetailPaneDisclosure(preview: .collapsed, current: .expanded))

        // 3. Remote previewPlaylistEntry ends the clean editor in ContentView via onEvent and expands Preview.
        XCTAssertTrue(windows.controlPlane.execute(.previewPlaylistEntry(workspaceID: homeID, entryID: entryID)).isExecuted)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while playlist.cuedEntryID != entryID, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(playlist.cuedEntryID, entryID)
        XCTAssertFalse(controls.commands.isEditingLyrics,
                       "Remote preview completion must end ContentView's clean editor via onEvent")
        XCTAssertEqual(flow.detailPaneDisclosure.preview, .expanded)

        // 4. Control-plane clear collapses Current and routes .didClearCurrent cleanly.
        XCTAssertTrue(windows.controlPlane.execute(.clear(workspaceID: homeID)).isExecuted)
        XCTAssertEqual(flow.detailPaneDisclosure.current, .collapsed)
    }

    private func descendants(_ menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { [$0] + ($0.submenu.map(descendants) ?? []) }
    }

    private func writePDF(to url: URL, pageCount: Int) throws {
        let staging = url.deletingLastPathComponent().appendingPathComponent("staging-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: staging) }
        var mediaBox = CGRect(x: 0, y: 0, width: 200, height: 150)
        let context = try XCTUnwrap(CGContext(staging as CFURL, mediaBox: &mediaBox, nil))
        for index in 0..<pageCount {
            context.beginPDFPage(nil)
            context.setFillColor(CGColor(gray: CGFloat(index + 1) / CGFloat(pageCount + 1), alpha: 1))
            context.fill(mediaBox)
            context.endPDFPage()
        }
        context.closePDF()
        try Data(contentsOf: staging).write(to: url, options: .atomic)
    }
}

@MainActor private final class MenuFocus { var window: NSWindow? }
@MainActor private final class MenuSearchRequests { var count = 0 }
