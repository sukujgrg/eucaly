import ScreenCaptureKit
import Combine
import AppKit
import CoreGraphics
import CoreVideo

/// Operator notices stay on controls, including when the affected source is
/// shared by several outputs/workspaces. Program rendering never shows them.
nonisolated struct WindowCaptureIssue: Sendable {
    let workspaceID: UUID?
    let windowID: CGWindowID?
    let message: String
}

nonisolated protocol WindowCaptureFrameRateConsumer: AnyObject {
    func setFrameRate(_ frameRate: Int)
}

@MainActor
protocol WindowCaptureStreamHandle: AnyObject {
    var scStream: SCStream? { get }
    func addOutput(_ output: SharedCaptureOutput, sampleHandlerQueue: DispatchQueue) throws
    func startCapture() async throws
    func stopCapture() async throws
    func updateFrameRate(_ frameRate: Int) async throws
}

@MainActor
private final class SystemWindowCaptureStream: WindowCaptureStreamHandle {
    let stream: SCStream
    private let config: SCStreamConfiguration
    var scStream: SCStream? { stream }

    init(filter: SCContentFilter, frameRate: Int, delegate: SCStreamDelegate) {
        let info = SCShareableContent.info(for: filter)
        let config = SCStreamConfiguration()
        let sourceScale = max(Double(info.pointPixelScale), 1.0)
        let sourceWidth = max(1, Int((info.contentRect.width * sourceScale).rounded(.up)))
        let sourceHeight = max(1, Int((info.contentRect.height * sourceScale).rounded(.up)))
        let scaleDown = max(
            Double(sourceWidth) / 3840.0,
            Double(sourceHeight) / 2160.0,
            1.0
        )
        config.width = max(1, Int((Double(sourceWidth) / scaleDown).rounded(.down)))
        config.height = max(1, Int((Double(sourceHeight) / scaleDown).rounded(.down)))
        // Display the captured IOSurface directly through Core Animation.
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(frameRate))
        config.queueDepth = 6
        config.showsCursor = true
        config.captureResolution = .best
        config.scalesToFit = true
        config.preservesAspectRatio = true
        self.config = config
        self.stream = SCStream(filter: filter, configuration: config, delegate: delegate)
    }

    func addOutput(_ output: SharedCaptureOutput, sampleHandlerQueue: DispatchQueue) throws {
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: sampleHandlerQueue)
    }

    func startCapture() async throws {
        try await stream.startCapture()
    }

    func stopCapture() async throws {
        try await stream.stopCapture()
    }

    func updateFrameRate(_ frameRate: Int) async throws {
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(frameRate))
        try await stream.updateConfiguration(config)
    }
}

/// One latest-value configuration lane per stream lifetime. Stream startup and
/// shutdown stay separate from this lane; an update never recreates approval or
/// changes its consumers. The injected async boundary also permits isolated tests.
@MainActor
final class WindowCaptureFrameRateUpdates {
    @MainActor private final class Capture {
        private enum State {
            case awaitingStart(applied: Int, requested: Int)
            case idle(applied: Int)
            case applying(applied: Int, requested: Int, task: Task<Void, Never>)
            case failed(applied: Int, failedRate: Int)
            case stopped
        }

        private let updateConsumers: @MainActor (Int) -> Void
        private let applyConfiguration: @MainActor (Int) async throws -> Void
        private let failure: @MainActor (Error) -> Void
        private var state: State

        init(initial: Int, updateConsumers: @escaping @MainActor (Int) -> Void,
             applyConfiguration: @escaping @MainActor (Int) async throws -> Void,
             failure: @escaping @MainActor (Error) -> Void) {
            state = .awaitingStart(applied: initial, requested: initial)
            self.updateConsumers = updateConsumers
            self.applyConfiguration = applyConfiguration
            self.failure = failure
        }

        func request(_ value: Int) {
            switch state {
            case .stopped:
                return
            case .awaitingStart(let applied, let requested):
                guard requested != value else { return }
                state = .awaitingStart(applied: applied, requested: value)
                updateConsumers(value)
            case .idle(let applied):
                guard applied != value else { return }
                updateConsumers(value)
                startDrain(applied: applied, requested: value)
            case .applying(let applied, let requested, let task):
                guard requested != value else { return }
                state = .applying(applied: applied, requested: value, task: task)
                updateConsumers(value)
            case .failed(let applied, let failedRate):
                guard failedRate != value else { return }
                updateConsumers(value)
                if value == applied {
                    state = .idle(applied: applied)
                } else {
                    startDrain(applied: applied, requested: value)
                }
            }
        }

        func didStart() {
            guard case .awaitingStart(let applied, let requested) = state else { return }
            if requested == applied {
                state = .idle(applied: applied)
            } else {
                startDrain(applied: applied, requested: requested)
            }
        }

        private func startDrain(applied: Int, requested: Int) {
            let task = Task { [weak self] in
                guard let self else { return }
                await self.drain()
            }
            state = .applying(applied: applied, requested: requested, task: task)
        }

        private func drain() async {
            while case .applying(let applied, let requested, let task) = state {
                guard requested != applied else {
                    state = .idle(applied: applied)
                    return
                }
                do {
                    try await applyConfiguration(requested)
                    guard case .applying(_, let latestRequested, _) = state else { return }
                    if latestRequested == requested {
                        state = .idle(applied: requested)
                        return
                    }
                    state = .applying(applied: requested, requested: latestRequested, task: task)
                } catch {
                    guard case .applying(let currentApplied, let latestRequested, _) = state else { return }
                    // A superseded request's failure cannot describe the latest
                    // selection. Try only that latest selection, never a backlog.
                    if requested == latestRequested {
                        state = .failed(applied: currentApplied, failedRate: requested)
                        failure(error)
                        return
                    }
                    state = .applying(applied: currentApplied, requested: latestRequested, task: task)
                }
            }
        }

        @discardableResult func stop() -> Task<Void, Never>? {
            let pending: Task<Void, Never>?
            if case .applying(_, _, let task) = state { pending = task } else { pending = nil }
            state = .stopped
            pending?.cancel()
            return pending
        }
    }

    private var captures: [UUID: Capture] = [:]
    private(set) var preferredFrameRate = 60

    func setPreferredFrameRate(_ value: Int) {
        let rate = WindowCaptureFrameRate.normalized(value)
        guard preferredFrameRate != rate else { return }
        preferredFrameRate = rate
        for capture in captures.values { capture.request(rate) }
    }

    func add(_ generation: UUID, initialFrameRate: Int,
             updateConsumers: @escaping @MainActor (Int) -> Void,
             applyConfiguration: @escaping @MainActor (Int) async throws -> Void,
             failure: @escaping @MainActor (Error) -> Void) {
        captures.removeValue(forKey: generation)?.stop()
        let capture = Capture(initial: initialFrameRate, updateConsumers: updateConsumers,
                              applyConfiguration: applyConfiguration, failure: failure)
        captures[generation] = capture
        capture.request(preferredFrameRate)
    }

    func didStart(_ generation: UUID) { captures[generation]?.didStart() }
    @discardableResult func remove(_ generation: UUID) -> Task<Void, Never>? {
        captures.removeValue(forKey: generation)?.stop()
    }
    func removeAll() {
        for capture in captures.values { capture.stop() }
        captures.removeAll()
    }
}

final class ScreenCaptureManager: NSObject, ObservableObject {
    static let shared = ScreenCaptureManager()

    // MARK: - Properties
    private struct ActiveCapture {
        let stream: any WindowCaptureStreamHandle
        let fanout: SharedCaptureOutput
        let start: Task<Void, Error>
        let generation: UUID
    }
    private struct SelectionRelease {
        let generation: UUID
        let isRetained: @MainActor (CGWindowID) -> Bool
    }
    private struct PickerPresentation {
        let request: WindowCapturePickerRouting.Request
        let observer: WindowCapturePickerObserver
        let replacementProblem: @MainActor () -> String?
    }

    private let sampleQueue = DispatchQueue(label: "eucaly.window-capture.sample", qos: .userInitiated)
    @MainActor let frameRateUpdates = WindowCaptureFrameRateUpdates()
    @MainActor var preferredFrameRate: Int {
        get { frameRateUpdates.preferredFrameRate }
        set { frameRateUpdates.setPreferredFrameRate(newValue) }
    }
    @MainActor private var activeStreams: [CGWindowID: ActiveCapture] = [:]
    @MainActor private var captureFilters: [CGWindowID: SCContentFilter] = [:]
    @MainActor @Published var windows: [CapturedWindow] = []
    @MainActor let windowPickerSelections = PassthroughSubject<WindowCapturePickerRouting.Selection, Never>()
    @MainActor let issues = PassthroughSubject<WindowCaptureIssue, Never>()
    @MainActor private var pickerPresentation: PickerPresentation?
    @MainActor private var pickerDriver: any WindowCapturePickerPresenting = SystemWindowCapturePicker()
    @MainActor private var pickerWindowResolver: @MainActor (SCContentFilter) -> [CapturedWindow] = { filter in
        filter.includedWindows.compactMap { ScreenCaptureManager.capturedWindow(from: $0) }
    }
    @MainActor private var streamFactory: (@MainActor (SCContentFilter, Int, SCStreamDelegate) -> any WindowCaptureStreamHandle)?
    @MainActor private var selectionGeneration = UUID()
    @MainActor private var pendingSelectionReleases: [CGWindowID: SelectionRelease] = [:]
    @MainActor private var availabilityMonitorTask: Task<Void, Never>?
    private let captureConsumerCount: (@MainActor (CGWindowID) -> Int)?

    // MARK: - Data Model
    struct CapturedWindow: Identifiable {
        let id: CGWindowID
        let windowID: CGWindowID
        let title: String
        let appName: String
        let appBundleIdentifier: String?
        let frame: CGRect
    }

    override init() {
        captureConsumerCount = nil
        super.init()
    }

    /// Isolated lifetime checks can provide consumer counts without opening a
    /// picker or constructing a permission-requiring SCStream.
    init(captureConsumerCount: @escaping @MainActor (CGWindowID) -> Int) {
        self.captureConsumerCount = captureConsumerCount
        super.init()
    }

    @MainActor
    init(pickerDriver: any WindowCapturePickerPresenting,
         resolvePickedWindows: @escaping @MainActor (SCContentFilter) -> [CapturedWindow],
         captureConsumerCount: (@MainActor (CGWindowID) -> Int)? = nil,
         streamFactory: (@MainActor (SCContentFilter, Int, SCStreamDelegate) -> any WindowCaptureStreamHandle)? = nil) {
        self.captureConsumerCount = captureConsumerCount
        super.init()
        self.pickerDriver = pickerDriver
        pickerWindowResolver = resolvePickedWindows
        self.streamFactory = streamFactory
    }

    // MARK: - Picker
    @MainActor
    @discardableResult
    func presentWindowPicker(workspaceID: UUID,
                             replacementProblem: @escaping @MainActor () -> String? = { nil }) -> Bool {
        // Opening the single-stream picker may replace system approval. Protect
        // accepted output before presenting it, rather than discovering the
        // conflict after it has already interrupted another workspace.
        if let message = replacementProblem() {
            issues.send(.init(workspaceID: workspaceID, windowID: nil, message: message))
            return false
        }
        guard beginPickerRequest(workspaceID: workspaceID, replacementProblem: replacementProblem) != nil,
              let presentation = pickerPresentation else {
            issues.send(.init(workspaceID: workspaceID, windowID: nil,
                              message: "Finish or cancel the open Pick Window request before picking a window for this workspace."))
            return false
        }
        pickerDriver.present(observer: presentation.observer)
        return true
    }

    @MainActor
    @discardableResult
    func beginPickerRequest(workspaceID: UUID,
                            replacementProblem: @escaping @MainActor () -> String? = { nil }) -> WindowCapturePickerRouting.Request? {
        // SCContentSharingPicker supplies no presentation ID. Do not supersede
        // an unresolved request, even after its terminal callback is queued.
        guard pickerPresentation == nil else { return nil }
        let request = WindowCapturePickerRouting.Request(workspaceID: workspaceID)
        let observer = WindowCapturePickerObserver(request: request) { [weak self] request, event in
            Task { @MainActor [weak self] in
                await self?.handlePickerEvent(event, for: request)
            }
        }
        pickerPresentation = .init(request: request, observer: observer, replacementProblem: replacementProblem)
        selectionGeneration = UUID()
        pendingSelectionReleases.removeAll()
        return request
    }

    @MainActor
    var pendingPickerRequest: WindowCapturePickerRouting.Request? { pickerPresentation?.request }

    @MainActor
    func acceptsPickerSelection(for request: WindowCapturePickerRouting.Request?) -> Bool {
        guard let request, let presentation = pickerPresentation, presentation.request == request else { return false }
        if let message = presentation.replacementProblem() {
            finishPickerRequest(request)
            reconcileIdleResources()
            issues.send(.init(workspaceID: request.workspaceID, windowID: nil, message: message))
            return false
        }
        return true
    }

    @MainActor
    private func finishPickerRequest(_ request: WindowCapturePickerRouting.Request) {
        guard let presentation = pickerPresentation, presentation.request == request else { return }
        pickerPresentation = nil
        presentation.observer.invalidate()
        pickerDriver.remove(observer: presentation.observer)
    }

    @MainActor
    private func handlePickerEvent(_ event: WindowCapturePickerObserver.Event,
                                   for request: WindowCapturePickerRouting.Request) async {
        guard pendingPickerRequest == request else { return }
        switch event {
        case .selection(let filter):
            await updatePickedWindows(pickerWindowResolver(filter), filter: filter, request: request)
        case .cancelled:
            // Cancellation preserves the previously approved shared source.
            finishPickerRequest(request)
            reconcileIdleResources()
        case .failed(let error):
            finishPickerRequest(request)
            issues.send(.init(workspaceID: request.workspaceID, windowID: nil,
                              message: ScreenCaptureError.pickerFailed(error).localizedDescription))
            reconcileIdleResources()
            NSLog("ScreenCapture picker failed to start: %@", error.localizedDescription)
        }
    }

    @MainActor
    private func reportCaptureFailure(_ error: Error, windowID: CGWindowID) {
        issues.send(.init(workspaceID: nil, windowID: windowID,
                          message: "The picked window could not be captured: \(error.localizedDescription) Pick the window again after releasing its current output."))
    }

    @MainActor
    func releaseUnusedWindowSelection(isRetained: @escaping @MainActor (CGWindowID) -> Bool) {
        // Pane cleanup is not cancellation of another workspace's pending pick.
        guard pendingPickerRequest == nil else { return }
        for windowID in windows.map(\.windowID) {
            if isRetained(windowID) {
                pendingSelectionReleases[windowID] = nil
                continue
            }
            pendingSelectionReleases[windowID] = SelectionRelease(generation: selectionGeneration, isRetained: isRetained)
            captureConsumersDidChange(windowID: windowID)
        }
    }

    @MainActor
    func captureConsumersDidChange(windowID: CGWindowID) {
        guard let request = pendingSelectionReleases[windowID] else { return }
        guard request.generation == selectionGeneration, pendingPickerRequest == nil else {
            pendingSelectionReleases[windowID] = nil
            return
        }
        guard !request.isRetained(windowID) else {
            pendingSelectionReleases[windowID] = nil
            return
        }
        // A departing view may still own a live consumer until SwiftUI finishes
        // dismantling it. Its last release retries this decision synchronously.
        let actualConsumers = activeStreams[windowID]?.fanout.consumerCount ?? 0
        guard actualConsumers == 0, (captureConsumerCount?(windowID) ?? 0) == 0 else { return }
        pendingSelectionReleases[windowID] = nil
        removePickedWindow(windowID: windowID)
    }

    // MARK: - Stream Management
    @MainActor
    @discardableResult
    func startCapture(
        windowID: CGWindowID,
        ownerID: UUID = UUID(),
        outputHandler: SCStreamOutput
    ) async throws -> SCStream? {
        if let existing = activeStreams[windowID] {
            existing.fanout.add(ownerID, output: outputHandler)
            do { try await existing.start.value } catch {
                if activeStreams[windowID]?.generation == existing.generation {
                    frameRateUpdates.remove(existing.generation)
                    activeStreams.removeValue(forKey: windowID)
                    existing.fanout.removeAll()
                    if !(error is CancellationError) { reportCaptureFailure(error, windowID: windowID) }
                    captureConsumersDidChange(windowID: windowID)
                    reconcileIdleResources()
                }
                throw error
            }
            guard activeStreams[windowID]?.generation == existing.generation else { throw CancellationError() }
            return existing.stream.scStream
        }

        guard let filter = captureFilters[windowID] else {
            reportCaptureFailure(ScreenCaptureError.windowNotFound, windowID: windowID)
            reconcileIdleResources()
            throw ScreenCaptureError.windowNotFound
        }

        let fps = preferredFrameRate
        let stream: any WindowCaptureStreamHandle = streamFactory?(filter, fps, self)
            ?? SystemWindowCaptureStream(filter: filter, frameRate: fps, delegate: self)
        let fanout = SharedCaptureOutput(frameRate: fps)
        fanout.add(ownerID, output: outputHandler)
        do { try stream.addOutput(fanout, sampleHandlerQueue: sampleQueue) }
        catch {
            fanout.removeAll()
            if !(error is CancellationError) { reportCaptureFailure(error, windowID: windowID) }
            captureConsumersDidChange(windowID: windowID)
            reconcileIdleResources()
            throw error
        }
        let generation = UUID()
        frameRateUpdates.add(generation, initialFrameRate: fps, updateConsumers: { [weak fanout] rate in
            fanout?.setFrameRate(rate)
        }, applyConfiguration: { rate in
            try await stream.updateFrameRate(rate)
        }, failure: { [weak self] error in
            guard let self, self.activeStreams[windowID]?.generation == generation else { return }
            self.issues.send(.init(workspaceID: nil, windowID: windowID,
                message: "The picked window's frame rate could not be changed: \(error.localizedDescription) Choose another frame rate or pick the window again."))
        })
        let start = Task { try await stream.startCapture() }
        activeStreams[windowID] = ActiveCapture(stream: stream, fanout: fanout, start: start, generation: generation)
        do { try await start.value } catch {
            if activeStreams[windowID]?.generation == generation {
                frameRateUpdates.remove(generation)
                activeStreams.removeValue(forKey: windowID)
                fanout.removeAll()
                if !(error is CancellationError) { reportCaptureFailure(error, windowID: windowID) }
                captureConsumersDidChange(windowID: windowID)
                reconcileIdleResources()
            }
            throw error
        }
        guard activeStreams[windowID]?.generation == generation else { throw CancellationError() }
        frameRateUpdates.didStart(generation)
        ensureAvailabilityMonitorIfNeeded()
        return stream.scStream
    }

    @MainActor
    func stopCapture(windowID: CGWindowID, ownerID: UUID? = nil) async throws {
        guard let activeCapture = activeStreams[windowID] else { return }
        if let ownerID {
            activeCapture.fanout.remove(ownerID)
            guard activeCapture.fanout.isEmpty else { return }
        }
        // Remove before awaiting. Late stop callbacks cannot remove a new stream.
        activeStreams.removeValue(forKey: windowID)
        defer { reconcileIdleResources() }
        frameRateUpdates.remove(activeCapture.generation)
        activeCapture.fanout.removeAll()
        // Recheck retained workspace content before yielding to stream shutdown.
        // Nothing after the await can clear a newly picked window or stream.
        captureConsumersDidChange(windowID: windowID)
        _ = try? await activeCapture.start.value
        try await activeCapture.stream.stopCapture()
    }

    @MainActor
    func stopAllCaptures() async {
        let captures = Array(activeStreams.values)
        activeStreams.removeAll()
        frameRateUpdates.removeAll()
        for capture in captures {
            capture.fanout.removeAll()
        }
        for windowID in Array(pendingSelectionReleases.keys) {
            captureConsumersDidChange(windowID: windowID)
        }
        for capture in captures {
            _ = try? await capture.start.value
            try? await capture.stream.stopCapture()
        }
        reconcileIdleResources()
    }

    @MainActor
    func hasPickedWindow(_ windowID: CGWindowID) -> Bool {
        windows.contains { $0.windowID == windowID }
    }

    @MainActor
    private func updatePickedWindows(_ pickedWindows: [CapturedWindow], filter: SCContentFilter,
                                     request: WindowCapturePickerRouting.Request) async {
        guard acceptsPickerSelection(for: request) else { return }
        selectionGeneration = UUID()
        let generation = selectionGeneration
        pendingSelectionReleases.removeAll()
        windows = pickedWindows

        var nextFilters: [CGWindowID: SCContentFilter] = [:]
        for window in pickedWindows {
            nextFilters[window.windowID] = filter
        }
        captureFilters = nextFilters

        finishPickerRequest(request)
        if let pickedWindow = pickedWindows.first {
            windowPickerSelections.send(.init(workspaceID: request.workspaceID, windowID: pickedWindow.windowID))
        }

        let pickedWindowIDs = Set(pickedWindows.map(\.windowID))
        let staleCaptures = activeStreams.filter { !pickedWindowIDs.contains($0.key) }
        for (windowID, capture) in staleCaptures {
            guard selectionGeneration == generation else { return }
            guard activeStreams[windowID]?.generation == capture.generation else { continue }
            try? await stopCapture(windowID: windowID)
        }

        ensureAvailabilityMonitorIfNeeded()
        reconcileIdleResources()
    }

    @MainActor
    private func removePickedWindow(windowID: CGWindowID) {
        pendingSelectionReleases[windowID] = nil
        windows.removeAll { $0.windowID == windowID }
        captureFilters.removeValue(forKey: windowID)
        reconcileIdleResources()
    }

    @MainActor
    private func ensureAvailabilityMonitorIfNeeded() {
        guard availabilityMonitorTask == nil else { return }
        guard !windows.isEmpty || !activeStreams.isEmpty else { return }

        availabilityMonitorTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { break }
                await self.pruneUnavailableWindows()
            }
        }
    }

    @MainActor
    private func reconcileIdleResources() {
        stopAvailabilityMonitorIfIdle()
        deactivatePickerIfIdle()
    }

    @MainActor
    private func stopAvailabilityMonitorIfIdle() {
        guard windows.isEmpty && activeStreams.isEmpty else { return }
        availabilityMonitorTask?.cancel()
        availabilityMonitorTask = nil
    }

    @MainActor
    private func deactivatePickerIfIdle() {
        guard windows.isEmpty && activeStreams.isEmpty else { return }
        guard pendingPickerRequest == nil else { return }
        pickerDriver.deactivate()
    }

    @MainActor
    private func handleStreamStopped(matching predicate: (any WindowCaptureStreamHandle) -> Bool, error: any Error) {
        if let stoppedWindowID = activeStreams.first(where: { predicate($0.value.stream) })?.key,
           let capture = activeStreams.removeValue(forKey: stoppedWindowID) {
            reportCaptureFailure(error, windowID: stoppedWindowID)
            frameRateUpdates.remove(capture.generation)
            capture.fanout.removeAll()
            removePickedWindow(windowID: stoppedWindowID)
        } else {
            reconcileIdleResources()
        }
    }

    #if DEBUG
    @MainActor
    var hasAvailabilityMonitorForTests: Bool { availabilityMonitorTask != nil }

    @MainActor
    func activeConsumerCountForTests(windowID: CGWindowID) -> Int {
        activeStreams[windowID]?.fanout.consumerCount ?? 0
    }

    @MainActor
    func simulateStreamStoppedWithErrorForTests(_ handle: any WindowCaptureStreamHandle, error: any Error) {
        handleStreamStopped(matching: { $0 === handle }, error: error)
    }
    #endif

    @MainActor
    private func pruneUnavailableWindows() async {
        let generation = selectionGeneration
        let trackedIDs = Set(windows.map(\.windowID)).union(activeStreams.keys)
        guard !trackedIDs.isEmpty else {
            reconcileIdleResources()
            return
        }

        let missingIDs = trackedIDs.filter { !Self.isWindowAvailable($0) }
        guard !missingIDs.isEmpty else { return }

        for id in missingIDs {
            guard selectionGeneration == generation else { return }
            issues.send(.init(workspaceID: nil, windowID: id,
                              message: "The picked window is no longer available. Release its current output, then pick a window again."))
            removePickedWindow(windowID: id)
            if activeStreams[id] != nil {
                try? await stopCapture(windowID: id)
            }
        }
    }

    private static func isWindowAvailable(_ windowID: CGWindowID) -> Bool {
        guard let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]] else {
            return false
        }
        return !info.isEmpty
    }

    private static func capturedWindow(from window: SCWindow) -> CapturedWindow? {
        guard let appName = window.owningApplication?.applicationName,
              !appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        let title = normalizedTitle(window.title) ?? appName
        let id = window.windowID
        return CapturedWindow(
            id: id,
            windowID: id,
            title: title,
            appName: appName,
            appBundleIdentifier: window.owningApplication?.bundleIdentifier,
            frame: window.frame
        )
    }

    private static func normalizedTitle(_ title: String?) -> String? {
        guard let title else { return nil }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

enum ScreenCaptureError: LocalizedError {
    case windowNotFound
    case pickerFailed(Error)

    var errorDescription: String? {
        switch self {
        case .windowNotFound:
            return "The selected window is no longer available."
        case .pickerFailed(let error):
            return "Window picker failed: \(error.localizedDescription)"
        }
    }
}

extension ScreenCaptureManager: SCStreamDelegate {
    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Task { @MainActor in
            handleStreamStopped(matching: { $0.scStream === stream }, error: error)
        }
        NSLog("ScreenCapture stream stopped: %@", error.localizedDescription)
    }
}

/// One picker-approved source stream fans out the same GPU-backed sample buffer.
/// Each consumer keeps its own bounded latest-frame mailbox. No bitmap copies.
nonisolated final class SharedCaptureOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var outputs: [UUID: SCStreamOutput] = [:]
    private var frameRate: Int
    init(frameRate: Int = 60) {
        self.frameRate = WindowCaptureFrameRate.normalized(frameRate)
        super.init()
    }
    func add(_ id: UUID, output: SCStreamOutput) {
        lock.lock(); outputs[id] = output; let rate = frameRate; lock.unlock()
        (output as? WindowCaptureFrameRateConsumer)?.setFrameRate(rate)
    }
    func setFrameRate(_ value: Int) {
        let rate = WindowCaptureFrameRate.normalized(value)
        lock.lock(); frameRate = rate; let consumers = Array(outputs.values); lock.unlock()
        for consumer in consumers { (consumer as? WindowCaptureFrameRateConsumer)?.setFrameRate(rate) }
    }
    func remove(_ id: UUID) { lock.lock(); outputs.removeValue(forKey: id); lock.unlock() }
    func removeAll() { lock.lock(); outputs.removeAll(); lock.unlock() }
    var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return outputs.isEmpty }
    var consumerCount: Int { lock.lock(); defer { lock.unlock() }; return outputs.count }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        lock.lock(); let consumers = Array(outputs.values); lock.unlock()
        for consumer in consumers { consumer.stream?(stream, didOutputSampleBuffer: sampleBuffer, of: type) }
    }
}
