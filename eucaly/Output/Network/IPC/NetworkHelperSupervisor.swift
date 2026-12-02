import Foundation
import IOSurface
import Security
import OSLog
import Darwin

/// Owns the exact launched Process until exit. All launch, IPC and termination
/// work happens off the UI thread. Each destination gets its own instance.
nonisolated final class NetworkHelperSupervisor: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.suku.eucaly", category: "network-helper")
    enum Event: Sendable {
        case ready(UUID), frame(UUID, UInt64, IOSurface), rendered(UUID, UInt64)
        case status(UUID, NetworkHelperStatus), failed(UUID, String), exited(UUID)
        case audio(UUID, NetworkAudioObservation)
        case shutdown(UUID, NetworkHelperShutdown)
    }
    private struct Session {
        let generation: UUID
        let configuration: NetworkHelperConfiguration
        let process: Process
        let control: NetworkMachMailbox
        let frames: NetworkMachMailbox
        let runtimeStorage: URL?
        let startedAt: TimeInterval
        var timer: DispatchSourceTimer?
    }
    private enum LifecyclePhase {
        case idle
        case launching(Session)
        case handshaking(Session, peer: NetworkMachMessage)
        case ready(Session, peer: NetworkMachMessage)
        case stopping(Session, peer: NetworkMachMessage?)

        var isIdle: Bool {
            if case .idle = self { return true }
            return false
        }
        var isStopping: Bool {
            if case .stopping = self { return true }
            return false
        }
        var session: Session? {
            switch self {
            case .idle: nil
            case .launching(let session), .handshaking(let session, _), .ready(let session, _), .stopping(let session, _):
                session
            }
        }
        func matches(process: Process, generation: UUID) -> Bool {
            guard let session else { return false }
            return session.process === process && session.generation == generation
        }
    }
    private enum FenceState {
        case unrouted
        case routing(epoch: UInt64, startedAt: TimeInterval)
        case routed(epoch: UInt64)

        var startedAt: TimeInterval? {
            if case .routing(_, let startedAt) = self { return startedAt }
            return nil
        }
        func isRouted(to epoch: UInt64) -> Bool {
            if case .routed(let current) = self { return current == epoch }
            return false
        }
        func needsRoute(for epoch: UInt64) -> Bool {
            switch self {
            case .unrouted: true
            case .routing: false
            case .routed(let current): current != epoch
            }
        }
    }
    private let queue = DispatchQueue(label: "com.suku.eucaly.network.supervisor", qos: .userInitiated)
    private let event: @Sendable (Event) -> Void
    private let progressDeadline: TimeInterval
    private var lifecycle: LifecyclePhase = .idle
    private var workStartedAt: TimeInterval?
    private var exitWaiters: [CheckedContinuation<Void, Never>] = []
    private enum RenderJob: Sendable {
        case text(NetworkTextRenderRequest), media(NetworkMediaSubmission)
        var generation: UUID { switch self { case .text(let v): v.generation; case .media(let v): v.request.generation } }
        var revision: UInt64 { switch self { case .text(let v): v.revision; case .media(let v): v.request.revision } }
        var contentEpoch: UInt64 { switch self { case .text: 0; case .media(let value): value.request.contentEpoch } }
        var isValid: Bool { switch self { case .text(let v): v.isValid; case .media(let v): v.isValid } }
    }
    private var pending: RenderJob?
    private var latestRevision: UInt64 = 0
    private var inFlight: RenderJob?
    private var submissionProgressAt: TimeInterval?
    private var submittedFrames: UInt64 = 0
    #if DEBUG
    private var replies: [UUID: @Sendable () -> Void] = [:]
    private var diagnosticFailure: String?
    #endif
    private let admission = NSLock()
    private var contentEpoch: UInt64 = 0
    private var fence: FenceState = .unrouted
    private var admittedContentEpoch: UInt64 = 0
    private var admittedGeneration: UUID?
    private var staged: RenderJob?
    private var drainScheduled = false
    private var stagedAudio: [NetworkAudioBlock] = []
    private var admittedAudioCount = 0 // Staged plus unacknowledged; protected by admission.
    private var audioOverflow = false
    private var audioDrainScheduled = false
    private var audioInFlight: [Int64: TimeInterval] = [:]
    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(progressDeadline: TimeInterval = 5, event: @escaping @Sendable (Event) -> Void) {
        self.progressDeadline = progressDeadline; self.event = event
    }
    static var bundledExecutable: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/eucalyNetworkHelper")
    }
    func start(generation: UUID, configuration: NetworkHelperConfiguration = .init(), executable: URL = NetworkHelperSupervisor.bundledExecutable) {
        queue.async { [self] in
            // A retry is legal only after the old generation has actually exited.
            guard lifecycle.isIdle else { event(.failed(generation, "Previous helper has not retired")); return }
            guard configuration.isValid else { event(.failed(generation, "Invalid output helper configuration")); return }
            contentEpoch = 0; fence = .unrouted
            submissionProgressAt = nil; submittedFrames = 0
            #if DEBUG
            diagnosticFailure = nil
            #endif
            // A content fence can arrive while asynchronous launch is pending.
            // Its admission epoch must survive startup until the queued fence runs.
            admission.lock(); admittedGeneration = generation; staged = nil; stagedAudio.removeAll(); admittedAudioCount = 0; audioOverflow = false; admission.unlock()
            audioInFlight.removeAll()
            latestRevision = 0; pending = nil; inFlight = nil; workStartedAt = nil
            let startedAt = Self.now
            var openedControl: NetworkMachMailbox?
            var openedFrames: NetworkMachMailbox?
            var createdStorage: URL?
            do {
                try Self.verifyHelper(executable)
                let control = try NetworkMachMailbox(label: "com.suku.eucaly.network.control", queue: queue) { [weak self] message in
                    self?.receiveControl(message)
                }
                openedControl = control
                let frames = try NetworkMachMailbox(label: "com.suku.eucaly.network.frames", queue: queue) { [weak self] message in
                    self?.receiveFrame(message)
                }
                openedFrames = frames
                let process = Process(), input = Pipe()
                process.executableURL = executable; process.standardInput = input
                process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
                if configuration.technology == .omt {
                    let storage = FileManager.default.temporaryDirectory.appendingPathComponent("com.suku.eucaly.omt.\(generation.uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                    createdStorage = storage
                    var environment = ProcessInfo.processInfo.environment
                    environment.removeValue(forKey: "OMT_STORAGE_PATH")
                    environment["EUCALY_OMT_STORAGE_PATH"] = storage.path
                    process.environment = environment
                }
                process.terminationHandler = { [self] ended in
                    // Snapshot the exact child's OS result before cleanup
                    // releases Process. A generic exit loses the distinction
                    // between an SDK signal and an explicit helper exit code.
                    let pid = ended.processIdentifier
                    let reason = ended.terminationReason
                    let status = ended.terminationStatus
                    let diagnostic = Self.unexpectedExitMessage(reason: reason, status: status)
                    queue.async { [self] in
                        guard lifecycle.matches(process: ended, generation: generation), let session = lifecycle.session else { return }
                        let unexpected = !lifecycle.isStopping
                        if unexpected {
                            Self.logger.error("Unexpected output helper exit: pid=\(pid, privacy: .public) generation=\(generation.uuidString, privacy: .public) terminationReason=\(reason.rawValue, privacy: .public) terminationStatus=\(status, privacy: .public)")
                        }
                        #if DEBUG
                        // The exact child has exited. Retain failure evidence
                        // before cleanup removes its private SDK storage; never
                        // poll/read logs during the measured reconnect interval.
                        retainFailedProbeLogs(directory: ended.environment?["EUCALY_OMT_FAILED_PROBE_LOG_DIRECTORY"],
                            session: session, stoppingBeforeExit: lifecycle.isStopping,
                            pid: pid, reason: reason, status: status, unexpected: unexpected)
                        #endif
                        cleanUp()
                        if unexpected { event(.failed(generation, diagnostic)) }
                        event(.exited(generation))
                    }
                }
                var session = Session(generation: generation, configuration: configuration, process: process,
                    control: control, frames: frames, runtimeStorage: createdStorage, startedAt: startedAt)
                lifecycle = .launching(session)
                openedControl = nil; openedFrames = nil; createdStorage = nil
                // Process.run inherits a private Mach send capability. Restore
                // this task's registered ports immediately, including on error.
                let data = try withInheritedMachPort(control.port) { slot in
                    let encoded = try NetworkHelperWire.encode(NetworkHelperBootstrap(portIndex: slot, generation: generation,
                        version: NetworkHelperWire.version, build: NetworkHelperWire.build, parentPID: getpid(), configuration: configuration))
                    guard encoded.count <= 4096 else { throw NetworkHelperWire.Failure.invalidMessage }
                    try process.run()
                    return encoded
                }
                // Bootstrap fits in one pipe buffer and is written off the UI
                // thread. There is no discoverable service name or surface ID.
                try input.fileHandleForWriting.write(contentsOf: data)
                try input.fileHandleForWriting.close()
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
                timer.setEventHandler { [weak self] in self?.checkProgress() }
                session.timer = timer
                lifecycle = .launching(session)
                timer.resume()
            } catch {
                openedControl?.close(); openedFrames?.close()
                if let createdStorage { try? FileManager.default.removeItem(at: createdStorage) }
                if lifecycle.session?.process.isRunning == true { fail("Could not start output helper") }
                else {
                    cleanUp()
                    event(.failed(generation, "Bundled output helper startup failed: \(String(describing: error).prefix(240))"))
                    event(.exited(generation))
                }
            }
        }
    }
    static func unexpectedExitMessage(reason: Process.TerminationReason, status: Int32) -> String {
        let result: String
        switch reason {
        case .exit: result = "exit status \(status)"
        case .uncaughtSignal: result = "uncaught signal \(status)"
        @unknown default: result = "termination reason \(reason.rawValue), status \(status)"
        }
        return "Output helper exited (\(result))"
    }
    private func accepts(_ message: NetworkMachMessage) -> Bool {
        guard let session = lifecycle.session, !lifecycle.isStopping else { return false }
        return message.packet.generation == session.generation && session.process.isRunning
            && message.senderPID == session.process.processIdentifier
    }
    private func receiveControl(_ message: NetworkMachMessage) {
        if case .stopping(let session, let peer) = lifecycle {
            // Cleanup completes on the helper's SDK worker. Acknowledge its
            // report before it exits, so process-exit delivery cannot overtake
            // this evidence. The existing exact-child deadline still applies.
            let packet = message.packet
            guard packet.generation == session.generation, session.process.isRunning,
                  message.senderPID == session.process.processIdentifier,
                  packet.kind == .shutdownComplete, packet.version == NetworkHelperWire.version,
                  packet.build == NetworkHelperWire.build, message.first == 0, message.second == 0,
                  let report = packet.shutdown, let peer else { return }
            event(.shutdown(session.generation, report))
            _ = NetworkMachMailbox.send(.init(kind: .shutdownAccepted, generation: session.generation), to: peer.first)
            return
        }
        guard accepts(message) else { return }
        let packet = message.packet
        guard packet.version == NetworkHelperWire.version, packet.build == NetworkHelperWire.build else {
            fail("Output helper protocol mismatch"); return
        }
        switch packet.kind {
        case .hello:
            guard case .launching(let session) = lifecycle, message.first != 0, message.second != 0 else {
                fail("Output helper handshake failed"); return
            }
            lifecycle = .handshaking(session, peer: message) // Retain the transferred send right through exit.
            guard NetworkMachMailbox.send(.init(kind: .accepted, generation: session.generation), to: message.first,
                                      first: session.control.port, second: session.frames.port) else {
                fail("Output helper control queue unavailable"); return
            }
        case .ready:
            guard case .handshaking(let session, let peer) = lifecycle, message.first == 0, message.second == 0 else {
                fail("Invalid helper readiness"); return
            }
            lifecycle = .ready(session, peer: peer)
            advanceContentSelection()
            if let status = packet.status { event(.status(session.generation, status)) }
            event(.ready(session.generation)); sendPending()
        case .status:
            guard case .ready(let session, _) = lifecycle, message.first == 0, message.second == 0, let status = packet.status,
                  status.sourceName.utf8.count <= 512, status.runtimeVersion.utf8.count <= 512,
                  status.submittedFrames >= submittedFrames, status.validMetrics else { fail("Invalid output status"); return }
            if status.submittedFrames > submittedFrames { submissionProgressAt = Self.now }
            submittedFrames = status.submittedFrames
            event(.status(session.generation, status))
        case .failure:
            fail("Output helper failed: \((packet.detail ?? "unknown error").prefix(240))")
        case .routeAccepted:
            guard case .ready = lifecycle, message.first == 0, message.second == 0,
                  case .routing(let expected, _) = fence, packet.contentEpoch == expected else {
                fail("Invalid ownership acknowledgement"); return
            }
            fence = .routed(epoch: packet.contentEpoch)
            // Only one fence occupies IPC at a time. Rapid switches retain the
            // latest requested owner, rather than flooding the kernel mailbox.
            advanceContentSelection(); sendPending(); sendNextAudio()
        case .pong:
            #if DEBUG
            if let token = packet.token { replies.removeValue(forKey: token)?() }
            #endif
        default:
            fail("Unexpected output helper control message")
        }
    }
    func render(_ request: NetworkTextRenderRequest) { offer(.text(request)) }
    func renderMedia(_ submission: NetworkMediaSubmission) { offer(.media(submission)) }
    func selectContent(epoch: UInt64) {
        // Queue the fence before new owner render/audio submissions. In-flight
        // leases remain retained until acknowledged, even when superseded.
        admission.lock()
        guard epoch > admittedContentEpoch else { admission.unlock(); return }
        admittedContentEpoch = epoch; staged = nil
        admittedAudioCount -= stagedAudio.count; stagedAudio.removeAll(); audioOverflow = false; admission.unlock()
        queue.async { [self] in advanceContentSelection() }
    }
    private func advanceContentSelection() {
        guard !lifecycle.isStopping else { return }
        admission.lock(); let latest = admittedContentEpoch; admission.unlock()
        if latest > contentEpoch {
            contentEpoch = latest
            if pending?.contentEpoch != latest { pending = nil }
        }
        // A queued frame/audio drain can precede the closure for a newer owner.
        // Resolve the actual admission epoch before consuming its staged work.
        sendContentFence()
    }
    private func sendContentFence() {
        guard case .ready(let session, let peer) = lifecycle, fence.needsRoute(for: contentEpoch) else { return }
        fence = .routing(epoch: contentEpoch, startedAt: Self.now)
        if !NetworkMachMailbox.send(.init(kind: .route, generation: session.generation, contentEpoch: contentEpoch), to: peer.first) {
            fail("Network output ownership handoff failed")
        }
    }
    func sendAudio(_ block: NetworkAudioBlock, generation: UUID, contentEpoch: UInt64 = 0) {
        guard block.isValid else { return }
        admission.lock()
        guard admittedGeneration == generation, admittedContentEpoch == contentEpoch else { admission.unlock(); return }
        if admittedAudioCount < NetworkHelperWire.maximumAudioBlocks {
            stagedAudio.append(block); admittedAudioCount += 1
        } else { audioOverflow = true }
        #if DEBUG
        NetworkAudioTrace.record(audioOverflow ? "admission-overrun" : "admit", sample: block.sampleTime, queued: stagedAudio.count, generation: generation)
        #endif
        guard !audioDrainScheduled else { admission.unlock(); return }
        audioDrainScheduled = true; admission.unlock()
        queue.async { [self] in
            admission.lock(); audioDrainScheduled = false; admission.unlock()
            sendNextAudio()
        }
    }
    private func sendNextAudio() {
        advanceContentSelection()
        guard case .ready(let session, let peer) = lifecycle, fence.isRouted(to: contentEpoch),
              session.configuration.purpose == .sender else { return }
        admission.lock(); let overran = audioOverflow; admission.unlock()
        if overran { fail("Network output audio queue overran. Choose Retry to restart this source."); return }
        // Pipeline three blocks on the private audio port without enlarging
        // the eight-block total across both processes. Replies reserve their
        // fourth kernel slot for the one outstanding render acknowledgement.
        // Ownership and Stop retain their independent control-mailbox capacity.
        while audioInFlight.count < NetworkHelperWire.maximumInFlightAudioBlocks {
            admission.lock()
            guard admittedGeneration == session.generation, admittedContentEpoch == contentEpoch else { admission.unlock(); return }
            if audioOverflow { admission.unlock(); fail("Network output audio queue overran. Choose Retry to restart this source."); return }
            guard !stagedAudio.isEmpty else { admission.unlock(); return }
            let block = stagedAudio.removeFirst(); admission.unlock()
            guard audioInFlight[block.sampleTime] == nil else { fail("Invalid duplicate audio block"); return }
            audioInFlight[block.sampleTime] = Self.now
            #if DEBUG
            NetworkAudioTrace.record("ipc-send", sample: block.sampleTime, generation: session.generation)
            #endif
            guard NetworkMachMailbox.send(.init(kind: .audio, generation: session.generation, contentEpoch: contentEpoch, audio: block), to: peer.second) else {
                fail("Network output audio handoff failed. Choose Retry to restart this source."); return
            }
        }
    }
    private func offer(_ request: RenderJob) {
        guard request.isValid else { return }
        admission.lock()
        guard request.generation == admittedGeneration, request.contentEpoch == admittedContentEpoch,
              staged.map({ request.revision >= $0.revision }) ?? true else { admission.unlock(); return }
        staged = request
        guard !drainScheduled else { admission.unlock(); return }
        drainScheduled = true; admission.unlock()
        queue.async { [self] in
            admission.lock(); let value = staged; staged = nil; drainScheduled = false; admission.unlock()
            guard let request = value else { return }
            advanceContentSelection()
            guard let session = lifecycle.session, !lifecycle.isStopping,
                  request.generation == session.generation, request.contentEpoch == contentEpoch,
                  request.revision >= latestRevision, request.isValid else { return }
            latestRevision = request.revision; pending = request
            sendPending()
        }
    }
    private func sendPending() {
        advanceContentSelection()
        guard case .ready(let session, let peer) = lifecycle, fence.isRouted(to: contentEpoch),
              inFlight == nil, let request = pending else { return }
        admission.lock()
        let accepted = admittedGeneration == session.generation && admittedContentEpoch == request.contentEpoch
            && request.contentEpoch == contentEpoch
        if accepted { pending = nil; inFlight = request; workStartedAt = Self.now }
        admission.unlock()
        guard accepted else { return }
        let packet: NetworkHelperPacket
        var first: mach_port_t = 0, second: mach_port_t = 0
        defer { eucaly_mach_send_release(first); eucaly_mach_send_release(second) }
        switch request {
        case .text(let text): packet = .init(kind: .render, generation: session.generation, revision: text.revision, request: text)
        case .media(let media):
            packet = .init(kind: .media, generation: session.generation, revision: media.request.revision, media: media.request)
            if let input = media.foreground { first = IOSurfaceCreateMachPort(input.surface) }
            if let input = media.background { second = IOSurfaceCreateMachPort(input.surface) }
            guard (first != 0) == (media.foreground != nil), (second != 0) == (media.background != nil) else {
                fail("Media surface transfer failed"); return
            }
        }
        guard NetworkMachMailbox.send(packet, to: peer.first, first: first, second: second) else {
            fail("Output helper render queue unavailable"); return
        }
    }
    private func receiveFrame(_ message: NetworkMachMessage) {
        guard accepts(message) else { return }
        let packet = message.packet
        guard case .ready(let session, _) = lifecycle, packet.version == NetworkHelperWire.version, packet.build == NetworkHelperWire.build else {
            fail("Output helper returned an invalid frame"); return
        }
        if packet.kind == .audioAccepted {
            guard message.first == 0, message.second == 0, let sample = Int64(exactly: packet.revision),
                  audioInFlight.removeValue(forKey: sample) != nil else {
                fail("Invalid audio acknowledgement"); return
            }
            #if DEBUG
            NetworkAudioTrace.record("ack-receive", sample: sample, generation: session.generation)
            #endif
            admission.lock(); admittedAudioCount -= 1; admission.unlock()
            sendNextAudio(); return
        }
        guard packet.revision == inFlight?.revision, message.second == 0 else {
            fail("Output helper returned an invalid frame"); return
        }
        if session.configuration.purpose == .sender {
            guard packet.kind == .rendered, message.first == 0 else { fail("Invalid render acknowledgement"); return }
            if submissionProgressAt == nil { submissionProgressAt = Self.now }
            if packet.revision == latestRevision { event(.rendered(session.generation, packet.revision)) }
        } else if session.configuration.purpose == .audioProbe {
            guard packet.kind == .audioFrame, message.first == 0, let observation = packet.observation, observation.isValid else {
                fail("Invalid audio probe result"); return
            }
            event(.audio(session.generation, observation))
        } else {
            guard packet.kind == .frame, message.first != 0, let surface = IOSurfaceLookupFromMachPort(message.first),
                  (session.configuration.purpose == .renderYUV ? NetworkHelperWire.validPackedVideo(surface) : NetworkHelperWire.valid(surface)) else {
                fail("Output helper returned an invalid frame"); return
            }
            if packet.revision == latestRevision {
                if session.configuration.purpose == .loopbackProbe {
                    guard let status = packet.status, status.validMetrics,
                          status.sourceName.utf8.count <= 512, status.runtimeVersion.utf8.count <= 512 else {
                        fail("Invalid receiver frame status"); return
                    }
                    event(.status(session.generation, status))
                }
                event(.frame(session.generation, packet.revision, surface))
            }
        }
        inFlight = nil; workStartedAt = nil
        // Superseded frames never become accepted program state.
        sendPending()
    }
    private func checkProgress() {
        switch lifecycle {
        case .idle, .stopping:
            return
        case .launching(let session), .handshaking(let session, _):
            if Self.now - session.startedAt > progressDeadline { fail("Output helper startup timed out") }
        case .ready:
            if let due = workStartedAt, Self.now - due > progressDeadline { fail("Output helper made no rendering/submission progress") }
            if let due = submissionProgressAt, Self.now - due > progressDeadline { fail("Network output helper made no submission progress") }
            if let due = audioInFlight.values.min(), Self.now - due > progressDeadline { fail("Network output helper made no audio submission progress") }
            if let due = fence.startedAt, Self.now - due > progressDeadline { fail("Network output helper made no ownership handoff progress") }
            // No work due (including a source with no receivers) is not a stall.
        }
    }
    private func fail(_ reason: String) {
        guard let session = lifecycle.session, !lifecycle.isStopping else { return }
        #if DEBUG
        diagnosticFailure = String(reason.prefix(512))
        #endif
        event(.failed(session.generation, reason)); retire()
    }
    func stop() { queue.async { [self] in retire() } }
    /// Used by app termination. Suspension never waits for SDK work on the UI
    /// thread, and completion means the exact owned child has actually exited.
    func stopAndWait() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard !lifecycle.isIdle else { continuation.resume(); return }
                exitWaiters.append(continuation)
                retire()
            }
        }
    }
    private func retire() {
        let session: Session
        let peer: NetworkMachMessage?
        switch lifecycle {
        case .launching(let active):
            session = active; peer = nil
        case .handshaking(let active, let activePeer), .ready(let active, let activePeer):
            session = active; peer = activePeer
        case .idle, .stopping:
            return
        }
        #if DEBUG
        NetworkAudioTrace.flush()
        #endif
        var stoppingSession = session
        stoppingSession.timer?.cancel(); stoppingSession.timer = nil
        lifecycle = .stopping(stoppingSession, peer: peer)
        pending = nil; workStartedAt = nil; submissionProgressAt = nil
        admission.lock(); admittedGeneration = nil; staged = nil; stagedAudio.removeAll(); admittedAudioCount = 0; audioOverflow = false; admission.unlock()
        audioInFlight.removeAll()
        fence = .unrouted
        let owned = stoppingSession.process, generation = stoppingSession.generation
        let requestedStop = peer.map { NetworkMachMailbox.send(.init(kind: .stop, generation: generation), to: $0.first) } ?? false
        // Let the helper flush an empty/key picture and destroy its sender.
        // SIGTERM here would preempt that cleanup and leave cached program on receivers.
        if !requestedStop, owned.isRunning { owned.terminate() }
        queue.asyncAfter(deadline: .now() + .milliseconds(500)) { [self] in
            guard lifecycle.matches(process: owned, generation: generation), owned.isRunning else { return }
            // Never discover or terminate helpers by name. Process is retained
            // until its termination handler confirms this child's exit.
            kill(owned.processIdentifier, SIGKILL)
        }
    }
    private func cleanUp() {
        let old = lifecycle
        lifecycle = .idle
        if let session = old.session {
            session.timer?.cancel()
            session.control.close()
            session.frames.close()
            // The parent owns this path so forced helper retirement cleans up too.
            if let runtimeStorage = session.runtimeStorage { try? FileManager.default.removeItem(at: runtimeStorage) }
        }
        pending = nil; inFlight = nil; workStartedAt = nil; submissionProgressAt = nil
        submittedFrames = 0; latestRevision = 0; contentEpoch = 0
        #if DEBUG
        replies.removeAll()
        #endif
        admission.lock(); admittedGeneration = nil; admittedContentEpoch = 0; staged = nil; stagedAudio.removeAll(); admittedAudioCount = 0; audioOverflow = false; admission.unlock()
        audioInFlight.removeAll()
        fence = .unrouted
        let waiters = exitWaiters; exitWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
    #if DEBUG
    private struct FailedProbeLog: Encodable {
        let sourceName: String
        let retainedName: String
        let originalBytes: Int64
        let tailOffset: Int64
        let retainedBytes: Int
    }
    private struct FailedProbeMetadata: Encodable {
        let schemaVersion: Int
        let processIdentifier: Int32
        let generation: UUID
        let purpose: String
        let technology: String
        let terminationReason: String
        let terminationStatus: Int32
        let unexpectedExit: Bool
        let stoppingBeforeExit: Bool
        let reportedFailure: String?
        let capturedAt: Date
        let scope: String
        let files: [FailedProbeLog]
        let diagnosticErrors: [String]
    }
    private enum ProbeLogError: Error { case invalidDirectory, posix(Int32) }

    /// Opt-in, failure-only, after exact-child exit. File descriptors and
    /// openat/O_NOFOLLOW keep SDK names inside its private log directory.
    /// Capture at most eight regular .log tails, 64 KiB each, and scan at most
    /// 128 directory entries. Diagnostic errors never replace the output error.
    private func retainFailedProbeLogs(directory path: String?, session: Session, stoppingBeforeExit: Bool,
                                       pid: Int32, reason: Process.TerminationReason,
                                       status: Int32, unexpected: Bool) {
        guard session.configuration.technology == .omt,
              session.configuration.purpose == .loopbackProbe || session.configuration.purpose == .audioProbe,
              unexpected || diagnosticFailure != nil || reason != .exit || status != 0,
              let path, !path.isEmpty else { return }
        do {
            guard path.hasPrefix("/"), !path.utf8.contains(0),
                  !path.split(separator: "/").contains(".."), let runtimeStorage = session.runtimeStorage else { throw ProbeLogError.invalidDirectory }
            let destination = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            // Reject symlink destinations rather than redirecting retained data.
            guard destination.resolvingSymlinksInPath() == destination else { throw ProbeLogError.invalidDirectory }
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let destinationFD = open(destination.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard destinationFD >= 0 else { throw ProbeLogError.posix(errno) }
            defer { close(destinationFD) }
            let captureName = "failed-probe-\(pid)-\(session.generation.uuidString)"
            guard mkdirat(destinationFD, captureName, 0o700) == 0 else { throw ProbeLogError.posix(errno) }
            let captureFD = openat(destinationFD, captureName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard captureFD >= 0 else { throw ProbeLogError.posix(errno) }
            defer { close(captureFD) }
            var files: [FailedProbeLog] = [], errors: [String] = []
            do {
                let storageFD = open(runtimeStorage.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard storageFD >= 0 else { throw ProbeLogError.posix(errno) }
                defer { close(storageFD) }
                let logsFD = openat(storageFD, "logs", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard logsFD >= 0 else { throw ProbeLogError.posix(errno) }
                defer { close(logsFD) }
                let listingFD = dup(logsFD)
                guard listingFD >= 0 else { throw ProbeLogError.posix(errno) }
                guard let listing = fdopendir(listingFD) else { close(listingFD); throw ProbeLogError.posix(errno) }
                defer { closedir(listing) }
                var scanned = 0
                while scanned < 128, files.count < 8, let entry = readdir(listing) {
                    scanned += 1
                    let name = withUnsafePointer(to: entry.pointee.d_name) { pointer in
                        pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                            String(validatingCString: $0)
                        }
                    }
                    guard let name, name.hasSuffix(".log"), !name.contains("/") else { continue }
                    // NONBLOCK also prevents a substituted FIFO from parking
                    // diagnostics before the regular-file fstat check.
                    let input = openat(logsFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                    guard input >= 0 else {
                        if errno != ELOOP { errors.append("open log failed (errno \(errno))") }
                        continue
                    }
                    do {
                        defer { close(input) }
                        var info = stat()
                        guard fstat(input, &info) == 0 else { throw ProbeLogError.posix(errno) }
                        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_size >= 0 else { continue }
                        let offset = max(0, info.st_size - 65_536)
                        var data = Data(count: Int(info.st_size - offset))
                        let readCount = data.withUnsafeMutableBytes { buffer in
                            pread(input, buffer.baseAddress, buffer.count, offset)
                        }
                        guard readCount >= 0 else { throw ProbeLogError.posix(errno) }
                        data.count = readCount
                        let retained = "sdk-log-\(files.count + 1).log"
                        try Self.writeProbeDiagnostic(data, directory: captureFD, name: retained)
                        files.append(.init(sourceName: name, retainedName: retained, originalBytes: Int64(info.st_size),
                            tailOffset: Int64(offset), retainedBytes: readCount))
                    } catch { errors.append(String(describing: error).prefix(240).description) }
                }
            } catch { errors.append(String(describing: error).prefix(240).description) }
            let termination: String
            switch reason {
            case .exit: termination = "exit"
            case .uncaughtSignal: termination = "uncaughtSignal"
            @unknown default: termination = "unknown-\(reason.rawValue)"
            }
            let metadata = FailedProbeMetadata(schemaVersion: 1, processIdentifier: pid, generation: session.generation,
                purpose: session.configuration.purpose.rawValue, technology: session.configuration.technology.rawValue,
                terminationReason: termination, terminationStatus: status, unexpectedExit: unexpected,
                stoppingBeforeExit: stoppingBeforeExit, reportedFailure: diagnosticFailure, capturedAt: Date(),
                scope: "Failure-only log tails after exact child exit; SDK asynchronous log queue may lose final unwritten lines; no reconnect-time polling",
                files: files, diagnosticErrors: errors)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .prettyPrinted]; encoder.dateEncodingStrategy = .iso8601
            try Self.writeProbeDiagnostic(try encoder.encode(metadata), directory: captureFD, name: "metadata.json")
            if !errors.isEmpty {
                Self.logger.error("Failed probe log retention incomplete: pid=\(pid, privacy: .public) generation=\(session.generation.uuidString, privacy: .public) errors=\(errors.joined(separator: "; "), privacy: .public)")
            }
        } catch {
            Self.logger.error("Failed probe log retention failed: pid=\(pid, privacy: .public) generation=\(session.generation.uuidString, privacy: .public) error=\(String(describing: error), privacy: .public)")
        }
    }
    private static func writeProbeDiagnostic(_ data: Data, directory: Int32, name: String) throws {
        let output = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw ProbeLogError.posix(errno) }
        defer { close(output) }
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(output, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                guard written > 0 else { throw ProbeLogError.posix(errno) }
                offset += written
            }
        }
    }

    /// Observe only this supervisor's exact current child, on its owner queue.
    /// Qualification never blocks the main actor or discovers helpers by name.
    func diagnosticProcessIdentifier(generation expected: UUID) async -> Int32? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard let session = lifecycle.session, session.generation == expected, session.process.isRunning else {
                    continuation.resume(returning: nil); return
                }
                continuation.resume(returning: session.process.processIdentifier)
            }
        }
    }

    func injectFault(_ fault: String, completion: @escaping @Sendable () -> Void) {
        debugRequest(.fault, detail: fault, completion: completion)
    }
    func ping(_ completion: @escaping @Sendable () -> Void) { debugRequest(.ping, completion: completion) }
    private func debugRequest(_ kind: NetworkHelperPacket.Kind, detail: String? = nil, completion: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            guard case .ready(let session, let peer) = lifecycle, replies.count < 8 else { return }
            let token = UUID(); replies[token] = completion
            if !NetworkMachMailbox.send(.init(kind: kind, generation: session.generation, detail: detail, token: token), to: peer.first) {
                replies.removeValue(forKey: token); fail("Output helper control queue unavailable")
            }
        }
    }
    #endif
    private static func verifyHelper(_ url: URL) throws {
        guard url.standardizedFileURL == bundledExecutable.standardizedFileURL else { throw NetworkHelperWire.Failure.unavailable }
        var helper: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &helper) == errSecSuccess, let helper else { throw NetworkHelperWire.Failure.unavailable }
        var ownCode: SecCode?, staticCode: SecStaticCode?, info: CFDictionary?
        SecCodeCopySelf([], &ownCode)
        if let ownCode { SecCodeCopyStaticCode(ownCode, [], &staticCode) }
        if let staticCode { SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) }
        let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
        #if DEBUG
        if team == nil { return } // make test builds both targets unsigned.
        #endif
        guard let team, team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { throw NetworkHelperWire.Failure.unavailable }
        var requirement: SecRequirement?
        let expression = "anchor apple generic and identifier \"com.suku.eucaly.network-helper\" and certificate leaf[subject.OU] = \"\(team)\""
        guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
              SecStaticCodeCheckValidity(helper, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess else { throw NetworkHelperWire.Failure.unavailable }
    }
}
