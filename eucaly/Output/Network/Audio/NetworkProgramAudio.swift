@preconcurrency import AVFoundation

/// All sender buses use the same 960-sample host grid. A route change takes
/// effect on one future block boundary, so queues draining in different orders
/// cannot put the same music block on both the former and new destinations.
nonisolated final class NetworkMusicRoute: @unchecked Sendable {
    private struct Change { let sample: Int64; let destination: UUID? }
    private let lock = NSLock()
    private var changes: [Change] = []
    func select(_ destination: UUID?, effectiveSample: Int64? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard changes.last?.destination != destination || changes.isEmpty else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock()).convertScale(48000, method: .roundHalfAwayFromZero).value
        let boundary = effectiveSample ?? ((now / 960 + 1) * 960)
        if changes.last?.sample == boundary { changes.removeLast() }
        changes.append(.init(sample: boundary, destination: destination))
        if changes.count > 64 { changes.removeFirst(changes.count - 64) }
    }
    func destination(at sample: Int64) -> UUID? {
        lock.lock(); defer { lock.unlock() }
        return changes.last(where: { $0.sample <= sample })?.destination
    }
}

/// The route is sampled once per 20 ms block. Music is added to at most one
/// output, even while the operator changes routing; video follows each output’s owning workspace.
nonisolated final class NetworkAudioDistribution: @unchecked Sendable {
    struct Target: Sendable {
        let id: UUID
        let send: @Sendable (NetworkAudioBlock) -> Void
    }
    private let lock = NSLock()
    private var targets: [Target] = []
    private var music: UUID?
    private var stopped = false
    private let sharedMusicRoute: NetworkMusicRoute?
    init(musicRoute: NetworkMusicRoute? = nil) { sharedMusicRoute = musicRoute }
    func configure(_ targets: [Target], music: UUID?) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        self.targets = Array(targets.prefix(16)); self.music = music
        lock.unlock()
    }
    func stop() {
        lock.lock()
        stopped = true
        targets.removeAll()
        music = nil
        lock.unlock()
    }
    func remove(_ id: UUID) { lock.lock(); targets.removeAll { $0.id == id }; lock.unlock() }
    func deliver(program: AVAudioPCMBuffer, background: AVAudioPCMBuffer, time: AVAudioTime) {
        guard program.frameLength == 960, background.frameLength == 960,
              program.format.channelCount == 2, background.format.channelCount == 2,
              let video = program.floatChannelData, let song = background.floatChannelData else { return }
        lock.lock(); let outputs = stopped ? [] : targets, localSelection = music; lock.unlock()
        guard !outputs.isEmpty else { return }
        let selected: UUID?
        if let sharedMusicRoute { selected = sharedMusicRoute.destination(at: time.sampleTime) }
        else { selected = localSelection }
        for output in outputs {
            var samples = [Float](repeating: 0, count: 1920)
            for channel in 0..<2 {
                for frame in 0..<960 {
                    let sum = video[channel][frame] + (selected == output.id ? song[channel][frame] : 0)
                    samples[channel * 960 + frame] = sum.isFinite ? min(1, max(-1, sum)) : 0
                }
            }
            let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
            output.send(.init(sampleTime: time.sampleTime, pcm: data))
        }
    }
}

@MainActor
final class NetworkProgramAudio {
    private nonisolated final class RunningSession {
        let bus: ProgramAudioBus
        let distribution: NetworkAudioDistribution
        var videoSource: PlayerProgramAudioSource?
        var musicSource: PlayerProgramAudioSource?
        weak var runtime: OutputMediaRuntime?
        weak var session: PresentationSession?
        var timer: Timer?
        var timingActivity: NSObjectProtocol?
        var receivesMusic = false
        var reportedFailures: Set<UUID> = []

        init(bus: ProgramAudioBus, distribution: NetworkAudioDistribution, timingActivity: NSObjectProtocol?) {
            self.bus = bus
            self.distribution = distribution
            self.timingActivity = timingActivity
        }
    }

    private nonisolated enum State {
        case stopped
        case running(RunningSession)
    }

    var sourceFailed: ((String) -> Void)?
    private let musicRoute: NetworkMusicRoute?
    private let makeBus: (@escaping ProgramAudioBus.StemDelivery) -> ProgramAudioBus
    private var state: State = .stopped
    init(musicRoute: NetworkMusicRoute? = nil,
         makeBus: @escaping (@escaping ProgramAudioBus.StemDelivery) -> ProgramAudioBus = { ProgramAudioBus(deliverStems: $0) }) {
        self.musicRoute = musicRoute; self.makeBus = makeBus
    }
    #if DEBUG
    var isVideoSourcePreparedForTests: Bool {
        if case .running(let running) = state { return running.videoSource?.isPrepared == true }
        return false
    }
    #endif
    func update(targets: [NetworkAudioDistribution.Target], music: UUID?, preparing: Bool, wantsVideo: Bool,
                runtime: OutputMediaRuntime, session: PresentationSession?) {
        guard !targets.isEmpty || preparing else { stop(); return }
        let running: RunningSession
        switch state {
        case .running(let existing):
            running = existing
        case .stopped:
            // This process owns the PCM clock; the separate helper's activity
            // cannot describe its deadlines. Keep the latency hint scoped to
            // live network audio. The output coordinator still owns sleep policy.
            let timingActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Producing live network output audio")
            let distribution = NetworkAudioDistribution(musicRoute: musicRoute)
            let bus = makeBus { distribution.deliver(program: $0, background: $1, time: $2) }
            bus.setSourceFailureHandler { [weak self] id, reason in
                Task { @MainActor [weak self] in
                    self?.reportFailure(id, reason: reason)
                }
            }
            bus.start(at: CMClockGetTime(CMClockGetHostTimeClock()))
            let created = RunningSession(bus: bus, distribution: distribution, timingActivity: timingActivity)
            created.timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
            state = .running(created)
            running = created
        }
        running.runtime = wantsVideo ? runtime : nil
        running.session = music != nil ? session : nil
        running.receivesMusic = music.map { selected in targets.contains { $0.id == selected } } ?? false
        refresh(running)
        guard case .running(let active) = state, active === running else { return }
        let distribution = running.distribution
        running.bus.updateDelivery { distribution.configure(targets, music: music) }
    }
    private func refresh() {
        guard case .running(let running) = state else { return }
        refresh(running)
    }
    private func refresh(_ running: RunningSession) {
        if let player = running.runtime?.program {
            if running.videoSource?.matches(player) != true {
                running.videoSource?.stop()
                running.videoSource = PlayerProgramAudioSource(
                    player: player,
                    mixer: running.bus,
                    programGain: running.runtime?.programAudioGain
                )
            }
            running.videoSource?.refresh()
        } else {
            running.videoSource?.stop()
            running.videoSource = nil
        }
        if let player = running.session?.programBackgroundAudioPlayer {
            if running.musicSource?.matches(player) != true {
                running.musicSource?.stop()
                running.musicSource = PlayerProgramAudioSource(
                    player: player,
                    mixer: running.bus,
                    background: true,
                    programGain: running.session?.backgroundAudioGain
                )
            }
            running.musicSource?.refresh()
        } else {
            running.musicSource?.stop()
            running.musicSource = nil
        }
        for source in [running.videoSource, running.receivesMusic ? running.musicSource : nil].compactMap({ $0 }) {
            if let reason = source.failureReason { reportFailure(source.sourceID, reason: reason) }
        }
    }
    private func reportFailure(_ id: UUID, reason: String) {
        guard case .running(let running) = state,
              running.videoSource?.sourceID == id || (running.receivesMusic && running.musicSource?.sourceID == id),
              running.reportedFailures.insert(id).inserted else { return }
        sourceFailed?(reason)
    }
    func stop() {
        guard case .running(let running) = state else { return }
        state = .stopped
        running.distribution.stop()
        running.timer?.invalidate(); running.timer = nil
        running.videoSource?.stop(); running.musicSource?.stop()
        running.videoSource = nil; running.musicSource = nil
        running.receivesMusic = false; running.reportedFailures.removeAll()
        running.bus.stop(); running.runtime = nil; running.session = nil
        if let timingActivity = running.timingActivity {
            running.timingActivity = nil
            ProcessInfo.processInfo.endActivity(timingActivity)
        }
    }
    private nonisolated struct MainTeardown: @unchecked Sendable {
        let timer: Timer?
        let video: PlayerProgramAudioSource?
        let music: PlayerProgramAudioSource?
        @MainActor func finish() {
            timer?.invalidate()
            video?.stop()
            music?.stop()
        }
    }

    deinit {
        guard case .running(let running) = state else { return }
        running.distribution.stop()
        running.bus.stop()
        if let timingActivity = running.timingActivity { ProcessInfo.processInfo.endActivity(timingActivity) }
        let teardown = MainTeardown(timer: running.timer, video: running.videoSource, music: running.musicSource)
        DispatchQueue.main.async { MainActor.assumeIsolated { teardown.finish() } }
    }
}
