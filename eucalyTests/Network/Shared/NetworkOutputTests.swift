import XCTest
import AppKit
@testable import eucaly

@MainActor
final class NetworkOutputTests: XCTestCase {
    func testRestorationPreparationAndEnablingNeverStartPublication() throws {
        let fixture = Fixture(); defer { fixture.outputs.stop() }
        let controller = ManageOutputsController(coordinator: fixture.outputs)
        _ = controller.view; controller.setPresented(true); controller.setPresented(false)
        let session = fixture.session
        session.setSlides(LyricsParser.parseDocument("Verse\nPrivate Current").slides)
        let flow = PresentationFlowController(); flow.setPreviewSlides(LyricsParser.parseDocument("Verse\nPreview").slides)
        XCTAssertTrue(fixture.ndi.starts.isEmpty); XCTAssertTrue(fixture.ndi.snapshots.isEmpty)
        fixture.store.setEnabled(false, for: fixture.lyrics)
        fixture.store.setEnabled(true, for: fixture.lyrics)
        XCTAssertTrue(fixture.ndi.starts.isEmpty); XCTAssertFalse(fixture.outputs.isRunning)
        _ = fixture.outputs.makeControlPlane().execute(.show(workspaceID: session.outputSourceID))
        XCTAssertEqual(Set(fixture.ndi.starts), [fixture.lyrics, fixture.media])
        XCTAssertTrue(fixture.outputs.isPresenting); XCTAssertTrue(session.isPresenting)
        XCTAssertEqual(fixture.nativeOpens, 0)
        XCTAssertEqual(fixture.ndi.snapshots.last?.current.components.first?.text, "Private Current")
    }
    func testNDIOnlyKeepsPrivateWorkspaceAndUnsupportedContentOutOfAcceptedProgram() async throws {
        let fixture = Fixture(); defer { fixture.outputs.stop() }
        fixture.session.setSlides(LyricsParser.parseDocument("Verse\nLive").slides); _ = fixture.outputs.makeControlPlane().execute(.show(workspaceID: fixture.session.outputSourceID))
        let other = PresentationSession(projectionDisplays: fixture.outputs.displays, outputCoordinator: fixture.outputs)
        other.setSlides(LyricsParser.parseDocument("Verse\nPrivate").slides)
        fixture.outputs.passiveLocal(other)
        XCTAssertEqual(fixture.outputs.text.components.first?.text, "Live")
        let slide = Slide(index: 0, content: .capturedWindow(42), label: "Picked Window")
        fixture.session.setSlides([slide])
        fixture.outputs.passiveLocal(fixture.session)
        await Task.yield()
        XCTAssertEqual(fixture.outputs.text.components.first?.text, "Live", "A deferred refresh must preserve the accepted NDI program")
        _ = fixture.outputs.makeControlPlane().execute(.show(workspaceID: fixture.session.outputSourceID))
        XCTAssertEqual(fixture.outputs.text.components.first?.text, "Live")
        XCTAssertNotNil(fixture.session.projectionDisplayIssue)
        _ = fixture.outputs.makeControlPlane().execute(.show(workspaceID: other.outputSourceID))
        XCTAssertFalse(other.isPresenting)
        XCTAssertTrue(fixture.outputs.moveOutput(fixture.lyrics, to: other))
        XCTAssertTrue(fixture.outputs.moveOutput(fixture.media, to: other))
        fixture.outputs.focusWorkspace(other)
        XCTAssertEqual(fixture.outputs.ownership.source, other.outputSourceID)
        XCTAssertEqual(fixture.outputs.text.components.first?.text, "Private")
        fixture.outputs.hide()
        XCTAssertFalse(try XCTUnwrap(fixture.ndi.snapshots.last).visible)
        XCTAssertEqual(fixture.ndi.activeIDs.count, 2)
        other.selectCurrentSlide(other.slides[0].id)
        await Task.yield()
        XCTAssertFalse(try XCTUnwrap(fixture.ndi.snapshots.last).visible, "Hidden navigation must remain private")
        fixture.outputs.clear()
        XCTAssertTrue(try XCTUnwrap(fixture.ndi.snapshots.last).current.isEmpty)
    }
    func testIndependentStopDisableAndFailureKeepOtherConsumerAndCurrent() async throws {
        let fixture = Fixture(); defer { fixture.outputs.stop() }
        fixture.session.setSlides(LyricsParser.parseDocument("Verse\nLive").slides); _ = fixture.outputs.makeControlPlane().execute(.show(workspaceID: fixture.session.outputSourceID))
        fixture.outputs.closeOutput(fixture.lyrics)
        XCTAssertEqual(fixture.ndi.activeIDs, [fixture.media])
        XCTAssertTrue(fixture.session.isPresenting)
        fixture.ndi.fail(fixture.media)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(fixture.outputs.isRunning)
        XCTAssertEqual(fixture.session.currentSlide?.lines.first?.text, "Live")
        let count = fixture.ndi.starts.count
        fixture.store.editDestinationProfile(fixture.media) { $0.typography.size = 72 }
        XCTAssertEqual(fixture.ndi.starts.count, count)
        fixture.outputs.startNetworkOutput(fixture.lyrics)
        XCTAssertEqual(fixture.ndi.activeIDs, [fixture.lyrics])
        fixture.store.setEnabled(false, for: fixture.lyrics)
        XCTAssertTrue(fixture.ndi.activeIDs.isEmpty)
    }
    func testPickedWindowUsesNativeOutputAndNativeCloseKeepsNDI() throws {
        let fixture = Fixture(); defer { fixture.outputs.stop() }
        fixture.store.edit { doc in let native = doc.destinations.removeFirst(); doc.destinations.append(native) }
        fixture.store.setEnabled(true, for: fixture.native)
        let slide = Slide(index: 0, content: .capturedWindow(42), label: "Picked Window")
        fixture.session.setSlides([slide]); _ = fixture.outputs.makeControlPlane().execute(.show(workspaceID: fixture.session.outputSourceID))
        XCTAssertNil(fixture.session.projectionDisplayIssue)
        XCTAssertEqual(fixture.nativeOpens, 1); XCTAssertEqual(fixture.ndi.activeIDs.count, 2)
        XCTAssertNotNil(fixture.outputs.audienceTarget)
        XCTAssertNotNil(fixture.outputs.audienceIdentity.1)
        fixture.outputs.closeOutput(fixture.native)
        XCTAssertTrue(fixture.outputs.isRunning); XCTAssertEqual(fixture.ndi.activeIDs.count, 2)
    }
    func testClearingNDILyricsVisualPreservesItsKeyColourAndNativeAppearance() throws {
        let fixture = Fixture(); defer { fixture.outputs.stop() }
        var settings = try XCTUnwrap(fixture.outputs.destination(fixture.lyrics)?.ndi)
        settings.keyColour = .chromaGreen
        XCTAssertNil(fixture.store.setNetworkSettings(settings, for: fixture.lyrics))
        let originalNative = fixture.store.audience
        fixture.store.editDestinationProfile(fixture.lyrics) { $0.background.bookmark = "selected visual" }
        fixture.store.editDestinationProfile(fixture.lyrics) { $0.clearBackground() }
        var profile = try XCTUnwrap(fixture.outputs.profile(for: fixture.lyrics))
        XCTAssertNil(profile.background.bookmark)
        XCTAssertEqual(fixture.outputs.destination(fixture.lyrics)?.ndi?.keyColour, .chromaGreen)
        XCTAssertEqual(fixture.store.audience.background.bookmark, originalNative.background.bookmark)
        fixture.store.editDestinationProfile(fixture.lyrics) { $0.background.bookmark = "selected visual" }
        fixture.store.clearBackgrounds()
        profile = try XCTUnwrap(fixture.outputs.profile(for: fixture.lyrics))
        XCTAssertNil(profile.background.bookmark)
        XCTAssertEqual(fixture.outputs.destination(fixture.lyrics)?.ndi?.keyColour, .chromaGreen,
                       "Clear All must retain the receiver's configured key colour")
        fixture.store.selectProfile(OutputProfile.confidenceID, for: fixture.lyrics)
        XCTAssertFalse(fixture.outputs.hasEnabledConfidenceOutput, "A profile must not turn NDI into a native standby destination")
    }
    func testSourceIdentityNamesFormatAndSingleAudioRoutePersistWithoutStartup() throws {
        let suite = "NDISettings.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = OutputProfileStore(defaults: defaults)
        let lyric = destination("Lyrics"), media = destination("Media")
        store.edit { $0.destinations += [lyric, media] }
        XCTAssertNil(store.document.backgroundAudioDestinationID)
        store.edit { $0.backgroundAudioDestinationID = lyric.id }; store.flush()
        let restored = OutputProfileStore(defaults: defaults); restored.flush()
        XCTAssertEqual(restored.document, store.document)
        var duplicate = try XCTUnwrap(media.ndi); duplicate.sourceName = "eucaly lyrics"
        XCTAssertNotNil(store.setNetworkSettings(duplicate, for: media.id))
        for name in ["", "   ", "bad/name", "bad\\name", "bad:name", "bad\nname", String(repeating: "x", count: 121)] {
            XCTAssertFalse(NetworkOutputSettings.validName(name), name)
        }
        XCTAssertTrue(NetworkOutputSettings.validName("சபை Lyrics"))
        var format = NetworkOutputSettings(); format.frameRateNumerator = 60
        XCTAssertFalse(format.isValid)
        store.setEnabled(false, for: lyric.id)
        XCTAssertEqual(store.document.backgroundAudioDestinationID, lyric.id, "Disabling never reroutes music")
        store.edit { $0.destinations.removeAll { $0.id == lyric.id } }
        XCTAssertNil(store.document.backgroundAudioDestinationID)
    }
    func testNetworkActivityDoesNotPreventDisplaySleep() {
        var options: ProcessInfo.ActivityOptions = []; var ends = 0
        let sleep = ProjectionSleepPrevention(preventsDisplaySleep: false, beginActivity: { value, _ in options = value; return NSObject() }, endActivity: { _ in ends += 1 })
        sleep.start(); sleep.start()
        XCTAssertTrue(options.contains(.idleSystemSleepDisabled))
        XCTAssertFalse(options.contains(.idleDisplaySleepDisabled))
        sleep.stop(); XCTAssertEqual(ends, 1)
    }
    func testRouterClearsStaleStatisticsOnStopFailureUnexpectedExitAndShutdown() async throws {
        let factory = RouterStatisticsTestFactory()
        let router = NetworkOutputRouter(senderFactory: { factory.make($0) })
        var sampleStatus = NetworkHelperStatus()
        sampleStatus.runtimeVersion = "Test 1.0"
        sampleStatus.sourceName = "eucaly Stats"
        sampleStatus.submittedFrames = 24
        sampleStatus.connections = 2
        sampleStatus.effectiveFramesPerSecond = 20
        sampleStatus.slowCadence = true

        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            while !condition(), ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(condition())
        }

        // 1. Explicit stop + child exit must clear stale statistics.
        let stoppedDestination = destination("StopStats")
        XCTAssertTrue(router.start(stoppedDestination))
        try await waitUntil { router.state(stoppedDestination.id) == .publishing }
        let stopSender = try XCTUnwrap(factory.senders.last)
        stopSender.emitStatus(sampleStatus)
        try await waitUntil { router.state(stoppedDestination.id) == .sending(2) && router.statistics[stoppedDestination.id] != nil }
        XCTAssertNotNil(router.performanceNotice(stoppedDestination.id))
        router.stop(stoppedDestination.id)
        XCTAssertEqual(router.state(stoppedDestination.id), .stopping(nil))
        XCTAssertNil(router.statistics[stoppedDestination.id], "retire must clear stale statistics immediately while stopping")
        XCTAssertNil(router.performanceNotice(stoppedDestination.id))
        XCTAssertFalse(router.activeIDs.contains(stoppedDestination.id))
        XCTAssertFalse(router.start(stoppedDestination), "A retiring generation must not report active on start")
        // Late status while retiring must not repopulate statistics.
        stopSender.emitStatus(sampleStatus)
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertNil(router.statistics[stoppedDestination.id], "Late status while retiring must not repopulate statistics")
        stopSender.emitExit()
        try await waitUntil { router.state(stoppedDestination.id) == .stopped }
        XCTAssertNil(router.statistics[stoppedDestination.id], "finishRetirement must clear stale statistics on explicit stop")
        XCTAssertNil(router.performanceNotice(stoppedDestination.id))
        // Stale events from the retired generation must not repopulate statistics or overwrite .stopped.
        stopSender.emitStatus(sampleStatus)
        stopSender.emitFailure("Late failure after exit")
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(router.state(stoppedDestination.id), .stopped)
        XCTAssertNil(router.statistics[stoppedDestination.id])

        // 2. Helper failure + child exit must clear stale statistics.
        let failedDestination = destination("FailStats")
        XCTAssertTrue(router.start(failedDestination))
        try await waitUntil { router.state(failedDestination.id) == .publishing }
        let failSender = try XCTUnwrap(factory.senders.last)
        failSender.emitStatus(sampleStatus)
        try await waitUntil { router.state(failedDestination.id) == .sending(2) && router.statistics[failedDestination.id] != nil }
        failSender.emitFailure("Injected transport failure")
        try await waitUntil { router.state(failedDestination.id) == .stopping("Injected transport failure") }
        XCTAssertNil(router.statistics[failedDestination.id], "retire must clear stale statistics immediately on failure")
        XCTAssertNil(router.performanceNotice(failedDestination.id))
        failSender.emitExit()
        try await waitUntil { router.state(failedDestination.id) == .failed("Injected transport failure") }
        XCTAssertNil(router.statistics[failedDestination.id], "finishRetirement must clear stale statistics on failure")

        // 3. Unexpected child exit while live must clear stale statistics.
        let unexpectedDestination = destination("UnexpectedStats")
        XCTAssertTrue(router.start(unexpectedDestination))
        try await waitUntil { router.state(unexpectedDestination.id) == .publishing }
        let unexpectedSender = try XCTUnwrap(factory.senders.last)
        unexpectedSender.emitStatus(sampleStatus)
        try await waitUntil { router.state(unexpectedDestination.id) == .sending(2) && router.statistics[unexpectedDestination.id] != nil }
        unexpectedSender.emitExit()
        try await waitUntil { router.state(unexpectedDestination.id).failureReason != nil }
        XCTAssertNil(router.statistics[unexpectedDestination.id], "finishRetirement must clear stale statistics on unexpected exit")

        // 4. Router shutdown must clear stale statistics.
        let shutdownDestination = destination("ShutdownStats")
        XCTAssertTrue(router.start(shutdownDestination))
        try await waitUntil { router.state(shutdownDestination.id) == .publishing }
        let shutdownSender = try XCTUnwrap(factory.senders.last)
        shutdownSender.emitStatus(sampleStatus)
        try await waitUntil { router.state(shutdownDestination.id) == .sending(2) && router.statistics[shutdownDestination.id] != nil }
        await router.shutdown()
        XCTAssertEqual(router.state(shutdownDestination.id), .stopped)
        XCTAssertNil(router.statistics[shutdownDestination.id], "shutdown retirement must clear stale statistics")
    }
    private func destination(_ name: String) -> OutputDestinationConfiguration {
        var value = OutputDestinationConfiguration(name: name, profileID: OutputProfile.audienceID, monitor: nil)
        value.ndi = .init(sourceName: "eucaly " + name); return value
    }
    @MainActor private final class Fixture {
        let store: OutputProfileStore
        let ndi = RecordingNetworkOutput()
        let outputs: OutputCoordinator
        let session: PresentationSession
        let lyrics: UUID, media: UUID, native: UUID
        private let opened = OpenCounter()
        var nativeOpens: Int { opened.count }
        init() {
            let monitor = ProjectionMonitor(id: 1, identity: UUID().uuidString, name: "Monitor", frame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
            let displays = ProjectionDisplayManager(displays: { [monitor] }); displays.select(monitor.target)
            store = OutputProfileStore(monitor: monitor.target); native = store.document.destinations[0].id
            var a = OutputDestinationConfiguration(name: "Lyrics", profileID: OutputProfile.audienceID, monitor: nil)
            a.ndi = .init(sourceName: "eucaly Lyrics"); lyrics = a.id
            var b = OutputDestinationConfiguration(name: "Media", profileID: OutputProfile.audienceID, monitor: nil)
            b.ndi = .init(sourceName: "eucaly Media"); media = b.id
            store.edit { $0.destinations[0].enabled = false; $0.destinations += [a, b] }
            let opened = opened
            outputs = OutputCoordinator(profiles: store, displays: displays, network: ndi, driverFactory: { opened.count += 1; return FakeOutputDriver() })
            session = PresentationSession(projectionDisplays: displays, outputCoordinator: outputs)
        }
    }
    private final class OpenCounter { var count = 0 }
}

@MainActor
final class RecordingNetworkOutput: NetworkOutputDriving {
    var stateChanged: ((UUID, NetworkOutputState) -> Void)?
    var activeIDs: Set<UUID> = []
    var starts: [UUID] = []
    var snapshots: [OutputContentSnapshot] = []
    var routedSnapshots: [UUID: OutputContentSnapshot] = [:]
    private var states: [UUID: NetworkOutputState] = [:]
    private var settings: [UUID: NetworkOutputSettings] = [:]
    private var technologies: [UUID: NetworkOutputTechnology] = [:]
    private var performanceNotices: [UUID: String] = [:]
    func state(_ id: UUID) -> NetworkOutputState { states[id] ?? .stopped }
    func performanceNotice(_ id: UUID) -> String? { activeIDs.contains(id) ? performanceNotices[id] : nil }
    func reportPerformance(_ notice: String?, id: UUID) { performanceNotices[id] = notice; stateChanged?(id, state(id)) }
    func start(_ destination: OutputDestinationConfiguration) -> Bool {
        guard let next = destination.networkSettings else { return false }
        if !activeIDs.contains(destination.id) { starts.append(destination.id) }
        settings[destination.id] = next
        technologies[destination.id] = destination.networkTechnology
        activeIDs.insert(destination.id); states[destination.id] = .publishing; return true
    }
    func stop(_ id: UUID) { activeIDs.remove(id); states[id] = .stopped }
    func fail(_ id: UUID) { activeIDs.remove(id); states[id] = .failed("Injected failure"); stateChanged?(id, state(id)) }
    func reconcile(_ document: OutputProfileDocument) {
        for id in activeIDs {
            guard let row = document.destinations.first(where: { $0.id == id && $0.enabled }), let next = row.networkSettings, row.networkTechnology == technologies[id],
                  let old = settings[id], !next.requiresRestart(comparedTo: old) else { stop(id); continue }
        }
    }
    func publish(_ snapshot: OutputContentSnapshot, document: OutputProfileDocument, media: OutputMediaRuntime, audioSession: PresentationSession?) {
        let targets = document.destinations.filter { activeIDs.contains($0.id) }
        if !targets.isEmpty { snapshots.append(snapshot) }
        for target in targets { routedSnapshots[target.id] = snapshot }
    }
}

@MainActor
private final class RouterStatisticsTestFactory {
    var senders: [RouterStatisticsTestSender] = []
    func make(_ event: @escaping @Sendable (NetworkHelperSupervisor.Event) -> Void) -> RouterStatisticsTestSender {
        let sender = RouterStatisticsTestSender(event: event)
        senders.append(sender)
        return sender
    }
}

nonisolated private final class RouterStatisticsTestSender: NetworkSenderDriving, @unchecked Sendable {
    private let lock = NSLock()
    private let event: @Sendable (NetworkHelperSupervisor.Event) -> Void
    private var storedGeneration = UUID()
    var generation: UUID { lock.withLock { storedGeneration } }
    init(event: @escaping @Sendable (NetworkHelperSupervisor.Event) -> Void) { self.event = event }
    func startSender(generation: UUID, configuration: NetworkHelperConfiguration) {
        lock.withLock { storedGeneration = generation }
        event(.ready(generation))
    }
    func selectContent(epoch: UInt64) {}
    func renderMedia(_ submission: NetworkMediaSubmission) {}
    func sendAudio(_ block: NetworkAudioBlock, generation: UUID, contentEpoch: UInt64) {}
    func stop() {}
    func stopAndWait() async { event(.exited(generation)) }
    func emitStatus(_ status: NetworkHelperStatus) { event(.status(generation, status)) }
    func emitFailure(_ reason: String) { event(.failed(generation, reason)) }
    func emitExit() { event(.exited(generation)) }
}
