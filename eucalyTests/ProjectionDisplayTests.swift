import AppKit
import SwiftUI
import XCTest
@testable import eucaly

@MainActor
final class ProjectionDisplayTests: XCTestCase {
    private let leftID = "11111111-1111-1111-1111-111111111111"
    private let rightID = "22222222-2222-2222-2222-222222222222"
    private let thirdID = "33333333-3333-3333-3333-333333333333"

    private func monitor(_ id: UInt32, _ identity: String?, builtIn: Bool = false, mirrored: Bool = false) -> ProjectionMonitor {
        ProjectionMonitor(id: id, identity: identity, name: "Same TV", frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                          isBuiltIn: builtIn, isMirrored: mirrored)
    }

    private func defaults() throws -> (UserDefaults, String) {
        let name = "eucaly.ProjectionDisplayTests.\(UUID().uuidString)"
        return (try XCTUnwrap(UserDefaults(suiteName: name)), name)
    }

    private func usableConnectedMonitors() throws -> [ProjectionMonitor] {
        try usableConnectedMonitors(from: ProjectionScreenResolver.currentMonitors())
    }

    private func usableConnectedMonitors(from inventory: [ProjectionMonitor]) throws -> [ProjectionMonitor] {
        let manager = ProjectionDisplayManager(displays: { inventory })
        let usable = inventory.filter {
            manager.problem(for: $0.target) == nil && ProjectionScreenResolver.screen(for: $0) != nil
        }
        guard !usable.isEmpty else {
            throw XCTSkip("Optional live-window check: no usable display is available on this host. Synthetic monitor regressions still run.")
        }
        return usable
    }

    func testIdenticalNamesKeepNumbersAndNamesAcrossReorderNewIDsAndRelaunch() throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let inventory = MonitorInventory([monitor(10, leftID), monitor(11, rightID), monitor(12, thirdID)])
        let manager = ProjectionDisplayManager(defaults: defaults, displays: { inventory.displays })
        let targets = inventory.displays.map(\.target)
        XCTAssertEqual(targets.map { manager.number(for: $0) }, [1, 2, 3])
        XCTAssertTrue(manager.rename(targets[0], to: "Front Left TV"))
        XCTAssertTrue(manager.rename(targets[1], to: "Front Right TV"))
        XCTAssertTrue(manager.rename(targets[2], to: "Lobby TV"))
        XCTAssertTrue(manager.select(targets[1]))
        inventory.displays = [monitor(90, thirdID), monitor(92, leftID), monitor(91, rightID)]
        manager.refresh()
        let restored = ProjectionDisplayManager(defaults: defaults, displays: { inventory.displays })
        XCTAssertEqual(restored.displays.map(\.identity), [leftID, rightID, thirdID])
        XCTAssertEqual(targets.map { restored.label(for: $0) }, ["1 · Front Left TV", "2 · Front Right TV", "3 · Lobby TV"])
        XCTAssertEqual(restored.target, targets[1])
        XCTAssertEqual(restored.resolvedMonitor()?.id, 91)
    }

    func testMonitorTargetIdentityKindParsesAllFormatsAndPreservesCodableWireFormat() throws {
        let uuid = try XCTUnwrap(UUID(uuidString: leftID))
        let durable = ProjectionMonitorTarget(identity: leftID, name: "Durable TV")
        let runtime = ProjectionMonitorTarget.runtime(42, name: "Runtime TV")
        let legacy = ProjectionMonitorTarget.legacy(7)
        let legacyInvalid = ProjectionMonitorTarget.legacyInvalid()
        let unreadable = ProjectionMonitorTarget.unreadable()

        XCTAssertEqual(durable.identityKind, .uuid(uuid))
        XCTAssertTrue(durable.identityKind.isDurable)
        XCTAssertEqual(runtime.identityKind, .runtime(42))
        XCTAssertFalse(runtime.identityKind.isDurable)
        XCTAssertEqual(legacy.identityKind, .legacy(7))
        XCTAssertFalse(legacy.identityKind.isDurable)
        XCTAssertEqual(legacyInvalid.identityKind, .legacyInvalid)
        XCTAssertEqual(unreadable.identityKind, .unreadable)
        XCTAssertEqual(ProjectionMonitorTarget(identity: "runtime:not-a-number", name: "Bad").identityKind, .unreadable)

        let data = try JSONEncoder().encode(durable)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertEqual(json, ["identity": leftID, "name": "Durable TV"])
        XCTAssertEqual(try JSONDecoder().decode(ProjectionMonitorTarget.self, from: data), durable)
    }

    func testMissingMonitorNeverResolvesReusedRuntimeIDOrSameModelName() {
        let inventory = MonitorInventory([monitor(10, leftID), monitor(11, rightID)])
        let manager = ProjectionDisplayManager(displays: { inventory.displays })
        let selected = inventory.displays[0].target
        XCTAssertTrue(manager.select(selected))
        inventory.displays = [monitor(10, rightID)]
        manager.refresh()
        XCTAssertEqual(manager.target, selected)
        XCTAssertNil(manager.resolvedMonitor())
        XCTAssertTrue(manager.selectionProblem?.contains("disconnected") == true)
        inventory.displays.append(monitor(99, leftID))
        manager.refresh()
        XCTAssertEqual(manager.resolvedMonitor()?.id, 99)
    }

    func testNumbersAreNeverReusedForNewMonitorsAfterDisconnection() {
        let inventory = MonitorInventory([monitor(10, leftID), monitor(11, rightID)])
        let manager = ProjectionDisplayManager(displays: { inventory.displays })
        inventory.displays = [monitor(20, thirdID)]
        manager.refresh()
        XCTAssertEqual(manager.number(for: inventory.displays[0].target), 3)
        XCTAssertEqual(manager.knownTargets.count, 3)
    }

    func testAmbiguousMirroredUnknownAndZeroSizedMonitorsCannotProject() {
        var zeroSized = monitor(14, thirdID)
        zeroSized = ProjectionMonitor(id: zeroSized.id, identity: zeroSized.identity, name: zeroSized.name, frame: .zero)
        let inventory = [monitor(10, leftID), monitor(11, leftID), monitor(12, rightID, mirrored: true),
                         monitor(13, nil), zeroSized]
        let manager = ProjectionDisplayManager(displays: { inventory })
        for display in inventory {
            XCTAssertNotNil(manager.problem(for: display.target))
            XCTAssertFalse(manager.select(display.target))
            XCTAssertFalse(manager.canIdentify(display.target))
        }
        XCTAssertFalse(manager.canRename(inventory[0].target))
        XCTAssertFalse(manager.canRename(inventory[3].target))
        XCTAssertNil(manager.resolvedMonitor())
    }

    func testUnassignedProjectionNeverChoosesAConnectedMonitorIncludingAfterInventoryChanges() {
        let inventory = MonitorInventory([monitor(1, thirdID, builtIn: true), monitor(10, leftID), monitor(11, rightID)])
        let manager = ProjectionDisplayManager(displays: { inventory.displays })
        XCTAssertNil(manager.target)
        XCTAssertNil(manager.resolvedMonitor())
        XCTAssertEqual(manager.selectionLabel, "None")
        XCTAssertTrue(manager.selectionProblem?.contains("Choose a projection monitor") == true)
        inventory.displays.reverse()
        manager.refresh()
        XCTAssertNil(manager.target)
        XCTAssertNil(manager.resolvedMonitor())
        XCTAssertTrue(manager.select(inventory.displays[0].target))
        XCTAssertEqual(manager.resolvedMonitor()?.identity, rightID)
    }

    func testBuiltInMonitorRequiresExplicitSelectionEvenWhenItIsTheOnlyUsableMonitor() {
        let builtIn = monitor(1, rightID, builtIn: true)
        let manager = ProjectionDisplayManager(displays: {
            [self.monitor(10, self.leftID, mirrored: true), builtIn]
        })
        XCTAssertNil(manager.resolvedMonitor())
        XCTAssertTrue(manager.select(builtIn.target))
        XCTAssertEqual(manager.resolvedMonitor()?.identity, rightID)
    }

    func testLegacySelectionMigratesOnceToUUID() throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(10, forKey: "projectionScreenDisplayID")
        let inventory = MonitorInventory([monitor(10, leftID), monitor(11, rightID)])
        let manager = ProjectionDisplayManager(defaults: defaults, displays: { inventory.displays })
        XCTAssertEqual(manager.target?.identity, leftID)
        inventory.displays = [monitor(10, rightID), monitor(99, leftID)]
        let restored = ProjectionDisplayManager(defaults: defaults, displays: { inventory.displays })
        XCTAssertEqual(restored.resolvedMonitor()?.id, 99)
    }

    func testPreviousAutoPreferencesRequireAnExplicitMonitorAndPersistTheChoice() throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let inventory = [monitor(10, leftID), monitor(11, rightID)]
        for useSavedNull in [false, true] {
            defaults.removeObject(forKey: ProjectionDisplayManager.assignmentKey)
            defaults.set(useSavedNull ? 10 : 0, forKey: "projectionScreenDisplayID")
            if useSavedNull {
                // The previous UUID-based Auto preference overrides any stale numeric selection.
                defaults.set(Data("null".utf8), forKey: ProjectionDisplayManager.assignmentKey)
            }
            let manager = ProjectionDisplayManager(defaults: defaults, displays: { inventory })
            let restored = ProjectionDisplayManager(defaults: defaults, displays: { inventory })
            XCTAssertNil(manager.target)
            XCTAssertNil(restored.target)
            XCTAssertNil(restored.resolvedMonitor())
            XCTAssertTrue(restored.select(inventory[1].target))
            let selected = ProjectionDisplayManager(defaults: defaults, displays: { inventory })
            XCTAssertEqual(selected.target, inventory[1].target)
            XCTAssertEqual(selected.resolvedMonitor(), inventory[1])
        }
    }

    func testMissingLegacyAndUnreadableAssignmentsRequireExplicitChoice() throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(999, forKey: "projectionScreenDisplayID")
        let inventory = [monitor(10, leftID)]
        let missing = ProjectionDisplayManager(defaults: defaults, displays: { inventory })
        XCTAssertNotNil(missing.target)
        XCTAssertNil(missing.resolvedMonitor())
        defaults.set(Data("broken".utf8), forKey: ProjectionDisplayManager.assignmentKey)
        let unreadable = ProjectionDisplayManager(defaults: defaults, displays: { inventory })
        XCTAssertNotNil(unreadable.target)
        XCTAssertNil(unreadable.resolvedMonitor())
        XCTAssertTrue(unreadable.select(inventory[0].target))
        XCTAssertEqual(unreadable.resolvedMonitor(), inventory[0])
    }

    func testMalformedLegacyAssignmentsNeverSilentlyChooseAMonitor() throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let inventory = [monitor(10, leftID)]
        let values: [Any] = [-1, Int.max, "broken", true, 10.5]
        for value in values {
            defaults.removeObject(forKey: ProjectionDisplayManager.assignmentKey)
            defaults.set(value, forKey: "projectionScreenDisplayID")
            let manager = ProjectionDisplayManager(defaults: defaults, displays: { inventory })
            XCTAssertNotNil(manager.target)
            XCTAssertNil(manager.resolvedMonitor())
        }
    }

    func testDisconnectedNamesRemainEditableAndDoNotChangeAssignment() {
        let inventory = MonitorInventory([monitor(10, leftID)])
        let target = inventory.displays[0].target
        let manager = ProjectionDisplayManager(displays: { inventory.displays })
        XCTAssertTrue(manager.select(target))
        inventory.displays = []
        manager.refresh()
        XCTAssertTrue(manager.canRename(target))
        XCTAssertTrue(manager.rename(target, to: " Main Projector "))
        XCTAssertEqual(manager.label(for: target), "1 · Main Projector")
        XCTAssertEqual(manager.target, target)
        XCTAssertFalse(manager.canIdentify(target))
        XCTAssertTrue(manager.rename(target, to: ""))
        XCTAssertEqual(manager.label(for: target), "1 · Same TV")
    }

    func testNameValidationRejectsControlsAndOverlongNames() {
        XCTAssertEqual(ProjectionDisplayManager.normalizedName("  Front Left TV  "), "Front Left TV")
        XCTAssertEqual(ProjectionDisplayManager.normalizedName(""), "")
        XCTAssertNotNil(ProjectionDisplayManager.normalizedName(String(repeating: "界", count: 40)))
        XCTAssertNil(ProjectionDisplayManager.normalizedName(String(repeating: "a", count: 41)))
        XCTAssertNil(ProjectionDisplayManager.normalizedName("Front\nLeft"))
        XCTAssertNil(ProjectionDisplayManager.normalizedName("Front\tLeft"))
    }

    func testSelectionAndIdentifyAreLockedDuringProjectionButNamingIsAvailable() {
        let inventory = [monitor(10, leftID), monitor(11, rightID)]
        let manager = ProjectionDisplayManager(displays: { inventory })
        XCTAssertTrue(manager.select(inventory[0].target))
        XCTAssertTrue(manager.canIdentify(inventory[0].target), "Selecting an idle monitor still permits Identify.")
        let owner = UUID()
        manager.lock(inventory[0].target, owner: owner)
        XCTAssertTrue(manager.isLocked)
        XCTAssertFalse(manager.select(inventory[1].target))
        XCTAssertFalse(manager.select(inventory[0].target))
        XCTAssertFalse(manager.canIdentify(inventory[0].target))
        XCTAssertTrue(manager.canIdentify(inventory[1].target))
        XCTAssertTrue(manager.rename(inventory[0].target, to: "Live Projector"))
        XCTAssertEqual(manager.target, inventory[0].target)
        manager.unlock(owner: owner)
        XCTAssertTrue(manager.select(inventory[1].target))
    }

    func testSelectionAndRenameRecheckInventoryBeforeNotificationArrives() {
        let inventory = MonitorInventory([monitor(10, leftID), monitor(11, rightID)])
        let manager = ProjectionDisplayManager(displays: { inventory.displays })
        let old = inventory.displays[0].target
        inventory.displays = [monitor(10, rightID)]
        XCTAssertFalse(manager.select(old))
        inventory.displays = [monitor(10, leftID), monitor(11, leftID)]
        XCTAssertFalse(manager.rename(old, to: "Wrong TV"))
    }

    func testUnassignedAndMissingMonitorsBlockSlidesAndBackgroundWithoutPublishingShowOrMutatingCurrent() {
        for disconnectSelectedMonitor in [false, true] {
            let inventory = MonitorInventory([monitor(10, leftID), monitor(11, rightID)])
            let manager = ProjectionDisplayManager(displays: { inventory.displays })
            if disconnectSelectedMonitor {
                XCTAssertTrue(manager.select(inventory.displays[0].target))
                inventory.displays.removeFirst()
            }
            let session = PresentationSession(projectionDisplays: manager)
            let slides = LyricsParser.parseDocument("Verse\nKeep Current").slides
            session.setSlides(slides)
            let background = URL(fileURLWithPath: "/tmp/eucaly-projection-display-test.jpg")
            session.setBackgroundVisual(background)
            let plane = session.outputCoordinator.makeControlPlane()
            _ = plane.execute(.show(workspaceID: session.outputSourceID))
            _ = plane.execute(.toggleBackgroundVisual(workspaceID: session.outputSourceID))
            XCTAssertFalse(session.isPresenting)
            XCTAssertFalse(manager.isLocked)
            XCTAssertNil(session.outputCoordinator.audienceIdentity.0)
            XCTAssertNotNil(session.projectionDisplayIssue)
            XCTAssertEqual(session.slides.map(\.id), slides.map(\.id))
            XCTAssertEqual(session.backgroundVisualURL, background)
            XCTAssertNil(session.outputCoordinator.ownership.source)
        }
    }

    func testActiveProjectionStopsWhenSelectedMonitorDisappearsEvenWithAnotherAvailable() throws {
        let actual = try usableConnectedMonitors()[0]
        let inventory = MonitorInventory([actual])
        let manager = ProjectionDisplayManager(displays: { inventory.displays })
        XCTAssertTrue(manager.select(actual.target))
        let session = PresentationSession(projectionDisplays: manager)
        defer { _ = session.outputCoordinator.makeControlPlane().execute(.stop(workspaceID: session.outputSourceID)) }
        _ = session.outputCoordinator.presentLocal(session)
        XCTAssertTrue(session.isPresenting)
        XCTAssertEqual(session.activePresentationTarget, actual.target)
        inventory.displays = [monitor(actual.id, leftID)]
        manager.refresh()
        XCTAssertFalse(session.isPresenting)
        XCTAssertNil(session.outputCoordinator.audienceIdentity.0)
        XCTAssertNotNil(session.projectionDisplayIssue)
        XCTAssertEqual(manager.target, actual.target, "Keep the assignment; never switch to another available monitor.")
        inventory.displays = [actual]
        manager.refresh()
        XCTAssertFalse(session.isPresenting, "Reconnect needs an explicit show action.")
        _ = session.outputCoordinator.presentLocal(session)
        XCTAssertTrue(session.isPresenting)
        XCTAssertNil(session.projectionDisplayIssue)
    }

    func testActiveExplicitProjectionStopsOnMirroringAndKeepsNamedAssignment() throws {
        let actual = try usableConnectedMonitors()[0]
        let inventory = MonitorInventory([actual])
        let manager = ProjectionDisplayManager(displays: { inventory.displays })
        XCTAssertTrue(manager.select(actual.target))
        XCTAssertTrue(manager.rename(actual.target, to: "Main Projector"))
        let session = PresentationSession(projectionDisplays: manager)
        defer { _ = session.outputCoordinator.makeControlPlane().execute(.stop(workspaceID: session.outputSourceID)) }
        _ = session.outputCoordinator.presentLocal(session)
        XCTAssertTrue(session.isPresenting)
        inventory.displays[0].isMirrored = true
        manager.refresh()
        XCTAssertFalse(session.isPresenting)
        XCTAssertEqual(manager.target, actual.target)
        XCTAssertTrue(manager.selectionProblem?.contains("mirrored") == true)
        XCTAssertEqual(manager.nickname(for: actual.target), "Main Projector")
    }

    func testScreenResolverUsesIdentityRatherThanRuntimeID() throws {
        let actual = try usableConnectedMonitors()[0]
        let changedID = ProjectionMonitor(id: actual.id &+ 100, identity: actual.identity, name: actual.name, frame: actual.frame)
        XCTAssertEqual(ProjectionScreenResolver.screen(for: changedID)?.displayIdentity, actual.identity)
        let reusedID = monitor(actual.id, leftID)
        XCTAssertNil(ProjectionScreenResolver.screen(for: reusedID))
    }

    func testIdentifyOverlayUsesEachMonitorsGlobalFrame() throws {
        let monitors = try usableConnectedMonitors()
        let identifier = ProjectionMonitorIdentifier()
        defer { identifier.close() }
        for (index, monitor) in monitors.enumerated() {
            identifier.show(monitor, number: index + 1, name: monitor.name)
            let window = try XCTUnwrap(identifier.window)
            XCTAssertEqual(window.frame, monitor.frame, "Identify must use the global frame for \(monitor.name).")
            XCTAssertEqual(window.screen?.displayIdentity, monitor.identity)
            XCTAssertEqual(window.contentView?.bounds, CGRect(origin: .zero, size: monitor.frame.size))
            XCTAssertTrue(window.isVisible)
            XCTAssertFalse(window.isKeyWindow, "Identify must not steal keyboard focus.")
            let root = try XCTUnwrap(window.contentView)
            root.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
            root.cacheDisplay(in: root.bounds, to: bitmap)
            let image = NSImage(size: root.bounds.size)
            image.addRepresentation(bitmap)
            let attachment = XCTAttachment(image: image)
            attachment.name = "Identify — \(monitor.name)"
            attachment.lifetime = .keepAlways
            add(attachment)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: "/private/tmp/eucaly-identify-\(monitor.id).png"))
        }
    }

    func testProjectionStartsWithinSelectedMonitorsGlobalFrame() throws {
        let monitors = try usableConnectedMonitors()
        let manager = ProjectionDisplayManager(displays: { monitors })
        let session = PresentationSession(projectionDisplays: manager)
        let plane = session.outputCoordinator.makeControlPlane()
        defer { _ = plane.execute(.stop(workspaceID: session.outputSourceID)) }
        for monitor in monitors {
            XCTAssertTrue(manager.select(monitor.target))
            _ = session.outputCoordinator.presentLocal(session)
            let windowID = try XCTUnwrap(session.outputCoordinator.audienceIdentity.0)
            let window = try XCTUnwrap(NSApplication.shared.windows.first { $0.windowNumber == Int(windowID) })
            XCTAssertEqual(window.frame, monitor.frame)
            XCTAssertEqual(window.screen?.displayIdentity, monitor.identity)
            _ = plane.execute(.stop(workspaceID: session.outputSourceID))
        }
    }

    func testConfidenceKeepsFullMonitorFrameAfterStandbyAndContentChanges() async throws {
        let monitors = try usableConnectedMonitors()
        for monitor in monitors {
            let manager = ProjectionDisplayManager(displays: { monitors })
            XCTAssertTrue(manager.select(monitor.target))
            let profiles = OutputProfileStore(monitor: monitor.target)
            profiles.edit { $0.destinations[0].profileID = OutputProfile.confidenceID }
            let driver = OutputWindowDestination()
            let outputs = OutputCoordinator(profiles: profiles, displays: manager, driverFactory: { driver })
            defer { outputs.stop() }
            let session = PresentationSession(projectionDisplays: manager, outputCoordinator: outputs)
            let operatorWindow = NSWindow(contentRect: CGRect(x: 30, y: 30, width: 400, height: 300),
                                          styleMask: .titled, backing: .buffered, defer: false)
            // This operator fixture checks focus, not window transforms.
            operatorWindow.animationBehavior = .none
            operatorWindow.isReleasedWhenClosed = false
            defer { operatorWindow.close() }
            operatorWindow.makeKeyAndOrderFront(nil)
            let keyWindowBeforeStandby = NSApplication.shared.keyWindow
            outputs.workspaceWindowReady(session)
            try await Task.sleep(for: .milliseconds(150))
            let windowID = try XCTUnwrap(driver.windowNumber)
            let window = try XCTUnwrap(NSApplication.shared.windows.first { $0.windowNumber == Int(windowID) })
            let content = try XCTUnwrap(window.contentView)
            func assertFullFrame(_ state: String) {
                content.layoutSubtreeIfNeeded()
                XCTAssertEqual(window.frame, monitor.frame, state)
                XCTAssertEqual(window.screen?.displayIdentity, monitor.identity, state)
                XCTAssertEqual(content.frame, CGRect(origin: .zero, size: monitor.frame.size), state)
                XCTAssertEqual(content.bounds, CGRect(origin: .zero, size: monitor.frame.size), state)
            }
            assertFullFrame("Standby")
            XCTAssertTrue(NSApplication.shared.keyWindow === keyWindowBeforeStandby,
                          "Automatic standby must preserve operator focus, including when another app is active")
            XCTAssertFalse(window.isMainWindow)
            XCTAssertNil(outputs.ownership.source)
            session.setSlides(LyricsParser.parseDocument("Verse 1\nCurrent words\n\nVerse 2\nUpcoming words").slides)
            _ = outputs.makeControlPlane().execute(.show(workspaceID: session.outputSourceID))
            try await Task.sleep(for: .milliseconds(150))
            assertFullFrame("Current and Next")
            session.hideSlides()
            try await Task.sleep(for: .milliseconds(150))
            assertFullFrame("Hidden clock")
            session.clearSlides()
            try await Task.sleep(for: .milliseconds(150))
            assertFullFrame("Cleared clock")
            XCTAssertTrue(driver.reposition(monitor: monitor))
            try await Task.sleep(for: .milliseconds(150))
            assertFullFrame("Same monitor reposition")
        }
    }

    func testProjectionStopShortcutWorksWithoutControlsAndReleasesAssignmentLock() throws {
        let actual = try usableConnectedMonitors()[0]
        let manager = ProjectionDisplayManager(displays: { [actual] })
        XCTAssertTrue(manager.select(actual.target))
        let session = PresentationSession(projectionDisplays: manager)
        defer { _ = session.outputCoordinator.makeControlPlane().execute(.stop(workspaceID: session.outputSourceID)) }
        _ = session.outputCoordinator.presentLocal(session)
        XCTAssertTrue(manager.isLocked)
        let windowID = try XCTUnwrap(session.outputCoordinator.audienceIdentity.0)
        let projection = try XCTUnwrap(NSApp.windows.first { $0.windowNumber == Int(windowID) } as? PresentationWindow)
        let stop = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
            timestamp: 0, windowNumber: projection.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertTrue(projection.performKeyEquivalent(with: stop))
        XCTAssertFalse(session.isPresenting)
        XCTAssertFalse(manager.isLocked)
        XCTAssertEqual(manager.target, actual.target)
        XCTAssertTrue(manager.select(actual.target))
    }

    func testMonitorSettingsRenderUnassignedAndSelectedWithThreeIdenticalNamedDisplaysInBothAppearances() throws {
        let inventory = [monitor(10, leftID), monitor(11, rightID), monitor(12, thirdID)]
        let manager = ProjectionDisplayManager(displays: { inventory })
        XCTAssertTrue(manager.rename(inventory[0].target, to: "Front Left TV"))
        XCTAssertTrue(manager.rename(inventory[1].target, to: "Front Right TV"))
        XCTAssertTrue(manager.rename(inventory[2].target, to: "Lobby TV"))
        let editor = OutputMonitorSettingsController(displays: manager)
        let root = editor.view
        let window = NSWindow(contentRect: CGRect(x: -8000, y: 0, width: 560, height: 450),
                              styleMask: .borderless, backing: .buffered, defer: false)
        // Offscreen monitor-editor layout does not exercise window transforms.
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        window.contentView = root
        defer { window.close() }
        window.orderFront(nil)
        let owner = UUID()
        defer { manager.unlock(owner: owner) }
        for state in ["unassigned", "selected", "projecting"] {
            if state == "selected" { XCTAssertTrue(manager.select(inventory[0].target)) }
            if state == "projecting" { manager.lock(inventory[0].target, owner: owner) }
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                window.appearance = NSAppearance(named: appearance)
                root.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                window.displayIfNeeded()
                XCTAssertEqual(root.bounds.size, CGSize(width: 560, height: 450))
                let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
                root.cacheDisplay(in: root.bounds, to: bitmap)
                let image = NSImage(size: root.bounds.size)
                image.addRepresentation(bitmap)
                let attachment = XCTAttachment(image: image)
                attachment.name = "Projection monitors — \(state) — \(appearance.rawValue)"
                attachment.lifetime = .keepAlways
                add(attachment)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: "/private/tmp/eucaly-monitors-\(state)-\(appearance.rawValue).png"))
            }
        }
    }

    func testWindowInitializationCoordinatesDoNotDoubleMonitorOffsets() {
        // Exercise the AppKit coordinate contract with right, left, above and
        // below layouts. This regression needs no actual screen or WindowServer.
        let screenFrames = [
            CGRect(x: 0, y: 0, width: 2560, height: 1440),
            CGRect(x: 2560, y: 0, width: 1920, height: 1080),
            CGRect(x: -1920, y: -120, width: 1920, height: 1080),
            CGRect(x: 180, y: 1440, width: 1920, height: 1080),
            CGRect(x: 180, y: -1080, width: 1920, height: 1080)
        ]
        for screenFrame in screenFrames {
            let contentRect = ProjectionScreenResolver.screenRelativeContentRect(for: screenFrame)
            let initializedGlobalFrame = contentRect.offsetBy(dx: screenFrame.minX, dy: screenFrame.minY)
            XCTAssertEqual(initializedGlobalFrame, screenFrame, "The window must stay on the selected screen.")
        }
    }

    func testUnlockDuringDisplayNotificationDoesNotReenterObservers() {
        let manager = ProjectionDisplayManager(displays: { [] })
        let owner = UUID()
        let target = ProjectionMonitorTarget(identity: leftID, name: "Live")
        var depth = 0
        var maxDepth = 0
        var calls = 0
        var lockedAtStart: [Bool] = []
        _ = manager.observe {
            calls += 1
            depth += 1
            maxDepth = max(maxDepth, depth)
            lockedAtStart.append(manager.isLocked)
            if calls == 1 {
                manager.unlock(owner: owner)
                XCTAssertEqual(calls, 1, "Unlock must not deliver observers before the current pass returns.")
            }
            depth -= 1
        }
        manager.lock(target, owner: owner)
        XCTAssertEqual(maxDepth, 1)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(lockedAtStart, [true, false])
        XCTAssertFalse(manager.isLocked)
    }

    func testSameMonitorPlacementDoesNotForceDisplayAndSkipsAnUnchangedFrame() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let selector = #selector(NSWindow.setFrame(_:display:))
        guard let current = class_getInstanceMethod(NSWindow.self, selector),
              let replacement = class_getInstanceMethod(NSWindow.self, #selector(NSWindow.eucalyTests_setFrame(_:display:))) else {
            return XCTFail("NSWindow setFrame(_:display:) is unavailable")
        }
        method_exchangeImplementations(current, replacement)
        defer { method_exchangeImplementations(current, replacement) }
        QuietPlacementSpy.flags.removeAll()
        let moved = window.frame.offsetBy(dx: 25, dy: 0)
        ProjectionWindowPlacement.move(window, to: moved)
        XCTAssertEqual(QuietPlacementSpy.flags, [false])
        XCTAssertEqual(window.frame, moved)
        QuietPlacementSpy.flags.removeAll()
        ProjectionWindowPlacement.move(window, to: moved)
        XCTAssertTrue(QuietPlacementSpy.flags.isEmpty)
    }

    func testSameIdentityInventoryChangesKeepTheOutputAndResolveFailuresCloseIt() {
        let assigned = monitor(10, leftID)
        let inventory = MonitorInventory([assigned])
        let manager = ProjectionDisplayManager(displays: { inventory.displays })
        XCTAssertTrue(manager.select(assigned.target))
        let driver = RecordingOutputDriver()
        let outputs = OutputCoordinator(profiles: OutputProfileStore(monitor: assigned.target), displays: manager, driverFactory: { driver })
        let session = PresentationSession(projectionDisplays: manager, outputCoordinator: outputs)
        defer { _ = outputs.makeControlPlane().execute(.stop(workspaceID: session.outputSourceID)) }
        session.setSlides(LyricsParser.parseDocument("Verse\nKeep").slides)
        _ = outputs.makeControlPlane().execute(.show(workspaceID: session.outputSourceID))
        XCTAssertTrue(session.isPresenting)
        XCTAssertEqual(driver.closes, 0)

        func refresh(_ displays: [ProjectionMonitor], staysOpen: Bool, file: StaticString = #filePath, line: UInt = #line) {
            inventory.displays = displays
            let closes = driver.closes
            let repositioned = driver.repositioned.count
            manager.refresh()
            XCTAssertEqual(session.isPresenting, staysOpen, file: file, line: line)
            if staysOpen {
                XCTAssertEqual(driver.closes, closes, file: file, line: line)
                XCTAssertGreaterThan(driver.repositioned.count, repositioned, file: file, line: line)
            } else {
                XCTAssertGreaterThan(driver.closes, closes, file: file, line: line)
            }
        }

        refresh([ProjectionMonitor(id: 80, identity: leftID, name: "Renamed", frame: assigned.frame, isBuiltIn: true)], staysOpen: true)
        refresh([ProjectionMonitor(id: assigned.id, identity: assigned.identity, name: assigned.name,
                                   frame: CGRect(x: 80, y: 0, width: 1280, height: 720)), monitor(11, rightID)], staysOpen: true)
        refresh([ProjectionMonitor(id: assigned.id, identity: assigned.identity, name: assigned.name, frame: .zero)], staysOpen: false)
    }

    func testDuplicateMirroredAndNonUUIDIdentitiesCloseBeforeRefreshReturns() {
        for replacement in [
            [monitor(10, leftID), monitor(11, leftID)],
            [monitor(10, leftID, mirrored: true)],
            [monitor(10, "not-a-uuid")],
            [monitor(10, nil)],
            [monitor(99, rightID)]
        ] {
            let assigned = monitor(10, leftID)
            let inventory = MonitorInventory([assigned])
            let manager = ProjectionDisplayManager(displays: { inventory.displays })
            XCTAssertTrue(manager.select(assigned.target))
            let driver = RecordingOutputDriver()
            let outputs = OutputCoordinator(profiles: OutputProfileStore(monitor: assigned.target), displays: manager, driverFactory: { driver })
            let session = PresentationSession(projectionDisplays: manager, outputCoordinator: outputs)
            defer { _ = outputs.makeControlPlane().execute(.stop(workspaceID: session.outputSourceID)) }
            _ = outputs.presentLocal(session)
            XCTAssertTrue(session.isPresenting)
            inventory.displays = replacement
            manager.refresh()
            XCTAssertFalse(session.isPresenting)
            XCTAssertGreaterThan(driver.closes, 0)
        }
    }

    func testLiveRepositionReturnsAMovedWindowToTheMonitorFrame() throws {
        let actual = try usableConnectedMonitors()[0]
        let manager = ProjectionDisplayManager(displays: { [actual] })
        XCTAssertTrue(manager.select(actual.target))
        let driver = OutputWindowDestination()
        let outputs = OutputCoordinator(profiles: OutputProfileStore(monitor: actual.target), displays: manager, driverFactory: { driver })
        let session = PresentationSession(projectionDisplays: manager, outputCoordinator: outputs)
        defer { _ = outputs.makeControlPlane().execute(.stop(workspaceID: session.outputSourceID)) }
        _ = outputs.presentLocal(session)
        let windowID = try XCTUnwrap(driver.windowNumber)
        let window = try XCTUnwrap(NSApp.windows.first { $0.windowNumber == Int(windowID) })
        window.setFrame(window.frame.offsetBy(dx: 30, dy: 0), display: false)
        XCTAssertNotEqual(window.frame, actual.frame)
        XCTAssertTrue(driver.reposition(monitor: actual))
        XCTAssertEqual(window.frame, actual.frame)
        let renamed = ProjectionMonitor(id: actual.id &+ 9, identity: actual.identity, name: "Renamed",
                                        frame: actual.frame, isBuiltIn: !actual.isBuiltIn)
        XCTAssertTrue(driver.reposition(monitor: renamed))
        XCTAssertEqual(window.frame, actual.frame)
    }

    func testUnavailableLiveDisplayChecksSkipRatherThanFail() {
        let unavailableInventories: [[ProjectionMonitor]] = [
            [],
            [monitor(10, nil)],
            [monitor(10, leftID, mirrored: true)],
            [monitor(10, leftID), monitor(11, leftID)]
        ]
        for inventory in unavailableInventories {
            XCTAssertThrowsError(try usableConnectedMonitors(from: inventory)) { error in
                XCTAssertTrue(error is XCTSkip, "An unavailable live display should skip this integration check, not fail CI.")
            }
        }
    }
}

private enum QuietPlacementSpy {
    static var flags: [Bool] = []
}

extension NSWindow {
    @objc(eucalyTests_setFrame:display:)
    func eucalyTests_setFrame(_ frameRect: NSRect, display flag: Bool) {
        QuietPlacementSpy.flags.append(flag)
        eucalyTests_setFrame(frameRect, display: flag)
    }
}

@MainActor
private final class RecordingOutputDriver: OutputDestinationDriving {
    let generation = UUID()
    var windowNumber: UInt32? = 7
    var closes = 0
    var repositioned: [ProjectionMonitor] = []
    func open(monitor: ProjectionMonitor, coordinator: OutputCoordinator, destinationID: UUID, activate: Bool) -> Bool { true }
    func reposition(monitor: ProjectionMonitor) -> Bool {
        repositioned.append(monitor)
        return true
    }
    func close() { closes += 1 }
}

@MainActor
private final class MonitorInventory {
    var displays: [ProjectionMonitor]
    init(_ displays: [ProjectionMonitor]) { self.displays = displays }
}
