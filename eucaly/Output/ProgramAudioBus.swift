@preconcurrency import AVFoundation
import Darwin

/// The programme level sent to outputs, independently of AVPlayer's local
/// playback volume. The audio callback reads this snapshot off the main actor.
nonisolated final class ProgramAudioGain: @unchecked Sendable {
    private let lock = NSLock()
    private var level: Float = 1
    var value: Float { lock.lock(); defer { lock.unlock() }; return level }
    func set(_ value: Float) {
        lock.lock(); level = value.isFinite ? min(1, max(0, value)) : 0; lock.unlock()
    }
}

/// AVAudioPCMBuffer lazily constructs typed channel tables. Even read-only
/// access to a cold buffer can race when several destinations first use it.
/// Capture its metadata and raw planes on the producer before fanout, retaining
/// the buffer only as the sample-memory owner. No consumer re-enters that owner.
nonisolated private final class ProgramPCMStorage: @unchecked Sendable {
    private struct Plane {
        let channels: UInt32
        let bytes: UInt32
        let data: UnsafeMutableRawPointer?
    }
    private final class ConversionMetadata {
        let list: UnsafeMutableAudioBufferListPointer
        init(_ planes: [Plane]) {
            list = AudioBufferList.allocate(maximumBuffers: planes.count)
            for (index, plane) in planes.enumerated() {
                list[index] = AudioBuffer(mNumberChannels: plane.channels, mDataByteSize: plane.bytes, mData: plane.data)
            }
        }
        deinit { free(list.unsafeMutablePointer) }
    }
    struct Stereo {
        let left: UnsafePointer<Float>
        let right: UnsafePointer<Float>
    }
    private let owner: AVAudioPCMBuffer
    let format: AVAudioFormat
    let frameLength: Int
    let sampleRate: Double
    private let commonFormat: AVAudioCommonFormat
    private let planes: [Plane]
    let stereo: Stereo?
    let byteCount: Int

    init(_ buffer: AVAudioPCMBuffer) {
        owner = buffer
        let format = buffer.format, frames = Int(buffer.frameLength)
        self.format = format; frameLength = frames; sampleRate = format.sampleRate
        commonFormat = format.commonFormat
        let planes: [Plane] = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList)).map {
            Plane(channels: $0.mNumberChannels, bytes: $0.mDataByteSize, data: $0.mData)
        }
        self.planes = planes; byteCount = planes.reduce(0) { $0 + Int($1.bytes) }
        if format.commonFormat == .pcmFormatFloat32, !format.isInterleaved, format.channelCount == 2,
           planes.count == 2, planes.allSatisfy({ $0.channels == 1 && Int($0.bytes) >= frames * MemoryLayout<Float>.stride }),
           let left = planes[0].data, let right = planes[1].data {
            stereo = Stereo(left: UnsafePointer(left.assumingMemoryBound(to: Float.self)),
                            right: UnsafePointer(right.assumingMemoryBound(to: Float.self)))
        } else { stereo = nil }
    }

    var isAllZero: Bool {
        switch commonFormat {
        case .pcmFormatFloat32, .pcmFormatFloat64, .pcmFormatInt16, .pcmFormatInt32: break
        default: return false
        }
        return !planes.isEmpty && planes.allSatisfy {
            guard let data = $0.data else { return false }
            return UnsafeRawBufferPointer(start: data, count: Int($0.bytes)).allSatisfy { $0 == 0 }
        }
    }

    /// Converters receive their own AVFoundation metadata and lazy tables while
    /// the immutable sample memory stays shared. The deallocator retains its
    /// backing owner through the entire lifetime of this destination-local view.
    func makeConversionView() -> AVAudioPCMBuffer? {
        guard frameLength > 0, !planes.isEmpty else { return nil }
        let metadata = ConversionMetadata(planes)
        guard let view = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: metadata.list.unsafePointer, deallocator: { [self, metadata] _ in
            withExtendedLifetime((self, metadata)) {}
        }) else { return nil }
        view.frameLength = AVAudioFrameCount(frameLength)
        return view
    }
}

/// Mixes only explicitly selected live program players. Preview playback and other apps can
/// never enter this bus. AVPlayer's local output volume is independent of asset
/// PCM; managed players supply their separate programme gain to the output bus.
nonisolated final class ProgramAudioBus: @unchecked Sendable {
    typealias StemDelivery = @Sendable (AVAudioPCMBuffer, AVAudioPCMBuffer, AVAudioTime) -> Void
    struct Input {
        fileprivate let storage: ProgramPCMStorage
        var byteCount: Int { storage.byteCount }
        let range: CMTimeRange
        let startsNewStream: Bool
        init(_ buffer: AVAudioPCMBuffer, at time: CMTime, duration: CMTime? = nil, startsNewStream: Bool = false) {
            let storage = ProgramPCMStorage(buffer)
            self.storage = storage
            range = CMTimeRange(start: time, duration: duration ?? CMTime(
                seconds: Double(storage.frameLength) / storage.sampleRate,
                preferredTimescale: CMTimeScale(storage.sampleRate.rounded())))
            self.startsNewStream = startsNewStream
        }
        var isUnmappedPadding: Bool {
            guard range.duration == .zero else { return false }
            // All-zero bytes are silence in these signed/float PCM formats.
            // Keep unknown formats and nonzero processing tails conservatively.
            return storage.isAllZero
        }
    }
    static let maximumBufferedBytes = 8 * 1024 * 1024
    private struct Segment {
        let start: Int64
        let storage: ProgramPCMStorage
        let channels: ProgramPCMStorage.Stereo
        let admission: UInt64
        var offset = 0
        var count: Int
        var end: Int64 { start + Int64(count) }
        init(start: Int64, storage: ProgramPCMStorage, channels: ProgramPCMStorage.Stereo,
             admission: UInt64, offset: Int = 0, count: Int? = nil) {
            self.start = start; self.storage = storage; self.channels = channels; self.admission = admission
            self.offset = offset; self.count = count ?? storage.frameLength
        }
        func slice(_ begin: Int64, _ end: Int64) -> Self {
            .init(start: begin, storage: storage, channels: channels, admission: admission,
                  offset: offset + Int(begin - start), count: Int(end - begin))
        }
    }
    private let queue = DispatchQueue(label: "eucaly.program-audio", qos: .userInitiated)
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    private nonisolated enum Lifecycle {
        case idle
        case running(timer: DispatchSourceTimer, nextSample: Int64)
        case stopped

        var isOperational: Bool {
            switch self {
            case .idle, .running: return true
            case .stopped: return false
            }
        }
    }
    private nonisolated enum Delivery {
        case mixed(@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)
        case stems(StemDelivery)
    }
    private nonisolated struct Conversion {
        let converter: AVAudioConverter
        var assetEnd: CMTime
        var outputEnd: Int64
        var hasProcessingTail: Bool
    }
    // Immutable clock history also covers the mixer block just before a pause
    // or end-of-file. Reading a mutable, now-stopped timebase loses that tail.
    private nonisolated struct PlaybackClock: Sendable {
        var start: Int64
        let hostAnchor: Double
        let mediaAnchor: Double
        let rate: Double
        let gain: Float
        func mediaSample(_ host: Int64) -> Int64 { Int64((mediaAnchor + (Double(host) - hostAnchor) * rate).rounded()) }
    }
    private nonisolated struct SourceState {
        var segments: [Segment] = []
        var gain: Float = 0
        var isBackground = false
        var conversion: Conversion?
        var clocks: [PlaybackClock]?
        var isSilenced = false
    }
    private var sources: [UUID: SourceState] = [:]
    private var nextAdmission: UInt64 = 0
    private var lifecycle: Lifecycle = .idle
    private let delivery: Delivery
    private let pendingLock = NSLock()
    private var pendingSubmissions = 0
    private var sourceFailure: (@Sendable (UUID, String) -> Void)?
    init(deliver: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) { delivery = .mixed(deliver) }
    init(deliverStems: @escaping StemDelivery) { delivery = .stems(deliverStems) }
    func setSourceFailureHandler(_ handler: @escaping @Sendable (UUID, String) -> Void) {
        queue.async { [self] in
            guard lifecycle.isOperational else { return }
            sourceFailure = handler
        }
    }
    func sourceFailed(_ id: UUID, reason: String) {
        queue.async { [self] in
            guard lifecycle.isOperational else { return }
            sourceFailure?(id, reason)
        }
    }
    /// Retarget delivery only after prior blocks finish and queued tap removals
    /// have discarded the previous owner's PCM. The host sample clock continues.
    func updateDelivery(_ change: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            guard lifecycle.isOperational else { return }
            change()
        }
    }
    func setBackground(_ value: Bool, id: UUID) {
        queue.async { [self] in
            guard lifecycle.isOperational else { return }
            sources[id, default: SourceState()].isBackground = value
        }
    }
    func start(at time: CMTime) {
        queue.async { [self] in
            guard case .idle = lifecycle, time.isNumeric else { return }
            let firstSample = Int64(time.seconds * 48000) / 960 * 960
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
            source.setEventHandler { [weak self] in self?.render() }
            lifecycle = .running(timer: source, nextSample: firstSample)
            source.resume()
        }
    }
    func setGain(_ value: Float, id: UUID) {
        queue.async { [self] in
            guard lifecycle.isOperational else { return }
            sources[id, default: SourceState()].gain = value
        }
    }
    func setPlaybackClock(_ timebase: CMTimebase?, gain: Float, id: UUID, paused: Bool = false) {
        guard let timebase else { return }
        var rate: Double = 0, media = CMTime.invalid, host = CMTime.invalid
        guard CMSyncGetRelativeRateAndAnchorTime(timebase, relativeTo: CMClockGetHostTimeClock(),
            relativeRateOut: &rate, anchorTimeOut: &media, relativeToAnchorTimeOut: &host) == noErr,
              rate.isFinite, media.isNumeric, host.isNumeric else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock()).convertScale(48000, method: .roundHalfAwayFromZero).value
        // AVPlayer can report its explicit pause before its item timebase has
        // stopped. Close that interval immediately without muting the already
        // accepted samples preceding it.
        let pausing = paused && rate != 0
        let hostAnchor = pausing ? Double(now) : host.seconds * 48000
        let mediaAnchor = media.seconds * 48000 + (pausing ? (Double(now) - host.seconds * 48000) * rate : 0)
        let value = PlaybackClock(start: now, hostAnchor: hostAnchor, mediaAnchor: mediaAnchor, rate: paused ? 0 : rate, gain: gain)
        queue.async { [self] in
            guard lifecycle.isOperational else { return }
            var source = sources[id] ?? SourceState()
            source.isSilenced = (gain == 0)
            var history = source.clocks ?? [], clock = value
            if let last = history.last {
                let sameMapping = abs(last.mediaSample(now) - clock.mediaSample(now)) <= 1
                if last.rate == clock.rate, last.gain == clock.gain, sameMapping {
                    sources[id] = source
                    return
                }
                if last.rate > 0, clock.rate == 0 {
                    // A hierarchical AVPlayer timebase can report an old host
                    // anchor together with its final stopped media position.
                    // Map that position through the previous running interval;
                    // trusting the stopped host anchor can erase a whole short
                    // clip before its last mixer block has been rendered.
                    let end = last.hostAnchor + (clock.mediaAnchor - last.mediaAnchor) / last.rate
                    if end.isFinite, end >= Double(last.start), end <= Double(now) + 1 {
                        clock.start = min(now, Int64(end.rounded()))
                    }
                }
                clock.start = max(last.start, clock.start)
                if last.start == clock.start { history.removeLast() }
            }
            history.append(clock)
            source.clocks = Array(history.suffix(64))
            sources[id] = source
            #if DEBUG
            NetworkAudioTrace.record("playback-clock", sample: clock.start, source: id,
                mediaSample: clock.mediaSample(clock.start), rate: clock.rate, gain: clock.gain)
            #endif
        }
    }
    func remove(_ id: UUID) {
        queue.async { [self] in
            sources.removeValue(forKey: id)
        }
    }
    @discardableResult
    func append(_ inputs: [Input], id: UUID) -> Bool {
        guard !inputs.isEmpty else { return true }
        pendingLock.lock()
        guard pendingSubmissions < 8 else { pendingLock.unlock(); return false }
        pendingSubmissions += 1; pendingLock.unlock()
        queue.async { [self] in
            defer { pendingLock.lock(); pendingSubmissions -= 1; pendingLock.unlock() }
            guard lifecycle.isOperational else { return }
            // One source handoff may contain several prerendered buffers. Admit
            // the bounded batch once rather than dropping its tail as a burst.
            for input in inputs { convert(input, id: id) }
        }
        return true
    }
    // Runs only on the mixer queue.
    private func convert(_ source: Input, id: UUID) {
        let input = source.storage, time = source.range.start
        guard time.isNumeric, source.range.duration.isNumeric, source.range.duration >= .zero,
              !source.isUnmappedPadding else { return }
        let timestamp = time.convertScale(48000, method: .roundHalfAwayFromZero).value
        let mapped = source.range.duration > .zero
        var sourceState = sources[id] ?? SourceState()
        let previous = sourceState.conversion
        // An effects tail has no new asset anchor. It can continue an existing
        // converter clock, but cannot establish a programme source by itself.
        guard mapped || previous != nil else { return }
        // A PCM converter may retain part of an input and return it with the
        // next input. Output belongs to one continuous sample clock, not to
        // whichever input happened to trigger a conversion callback.
        // Use the tap's asset range to detect continuity. Its duration need
        // not equal PCM frames / format rate. Inferring it from that count
        // resets valid contiguous input and discards converter state.
        // One sample covers rounding onto the mixer's 48 kHz grid.
        let discontinuity = mapped && (source.startsNewStream || (previous.map {
            $0.hasProcessingTail || abs((time - $0.assetEnd).convertScale(48000, method: .roundHalfAwayFromZero).value) > 1
        } ?? false)
        )
        var state: Conversion
        if previous?.converter.inputFormat != input.format || discontinuity {
            guard let converter = AVAudioConverter(from: input.format, to: format) else { return }
            state = .init(converter: converter, assetEnd: mapped ? CMTimeRangeGetEnd(source.range) : previous!.assetEnd,
                          outputEnd: mapped ? timestamp : previous!.outputEnd, hasProcessingTail: !mapped)
        } else {
            state = previous!
            if mapped { state.assetEnd = CMTimeRangeGetEnd(source.range) }
            state.hasProcessingTail = !mapped
        }
        let converter = state.converter
        let direct = input.format == format
        let conversionInput = direct ? nil : input.makeConversionView()
        guard direct || conversionInput != nil else {
            sourceFailure?(id, "Programme audio could not prepare its PCM conversion view."); return
        }
        var supplied = false; var packets = sourceState.segments
        var conversion: AVAudioConverterOutputStatus
        repeat {
            let output: ProgramPCMStorage
            if direct {
                // Streaming conversion batches even identical PCM formats:
                // a 4,474-frame callback can initially yield only 4,096 frames.
                // The copied input is immutable, so retain all of it directly
                // rather than waiting for another callback to release its tail.
                output = input
                conversion = .inputRanDry
            } else {
                guard let converted = AVAudioPCMBuffer(pcmFormat: format,
                    frameCapacity: AVAudioFrameCount(Double(input.frameLength) * 48000 / input.sampleRate + 64)) else { break }
                var error: NSError?
                conversion = converter.convert(to: converted, error: &error) { _, status in
                    if supplied { status.pointee = .noDataNow; return nil }
                    supplied = true; status.pointee = .haveData; return conversionInput
                }
                guard error == nil else { break }
                output = ProgramPCMStorage(converted)
            }
            if output.frameLength > 0 {
                guard let channels = output.stereo else {
                    sourceFailure?(id, "Programme audio returned invalid stereo PCM planes."); return
                }
                let start = state.outputEnd
                let replacement = Segment(start: start, storage: output, channels: channels, admission: nextAdmission)
                nextAdmission &+= 1
                // Decoders can preroll overlapping ranges after resume/seek.
                // Replace only the overlap, preserving the unplayed prefix/tail.
                if packets.last.map({ $0.end > replacement.start }) == true {
                    packets = packets.flatMap { old -> [Segment] in
                        guard old.start < replacement.end, old.end > replacement.start else { return [old] }
                        var keep: [Segment] = []
                        if old.start < replacement.start { keep.append(old.slice(old.start, replacement.start)) }
                        if old.end > replacement.end { keep.append(old.slice(replacement.end, old.end)) }
                        return keep
                    }
                    packets.append(replacement); packets.sort { $0.start < $1.start }
                } else { packets.append(replacement) }
                state.outputEnd = start + Int64(output.frameLength)
                #if DEBUG
                if NetworkAudioTrace.isEnabled {
                    NetworkAudioTrace.record("convert-output", source: id, mediaSample: start,
                        frames: output.frameLength, sampleRate: output.sampleRate,
                        leftRMS: NetworkAudioTrace.rms(channels.left, frames: output.frameLength),
                        rightRMS: NetworkAudioTrace.rms(channels.right, frames: output.frameLength))
                }
                #endif
            }
        } while conversion == .haveData
        sourceState.conversion = state
        // Keep lookup ordered by asset position, but evict by admission age.
        // After a loop/seek, new prefix PCM sorts before retained old tail PCM;
        // dropping the lowest timestamp would repeatedly discard that prefix.
        // Recent tail packets still survive for pending pre-rewind blocks.
        let bytesPerFrame = MemoryLayout<Float>.stride * Int(format.channelCount)
        var bufferedBytes = packets.reduce(0) { $0 + $1.storage.frameLength * bytesPerFrame }
        while !packets.isEmpty && (packets.count > 512 || bufferedBytes > Self.maximumBufferedBytes) {
            guard let oldest = packets.indices.min(by: { packets[$0].admission < packets[$1].admission }) else { break }
            bufferedBytes -= packets.remove(at: oldest).storage.frameLength * bytesPerFrame
        }
        sourceState.segments = packets
        sources[id] = sourceState
    }
    private func render() {
        guard case .running(let timer, var sample) = lifecycle else { return }
        let now = Int64(CMClockGetTime(CMClockGetHostTimeClock()).seconds * 48000)
        if sample < now - 24000 { sample = (now / 960 - 1) * 960 }
        // Dispatch timers coalesce delayed callbacks. Producing only one block
        // per callback accumulates audio timestamp lag until a discontinuity.
        // Recover due blocks against the host clock, with a bounded burst below
        // the NDI admission queue's eight-block limit.
        for _ in 0..<4 {
            guard sample + 960 <= now, renderBlock(at: sample) else { return }
            sample += 960
            lifecycle = .running(timer: timer, nextSample: sample)
        }
    }
    private func renderBlock(at sample: Int64) -> Bool {
        // Always produce silence too: consumers need a continuous audio clock for
        // static slides, muted video and pauses.
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960),
              let channels = output.floatChannelData else { return false }
        output.frameLength = 960
        for channel in 0..<2 { channels[channel].initialize(repeating: 0, count: 960) }
        let background: AVAudioPCMBuffer?
        if case .stems = delivery {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960)
            buffer?.frameLength = 960
            if let bg = buffer?.floatChannelData {
                for channel in 0..<2 { bg[channel].initialize(repeating: 0, count: 960) }
            }
            background = buffer
        } else {
            background = nil
        }
        for id in Array(sources.keys) {
            guard let source = sources[id] else { continue }
            let packets = source.segments
            if packets.isEmpty { continue }
            #if DEBUG
            var requested = 0, covered = 0
            var firstMediaSample: Int64?
            #endif
            let history = source.clocks ?? [.init(start: .min, hostAnchor: 0, mediaAnchor: 0, rate: 1, gain: source.gain)]
            let destination = source.isBackground ? (background?.floatChannelData ?? channels) : channels
            for (index, clock) in history.enumerated() where clock.rate > 0 {
                let begin = max(sample, clock.start), end = min(sample + 960, index + 1 < history.count ? history[index + 1].start : .max)
                guard begin < end else { continue }
                var packetIndex = 0
                for position in begin..<end {
                    let sourceSample = clock.mediaSample(position)
                    #if DEBUG
                    if clock.gain > 0, !source.isSilenced {
                        requested += 1
                        if firstMediaSample == nil { firstMediaSample = sourceSample }
                    }
                    #endif
                    while packetIndex < packets.count && packets[packetIndex].end <= sourceSample { packetIndex += 1 }
                    guard clock.gain > 0, !source.isSilenced, packetIndex < packets.count else { continue }
                    let packet = packets[packetIndex]
                    guard sourceSample >= packet.start else { continue }
                    #if DEBUG
                    covered += 1
                    #endif
                    let targetIndex = Int(position - sample), sourceIndex = packet.offset + Int(sourceSample - packet.start)
                    destination[0][targetIndex] += packet.channels.left[sourceIndex] * clock.gain
                    destination[1][targetIndex] += packet.channels.right[sourceIndex] * clock.gain
                }
            }
            // A running player's clock can re-anchor backward during recovery.
            // Keep decoded history within the existing byte/packet bounds in
            // convert(), so that correction never waits for decoding again.
            #if DEBUG
            if requested > 0 {
                NetworkAudioTrace.record("mixer-coverage", sample: sample, source: id,
                    mediaSample: firstMediaSample, frames: requested, covered: covered, sampleRate: format.sampleRate)
            }
            #endif
            if let last = history.lastIndex(where: { $0.start < sample + 960 }), source.clocks != nil {
                sources[id]?.clocks = Array(history.suffix(from: last))
            }
        }
        for channel in 0..<2 { for i in 0..<960 { channels[channel][i] = min(1, max(-1, channels[channel][i])) } }
        let time = AVAudioTime(sampleTime: sample, atRate: 48000)
        #if DEBUG
        Self.tracePCM("mix-output", buffer: output, sample: sample)
        #endif
        switch delivery {
        case .stems(let deliverStems):
            if let background {
                if let bg = background.floatChannelData {
                    for channel in 0..<2 { for i in 0..<960 { bg[channel][i] = min(1, max(-1, bg[channel][i])) } }
                }
                deliverStems(output, background, time)
            }
        case .mixed(let deliver):
            deliver(output, time)
        }
        return true
    }
    func stop() {
        queue.async { [self] in
            if case .running(let timer, _) = lifecycle {
                timer.cancel()
            }
            lifecycle = .stopped
            sources.removeAll()
            sourceFailure = nil
        }
    }
    deinit {
        if case .running(let timer, _) = lifecycle {
            timer.cancel()
        }
    }
    #if DEBUG
    func lifecycleSnapshotForTests() async -> (phase: String, sourceCount: Int) {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                let phase: String
                switch lifecycle {
                case .idle: phase = "idle"
                case .running: phase = "running"
                case .stopped: phase = "stopped"
                }
                continuation.resume(returning: (phase, sources.count))
            }
        }
    }
    #endif
    #if DEBUG
    fileprivate static func tracePCM(_ event: String, buffer: AVAudioPCMBuffer, sample: Int64 = 0,
                                     source: UUID? = nil, mediaSample: Int64? = nil) {
        guard NetworkAudioTrace.isEnabled, let data = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength), stride = buffer.format.isInterleaved ? Int(buffer.format.channelCount) : 1
        let right = buffer.format.channelCount > 1 ? (buffer.format.isInterleaved ? data[0] + 1 : data[1]) : data[0]
        NetworkAudioTrace.record(event, sample: sample, source: source, mediaSample: mediaSample,
            frames: frames, sampleRate: buffer.format.sampleRate,
            leftRMS: NetworkAudioTrace.rms(data[0], frames: frames, stride: stride),
            rightRMS: NetworkAudioTrace.rms(right, frames: frames, stride: stride))
    }
    #endif
}
