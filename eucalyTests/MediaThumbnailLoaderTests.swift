import AppKit
import Combine
import SwiftUI
import XCTest
@testable import eucaly

@MainActor
final class MediaThumbnailLoaderTests: XCTestCase {
    func testPreservedDateAndLengthReplacementCannotHitAnExistingMediaCacheEntry() async throws {
        for kind in [MediaThumbnailKind.image, .video] {
            let fixture = try await makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            let old = try thumbnail(color: .red)
            let replacement = try thumbnail(color: .blue)
            let date = Date(timeIntervalSince1970: 1_700_000_000)
            let size = CGSize(width: 64, height: 36)
            let type: CacheManager.ThumbnailType = kind == .image ? .image : .video
            try Data("old-source".utf8).write(to: fixture.source)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: fixture.source.path)
            let captured = await ThumbnailSourceRevision.currentAsync(for: fixture.source)
            let oldRevision = try XCTUnwrap(captured)
            fixture.cache.cacheThumbnail(old.image, pngData: old.pngData, for: fixture.source, type: type,
                size: size, sourceRevision: oldRevision)

            try Data("new-source".utf8).write(to: fixture.source, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: fixture.source.path)
            let current = await ThumbnailSourceRevision.currentAsync(for: fixture.source)
            let newRevision = try XCTUnwrap(current)
            XCTAssertEqual(oldRevision.modificationDate, newRevision.modificationDate)
            XCTAssertEqual(oldRevision.size, newRevision.size)
            XCTAssertNotEqual(oldRevision, newRevision)

            let decodes = ThumbnailReadCounter()
            let result = await MediaThumbnailLoader.load(for: fixture.source, size: size, kind: kind,
                cache: fixture.cache, decoder: { _, _ in
                    _ = decodes.next()
                    return replacement
                })
            guard case .loaded(let image) = result else { return XCTFail("The replacement must decode") }
            XCTAssertTrue(image === replacement.image)
            XCTAssertEqual(decodes.count, 1)
            let cached = await fixture.cache.getCachedThumbnailAsync(for: fixture.source, type: type,
                size: size, sourceRevision: newRevision)
            XCTAssertTrue(cached === replacement.image)
            let oldEntry = await fixture.cache.getCachedThumbnailAsync(for: fixture.source, type: type,
                size: size, sourceRevision: oldRevision)
            XCTAssertNil(oldEntry)
            let repeatLoad = await MediaThumbnailLoader.load(for: fixture.source, size: size, kind: kind,
                cache: fixture.cache, decoder: { _, _ in
                    XCTFail("The replacement's revision-specific entry should now hit")
                    return nil
                })
            guard case .loaded(let repeated) = repeatLoad else { return XCTFail("The replacement should be cached") }
            XCTAssertTrue(repeated === replacement.image)
        }
    }

    func testBothCallersRejectAFileReplacedAfterDecodeAndLoadItsReplacement() async throws {
        for kind in [MediaThumbnailKind.image, .video] {
            let fixture = try await makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            let size = CGSize(width: 64, height: 36)
            let oldData = try thumbnail(color: .red)
            let replacement = try thumbnail(color: .blue)
            try Data("old-source".utf8).write(to: fixture.source)
            let capturedRevision = await ThumbnailSourceRevision.currentAsync(for: fixture.source)
            let oldRevision = try XCTUnwrap(capturedRevision)
            let decoded = expectation(description: "Old pixels decoded")
            let release = ThumbnailAsyncGate()
            defer { release.open() }

            let task = Task {
                await MediaThumbnailLoader.load(for: fixture.source, size: size, kind: kind, cache: fixture.cache,
                    decoder: { _, _ in
                        decoded.fulfill()
                        await release.wait()
                        return oldData
                    })
            }
            await fulfillment(of: [decoded], timeout: 3)
            // Preserve date and length: identity must detect an atomic replacement too.
            try Data("new-source".utf8).write(to: fixture.source, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: oldRevision.modificationDate],
                                                 ofItemAtPath: fixture.source.path)
            release.open()
            guard case .sourceChanged = await task.value else {
                return XCTFail("Obsolete pixels must request a fresh load instead of being displayed or cached")
            }
            let type: CacheManager.ThumbnailType = kind == .image ? .image : .video
            let observedRevision = await ThumbnailSourceRevision.currentAsync(for: fixture.source)
            let newRevision = try XCTUnwrap(observedRevision)
            let stale = await fixture.cache.getCachedThumbnailAsync(for: fixture.source, type: type,
                size: size, sourceRevision: newRevision)
            XCTAssertNil(stale)

            let fresh = await MediaThumbnailLoader.load(for: fixture.source, size: size, kind: kind,
                cache: fixture.cache, decoder: { _, _ in replacement })
            guard case .loaded(let image) = fresh else { return XCTFail("The replacement should load") }
            XCTAssertTrue(image === replacement.image)
            let cached = await fixture.cache.getCachedThumbnailAsync(for: fixture.source, type: type,
                size: size, sourceRevision: newRevision)
            XCTAssertTrue(cached === replacement.image)
        }
    }

    func testBothCallersRevalidateAHitBeforeDisplayingIt() async throws {
        for kind in [MediaThumbnailKind.image, .video] {
            let fixture = try await makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            let data = try thumbnail(color: .red)
            let size = CGSize(width: 64, height: 36)
            try data.pngData.write(to: fixture.source)
            let type: CacheManager.ThumbnailType = kind == .image ? .image : .video
            let observedRevision = await ThumbnailSourceRevision.currentAsync(for: fixture.source)
            let revision = try XCTUnwrap(observedRevision)
            fixture.cache.cacheThumbnail(data.image, pngData: data.pngData, for: fixture.source, type: type,
                size: size, sourceRevision: revision)
            let cached = await fixture.cache.getCachedThumbnailAsync(for: fixture.source, type: type,
                size: size, sourceRevision: revision)
            XCTAssertTrue(cached === data.image, "Establish the revision-specific cache hit before testing its late validation")
            let hit = expectation(description: "Cached pixels are awaiting final revision check")
            let release = ThumbnailAsyncGate()
            defer { release.open() }
            let reads = ThumbnailReadCounter()
            let task = Task {
                await MediaThumbnailLoader.load(for: fixture.source, size: size, kind: kind, cache: fixture.cache,
                    decoder: { _, _ in XCTFail("The first request should take the cache-hit path"); return nil },
                    readRevision: { url in
                        if reads.next() == 2 {
                            hit.fulfill()
                            await release.wait()
                        }
                        return await ThumbnailSourceRevision.currentAsync(for: url)
                    })
            }
            await fulfillment(of: [hit], timeout: 3)
            try Data("replacement media content".utf8).write(to: fixture.source, options: .atomic)
            release.open()
            guard case .sourceChanged = await task.value else {
                return XCTFail("A stale cache hit must not become the visible thumbnail")
            }
        }
    }

    func testClearDuringDecodeDoesNotRepopulateTheClearedGeneration() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let oldData = try thumbnail(color: .red)
        let newData = try thumbnail(color: .blue)
        let size = CGSize(width: 64, height: 36)
        try oldData.pngData.write(to: fixture.source)
        let decoded = expectation(description: "Decode awaiting completion")
        let release = ThumbnailAsyncGate()
        defer { release.open() }
        let task = Task {
            await MediaThumbnailLoader.load(for: fixture.source, size: size, kind: .image, cache: fixture.cache,
                decoder: { _, _ in
                    decoded.fulfill()
                    await release.wait()
                    return oldData
                })
        }
        await fulfillment(of: [decoded], timeout: 3)
        fixture.cache.clearAllCaches()
        let observedRevision = await ThumbnailSourceRevision.currentAsync(for: fixture.source)
        let revision = try XCTUnwrap(observedRevision)
        fixture.cache.cacheThumbnail(newData.image, pngData: newData.pngData, for: fixture.source, type: .image,
            size: size, sourceRevision: revision)
        release.open()
        guard case .sourceChanged = await task.value else { return XCTFail("Clear must invalidate in-flight decode") }
        await fixture.cache.waitForDiskIOForTests()
        let cached = await fixture.cache.getCachedThumbnailAsync(for: fixture.source, type: .image,
            size: size, sourceRevision: revision)
        XCTAssertTrue(cached === newData.image)
    }

    func testMissingSourceDuringDecodeStopsReloadingWithFailure() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let data = try thumbnail(color: .red)
        try data.pngData.write(to: fixture.source)
        let result = await MediaThumbnailLoader.load(for: fixture.source, size: CGSize(width: 64, height: 36),
            kind: .image, cache: fixture.cache, decoder: { url, _ in
                try? FileManager.default.removeItem(at: url)
                return data
            })
        guard case .failed = result else { return XCTFail("A removed source should use the unavailable placeholder") }
    }

    func testFailedVideoThumbnailDoesNotRenderDrawnTriangleUnderPlayOverlay() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("eucaly-video-thumb-fail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let missingURL = directory.appendingPathComponent("missing-video.mov")
        let size = CGSize(width: 400, height: 400)
        let host = NSHostingView(rootView: VideoThumbnailView(url: missingURL, size: size))
        let window = makeOffscreenWindow(hosting: host, size: size)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }

        await Task.yield()
        try await until("failed video thumbnail settled with centered icon and no spinner", timeout: 4) {
            host.layoutSubtreeIfNeeded()
            guard !self.hasProgressIndicator(in: host),
                  let bitmap = self.captureBitmap(of: host) else { return false }
            return self.hasContrastingCenterContent(in: bitmap, bounds: host.bounds)
        }

        let bitmap = try XCTUnwrap(captureBitmap(of: host))
        let background = try XCTUnwrap(luminance(at: CGPoint(x: 30, y: 30), in: bitmap, bounds: host.bounds))
        // Pre-fix VideoThumbnailView.createPlaceholderImage() draws a 120x120
        // white triangle ([140...260]) beneath the 40pt play.circle.fill icon.
        // Both probes sit inside that drawn triangle yet 64pt from center,
        // far outside any centered SF Symbol icon.
        let upperWing = try XCTUnwrap(luminance(at: CGPoint(x: 150, y: 160), in: bitmap, bounds: host.bounds))
        let lowerWing = try XCTUnwrap(luminance(at: CGPoint(x: 150, y: 240), in: bitmap, bounds: host.bounds))

        XCTAssertLessThan(
            abs(upperWing - background),
            0.1,
            "Failed VideoThumbnailView must not draw a placeholder triangle NSImage behind the SF Symbol overlay."
        )
        XCTAssertLessThan(
            abs(lowerWing - background),
            0.1,
            "Failed VideoThumbnailView must not draw a placeholder triangle NSImage behind the SF Symbol overlay."
        )
    }

    func testImageAndVideoThumbnailViewsPreserveLoadedImageDuringResize() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("eucaly-thumb-resize-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // 1. ImageThumbnailView preserves loaded image during resize without flashing spinner.
        let imageURL = directory.appendingPathComponent("solid-red.png")
        let redData = try thumbnail(color: NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        try redData.pngData.write(to: imageURL)

        let imageSize = CGSize(width: 120, height: 90)
        let imageModel = MediaThumbnailHostModel(url: imageURL, size: imageSize)
        let imageHost = NSHostingView(rootView: ImageThumbnailHostView(model: imageModel))
        let imageWindow = makeOffscreenWindow(hosting: imageHost, size: imageSize)
        defer {
            imageWindow.orderOut(nil)
            imageWindow.contentView = nil
        }

        try await until("image thumbnail rendered red image", timeout: 5) {
            imageHost.layoutSubtreeIfNeeded()
            guard !self.hasProgressIndicator(in: imageHost),
                  let bitmap = self.captureBitmap(of: imageHost),
                  let center = self.srgbColor(at: CGPoint(x: imageHost.bounds.midX, y: imageHost.bounds.midY),
                                              in: bitmap, bounds: imageHost.bounds) else { return false }
            return center.redComponent - max(center.greenComponent, center.blueComponent) > 0.45
        }

        let resizedImageSize = CGSize(width: 160, height: 120)
        imageModel.size = resizedImageSize
        imageWindow.setContentSize(resizedImageSize)
        imageHost.frame = CGRect(origin: .zero, size: resizedImageSize)
        imageHost.layoutSubtreeIfNeeded()
        // Allow SwiftUI's .onChange(of: quantizedSize) to run while staying inside the 100ms debounce window.
        try await Task.sleep(for: .milliseconds(25))
        imageHost.layoutSubtreeIfNeeded()

        XCTAssertFalse(
            hasProgressIndicator(in: imageHost),
            "Resizing a loaded ImageThumbnailView must not flash a loading spinner."
        )
        let resizedImageBitmap = try XCTUnwrap(captureBitmap(of: imageHost))
        let resizedImageCenter = try XCTUnwrap(srgbColor(
            at: CGPoint(x: imageHost.bounds.midX, y: imageHost.bounds.midY),
            in: resizedImageBitmap,
            bounds: imageHost.bounds
        ))
        XCTAssertGreaterThan(
            resizedImageCenter.redComponent - max(resizedImageCenter.greenComponent, resizedImageCenter.blueComponent),
            0.45,
            "Resizing a loaded ImageThumbnailView must preserve the already-loaded image during debounce."
        )

        // 2. VideoThumbnailView preserves loaded video frame during resize without flashing spinner.
        let videoURL = try await NetworkRegressionTests.makePortraitVideoFixture()
        defer { try? FileManager.default.removeItem(at: videoURL) }

        let videoSize = CGSize(width: 120, height: 120)
        let videoModel = MediaThumbnailHostModel(url: videoURL, size: videoSize)
        let videoHost = NSHostingView(rootView: VideoThumbnailHostView(model: videoModel))
        let videoWindow = makeOffscreenWindow(hosting: videoHost, size: videoSize)
        defer {
            videoWindow.orderOut(nil)
            videoWindow.contentView = nil
        }

        func hasLoadedVideoChroma(in host: NSView) -> Bool {
            guard let bitmap = captureBitmap(of: host) else { return false }
            let probeY = host.bounds.height * 0.15
            return [0.42, 0.58].contains { fraction in
                guard let color = srgbColor(
                    at: CGPoint(x: host.bounds.width * fraction, y: probeY),
                    in: bitmap,
                    bounds: host.bounds
                ) else { return false }
                let channels = [color.redComponent, color.greenComponent, color.blueComponent]
                return (channels.max() ?? 0) - (channels.min() ?? 0) > 0.35
            }
        }

        try await until("video thumbnail rendered chromatic video frame", timeout: 6) {
            videoHost.layoutSubtreeIfNeeded()
            return !self.hasProgressIndicator(in: videoHost) && hasLoadedVideoChroma(in: videoHost)
        }

        let resizedVideoSize = CGSize(width: 160, height: 160)
        videoModel.size = resizedVideoSize
        videoWindow.setContentSize(resizedVideoSize)
        videoHost.frame = CGRect(origin: .zero, size: resizedVideoSize)
        videoHost.layoutSubtreeIfNeeded()
        // Allow SwiftUI's .onChange(of: quantizedSize) to run while staying inside the 100ms debounce window.
        try await Task.sleep(for: .milliseconds(25))
        videoHost.layoutSubtreeIfNeeded()

        XCTAssertFalse(
            hasProgressIndicator(in: videoHost),
            "Resizing a loaded VideoThumbnailView must not flash a loading spinner."
        )
        XCTAssertTrue(
            hasLoadedVideoChroma(in: videoHost),
            "Resizing a loaded VideoThumbnailView must preserve the already-loaded video frame during debounce."
        )
    }

    private func makeOffscreenWindow<Content: View>(hosting host: NSHostingView<Content>, size: CGSize) -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderBack(nil)
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        return window
    }

    private func until(_ description: String, timeout: TimeInterval, _ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        guard condition() else {
            XCTFail("Timed out: \(description)")
            throw NSError(domain: "MediaThumbnailLoaderTests", code: 1)
        }
    }

    private func captureBitmap(of view: NSView) -> NSBitmapImageRep? {
        guard view.bounds.width > 0, view.bounds.height > 0,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    private func srgbColor(at point: CGPoint, in bitmap: NSBitmapImageRep, bounds: CGRect) -> NSColor? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let x = min(bitmap.pixelsWide - 1, max(0, Int((point.x / bounds.width * CGFloat(bitmap.pixelsWide)).rounded())))
        let y = min(bitmap.pixelsHigh - 1, max(0, Int((point.y / bounds.height * CGFloat(bitmap.pixelsHigh)).rounded())))
        return bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)
    }

    private func luminance(at point: CGPoint, in bitmap: NSBitmapImageRep, bounds: CGRect) -> CGFloat? {
        guard let color = srgbColor(at: point, in: bitmap, bounds: bounds) else { return nil }
        return 0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
    }

    private func hasContrastingCenterContent(in bitmap: NSBitmapImageRep, bounds: CGRect) -> Bool {
        guard let background = luminance(at: CGPoint(x: 30, y: 30), in: bitmap, bounds: bounds) else { return false }
        let centerX = bounds.midX
        let centerY = bounds.midY
        for dy in stride(from: CGFloat(-22), through: 22, by: 4) {
            for dx in stride(from: CGFloat(-22), through: 22, by: 4) {
                if let sample = luminance(at: CGPoint(x: centerX + dx, y: centerY + dy), in: bitmap, bounds: bounds),
                   abs(sample - background) > 0.15 {
                    return true
                }
            }
        }
        return false
    }

    private func accessibilityDescendants(of root: Any) -> [any NSAccessibilityProtocol] {
        var visited: Set<ObjectIdentifier> = []
        func collect(_ object: Any) -> [any NSAccessibilityProtocol] {
            guard let element = object as? any NSAccessibilityProtocol,
                  visited.insert(ObjectIdentifier(element)).inserted else { return [] }
            return [element] + (element.accessibilityChildren() ?? []).flatMap(collect)
        }
        return collect(root)
    }

    private func hasProgressIndicator(in view: NSView) -> Bool {
        if view is NSProgressIndicator { return true }
        if view.subviews.contains(where: { hasProgressIndicator(in: $0) }) { return true }
        return accessibilityDescendants(of: view).contains { $0.accessibilityRole() == .progressIndicator }
    }

    private func makeFixture() async throws -> (directory: URL, source: URL, cache: CacheManager) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("eucaly-media-thumbnail-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cache = CacheManager(diskCacheURL: directory.appendingPathComponent("Cache"))
        // Startup eviction owns a snapshot of its directory. Finish that work
        // before seeding a deliberate hit so this test controls the raced edge.
        await cache.waitForDiskIOForTests()
        return (directory, directory.appendingPathComponent("source.png"), cache)
    }

    private func thumbnail(color: NSColor) throws -> MediaThumbnailData {
        let image = NSImage(size: CGSize(width: 2, height: 2))
        image.lockFocus()
        color.setFill()
        NSBezierPath.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        image.unlockFocus()
        let tiff = try XCTUnwrap(image.tiffRepresentation)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: tiff))
        return MediaThumbnailData(image: image,
            pngData: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])))
    }
}

nonisolated private final class ThumbnailAsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock {
                if opened { return true }
                self.continuation = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }
    func open() {
        let pending = lock.withLock {
            opened = true
            defer { continuation = nil }
            return continuation
        }
        pending?.resume()
    }
}

nonisolated private final class ThumbnailReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
    var count: Int { lock.withLock { value } }
}

@MainActor
private final class MediaThumbnailHostModel: ObservableObject {
    @Published var url: URL
    @Published var size: CGSize

    init(url: URL, size: CGSize) {
        self.url = url
        self.size = size
    }
}

private struct ImageThumbnailHostView: View {
    @ObservedObject var model: MediaThumbnailHostModel

    var body: some View {
        ImageThumbnailView(url: model.url, size: model.size)
    }
}

private struct VideoThumbnailHostView: View {
    @ObservedObject var model: MediaThumbnailHostModel

    var body: some View {
        VideoThumbnailView(url: model.url, size: model.size)
    }
}
