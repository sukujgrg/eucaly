import AppKit
import CoreGraphics
import Foundation

actor PDFThumbnailCoordinator {
    static let shared = PDFThumbnailCoordinator()

    private nonisolated final class InFlightRequest {
        let id: UUID
        let task: Task<Void, Never>
        let cancelOperation: @Sendable () -> Void
        var waiters: [UUID: OneShotCompletion<PDFThumbnailRenderOutcome>]

        init(
            id: UUID,
            waiterID: UUID,
            waiterCompletion: OneShotCompletion<PDFThumbnailRenderOutcome>,
            task: Task<Void, Never>,
            cancelOperation: @escaping @Sendable () -> Void
        ) {
            self.id = id
            self.waiters = [waiterID: waiterCompletion]
            self.task = task
            self.cancelOperation = cancelOperation
        }
    }

    private let maxConcurrentRequests = 6
    private let maxQueuedRenderCount = 16
    private let renderQueue: OperationQueue
    private let documentCache: PDFThumbnailDocumentCache
    private var inFlight: [String: InFlightRequest] = [:]
    private let beforeRender: (@Sendable (URL, Int) -> Void)?
    private let onCancel: (@Sendable (URL, Int) -> Void)?

    init(
        beforeRender: (@Sendable (URL, Int) -> Void)? = nil,
        onCancel: (@Sendable (URL, Int) -> Void)? = nil
    ) {
        let renderQueue = OperationQueue()
        renderQueue.name = "eucaly.pdf-thumbnail-renderer"
        renderQueue.qualityOfService = .userInitiated
        renderQueue.maxConcurrentOperationCount = 1
        self.renderQueue = renderQueue
        self.beforeRender = beforeRender
        self.onCancel = onCancel
        documentCache = PDFThumbnailDocumentCache(renderQueue: renderQueue)
    }

    func thumbnail(for url: URL, pageIndex: Int, size: CGSize) async -> PDFThumbnailRenderOutcome {
        guard !Task.isCancelled else { return .busy }
        let requestSize = ThumbnailCacheSizing.quantizedSize(from: size)
        let normalizedURL = url.standardizedFileURL
        let revision = PDFSourceRevision.current(for: normalizedURL)
        let cacheKey = requestKey(
            url: normalizedURL,
            pageIndex: pageIndex,
            size: requestSize,
            revision: revision
        )

        let waiterID = UUID()
        let waiterCompletion = OneShotCompletion<PDFThumbnailRenderOutcome>()
        let requestID: UUID

        if let existing = inFlight[cacheKey] {
            existing.waiters[waiterID] = waiterCompletion
            requestID = existing.id
        } else {
            guard inFlight.count < maxConcurrentRequests else {
                return .busy
            }

            guard renderQueue.operationCount < maxQueuedRenderCount else {
                return .busy
            }

            let operation = PDFThumbnailRenderOperation(
                url: normalizedURL,
                revision: revision,
                pageIndex: pageIndex,
                size: requestSize,
                documentCache: documentCache,
                beforeRender: beforeRender,
                onCancel: onCancel
            )
            let id = UUID()
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else {
                    operation.cancel()
                    return
                }
                let outcome = await self.performThumbnail(
                    operation: operation,
                    url: normalizedURL,
                    revision: revision
                )
                await self.finishInFlight(cacheKey: cacheKey, requestID: id, outcome: outcome)
            }
            inFlight[cacheKey] = InFlightRequest(
                id: id,
                waiterID: waiterID,
                waiterCompletion: waiterCompletion,
                task: task,
                cancelOperation: { operation.cancel() }
            )
            requestID = id
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiterCompletion.setHandler { outcome in
                    continuation.resume(returning: outcome)
                }
            }
        } onCancel: {
            waiterCompletion.resolve(.busy)
            Task {
                await self.cancelWaiter(waiterID, cacheKey: cacheKey, requestID: requestID)
            }
        }
    }

    private func cancelWaiter(_ waiterID: UUID, cacheKey: String, requestID: UUID) {
        guard let entry = inFlight[cacheKey], entry.id == requestID else { return }
        entry.waiters.removeValue(forKey: waiterID)?.resolve(.busy)
        if entry.waiters.isEmpty {
            inFlight.removeValue(forKey: cacheKey)
            entry.cancelOperation()
            entry.task.cancel()
        }
    }

    private func finishInFlight(cacheKey: String, requestID: UUID, outcome: PDFThumbnailRenderOutcome) {
        guard let entry = inFlight[cacheKey], entry.id == requestID else { return }
        inFlight.removeValue(forKey: cacheKey)
        for waiter in entry.waiters.values {
            waiter.resolve(outcome)
        }
        entry.waiters.removeAll()
    }

    #if DEBUG
    func inFlightRequestCountForTests() -> Int {
        inFlight.count
    }

    func inFlightWaiterCountForTests() -> Int {
        inFlight.values.reduce(0) { $0 + $1.waiters.count }
    }
    #endif

    private func performThumbnail(
        operation: PDFThumbnailRenderOperation,
        url: URL,
        revision: PDFSourceRevision
    ) async -> PDFThumbnailRenderOutcome {
        let result = await withCheckedContinuation { continuation in
            operation.setCompletion { image in
                continuation.resume(returning: image)
            }
            renderQueue.addOperation(operation)
        }

        return PDFThumbnailRenderGate.finalize(
            result,
            wasCancelled: operation.isCancelled,
            capturedRevision: revision,
            currentRevision: PDFSourceRevision.current(for: url)
        )
    }

    private func requestKey(
        url: URL,
        pageIndex: Int,
        size: CGSize,
        revision: PDFSourceRevision
    ) -> String {
        let normalizedURL = url.standardizedFileURL.absoluteString
        let modificationPart = revision.modificationDate?.timeIntervalSinceReferenceDate ?? 0
        return "\(normalizedURL)|\(revision.size)|\(modificationPart)|\(pageIndex)|\(ThumbnailCacheSizing.sizePart(from: size))"
    }
}

nonisolated enum PDFThumbnailRenderGate {
    static func finalize(
        _ result: PDFThumbnailRenderResult?,
        wasCancelled: Bool,
        capturedRevision: PDFSourceRevision,
        currentRevision: PDFSourceRevision
    ) -> PDFThumbnailRenderOutcome {
        guard capturedRevision == currentRevision else {
            return .busy
        }
        guard let result else {
            return wasCancelled ? .busy : .failed
        }
        return .rendered(image: result.image, pngData: result.pngData, revision: capturedRevision)
    }
}

nonisolated struct PDFSourceRevision: Hashable, Sendable {
    let modificationDate: Date?
    let size: Int64

    /// For UI callers: blocking filesystem access runs on a background queue.
    static func currentAsync(for url: URL) async -> PDFSourceRevision {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: current(for: url))
            }
        }
    }

    fileprivate static func current(for url: URL) -> PDFSourceRevision {
        precondition(!Thread.isMainThread, "Read PDF source metadata off the main thread.")
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return PDFSourceRevision(
            modificationDate: attributes?[.modificationDate] as? Date,
            size: (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        )
    }
}

nonisolated struct PDFThumbnailRenderResult: Sendable {
    let image: NSImage
    let pngData: Data
}

// The serial render queue exclusively owns the documents and their access order.
nonisolated private final class PDFThumbnailDocumentCache: @unchecked Sendable {
    nonisolated private struct Key: Hashable {
        let url: URL
        let revision: PDFSourceRevision
    }

    private let maxCount = 4
    private let renderQueue: OperationQueue
    private var documents: [Key: CGPDFDocument] = [:]
    private var order: [Key] = []

    init(renderQueue: OperationQueue) {
        self.renderQueue = renderQueue
    }

    func document(for url: URL, revision: PDFSourceRevision) -> CGPDFDocument? {
        precondition(
            OperationQueue.current === renderQueue && renderQueue.maxConcurrentOperationCount == 1,
            "PDF document cache access must stay on its serial render queue."
        )
        let key = Key(url: url, revision: revision)
        if let cached = documents[key] {
            touch(key)
            return cached
        }

        removeEntries(for: url)

        while documents.count >= maxCount, let oldest = order.first {
            documents.removeValue(forKey: oldest)
            order.removeAll { $0 == oldest }
        }

        guard let document = CGPDFDocument(url as CFURL) else { return nil }
        documents[key] = document
        touch(key)
        return document
    }

    private func removeEntries(for url: URL) {
        let staleKeys = documents.keys.filter { $0.url == url }
        for staleKey in staleKeys {
            documents.removeValue(forKey: staleKey)
        }
        order.removeAll { $0.url == url }
    }

    private func touch(_ key: Key) {
        order.removeAll { $0 == key }
        order.append(key)
    }
}

nonisolated private final class PDFThumbnailRenderOperation: Operation, @unchecked Sendable {
    let url: URL
    let revision: PDFSourceRevision
    let pageIndex: Int
    let size: CGSize
    let documentCache: PDFThumbnailDocumentCache
    private let beforeRender: (@Sendable (URL, Int) -> Void)?
    private let onCancel: (@Sendable (URL, Int) -> Void)?
    private let completion = OneShotCompletion<PDFThumbnailRenderResult?>()

    init(
        url: URL,
        revision: PDFSourceRevision,
        pageIndex: Int,
        size: CGSize,
        documentCache: PDFThumbnailDocumentCache,
        beforeRender: (@Sendable (URL, Int) -> Void)? = nil,
        onCancel: (@Sendable (URL, Int) -> Void)? = nil
    ) {
        self.url = url
        self.revision = revision
        self.pageIndex = pageIndex
        self.size = size
        self.documentCache = documentCache
        self.beforeRender = beforeRender
        self.onCancel = onCancel
    }

    func setCompletion(_ handler: @escaping (PDFThumbnailRenderResult?) -> Void) {
        completion.setHandler(handler)
    }

    override func cancel() {
        super.cancel()
        if completion.resolve(nil) {
            onCancel?(url, pageIndex)
        }
    }

    override func main() {
        guard !isCancelled else {
            completion.resolve(nil)
            return
        }

        beforeRender?(url, pageIndex)

        guard !isCancelled else {
            completion.resolve(nil)
            return
        }

        guard let document = documentCache.document(for: url, revision: revision) else {
            completion.resolve(nil)
            return
        }

        let image = autoreleasepool {
            renderThumbnail(document: document)
        }

        guard !isCancelled else {
            completion.resolve(nil)
            return
        }

        completion.resolve(image)
    }

    private func renderThumbnail(document: CGPDFDocument) -> PDFThumbnailRenderResult? {
        guard
            size.width > 0,
            size.height > 0,
            let page = document.page(at: pageIndex + 1)
        else {
            return nil
        }

        let pageBounds = PDFPageDisplayGeometry.cropBoxDisplayBounds(for: page)
        guard pageBounds.width > 0, pageBounds.height > 0 else { return nil }

        let fitScale = min(size.width / pageBounds.width, size.height / pageBounds.height)
        let outputSize = CGSize(
            width: max(1, pageBounds.width * fitScale),
            height: max(1, pageBounds.height * fitScale)
        )
        let scale: CGFloat = 2
        let pixelWidth = max(1, Int((outputSize.width * scale).rounded()))
        let pixelHeight = max(1, Int((outputSize.height * scale).rounded()))
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        guard
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            )
        else {
            return nil
        }

        let bitmapBounds = CGRect(origin: .zero, size: outputSize)
        context.scaleBy(x: scale, y: scale)
        context.setFillColor(NSColor.white.cgColor)
        context.fill(bitmapBounds)

        let transform = page.getDrawingTransform(
            .cropBox,
            rect: bitmapBounds,
            rotate: 0,
            preserveAspectRatio: true
        )
        context.concatenate(transform)
        context.drawPDFPage(page)

        guard let cgImage = context.makeImage() else { return nil }
        let image = NSImage(cgImage: cgImage, size: outputSize)
        let bitmap = NSBitmapImageRep(cgImage: cgImage)
        guard let pngData = bitmap.representation(using: .png, properties: [:]) else {
            return nil
        }

        return PDFThumbnailRenderResult(image: image, pngData: pngData)
    }
}
