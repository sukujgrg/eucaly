import XCTest
import AppKit
import Combine
import CoreGraphics
import SwiftUI
@testable import eucaly

final class PDFThumbnailCoordinatorTests: XCTestCase {
    func testReplacedPDFAtSamePathRendersNewContent() async throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("eucaly-pdf-revision-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        let pdfURL = directoryURL.appendingPathComponent("sermon.pdf")
        try writePDF(to: pdfURL, label: "A")
        let first = await PDFThumbnailCoordinator.shared.thumbnail(
            for: pdfURL,
            pageIndex: 0,
            size: CGSize(width: 80, height: 60)
        )
        let firstImage = try XCTUnwrap(renderedImage(from: first))

        try writePDF(to: pdfURL, label: "B")
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(120)],
            ofItemAtPath: pdfURL.path
        )

        let second = await PDFThumbnailCoordinator.shared.thumbnail(
            for: pdfURL,
            pageIndex: 0,
            size: CGSize(width: 80, height: 60)
        )
        let secondImage = try XCTUnwrap(renderedImage(from: second))

        XCTAssertNotEqual(pngData(from: firstImage), pngData(from: secondImage))
        let revision = await PDFSourceRevision.currentAsync(for: pdfURL)
        XCTAssertNotNil(revision.modificationDate)
    }

    @MainActor
    func testConcurrentRequestsRenderDistinctPagesFromSharedDocument() async throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("eucaly-pdf-concurrent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        let pdfURL = directoryURL.appendingPathComponent("pages.pdf")
        let colors = [
            NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1),
            NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1),
            NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1),
            NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        ]
        try writePDF(to: pdfURL, pageColors: colors.map(\.cgColor))

        let outcomes = await withTaskGroup(of: (Int, PDFThumbnailRenderOutcome).self) { group in
            for pageIndex in colors.indices {
                group.addTask {
                    let outcome = await PDFThumbnailCoordinator.shared.thumbnail(
                        for: pdfURL,
                        pageIndex: pageIndex,
                        size: CGSize(width: 80, height: 60)
                    )
                    return (pageIndex, outcome)
                }
            }

            var outcomes: [Int: PDFThumbnailRenderOutcome] = [:]
            for await (pageIndex, outcome) in group {
                outcomes[pageIndex] = outcome
            }
            return outcomes
        }

        for pageIndex in colors.indices {
            let outcome = try XCTUnwrap(outcomes[pageIndex])
            guard case .rendered(_, let data, _) = outcome else {
                return XCTFail("Expected a rendered thumbnail for page \(pageIndex), got \(outcome)")
            }
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
            let pixel = try XCTUnwrap(
                bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?
                    .usingColorSpace(.sRGB)
            )
            let components = [pixel.redComponent, pixel.greenComponent, pixel.blueComponent]
            // Verify page identity without depending on exact ColorSync conversions.
            if pageIndex < 3 {
                for otherChannel in components.indices where otherChannel != pageIndex {
                    XCTAssertGreaterThan(components[pageIndex] - components[otherChannel], 0.5)
                }
            } else {
                XCTAssertLessThan(try XCTUnwrap(components.max()), 0.25)
            }
        }
    }

    func testFinalizeReturnsBusyWhenRevisionChangesAfterRender() throws {
        let image = NSImage(size: NSSize(width: 2, height: 2))
        let result = PDFThumbnailRenderResult(image: image, pngData: Data([0x01]))
        let captured = Self.revision(timeIntervalSince1970: 1, size: 10)
        let current = Self.revision(timeIntervalSince1970: 2, size: 10)

        let outcome = PDFThumbnailRenderGate.finalize(
            result,
            wasCancelled: false,
            capturedRevision: captured,
            currentRevision: current
        )

        guard case .busy = outcome else {
            return XCTFail("expected busy after revision change, got \(outcome)")
        }
    }

    func testFinalizeReturnsRenderedWhenRevisionIsUnchanged() throws {
        let image = NSImage(size: NSSize(width: 2, height: 2))
        let png = Data([0x01, 0x02])
        let result = PDFThumbnailRenderResult(image: image, pngData: png)
        let revision = Self.revision(timeIntervalSince1970: 1, size: 10)

        let outcome = PDFThumbnailRenderGate.finalize(
            result,
            wasCancelled: false,
            capturedRevision: revision,
            currentRevision: revision
        )

        guard case .rendered(_, let pngData, let renderedRevision) = outcome else {
            return XCTFail("expected rendered for unchanged revision, got \(outcome)")
        }
        XCTAssertEqual(pngData, png)
        XCTAssertEqual(renderedRevision, revision)
    }

    func testFinalizeReturnsBusyWhenRenderFailsAfterRevisionChange() {
        let captured = Self.revision(timeIntervalSince1970: 1, size: 10)
        let current = Self.revision(timeIntervalSince1970: 2, size: 10)

        let outcome = PDFThumbnailRenderGate.finalize(
            nil,
            wasCancelled: false,
            capturedRevision: captured,
            currentRevision: current
        )

        guard case .busy = outcome else {
            return XCTFail("expected busy after revision change, got \(outcome)")
        }
    }

    func testFinalizeReturnsFailedWhenRenderFailsWithUnchangedRevision() {
        let revision = Self.revision(timeIntervalSince1970: 1, size: 10)

        let outcome = PDFThumbnailRenderGate.finalize(
            nil,
            wasCancelled: false,
            capturedRevision: revision,
            currentRevision: revision
        )

        guard case .failed = outcome else {
            return XCTFail("expected failed for unchanged revision, got \(outcome)")
        }
    }

    func testFinalizeReturnsBusyWhenCancelledEvenIfRevisionUnchanged() {
        let revision = Self.revision(timeIntervalSince1970: 1, size: 10)

        let outcome = PDFThumbnailRenderGate.finalize(
            nil,
            wasCancelled: true,
            capturedRevision: revision,
            currentRevision: revision
        )

        guard case .busy = outcome else {
            return XCTFail("expected busy after cancellation, got \(outcome)")
        }
    }

    @MainActor
    func testAsyncRevisionReadFromMainActorPreservesFilesystemModificationDate() async throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("eucaly-pdf-revision-date-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        let pdfURL = directoryURL.appendingPathComponent("sermon.pdf")
        try writePDF(to: pdfURL, label: "A")

        let filesystemDate = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: pdfURL.path)[.modificationDate] as? Date
        )
        let revision = await PDFSourceRevision.currentAsync(for: pdfURL)

        XCTAssertEqual(revision.modificationDate, filesystemDate)
    }

    func testCoalescedCancellationKeepsSharedRenderAliveForRemainingWaiter() async throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("eucaly-pdf-coalesce-keep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        let pdfURL = directoryURL.appendingPathComponent("shared.pdf")
        try writePDF(to: pdfURL, label: "A")

        let renderStarted = expectation(description: "Shared PDF render started")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let renderCount = AtomicCounter()
        let cancelCount = AtomicCounter()

        let coordinator = PDFThumbnailCoordinator(
            beforeRender: { _, _ in
                renderCount.increment()
                renderStarted.fulfill()
                _ = gate.wait(timeout: .now() + 5)
            },
            onCancel: { _, _ in
                cancelCount.increment()
            }
        )

        let size = CGSize(width: 80, height: 60)
        let firstCaller = Task {
            await coordinator.thumbnail(for: pdfURL, pageIndex: 0, size: size)
        }
        await fulfillment(of: [renderStarted], timeout: 3)

        let secondCaller = Task {
            await coordinator.thumbnail(for: pdfURL, pageIndex: 0, size: size)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while await coordinator.inFlightWaiterCountForTests() < 2 {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                return XCTFail("Second caller did not coalesce onto in-flight request")
            }
            try await Task.sleep(for: .milliseconds(5))
        }

        // Cancelling the first waiter returns .busy promptly without cancelling the operation for the second waiter.
        firstCaller.cancel()
        let firstOutcome = await firstCaller.value
        guard case .busy = firstOutcome else {
            return XCTFail("Expected cancelled caller to return .busy, got \(firstOutcome)")
        }

        while await coordinator.inFlightWaiterCountForTests() != 1 {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                return XCTFail("Cancelled waiter was not removed from in-flight request")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(cancelCount.value, 0, "Underlying PDF operation must not cancel while another waiter remains.")
        let activeRequestCount = await coordinator.inFlightRequestCountForTests()
        XCTAssertEqual(activeRequestCount, 1)

        gate.signal()
        let secondOutcome = await secondCaller.value
        guard case .rendered(_, let pngData, _) = secondOutcome else {
            return XCTFail("Remaining waiter must still receive rendered thumbnail, got \(secondOutcome)")
        }
        XCTAssertFalse(pngData.isEmpty)
        XCTAssertEqual(renderCount.value, 1, "Coalesced callers must share a single render operation.")
        XCTAssertEqual(cancelCount.value, 0)
        let remainingRequestCount = await coordinator.inFlightRequestCountForTests()
        XCTAssertEqual(remainingRequestCount, 0)
    }

    func testCancellingAllCoalescedWaitersCancelsOperationAndAllowsFreshRetry() async throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("eucaly-pdf-coalesce-cancel-all-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        let pdfURL = directoryURL.appendingPathComponent("cancel-all.pdf")
        try writePDF(to: pdfURL, label: "B")

        let renderStarted = expectation(description: "Coalesced render started")
        let operationCancelled = expectation(description: "Operation cancelled when last waiter cancelled")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let renderCount = AtomicCounter()
        let cancelCount = AtomicCounter()

        let coordinator = PDFThumbnailCoordinator(
            beforeRender: { _, _ in
                let count = renderCount.increment()
                if count == 1 {
                    renderStarted.fulfill()
                    _ = gate.wait(timeout: .now() + 5)
                }
            },
            onCancel: { _, _ in
                cancelCount.increment()
                operationCancelled.fulfill()
            }
        )

        let size = CGSize(width: 80, height: 60)
        let firstCaller = Task {
            await coordinator.thumbnail(for: pdfURL, pageIndex: 0, size: size)
        }
        await fulfillment(of: [renderStarted], timeout: 3)

        let secondCaller = Task {
            await coordinator.thumbnail(for: pdfURL, pageIndex: 0, size: size)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while await coordinator.inFlightWaiterCountForTests() < 2 {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                return XCTFail("Second caller did not join in-flight request")
            }
            try await Task.sleep(for: .milliseconds(5))
        }

        firstCaller.cancel()
        secondCaller.cancel()
        let firstOutcome = await firstCaller.value
        let secondOutcome = await secondCaller.value
        guard case .busy = firstOutcome, case .busy = secondOutcome else {
            return XCTFail("Cancelled coalesced callers must return .busy")
        }

        await fulfillment(of: [operationCancelled], timeout: 3)
        XCTAssertEqual(cancelCount.value, 1, "Cancelling all waiters must cancel the underlying operation once.")
        let postCancelRequestCount = await coordinator.inFlightRequestCountForTests()
        XCTAssertEqual(postCancelRequestCount, 0)

        // Release the cancelled worker and verify a fresh request succeeds cleanly.
        gate.signal()
        let retryOutcome = await coordinator.thumbnail(for: pdfURL, pageIndex: 0, size: size)
        guard case .rendered(_, let pngData, _) = retryOutcome else {
            return XCTFail("A fresh request after full cancellation must render cleanly, got \(retryOutcome)")
        }
        XCTAssertFalse(pngData.isEmpty)
        XCTAssertEqual(renderCount.value, 2)
    }

    @MainActor
    func testPDFThumbnailViewFailureClearsStaleImagePreservesResizeAndRecoversOnReload() async throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("eucaly-pdf-thumb-view-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        let pdfURL = directoryURL.appendingPathComponent("deck.pdf")
        let initialSize = CGSize(width: 120, height: 90)
        let model = PDFThumbnailHostModel(url: pdfURL, pageIndex: 0, size: initialSize)
        let host = NSHostingView(rootView: PDFThumbnailHostView(model: model))
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: initialSize),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderBack(nil)
        host.frame = CGRect(origin: .zero, size: initialSize)
        host.layoutSubtreeIfNeeded()
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }

        func resize(to newSize: CGSize) {
            model.size = newSize
            window.setContentSize(newSize)
            host.frame = CGRect(origin: .zero, size: newSize)
            host.layoutSubtreeIfNeeded()
        }

        // 1. Initial load of a missing PDF enters failed placeholder state.
        await Task.yield()
        try await untilMainActor("missing PDF renders failure placeholder", timeout: 4) {
            host.layoutSubtreeIfNeeded()
            return !self.hasProgressIndicator(in: host)
                && self.hasPlaceholderContent(in: host)
        }

        // 2. Writing a valid green PDF and triggering reload via resize resets failure and renders green.
        let green = NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1).cgColor
        try writePDF(to: pdfURL, pageColors: [green])
        resize(to: CGSize(width: 140, height: 105))
        try await untilMainActor("valid green PDF recovers from initial failure", timeout: 5) {
            host.layoutSubtreeIfNeeded()
            guard !self.hasProgressIndicator(in: host),
                  let center = self.centerColor(of: host) else { return false }
            return self.isDominantGreen(center)
        }

        // 3. Resizing while valid must preserve the already-loaded green image without flashing a spinner.
        resize(to: CGSize(width: 160, height: 120))
        // Allow SwiftUI's .onChange(of: requestSize) to run while staying inside the 80ms debounce window.
        try await Task.sleep(for: .milliseconds(25))
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(
            hasProgressIndicator(in: host),
            "Resizing a loaded PDF thumbnail must preserve its image without flashing a loading spinner."
        )
        let colorDuringResize = try XCTUnwrap(centerColor(of: host))
        XCTAssertTrue(
            isDominantGreen(colorDuringResize),
            "Resizing a loaded PDF thumbnail must keep displaying the previously loaded image until the new render finishes."
        )

        // 4. Failing after a previously loaded thumbnail must clear stale pixels and show the placeholder.
        try FileManager.default.removeItem(at: pdfURL)
        resize(to: CGSize(width: 180, height: 135))
        try await untilMainActor("failed reload clears stale PDF thumbnail and displays placeholder", timeout: 4) {
            host.layoutSubtreeIfNeeded()
            guard !self.hasProgressIndicator(in: host),
                  let center = self.centerColor(of: host) else { return false }
            return !self.isDominantGreen(center)
                && self.hasPlaceholderContent(in: host)
        }

        // 5. Replacing with a valid blue PDF recovers from the failed state again.
        let blue = NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1).cgColor
        try writePDF(to: pdfURL, pageColors: [blue])
        resize(to: CGSize(width: 200, height: 150))
        try await untilMainActor("valid blue PDF recovers after failed reload", timeout: 5) {
            host.layoutSubtreeIfNeeded()
            guard !self.hasProgressIndicator(in: host),
                  let center = self.centerColor(of: host) else { return false }
            return self.isDominantBlue(center)
        }

        // 6. Failing on an invalid pageIndex and recovering via URL/pageIndex change exercises resetAndLoad().
        model.pageIndex = 5
        host.layoutSubtreeIfNeeded()
        try await untilMainActor("out-of-range pageIndex enters failed placeholder", timeout: 4) {
            host.layoutSubtreeIfNeeded()
            guard !self.hasProgressIndicator(in: host),
                  let center = self.centerColor(of: host) else { return false }
            return !self.isDominantBlue(center)
                && self.hasPlaceholderContent(in: host)
        }

        let red = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1).cgColor
        let replacementURL = directoryURL.appendingPathComponent("replacement.pdf")
        try writePDF(to: replacementURL, pageColors: [red, green])
        model.url = replacementURL
        model.pageIndex = 0
        host.layoutSubtreeIfNeeded()
        try await untilMainActor("changing url and pageIndex recovers cleanly from failed state via resetAndLoad", timeout: 5) {
            host.layoutSubtreeIfNeeded()
            guard !self.hasProgressIndicator(in: host),
                  let center = self.centerColor(of: host) else { return false }
            return self.isDominantRed(center)
        }
    }

    @MainActor
    private func untilMainActor(_ description: String, timeout: TimeInterval, _ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        guard condition() else {
            XCTFail("Timed out: \(description)")
            throw NSError(domain: "PDFThumbnailCoordinatorTests", code: 2)
        }
    }

    @MainActor
    private func centerColor(of view: NSView) -> NSColor? {
        guard view.bounds.width > 0, view.bounds.height > 0,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB)
    }

    private func isDominantRed(_ color: NSColor) -> Bool {
        color.redComponent - max(color.greenComponent, color.blueComponent) > 0.45
    }

    private func isDominantGreen(_ color: NSColor) -> Bool {
        color.greenComponent - max(color.redComponent, color.blueComponent) > 0.45
    }

    private func isDominantBlue(_ color: NSColor) -> Bool {
        color.blueComponent - max(color.redComponent, color.greenComponent) > 0.45
    }

    @MainActor
    private func accessibilityDescendants(of root: Any) -> [any NSAccessibilityProtocol] {
        var visited: Set<ObjectIdentifier> = []
        func collect(_ object: Any) -> [any NSAccessibilityProtocol] {
            guard let element = object as? any NSAccessibilityProtocol,
                  visited.insert(ObjectIdentifier(element)).inserted else { return [] }
            return [element] + (element.accessibilityChildren() ?? []).flatMap(collect)
        }
        return collect(root)
    }

    @MainActor
    private func hasProgressIndicator(in view: NSView) -> Bool {
        if view is NSProgressIndicator { return true }
        if view.subviews.contains(where: { hasProgressIndicator(in: $0) }) { return true }
        return accessibilityDescendants(of: view).contains { $0.accessibilityRole() == .progressIndicator }
    }

    @MainActor
    private func hasPlaceholderContent(in view: NSView) -> Bool {
        guard view.bounds.width > 0, view.bounds.height > 0,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let background = bitmap.colorAt(x: min(bitmap.pixelsWide - 1, 10), y: min(bitmap.pixelsHigh - 1, 10))?.usingColorSpace(.sRGB) else {
            return false
        }
        let bgLuma = 0.2126 * background.redComponent + 0.7152 * background.greenComponent + 0.0722 * background.blueComponent
        // Sample the middle band where PDFPagePlaceholderView draws doc.richtext + "Page 1".
        let midX = bitmap.pixelsWide / 2
        let midY = bitmap.pixelsHigh / 2
        let spanX = max(1, bitmap.pixelsWide / 4)
        let spanY = max(1, bitmap.pixelsHigh / 3)
        for y in stride(from: max(0, midY - spanY), to: min(bitmap.pixelsHigh, midY + spanY), by: 2) {
            for x in stride(from: max(0, midX - spanX), to: min(bitmap.pixelsWide, midX + spanX), by: 2) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let luma = 0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
                if abs(luma - bgLuma) > 0.12 {
                    return true
                }
            }
        }
        return false
    }

    private static func revision(timeIntervalSince1970: TimeInterval, size: Int64) -> PDFSourceRevision {
        PDFSourceRevision(
            modificationDate: Date(timeIntervalSince1970: timeIntervalSince1970),
            size: size
        )
    }

    private func renderedImage(from outcome: PDFThumbnailRenderOutcome) -> NSImage? {
        if case .rendered(let image, _, _) = outcome {
            return image
        }
        return nil
    }

    private func pngData(from image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else {
            return nil
        }
        return rep.representation(using: .png, properties: [:])
    }

    private func writePDF(to url: URL, label: String) throws {
        let color = label == "A"
            ? CGColor(red: 1, green: 0, blue: 0, alpha: 1)
            : CGColor(red: 0, green: 0, blue: 1, alpha: 1)
        try writePDF(to: url, pageColors: [color])
    }

    private func writePDF(to url: URL, pageColors: [CGColor]) throws {
        var mediaBox = CGRect(x: 0, y: 0, width: 200, height: 200)
        guard let context = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else {
            throw NSError(domain: "eucaly.tests", code: 1)
        }
        for color in pageColors {
            context.beginPDFPage(nil)
            context.setFillColor(color)
            context.fill(mediaBox)
            context.endPDFPage()
        }
        context.closePDF()
    }
}

@MainActor
private final class PDFThumbnailHostModel: ObservableObject {
    @Published var url: URL
    @Published var pageIndex: Int
    @Published var size: CGSize

    init(url: URL, pageIndex: Int, size: CGSize) {
        self.url = url
        self.pageIndex = pageIndex
        self.size = size
    }
}

private struct PDFThumbnailHostView: View {
    @ObservedObject var model: PDFThumbnailHostModel

    var body: some View {
        PDFThumbnailView(url: model.url, pageIndex: model.pageIndex, size: model.size)
            .environment(\.accessibilityEnabled, true)
    }
}

nonisolated private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int { lock.withLock { storage } }

    @discardableResult
    func increment() -> Int {
        lock.withLock {
            storage += 1
            return storage
        }
    }
}
