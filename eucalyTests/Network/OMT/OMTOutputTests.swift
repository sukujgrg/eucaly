import XCTest
import AppKit
import Darwin
@testable import eucaly

@MainActor
final class OMTOutputTests: XCTestCase {
    func testMixedTransportsKeepTheirProtocolAndSenderAcrossWorkspaceMoves() async throws {
        let factory = OMTRecordingFactory()
        let router = NetworkOutputRouter(senderFactory: { factory.make($0) })
        let store = OutputProfileStore()
        let online = try XCTUnwrap(store.addWorkspace(name: "Online"))
        var nativeNDI = OutputDestinationConfiguration(name: "NDI", profileID: OutputProfile.audienceID, monitor: nil)
        nativeNDI.ndi = .init(sourceName: "Existing NDI")
        var omt = OutputDestinationConfiguration(name: "Apple TV", profileID: OutputProfile.audienceID, monitor: nil)
        omt.omt = .init(sourceName: "eucaly Apple TV")
        store.edit { $0.destinations = [nativeNDI, omt] }
        let outputs = OutputCoordinator(profiles: store, displays: ProjectionDisplayManager(displays: { [] }), retainsPreparedSessions: true, network: router)
        let home = outputs.session(workspace: OutputWorkspaceRecord.primaryID), peer = outputs.session(workspace: online)
        defer { outputs.stopAllOutputs() }
        home.setSlides(LyricsParser.parseDocument("Verse\nHome program").slides)
        peer.setSlides(LyricsParser.parseDocument("Verse\nOnline program").slides)
        outputs.program(online).flow.setPreviewSlides(LyricsParser.parseDocument("Verse\nPrivate draft").slides)
        XCTAssertTrue(factory.senders.isEmpty, "Preparation and browsing must not create either network source")
        _ = outputs.makeControlPlane().execute(.show(workspaceID: home.outputSourceID))
        try await until { factory.senders.count == 2 && factory.senders.allSatisfy { !$0.submissions.isEmpty } }
        let oldNDI = try XCTUnwrap(factory.senders.first { $0.configuration?.technology == .ndi })
        let sender = try XCTUnwrap(factory.senders.first { $0.configuration?.technology == .omt })
        let generation = sender.generation, sourceID = omt.omt?.sourceID
        XCTAssertTrue(outputs.moveOutput(omt.id, to: peer))
        try await until { sender.submissions.last?.request.text?.text.components.first?.text == "Online program" }
        XCTAssertEqual(oldNDI.submissions.last?.request.text?.text.components.first?.text, "Home program")
        XCTAssertEqual(outputs.program(online).flow.previewSlides.first?.lines.first?.text, "Private draft")
        peer.hideSlides()
        try await until { sender.submissions.last?.request.text == nil }
        peer.clearSlides()
        try await until { sender.submissions.last.map { !$0.request.foreground && $0.request.text == nil && $0.request.colour.alpha == 0 } == true }
        XCTAssertEqual(factory.senders.count, 2)
        XCTAssertEqual(sender.starts, 1); XCTAssertEqual(sender.stops, 0)
        XCTAssertEqual(sender.generation, generation)
        XCTAssertEqual(outputs.destination(omt.id)?.omt?.sourceID, sourceID)
        XCTAssertEqual(outputs.destination(omt.id)?.workspaceID, online)
        XCTAssertEqual(outputs.destination(nativeNDI.id)?.workspaceID, OutputWorkspaceRecord.primaryID)
        sender.fail()
        try await until { !router.state(omt.id).active }
        XCTAssertTrue(router.state(nativeNDI.id).active, "An OMT failure must preserve its NDI companion")
        XCTAssertEqual(oldNDI.stops, 0)
        outputs.stopAllOutputs(); await router.shutdown()
    }

    func testProtocolReplacementRetiresTheExactSenderAndRequiresAnExplicitRestart() async throws {
        let factory = OMTRecordingFactory()
        let router = NetworkOutputRouter(senderFactory: { factory.make($0) })
        var row = OutputDestinationConfiguration(name: "Network", profileID: OutputProfile.audienceID, monitor: nil)
        row.omt = .init(sourceName: "Source")
        XCTAssertTrue(router.start(row))
        try await until { factory.senders.count == 1 && router.state(row.id).active }
        let sender = try XCTUnwrap(factory.senders.first)
        var document = OutputProfileDocument(profiles: OutputProfile.builtIns, destinations: [row])
        row.ndi = row.omt
        XCTAssertFalse(router.start(row), "Start must not report an old protocol's sender as the requested source")
        document.destinations = [row]
        router.reconcile(document)
        XCTAssertEqual(sender.stops, 1)
        XCTAssertFalse(router.start(row), "Protocol replacement cannot reuse a still-retiring child")
        XCTAssertEqual(factory.senders.count, 1)
        await router.shutdown()
    }

    func testHelperProbeRejectsEarlyRenderDuringAsyncPreparation() async throws {
        let senderID = UUID()
        let senderReady = expectation(description: "OMT sender ready")
        let sender = NetworkHelperSupervisor { event in
            switch event {
            case .ready(let id): if id == senderID { senderReady.fulfill() }
            case .failed(_, let reason): XCTFail("OMT sender failed: \(reason)")
            default: break
            }
        }
        defer { sender.stop() }
        sender.start(generation: senderID, configuration: .init(purpose: .sender, sourceName: "eucaly probe-gate \(senderID)", technology: .omt))
        await fulfillment(of: [senderReady], timeout: 7)
        let endpoint = try await OMTLoopbackEndpoint.address(for: sender, generation: senderID)

        let probeID = UUID()
        let log = OMTRawProbeEventLog()
        let control = try NetworkMachMailbox(label: "eucaly.tests.omt-probe-control") { message in
            log.recordControl(message, generation: probeID)
        }
        let frames = try NetworkMachMailbox(label: "eucaly.tests.omt-probe-frames") { message in
            log.recordFrame(message, generation: probeID)
        }
        let storage = FileManager.default.temporaryDirectory
            .appendingPathComponent("com.suku.eucaly.omt.probe-test.\(probeID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let process = Process(), input = Pipe()
        process.executableURL = NetworkHelperSupervisor.bundledExecutable
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "OMT_STORAGE_PATH")
        environment["EUCALY_OMT_STORAGE_PATH"] = storage.path
        process.environment = environment
        process.terminationHandler = { _ in log.markExited() }
        defer {
            if process.isRunning {
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
            control.close()
            frames.close()
            try? FileManager.default.removeItem(at: storage)
        }

        let configuration = NetworkHelperConfiguration(purpose: .loopbackProbe, sourceName: endpoint, technology: .omt)
        let slot = eucaly_mach_inherit_begin(control.port)
        XCTAssertGreaterThanOrEqual(slot, 0)
        guard slot >= 0 else { return }
        let data: Data
        var restoredPorts = false
        do {
            defer { restoredPorts = eucaly_mach_inherit_end() == KERN_SUCCESS }
            data = try NetworkHelperWire.encode(NetworkHelperBootstrap(
                portIndex: slot, generation: probeID,
                version: NetworkHelperWire.version, build: NetworkHelperWire.build,
                parentPID: getpid(), configuration: configuration))
            try process.run()
        }
        XCTAssertTrue(restoredPorts)
        try input.fileHandleForWriting.write(contentsOf: data)
        try input.fileHandleForWriting.close()

        let helloDeadline = ProcessInfo.processInfo.systemUptime + 5
        while log.hello == nil && !log.exited && ProcessInfo.processInfo.systemUptime < helloDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let hello = try XCTUnwrap(log.hello, "Probe helper must send .hello")
        XCTAssertEqual(hello.senderPID, process.processIdentifier)

        var profile = try XCTUnwrap(OutputProfile.builtIns.first { $0.kind == .audience })
        profile.usesLegacySizing = false
        profile.background.colour = .chromaGreen
        let renderRequest = NetworkTextRenderRequest(
            generation: probeID, revision: 1,
            text: .init(kind: .lyrics, components: [.init(role: .primary, text: "Probe")]),
            profile: profile, transparent: true)

        // Bug #16: send .accepted and .render back-to-back while probe creation runs asynchronously in .preparing(peer:).
        XCTAssertTrue(NetworkMachMailbox.send(
            .init(kind: .accepted, generation: probeID),
            to: hello.first, first: control.port, second: frames.port))
        XCTAssertTrue(NetworkMachMailbox.send(
            .init(kind: .render, generation: probeID, revision: 1, request: renderRequest),
            to: hello.first))

        let eventDeadline = ProcessInfo.processInfo.systemUptime + 5
        while !log.ready && !log.frame && log.failure == nil && !log.exited
                && ProcessInfo.processInfo.systemUptime < eventDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        if log.exited && log.failure == nil && !log.ready && !log.frame {
            let drainDeadline = ProcessInfo.processInfo.systemUptime + 0.3
            while log.failure == nil && !log.ready && !log.frame
                    && ProcessInfo.processInfo.systemUptime < drainDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        if log.failure != nil && !log.exited {
            let exitDeadline = ProcessInfo.processInfo.systemUptime + 2
            while !log.exited && ProcessInfo.processInfo.systemUptime < exitDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        XCTAssertFalse(log.ready, "Probe helper must reject .render arriving during .preparing before .ready")
        XCTAssertFalse(log.frame, "Probe helper must not emit a probe frame for early .render")
        XCTAssertNotNil(log.failure, "Probe helper must report failure when .render arrives before .ready")
        XCTAssertTrue(log.exited, "Probe helper must exit after rejecting early .render")
        if log.exited {
            XCTAssertEqual(process.terminationReason, .exit)
            XCTAssertEqual(process.terminationStatus, 70)
        }
        await sender.stopAndWait()
    }

    private func until(_ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(for: .milliseconds(15)) }
        guard condition() else { XCTFail("Timed out waiting for network output state"); throw NetworkHelperWire.Failure.unavailable }
    }
}

@MainActor
private final class OMTRecordingFactory {
    var senders: [OMTRecordingSender] = []
    func make(_ event: @escaping @Sendable (NetworkHelperSupervisor.Event) -> Void) -> OMTRecordingSender {
        let sender = OMTRecordingSender(event: event); senders.append(sender); return sender
    }
}

nonisolated private final class OMTRecordingSender: NetworkSenderDriving, @unchecked Sendable {
    private let lock = NSLock()
    private let event: @Sendable (NetworkHelperSupervisor.Event) -> Void
    private var storedConfiguration: NetworkHelperConfiguration?
    private var identifier = UUID()
    private var startCount = 0, stopCount = 0
    private var epoch: UInt64 = 0
    private var values: [NetworkMediaSubmission] = []
    var configuration: NetworkHelperConfiguration? { lock.withLock { storedConfiguration } }
    var generation: UUID { lock.withLock { identifier } }
    var starts: Int { lock.withLock { startCount } }
    var stops: Int { lock.withLock { stopCount } }
    var submissions: [NetworkMediaSubmission] { lock.withLock { values } }
    init(event: @escaping @Sendable (NetworkHelperSupervisor.Event) -> Void) { self.event = event }
    func startSender(generation: UUID, configuration: NetworkHelperConfiguration) {
        lock.withLock { identifier = generation; storedConfiguration = configuration; startCount += 1 }
        event(.ready(generation))
    }
    func selectContent(epoch: UInt64) { lock.withLock { self.epoch = epoch } }
    func renderMedia(_ submission: NetworkMediaSubmission) {
        lock.withLock { if submission.request.contentEpoch == epoch { values.append(submission) } }
    }
    func sendAudio(_ block: NetworkAudioBlock, generation: UUID, contentEpoch: UInt64) {}
    func stop() { lock.withLock { stopCount += 1 } }
    func stopAndWait() async { event(.exited(generation)) }
    func fail() { event(.failed(generation, "Injected OMT source failure")) }
}

nonisolated private final class OMTRawProbeEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var helloMessage: NetworkMachMessage?
    private var sawReady = false
    private var sawFrame = false
    private var failureDetail: String?
    private var didExit = false

    var hello: NetworkMachMessage? { lock.withLock { helloMessage } }
    var ready: Bool { lock.withLock { sawReady } }
    var frame: Bool { lock.withLock { sawFrame } }
    var failure: String? { lock.withLock { failureDetail } }
    var exited: Bool { lock.withLock { didExit } }

    func recordControl(_ message: NetworkMachMessage, generation: UUID) {
        guard message.packet.generation == generation else { return }
        lock.withLock {
            switch message.packet.kind {
            case .hello: if helloMessage == nil { helloMessage = message }
            case .ready: sawReady = true
            case .failure: failureDetail = message.packet.detail ?? "failure"
            default: break
            }
        }
    }

    func recordFrame(_ message: NetworkMachMessage, generation: UUID) {
        guard message.packet.generation == generation else { return }
        lock.withLock {
            if message.packet.kind == .frame { sawFrame = true }
        }
    }

    func markExited() { lock.withLock { didExit = true } }
}
