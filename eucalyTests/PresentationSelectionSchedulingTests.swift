import AppKit
import Combine
import CoreGraphics
import XCTest
@testable import eucaly

@MainActor
final class PresentationSelectionSchedulingTests: XCTestCase {
    func testDirectionalNavigationPublishesAfterTheInputCallbackReturns() async {
        let session = PresentationSession()
        let slides = makeSlides()
        session.setSlides(slides)
        session.setCurrentThumbnailColumnCount(2)
        var isHandlingInput = true
        var publishedDuringInput = false
        let observation = session.$currentSlideID.dropFirst().sink { _ in
            publishedDuringInput = publishedDuringInput || isHandlingInput
        }

        session.moveSelection(direction: .nextRow)
        XCTAssertFalse(publishedDuringInput)
        XCTAssertEqual(session.currentSlideID, slides[0].id)
        isHandlingInput = false
        await drainMainQueue()

        XCTAssertEqual(session.currentSlideID, slides[2].id)
        withExtendedLifetime(observation) {}
    }

    func testRepeatedNavigationUsesTheLatestSelectionInOrder() async {
        let session = PresentationSession()
        let slides = makeSlides()
        session.setSlides(slides)
        session.moveSelection(direction: .nextItem)
        session.moveSelection(direction: .nextItem)
        session.moveSelection(direction: .previousItem)
        await drainMainQueue()
        XCTAssertEqual(session.currentSlideID, slides[1].id)
    }

    func testQueuedNavigationDoesNotMoveAReplacementCurrentDocument() async {
        let session = PresentationSession()
        session.setSlides(makeSlides())
        session.moveSelection(1)
        session.moveSelection(direction: .nextItem)
        let replacement = makeSlides()
        session.setSlides(replacement)
        await drainMainQueue()
        XCTAssertEqual(session.currentSlideID, replacement[0].id)
    }

    func testBoundaryNavigationDoesNotRepublishUnchangedSelection() async {
        let session = PresentationSession()
        let slides = makeSlides()
        session.setSlides(slides)
        var publicationCount = 0
        let observation = session.$currentSlideID.dropFirst().sink { _ in publicationCount += 1 }
        session.moveSelection(direction: .previousItem)
        session.moveSelection(-1)
        await drainMainQueue()
        XCTAssertEqual(session.currentSlideID, slides[0].id)
        XCTAssertEqual(publicationCount, 0)
        withExtendedLifetime(observation) {}
    }

    func testQueuedNavigationDoesNotMoveAReplacementPDF() async throws {
        let session = PresentationSession()
        session.setSlides(makeSlides())
        session.moveSelection(direction: .nextItem)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PresentationSelectionScheduling-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("replacement.pdf")
        try writePDF(to: url, pageCount: 8)
        let source = PDFSlideSource(url: url, pageCount: 8)
        XCTAssertTrue(session.setPDFSlideSource(source, preferredSelectionIndex: 3))
        await drainMainQueue()
        XCTAssertEqual(session.currentSlideID, PDFSlideCatalog.slide(url: source.url, pageIndex: 3).id)
    }

    func testQueuedNavigationLeavesClearedCurrentEmpty() async {
        let session = PresentationSession()
        session.setSlides(makeSlides())
        session.moveSelection(direction: .nextItem)
        session.clearSlides()
        await drainMainQueue()
        XCTAssertTrue(session.isEmpty)
        XCTAssertNil(session.currentSlideID)
    }

    func testApplyOutputStateDoesNotScheduleRedundantPassiveLocalFeedback() async {
        let store = OutputProfileStore()
        var output = OutputDestinationConfiguration(
            name: "Feedback Guard NDI",
            profileID: OutputProfile.audienceID,
            monitor: nil
        )
        output.ndi = .init(sourceName: "Feedback Guard")
        store.edit { $0.destinations = [output] }
        let transport = RecordingNetworkOutput()
        let displays = ProjectionDisplayManager(displays: { [] })
        let outputs = OutputCoordinator(profiles: store, displays: displays, network: transport)
        defer { outputs.stopAllOutputs() }
        let session = PresentationSession(
            projectionDisplays: displays,
            outputCoordinator: outputs,
            workspaceID: OutputWorkspaceRecord.primaryID
        )
        session.setSlides(makeSlides())
        _ = outputs.makeControlPlane().execute(.show(workspaceID: session.outputSourceID))
        await drainMainQueue()

        let revisionBefore = outputs.revision
        let snapshotRevisionBefore = outputs.snapshot(for: output.id).revision
        let publishedBefore = transport.snapshots.count
        var changeCount = 0
        let observation = session.objectWillChange.sink { changeCount += 1 }

        session.applyOutputState(running: true, visible: false)
        XCTAssertGreaterThan(changeCount, 0)
        XCTAssertTrue(session.isPresenting)
        XCTAssertFalse(session.areSlidesVisible)

        await drainMainQueue()

        XCTAssertEqual(
            outputs.revision,
            revisionBefore,
            "applyOutputState(running:visible:) must not schedule a redundant passiveLocal callback."
        )
        XCTAssertEqual(outputs.snapshot(for: output.id).revision, snapshotRevisionBefore)
        XCTAssertEqual(transport.snapshots.count, publishedBefore)
        XCTAssertFalse(session.areSlidesVisible, "Redundant passiveLocal must not overwrite applied visibility.")

        let changesBeforeNoOp = changeCount
        session.applyOutputState(running: true, visible: false)
        XCTAssertEqual(changeCount, changesBeforeNoOp, "Unchanged applyOutputState must not republish objectWillChange.")

        let revisionBeforeStop = outputs.revision
        let snapshotRevisionBeforeStop = outputs.snapshot(for: output.id).revision
        let publishedBeforeStop = transport.snapshots.count
        session.applyOutputState(running: false, visible: false)
        await drainMainQueue()

        XCTAssertFalse(session.isPresenting)
        XCTAssertEqual(outputs.revision, revisionBeforeStop)
        XCTAssertEqual(outputs.snapshot(for: output.id).revision, snapshotRevisionBeforeStop)
        XCTAssertEqual(transport.snapshots.count, publishedBeforeStop)
        withExtendedLifetime(observation) {}
    }

    func testShowSlidesAndStopPresentationDoNotScheduleRedundantPassiveLocal() async {
        let store = OutputProfileStore()
        var output = OutputDestinationConfiguration(
            name: "Show Stop Guard NDI",
            profileID: OutputProfile.audienceID,
            monitor: nil
        )
        output.ndi = .init(sourceName: "Show Stop Guard")
        store.edit { $0.destinations = [output] }
        let transport = RecordingNetworkOutput()
        let displays = ProjectionDisplayManager(displays: { [] })
        let outputs = OutputCoordinator(profiles: store, displays: displays, network: transport)
        defer { outputs.stopAllOutputs() }
        let session = PresentationSession(
            projectionDisplays: displays,
            outputCoordinator: outputs,
            workspaceID: OutputWorkspaceRecord.primaryID
        )
        session.setSlides(makeSlides())
        await drainMainQueue()

        let plane = outputs.makeControlPlane()
        var changeCount = 0
        let observation = session.objectWillChange.sink { changeCount += 1 }

        // show applies output state synchronously; it must not enqueue a deferred passiveLocal bump.
        XCTAssertTrue(plane.execute(.show(workspaceID: session.outputSourceID)).isExecuted)
        XCTAssertTrue(session.isPresenting)
        XCTAssertTrue(session.areSlidesVisible)
        XCTAssertEqual(changeCount, 1, "show must publish objectWillChange once via applyOutputState, not twice.")
        let revisionAfterShow = outputs.revision
        let snapshotRevisionAfterShow = outputs.snapshot(for: output.id).revision
        let publishedAfterShow = transport.snapshots.count
        await drainMainQueue()
        XCTAssertEqual(outputs.revision, revisionAfterShow, "show must not enqueue a redundant passiveLocal revision bump.")
        XCTAssertEqual(outputs.snapshot(for: output.id).revision, snapshotRevisionAfterShow)
        XCTAssertEqual(transport.snapshots.count, publishedAfterShow)

        // Recovering from hidden via show must also avoid a redundant passiveLocal bump.
        XCTAssertTrue(plane.execute(.hide(workspaceID: session.outputSourceID)).isExecuted)
        await drainMainQueue()
        changeCount = 0
        XCTAssertTrue(plane.execute(.show(workspaceID: session.outputSourceID)).isExecuted)
        XCTAssertEqual(changeCount, 1)
        let revisionAfterUnhide = outputs.revision
        let snapshotRevisionAfterUnhide = outputs.snapshot(for: output.id).revision
        let publishedAfterUnhide = transport.snapshots.count
        await drainMainQueue()
        XCTAssertEqual(outputs.revision, revisionAfterUnhide)
        XCTAssertEqual(outputs.snapshot(for: output.id).revision, snapshotRevisionAfterUnhide)
        XCTAssertEqual(transport.snapshots.count, publishedAfterUnhide)

        // stop must not enqueue a deferred passiveLocal or double-publish objectWillChange,
        // even if show immediately re-establishes ownership in the same main turn.
        changeCount = 0
        XCTAssertTrue(plane.execute(.stop(workspaceID: session.outputSourceID)).isExecuted)
        XCTAssertFalse(session.isPresenting)
        XCTAssertEqual(changeCount, 1, "stop must publish objectWillChange once via applyOutputState, not twice.")
        XCTAssertTrue(plane.execute(.show(workspaceID: session.outputSourceID)).isExecuted)
        let revisionAfterRestart = outputs.revision
        let snapshotRevisionAfterRestart = outputs.snapshot(for: output.id).revision
        let publishedAfterRestart = transport.snapshots.count
        await drainMainQueue()
        XCTAssertEqual(outputs.revision, revisionAfterRestart, "stop must not leave a queued passiveLocal behind.")
        XCTAssertEqual(outputs.snapshot(for: output.id).revision, snapshotRevisionAfterRestart)
        XCTAssertEqual(transport.snapshots.count, publishedAfterRestart)

        changeCount = 0
        XCTAssertTrue(plane.execute(.stop(workspaceID: session.outputSourceID)).isExecuted)
        XCTAssertEqual(changeCount, 1)
        let revisionAfterFinalStop = outputs.revision
        let snapshotRevisionAfterFinalStop = outputs.snapshot(for: output.id).revision
        let publishedAfterFinalStop = transport.snapshots.count
        await drainMainQueue()
        XCTAssertEqual(outputs.revision, revisionAfterFinalStop)
        XCTAssertEqual(outputs.snapshot(for: output.id).revision, snapshotRevisionAfterFinalStop)
        XCTAssertEqual(transport.snapshots.count, publishedAfterFinalStop)
        withExtendedLifetime(observation) {}
    }

    func testSynchronousSlideStepAndSelectCancelQueuedMovesAndAdvanceActionClock() async {
        let session = PresentationSession()
        let slides = makeSlides()
        session.setSlides(slides)
        await drainMainQueue()

        session.moveSelection(1)
        session.moveSelection(1)
        let clockBefore = session.outputActionClock.current

        XCTAssertTrue(session.selectCurrentSlide(at: 3))
        XCTAssertEqual(session.currentSlideID, slides[3].id)
        XCTAssertGreaterThan(session.outputActionClock.current, clockBefore)

        await drainMainQueue()
        XCTAssertEqual(session.currentSlideID, slides[3].id, "Queued moves must be cancelled by selectCurrentSlide(at:).")

        let clockBeforeStep = session.outputActionClock.current
        session.moveSelection(-2)
        XCTAssertTrue(session.stepCurrentSlide(delta: -1))
        XCTAssertEqual(session.currentSlideID, slides[2].id)
        XCTAssertGreaterThan(session.outputActionClock.current, clockBeforeStep)

        await drainMainQueue()
        XCTAssertEqual(session.currentSlideID, slides[2].id, "Queued moves must be cancelled by stepCurrentSlide(delta:).")
        XCTAssertFalse(session.selectCurrentSlide(at: -1))
        XCTAssertFalse(session.selectCurrentSlide(at: slides.count))
    }

    func testOutputPresentationStateIgnoresVisibilityWhileStopped() {
        let session = PresentationSession()
        XCTAssertEqual(session.outputPresentationState, .stopped)
        XCTAssertFalse(session.isPresenting)
        XCTAssertFalse(session.areSlidesVisible)

        session.applyOutputState(running: false, visible: true)
        XCTAssertEqual(session.outputPresentationState, .stopped)
        XCTAssertFalse(session.areSlidesVisible)

        session.applyOutputState(running: true, visible: true)
        XCTAssertEqual(session.outputPresentationState, .presenting(slidesVisible: true))
        XCTAssertTrue(session.areSlidesVisible)

        session.applyOutputState(running: true, visible: false)
        XCTAssertEqual(session.outputPresentationState, .presenting(slidesVisible: false))
        XCTAssertFalse(session.areSlidesVisible)

        session.applyOutputState(running: false, visible: false)
        XCTAssertEqual(session.outputPresentationState, .stopped)
        XCTAssertFalse(session.areSlidesVisible)
    }

    func testPresentationWindowCancelOperationRoutesThroughControlPlaneWithoutSpuriousPassiveLocal() async {
        let monitor = ProjectionMonitor(
            id: 1,
            identity: UUID().uuidString,
            name: "House",
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080)
        )
        let displays = ProjectionDisplayManager(displays: { [monitor] })
        let store = OutputProfileStore(monitor: monitor.target)
        let houseID = store.document.destinations[0].id
        var ndi = OutputDestinationConfiguration(
            name: "Escape Guard NDI",
            profileID: OutputProfile.audienceID,
            monitor: nil
        )
        ndi.ndi = .init(sourceName: "Escape Guard")
        store.edit { $0.destinations.append(ndi) }
        let transport = RecordingNetworkOutput()
        let outputs = OutputCoordinator(
            profiles: store,
            displays: displays,
            network: transport,
            driverFactory: { FakeOutputDriver() }
        )
        defer { outputs.stopAllOutputs() }
        let session = PresentationSession(
            projectionDisplays: displays,
            outputCoordinator: outputs,
            workspaceID: OutputWorkspaceRecord.primaryID
        )
        session.setSlides(makeSlides())
        let plane = outputs.makeControlPlane()
        XCTAssertTrue(plane.execute(.show(workspaceID: session.outputSourceID)).isExecuted)
        await drainMainQueue()

        let window = PresentationWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 100, height: 100),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.outputCoordinator = outputs
        window.outputDestinationID = houseID
        defer { window.close() }

        var changeCount = 0
        let observation = session.objectWillChange.sink { changeCount += 1 }

        window.cancelOperation(nil)

        XCTAssertTrue(session.isPresenting)
        XCTAssertFalse(session.areSlidesVisible)
        XCTAssertEqual(outputs.programPhase(workspace: session.outputSourceID), .presenting(.hidden))
        XCTAssertNil(outputs.program(session.outputSourceID).ownership.source)
        XCTAssertEqual(changeCount, 1, "Escape hide must publish objectWillChange once via applyOutputState.")

        let revisionAfterHide = outputs.revision
        let snapshotRevisionAfterHide = outputs.snapshot(for: ndi.id).revision
        let publishedAfterHide = transport.snapshots.count
        await drainMainQueue()

        XCTAssertEqual(
            outputs.revision,
            revisionAfterHide,
            "Escape hide must not enqueue a spurious deferred passiveLocal revision bump."
        )
        XCTAssertEqual(outputs.snapshot(for: ndi.id).revision, snapshotRevisionAfterHide)
        XCTAssertEqual(transport.snapshots.count, publishedAfterHide)
        withExtendedLifetime(observation) {}
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func makeSlides() -> [Slide] {
        LyricsParser.parseDocument("One\n\nTwo\n\nThree\n\nFour", fileName: "Test.txt").slides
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
