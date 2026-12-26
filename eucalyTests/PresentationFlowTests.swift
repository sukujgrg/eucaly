import XCTest
@testable import eucaly
import AppKit

final class PresentationFlowTests: XCTestCase {
    @MainActor private func projectedSession() -> (OutputCoordinator, PresentationSession) {
        let monitor = ProjectionMonitor(id: 1, identity: UUID().uuidString, name: "Audience", frame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let displays = ProjectionDisplayManager(displays: { [monitor] }); displays.select(monitor.target)
        let outputs = OutputCoordinator(profiles: OutputProfileStore(monitor: monitor.target), displays: displays, driverFactory: { FakeOutputDriver() })
        let session = PresentationSession(projectionDisplays: displays, outputCoordinator: outputs)
        session.setSlides(LyricsParser.parseDocument("Verse\nFlow test").slides)
        _ = outputs.makeControlPlane().execute(.show(workspaceID: session.outputSourceID))
        return (outputs, session)
    }
    func testThumbnailGridNavigationUsesVisibleColumnCount() {
        let layout = ThumbnailGridLayout.make(for: 700, thumbnailScale: 1.0)

        XCTAssertEqual(layout.columnCount, 3)
        XCTAssertEqual(
            layout.selectionTargetIndex(
                from: 4,
                itemCount: 9,
                direction: .previousItem
            ),
            3
        )
        XCTAssertEqual(
            layout.selectionTargetIndex(
                from: 4,
                itemCount: 9,
                direction: .nextItem
            ),
            5
        )
        XCTAssertEqual(
            layout.selectionTargetIndex(
                from: 4,
                itemCount: 9,
                direction: .previousRow
            ),
            1
        )
        XCTAssertEqual(
            layout.selectionTargetIndex(
                from: 4,
                itemCount: 9,
                direction: .nextRow
            ),
            7
        )
    }

    func testThumbnailGridNavigationDoesNotJumpFromTopRowToFirstItem() {
        let layout = ThumbnailGridLayout.make(for: 1_150, thumbnailScale: 1.0)

        XCTAssertEqual(layout.columnCount, 5)
        XCTAssertEqual(
            layout.selectionTargetIndex(
                from: 1,
                itemCount: 25,
                direction: .previousRow
            ),
            1
        )
        XCTAssertEqual(
            layout.selectionTargetIndex(
                from: 4,
                itemCount: 25,
                direction: .previousRow
            ),
            4
        )
    }

    func testThumbnailGridNavigationMovesToNearestItemInPartialNextRow() {
        let layout = ThumbnailGridLayout.make(for: 1_150, thumbnailScale: 1.0)

        XCTAssertEqual(layout.columnCount, 5)
        XCTAssertEqual(
            layout.selectionTargetIndex(
                from: 19,
                itemCount: 22,
                direction: .nextRow
            ),
            21
        )
    }

    func testThumbnailGridNavigationTargetsEveryItemInFullFiveByFiveGrid() {
        let layout = ThumbnailGridLayout.make(for: 1_150, thumbnailScale: 1.0)

        XCTAssertEqual(layout.columnCount, 5)
        for index in 0..<25 {
            let row = index / layout.columnCount

            let expectedUp = row == 0 ? index : index - layout.columnCount
            let expectedDown = row == 4 ? index : index + layout.columnCount
            let expectedLeft = max(0, index - 1)
            let expectedRight = min(24, index + 1)

            XCTAssertEqual(
                layout.selectionTargetIndex(
                    from: index,
                    itemCount: 25,
                    direction: .previousRow
                ),
                expectedUp,
                "Unexpected up target from index \(index)"
            )
            XCTAssertEqual(
                layout.selectionTargetIndex(
                    from: index,
                    itemCount: 25,
                    direction: .nextRow
                ),
                expectedDown,
                "Unexpected down target from index \(index)"
            )
            XCTAssertEqual(
                layout.selectionTargetIndex(
                    from: index,
                    itemCount: 25,
                    direction: .previousItem
                ),
                expectedLeft,
                "Unexpected left target from index \(index)"
            )
            XCTAssertEqual(
                layout.selectionTargetIndex(
                    from: index,
                    itemCount: 25,
                    direction: .nextItem
                ),
                expectedRight,
                "Unexpected right target from index \(index)"
            )
        }
    }

    func testThumbnailGridNavigationTargetsEveryItemInPartialFiveColumnGrid() {
        let layout = ThumbnailGridLayout.make(for: 1_150, thumbnailScale: 1.0)
        let expectedDownTargets = [
            5, 6, 7, 8, 9,
            10, 11, 12, 13, 14,
            15, 16, 17, 18, 19,
            20, 21, 21, 21, 21,
            20, 21
        ]

        XCTAssertEqual(layout.columnCount, 5)
        XCTAssertEqual(expectedDownTargets.count, 22)
        for index in 0..<22 {
            XCTAssertEqual(
                layout.selectionTargetIndex(
                    from: index,
                    itemCount: 22,
                    direction: .nextRow
                ),
                expectedDownTargets[index],
                "Unexpected down target from index \(index)"
            )
        }
    }

    func testThumbnailGridNavigationTargetsEveryItemInThreeColumnGrid() {
        let layout = ThumbnailGridLayout.make(for: 700, thumbnailScale: 1.0)

        XCTAssertEqual(layout.columnCount, 3)
        assertGridNavigationTargets(layout: layout, itemCount: 12)
    }

    func testThumbnailGridNavigationTargetsEveryItemInSevenColumnGrid() {
        let layout = ThumbnailGridLayout.make(for: 1_650, thumbnailScale: 1.0)

        XCTAssertEqual(layout.columnCount, 7)
        assertGridNavigationTargets(layout: layout, itemCount: 28)
    }

    func testThumbnailGridNavigationTargetsEveryItemInPartialThreeColumnGrid() {
        let layout = ThumbnailGridLayout.make(for: 700, thumbnailScale: 1.0)

        XCTAssertEqual(layout.columnCount, 3)
        assertGridNavigationTargets(layout: layout, itemCount: 11)
    }

    func testThumbnailGridNavigationMovesBottomRightUpInThreeByTwoGrid() {
        let layout = ThumbnailGridLayout.make(for: 700, thumbnailScale: 1.0)

        XCTAssertEqual(layout.columnCount, 3)
        XCTAssertEqual(
            layout.selectionTargetIndex(
                from: 5,
                itemCount: 6,
                direction: .previousRow
            ),
            2
        )
    }

    func testThumbnailGridNavigationTargetsEveryItemInPartialSevenColumnGrid() {
        let layout = ThumbnailGridLayout.make(for: 1_650, thumbnailScale: 1.0)

        XCTAssertEqual(layout.columnCount, 7)
        assertGridNavigationTargets(layout: layout, itemCount: 25)
    }

    func testSetPreviewSlidesCanPreserveSelectionByIndex() async {
        let result = await MainActor.run { () -> String? in
            let flow = PresentationFlowController()

            let originalSlides = [
                Slide(
                    index: 1,
                    content: .lyrics([SlideLine(kind: .verse, languageTag: "", text: "Verse 1")]),
                    label: "Verse 1"
                ),
                Slide(
                    index: 2,
                    content: .lyrics([SlideLine(kind: .chorus, languageTag: "", text: "Chorus")]),
                    label: "Chorus"
                )
            ]

            flow.setPreviewSlides(originalSlides, preferredSelection: originalSlides[1].id)

            let rebuiltSlides = [
                Slide(
                    index: 1,
                    content: .lyrics([SlideLine(kind: .verse, languageTag: "", text: "Verse 1 updated")]),
                    label: "Verse 1"
                ),
                Slide(
                    index: 2,
                    content: .lyrics([SlideLine(kind: .chorus, languageTag: "", text: "Chorus updated")]),
                    label: "Chorus"
                )
            ]

            flow.setPreviewSlides(
                rebuiltSlides,
                preferredSelection: originalSlides[1].id,
                preferredSelectionIndex: 1
            )

            guard let selectionID = flow.previewSelectionID else { return nil }
            return flow.previewSlides.first(where: { $0.id == selectionID })?.label
        }

        XCTAssertEqual(result, "Chorus")
    }

    func testSetCurrentSlidesReplacesStaleCurrentSelection() async {
        let result = await MainActor.run { () -> (current: Slide.ID?, expected: Slide.ID?) in
            let flow = PresentationFlowController()
            let session = PresentationSession()
            let oldSlides = makeTestSlides(count: 1)
            let newSlides = makeTestSlides(count: 6)

            flow.setCurrentSlides(oldSlides, in: session)
            flow.setCurrentSlides(newSlides, in: session)

            return (session.currentSlideID, newSlides.first?.id)
        }

        XCTAssertEqual(result.current, result.expected)
    }

    func testReplacingPreviewLeavesCurrentUntouched() async {
        let result = await MainActor.run { () -> (currentCount: Int, currentLabel: String?, previewCount: Int) in
            let session = PresentationSession()
            let flow = session.outputCoordinator.program(session.outputSourceID).flow
            let current = makeTestSlides(count: 1)
            flow.setCurrentSlides(current, in: session)
            flow.setPreviewSlides(makeTestSlides(count: 3))
            flow.setPreviewSlides(makeTestSlides(count: 2))
            return (session.slides.count, session.slides.first?.label, flow.previewSlideCount)
        }

        XCTAssertEqual(result.currentCount, 1)
        XCTAssertEqual(result.currentLabel, "Slide 1")
        XCTAssertEqual(result.previewCount, 2)
    }

    @MainActor
    func testSessionGridNavigationUsesCurrentThumbnailColumnCount() async {
        let session = PresentationSession()
        let slides = makeTestSlides(count: 6)

        session.setSlides(slides)
        session.currentSlideID = slides[5].id
        session.setCurrentThumbnailColumnCount(3)
        session.moveSelection(direction: .previousRow)

        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(session.currentSlideID, slides[2].id)
    }

    @MainActor
    func testSessionGridNavigationMovesDownByRowWhilePresenting() async {
        let session = PresentationSession()
        let slides = makeTestSlides(count: 6)

        session.setSlides(slides)
        session.currentSlideID = slides[1].id
        session.setCurrentThumbnailColumnCount(3)
        session.moveSelection(direction: .nextRow)

        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(session.currentSlideID, slides[4].id)
    }

    func testHideSlidesDoesNotClearBackgroundVisual() async {
        let result = await MainActor.run { () -> (wasVisible: Bool, backgroundURL: URL?) in
            let session = PresentationSession()
            let tempURL = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("eucaly-test-bg.jpg")
            FileManager.default.createFile(atPath: tempURL.path, contents: Data([0x00]), attributes: nil)
            session.setBackgroundVisual(tempURL)
            session.applyOutputState(running: true, visible: true)

            session.hideSlides()

            return (session.areSlidesVisible, session.backgroundVisualURL)
        }

        XCTAssertFalse(result.wasVisible)
        XCTAssertNotNil(result.backgroundURL)
    }

    func testShowSlidesRestoresVisibilityWhenPresenting() async {
        let result = await MainActor.run { () -> Bool in
            let (outputs, session) = projectedSession()
            defer { outputs.stop() }
            session.applyOutputState(running: true, visible: false)

            _ = outputs.makeControlPlane().execute(.show(workspaceID: session.outputSourceID))

            return session.areSlidesVisible
        }

        XCTAssertTrue(result)
    }

    func testToggleSlidesVisibilityWhilePresentingDoesNotClearBackground() async {
        let result = await MainActor.run { () -> (firstToggleVisible: Bool, secondToggleVisible: Bool, backgroundURL: URL?) in
            let (outputs, session) = projectedSession()
            defer { outputs.stop() }
            let plane = outputs.makeControlPlane()
            let tempURL = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("eucaly-test-bg2.jpg")
            FileManager.default.createFile(atPath: tempURL.path, contents: Data([0x00]), attributes: nil)
            session.setBackgroundVisual(tempURL)
            session.applyOutputState(running: true, visible: true)

            _ = plane.execute(.toggleSlides(workspaceID: session.outputSourceID))
            let firstVisible = session.areSlidesVisible

            _ = plane.execute(.toggleSlides(workspaceID: session.outputSourceID))
            let secondVisible = session.areSlidesVisible

            return (firstVisible, secondVisible, session.backgroundVisualURL)
        }

        XCTAssertFalse(result.firstToggleVisible)
        XCTAssertTrue(result.secondToggleVisible)
        XCTAssertNotNil(result.backgroundURL)
    }

    func testToggleSlidesVisibilityDoesNotPromotePreviewWhenCurrentIsEmpty() async {
        let result = await MainActor.run { () -> (currentCount: Int, previewCount: Int, isPresenting: Bool) in
            let session = PresentationSession()
            let flow = session.outputCoordinator.program(session.outputSourceID).flow
            let slides = makeTestSlides(count: 2)

            flow.setPreviewSlides(slides)
            _ = session.outputCoordinator.makeControlPlane().execute(.toggleSlides(workspaceID: session.outputSourceID))

            return (session.slides.count, flow.previewSlides.count, session.isPresenting)
        }

        XCTAssertEqual(result.currentCount, 0)
        XCTAssertEqual(result.previewCount, 2)
        XCTAssertFalse(result.isPresenting)
    }

    @MainActor
    func testRemovingFileFromPendingMultiFilePreviewCancelsStaleLoadWithoutWedging() {
        let flow = PresentationFlowController()
        let urlA = URL(fileURLWithPath: "/tmp/eucaly-pending-multi-a.txt").standardizedFileURL
        let urlB = URL(fileURLWithPath: "/tmp/eucaly-pending-multi-b.txt").standardizedFileURL
        let existing = makeTestSlides(count: 1)

        flow.setPreviewSlides(existing)
        flow.setPreviewSource(.file(urlB))
        let staleToken = flow.beginPreviewLoad(to: .files([urlA, urlB]))
        XCTAssertTrue(flow.isPreviewLoading)
        XCTAssertFalse(flow.canLoadPreview)

        _ = flow.removePreviewFile(matching: { $0.standardizedFileURL == urlA })

        // When the superseded [A, B] load settles, it must be rejected and must not wedge loading.
        XCTAssertFalse(flow.completePreviewLoad(token: staleToken, source: .files([urlA, urlB])))
        XCTAssertNotEqual(flow.previewLoadToken, staleToken)
        XCTAssertNil(flow.pendingPreviewSource)
        XCTAssertFalse(flow.isPreviewLoading)
        XCTAssertTrue(flow.canLoadPreview)
    }

    private func assertGridNavigationTargets(
        layout: ThumbnailGridLayout,
        itemCount: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for index in 0..<itemCount {
            XCTAssertEqual(
                layout.selectionTargetIndex(
                    from: index,
                    itemCount: itemCount,
                    direction: .previousItem
                ),
                expectedPreviousItemTarget(from: index),
                "Unexpected left target from index \(index)",
                file: file,
                line: line
            )
            XCTAssertEqual(
                layout.selectionTargetIndex(
                    from: index,
                    itemCount: itemCount,
                    direction: .nextItem
                ),
                expectedNextItemTarget(from: index, itemCount: itemCount),
                "Unexpected right target from index \(index)",
                file: file,
                line: line
            )
            XCTAssertEqual(
                layout.selectionTargetIndex(
                    from: index,
                    itemCount: itemCount,
                    direction: .previousRow
                ),
                expectedPreviousRowTarget(
                    from: index,
                    columnCount: layout.columnCount
                ),
                "Unexpected up target from index \(index)",
                file: file,
                line: line
            )
            XCTAssertEqual(
                layout.selectionTargetIndex(
                    from: index,
                    itemCount: itemCount,
                    direction: .nextRow
                ),
                expectedNextRowTarget(
                    from: index,
                    itemCount: itemCount,
                    columnCount: layout.columnCount
                ),
                "Unexpected down target from index \(index)",
                file: file,
                line: line
            )
        }
    }

    private func expectedPreviousItemTarget(from index: Int) -> Int {
        max(0, index - 1)
    }

    private func expectedNextItemTarget(from index: Int, itemCount: Int) -> Int {
        min(itemCount - 1, index + 1)
    }

    private func expectedPreviousRowTarget(from index: Int, columnCount: Int) -> Int {
        index < columnCount ? index : index - columnCount
    }

    private func expectedNextRowTarget(
        from index: Int,
        itemCount: Int,
        columnCount: Int
    ) -> Int {
        let targetIndex = index + columnCount
        if targetIndex < itemCount {
            return targetIndex
        }

        let nextRowStartIndex = ((index / columnCount) + 1) * columnCount
        return nextRowStartIndex < itemCount ? itemCount - 1 : index
    }

    @MainActor
    func testDetailPaneDisclosureTransitionsAndPreviewCommitInvariants() {
        let flow = PresentationFlowController()
        XCTAssertEqual(flow.detailPaneDisclosure, DetailPaneDisclosure(preview: .expanded, current: .collapsed))

        // Explicit toggle events.
        flow.apply(.togglePreview)
        XCTAssertEqual(flow.detailPaneDisclosure.preview, .collapsed)
        flow.apply(.toggleCurrent)
        XCTAssertEqual(flow.detailPaneDisclosure.current, .expanded)

        // Editor opened expands Preview.
        flow.apply(.editorOpened)
        XCTAssertEqual(flow.detailPaneDisclosure.preview, .expanded)

        // Non-editor load collapses Preview and expands Current.
        flow.apply(.clearedCurrent)
        XCTAssertEqual(flow.detailPaneDisclosure.current, .collapsed)
        flow.apply(.loadedPreviewToCurrent(wasEditorPreview: false))
        XCTAssertEqual(flow.detailPaneDisclosure, DetailPaneDisclosure(preview: .collapsed, current: .expanded))

        // Editor preview load expands Current while preserving Preview.
        flow.apply(.editorOpened)
        flow.apply(.clearedCurrent)
        flow.apply(.loadedPreviewToCurrent(wasEditorPreview: true))
        XCTAssertEqual(flow.detailPaneDisclosure, DetailPaneDisclosure(preview: .expanded, current: .expanded))

        // Becoming visible expands Current.
        flow.apply(.clearedCurrent)
        flow.apply(.currentBecameVisible)
        XCTAssertEqual(flow.detailPaneDisclosure.current, .expanded)

        // Empty preview commit does not expand a collapsed Preview.
        flow.apply(.togglePreview)
        XCTAssertEqual(flow.detailPaneDisclosure.preview, .collapsed)
        flow.apply(.previewCommitted(hasSlides: false))
        XCTAssertEqual(flow.detailPaneDisclosure.preview, .collapsed)

        // Empty setPreviewDocument clears Preview and does not expand.
        flow.setPreviewDocument(.slides([]))
        XCTAssertEqual(flow.detailPaneDisclosure.preview, .collapsed)

        // Token-only completePreviewLoad does not expand Preview.
        let source = PresentationFlowController.PreviewSource.file(URL(fileURLWithPath: "/tmp/token-only.txt"))
        let tokenOnly = flow.beginPreviewLoad(to: source)
        XCTAssertTrue(flow.completePreviewLoad(token: tokenOnly, source: source))
        XCTAssertEqual(flow.detailPaneDisclosure.preview, .collapsed)

        // Empty document completePreviewLoad transitions to .unavailable and does not expand.
        let emptyToken = flow.beginPreviewLoad(to: source)
        XCTAssertTrue(flow.completePreviewLoad(token: emptyToken, source: source, document: .slides([])))
        XCTAssertNotNil(flow.previewLoadError)
        XCTAssertEqual(flow.detailPaneDisclosure.preview, .collapsed)

        // Non-empty completePreviewLoad expands Preview.
        let nonEmptyToken = flow.beginPreviewLoad(to: source)
        XCTAssertTrue(flow.completePreviewLoad(token: nonEmptyToken, source: source, document: .slides(makeTestSlides(count: 1))))
        XCTAssertEqual(flow.detailPaneDisclosure.preview, .expanded)

        // Non-empty setPreviewDocument expands Preview.
        flow.apply(.togglePreview)
        XCTAssertEqual(flow.detailPaneDisclosure.preview, .collapsed)
        flow.setPreviewDocument(.slides(makeTestSlides(count: 2)))
        XCTAssertEqual(flow.detailPaneDisclosure.preview, .expanded)
    }

    private func makeTestSlides(count: Int) -> [Slide] {
        (0..<count).map { index in
            Slide(
                index: index + 1,
                content: .lyrics([
                    SlideLine(
                        kind: .verse,
                        languageTag: "",
                        text: "Slide \(index + 1)"
                    )
                ]),
                label: "Slide \(index + 1)"
            )
        }
    }
}
