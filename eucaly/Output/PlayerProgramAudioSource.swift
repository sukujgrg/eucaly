@preconcurrency import AVFoundation

/// Asset PCM is decoded ahead of the existing player's clock, independently of
/// its local audio queue. That queue's processing tap can omit source samples
/// at resume and deliver steady PCM after its programme deadline. Neither its
/// effects latency nor its missing samples belong in the transmitted programme.
nonisolated private final class PlayerAssetAudioDecoder: @unchecked Sendable {
    private nonisolated enum Status: Equatable {
        case idle
        case preparing
        case ready
        case failed(String)
        case stopped

        var isOperational: Bool {
            switch self {
            case .idle, .preparing, .ready: return true
            case .failed, .stopped: return false
            }
        }
    }

    private nonisolated struct SourceConfiguration {
        let asset: AVAsset
        let tracks: [AVAssetTrack]
        let audioMix: AVAudioMix?
    }

    private nonisolated struct ReadingPipeline {
        let config: SourceConfiguration
        let reader: AVAssetReader
        let output: AVAssetReaderAudioMixOutput
        var timer: DispatchSourceTimer?
        var decodedEnd: CMTime
    }

    private nonisolated struct ExhaustedPipeline {
        let config: SourceConfiguration
        var timer: DispatchSourceTimer?
        var decodedEnd: CMTime
    }

    private nonisolated enum Pipeline {
        case unconfigured
        case silent
        case reading(ReadingPipeline)
        case exhausted(ExhaustedPipeline)
        case terminated
    }

    let id = UUID()
    private struct Packet {
        let sequence: UInt64
        let input: ProgramAudioBus.Input
        var end: CMTime { CMTimeRangeGetEnd(input.range) }
        var bytes: Int { input.byteCount }
    }
    private final class Client {
        weak var mixer: ProgramAudioBus?
        var users = 1
        var sequence: UInt64?
        let background: Bool
        init(_ mixer: ProgramAudioBus, background: Bool) { self.mixer = mixer; self.background = background }
    }
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "eucaly.program-audio.decode", qos: .userInitiated)
    private var clients: [ObjectIdentifier: Client] = [:]
    private var cache: [Packet] = []
    private var nextSequence: UInt64 = 0
    private var timebase: CMTimebase?
    private var status: Status = .idle
    private var preparedTrackCount = 0
    private var discardedThrough = CMTime.zero
    private var wakePending = false
    var isPrepared: Bool { lock.withLock { status == .ready } }
    var failureReason: String? {
        lock.withLock {
            if case .failed(let reason) = status { return reason }
            return nil
        }
    }
    var trackCount: Int { lock.withLock { preparedTrackCount } }
    // Pipeline (reader, output and timer) belongs exclusively to the decoding queue.
    private var pipeline: Pipeline = .unconfigured

    func add(_ mixer: ProgramAudioBus, background: Bool) {
        lock.lock(); defer { lock.unlock() }
        let key = ObjectIdentifier(mixer)
        if let client = clients[key], client.mixer === mixer {
            precondition(client.background == background, "A shared player must have one stem per mixer")
            client.users += 1
        } else {
            mixer.setBackground(background, id: id)
            clients[key] = Client(mixer, background: background)
            if case .failed(let reason) = status {
                mixer.sourceFailed(id, reason: reason)
            } else if status.isOperational {
                flush()
            }
        }
    }
    func remove(_ mixer: ProgramAudioBus) {
        lock.lock()
        let key = ObjectIdentifier(mixer)
        if let client = clients[key] {
            client.users -= 1
            if client.users == 0 { clients[key] = nil; mixer.remove(id) }
        }
        lock.unlock()
    }
    func update(from player: AVPlayer, item: AVPlayerItem, programGain: ProgramAudioGain?) {
        let current = player.currentItem === item
        let base = current ? item.timebase : nil
        // A pause/EOF is a clock transition, not a programme mute. Keeping the
        // gain lets the mixer render any samples before that transition even
        // when its next block runs after the player has stopped. Explicit mute
        // still closes audible admission immediately through the supplied gain.
        let gain = current ? (programGain?.value ?? (player.isMuted ? 0 : player.volume)) : 0
        let paused = player.rate == 0
        lock.lock()
        guard status.isOperational else { lock.unlock(); return }
        timebase = base
        for client in clients.values { client.mixer?.setPlaybackClock(base, gain: gain, id: id, paused: paused) }
        flush(); lock.unlock()
        wake()
    }
    private func flush() {
        guard let timebase else { return }
        guard CMTimebaseGetEffectiveRate(timebase) > 0, let last = cache.last else { return }
        for client in clients.values {
            guard let mixer = client.mixer else { continue }
            let inputs = cache.filter { packet in client.sequence.map { packet.sequence > $0 } ?? true }.map(\.input)
            if mixer.append(inputs, id: id) { client.sequence = last.sequence }
        }
    }
    func prepare(asset: AVAsset, tracks: [AVAssetTrack], audioMix: AVAudioMix?) {
        let shouldPrepare = lock.withLock { () -> Bool in
            guard status.isOperational else { return false }
            if status == .idle { status = .preparing }
            return true
        }
        guard shouldPrepare else { return }
        queue.async { [self] in
            guard lock.withLock({ status.isOperational }) else { terminatePipeline(); return }
            lock.withLock { preparedTrackCount = tracks.count }
            guard !tracks.isEmpty else {
                pipeline = .silent
                lock.withLock { if status.isOperational { status = .ready } }
                return
            }
            let config = SourceConfiguration(asset: asset, tracks: tracks, audioMix: audioMix)
            let position = lock.withLock { timebase.map(CMTimebaseGetTime) } ?? .zero
            reset(config: config, timer: nil, at: position.isNumeric ? max(.zero, position - CMTime(value: 960, timescale: 48000)) : .zero)
            pump()
            guard lock.withLock({ status.isOperational }) else { terminatePipeline(); return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
            timer.setEventHandler { [weak self] in self?.pump() }
            attachTimer(timer)
            timer.resume()
        }
    }
    private func attachTimer(_ timer: DispatchSourceTimer) {
        switch pipeline {
        case .reading(var state):
            state.timer?.cancel()
            state.timer = timer
            pipeline = .reading(state)
        case .exhausted(var state):
            state.timer?.cancel()
            state.timer = timer
            pipeline = .exhausted(state)
        case .unconfigured, .silent, .terminated:
            timer.cancel()
        }
    }
    private func reset(config: SourceConfiguration, timer: DispatchSourceTimer?, at time: CMTime) {
        if case .reading(let existing) = pipeline {
            existing.reader.cancelReading()
        }
        lock.withLock { cache.removeAll(); discardedThrough = time }
        guard !config.tracks.isEmpty else {
            timer?.cancel()
            pipeline = .silent
            return
        }
        do {
            let reader = try AVAssetReader(asset: config.asset)
            let output = AVAssetReaderAudioMixOutput(audioTracks: config.tracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: true
            ])
            output.audioMix = config.audioMix
            output.alwaysCopiesSampleData = false
            reader.timeRange = CMTimeRange(start: max(.zero, time), duration: .positiveInfinity)
            guard reader.canAdd(output) else {
                timer?.cancel()
                pipeline = .terminated
                fail("The media's programme audio cannot be decoded.")
                return
            }
            reader.add(output)
            guard reader.startReading() else {
                timer?.cancel()
                pipeline = .terminated
                fail("The media's programme audio decoder could not start.")
                return
            }
            pipeline = .reading(ReadingPipeline(
                config: config,
                reader: reader,
                output: output,
                timer: timer,
                decodedEnd: time
            ))
        } catch {
            timer?.cancel()
            pipeline = .terminated
            fail("The media's programme audio could not be opened.")
        }
    }
    private func wake() {
        let needed = lock.withLock {
            guard status.isOperational, !wakePending else { return false }
            wakePending = true; return true
        }
        if needed {
            queue.async { [self] in lock.withLock { wakePending = false }; pump() }
        }
    }
    private func pump() {
        let state = lock.withLock { (status.isOperational, timebase, discardedThrough) }
        guard state.0 else { return }
        let playbackTime = state.1.map(CMTimebaseGetTime).flatMap { $0.isNumeric ? $0 : nil } ?? .zero
        // A scheduled/prerolled player may temporarily map host time before
        // asset zero. There is nothing earlier to decode: retain the prepared
        // beginning instead of repeatedly rebuilding the reader at zero. This
        // clamps only the decode cursor; mixer clocks keep the real mapping.
        let now = max(.zero, playbackTime)

        switch pipeline {
        case .unconfigured, .silent, .terminated:
            return
        case .exhausted(let exhaustedState):
            if now < state.2 - CMTime(value: 1, timescale: 48000) {
                reset(
                    config: exhaustedState.config,
                    timer: exhaustedState.timer,
                    at: max(.zero, now - CMTime(value: 960, timescale: 48000))
                )
            } else {
                lock.withLock {
                    guard status.isOperational else { return }
                    status = .ready
                    flush()
                }
                return
            }
        case .reading(let readingState):
            // Reposition only when playback leaves the retained decoded interval.
            if now < state.2 - CMTime(value: 1, timescale: 48000)
                || now > readingState.decodedEnd + CMTime(value: 9600, timescale: 48000) {
                reset(
                    config: readingState.config,
                    timer: readingState.timer,
                    at: max(.zero, now - CMTime(value: 960, timescale: 48000))
                )
            }
        }

        guard case .reading(var reading) = pipeline else { return }
        let horizon = max(.zero, now) + CMTime(value: 48000, timescale: 48000)
        var reachedEOF = false
        for _ in 0..<16 {
            guard reading.decodedEnd < horizon else { break }
            guard let sample = reading.output.copyNextSampleBuffer() else {
                if reading.reader.status == .failed {
                    fail("Programme audio decoding failed. Choose Retry to restart this source.")
                    return
                }
                reachedEOF = true
                break
            }
            guard let description = CMSampleBufferGetFormatDescription(sample) else { fail("Programme audio has no PCM format."); return }
            let format = AVAudioFormat(cmAudioFormatDescription: description)
            let frames = CMSampleBufferGetNumSamples(sample)
            guard frames > 0, frames <= ProgramAudioBus.maximumBufferedBytes / 8 else {
                fail("Programme audio exceeded its bounded PCM buffer size."); return
            }
            let fits = lock.withLock {
                var bytes = cache.reduce(0, { $0 + $1.bytes })
                let cutoff = now - CMTime(value: 960, timescale: 48000)
                // Retain rendered history as well as lookahead. An internal
                // player-clock rewind may request it again. Evict only when
                // the existing bounds require it, keeping unplayed PCM.
                while (cache.count >= 256 || bytes + frames * 8 > ProgramAudioBus.maximumBufferedBytes),
                      let oldest = cache.first, oldest.end < cutoff {
                    bytes -= cache.removeFirst().bytes
                    discardedThrough = max(discardedThrough, oldest.end)
                }
                return cache.count < 256 && bytes + frames * 8 <= ProgramAudioBus.maximumBufferedBytes
            }
            guard fits,
                  format.sampleRate == 48000, format.channelCount == 2,
                  format.commonFormat == .pcmFormatFloat32, !format.isInterleaved,
                  let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
                fail("Programme audio returned an unsupported PCM buffer."); return
            }
            pcm.frameLength = AVAudioFrameCount(frames)
            guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames), into: pcm.mutableAudioBufferList) == noErr else {
                fail("Programme audio PCM could not be copied."); return
            }
            let start = CMSampleBufferGetPresentationTimeStamp(sample)
            let duration = CMSampleBufferGetDuration(sample)
            guard start.isNumeric, duration.isNumeric, duration > .zero else {
                fail("Programme audio returned an invalid asset range."); return
            }
            let input = ProgramAudioBus.Input(pcm, at: start, duration: duration)
            reading.decodedEnd = CMTimeRangeGetEnd(input.range)
            lock.lock()
            guard status.isOperational else { lock.unlock(); return }
            cache.append(Packet(sequence: nextSequence, input: input)); nextSequence &+= 1
            let bytes = cache.reduce(0) { $0 + $1.bytes }, packets = cache.count
            flush(); lock.unlock()
            #if DEBUG
            NetworkAudioTrace.record("asset-source", queued: bytes, source: id,
                mediaSample: start.convertScale(48000, method: .roundHalfAwayFromZero).value,
                frames: frames, covered: packets, sampleRate: format.sampleRate)
            NetworkAudioTrace.record("asset-range-end", source: id,
                mediaSample: reading.decodedEnd.convertScale(48000, method: .roundHalfAwayFromZero).value)
            #endif
        }

        if reachedEOF {
            reading.reader.cancelReading()
            pipeline = .exhausted(ExhaustedPipeline(
                config: reading.config,
                timer: reading.timer,
                decodedEnd: reading.decodedEnd
            ))
        } else {
            pipeline = .reading(reading)
        }
        let becameReady = reading.decodedEnd >= horizon || reachedEOF
        lock.withLock {
            guard status.isOperational else { return }
            if becameReady { status = .ready }
            flush()
        }
    }
    private func terminatePipeline() {
        switch pipeline {
        case .reading(let state):
            state.timer?.cancel()
            state.reader.cancelReading()
        case .exhausted(let state):
            state.timer?.cancel()
        case .unconfigured, .silent, .terminated:
            break
        }
        pipeline = .terminated
    }
    func fail(_ reason: String) {
        lock.lock()
        guard status.isOperational else { lock.unlock(); return }
        status = .failed(reason)
        cache.removeAll()
        for client in clients.values { client.mixer?.sourceFailed(id, reason: reason) }
        lock.unlock()
        queue.async { [self] in
            terminatePipeline()
        }
    }
    func stop() {
        lock.withLock {
            status = .stopped
            cache.removeAll()
            clients.removeAll()
        }
        queue.async { [self] in
            terminatePipeline()
        }
    }
    #if DEBUG
    func simulateFailureForTests(_ reason: String) {
        fail(reason)
    }
    func pipelineSnapshotForTests() async -> (isTerminated: Bool, hasTimer: Bool, hasReader: Bool) {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                switch pipeline {
                case .reading(let state):
                    continuation.resume(returning: (false, state.timer != nil, true))
                case .exhausted(let state):
                    continuation.resume(returning: (false, state.timer != nil, false))
                case .terminated:
                    continuation.resume(returning: (true, false, false))
                case .unconfigured, .silent:
                    continuation.resume(returning: (false, false, false))
                }
            }
        }
    }
    #endif
}

@MainActor
private final class SharedPlayerProgramAudio {
    private nonisolated enum Phase {
        case preparing(task: Task<Void, Never>, prerolling: Bool)
        case active
        case stopped
    }

    let source = PlayerAssetAudioDecoder()
    var users = 0
    private weak var player: AVPlayer?
    private let item: AVPlayerItem?
    private var phase: Phase = .active
    private var observations: [NSKeyValueObservation] = []
    private var observedTimebase: CMTimebase?
    private var timebaseObservers: [NSObjectProtocol] = []
    let programGain: ProgramAudioGain?
    var isStopped: Bool {
        if case .stopped = phase { return true }
        return false
    }

    init(player: AVPlayer, programGain: ProgramAudioGain?) {
        self.player = player; item = player.currentItem; self.programGain = programGain
        let item = item, source = source
        observations = [player.observe(\.rate) { [weak player, weak item] _, _ in
            if let player, let item { source.update(from: player, item: item, programGain: programGain) }
        }, player.observe(\.isMuted) { [weak player, weak item] _, _ in
            if let player, let item { source.update(from: player, item: item, programGain: programGain) }
        }, player.observe(\.volume) { [weak player, weak item] _, _ in
            if let player, let item { source.update(from: player, item: item, programGain: programGain) }
        }]
        #if DEBUG
        observations.append(player.observe(\.timeControlStatus, options: [.initial, .new]) { _, change in
            guard NetworkAudioTrace.isEnabled, let status = change.newValue else { return }
            // Read the notification payload. Re-entering currentTime() inside
            // a synchronous CoreMedia/KVO callback can invert AVPlayer locks.
            NetworkAudioTrace.record("player-control-status", queued: Int(status.rawValue), source: source.id)
        })
        #endif
        if let item {
            observations.append(item.observe(\.status) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.refresh() }
            })
        }
        let preparationTask = Task { [weak self] in
            do {
                guard let item else {
                    if let self, case .preparing = self.phase { self.phase = .active }
                    return
                }
                let tracks = try await item.asset.loadTracks(withMediaType: .audio)
                while item.status == .unknown {
                    try Task.checkCancellation()
                    try await Task.sleep(for: .milliseconds(10))
                }
                guard !Task.isCancelled, let self, case .preparing(let task, _) = self.phase else { return }
                guard item.status == .readyToPlay else {
                    source.fail("The programme player could not load its audio.")
                    self.phase = .active
                    return
                }
                if let player = self.player, player.currentItem === item, player.rate == 0 {
                    // Prepare the paused native playback pipeline as well as
                    // asset PCM before reporting readiness. Preroll neither
                    // starts playback nor changes its position or output gain.
                    self.phase = .preparing(task: task, prerolling: true)
                    _ = await player.preroll(atRate: 1)
                    guard !Task.isCancelled, case .preparing = self.phase,
                          self.player === player, player.currentItem === item else { return }
                    self.phase = .preparing(task: task, prerolling: false)
                }
                guard case .preparing = self.phase else { return }
                let enabled = Set(item.tracks.filter(\.isEnabled).compactMap { $0.assetTrack?.trackID })
                source.prepare(asset: item.asset, tracks: tracks.filter { enabled.contains($0.trackID) }, audioMix: item.audioMix)
                self.phase = .active
                self.refresh()
            } catch is CancellationError { }
            catch {
                if let self, case .preparing = self.phase {
                    source.fail("The media's programme audio tracks could not be loaded.")
                    self.phase = .active
                }
            }
        }
        phase = .preparing(task: preparationTask, prerolling: false)
        refresh()
    }
    func matches(_ value: AVPlayer) -> Bool {
        guard !isStopped else { return false }
        return player === value && item === value.currentItem
    }
    func refresh() {
        guard !isStopped, let item, let player else { return }
        let timebase = item.timebase
        if observedTimebase !== timebase {
            timebaseObservers.forEach { NotificationCenter.default.removeObserver($0) }
            observedTimebase = timebase
            timebaseObservers = timebase.map { clock in
                [kCMTimebaseNotification_EffectiveRateChanged, kCMTimebaseNotification_TimeJumped].map { name in
                    NotificationCenter.default.addObserver(forName: .init(name as String), object: clock, queue: nil) { [weak player, weak item, source, programGain] _ in
                        if let player, let item { source.update(from: player, item: item, programGain: programGain) }
                    }
                }
            } ?? []
        }
        source.update(from: player, item: item, programGain: programGain)
    }
    func stop() {
        guard !isStopped else { return }
        if case .preparing(let task, let prerolling) = phase {
            task.cancel()
            if prerolling, let player, player.currentItem === item { player.cancelPendingPrerolls() }
        }
        phase = .stopped
        source.stop()
        observations.forEach { $0.invalidate() }; observations.removeAll()
        timebaseObservers.forEach { NotificationCenter.default.removeObserver($0) }; timebaseObservers.removeAll()
        observedTimebase = nil
    }
    deinit {
        if case .preparing(let task, _) = phase {
            task.cancel()
        }
        source.stop()
        observations.forEach { $0.invalidate() }
        timebaseObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }
}

@MainActor
final class PlayerProgramAudioSource {
    private nonisolated enum Lease {
        case active(key: ObjectIdentifier, shared: SharedPlayerProgramAudio, mixer: ProgramAudioBus)
        case released(shared: SharedPlayerProgramAudio)
    }

    private static var sources: [ObjectIdentifier: SharedPlayerProgramAudio] = [:]
    private var lease: Lease
    private var shared: SharedPlayerProgramAudio {
        switch lease {
        case .active(_, let shared, _), .released(let shared):
            return shared
        }
    }
    var isPrepared: Bool { shared.source.isPrepared }
    var trackCount: Int { shared.source.trackCount }
    var sourceID: UUID { shared.source.id }
    var failureReason: String? { shared.source.failureReason }
    init(player: AVPlayer, mixer: ProgramAudioBus, background: Bool = false, programGain: ProgramAudioGain? = nil) {
        let key = ObjectIdentifier(player)
        let shared: SharedPlayerProgramAudio
        if let existing = Self.sources[key], existing.matches(player) {
            precondition(existing.programGain === programGain)
            shared = existing
        } else {
            shared = SharedPlayerProgramAudio(player: player, programGain: programGain)
            Self.sources[key] = shared
        }
        shared.users += 1
        shared.source.add(mixer, background: background)
        lease = .active(key: key, shared: shared, mixer: mixer)
        shared.refresh()
    }
    func matches(_ player: AVPlayer) -> Bool {
        guard case .active(_, let shared, _) = lease else { return false }
        return shared.matches(player)
    }
    func refresh() {
        guard case .active(_, let shared, _) = lease else { return }
        shared.refresh()
    }
    func stop() {
        guard case .active(let key, let shared, let mixer) = lease else { return }
        lease = .released(shared: shared)
        Self.release(key: key, shared: shared, mixer: mixer)
    }
    private static func release(key: ObjectIdentifier, shared: SharedPlayerProgramAudio, mixer: ProgramAudioBus) {
        shared.source.remove(mixer)
        shared.users -= 1
        if shared.users == 0 {
            shared.stop()
            if Self.sources[key] === shared { Self.sources[key] = nil }
        }
    }
    deinit {
        guard case .active(let key, let shared, let mixer) = lease else { return }
        // Release the shared player reference safely on MainActor if a caller
        // drops this lease without calling stop() explicitly.
        Task { @MainActor in
            Self.release(key: key, shared: shared, mixer: mixer)
        }
    }
    #if DEBUG
    static var activeSharedSourceCountForTests: Int { sources.count }
    var isSharedStoppedForTests: Bool { shared.isStopped }
    func simulateFailureForTests(_ reason: String) {
        shared.source.simulateFailureForTests(reason)
    }
    func pipelineSnapshotForTests() async -> (isTerminated: Bool, hasTimer: Bool, hasReader: Bool) {
        await shared.source.pipelineSnapshotForTests()
    }
    #endif
}
