import XCTest
import AVFoundation
@testable import eucaly

@MainActor
final class ProgramAudioTrackTests: XCTestCase {
    func testDecoderHonoursEnabledTracksAndPreservesTheNativeAudioMix() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("program-audio-selection-\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 144000))
            pcm.frameLength = 144000
            for channel in 0..<2 { pcm.floatChannelData![channel].initialize(repeating: 0.125, count: 144000) }
            try file.write(from: pcm)
        }
        let asset = AVURLAsset(url: url), composition = AVMutableComposition()
        let sourceTracks = try await asset.loadTracks(withMediaType: .audio)
        let sourceTrack = try XCTUnwrap(sourceTracks.first)
        var tracks: [AVMutableCompositionTrack] = []
        for _ in 0..<2 {
            let track = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
            try track.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(value: 3, timescale: 1)), of: sourceTrack, at: .zero)
            tracks.append(track)
        }
        let item = AVPlayerItem(asset: composition), player = AVPlayer(playerItem: item)
        player.volume = 0
        let deadline = ProcessInfo.processInfo.systemUptime + 6
        while item.status != .readyToPlay || item.tracks.count != 2 {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return XCTFail("Track selection fixture did not become ready") }
            try await Task.sleep(for: .milliseconds(10))
        }
        let disabled = try XCTUnwrap(item.tracks.first { $0.assetTrack?.trackID == tracks[1].trackID })
        disabled.isEnabled = false
        let parameters = AVMutableAudioMixInputParameters(track: tracks[0])
        parameters.setVolume(0.5, at: .zero)
        let mix = AVMutableAudioMix(); mix.inputParameters = [parameters]; item.audioMix = mix
        let retainedMix = item.audioMix, gain = ProgramAudioGain(), metrics = TrackAudioMetrics()
        let bus = ProgramAudioBus { metrics.consume($0, at: $1) }
        let source = PlayerProgramAudioSource(player: player, mixer: bus, programGain: gain)
        defer { source.stop(); player.pause(); bus.stop() }
        while !source.isPrepared {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return XCTFail("Selected-track decoder did not prepare") }
            try await Task.sleep(for: .milliseconds(10))
        }
        let prerolled = await player.preroll(atRate: 1)
        XCTAssertTrue(prerolled)
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let start = now.convertScale(48000, method: .roundHalfAwayFromZero).value + 24000
        metrics.begin(at: start, end: start + 48000)
        bus.start(at: now); player.play()
        while !metrics.snapshot.complete {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return XCTFail("Selected-track measurement did not finish") }
            source.refresh(); try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(source.trackCount, 1)
        XCTAssertEqual(metrics.snapshot.frames, 48000)
        XCTAssertEqual(metrics.snapshot.silent, [0, 0])
        for rms in metrics.snapshot.rms { XCTAssertEqual(rms, 0.0625, accuracy: 0.000001) }
        XCTAssertTrue(item.audioMix === retainedMix)
        XCTAssertFalse(disabled.isEnabled)
        XCTAssertEqual(player.volume, 0)
        XCTAssertNil(source.failureReason)
    }

    func testSimultaneousAudioTracksKeepIndependentPCMAndConversionClocks() async throws {
        let urls = (0..<2).map { FileManager.default.temporaryDirectory.appendingPathComponent("program-audio-track-\($0)-\(UUID()).caf") }
        defer { urls.forEach { try? FileManager.default.removeItem(at: $0) } }
        let composition = AVMutableComposition()
        for index in 0..<2 {
            let rate = index == 0 ? 48000.0 : 44100.0
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
            do {
                let file = try AVAudioFile(forWriting: urls[index], settings: format.settings)
                let count = Int(rate * 3)
                let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
                pcm.frameLength = AVAudioFrameCount(count)
                for channel in 0..<2 { for frame in 0..<count {
                    pcm.floatChannelData![channel][frame] = channel == index
                        ? Float(sin(Double(frame) * 2 * .pi * (index == 0 ? 440 : 660) / rate)) * 0.05 : 0
                } }
                try file.write(from: pcm)
            }
        }
        for index in 0..<2 {
            let asset = AVURLAsset(url: urls[index])
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            let source = try XCTUnwrap(tracks.first)
            let track = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
            try track.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(value: 3, timescale: 1)), of: source, at: .zero)
        }
        let player = AVPlayer(playerItem: AVPlayerItem(asset: composition)), gain = ProgramAudioGain()
        player.volume = 0
        let metrics = TrackAudioMetrics()
        let bus = ProgramAudioBus { metrics.consume($0, at: $1) }
        let tap = PlayerProgramAudioSource(player: player, mixer: bus, programGain: gain)
        defer { tap.stop(); player.pause(); bus.stop() }
        let deadline = ProcessInfo.processInfo.systemUptime + 6
        while player.status != .readyToPlay || !tap.isPrepared || tap.trackCount != 2 {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return XCTFail("Two-track player did not become ready") }
            try await Task.sleep(for: .milliseconds(10))
        }
        let ready = await player.preroll(atRate: 1)
        XCTAssertTrue(ready)
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let start = now.convertScale(48000, method: .roundHalfAwayFromZero).value + 24000
        metrics.begin(at: start, end: start + 48000)
        bus.start(at: now); player.play()
        while !metrics.snapshot.complete {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return XCTFail("Two-track measurement did not finish") }
            tap.refresh()
            try await Task.sleep(for: .milliseconds(20))
        }
        assertBothTracks(metrics.snapshot)

        // A second destination joins already-decoded tracks on the background
        // stem. Removing the first must retain every track for the remaining
        // consumer, without leaking background PCM into its programme stem.
        let joinedMetrics = TrackAudioMetrics(), programMetrics = TrackAudioMetrics()
        let joinedBus = ProgramAudioBus(deliverStems: { program, background, time in
            programMetrics.consume(program, at: time); joinedMetrics.consume(background, at: time)
        })
        let joined = PlayerProgramAudioSource(player: player, mixer: joinedBus, background: true, programGain: gain)
        defer { joined.stop(); joinedBus.stop() }
        let joinedAt = CMClockGetTime(CMClockGetHostTimeClock())
        let joinedStart = joinedAt.convertScale(48000, method: .roundHalfAwayFromZero).value + 9600
        joinedMetrics.begin(at: joinedStart, end: joinedStart + 48000)
        programMetrics.begin(at: joinedStart, end: joinedStart + 48000)
        joinedBus.start(at: joinedAt); tap.stop()
        while !joinedMetrics.snapshot.complete {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return XCTFail("Joined two-track measurement did not finish") }
            joined.refresh()
            try await Task.sleep(for: .milliseconds(20))
        }
        assertBothTracks(joinedMetrics.snapshot)
        XCTAssertEqual(programMetrics.snapshot.frames, 48000)
        XCTAssertEqual(programMetrics.snapshot.rms, [0, 0], "Background tracks must stay on their selected stem")
        XCTAssertEqual(player.volume, 0)
    }

    func testStoppingLastSharedAudioConsumerClearsIsPreparedWhileActivePeerStaysPrepared() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("program-audio-stop-prepared-\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000))
            pcm.frameLength = 48000
            for channel in 0..<2 { pcm.floatChannelData![channel].initialize(repeating: 0.125, count: 48000) }
            try file.write(from: pcm)
        }

        let player = AVPlayer(url: url)
        player.volume = 0
        let gain = ProgramAudioGain()
        let firstBus = ProgramAudioBus { _, _ in }
        let secondBus = ProgramAudioBus { _, _ in }
        let first = PlayerProgramAudioSource(player: player, mixer: firstBus, programGain: gain)
        let second = PlayerProgramAudioSource(player: player, mixer: secondBus, programGain: gain)
        defer {
            first.stop()
            second.stop()
            player.pause()
            firstBus.stop()
            secondBus.stop()
        }

        let deadline = ProcessInfo.processInfo.systemUptime + 6
        while !first.isPrepared || !second.isPrepared {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                return XCTFail("Shared audio decoder did not become prepared")
            }
            first.refresh()
            second.refresh()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(first.sourceID, second.sourceID)
        XCTAssertEqual(first.trackCount, 1)

        // Stopping one consumer must leave the shared decoder prepared for its remaining peer.
        first.stop()
        XCTAssertTrue(second.isPrepared, "Remaining consumer must stay prepared when a peer stops.")

        // Stopping the last consumer tears down the shared decoder and clears isPrepared.
        second.stop()
        XCTAssertFalse(
            second.isPrepared,
            "PlayerAssetAudioDecoder.stop() must clear isPrepared once the last consumer stops."
        )
        XCTAssertFalse(
            first.isPrepared,
            "Stopped shared decoder must report isPrepared == false across retired handles."
        )
    }

    func testDecoderFailureCancelsTimerAndTearsDownReaderAndOutput() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("program-audio-fail-teardown-\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        do {
            // 3 seconds (> 1s lookahead horizon) so the decoder stays in `.reading` with active reader + timer.
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 144000))
            pcm.frameLength = 144000
            for channel in 0..<2 { pcm.floatChannelData![channel].initialize(repeating: 0.125, count: 144000) }
            try file.write(from: pcm)
        }

        let player = AVPlayer(url: url)
        player.volume = 0
        let gain = ProgramAudioGain()
        let bus = ProgramAudioBus { _, _ in }
        let failureNotified = expectation(description: "Mixer notified of decoder failure")
        var notifiedFailure: (UUID, String)?
        bus.setSourceFailureHandler { id, reason in
            Task { @MainActor in
                notifiedFailure = (id, reason)
                failureNotified.fulfill()
            }
        }
        let source = PlayerProgramAudioSource(player: player, mixer: bus, programGain: gain)
        defer {
            source.stop()
            player.pause()
            bus.stop()
        }

        let deadline = ProcessInfo.processInfo.systemUptime + 6
        while !source.isPrepared {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                return XCTFail("Audio decoder did not become prepared")
            }
            source.refresh()
            try await Task.sleep(for: .milliseconds(10))
        }

        let before = await source.pipelineSnapshotForTests()
        XCTAssertFalse(before.isTerminated)
        XCTAssertTrue(before.hasTimer, "Prepared active decoder should own its 50 Hz decode timer.")
        XCTAssertTrue(before.hasReader, "Prepared 3-second decoder should own its active AVAssetReader.")

        let reason = "Simulated audio decode failure."
        source.simulateFailureForTests(reason)
        XCTAssertEqual(source.failureReason, reason)
        XCTAssertFalse(source.isPrepared)

        let after = await source.pipelineSnapshotForTests()
        XCTAssertTrue(after.isTerminated, "fail(_:) must transition the decode pipeline to .terminated.")
        XCTAssertFalse(after.hasTimer, "fail(_:) must cancel and release the 50 Hz decode timer.")
        XCTAssertFalse(after.hasReader, "fail(_:) must cancel and release AVAssetReader and output.")

        await fulfillment(of: [failureNotified], timeout: 2)
        XCTAssertEqual(notifiedFailure?.0, source.sourceID)
        XCTAssertEqual(notifiedFailure?.1, reason)
    }

    func testDeallocatedPlayerProgramAudioSourceReleasesSharedLeaseAndDecoder() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("program-audio-lease-deinit-\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000))
            pcm.frameLength = 48000
            for channel in 0..<2 { pcm.floatChannelData![channel].initialize(repeating: 0.125, count: 48000) }
            try file.write(from: pcm)
        }

        let baseline = PlayerProgramAudioSource.activeSharedSourceCountForTests
        let player = AVPlayer(url: url)
        player.volume = 0
        let bus = ProgramAudioBus { _, _ in }
        defer {
            player.pause()
            bus.stop()
        }

        var source: PlayerProgramAudioSource? = PlayerProgramAudioSource(player: player, mixer: bus, programGain: ProgramAudioGain())
        let deadline = ProcessInfo.processInfo.systemUptime + 6
        while source?.isPrepared != true {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                source?.stop()
                return XCTFail("Audio lease fixture did not become prepared")
            }
            source?.refresh()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(PlayerProgramAudioSource.activeSharedSourceCountForTests, baseline + 1)

        // Drop the lease without calling stop() explicitly; deinit must release the shared owner.
        source = nil
        let releaseDeadline = ProcessInfo.processInfo.systemUptime + 3
        while PlayerProgramAudioSource.activeSharedSourceCountForTests != baseline {
            guard ProcessInfo.processInfo.systemUptime < releaseDeadline else {
                return XCTFail("Deallocating PlayerProgramAudioSource must release its shared lease and source table entry.")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(PlayerProgramAudioSource.activeSharedSourceCountForTests, baseline)
    }

    func testStoppingDuringPreparationCancelsSharedPhaseAndReleasesSourceEntry() {
        let baseline = PlayerProgramAudioSource.activeSharedSourceCountForTests
        let missingURL = FileManager.default.temporaryDirectory.appendingPathComponent("missing-audio-\(UUID()).caf")
        let player = AVPlayer(url: missingURL)
        player.volume = 0
        let bus = ProgramAudioBus { _, _ in }
        defer {
            player.pause()
            bus.stop()
        }

        let source = PlayerProgramAudioSource(player: player, mixer: bus, programGain: ProgramAudioGain())
        XCTAssertEqual(PlayerProgramAudioSource.activeSharedSourceCountForTests, baseline + 1)
        XCTAssertTrue(source.matches(player))

        source.stop()
        XCTAssertTrue(source.isSharedStoppedForTests)
        XCTAssertFalse(source.isPrepared)
        XCTAssertFalse(source.matches(player))
        XCTAssertEqual(PlayerProgramAudioSource.activeSharedSourceCountForTests, baseline)
    }

    func testFailedDecoderDoesNotPushClockUpdatesOrFlushCachedPCMToMixers() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("program-audio-failed-no-flush-\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 144000))
            pcm.frameLength = 144000
            for channel in 0..<2 { pcm.floatChannelData![channel].initialize(repeating: 0.25, count: 144000) }
            try file.write(from: pcm)
        }

        let player = AVPlayer(url: url)
        player.volume = 0
        let gain = ProgramAudioGain()
        let firstBus = ProgramAudioBus { _, _ in }
        let first = PlayerProgramAudioSource(player: player, mixer: firstBus, programGain: gain)
        defer {
            first.stop()
            player.pause()
            firstBus.stop()
        }

        let deadline = ProcessInfo.processInfo.systemUptime + 6
        while !first.isPrepared {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                return XCTFail("Audio decoder did not become prepared")
            }
            first.refresh()
            try await Task.sleep(for: .milliseconds(10))
        }
        let prerolled = await player.preroll(atRate: 1)
        XCTAssertTrue(prerolled)
        player.play()
        while player.timeControlStatus != .playing {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                return XCTFail("Player did not enter playing state")
            }
            first.refresh()
            try await Task.sleep(for: .milliseconds(10))
        }
        first.refresh()

        // Fail the prepared decoder while it has decoded PCM and a running timebase.
        let reason = "Simulated failed decoder."
        first.simulateFailureForTests(reason)
        XCTAssertEqual(first.failureReason, reason)

        // 1. A newly added mixer receives sourceFailed, never cached PCM.
        let secondMetrics = TrackAudioMetrics()
        let secondBus = ProgramAudioBus { secondMetrics.consume($0, at: $1) }
        let failureNotified = expectation(description: "New mixer notified of failed decoder")
        var notifiedFailure: (UUID, String)?
        secondBus.setSourceFailureHandler { id, message in
            Task { @MainActor in
                notifiedFailure = (id, message)
                failureNotified.fulfill()
            }
        }
        let second = PlayerProgramAudioSource(player: player, mixer: secondBus, programGain: gain)
        defer {
            second.stop()
            secondBus.stop()
        }
        await fulfillment(of: [failureNotified], timeout: 2)
        XCTAssertEqual(notifiedFailure?.0, first.sourceID)
        XCTAssertEqual(notifiedFailure?.1, reason)

        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let start = now.convertScale(48000, method: .roundHalfAwayFromZero).value + 4800
        secondMetrics.begin(at: start, end: start + 4800)
        secondBus.start(at: now)
        while !secondMetrics.snapshot.complete {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                return XCTFail("Second mixer measurement did not finish")
            }
            second.refresh()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(secondMetrics.snapshot.frames, 4800)
        XCTAssertEqual(secondMetrics.snapshot.rms, [0, 0], "Failed decoder must not flush cached PCM to newly added mixers.")

        // 2. Calling update()/refresh() after failure must not push playback clock updates either.
        // Pre-load non-zero PCM with default source gain == 0 and no clocks; if update() pushed a
        // PlaybackClock with gain == 1.0, thirdBus would render audible 0.25 PCM instead of silence.
        let thirdMetrics = TrackAudioMetrics()
        let thirdBus = ProgramAudioBus { thirdMetrics.consume($0, at: $1) }
        let manualPCM = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 144000))
        manualPCM.frameLength = 144000
        for channel in 0..<2 { manualPCM.floatChannelData![channel].initialize(repeating: 0.25, count: 144000) }
        thirdBus.append([ProgramAudioBus.Input(manualPCM, at: .zero)], id: first.sourceID)

        let third = PlayerProgramAudioSource(player: player, mixer: thirdBus, programGain: gain)
        defer {
            third.stop()
            thirdBus.stop()
        }
        let clockCheckNow = CMClockGetTime(CMClockGetHostTimeClock())
        let clockCheckStart = clockCheckNow.convertScale(48000, method: .roundHalfAwayFromZero).value + 4800
        thirdMetrics.begin(at: clockCheckStart, end: clockCheckStart + 4800)
        thirdBus.start(at: clockCheckNow)
        while !thirdMetrics.snapshot.complete {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                return XCTFail("Third mixer clock check did not finish")
            }
            first.refresh()
            third.refresh()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(thirdMetrics.snapshot.frames, 4800)
        XCTAssertEqual(thirdMetrics.snapshot.rms, [0, 0], "Failed decoder must not push playback clock updates on refresh/update.")
    }

    func testNetworkProgramAudioStopAndRestartIgnoresInFlightStaleUpdateDelivery() async throws {
        var created: [(bus: ProgramAudioBus, deliver: ProgramAudioBus.StemDelivery)] = []
        let audio = NetworkProgramAudio(makeBus: { deliver in
            let bus = ProgramAudioBus(deliverStems: deliver)
            created.append((bus, deliver))
            return bus
        })
        let runtime = OutputMediaRuntime()
        defer {
            audio.stop()
            runtime.stop()
        }

        // Start session 1 in preparing mode so its bus exists.
        audio.update(targets: [], music: nil, preparing: true, wantsVideo: false, runtime: runtime, session: nil)
        XCTAssertEqual(created.count, 1)
        let firstSession = created[0]

        // Pause session 1's serial bus queue deterministically so the stale updateDelivery stays in flight.
        let gateEntered = expectation(description: "First session bus queue paused before stale updateDelivery")
        let releaseGate = DispatchSemaphore(value: 0)
        defer { releaseGate.signal() }
        firstSession.bus.updateDelivery {
            gateEntered.fulfill()
            _ = releaseGate.wait(timeout: .now() + 2)
        }
        await fulfillment(of: [gateEntered], timeout: 2)

        let counter = AudioDeliveryCounter()
        let staleTarget = NetworkAudioDistribution.Target(id: UUID(), send: { _ in counter.recordStale() })
        audio.update(targets: [staleTarget], music: nil, preparing: false, wantsVideo: false, runtime: runtime, session: nil)

        // Stop session 1 and immediately restart session 2 with a fresh target while stale updateDelivery is still queued.
        audio.stop()
        let freshTarget = NetworkAudioDistribution.Target(id: UUID(), send: { _ in counter.recordFresh() })
        audio.update(targets: [freshTarget], music: nil, preparing: false, wantsVideo: false, runtime: runtime, session: nil)
        XCTAssertEqual(created.count, 2)
        let secondSession = created[1]

        // Wait until session 2 has applied its fresh target on its own bus queue.
        _ = await secondSession.bus.lifecycleSnapshotForTests()

        // Now release session 1's bus queue so its queued stale updateDelivery runs AFTER session 2 configured freshTarget.
        releaseGate.signal()
        let firstSnapshot = await firstSession.bus.lifecycleSnapshotForTests()
        XCTAssertEqual(firstSnapshot.phase, "stopped")

        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let programPCM = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960))
        let backgroundPCM = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960))
        programPCM.frameLength = 960
        backgroundPCM.frameLength = 960
        let time = AVAudioTime(sampleTime: 0, atRate: 48000)

        let freshBefore = counter.freshCount
        firstSession.deliver(programPCM, backgroundPCM, time)
        secondSession.deliver(programPCM, backgroundPCM, time)

        XCTAssertEqual(counter.staleCount, 0, "An in-flight updateDelivery from a stopped session must never deliver to stale targets.")
        XCTAssertGreaterThanOrEqual(counter.freshCount, freshBefore + 1, "Restarted session must continue delivering to its active target.")
    }

    private func assertBothTracks(_ result: TrackAudioMetrics.Snapshot,
                                  file: StaticString = #filePath, line: UInt = #line) {
        print("Independent tracks: frames=\(result.frames), silent=\(result.silent), RMS=\(result.rms)")
        XCTAssertEqual(result.frames, 48000, file: file, line: line)
        for channel in 0..<2 {
            XCTAssertEqual(result.silent[channel], 0, "Each simultaneously active track must remain audible", file: file, line: line)
            XCTAssertEqual(result.rms[channel], 0.05 / sqrt(2), accuracy: 0.0005,
                           "Taps must mix both tracks, preserving their independent formats and timestamps", file: file, line: line)
        }
    }
}

nonisolated private final class TrackAudioMetrics: @unchecked Sendable {
    struct Snapshot {
        var frames = 0
        var power = [0.0, 0.0]
        var silent = [0, 0]
        var complete = false
        var rms: [Double] { power.map { sqrt($0 / Double(max(1, frames))) } }
    }
    private let lock = NSLock()
    private var first: Int64 = .max, end: Int64 = .max
    private var value = Snapshot()
    var snapshot: Snapshot { lock.withLock { value } }
    func begin(at sample: Int64, end: Int64) { lock.withLock { first = sample; self.end = end } }
    func consume(_ pcm: AVAudioPCMBuffer, at time: AVAudioTime) {
        lock.lock(); defer { lock.unlock() }
        let begin = Int(max(0, first - time.sampleTime))
        let finish = Int(min(Int64(pcm.frameLength), end - time.sampleTime))
        guard begin < finish else { return }
        for channel in 0..<2 {
            var power = 0.0
            for frame in begin..<finish { power += Double(pcm.floatChannelData![channel][frame]) * Double(pcm.floatChannelData![channel][frame]) }
            value.power[channel] += power
            if power < 1e-10 { value.silent[channel] += 1 }
        }
        value.frames += finish - begin
        value.complete = time.sampleTime + Int64(pcm.frameLength) >= end
    }
}

nonisolated private final class AudioDeliveryCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var stale = 0
    private var fresh = 0
    var staleCount: Int { lock.withLock { stale } }
    var freshCount: Int { lock.withLock { fresh } }
    func recordStale() { lock.withLock { stale += 1 } }
    func recordFresh() { lock.withLock { fresh += 1 } }
}
