import XCTest
@testable import eucaly
import AppKit

final class BackgroundControlsTests: XCTestCase {
    func testSetBackgroundVisualUpdatesVisibility() async {
        let result = await MainActor.run { () -> (visibleAfterSet: Bool, visibleAfterClear: Bool) in
            let session = PresentationSession()
            let tempURL = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("eucaly-test-bg-visibility.jpg")
            FileManager.default.createFile(atPath: tempURL.path, contents: Data([0x00]), attributes: nil)

            session.setBackgroundVisual(tempURL)
            let visibleAfterSet = session.isBackgroundVisualVisible

            session.setBackgroundVisual(nil)
            let visibleAfterClear = session.isBackgroundVisualVisible

            return (visibleAfterSet, visibleAfterClear)
        }

        XCTAssertTrue(result.visibleAfterSet)
        XCTAssertFalse(result.visibleAfterClear)
    }

    func testToggleBackgroundVisualDoesNotAffectSlidesVisibility() async {
        let result = await MainActor.run { () -> (slidesVisible: Bool, backgroundVisibleAfter: Bool) in
            let fixture = LocalOutputHarness(); defer { fixture.stop() }
            let session = fixture.session
            let tempURL = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("eucaly-test-bg-toggle.jpg")
            FileManager.default.createFile(atPath: tempURL.path, contents: Data([0x00]), attributes: nil)

            let plane = fixture.outputs.makeControlPlane()
            fixture.load("Verse\nBackground toggle")
            session.setBackgroundVisual(tempURL)
            _ = plane.execute(.show(workspaceID: session.outputSourceID))

            _ = plane.execute(.toggleBackgroundVisual(workspaceID: session.outputSourceID))

            return (session.areSlidesVisible, session.isBackgroundVisualVisible)
        }

        XCTAssertTrue(result.slidesVisible)
        XCTAssertFalse(result.backgroundVisibleAfter)
    }

    func testToggleBackgroundVisualWhenPresentingTogglesVisibility() async {
        let result = await MainActor.run { () -> (firstVisible: Bool, secondVisible: Bool) in
            let fixture = LocalOutputHarness(); defer { fixture.stop() }
            let session = fixture.session
            let tempURL = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("eucaly-test-bg-toggle2.jpg")
            FileManager.default.createFile(atPath: tempURL.path, contents: Data([0x00]), attributes: nil)

            let plane = fixture.outputs.makeControlPlane()
            fixture.load("Verse\nBackground toggle")
            session.setBackgroundVisual(tempURL)
            _ = plane.execute(.show(workspaceID: session.outputSourceID))
            _ = plane.execute(.hide(workspaceID: session.outputSourceID))

            _ = plane.execute(.toggleBackgroundVisual(workspaceID: session.outputSourceID))
            let firstVisible = session.isBackgroundVisualVisible

            _ = plane.execute(.toggleBackgroundVisual(workspaceID: session.outputSourceID))
            let secondVisible = session.isBackgroundVisualVisible

            return (firstVisible, secondVisible)
        }

        XCTAssertFalse(result.firstVisible)
        XCTAssertTrue(result.secondVisible)
    }

    func testToggleBackgroundVisualWithNoSelectionNoop() async {
        let result = await MainActor.run { () -> (hasAvailable: Bool, visibleAfterSetAttempt: Bool, visibleAfterToggle: Bool, running: Bool) in
            let fixture = LocalOutputHarness(); defer { fixture.stop() }
            let session = fixture.session
            let hasAvailable = session.hasAvailableBackgroundVisual

            let plane = fixture.outputs.makeControlPlane()
            session.setFallbackBackgroundVisualVisible(true)
            let visibleAfterSetAttempt = session.isBackgroundVisualVisible

            _ = plane.execute(.toggleBackgroundVisual(workspaceID: session.outputSourceID))
            let visibleAfterToggle = session.isBackgroundVisualVisible

            return (
                hasAvailable,
                visibleAfterSetAttempt,
                visibleAfterToggle,
                fixture.outputs.isRunning(workspace: session.outputSourceID)
            )
        }

        XCTAssertFalse(result.hasAvailable)
        XCTAssertFalse(result.visibleAfterSetAttempt)
        XCTAssertFalse(result.visibleAfterToggle)
        XCTAssertFalse(result.running)
    }

    func testSessionFallbackBackgroundVisualTracksSelectionVisibilityAndClearing() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BackgroundControlsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let firstURL = dir.appendingPathComponent("first.jpg")
        let secondURL = dir.appendingPathComponent("second.jpg")
        try Data([0x01]).write(to: firstURL)
        try Data([0x02]).write(to: secondURL)

        await MainActor.run {
            let session = PresentationSession()
            XCTAssertFalse(session.hasAvailableBackgroundVisual)
            XCTAssertFalse(session.isBackgroundVisualVisible)
            XCTAssertNil(session.fallbackBackgroundVisual)

            XCTAssertTrue(session.setBackgroundVisual(firstURL))
            XCTAssertEqual(session.backgroundVisualURL, firstURL)
            XCTAssertTrue(session.hasAvailableBackgroundVisual)
            XCTAssertTrue(session.isBackgroundVisualVisible)
            XCTAssertTrue(session.referencedFileURLs.contains(firstURL.standardizedFileURL))

            session.setFallbackBackgroundVisualVisible(false)
            XCTAssertFalse(session.isBackgroundVisualVisible)
            XCTAssertEqual(session.fallbackBackgroundVisual?.visible, false)

            // Re-selecting the same URL restores visibility without losing the selection.
            XCTAssertTrue(session.setBackgroundVisual(firstURL))
            XCTAssertEqual(session.backgroundVisualURL, firstURL)
            XCTAssertTrue(session.isBackgroundVisualVisible)

            // Replacing with a new URL swaps the referenced URL.
            XCTAssertTrue(session.setBackgroundVisual(secondURL))
            XCTAssertEqual(session.backgroundVisualURL, secondURL)
            XCTAssertTrue(session.isBackgroundVisualVisible)
            XCTAssertFalse(session.referencedFileURLs.contains(firstURL.standardizedFileURL))
            XCTAssertTrue(session.referencedFileURLs.contains(secondURL.standardizedFileURL))

            // Clearing returns to `.empty`.
            XCTAssertTrue(session.setBackgroundVisual(nil))
            XCTAssertNil(session.backgroundVisualURL)
            XCTAssertNil(session.fallbackBackgroundVisual)
            XCTAssertFalse(session.hasAvailableBackgroundVisual)
            XCTAssertFalse(session.isBackgroundVisualVisible)
            XCTAssertFalse(session.referencedFileURLs.contains(secondURL.standardizedFileURL))
        }
    }

    func testSlideContentSumTypeAndProjections() {
        let line = SlideLine(kind: .verse, languageTag: "en", text: "Amazing Grace")
        let lyrics = Slide(index: 0, content: .lyrics([line]), label: "Verse 1")
        XCTAssertEqual(lyrics.mediaKind, .lyrics)
        XCTAssertNil(lyrics.fileURL)
        XCTAssertEqual(lyrics.lines, [line])
        XCTAssertNil(lyrics.videoURL)
        XCTAssertNil(lyrics.pdfURL)
        XCTAssertNil(lyrics.pdfPageIndex)
        XCTAssertNil(lyrics.imageURL)
        XCTAssertNil(lyrics.captureWindowID)
        XCTAssertEqual(lyrics.title, "Verse 1")

        let videoURL = URL(fileURLWithPath: "/tmp/sermon.mp4")
        let video = Slide(index: 1, content: .video(videoURL), label: "Sermon")
        XCTAssertEqual(video.mediaKind, .video)
        XCTAssertEqual(video.fileURL, videoURL)
        XCTAssertTrue(video.lines.isEmpty)
        XCTAssertEqual(video.videoURL, videoURL)
        XCTAssertNil(video.pdfURL)
        XCTAssertNil(video.imageURL)
        XCTAssertNil(video.captureWindowID)

        let pdfURL = URL(fileURLWithPath: "/tmp/slides.pdf")
        let pdf = Slide(index: 2, content: .pdf(url: pdfURL, pageIndex: 3), label: "Page 4")
        XCTAssertEqual(pdf.mediaKind, .pdf)
        XCTAssertEqual(pdf.fileURL, pdfURL)
        XCTAssertTrue(pdf.lines.isEmpty)
        XCTAssertNil(pdf.videoURL)
        XCTAssertEqual(pdf.pdfURL, pdfURL)
        XCTAssertEqual(pdf.pdfPageIndex, 3)
        XCTAssertNil(pdf.imageURL)
        XCTAssertNil(pdf.captureWindowID)

        let imageURL = URL(fileURLWithPath: "/tmp/photo.png")
        let image = Slide(index: 3, content: .image(imageURL), label: "Photo")
        XCTAssertEqual(image.mediaKind, .image)
        XCTAssertEqual(image.fileURL, imageURL)
        XCTAssertTrue(image.lines.isEmpty)
        XCTAssertNil(image.videoURL)
        XCTAssertNil(image.pdfURL)
        XCTAssertEqual(image.imageURL, imageURL)
        XCTAssertNil(image.captureWindowID)

        let captured = Slide(index: 4, content: .capturedWindow(77), label: "Live Window")
        XCTAssertEqual(captured.mediaKind, .capturedWindow)
        XCTAssertNil(captured.fileURL)
        XCTAssertTrue(captured.lines.isEmpty)
        XCTAssertNil(captured.videoURL)
        XCTAssertNil(captured.pdfURL)
        XCTAssertNil(captured.imageURL)
        XCTAssertEqual(captured.captureWindowID, 77)
    }
}
