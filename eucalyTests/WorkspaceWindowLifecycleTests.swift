import AppKit
import SwiftUI
import XCTest
@testable import eucaly

@MainActor
final class WorkspaceWindowLifecycleTests: XCTestCase {
    func testNativeWorkspaceCancellationHidesOnlyItsSlidesAndRetainsOutput() throws {
        let hub = LocalOutputHarness()
        hub.load("Verse\nCurrent remains live")
        _ = hub.outputs.makeControlPlane().execute(.show(workspaceID: hub.session.outputSourceID))
        let accepted = hub.outputs.snapshot(for: hub.nativeRow).current
        let windows = makeWorkspaceWindows(outputs: hub.outputs)
        defer { for window in windows.windows.values { window.close() }; hub.outputs.stopAllOutputs() }
        let window = try XCTUnwrap(windows.open(hub.session.outputSourceID)?.window as? OutputWorkspaceWindow)
        let secondID = try XCTUnwrap(hub.outputs.profiles.addWorkspace())
        let second = hub.outputs.session(workspace: secondID)
        second.applyOutputState(running: true, visible: true)

        window.cancelOperation(nil)

        XCTAssertFalse(hub.session.areSlidesVisible)
        XCTAssertTrue(hub.outputs.isOpen(hub.nativeRow))
        XCTAssertEqual(hub.outputs.snapshot(for: hub.nativeRow).current, accepted)
        XCTAssertTrue(second.areSlidesVisible, "Escape cannot address another workspace")
    }

    func testNativeFramesRememberEachWorkspaceAfterCloseAndFreshLaunch() async throws {
        let suite = "WorkspaceFrames." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = OutputProfileStore(defaults: defaults)
        let firstID = try XCTUnwrap(store.addWorkspace(name: "First"))
        let secondID = try XCTUnwrap(store.addWorkspace(name: "Second"))
        let outputs = OutputCoordinator(profiles: store, displays: ProjectionDisplayManager(displays: { [] }))
        let windows = makeWorkspaceWindows(outputs: outputs, defaults: defaults, autosavesWindowFrames: true)
        defer {
            for window in windows.windows.values { window.close() }
            for id in [firstID, secondID] { NSWindow.removeFrame(usingName: OutputWorkspaceWindows.identifier(for: id).rawValue) }
            store.flush(); defaults.removePersistentDomain(forName: suite)
        }
        func openSeparate(_ id: UUID) throws -> NSWindow {
            let window = try XCTUnwrap(windows.restoreWindow(identifier: OutputWorkspaceWindows.identifier(for: id)))
            window.tabbingMode = .disallowed
            windows.open(id)
            XCTAssertEqual(window.frameAutosaveName, OutputWorkspaceWindows.identifier(for: id).rawValue)
            XCTAssertEqual(window.windowController?.shouldCascadeWindows, false)
            return window
        }
        // Retain the old windows throughout the test: closing controls must
        // release their autosave names even before AppKit deallocates them.
        let first = try openSeparate(firstID), second = try openSeparate(secondID)
        try setFittingFrame(first, contentSize: .init(width: 1120, height: 640), topLeftOffset: .init(x: 40, y: 50))
        try setFittingFrame(second, contentSize: .init(width: 1210, height: 710), topLeftOffset: .init(x: 90, y: 90))
        let firstFrame = first.frame, secondFrame = second.frame
        try await Task.sleep(for: .milliseconds(50))
        first.close(); second.close()
        let reopened = try openSeparate(firstID)
        XCTAssertFalse(reopened === first)
        XCTAssertEqual(reopened.frame, firstFrame)
        store.renameWorkspace(firstID, name: "Renamed")
        reopened.close()
        XCTAssertEqual(try openSeparate(firstID).frame, firstFrame, "Renaming must retain the saved geometry")
        for window in windows.windows.values { window.close() }
        defaults.set(secondID.uuidString, forKey: "lastControlsWorkspaceID")
        store.flush()
        let freshOutputs = OutputCoordinator(profiles: OutputProfileStore(defaults: defaults), displays: outputs.displays)
        let fresh = makeWorkspaceWindows(outputs: freshOutputs, defaults: defaults, autosavesWindowFrames: true)
        defer { for window in fresh.windows.values { window.close() } }
        fresh.openInitialWorkspace()
        XCTAssertEqual(Set(fresh.controllers.keys), [secondID])
        XCTAssertEqual(fresh.windows[secondID]?.frame, secondFrame)
        XCTAssertFalse(freshOutputs.isRunning)

        // AppKit supplies full restored geometry after constructing a window;
        // showing it later must not reload or cascade over that restored frame.
        let restored = try XCTUnwrap(fresh.restoreWindow(identifier: OutputWorkspaceWindows.identifier(for: firstID)))
        restored.tabbingMode = .disallowed
        try setFittingFrame(restored, contentSize: .init(width: 1170, height: 720), topLeftOffset: .init(x: 120, y: 40))
        let nativeFrame = restored.frame
        fresh.openInitialWorkspace()
        fresh.open(firstID)
        XCTAssertEqual(restored.frame, nativeFrame)
        XCTAssertTrue(fresh.windows[firstID] === restored)
    }

    func testLegacySwiftUIFrameCleanupKeepsNativeFramesAndContentPreferences() throws {
        let suite = "WorkspaceLegacyFrames." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = ["NSWindow Frame workspace-AppWindow-1", "NSWindow Frame workspace-AppWindow-4",
                      "NSWindow Frame eucaly.ContentView-1-AppWindow-1",
                      "NSWindow Frame Swift.Optional<SwiftUI.ModifiedContent<eucaly.ContentView, SwiftUI._FlexFrameLayout>>-1-AppWindow-1",
                      "NSWindow Frame com_apple_SwiftUI_Settings_window"]
        let retained = ["NSWindow Frame " + OutputWorkspaceWindows.identifier(for: UUID()).rawValue,
                        "NSWindow Frame NSColorPanel", "NSWindow Frame NSNavPanelAutosaveName",
                        "NSWindow Frame SwiftUI.OtherView-1-AppWindow-1", "libraryRootBookmark", "outputProfilesV1",
                        "lastControlsWorkspaceID"]
        for key in legacy + retained { defaults.set("saved", forKey: key) }
        WorkspaceWindowPreferences.removeLegacyFrames(from: defaults)
        for key in legacy { XCTAssertNil(defaults.object(forKey: key)) }
        for key in retained { XCTAssertEqual(defaults.string(forKey: key), "saved") }
        WorkspaceWindowPreferences.removeLegacyFrames(from: defaults)
        for key in retained { XCTAssertEqual(defaults.string(forKey: key), "saved") }
    }

    func testHostedSwiftUIToolbarKeepsNativeSavedGeometryAndDeletionRemovesTheFrame() async throws {
        let hub = LocalOutputHarness()
        let id = try XCTUnwrap(hub.outputs.profiles.addWorkspace())
        let frameName = OutputWorkspaceWindows.identifier(for: id).rawValue
        let windows = OutputWorkspaceWindows(outputs: hub.outputs, updates: AppUpdateViewModel(driver: WorkspaceUpdateDriver()),
            autosavesWindowFrames: true, contentFactory: { _, _ in
                OutputWorkspaceWindowController.hostingController(rootView: Text("Workspace")
                    .toolbar { ToolbarItem { Button("Workspace Action") {} } })
            })
        defer {
            for window in windows.windows.values { window.close() }
            NSWindow.removeFrame(usingName: frameName)
        }
        let first = try XCTUnwrap(windows.open(id)?.window)
        try await Task.sleep(for: .milliseconds(100))
        try setFittingFrame(first, contentSize: .init(width: 1160, height: 720), topLeftOffset: .init(x: 110, y: 140))
        let frame = first.frame
        first.close()
        let reopened = try XCTUnwrap(windows.open(id)?.window)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(reopened.frame, frame)
        XCTAssertFalse(try XCTUnwrap(reopened.toolbar).items.isEmpty)
        XCTAssertNotNil(UserDefaults.standard.string(forKey: "NSWindow Frame " + frameName))
        XCTAssertNil(windows.deleteWorkspace(id))
        XCTAssertNil(UserDefaults.standard.object(forKey: "NSWindow Frame " + frameName))
    }

    func testClosingReleasesControlsAndReopeningRetainsCurrentAndPreviewSourceIdentity() async throws {
        let outputs = OutputCoordinator(profiles: OutputProfileStore(), displays: ProjectionDisplayManager(displays: { [] }),
                                        retainsPreparedSessions: true)
        let windows = makeWorkspaceWindows(outputs: outputs)
        defer { for window in windows.windows.values { window.close() } }
        let id = OutputWorkspaceRecord.primaryID
        let lyricsURL = URL(fileURLWithPath: "/tmp/workspace-current.txt")
        let imageURL = URL(fileURLWithPath: "/tmp/workspace-preview.png")
        weak var oldController: OutputWorkspaceWindowController?
        weak var retainedSession: PresentationSession?
        try autoreleasepool {
            let controller = try XCTUnwrap(windows.open(id))
            oldController = controller; retainedSession = controller.session
            let flow = outputs.program(id).flow
            flow.setCurrentSlides(LyricsParser.parseDocument("Verse\nRetained Current").slides,
                                  in: controller.session, lyricsSourceURL: lyricsURL)
            flow.setPreviewSlides([Slide(index: 0, content: .image(imageURL), label: "Image")])
            flow.setPreviewSource(.file(imageURL))
            controller.window?.performClose(nil)
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(oldController, "Closing controls must release their native controller and view hierarchy")
        XCTAssertNotNil(retainedSession, "The app retains Current independently of controls windows")
        let reopened = try XCTUnwrap(windows.open(id))
        XCTAssertTrue(reopened.session === retainedSession)
        XCTAssertEqual(reopened.session.currentLyricsSourceURL, lyricsURL)
        let flow = outputs.program(id).flow
        XCTAssertEqual(flow.previewSource, .file(imageURL))
        XCTAssertEqual(flow.previewSlides.first?.imageURL, imageURL)
        flow.clearPreviewDocument()
        XCTAssertEqual(flow.previewSource, .none)
        XCTAssertEqual(reopened.session.currentLyricsSourceURL, lyricsURL)
        reopened.session.clearSlides()
        XCTAssertNil(reopened.session.currentLyricsSourceURL)
    }

    func testNativeControllerOwnsCloseApprovalAndTerminationRegistration() throws {
        let hub = LocalOutputHarness()
        let windows = makeWorkspaceWindows(outputs: hub.outputs)
        defer { for window in windows.windows.values { window.close() } }
        let controller = try XCTUnwrap(windows.open(hub.session.outputSourceID))
        let window = try XCTUnwrap(controller.window)
        let decision = RecordingCloseDecision()
        controller.commands.closeConfirmation = decision
        decision.allowsClose = false
        window.performClose(nil)
        XCTAssertEqual(decision.checks, 1)
        XCTAssertEqual(decision.closes, 0)
        XCTAssertTrue(window.delegate === controller)
        XCTAssertTrue(windows.controllers[hub.session.outputSourceID]?.window === window)
        XCTAssertFalse(ApplicationTerminationCoordinator.shared.confirmApplicationTermination())
        XCTAssertEqual(decision.checks, 2)
        decision.allowsClose = true
        XCTAssertTrue(ApplicationTerminationCoordinator.shared.confirmApplicationTermination())
        window.performClose(nil)
        XCTAssertEqual(decision.checks, 4)
        XCTAssertEqual(decision.closes, 1)
        XCTAssertTrue(windows.controllers.isEmpty)
        XCTAssertTrue(ApplicationTerminationCoordinator.shared.confirmApplicationTermination())
        XCTAssertEqual(decision.checks, 4, "A closed window must unregister its editor")
        XCTAssertEqual(decision.closes, 1)
    }

    func testCloseConfirmationKeepsNativeDelegateAndUsesCurrentEditorDecision() async throws {
        let hub = LocalOutputHarness()
        let decision = RecordingCloseDecision()
        let windows = OutputWorkspaceWindows(outputs: hub.outputs, updates: AppUpdateViewModel(driver: WorkspaceUpdateDriver()),
            contentFactory: { _, commands in
                OutputWorkspaceWindowController.hostingController(rootView: Text("Editor").background(
                    OutputWorkspaceCloseConfirmation(commands: commands, shouldClose: { decision.confirmClose() },
                                                     willClose: { decision.controlsWillClose() })))
            })
        defer { for window in windows.windows.values { window.close() } }
        let controller = try XCTUnwrap(windows.open(hub.session.outputSourceID))
        let window = try XCTUnwrap(controller.window)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(window.delegate === controller)
        XCTAssertNotNil(controller.commands.closeConfirmation)
        decision.allowsClose = false
        window.performClose(nil)
        XCTAssertEqual(decision.checks, 1)
        XCTAssertEqual(decision.closes, 0)
        XCTAssertTrue(window.delegate === controller)
        XCTAssertTrue(windows.controllers[hub.session.outputSourceID]?.window === window)
        decision.allowsClose = true
        window.performClose(nil)
        XCTAssertEqual(decision.checks, 2)
        XCTAssertEqual(decision.closes, 1)
        XCTAssertTrue(windows.controllers.isEmpty)
    }

    func testHostingPreservesToolbarWithoutOwningNativeWindowLifecycle() async throws {
        let hub = LocalOutputHarness()
        let windows = OutputWorkspaceWindows(outputs: hub.outputs, updates: AppUpdateViewModel(driver: WorkspaceUpdateDriver()),
            contentFactory: { _, _ in
                OutputWorkspaceWindowController.hostingController(rootView: Text("Workspace")
                    .toolbar { ToolbarItem { Button("Workspace Action") {} } })
            })
        defer { for window in windows.windows.values { window.close() } }
        let controller = try XCTUnwrap(windows.open(hub.session.outputSourceID))
        let window = try XCTUnwrap(controller.window)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(try XCTUnwrap(window.toolbar).items.isEmpty)
        XCTAssertTrue(window.delegate === controller)
        XCTAssertTrue(window.windowController === controller)
        XCTAssertGreaterThanOrEqual(window.frame.width, 1060)
        XCTAssertGreaterThanOrEqual(window.contentMinSize.width, 1060)
        XCTAssertGreaterThanOrEqual(window.contentMinSize.height, 600,
                                    "AppKit may add toolbar/tab safe-area height to the content minimum")
        XCTAssertEqual(window.title, hub.outputs.profiles.workspaceName(hub.session.outputSourceID) + " — Stopped")
    }

    func testWorkspaceMenuCreationPreservesToolbarAndRespectsSavedLimit() async throws {
        let hub = LocalOutputHarness()
        let windows = OutputWorkspaceWindows(outputs: hub.outputs, updates: AppUpdateViewModel(driver: WorkspaceUpdateDriver()),
            contentFactory: { _, _ in
                OutputWorkspaceWindowController.hostingController(rootView: Text("Workspace")
                    .toolbar { ToolbarItem { Button("Workspace Action") {} } })
            })
        defer { for window in windows.windows.values { window.close() } }
        let home = try XCTUnwrap(windows.open(hub.session.outputSourceID)?.window)
        try await Task.sleep(for: .milliseconds(100))
        let toolbar = try XCTUnwrap(home.toolbar)
        XCTAssertEqual(toolbar.items.count, 1)
        XCTAssertFalse(home.responds(to: #selector(NSResponder.newWindowForTab(_:))),
                       "Workspace creation uses the menu without a separate tab-bar plus button")
        let controls = OutputWorkspaceMenuController(workspaces: windows, workspaceID: hub.session.outputSourceID)
        let create = try XCTUnwrap(controls.menu.item(withTitle: "New Workspace"))
        XCTAssertTrue(create.isEnabled)
        for _ in 1..<OutputWorkspaceRecord.creationLimit {
            XCTAssertNotNil(windows.newWorkspace())
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(hub.outputs.profiles.document.workspaces.count, OutputWorkspaceRecord.creationLimit)
        XCTAssertFalse(controls.validateMenuItem(create))
        controls.menu.performActionForItem(at: controls.menu.index(of: create))
        XCTAssertEqual(hub.outputs.profiles.document.workspaces.count, OutputWorkspaceRecord.creationLimit,
                       "A retained menu action must still enforce the saved workspace limit")
        controls.menuNeedsUpdate(controls.menu)
        XCTAssertFalse(try XCTUnwrap(controls.menu.item(withTitle: "New Workspace")).isEnabled)
        XCTAssertFalse(try XCTUnwrap(windows.windows.values.first?.toolbar).items.isEmpty, "Workspace creation preserves the hosted toolbar")
        let otherID = try XCTUnwrap(hub.outputs.profiles.document.workspaces.last?.id)
        XCTAssertNotNil(windows.open(hub.session.outputSourceID))
        let other = try XCTUnwrap(windows.openInNewWindow(otherID)?.window)
        XCTAssertFalse(other.responds(to: #selector(NSResponder.newWindowForTab(_:))))
        other.close()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(controls.validateMenuItem(create), "Closing controls does not free a saved workspace slot")
        XCTAssertNil(windows.deleteWorkspace(otherID))
        try await Task.sleep(for: .milliseconds(100))
        controls.menuNeedsUpdate(controls.menu)
        XCTAssertTrue(try XCTUnwrap(controls.menu.item(withTitle: "New Workspace")).isEnabled)
        XCTAssertTrue(windows.canCreateWorkspace)
    }

    func testClosedWindowRejectsLaterKeyNotificationAndCannotBeShownAgain() async throws {
        let hub = LocalOutputHarness()
        let second = try XCTUnwrap(hub.outputs.profiles.addWorkspace())
        let focus = LifecycleFocus()
        let windows = makeWorkspaceWindows(outputs: hub.outputs, keyWindow: { focus.window })
        let controller = try XCTUnwrap(windows.open(second))
        let window = try XCTUnwrap(controller.window)
        window.close()
        hub.outputs.focusWorkspace(hub.session)
        focus.window = window
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        controller.showWindow(nil)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(windows.controllers.isEmpty)
        XCTAssertEqual(hub.outputs.focusedWorkspaceID, hub.session.outputSourceID)
        XCTAssertFalse(window.isVisible)
    }

    func testNativeFocusRecordsControlsOwnerBeforeSettingsTakesKeyFocus() throws {
        let hub = LocalOutputHarness()
        let second = try XCTUnwrap(hub.outputs.profiles.addWorkspace())
        let focus = LifecycleFocus()
        let windows = makeWorkspaceWindows(outputs: hub.outputs, keyWindow: { focus.window })
        let settings = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 300),
                                styleMask: [.titled, .closable], backing: .buffered, defer: false)
        settings.isReleasedWhenClosed = false
        defer { for window in windows.windows.values { window.close() }; settings.close() }
        let window = try XCTUnwrap(windows.restoreWindow(identifier: OutputWorkspaceWindows.identifier(for: second)))
        focus.window = window
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        focus.window = settings
        XCTAssertEqual(hub.outputs.preferredLocalSession?.outputSourceID, second)
        XCTAssertEqual(hub.outputs.commandSession(for: settings)?.outputSourceID, second)
    }

    func testApprovedQuitRestoresVisibleWorkspaceAndSavedReopenIdentity() throws {
        let suite = "WorkspaceQuit." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let hub = LocalOutputHarness()
        let second = try XCTUnwrap(hub.outputs.profiles.addWorkspace())
        let windows = makeWorkspaceWindows(outputs: hub.outputs, defaults: defaults)
        defer { for window in windows.windows.values { window.close() } }
        let host = try XCTUnwrap(windows.open(hub.session.outputSourceID))
        let window = try XCTUnwrap(host.window)
        let firstDecision = RecordingCloseDecision(), secondDecision = RecordingCloseDecision()
        windows.controllers[hub.session.outputSourceID]?.commands.closeConfirmation = firstDecision
        XCTAssertTrue(windows.open(second, from: hub.session.outputSourceID) === host)
        windows.controllers[second]?.commands.closeConfirmation = secondDecision
        XCTAssertTrue(ApplicationTerminationCoordinator.shared.confirmApplicationTermination())
        XCTAssertEqual(firstDecision.checks, 1); XCTAssertEqual(secondDecision.checks, 1)
        XCTAssertEqual(host.session.outputSourceID, second)
        XCTAssertEqual(window.identifier, OutputWorkspaceWindows.identifier(for: second))
        XCTAssertEqual(defaults.string(forKey: "lastControlsWorkspaceID"), second.uuidString)
        XCTAssertEqual(Set(windows.windows.keys), [second])
        XCTAssertTrue(hub.outputs.commandSession(for: window) === host.session)
    }

    func testApprovedParkedDraftQuitLeavesPreviouslyClosedWindowsClosed() throws {
        let suite = "WorkspaceParkedQuit." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let hub = LocalOutputHarness()
        let second = try XCTUnwrap(hub.outputs.profiles.addWorkspace())
        let windows = makeWorkspaceWindows(outputs: hub.outputs, defaults: defaults)
        let first = try XCTUnwrap(windows.open(hub.session.outputSourceID))
        let retained = try XCTUnwrap(windows.controllers[hub.session.outputSourceID])
        let decision = RecordingCloseDecision()
        retained.commands.closeConfirmation = decision
        windows.open(second, from: hub.session.outputSourceID)
        first.window?.close()
        XCTAssertTrue(windows.windows.isEmpty)
        XCTAssertTrue(ApplicationTerminationCoordinator.shared.confirmApplicationTermination())
        XCTAssertEqual(decision.checks, 1)
        XCTAssertEqual(decision.closes, 0)
        XCTAssertTrue(windows.windows.isEmpty)
        XCTAssertTrue(windows.controllers[hub.session.outputSourceID] === retained)
        XCTAssertEqual(defaults.string(forKey: "lastControlsWorkspaceID"), second.uuidString)
    }

    func testReentrantApplicationShouldTerminateDuringConfirmationCancelsWithoutReconfirming() {
        let app = AppDelegate()
        let owner = NSObject()
        var checks = 0
        var reentrantReply: NSApplication.TerminateReply?
        ApplicationTerminationCoordinator.shared.register(owner: owner) {
            checks += 1
            if checks == 1 {
                reentrantReply = app.applicationShouldTerminate(NSApplication.shared)
            }
            return false
        }
        let reply = withExtendedLifetime(owner) {
            app.applicationShouldTerminate(NSApplication.shared)
        }
        XCTAssertEqual(reply, .terminateCancel)
        XCTAssertEqual(reentrantReply, .terminateCancel)
        XCTAssertEqual(checks, 1, "Re-entrant termination during confirmation must cancel immediately without re-running confirmation")
    }

    func testReentrantApplicationShouldTerminateDuringCleanupReturnsTerminateLaterWithoutDuplicateWork() async {
        let probe = TerminationCleanupProbe()
        let app = AppDelegate(
            performTerminationCleanup: { _, _ in
                await probe.runCleanup()
            },
            replyToTermination: { _, shouldTerminate in
                probe.recordReply(shouldTerminate)
            }
        )
        let owner = NSObject()
        ApplicationTerminationCoordinator.shared.register(owner: owner) {
            probe.confirmationChecks += 1
            return true
        }

        let firstReply = withExtendedLifetime(owner) {
            app.applicationShouldTerminate(NSApplication.shared)
        }
        XCTAssertEqual(firstReply, .terminateLater)
        XCTAssertEqual(probe.confirmationChecks, 1)

        await probe.waitUntilCleanupStarts()
        XCTAssertEqual(probe.cleanupStarts, 1)
        XCTAssertTrue(probe.replies.isEmpty)

        // Second Quit / Sparkle relaunch while cleanup is in progress must
        // return .terminateLater without re-running confirmation or cleanup.
        let secondReply = withExtendedLifetime(owner) {
            app.applicationShouldTerminate(NSApplication.shared)
        }
        XCTAssertEqual(secondReply, .terminateLater)
        XCTAssertEqual(probe.confirmationChecks, 1, "Re-entrant termination during cleanup must not re-run confirmation")
        XCTAssertEqual(probe.cleanupStarts, 1, "Re-entrant termination during cleanup must not spawn a duplicate cleanup task")
        XCTAssertTrue(probe.replies.isEmpty)

        // Finish cleanup and wait for the single termination reply.
        probe.finishCleanup()
        await probe.waitForReply()
        XCTAssertEqual(probe.replies, [true], "Cleanup completion must send exactly one termination reply")
        XCTAssertEqual(probe.cleanupStarts, 1)
        XCTAssertEqual(probe.confirmationChecks, 1)

        // Once readyToTerminate, a follow-up check returns .terminateNow immediately.
        let thirdReply = withExtendedLifetime(owner) {
            app.applicationShouldTerminate(NSApplication.shared)
        }
        XCTAssertEqual(thirdReply, .terminateNow)
        XCTAssertEqual(probe.confirmationChecks, 1)
        XCTAssertEqual(probe.replies, [true])
    }

    func testWindowRestorationDuringCancelledQuitStillOpensInitialWorkspace() {
        let hub = LocalOutputHarness()
        let app = AppDelegate()
        app.workspaceWindows = makeWorkspaceWindows(outputs: hub.outputs)
        defer { for window in app.workspaceWindows.windows.values { window.close() } }

        app.beginLaunchBarrierForTests(launched: true)
        XCTAssertTrue(app.workspaceWindows.windows.isEmpty, "Initial workspace must wait until window restoration completes")

        let owner = NSObject()
        var postedDuringConfirmation = false
        ApplicationTerminationCoordinator.shared.register(owner: owner) {
            NotificationCenter.default.post(name: NSApplication.didFinishRestoringWindowsNotification, object: NSApp)
            postedDuringConfirmation = true
            XCTAssertTrue(app.workspaceWindows.windows.isEmpty,
                "Window restoration finishing during Quit confirmation must wait until confirmation resolves")
            return false
        }

        let reply = withExtendedLifetime(owner) {
            app.applicationShouldTerminate(NSApplication.shared)
        }
        XCTAssertEqual(reply, .terminateCancel)
        XCTAssertTrue(postedDuringConfirmation)
        XCTAssertFalse(app.workspaceWindows.windows.isEmpty,
            "Cancelling Quit after restoration completed during confirmation must open the initial workspace")
    }

    func testSecurityScopedAccessReleasesExactlyOnceAndRespectsFailedStart() {
        let url = URL(fileURLWithPath: "/tmp/security-scoped-raii-test")
        let counts = SecurityScopedAccessCounter()

        // Explicit release + repeated release + deinit must stop at most once.
        do {
            let access = SecurityScopedAccess(
                url: url,
                startAccess: { _ in counts.recordStart(); return true },
                stopAccess: { _ in counts.recordStop() }
            )
            XCTAssertTrue(access.didStartAccess)
            XCTAssertEqual(counts.starts, 1)
            XCTAssertEqual(counts.stops, 0)
            access.release()
            access.release()
            XCTAssertEqual(counts.stops, 1)
        }
        XCTAssertEqual(counts.stops, 1, "deinit must not double-stop an already released lease")

        // Automatic RAII release on deinit when release() was not called explicitly.
        do {
            let access = SecurityScopedAccess(
                url: url,
                startAccess: { _ in counts.recordStart(); return true },
                stopAccess: { _ in counts.recordStop() }
            )
            XCTAssertTrue(access.didStartAccess)
            XCTAssertEqual(counts.stops, 1)
        }
        XCTAssertEqual(counts.stops, 2, "deinit must release an active security-scoped lease")

        // Failed start must never invoke stopAccess on release or deinit.
        do {
            let access = SecurityScopedAccess(
                url: url,
                startAccess: { _ in counts.recordStart(); return false },
                stopAccess: { _ in counts.recordStop() }
            )
            XCTAssertFalse(access.didStartAccess)
            access.release()
        }
        XCTAssertEqual(counts.starts, 3)
        XCTAssertEqual(counts.stops, 2)
    }

    func testSavedWindowFocusRestoresFieldEditorAndDropsDeallocatedResponder() throws {
        let window = NSWindow(
            contentRect: .init(x: -10000, y: -10000, width: 420, height: 220),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let container = NSView(frame: .init(x: 0, y: 0, width: 420, height: 220))
        let field = NSTextField(string: "Hello Workspace")
        field.frame = .init(x: 20, y: 120, width: 200, height: 24)
        let otherField = NSTextField(string: "Other")
        otherField.frame = .init(x: 20, y: 70, width: 200, height: 24)
        container.addSubview(field)
        container.addSubview(otherField)
        window.contentView = container
        window.orderBack(nil)

        // Capture field editor with a custom selection range and restore it.
        field.selectText(nil)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        let expectedRange = NSRange(location: 6, length: 4)
        editor.selectedRange = expectedRange
        var saved = try XCTUnwrap(SavedWindowFocus.capture(in: window, within: container))
        XCTAssertTrue(window.makeFirstResponder(otherField))
        XCTAssertTrue(saved.restore(in: window, requireVisibleInWindow: true))
        XCTAssertEqual((field.currentEditor() as? NSTextView)?.selectedRange(), expectedRange)

        // Hidden field falls back to clearing focus when requireVisibleInWindow is true.
        field.isHidden = true
        XCTAssertFalse(saved.restore(in: window, requireVisibleInWindow: true))
        XCTAssertTrue(saved.isEmpty)

        // Weak responder reference must restore live views and not retain removed ones.
        var weakSaved = SavedWindowFocus.none
        autoreleasepool {
            let transient = FocusableResponderView(frame: .init(x: 20, y: 20, width: 120, height: 24))
            container.addSubview(transient)
            XCTAssertTrue(window.makeFirstResponder(transient))
            weakSaved = SavedWindowFocus.capture(in: window, within: container) ?? .none
            XCTAssertTrue(weakSaved.responder === transient)
            XCTAssertTrue(window.makeFirstResponder(otherField))
            XCTAssertTrue(weakSaved.restore(in: window, requireVisibleInWindow: true))
            XCTAssertTrue(window.firstResponder === transient)
            XCTAssertTrue(window.makeFirstResponder(nil))
            transient.removeFromSuperview()
        }
        XCTAssertNil(weakSaved.responder, "SavedWindowFocus must hold responders weakly")
        XCTAssertFalse(weakSaved.restore(in: window))
        XCTAssertTrue(weakSaved.isEmpty)
    }

    func testWorkspaceSidebarSelectionEnforcesSingleSectionAndPassiveRemovalReconciliation() {
        let firstURL = URL(fileURLWithPath: "/tmp/first.txt").standardizedFileURL
        let secondURL = URL(fileURLWithPath: "/tmp/second.txt").standardizedFileURL
        let firstID = UUID()
        let secondID = UUID()

        let library = WorkspaceSidebarSelection.from(
            SidebarSelectionChange(primary: .library(firstURL), libraryURLs: [firstURL, secondURL], playlistEntryIDs: [firstID])
        )
        XCTAssertEqual(library.primary, .library(firstURL))
        XCTAssertEqual(library.libraryURLs, [firstURL, secondURL])
        XCTAssertTrue(library.playlistEntryIDs.isEmpty)
        XCTAssertTrue(library.isMultiSelection)

        // Passive removal of primary retains surviving highlight with primary == nil.
        let libraryAfterPrimaryRemoved = library.reconciledLibrary(availableURLs: [secondURL])
        XCTAssertEqual(libraryAfterPrimaryRemoved, .library(primary: nil, urls: [secondURL]))
        XCTAssertNil(libraryAfterPrimaryRemoved.primary)
        XCTAssertEqual(libraryAfterPrimaryRemoved.reconciledLibrary(availableURLs: []), .none)

        let playlist = WorkspaceSidebarSelection.from(
            SidebarSelectionChange(primary: .playlist(firstID), libraryURLs: [firstURL], playlistEntryIDs: [firstID, secondID])
        )
        XCTAssertEqual(playlist.primary, .playlist(firstID))
        XCTAssertTrue(playlist.libraryURLs.isEmpty)
        XCTAssertEqual(playlist.playlistEntryIDs, [firstID, secondID])
        let playlistAfterPrimaryRemoved = playlist.reconciledPlaylist(orderedAvailableIDs: [secondID])
        XCTAssertEqual(playlistAfterPrimaryRemoved, .playlist(primary: nil, entryIDs: [secondID]))
        XCTAssertEqual(playlistAfterPrimaryRemoved.reconciledPlaylist(orderedAvailableIDs: []), .none)

        let window = WorkspaceSidebarSelection.from(SidebarSelectionChange(primary: .window(99)))
        XCTAssertEqual(window, .window(99))
        XCTAssertTrue(window.libraryURLs.isEmpty)
        XCTAssertTrue(window.playlistEntryIDs.isEmpty)
    }

    func testToolbarSlidesRoutesValidationAndActionThroughSharedControlPlane() throws {
        let suite = "ToolbarControlPlane." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let hub = LocalOutputHarness()
        let windows = makeWorkspaceWindows(outputs: hub.outputs)
        let homeID = hub.session.outputSourceID
        _ = try XCTUnwrap(windows.open(homeID))
        defer {
            for openWindow in windows.windows.values { openWindow.close() }
            hub.outputs.stopAllOutputs()
        }

        let controls = try XCTUnwrap(windows.controllers[homeID])
        XCTAssertTrue(windows.controlPlane === controls.commands.controlPlane,
                      "OutputWorkspaceWindows and OutputWorkspaceCommands must share one WorkspaceControlPlane")

        let controlPlane = try XCTUnwrap(controls.commands.controlPlane)
        let toolbarController = PresentationToolbarController(
            session: hub.session,
            updates: AppUpdateViewModel(driver: WorkspaceUpdateDriver()),
            thumbnailDefaults: defaults,
            searchLibrary: {},
            manageOutputs: {},
            controlPlane: controlPlane
        )
        defer { toolbarController.retire() }
        XCTAssertTrue(toolbarController.quickControls.controlPlane === controlPlane)

        let slidesItem = try XCTUnwrap(toolbarController.toolbar(
            toolbarController.toolbar,
            itemForItemIdentifier: PresentationToolbarController.slidesID,
            willBeInsertedIntoToolbar: true
        ))
        let action = try XCTUnwrap(slidesItem.action)

        // Empty Current disables Show Slides and prevents execution via controlPlane preflight.
        XCTAssertEqual(controlPlane.preflight(.toggleSlides(workspaceID: homeID)), .emptyCurrent)
        XCTAssertFalse(toolbarController.validateToolbarItem(slidesItem))
        _ = NSApp.sendAction(action, to: slidesItem.target, from: slidesItem)
        XCTAssertFalse(hub.session.isPresenting)
        XCTAssertEqual(hub.outputs.program(homeID).flow.detailPaneDisclosure.current, .collapsed)

        // Loaded Current enables Show Slides and toggles live presentation directly via controlPlane.
        hub.load("Verse\nToolbar control plane")
        XCTAssertNil(controlPlane.preflight(.toggleSlides(workspaceID: homeID)))
        XCTAssertTrue(toolbarController.validateToolbarItem(slidesItem))
        _ = NSApp.sendAction(action, to: slidesItem.target, from: slidesItem)
        XCTAssertTrue(hub.session.isPresenting)
        XCTAssertTrue(hub.session.areSlidesVisible)
        XCTAssertEqual(hub.outputs.program(homeID).flow.detailPaneDisclosure.current, .expanded)

        _ = NSApp.sendAction(action, to: slidesItem.target, from: slidesItem)
        XCTAssertTrue(hub.session.isPresenting)
        XCTAssertFalse(hub.session.areSlidesVisible)
        XCTAssertEqual(hub.outputs.program(homeID).flow.detailPaneDisclosure.current, .expanded)
    }

    func testEscapeCancelOperationRoutesThroughControlPlaneAndHidesSlides() throws {
        let hub = LocalOutputHarness()
        let windows = makeWorkspaceWindows(outputs: hub.outputs)
        let homeID = hub.session.outputSourceID
        let host = try XCTUnwrap(windows.open(homeID))
        let window = try XCTUnwrap(host.window as? OutputWorkspaceWindow)
        defer {
            for openWindow in windows.windows.values { openWindow.close() }
            hub.outputs.stopAllOutputs()
        }

        XCTAssertTrue(window.controlPlane === windows.controlPlane,
                      "Attaching workspace controls must wire the shared WorkspaceControlPlane onto OutputWorkspaceWindow")

        hub.load("Verse\nEscape hides through control plane")
        XCTAssertTrue(windows.controlPlane.execute(.show(workspaceID: homeID)).isExecuted)
        XCTAssertTrue(hub.session.isPresenting)
        XCTAssertTrue(hub.session.areSlidesVisible)

        window.cancelOperation(nil)
        XCTAssertTrue(hub.session.isPresenting, "Escape hides slides without stopping the output")
        XCTAssertFalse(hub.session.areSlidesVisible)
        XCTAssertEqual(windows.controlPlane.workspaceSnapshot(workspace: homeID)?.programPhase, .presenting(.hidden))

        // Repeating Escape while slides are already hidden is a no-op.
        let hiddenClock = hub.session.outputActionClock.current
        window.cancelOperation(nil)
        XCTAssertEqual(hub.session.outputActionClock.current, hiddenClock)
        XCTAssertFalse(hub.session.areSlidesVisible)

        // Closing the controls window clears both workspaceSession and controlPlane.
        window.close()
        XCTAssertNil(window.workspaceSession)
        XCTAssertNil(window.controlPlane)

        // Standalone OutputWorkspaceWindow without an attached controlPlane still falls back cleanly.
        XCTAssertTrue(windows.controlPlane.execute(.show(workspaceID: homeID)).isExecuted)
        XCTAssertTrue(hub.session.areSlidesVisible)
        let standalone = OutputWorkspaceWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        standalone.isReleasedWhenClosed = false
        defer { standalone.close() }
        standalone.workspaceSession = hub.session
        standalone.cancelOperation(nil)
        XCTAssertTrue(hub.session.isPresenting)
        XCTAssertFalse(hub.session.areSlidesVisible)

        // PresentationWindow Escape hides visible slides and is a no-op once hidden.
        XCTAssertTrue(windows.controlPlane.execute(.show(workspaceID: homeID)).isExecuted)
        XCTAssertTrue(hub.session.areSlidesVisible)
        let presentationWindow = PresentationWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        presentationWindow.isReleasedWhenClosed = false
        defer { presentationWindow.close() }
        presentationWindow.outputCoordinator = hub.outputs
        presentationWindow.outputDestinationID = hub.nativeRow
        presentationWindow.cancelOperation(nil)
        XCTAssertTrue(hub.session.isPresenting)
        XCTAssertFalse(hub.session.areSlidesVisible)
        let presentationHiddenClock = hub.session.outputActionClock.current
        presentationWindow.cancelOperation(nil)
        XCTAssertEqual(hub.session.outputActionClock.current, presentationHiddenClock,
                       "Repeated Escape on PresentationWindow while already hidden must be a no-op")
        XCTAssertFalse(hub.session.areSlidesVisible)
    }

    private func setFittingFrame(_ window: NSWindow, contentSize: NSSize, topLeftOffset: NSPoint) throws {
        let visible = try XCTUnwrap(window.screen).visibleFrame
        let minimum = window.frameRect(forContentRect: .init(origin: .zero, size: window.contentMinSize)).size
        var frame = window.frameRect(forContentRect: .init(origin: .zero, size: contentSize))
        // AppKit constrains saved frames when reopening on a smaller display.
        // Keep the fixture within that display, respecting the app's minimum size.
        frame.size.width = max(minimum.width, min(frame.width, visible.width))
        frame.size.height = max(minimum.height, min(frame.height, visible.height))
        frame.origin = .init(
            x: visible.minX + min(topLeftOffset.x, max(0, visible.width - frame.width)),
            y: visible.maxY - frame.height - min(topLeftOffset.y, max(0, visible.height - frame.height)))
        window.setFrame(frame, display: false)
    }
}

@MainActor
private final class RecordingCloseDecision: OutputWorkspaceCloseConfirming {
    var allowsClose = true
    var checks = 0
    var closes = 0
    func confirmClose() -> Bool { checks += 1; return allowsClose }
    func controlsWillClose() { closes += 1 }
}

@MainActor private final class LifecycleFocus { var window: NSWindow? }

@MainActor
private final class TerminationCleanupProbe {
    var confirmationChecks = 0
    var cleanupStarts = 0
    var replies: [Bool] = []
    private var cleanupStarted: CheckedContinuation<Void, Never>?
    private var releaseCleanup: CheckedContinuation<Void, Never>?
    private var replied: CheckedContinuation<Void, Never>?

    func runCleanup() async {
        cleanupStarts += 1
        cleanupStarted?.resume()
        cleanupStarted = nil
        await withCheckedContinuation { continuation in
            releaseCleanup = continuation
        }
    }

    func waitUntilCleanupStarts() async {
        guard cleanupStarts == 0 else { return }
        await withCheckedContinuation { continuation in
            cleanupStarted = continuation
        }
    }

    func finishCleanup() {
        releaseCleanup?.resume()
        releaseCleanup = nil
    }

    func recordReply(_ shouldTerminate: Bool) {
        replies.append(shouldTerminate)
        replied?.resume()
        replied = nil
    }

    func waitForReply() async {
        guard replies.isEmpty else { return }
        await withCheckedContinuation { continuation in
            replied = continuation
        }
    }
}

private final class SecurityScopedAccessCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _starts = 0
    private var _stops = 0

    var starts: Int { lock.withLock { _starts } }
    var stops: Int { lock.withLock { _stops } }

    func recordStart() { lock.withLock { _starts += 1 } }
    func recordStop() { lock.withLock { _stops += 1 } }
}

@MainActor
private final class FocusableResponderView: NSView {
    override var acceptsFirstResponder: Bool { true }
}
