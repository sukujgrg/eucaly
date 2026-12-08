import SwiftUI
import Combine
import ScreenCaptureKit
import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import IOSurface
import QuartzCore

nonisolated enum WindowCaptureFrameRate {
    static func normalized(_ value: Int) -> Int {
        switch value {
        case 24, 30, 60:
            return value
        default:
            return 60
        }
    }
}

nonisolated struct WindowCaptureFrameGate {
    private var minimumFrameInterval = CMTime(value: 1, timescale: 60)
    private var minimumFrameIntervalNanoseconds: UInt64 = 1_000_000_000 / 60
    private var lastAcceptedFrameTime = CMTime.invalid
    private var lastAcceptedFrameUptime: UInt64 = 0

    init(frameRate: Int = 60) {
        updateFrameRate(frameRate)
    }

    mutating func updateFrameRate(_ frameRate: Int) {
        let normalizedFrameRate = WindowCaptureFrameRate.normalized(frameRate)
        minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(normalizedFrameRate))
        minimumFrameIntervalNanoseconds = 1_000_000_000 / UInt64(normalizedFrameRate)
        lastAcceptedFrameTime = .invalid
        lastAcceptedFrameUptime = 0
    }

    mutating func shouldAcceptFrame(
        at frameTime: CMTime,
        fallbackUptimeNanoseconds: UInt64
    ) -> Bool {
        if frameTime.isValid {
            if !lastAcceptedFrameTime.isValid
                || CMTimeSubtract(frameTime, lastAcceptedFrameTime) >= minimumFrameInterval {
                lastAcceptedFrameTime = frameTime
                return true
            }
            return false
        }

        if lastAcceptedFrameUptime == 0
            || fallbackUptimeNanoseconds - lastAcceptedFrameUptime >= minimumFrameIntervalNanoseconds {
            lastAcceptedFrameUptime = fallbackUptimeNanoseconds
            return true
        }

        return false
    }
}

nonisolated struct WindowCaptureCommitGeneration {
    private var value = 0

    var current: Int {
        value
    }

    mutating func advance() {
        value += 1
    }

    func allowsCommit(_ generation: Int) -> Bool {
        generation == value
    }
}

nonisolated struct WindowCaptureFrame: @unchecked Sendable {
    // Keep the capture buffer alive while queued or displayed so its pooled
    // storage cannot be reused. Consumers only read this frame's surface.
    private let pixelBuffer: CVPixelBuffer
    let surface: IOSurface

    init?(sampleBuffer: CMSampleBuffer) {
        guard sampleBuffer.isValid,
              CMSampleBufferDataIsReady(sampleBuffer),
              let attachments = CMSampleBufferGetSampleAttachmentsArray(
                sampleBuffer,
                createIfNecessary: false
              ) as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int,
              status == SCFrameStatus.complete.rawValue,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let surfaceRef = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else {
            return nil
        }

        self.pixelBuffer = pixelBuffer
        surface = IOSurface(surfaceRef)
    }
}

@available(macOS 14.0, *)
@MainActor
struct WindowCaptureSlideBackend {
    let startCapture: @MainActor (CGWindowID, UUID, SCStreamOutput) async throws -> Void
    let stopCapture: @MainActor (CGWindowID, UUID) async throws -> Void

    static let live = WindowCaptureSlideBackend(
        startCapture: { windowID, ownerID, outputHandler in
            _ = try await ScreenCaptureManager.shared.startCapture(
                windowID: windowID,
                ownerID: ownerID,
                outputHandler: outputHandler
            )
        },
        stopCapture: { windowID, ownerID in
            try await ScreenCaptureManager.shared.stopCapture(
                windowID: windowID,
                ownerID: ownerID
            )
        }
    )
}

@available(macOS 14.0, *)
@MainActor
final class WindowCaptureSlideController: ObservableObject {
    enum CaptureState: Equatable {
        case idle
        case starting(windowID: CGWindowID, ownerID: UUID)
        case active(windowID: CGWindowID, ownerID: UUID)
        case failed(String)

        var errorMessage: String? {
            if case .failed(let message) = self { return message }
            return nil
        }

        var activeTarget: (windowID: CGWindowID, ownerID: UUID)? {
            switch self {
            case .starting(let windowID, let ownerID), .active(let windowID, let ownerID):
                return (windowID, ownerID)
            case .idle, .failed:
                return nil
            }
        }
    }

    @Published private(set) var captureState: CaptureState = .idle
    private let outputHandler: SCStreamOutput
    private let backend: WindowCaptureSlideBackend
    private let onClearFrame: @MainActor () -> Void
    private var registeredOwners: Set<UUID> = []

    init(
        outputHandler: SCStreamOutput,
        backend: WindowCaptureSlideBackend? = nil,
        onClearFrame: @escaping @MainActor () -> Void = {}
    ) {
        self.outputHandler = outputHandler
        self.backend = backend ?? .live
        self.onClearFrame = onClearFrame
    }

    func resetUnavailable() {
        captureState = .idle
        onClearFrame()
    }

    func runCaptureTask(for windowID: CGWindowID) async {
        let ownerID = UUID()
        let started = await switchCapture(to: windowID, ownerID: ownerID)
        guard started else { return }
        if Task.isCancelled {
            await performUncancelledTearDown(windowID: windowID, ownerID: ownerID)
            return
        }
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                break
            }
        }
        // Complete teardown before returning (in an uncancelled task) so
        // destroying the view cannot drop self before stopCapture runs.
        await performUncancelledTearDown(windowID: windowID, ownerID: ownerID)
    }

    private func performUncancelledTearDown(windowID: CGWindowID, ownerID: UUID) async {
        await Task { @MainActor in
            await self.tearDownCapture(windowID: windowID, ownerID: ownerID)
        }.value
    }

    private func switchCapture(to targetWindowID: CGWindowID, ownerID: UUID) async -> Bool {
        if let existing = captureState.activeTarget, existing.windowID != targetWindowID {
            await performUncancelledTearDown(windowID: existing.windowID, ownerID: existing.ownerID)
        }
        guard !Task.isCancelled else { return false }

        captureState = .starting(windowID: targetWindowID, ownerID: ownerID)
        registeredOwners.insert(ownerID)
        do {
            try await backend.startCapture(targetWindowID, ownerID, outputHandler)
            if Task.isCancelled {
                await performUncancelledTearDown(windowID: targetWindowID, ownerID: ownerID)
                return false
            }
            if case .starting(targetWindowID, ownerID) = captureState {
                captureState = .active(windowID: targetWindowID, ownerID: ownerID)
            }
            return true
        } catch is CancellationError {
            await performUncancelledTearDown(windowID: targetWindowID, ownerID: ownerID)
            return false
        } catch {
            if Task.isCancelled {
                await performUncancelledTearDown(windowID: targetWindowID, ownerID: ownerID)
                return false
            }
            registeredOwners.remove(ownerID)
            if case .starting(targetWindowID, ownerID) = captureState {
                captureState = .failed(error.localizedDescription)
                onClearFrame()
            }
            return false
        }
    }

    func tearDownCapture(windowID: CGWindowID, ownerID: UUID) async {
        if let target = captureState.activeTarget,
           target.windowID == windowID,
           target.ownerID == ownerID {
            captureState = .idle
            onClearFrame()
        }
        if registeredOwners.remove(ownerID) != nil {
            try? await backend.stopCapture(windowID, ownerID)
        }
    }
}

@available(macOS 14.0, *)
struct WindowCaptureSlideView: View {
    let windowID: CGWindowID
    var showsOperatorMessages = true
    @ObservedObject private var captureManager = ScreenCaptureManager.shared
    @State private var streamOutput: WindowStreamOutput
    @StateObject private var controller: WindowCaptureSlideController

    init(windowID: CGWindowID, showsOperatorMessages: Bool = true) {
        self.windowID = windowID
        self.showsOperatorMessages = showsOperatorMessages
        let output = WindowStreamOutput()
        _streamOutput = State(initialValue: output)
        _controller = StateObject(wrappedValue: WindowCaptureSlideController(
            outputHandler: output,
            backend: .live,
            onClearFrame: { output.clearFrame() }
        ))
    }

    var body: some View {
        let isWindowAvailable = captureManager.hasPickedWindow(windowID)
        ZStack {
            Color.black

            if !isWindowAvailable {
                if showsOperatorMessages { unavailableWindowView }
            } else if let errorMessage = controller.captureState.errorMessage {
                if showsOperatorMessages { captureErrorView(errorMessage) }
            } else {
                WindowCaptureLayerView(streamOutput: streamOutput)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: "\(windowID)-\(isWindowAvailable)") {
            guard isWindowAvailable else {
                controller.resetUnavailable()
                return
            }
            await controller.runCaptureTask(for: windowID)
        }
    }

    private var unavailableWindowView: some View {
        VStack {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 48))
                .foregroundColor(.yellow)
            Text("Window Unavailable")
                .font(.headline)
            Text("Load the newly picked window to Current, or pick this window again.")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
    }

    private func captureErrorView(_ message: String) -> some View {
        VStack {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 48))
                .foregroundColor(.yellow)
            Text("Capture Error")
                .font(.headline)
            Text(message)
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }
}

// MARK: - Stream Output Handler

@available(macOS 14.0, *)
private struct WindowCaptureLayerView: NSViewRepresentable {
    let streamOutput: WindowStreamOutput

    func makeCoordinator() -> Coordinator {
        Coordinator(streamOutput: streamOutput)
    }

    func makeNSView(context: Context) -> WindowCaptureLayerHostView {
        let view = WindowCaptureLayerHostView()
        streamOutput.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: WindowCaptureLayerHostView, context: Context) {
        streamOutput.attach(to: nsView)
    }

    static func dismantleNSView(_ nsView: WindowCaptureLayerHostView, coordinator: Coordinator) {
        coordinator.streamOutput.detach(from: nsView)
    }

    final class Coordinator {
        let streamOutput: WindowStreamOutput

        init(streamOutput: WindowStreamOutput) {
            self.streamOutput = streamOutput
        }
    }
}

@available(macOS 14.0, *)
final class WindowCaptureLayerHostView: NSView {
    private var didConfigureLayer = false
    private var currentContentsScale: CGFloat?
    private var displayedFrame: WindowCaptureFrame?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureLayerIfNeeded()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureLayerIfNeeded()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateContentsScaleIfNeeded()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateContentsScaleIfNeeded()
    }

    private func configureLayerIfNeeded() {
        guard !didConfigureLayer else { return }
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resizeAspect
        layer?.masksToBounds = true
        didConfigureLayer = true
        updateContentsScaleIfNeeded()
    }

    private func updateContentsScaleIfNeeded() {
        let nextScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        guard currentContentsScale != nextScale else { return }
        currentContentsScale = nextScale
        layer?.contentsScale = nextScale
    }

    func displayFrame(_ frame: WindowCaptureFrame) {
        configureLayerIfNeeded()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = frame.surface
        displayedFrame = frame
        CATransaction.commit()
    }

    func clearFrame() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = nil
        displayedFrame = nil
        CATransaction.commit()
    }
}

@available(macOS 14.0, *)
private final class WindowStreamOutput: NSObject, SCStreamOutput, WindowCaptureFrameRateConsumer {
    private let frameGateLock = NSLock()
    private let pendingFrameLock = NSLock()

    private var frameGate = WindowCaptureFrameGate()
    private var pendingFrame: WindowCaptureFrame?
    private var isCommitScheduled = false
    private var commitGeneration = WindowCaptureCommitGeneration()

    @MainActor private weak var targetView: WindowCaptureLayerHostView?

    @MainActor
    func attach(to view: WindowCaptureLayerHostView) {
        targetView = view
    }

    @MainActor
    func detach(from view: WindowCaptureLayerHostView) {
        if targetView === view {
            targetView = nil
            clearFrame()
        }
        view.clearFrame()
    }

    func setFrameRate(_ frameRate: Int) {
        frameGateLock.lock()
        frameGate.updateFrameRate(frameRate)
        frameGateLock.unlock()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let frame = WindowCaptureFrame(sampleBuffer: sampleBuffer) else {
            return
        }

        let frameTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard shouldAcceptFrame(at: frameTime) else {
            return
        }

        scheduleCommit(frame)
    }

    @MainActor
    func clearFrame() {
        pendingFrameLock.lock()
        pendingFrame = nil
        commitGeneration.advance()
        isCommitScheduled = false
        pendingFrameLock.unlock()

        targetView?.clearFrame()
    }

    private func shouldAcceptFrame(at frameTime: CMTime) -> Bool {
        frameGateLock.lock()
        defer { frameGateLock.unlock() }

        return frameGate.shouldAcceptFrame(
            at: frameTime,
            fallbackUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds
        )
    }

    private func scheduleCommit(_ frame: WindowCaptureFrame) {
        pendingFrameLock.lock()
        pendingFrame = frame
        let generation = commitGeneration.current
        guard !isCommitScheduled else {
            pendingFrameLock.unlock()
            return
        }
        isCommitScheduled = true
        pendingFrameLock.unlock()

        Task { @MainActor [weak self] in
            self?.commitLatestFrame(generation: generation)
        }
    }

    @MainActor
    private func commitLatestFrame(generation: Int) {
        pendingFrameLock.lock()
        guard commitGeneration.allowsCommit(generation) else {
            pendingFrameLock.unlock()
            return
        }
        let frame = pendingFrame
        pendingFrame = nil
        isCommitScheduled = false
        pendingFrameLock.unlock()

        if let frame {
            targetView?.displayFrame(frame)
        }
    }
}
