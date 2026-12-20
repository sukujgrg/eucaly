@preconcurrency import AVFoundation
import CoreImage
import IOSurface
import ImageIO

nonisolated enum MediaSlot: Int, Hashable, Comparable, Sendable {
    case foreground = 0
    case background = 1

    static func < (lhs: MediaSlot, rhs: MediaSlot) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

@MainActor
final class OutputMediaFrameBroker {
    private final class ActiveBroker {
        var players: [ObjectIdentifier: NetworkVideoFrameLease] = [:]
        var requested: [MediaSlot: OutputPreparedMedia.Key] = [:]
        var pictures: [MediaSlot: NetworkFrameResource] = [:]
        var plan: NetworkMediaFrameClock.Plan?
    }

    private enum State {
        case running(ActiveBroker)
        case stopped
    }

    private let generation: UUID
    private let clock: NetworkMediaFrameClock
    private let prepared = OutputPreparedMedia()
    private let failure: @MainActor (String) -> Void
    private var state: State = .running(ActiveBroker())

    init(generation: UUID, deliver: @escaping @Sendable (NetworkMediaSubmission) -> Void, failure: @escaping @MainActor (String) -> Void) {
        self.generation = generation; self.failure = failure
        clock = NetworkMediaFrameClock(deliver: deliver) { clock, version, reason in
            Task { @MainActor in
                guard clock.acceptsFailure(version: version) else { return }
                failure(reason)
            }
        }
    }
    func update(_ snapshot: OutputContentSnapshot, profile: OutputProfile, runtime: OutputMediaRuntime,
                keyMode: NetworkOutputSettings.KeyMode = .alpha, keyColour: OutputColour = .chromaGreen) {
        guard case .running(let active) = state else { return }
        let supported = !snapshot.visible || (snapshot.localMedia.map(OutputContentClassifier.supportsNetworkOutput) ?? true)
        let slide = snapshot.visible && supported ? snapshot.localMedia : nil
        // Workspace snapshots must carry their explicit load's accepted bytes.
        // URL-only requests are retained for standalone preparation/probe callers.
        if snapshot.source != nil, let slide, case .pdf = slide.content, snapshot.acceptedPDF == nil {
            failure("Network output could not prepare the accepted PDF. Load the PDF to Current again."); return
        }
        let media = slide.map { OutputContentClassifier.mode(for: $0) == .media } ?? false
        let background = profile.background
        let showBackground = supported && background.visible && (!snapshot.visible ? background.whenHidden : media ? background.whenMediaShown : background.whenTextShown)
        let backgroundURL = showBackground ? runtime.backgroundURL(for: profile) : nil
        let foregroundKey: OutputPreparedMedia.Key?
        let isVideoSlide: Bool
        if let slide {
            switch slide.content {
            case .image(let url):
                foregroundKey = .init(
                    url: url,
                    page: nil,
                    identity: "\(snapshot.source?.uuidString ?? ""):\(slide.id):\(snapshot.revision)",
                    loadIdentity: "\(snapshot.source?.uuidString ?? ""):\(snapshot.documentRevision)"
                )
                isVideoSlide = false
            case .pdf(let url, let pageIndex):
                foregroundKey = .init(
                    url: url,
                    page: pageIndex,
                    identity: "\(snapshot.source?.uuidString ?? ""):\(slide.id):\(snapshot.revision)",
                    acceptedPDF: snapshot.acceptedPDF
                )
                isVideoSlide = false
            case .video:
                foregroundKey = nil
                isVideoSlide = true
            case .lyrics, .capturedWindow:
                foregroundKey = nil
                isVideoSlide = false
            }
        } else {
            foregroundKey = nil
            isVideoSlide = false
        }
        let backgroundKey = backgroundURL.flatMap { OutputMediaRuntime.isVideo($0) ? nil : OutputPreparedMedia.Key(url: $0, page: nil, identity: "\(snapshot.source?.uuidString ?? ""):\(profile.id):\(snapshot.revision)") }
        var required: Set<ObjectIdentifier> = []
        func source(_ player: AVPlayer?) -> NetworkVideoFrameLease? {
            guard let player else { return nil }
            let key = ObjectIdentifier(player); required.insert(key)
            if let old = active.players[key], old.item === player.currentItem { return old }
            active.players[key]?.release()
            let value = runtime.networkVideoFrames.acquire(player); active.players[key] = value; return value
        }
        let foregroundVideo = source(isVideoSlide ? runtime.program : nil)
        let backgroundVideo = source(backgroundURL.map(OutputMediaRuntime.isVideo) == true ? runtime.backgroundPlayer(for: profile) : nil)
        for key in Array(active.players.keys) where !required.contains(key) { active.players.removeValue(forKey: key)?.release() }
        request(foregroundKey, slot: .foreground, active: active)
        request(backgroundKey, slot: .background, active: active)
        let request = NetworkRenderAdmission.request(generation: generation, content: snapshot.current,
            profile: profile, visible: snapshot.visible && supported,
            foregroundFill: isVideoSlide && runtime.programFill, keyMode: keyMode, keyColour: keyColour)
        guard request.isValid else { failure("Network output render state exceeds the supported limits."); return }
        active.plan = .init(request: request, foregroundVideo: foregroundVideo, backgroundVideo: backgroundVideo)
        refreshPlan(active)
    }
    private func request(_ key: OutputPreparedMedia.Key?, slot: MediaSlot, active: ActiveBroker) {
        guard active.requested[slot] != key else { return }
        let previous = active.requested[slot]
        if key == nil || previous?.url != key?.url || previous?.page != key?.page || previous?.acceptedPDF != key?.acceptedPDF {
            active.pictures[slot] = nil
        }
        active.requested[slot] = key
        prepared.request(key, slot: slot) { [weak self] key, frame, error in
            Task { @MainActor [weak self] in
                guard let self, case .running(let active) = self.state, active.requested[slot] == key else { return }
                if let error { self.failure(error); return }
                active.pictures[slot] = frame
                self.refreshPlan(active)
            }
        }
    }
    private func refreshPlan(_ active: ActiveBroker) {
        guard var plan = active.plan else { return }
        plan.foreground = active.pictures[.foreground]
        plan.background = active.pictures[.background]
        clock.update(plan)
    }
    func stop() {
        guard case .running(let active) = state else { return }
        state = .stopped
        clock.stop(); prepared.stop()
        for source in active.players.values { source.release() }
        active.players.removeAll(); active.pictures.removeAll(); active.requested.removeAll(); active.plan = nil
    }
    func forceNextFrame() { clock.forceNextFrame() }
}

/// Timer callbacks coalesce on a dedicated queue. Host-side handoff is latest
/// only; the supervisor retains one pending and one in-flight pair of buffers.
nonisolated final class NetworkMediaFrameClock: @unchecked Sendable {
    struct Plan: Sendable {
        var request: NetworkMediaRenderRequest
        var foregroundVideo: NetworkVideoFrameLease?
        var backgroundVideo: NetworkVideoFrameLease?
        var foreground: NetworkFrameResource?
        var background: NetworkFrameResource?
    }
    private nonisolated enum ClockState {
        case idle
        case active(plan: Plan, version: UInt64)
        case failed(version: UInt64)
        case stopped
    }
    typealias Picture = (foreground: NetworkFrameResource?, background: NetworkFrameResource?)
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.suku.eucaly.network.media-clock", qos: .userInitiated)
    private var state: ClockState = .idle
    private var nextPlanVersion: UInt64 = 0
    private var timer: DispatchSourceTimer?
    private var revision: UInt64 = 0
    private var previousRequest: NetworkMediaRenderRequest?
    private var previousForeground: NetworkFrameResource?
    private var previousBackground: NetworkFrameResource?
    private let deliver: @Sendable (NetworkMediaSubmission) -> Void
    private let failure: @Sendable (NetworkMediaFrameClock, UInt64, String) -> Void
    private let read: @Sendable (Plan) throws -> Picture
    init(read: @escaping @Sendable (Plan) throws -> Picture = {
        (try $0.foregroundVideo?.latest() ?? $0.foreground, try $0.backgroundVideo?.latest() ?? $0.background)
    }, deliver: @escaping @Sendable (NetworkMediaSubmission) -> Void,
         failure: @escaping @Sendable (NetworkMediaFrameClock, UInt64, String) -> Void) {
        self.read = read; self.deliver = deliver; self.failure = failure
        queue.async { [self] in
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / 30), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.tick() }; self.timer = timer; timer.resume()
        }
    }
    func update(_ plan: Plan) {
        lock.withLock {
            switch state {
            case .stopped:
                break
            case .idle, .active, .failed:
                nextPlanVersion &+= 1
                state = .active(plan: plan, version: nextPlanVersion)
            }
        }
    }
    func acceptsFailure(version: UInt64) -> Bool {
        lock.withLock {
            if case .failed(let failedVersion) = state { return failedVersion == version }
            return false
        }
    }
    func forceNextFrame() { queue.async { [self] in previousRequest = nil; tick() } }
    func stop() {
        lock.withLock { state = .stopped }
        queue.async { [self] in timer?.cancel(); timer = nil; previousForeground = nil; previousBackground = nil }
    }
    private func tick() {
        let currentPlan: (Plan, UInt64)? = lock.withLock {
            guard case .active(let plan, let version) = state else { return nil }
            return (plan, version)
        }
        guard let (value, version) = currentPlan else { return }
        do {
            let (foreground, background) = try read(value)
            var request = value.request; request.foreground = foreground != nil; request.background = background != nil
            request.foregroundGeometry = foreground?.geometry; request.backgroundGeometry = background?.geometry
            request.foregroundInput = foreground?.input ?? .init(); request.backgroundInput = background?.input ?? .init()
            guard request != previousRequest || foreground !== previousForeground || background !== previousBackground else { return }
            let submission: NetworkMediaSubmission? = lock.withLock {
                // Commit the cache only with the admitted plan. A superseded tick
                // must not suppress the replacement plan's identical first frame.
                guard case .active(_, let activeVersion) = state, activeVersion == version else { return nil }
                previousRequest = request; previousForeground = foreground; previousBackground = background
                revision &+= 1
                let stamped = NetworkMediaRenderRequest(
                    generation: request.generation, revision: revision, contentEpoch: request.contentEpoch, text: request.text,
                    foreground: request.foreground, background: request.background, foregroundFill: request.foregroundFill,
                    backgroundFill: request.backgroundFill, dimming: request.dimming, colour: request.colour,
                    foregroundGeometry: request.foregroundGeometry, backgroundGeometry: request.backgroundGeometry,
                    foregroundInput: request.foregroundInput, backgroundInput: request.backgroundInput,
                    producedAtNanoseconds: DispatchTime.now().uptimeNanoseconds)
                return NetworkMediaSubmission(request: stamped, foreground: foreground, background: background)
            }
            if let submission { deliver(submission) }
        } catch {
            let current = lock.withLock { () -> Bool in
                guard case .active(_, let activeVersion) = state, activeVersion == version else { return false }
                // Quiesce this failed plan while its main-actor callback is queued.
                // A newer Current can replace it before that callback is delivered.
                state = .failed(version: version)
                return true
            }
            let message = (error as? NetworkVideoFrameSource.Failure)?.userFacingMessage
                ?? "Network output could not read the shared video frame. Choose Retry."
            if current { failure(self, version, message) }
        }
    }
}

/// One preparation worker, two latest slots, two retained static pictures.
/// Rapid navigation cannot enqueue an unbounded set of PDF/image decoders.
nonisolated final class OutputPreparedMedia: @unchecked Sendable {
    struct Key: Equatable, Sendable {
        let url: URL
        let page: Int?
        let identity: String
        // Explicit Current loads must refresh image bytes even if a writer
        // preserves the path, inode, timestamp and size. Ordinary composition
        // revisions retain their prepared image instead of decoding again.
        let loadIdentity: String?
        let acceptedPDF: AcceptedPDFSource?
        init(url: URL, page: Int?, identity: String, acceptedPDF: AcceptedPDFSource? = nil, loadIdentity: String? = nil) {
            self.url = url; self.page = page; self.identity = identity; self.acceptedPDF = acceptedPDF; self.loadIdentity = loadIdentity
        }
    }
    private struct Work: Sendable { let key: Key; let result: @Sendable (Key, NetworkFrameResource?, String?) -> Void }
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.suku.eucaly.network.prepare-media", qos: .userInitiated)
    private var pending: [MediaSlot: Work] = [:]
    private var scheduled = false
    private struct Cache {
        let url: URL
        let page: Int?
        let sourceID: UUID?
        let modified: Date?
        let size: UInt64
        let fileNumber: UInt64?
        let loadIdentity: String?
        let frame: NetworkFrameResource
    }
    private var cache: [MediaSlot: Cache] = [:] // Preparation queue only, at most two entries.
    private var stopped = false
    func request(_ key: Key?, slot: Int, result: @escaping @Sendable (Key, NetworkFrameResource?, String?) -> Void) {
        guard let mediaSlot = MediaSlot(rawValue: slot) else { return }
        request(key, slot: mediaSlot, result: result)
    }
    func request(_ key: Key?, slot: MediaSlot, result: @escaping @Sendable (Key, NetworkFrameResource?, String?) -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return }
        pending[slot] = key.map { Work(key: $0, result: result) }
        guard !scheduled, !pending.isEmpty else { return }
        scheduled = true; queue.async { [self] in drain() }
    }
    func stop() { lock.lock(); stopped = true; pending.removeAll(); lock.unlock(); queue.async { [self] in cache.removeAll() } }
    private func drain() {
        while true {
            lock.lock()
            guard !stopped, let slot = pending.keys.min(), let work = pending.removeValue(forKey: slot) else {
                scheduled = false; lock.unlock(); return
            }
            lock.unlock()
            autoreleasepool {
                do {
                    let sourceID = work.key.acceptedPDF?.id
                    // Accepted PDFs remain usable after replacement/deletion.
                    // Only unpinned image/probe inputs consult the live path.
                    let attributes = sourceID == nil ? try FileManager.default.attributesOfItem(atPath: work.key.url.path) : [:]
                    let modified = attributes[.modificationDate] as? Date, size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
                    let fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
                    if let cached = cache[slot], cached.url == work.key.url, cached.page == work.key.page,
                       cached.sourceID == sourceID, cached.modified == modified, cached.size == size,
                       cached.fileNumber == fileNumber, cached.loadIdentity == work.key.loadIdentity {
                        work.result(work.key, cached.frame, nil)
                    } else {
                        let frame = try Self.prepare(work.key)
                        cache[slot] = .init(url: work.key.url, page: work.key.page, sourceID: sourceID, modified: modified, size: size,
                                            fileNumber: fileNumber, loadIdentity: work.key.loadIdentity, frame: frame)
                        work.result(work.key, frame, nil)
                    }
                }
                catch { work.result(work.key, nil, "Network output could not prepare the selected image or PDF page.") }
            }
        }
    }
    private static let toneMapContext = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!])

    private static func toneMappedStillIfNeeded(_ image: CGImage) -> CGImage {
        guard let space = image.colorSpace,
              CGColorSpaceIsPQBased(space) || CGColorSpaceIsHLGBased(space) || CGColorSpaceUsesITUR_2100TF(space) else {
            return image
        }
        let ciImage = CIImage(cgImage: image)
        guard let maxFilter = CIFilter(name: "CIAreaMaximum", parameters: [
            kCIInputImageKey: ciImage,
            kCIInputExtentKey: CIVector(cgRect: ciImage.extent)
        ]), let maxOutput = maxFilter.outputImage else { return image }
        var pixel = [Float](repeating: 0, count: 4)
        toneMapContext.render(maxOutput, toBitmap: &pixel, rowBytes: 16,
                              bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                              format: .RGBAf, colorSpace: nil)
        let peak = max(pixel[0], max(pixel[1], pixel[2]))
        guard peak > 1.0 else { return image }
        guard let toneMap = CIFilter(name: "CIToneMapHeadroom", parameters: [
            kCIInputImageKey: ciImage,
            "inputSourceHeadroom": Double(peak),
            "inputTargetHeadroom": 1.0
        ]), let output = toneMap.outputImage,
              let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let rendered = toneMapContext.createCGImage(output, from: ciImage.extent, format: .RGBA8, colorSpace: srgb) else {
            return image
        }
        return rendered
    }

    static func prepare(_ key: Key) throws -> NetworkFrameResource {
        let scoped = key.acceptedPDF == nil && key.url.startAccessingSecurityScopedResource()
        defer { if scoped { key.url.stopAccessingSecurityScopedResource() } }
        let image: CGImage?
        let page: CGPDFPage?
        let sourceSize: CGSize
        if let index = key.page {
            let document: CGPDFDocument?
            if let source = key.acceptedPDF {
                guard source.url == key.url.standardizedFileURL else { throw NetworkHelperWire.Failure.unavailable }
                document = source.makeDocument()
            } else { document = CGPDFDocument(key.url as CFURL) }
            guard let document, let selected = document.page(at: index + 1) else { throw NetworkHelperWire.Failure.unavailable }
            page = selected; image = nil
            let box = selected.getBoxRect(.cropBox)
            sourceSize = abs(selected.rotationAngle) % 180 == 90 ? .init(width: box.height, height: box.width) : box.size
        } else {
            guard let source = CGImageSourceCreateWithURL(key.url as CFURL, nil), let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 3840, kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary) else { throw NetworkHelperWire.Failure.unavailable }
            let preparedImage = toneMappedStillIfNeeded(decoded)
            image = preparedImage; page = nil; sourceSize = .init(width: preparedImage.width, height: preparedImage.height)
        }
        guard sourceSize.width.isFinite, sourceSize.height.isFinite, sourceSize.width > 0, sourceSize.height > 0 else { throw NetworkHelperWire.Failure.invalidSurface }
        // PDF points are vector coordinates, not pixels. Rasterize for the fixed
        // output canvas; bitmap images retain their existing downsampling limit.
        let scale = page != nil
            ? min(CGFloat(NetworkHelperWire.width) / sourceSize.width, CGFloat(NetworkHelperWire.height) / sourceSize.height)
            : min(1, 3840 / max(sourceSize.width, sourceSize.height))
        let width = max(1, Int(sourceSize.width * scale)), height = max(1, Int(sourceSize.height * scale))
        let stride = ((width * 4 + 63) / 64) * 64
        guard let surface = IOSurface(properties: [.width: width, .height: height, .bytesPerElement: 4,
            .bytesPerRow: stride, .allocSize: stride * height, .pixelFormat: 0x42475241]),
              let context = CGContext(data: surface.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: stride, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) else { throw NetworkHelperWire.Failure.unavailable }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.clear(rect)
        if let image { context.draw(image, in: rect) }
        if let page {
            context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(rect)
            // CGPDFPage's drawing transform does not magnify beyond 1×.
            // Scale the context explicitly before normalizing crop/rotation.
            context.scaleBy(x: scale, y: scale)
            context.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: sourceSize), rotate: 0, preserveAspectRatio: true))
            context.drawPDFPage(page)
        }
        let opaque = page != nil || image.map { [.none, .noneSkipFirst, .noneSkipLast].contains($0.alphaInfo) } == true
        return .init(surface: surface, opaque: opaque)
    }
}
