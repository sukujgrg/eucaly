import Foundation
import Darwin

/// One bounded latest-frame mailbox. A nominal 30 Hz phase preserves cadence;
/// actual-entry spacing bounds recovery without replaying obsolete opportunities.
/// Neither SDK calls nor cleanup run on control/UI queues.
final class NetworkSubmissionWorker: @unchecked Sendable {
    #if DEBUG
    enum DebugFault: String, Sendable {
        case sdkStall = "sdk-stall"
        case sdkCrash = "sdk-crash"
        case audioStall = "audio-stall"
        case videoQueueDelayOnce = "video-queue-delay-once"
    }
    #endif

    private struct LockedState {
        enum Phase {
            case idle
            case running(NetworkHelperRuntime)
            case stopped

            var isStopped: Bool {
                if case .stopped = self { return true }
                return false
            }

            var runtime: NetworkHelperRuntime? {
                if case .running(let runtime) = self { return runtime }
                return nil
            }
        }

        var phase: Phase = .idle
        var contentEpoch: UInt64 = 0
        var pending: GPUFrameLease?
        var report = NetworkHelperStatus()
        var audioInProgress = false
        var lastAudioSample: Int64? // Reset only by ownership fences.
        var videoFenceScheduled = false // Coalesces latest epoch only.
        #if DEBUG
        var debugFault: DebugFault?
        var videoInProgress = false
        #endif
    }

    /// Confined to the SDK-video queue. Preserves nominal 30 Hz phase while
    /// bounding minimum entry spacing and monotonic transport timecodes.
    private struct VideoPacingClock {
        static let periodNanoseconds: UInt64 = 1_000_000_000 / 30
        static let minimumSpacingNanoseconds = periodNanoseconds - 1_000_000
        private var lastTimecodeTick: UInt64 = 0
        private var lastEntryNanoseconds: UInt64? // Survives owner/empty changes.
        private var nextOpportunityNanoseconds: UInt64? // Nominal phase, not wake time.

        mutating func anchor(at startNanoseconds: UInt64) {
            nextOpportunityNanoseconds = startNanoseconds
        }

        func isEarlyWake(at now: UInt64) -> Bool {
            let earliestEntry = lastEntryNanoseconds.map { $0 + Self.minimumSpacingNanoseconds } ?? 0
            return now < max(earliestEntry, nextOpportunityNanoseconds ?? 0)
        }

        mutating func recordLiveEntry(schedulingEntry: UInt64, transportStartedNanoseconds: UInt64) -> Int64 {
            lastEntryNanoseconds = schedulingEntry
            // Consume one current opportunity and skip every nominal slot already
            // obsolete at this real entry. Ordinary wake lateness does not become
            // an added offset on every subsequent deadline. There is no replay loop.
            let opportunity = nextOpportunityNanoseconds ?? schedulingEntry
            let elapsed = schedulingEntry >= opportunity ? schedulingEntry - opportunity : 0
            nextOpportunityNanoseconds = opportunity + (elapsed / Self.periodNanoseconds + 1) * Self.periodNanoseconds
            let tick = transportStartedNanoseconds / 100
            let timecode = max(tick, lastTimecodeTick + 1)
            lastTimecodeTick = timecode
            return Int64(timecode)
        }

        mutating func nextDeadline(now: UInt64, hasCurrentPicture: Bool) -> UInt64 {
            let earliest = lastEntryNanoseconds.map { $0 + Self.minimumSpacingNanoseconds } ?? 0
            if !hasCurrentPicture {
                // An empty/fenced program has no SDK entry to advance the clock.
                // Start its next opportunity in the future, retaining the entry
                // floor while accumulating neither idle debt nor immediate wakes.
                let future = now + Self.periodNanoseconds
                nextOpportunityNanoseconds = future
                return max(earliest, future)
            }
            // Keep the nominal phase through ordinary wake lateness. After an
            // over-budget call, serve one already-due opportunity immediately
            // if spacing permits, instead of needlessly waiting another slot.
            // Codec/observation time remains inside the frame period.
            return max(now, max(earliest, nextOpportunityNanoseconds ?? now))
        }

        func nextTerminalTimecode(nowNanoseconds: UInt64) -> Int64 {
            Int64(max(nowNanoseconds / 100, lastTimecodeTick + 1))
        }
    }

    /// Confined to the SDK-video queue. Unifies the strict production timer
    /// and the debug-only controlled logical scheduler behind one lifecycle.
    private enum VideoTickScheduler {
        case inactive
        case timer(DispatchSourceTimer)
        #if DEBUG
        case controlled(NetworkSubmissionControlledScheduler)
        #endif

        var isActive: Bool {
            switch self {
            case .inactive: false
            case .timer: true
            #if DEBUG
            case .controlled(let controlled): controlled.isActive
            #endif
            }
        }

        var pendingTimerFirings: UInt64 {
            switch self {
            case .timer(let source): UInt64(source.data)
            case .inactive: 0
            #if DEBUG
            case .controlled: 0
            #endif
            }
        }

        func now(fallback: UInt64? = nil) -> UInt64 {
            #if DEBUG
            if case .controlled(let controlled) = self { return controlled.now }
            #endif
            return fallback ?? DispatchTime.now().uptimeNanoseconds
        }

        mutating func startTimer(on queue: DispatchQueue, handler: @escaping @Sendable () -> Void) -> UInt64 {
            // A live frame deadline needs the strict timer's best effort,
            // rather than ordinary timer coalescing. This grants neither
            // foreground nor real-time priority; early wakes are guarded.
            let source = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            let start = DispatchTime.now()
            source.schedule(deadline: start, leeway: .nanoseconds(0))
            source.setEventHandler(handler: handler)
            self = .timer(source)
            source.resume()
            return start.uptimeNanoseconds
        }

        #if DEBUG
        mutating func startControlled(_ controlled: NetworkSubmissionControlledScheduler,
                                      handler: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void) -> UInt64 {
            let start = controlled.now
            controlled.install(handler)
            self = .controlled(controlled)
            controlled.schedule(at: start)
            return start
        }
        #endif

        func schedule(at deadline: UInt64) {
            switch self {
            case .inactive: break
            case .timer(let source):
                source.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline), leeway: .nanoseconds(0))
            #if DEBUG
            case .controlled(let controlled):
                controlled.schedule(at: deadline)
            #endif
            }
        }

        mutating func cancel() {
            switch self {
            case .inactive: break
            case .timer(let source): source.cancel()
            #if DEBUG
            case .controlled(let controlled): controlled.cancel()
            #endif
            }
            self = .inactive
        }
    }

    private let queue = DispatchQueue(label: "com.suku.eucaly.network.sdk-submission", qos: .userInitiated)
    private let fences = DispatchQueue(label: "com.suku.eucaly.network.audio-fences", qos: .userInitiated)
    private let audioCalls = DispatchGroup()
    private let lock = NSLock()
    private var locked = LockedState()
    private var currentEpoch: UInt64 = 0
    private var scheduler: VideoTickScheduler = .inactive
    private var pacingClock = VideoPacingClock()
    private var current: GPUFrameLease?
    // Held until the NEXT SDK send/flush returns, not just the async call itself.
    private var borrowed: GPUFrameLease?
    private weak var submittedPicture: GPUFrameLease?
    private var metrics = NetworkSubmissionMetrics()
    #if DEBUG
    private let recordingAdapter: (any NetworkRuntimeAdapter)?
    private let recordingWakeDelayNanoseconds: UInt64
    private let recordingScheduler: NetworkSubmissionControlledScheduler?
    private var videoTrace: NetworkVideoTrace?

    init() { recordingAdapter = nil; recordingWakeDelayNanoseconds = 0; recordingScheduler = nil }

    /// The fixture uses the actual timer, fences, mailbox and buffer leases;
    /// only the SDK boundary is replaced. Neither vendor runtime is loaded.
    init(recording adapter: any NetworkRuntimeAdapter, trace: NetworkVideoTrace, wakeDelayNanoseconds: UInt64 = 0) {
        precondition(wakeDelayNanoseconds <= 1_000_000)
        recordingAdapter = adapter
        recordingWakeDelayNanoseconds = wakeDelayNanoseconds
        recordingScheduler = nil
        videoTrace = trace
    }

    /// Controlled scheduling is available only with a recording adapter. Its
    /// logical clock never supplies transport timestamps or observational traces.
    init(recording adapter: any NetworkRuntimeAdapter, scheduler: NetworkSubmissionControlledScheduler) {
        recordingAdapter = adapter; recordingScheduler = scheduler
        recordingWakeDelayNanoseconds = 0
    }
    #else
    init() {}
    #endif

    func start(name: String, technology: NetworkOutputTechnology, generation: UUID? = nil,
               completion: @escaping @Sendable (NetworkHelperStatus?, String?) -> Void) {
        queue.async { [self] in
            do {
                let runtime: NetworkHelperRuntime
                #if DEBUG
                if let recordingAdapter { runtime = .recording(recordingAdapter) }
                else { runtime = try NetworkHelperRuntime(technology: technology, generation: generation) }
                if videoTrace == nil, recordingScheduler == nil {
                    videoTrace = NetworkVideoTrace.fromEnvironment(generation: generation, technology: technology)
                }
                #else
                runtime = try NetworkHelperRuntime(technology: technology, generation: generation)
                #endif
                guard runtime.createSender(name: name), let actual = runtime.sourceName else {
                    runtime.close()
                    throw NetworkHelperError.message("The \(technology.title) source could not be created.")
                }
                let initial: NetworkHelperStatus? = lock.withLock {
                    guard case .idle = locked.phase else { return nil }
                    locked.phase = .running(runtime)
                    locked.report.runtimeVersion = runtime.version
                    locked.report.sourceName = actual
                    return locked.report
                }
                guard let initial else {
                    runtime.close()
                    completion(nil, "Output helper stopped before startup completed.")
                    return
                }
                #if DEBUG
                if let recordingScheduler {
                    let anchor = scheduler.startControlled(recordingScheduler) { [weak self] completed in
                        guard let self else { completed(); return }
                        self.queue.async { [self] in self.tick(); completed() }
                    }
                    pacingClock.anchor(at: anchor)
                    completion(initial, nil)
                    return
                }
                #endif
                let timerAnchor = scheduler.startTimer(on: queue) { [weak self] in self?.tick() }
                pacingClock.anchor(at: timerAnchor)
                #if DEBUG
                videoTrace?.started(runtimeVersion: runtime.version, timerAnchor: timerAnchor)
                #endif
                completion(initial, nil)
            } catch { completion(nil, error.localizedDescription) }
        }
    }
    func selectContent(epoch: UInt64, completion: @escaping @Sendable () -> Void) {
        lock.lock()
        if locked.contentEpoch != epoch { locked.lastAudioSample = nil }
        locked.contentEpoch = epoch; locked.pending = nil
        let scheduleVideoFence = !locked.videoFenceScheduled
        locked.videoFenceScheduled = true
        lock.unlock()
        // Audio's continuous clock cannot wait behind a codec/async-video
        // synchronization. Finish only admitted old-owner audio before ACK.
        // Video is serialized on its SDK queue and coalesces to the latest
        // owner while blocked. Its old SDK borrow remains leased until the next
        // async video send (or shutdown flush), which synchronizes that borrow.
        audioCalls.notify(queue: fences, execute: completion)
        if scheduleVideoFence {
            queue.async { [self] in
                let epoch = lock.withLock {
                    locked.videoFenceScheduled = false
                    return locked.contentEpoch
                }
                if currentEpoch != epoch { current = nil; currentEpoch = epoch }
            }
        }
    }
    func offer(_ surface: GPUFrameLease, epoch: UInt64 = 0) {
        lock.lock()
        guard !locked.phase.isStopped, epoch == locked.contentEpoch else { lock.unlock(); return }
        if locked.pending != nil { locked.report.replacedFrames &+= 1 }
        locked.report.gpuMilliseconds = surface.gpuMilliseconds
        locked.report.maximumGPUMilliseconds = max(locked.report.maximumGPUMilliseconds, surface.gpuMilliseconds)
        locked.report.surfacePoolHighWaterMark = max(locked.report.surfacePoolHighWaterMark, surface.poolOccupancy)
        locked.report.videoFormat = surface.format
        locked.pending = surface
        lock.unlock()
    }
    func status() -> NetworkHelperStatus {
        lock.lock(); var value = locked.report
        #if DEBUG
        value.audioCallInProgress = locked.audioInProgress
        value.videoCallInProgress = locked.videoInProgress
        #endif
        lock.unlock()
        #if DEBUG
        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) == 0 {
            value.processCPUSeconds = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        }
        #endif
        return value
    }
    enum AudioResult { case submitted, superseded, discontinuity }
    /// Called serially by the private audio mailbox's dedicated reader. SDK
    /// work never runs on the control queue or parks a GCD worker for input.
    func sendAudio(_ block: NetworkAudioBlock, epoch: UInt64) -> AudioResult {
        lock.lock()
        guard case .running(let runtime) = locked.phase, locked.contentEpoch == epoch else { lock.unlock(); return .superseded }
        guard !locked.audioInProgress, locked.lastAudioSample.map({ block.sampleTime == $0 + Int64(NetworkAudioBlock.samples) }) ?? true else {
            lock.unlock(); return .discontinuity
        }
        locked.audioInProgress = true; locked.lastAudioSample = block.sampleTime
        // Enter under the same lock as Stop's admission fence. The strong
        // runtime reference and group keep destruction behind accepted SDK work.
        audioCalls.enter()
        #if DEBUG
        let fault = locked.debugFault
        #endif
        lock.unlock()
        defer {
            lock.lock(); locked.audioInProgress = false; lock.unlock()
            audioCalls.leave()
        }
        #if DEBUG
        if fault == .audioStall { DispatchSemaphore(value: 0).wait() }
        #endif
        let started = DispatchTime.now().uptimeNanoseconds
        let age = max(0, Double(started) / 1_000_000 - Double(block.sampleTime) * 1000 / 48000)
        #if DEBUG
        NetworkAudioTrace.record("sdk-enter", sample: block.sampleTime)
        if NetworkAudioTrace.isEnabled {
            block.pcm.withUnsafeBytes { bytes in
                let samples = bytes.bindMemory(to: Float.self)
                if let first = samples.baseAddress, samples.count >= 1920 {
                    NetworkAudioTrace.record("sdk-energy", sample: block.sampleTime, frames: 960, sampleRate: 48000,
                        leftRMS: NetworkAudioTrace.rms(first, frames: 960),
                        rightRMS: NetworkAudioTrace.rms(first + 960, frames: 960))
                }
            }
        }
        #endif
        let returnedBytes = block.pcm.withUnsafeBytes { runtime.sendAudio($0.baseAddress!, sampleTime: block.sampleTime) }
        let duration = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        #if DEBUG
        NetworkAudioTrace.record("sdk-return", sample: block.sampleTime, sdkReturnBytes: returnedBytes)
        #endif
        // The same audio reader queries enqueue observations after consumption.
        // SDK return/zero remains an observation; raw-buffer ACK is unchanged.
        let observation = runtime.audioSubmissionObservation()
        lock.lock()
        locked.report.audioBlocks &+= 1; locked.report.lastAudioSample = block.sampleTime
        locked.report.lastAudioSDKReturnBytes = returnedBytes
        locked.report.audioSubmissionAgeMilliseconds = age
        locked.report.maximumAudioSubmissionAgeMilliseconds = max(locked.report.maximumAudioSubmissionAgeMilliseconds, age)
        locked.report.audioSubmissionMilliseconds = duration
        locked.report.maximumAudioSubmissionMilliseconds = max(locked.report.maximumAudioSubmissionMilliseconds, duration)
        observation?.apply(to: &locked.report)
        lock.unlock()
        return .submitted
    }
    #if DEBUG
    func injectFault(_ value: String) {
        lock.withLock { locked.debugFault = DebugFault(rawValue: value) }
    }
    #endif
    private func tick() {
        defer { scheduleNextVideoTick() }
        #if DEBUG
        var trace = videoTrace?.tick(firings: scheduler.pendingTimerFirings)
        defer {
            if var trace {
                trace.tickFinishedNanoseconds = DispatchTime.now().uptimeNanoseconds
                videoTrace?.record(trace)
            }
        }
        if recordingWakeDelayNanoseconds != 0 {
            // Recording fixture only: model finite owner-queue wake lateness
            // before admission/SDK entry, using real elapsed host time. This
            // changes neither the production scheduler nor the transmitted clock.
            trace?.injectedWakeDelayStartedNanoseconds = DispatchTime.now().uptimeNanoseconds
            _ = DispatchSemaphore(value: 0).wait(timeout: .now() + .nanoseconds(Int(recordingWakeDelayNanoseconds)))
            trace?.injectedWakeDelayFinishedNanoseconds = DispatchTime.now().uptimeNanoseconds
        }
        #endif
        lock.lock()
        guard case .running(let runtime) = locked.phase else { lock.unlock(); return }
        // Dispatch deadlines are not a minimum-spacing guarantee. Re-arm an
        // early wake without taking the pending latest frame or an SDK borrow.
        let now = scheduler.now()
        if pacingClock.isEarlyWake(at: now) {
            lock.unlock(); return
        }
        let next = locked.pending, epoch = locked.contentEpoch; locked.pending = nil
        #if DEBUG
        let fault = locked.debugFault
        if fault == .videoQueueDelayOnce { locked.debugFault = nil }
        #endif
        let callIndex = locked.report.submittedFrames &+ 1
        lock.unlock()
        if currentEpoch != epoch { current = nil; currentEpoch = epoch }
        if let next { current = next }
        guard let current else { return }
        #if DEBUG
        trace?.contentEpoch = epoch
        trace?.consumption = runtime.videoConsumption.rawValue
        trace?.format = current.format.rawValue
        trace?.rawByteCount = current.format.byteCount
        lock.withLock { locked.videoInProgress = true }
        defer { lock.withLock { locked.videoInProgress = false } }
        switch fault {
        case .sdkStall:
            DispatchSemaphore(value: 0).wait()
        case .sdkCrash:
            _exit(72)
        case .videoQueueDelayOnce:
            // Opt-in, finite owner-queue delay, deliberately OUTSIDE the timed
            // SDK call. It is never a production pacing policy or retry.
            trace?.injectedDelayStartedNanoseconds = DispatchTime.now().uptimeNanoseconds
            _ = DispatchSemaphore(value: 0).wait(timeout: .now() + .milliseconds(95))
            trace?.injectedDelayFinishedNanoseconds = DispatchTime.now().uptimeNanoseconds
        case .audioStall, nil:
            break
        }
        #endif
        // Timecode is monotonic and never follows a source player's seek/loop.
        let started = DispatchTime.now().uptimeNanoseconds
        let schedulingEntry = scheduler.now(fallback: started)
        let timecode = pacingClock.recordLiveEntry(schedulingEntry: schedulingEntry, transportStartedNanoseconds: started)
        let previous = borrowed
        #if DEBUG
        trace?.kind = "live"
        trace?.callIndex = callIndex
        trace?.timecode = timecode
        trace?.sdkEnteredNanoseconds = started
        #endif
        let returnedBytes = runtime.sendVideo(current.baseAddress, format: current.format, timecode: timecode)
        let finished = DispatchTime.now().uptimeNanoseconds
        #if DEBUG
        trace?.sdkReturnedNanoseconds = finished
        trace?.returnedBytes = returnedBytes
        #endif
        metrics.submitted(at: finished, newPictureProducedAt: current !== submittedPicture ? current.producedAtNanoseconds : nil)
        withExtendedLifetime(previous) {} // Previous async borrow is now synchronized.
        submittedPicture = current
        switch runtime.videoConsumption {
        case .synchronous: borrowed = nil
        case .borrowedUntilNextSendOrFlush: borrowed = current
        }
        let observation = runtime.videoSubmissionObservation(.init(contentEpoch: epoch, callIndex: callIndex,
            timecode: timecode, startedNanoseconds: started, finishedNanoseconds: finished,
            format: current.format, returnedBytes: returnedBytes))
        #if DEBUG
        trace?.observationFinishedNanoseconds = DispatchTime.now().uptimeNanoseconds
        #endif
        lock.lock(); locked.report.submittedFrames &+= 1; locked.report.lastTimecode = timecode
        locked.report.effectiveFramesPerSecond = metrics.framesPerSecond
        locked.report.slowCadence = metrics.slowCadence; locked.report.frameAgeMilliseconds = metrics.frameAgeMilliseconds
        locked.report.submissionMilliseconds = Double(finished - started) / 1_000_000
        observation.transport?.apply(to: &locked.report)
        locked.report.connections = observation.connections; lock.unlock()
    }
    private func scheduleNextVideoTick() {
        guard scheduler.isActive, !lock.withLock({ locked.phase.isStopped }) else { return }
        let deadline = pacingClock.nextDeadline(now: scheduler.now(), hasCurrentPicture: current != nil)
        scheduler.schedule(at: deadline)
    }
    func stop(colour: OutputColour, completion: @escaping @Sendable (NetworkHelperShutdown) -> Void) {
        queue.async { [self] in
            scheduler.cancel()
            let retiring: NetworkHelperRuntime? = lock.withLock {
                let active = locked.phase.runtime
                locked.phase = .stopped
                locked.pending = nil
                return active
            }
            // Finish admitted audio before destroying the shared sender. Both
            // workers remain isolated from control and the parent's UI thread.
            audioCalls.notify(queue: queue) { [self] in
                var report = NetworkHelperShutdown(terminalPixelBGRA: nil)
                if let retiring {
                    report = sendTerminalPicture(colour, runtime: retiring)
                    borrowed = nil; current = nil
                    // Explicitly destroy BEFORE completion exits the process.
                    // A local strong reference otherwise postpones deinit forever.
                    retiring.close()
                }
                #if DEBUG
                if let videoTrace {
                    // Snapshot only on the owner queue. Encoding and file I/O
                    // happen after SDK cleanup on a separate utility queue.
                    let expected = lock.withLock { locked.report.submittedFrames }
                    let shutdown = report
                    videoTrace.exportAfterStop(expectedLiveCalls: expected) { completion(shutdown) }
                    return
                }
                #endif
                completion(report)
            }
        }
    }
    private func sendTerminalPicture(_ colour: OutputColour, runtime: NetworkHelperRuntime) -> NetworkHelperShutdown {
        func byte(_ value: Double) -> UInt32 { UInt32((min(1, max(0, value)) * 255).rounded()) }
        let pixel = byte(colour.blue) | byte(colour.green) << 8 | byte(colour.red) << 16 | byte(colour.alpha) << 24
        let y = 0.2126 * colour.red + 0.7152 * colour.green + 0.0722 * colour.blue
        let luma = UInt32((16 + 219 * y).rounded())
        let u = UInt32((128 + 224 * (colour.blue - y) / 1.8556).rounded())
        let v = UInt32((128 + 224 * (colour.red - y) / 1.5748).rounded())
        let pair = u | luma << 8 | v << 16 | luma << 24
        let format: NetworkVideoPixelFormat = colour.alpha == 1 ? .uyvy : .uyva
        // One bounded shutdown buffer, independent of GPU leases still in use.
        // A single constant colour needs no GPU scheduling during teardown.
        var pixels = [UInt32](repeating: pair, count: format.byteCount / 4)
        if format == .uyva {
            _ = pixels.withUnsafeMutableBytes { bytes in
                bytes.baseAddress!.advanced(by: NetworkHelperWire.width * NetworkHelperWire.height * 2)
                    .initializeMemory(as: UInt8.self, repeating: UInt8(byte(colour.alpha)), count: NetworkHelperWire.width * NetworkHelperWire.height)
            }
        }
        let timecode = pacingClock.nextTerminalTimecode(nowNanoseconds: DispatchTime.now().uptimeNanoseconds)
        pixels.withUnsafeMutableBytes { bytes in
            #if DEBUG
            var trace = videoTrace?.terminal(consumption: runtime.videoConsumption, format: format, timecode: timecode)
            trace?.sdkEnteredNanoseconds = DispatchTime.now().uptimeNanoseconds
            #endif
            let returned = runtime.sendVideo(bytes.baseAddress!, format: format, timecode: timecode)
            #if DEBUG
            trace?.sdkReturnedNanoseconds = DispatchTime.now().uptimeNanoseconds
            trace?.returnedBytes = returned
            #else
            _ = returned
            #endif
            runtime.flush()
            #if DEBUG
            if var trace {
                trace.tickFinishedNanoseconds = DispatchTime.now().uptimeNanoseconds
                videoTrace?.record(trace)
            }
            #endif
        }
        return .init(terminalPixelBGRA: pixel, videoFormat: format, terminalUYVY: pair, terminalAlpha: UInt8(byte(colour.alpha)))
    }
}
