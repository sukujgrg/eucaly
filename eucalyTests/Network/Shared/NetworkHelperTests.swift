import XCTest
import AppKit
import IOSurface
import Darwin
@testable import eucaly

@MainActor
final class NetworkHelperTests: XCTestCase {
    func testRecoveryProbeBudgetIsExplicitAndCannotAffectOrdinaryHelpers() throws {
        let ordinary = NetworkHelperConfiguration(purpose: .loopbackProbe,
            sourceName: "omt://127.0.0.1:6400", technology: .omt)
        let encoded = try JSONEncoder().encode(ordinary)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(object["receiveBudget"], "Ordinary bootstrap messages must not opt into recovery waits")
        let restored = try JSONDecoder().decode(NetworkHelperConfiguration.self, from: encoded)
        XCTAssertTrue(restored.isValid)
        XCTAssertEqual((restored.receiveBudget ?? .ordinary).maximumAttempts, 40)

        var recovery = ordinary
        recovery.receiveBudget = .senderRecovery
        XCTAssertTrue(recovery.isValid)
        let restoredRecovery = try JSONDecoder().decode(NetworkHelperConfiguration.self,
            from: JSONEncoder().encode(recovery))
        XCTAssertEqual(restoredRecovery.receiveBudget, .senderRecovery)
        XCTAssertEqual(restoredRecovery.receiveBudget?.maximumAttempts, 80)
        recovery.technology = .ndi
        XCTAssertFalse(recovery.isValid)
        recovery.technology = .omt
        for purpose in [NetworkHelperConfiguration.Purpose.sender, .audioProbe, .renderOnly, .renderYUV] {
            recovery.purpose = purpose
            XCTAssertFalse(recovery.isValid, "Recovery waits must be confined to the OMT video loopback fixture")
        }
    }

    func testUnexpectedExitMessageConciselyDistinguishesExitFromSignal() {
        let exited = NetworkHelperSupervisor.unexpectedExitMessage(reason: .exit, status: 70)
        let signalled = NetworkHelperSupervisor.unexpectedExitMessage(reason: .uncaughtSignal, status: SIGPIPE)
        XCTAssertEqual(exited, "Output helper exited (exit status 70)")
        XCTAssertEqual(signalled, "Output helper exited (uncaught signal \(SIGPIPE))")
    }
    func testClosedSocketWriteReturnsEPIPEAndTheSameHelperContinuesRendering() async throws {
        let generation = UUID(), ready = expectation(description: "ready without a network SDK")
        let frame = expectation(description: "render after closed socket")
        let helper = NetworkHelperSupervisor { event in
            switch event {
            case .ready(let id): XCTAssertEqual(id, generation); ready.fulfill()
            case .frame(let id, let revision, let surface):
                XCTAssertEqual(id, generation); XCTAssertEqual(revision, 1)
                XCTAssertTrue(NetworkHelperWire.valid(surface)); frame.fulfill()
            case .failed(_, let reason): XCTFail(reason)
            default: break
            }
        }
        defer { helper.stop() }
        helper.start(generation: generation) // renderOnly; loads neither SDK.
        await fulfillment(of: [ready], timeout: 5)
        let initialPID = await helper.diagnosticProcessIdentifier(generation: generation)
        let pid = try XCTUnwrap(initialPID)
        let brokenPipe = expectation(description: "raw socket write returned -1 with EPIPE")
        helper.injectFault("broken-pipe") { brokenPipe.fulfill() }
        await fulfillment(of: [brokenPipe], timeout: 2)
        let afterWritePID = await helper.diagnosticProcessIdentifier(generation: generation)
        XCTAssertEqual(afterWritePID, pid, "A disconnected peer must retain the exact helper process")
        guard afterWritePID == pid else { await helper.stopAndWait(); return }
        let ping = expectation(description: "control responds after closed socket")
        helper.ping { ping.fulfill() }
        helper.render(request(generation))
        await fulfillment(of: [ping, frame], timeout: 5)
        let afterRenderPID = await helper.diagnosticProcessIdentifier(generation: generation)
        XCTAssertEqual(afterRenderPID, pid)
        await helper.stopAndWait()
        let retiredPID = await helper.diagnosticProcessIdentifier(generation: generation)
        XCTAssertNil(retiredPID)
    }
    func testTimedOutMachSendsReleaseOnlyReturnedCopiedRights() throws {
        let inbox = eucaly_mach_port_create(), first = eucaly_mach_port_create(), second = eucaly_mach_port_create()
        defer { for port in [inbox, first, second] { eucaly_mach_receive_destroy(port) } }
        XCTAssertNotEqual(inbox, 0); XCTAssertNotEqual(first, 0); XCTAssertNotEqual(second, 0)
        func references(_ port: mach_port_t) -> mach_port_urefs_t {
            var count: mach_port_urefs_t = 0
            XCTAssertEqual(mach_port_get_refs(mach_task_self_, port, MACH_PORT_RIGHT_SEND, &count), KERN_SUCCESS)
            return count
        }
        let bytes = Data([1])
        func send() -> Int32 {
            bytes.withUnsafeBytes { eucaly_mach_send(inbox, $0.baseAddress, UInt32($0.count), first, second) }
        }
        for _ in 0..<4 { XCTAssertEqual(send(), KERN_SUCCESS) }
        let before = [inbox, first, second].map(references)
        for _ in 0..<64 { XCTAssertEqual(send(), MACH_SEND_TIMED_OUT) }
        XCTAssertEqual([inbox, first, second].map(references), before,
            "A pseudo-received timeout must release its copies without consuming the caller's rights")
    }

    func testMachMailboxEnforcesItsFourMessageKernelBound() throws {
        let mailbox = try NetworkMachMailbox(label: "eucaly.tests.mailbox-limit") { _ in }
        defer { mailbox.close() }
        var limits = mach_port_limits()
        var count = mach_msg_type_number_t(MemoryLayout<mach_port_limits>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &limits) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                mach_port_get_attributes(mach_task_self_, mailbox.port, mach_port_flavor_t(MACH_PORT_LIMITS_INFO), $0, &count)
            }
        }
        XCTAssertEqual(result, KERN_SUCCESS)
        XCTAssertEqual(limits.mpl_qlimit, 4, "Setting mpl_qlimit without MPO_QLIMIT silently keeps the kernel default")
    }

    func testRapidContentFencesKeepTheLatestOwnerWithoutOverflowingControl() async throws {
        let ready = expectation(description: "ready"), frame = expectation(description: "latest owner rendered")
        let exited = expectation(description: "exact helper retired")
        let helper = NetworkHelperSupervisor { event in
            switch event {
            case .ready: ready.fulfill()
            case .frame(_, let revision, _): if revision == 100 { frame.fulfill() }
            case .failed(_, let reason): XCTFail(reason)
            case .exited: exited.fulfill()
            default: break
            }
        }
        defer { helper.stop() }
        let generation = UUID()
        helper.start(generation: generation)
        await fulfillment(of: [ready], timeout: 5)
        for epoch in 1...100 {
            helper.selectContent(epoch: UInt64(epoch))
            helper.renderMedia(.init(request: .init(generation: generation, revision: UInt64(epoch), contentEpoch: UInt64(epoch)),
                foreground: nil, background: nil))
        }
        await fulfillment(of: [frame], timeout: 3)
        helper.stop()
        await fulfillment(of: [exited], timeout: 2)
    }

    func testMachMailboxDrainsMessagesArrivingDuringItsReceiveHandler() async throws {
        let entered = expectation(description: "First receive entered")
        let received = expectation(description: "All queued messages delivered")
        received.expectedFulfillmentCount = 5
        let release = DispatchSemaphore(value: 0)
        let mailbox = try NetworkMachMailbox(label: "eucaly.tests.mailbox-refill") { message in
            if message.packet.revision == 1 {
                entered.fulfill(); _ = release.wait(timeout: .now() + 3)
            }
            received.fulfill()
        }
        defer { release.signal(); mailbox.close() }
        let generation = UUID()
        XCTAssertTrue(NetworkMachMailbox.send(.init(kind: .ping, generation: generation, revision: 1), to: mailbox.port))
        await fulfillment(of: [entered], timeout: 1)
        for revision in 2...5 {
            XCTAssertTrue(NetworkMachMailbox.send(.init(kind: .ping, generation: generation, revision: UInt64(revision)), to: mailbox.port))
        }
        release.signal()
        await fulfillment(of: [received], timeout: 1)
    }

    func testMachMailboxCloseDoesNotWaitForInFlightReceiveHandler() async throws {
        let entered = expectation(description: "Receive handler entered")
        entered.assertForOverFulfill = true
        let finished = expectation(description: "Receive handler finished")
        let release = DispatchSemaphore(value: 0)
        let mailbox = try NetworkMachMailbox(label: "eucaly.tests.mailbox-cancellation") { _ in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 3)
            finished.fulfill()
        }
        defer { release.signal(); mailbox.close() }
        XCTAssertTrue(NetworkMachMailbox.send(.init(kind: .ping, generation: UUID()), to: mailbox.port))
        await fulfillment(of: [entered], timeout: 1)
        // A full queue cannot accept a cancellation wake. The already active
        // reader must still exit after its handler without delivering the tail.
        for _ in 0..<4 {
            XCTAssertTrue(NetworkMachMailbox.send(.init(kind: .ping, generation: UUID()), to: mailbox.port))
        }
        let before = ProcessInfo.processInfo.systemUptime
        mailbox.close(); mailbox.close()
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - before, 0.05)
        var type: mach_port_type_t = 0
        XCTAssertEqual(mach_port_type(mach_task_self_, mailbox.port, &type), KERN_SUCCESS,
            "The current handler must finish before the receive right is destroyed")
        release.signal()
        await fulfillment(of: [finished], timeout: 1)
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        while mach_port_type(mach_task_self_, mailbox.port, &type) == KERN_SUCCESS,
              ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotEqual(mach_port_type(mach_task_self_, mailbox.port, &type), KERN_SUCCESS)
    }

    func testIdleMachMailboxReleasesItsReceiveRightWhenOwnerReleasesIt() async throws {
        var mailbox: NetworkMachMailbox? = try NetworkMachMailbox(label: "eucaly.tests.mailbox-lifetime") { _ in }
        let port = try XCTUnwrap(mailbox?.port)
        weak var weakMailbox = mailbox
        mailbox = nil
        XCTAssertNil(weakMailbox, "An idle IPC listener must not retain itself or occupy a worker indefinitely")
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        var type: mach_port_type_t = 0
        while mach_port_type(mach_task_self_, port, &type) == KERN_SUCCESS,
              ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotEqual(mach_port_type(mach_task_self_, port, &type), KERN_SUCCESS,
            "Cancellation must release the receive right after any handler finishes")
    }

    private func request(_ generation: UUID, revision: UInt64 = 1, transparent: Bool = true, text: String = "Sing with joy\nதமிழ் தமிழ் · Ελληνικά · العربية") -> NetworkTextRenderRequest {
        var profile = OutputProfile.builtIns.first { $0.kind == .audience }!
        profile.usesLegacySizing = false; profile.background.colour = .chromaGreen
        return .init(generation: generation, revision: revision,
                     text: .init(kind: .lyrics, components: [.init(role: .primary, text: text)]),
                     profile: profile, transparent: transparent)
    }
    func testWireBoundsAndValidation() throws {
        let valid = request(UUID())
        XCTAssertTrue(valid.isValid)
        XCTAssertEqual(try NetworkHelperWire.decode(NetworkTextRenderRequest.self, NetworkHelperWire.encode(valid)), valid)
        XCTAssertThrowsError(try NetworkHelperWire.decode(NetworkTextRenderRequest.self, Data(repeating: 0, count: 65_537)))
        XCTAssertFalse(request(UUID(), text: String(repeating: "x", count: 40_000)).isValid)
        let small = try XCTUnwrap(IOSurface(properties: [.width: 16, .height: 16, .bytesPerElement: 4, .pixelFormat: 0x42475241]))
        XCTAssertFalse(NetworkHelperWire.valid(small))
    }
    func testBundledHelperRendersMultilingualAlphaAndEmptyKeyWithoutAWindow() async throws {
        let generation = UUID(), ready = expectation(description: "ready"), frame = expectation(description: "alpha"), empty = expectation(description: "empty key"), exited = expectation(description: "exit")
        let windows = NSApplication.shared.windows.count
        let supervisor = NetworkHelperSupervisor { event in
            switch event {
            case .ready: ready.fulfill()
            case .frame(_, let revision, let surface):
                XCTAssertTrue(NetworkHelperWire.valid(surface))
                _ = surface.lock(options: .readOnly, seed: nil)
                let bytes = surface.baseAddress.assumingMemoryBound(to: UInt8.self)
                if revision == 1 {
                    XCTAssertEqual(bytes[3], 0, "Transparent background")
                    var hasGlyph = false, hasStraightEdge = false
                    for i in stride(from: 0, to: surface.allocationSize, by: 4) {
                        if bytes[i + 3] > 0 { hasGlyph = true }
                        if bytes[i + 3] > 0 && bytes[i + 3] < 240 && bytes[i] > 240 { hasStraightEdge = true }
                    }
                    XCTAssertTrue(hasGlyph); XCTAssertTrue(hasStraightEdge, "Text edges must use straight alpha")
                    frame.fulfill()
                } else if revision == 2 {
                    for i in stride(from: 0, to: surface.allocationSize, by: 4) {
                        if bytes[i] != 0 || bytes[i + 1] != 255 || bytes[i + 2] != 0 || bytes[i + 3] != 255 {
                            XCTFail("Empty frame retained text or changed the chroma key"); break
                        }
                    }
                    empty.fulfill()
                }
                _ = surface.unlock(options: .readOnly, seed: nil)
            case .failed(_, let reason): XCTFail(reason)
            case .exited: exited.fulfill()
            case .status, .rendered, .audio, .shutdown: break
            }
        }
        supervisor.start(generation: generation)
        await fulfillment(of: [ready], timeout: 7)
        supervisor.render(request(generation))
        await fulfillment(of: [frame], timeout: 7)
        supervisor.render(request(generation, revision: 2, transparent: false, text: ""))
        await fulfillment(of: [empty], timeout: 7)
        supervisor.stop()
        await fulfillment(of: [exited], timeout: 2)
        XCTAssertEqual(NSApplication.shared.windows.count, windows)
    }
    func testStalledSubmissionWithLiveControlIsKilledAndAnotherHelperContinues() async throws {
        let generation = UUID(), ready = expectation(description: "ready"), failed = expectation(description: "work watchdog"), exited = expectation(description: "hard exit")
        let supervisor = NetworkHelperSupervisor(progressDeadline: 1.5) { event in
            switch event {
            case .ready: ready.fulfill()
            case .failed(_, let reason): XCTAssertTrue(reason.contains("progress")); failed.fulfill()
            case .exited: exited.fulfill()
            default: break
            }
        }
        supervisor.start(generation: generation)
        await fulfillment(of: [ready], timeout: 5)
        let injected = expectation(description: "fault configured")
        supervisor.injectFault("stall") { injected.fulfill() }
        await fulfillment(of: [injected], timeout: 1)
        supervisor.render(request(generation))
        let ping = expectation(description: "control alive while work blocked")
        supervisor.ping { ping.fulfill() }
        await fulfillment(of: [ping], timeout: 1)
        let otherID = UUID(), otherReady = expectation(description: "other ready"), otherFrame = expectation(description: "other frame"), otherExit = expectation(description: "other exit")
        let other = NetworkHelperSupervisor { event in
            switch event {
            case .ready: otherReady.fulfill()
            case .frame: otherFrame.fulfill()
            case .exited: otherExit.fulfill()
            case .failed(_, let reason): XCTFail(reason)
            case .status, .rendered, .audio, .shutdown: break
            }
        }
        other.start(generation: otherID)
        await fulfillment(of: [otherReady], timeout: 5)
        other.render(request(otherID))
        await fulfillment(of: [otherFrame, failed, exited], timeout: 7)
        other.stop()
        await fulfillment(of: [otherExit], timeout: 2)
    }
    func testStopReturnsImmediatelyAndKillsWorkerIgnoringTermination() async {
        let id = UUID(), ready = expectation(description: "ready"), exited = expectation(description: "exit")
        let supervisor = NetworkHelperSupervisor { event in
            if case .ready = event { ready.fulfill() }
            if case .exited = event { exited.fulfill() }
        }
        supervisor.start(generation: id)
        await fulfillment(of: [ready], timeout: 7)
        let injected = expectation(description: "injected")
        supervisor.injectFault("stall") { injected.fulfill() }
        await fulfillment(of: [injected], timeout: 1)
        supervisor.render(request(id))
        let ping = expectation(description: "work dispatched")
        supervisor.ping { ping.fulfill() }
        await fulfillment(of: [ping], timeout: 1)
        let before = ProcessInfo.processInfo.systemUptime
        supervisor.stop()
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - before, 0.1)
        await fulfillment(of: [exited], timeout: 2)
    }
    func testCrashingHelperRetiresAndRequiresExplicitNewGeneration() async {
        let id = UUID(), ready = expectation(description: "ready"), failed = expectation(description: "failure"), exited = expectation(description: "exit")
        let supervisor = NetworkHelperSupervisor { event in
            switch event {
            case .ready: ready.fulfill()
            case .failed: failed.fulfill()
            case .exited: exited.fulfill()
            default: break
            }
        }
        supervisor.start(generation: id)
        await fulfillment(of: [ready], timeout: 7)
        let injected = expectation(description: "injected")
        supervisor.injectFault("crash") { injected.fulfill() }
        await fulfillment(of: [injected], timeout: 1)
        supervisor.render(request(id))
        await fulfillment(of: [failed, exited], timeout: 2)
    }
    func testTerminationWaitsForExactExitWithoutBlockingMainActor() async throws {
        let id = UUID(), ready = expectation(description: "ready"), exited = expectation(description: "exit")
        let supervisor = NetworkHelperSupervisor { event in
            if case .ready = event { ready.fulfill() }
            if case .exited = event { exited.fulfill() }
        }
        supervisor.start(generation: id)
        await fulfillment(of: [ready], timeout: 7)
        let injected = expectation(description: "ignores graceful termination")
        supervisor.injectFault("stall") { injected.fulfill() }
        await fulfillment(of: [injected], timeout: 1)
        supervisor.render(request(id))
        let ping = expectation(description: "control remains responsive")
        supervisor.ping { ping.fulfill() }
        await fulfillment(of: [ping], timeout: 1)
        let finished = expectation(description: "all termination waiters resumed"); finished.expectedFulfillmentCount = 2
        var completed = 0
        for _ in 0..<2 {
            Task { @MainActor in await supervisor.stopAndWait(); completed += 1; finished.fulfill() }
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(completed, 0, "Quit must suspend while the owned child still needs forced termination")
        await fulfillment(of: [exited, finished], timeout: 2)
        XCTAssertEqual(completed, 2)
        await supervisor.stopAndWait() // Already retired is an immediate, safe no-op.
    }

    func testHelperExitsCleanlyWhenStopArrivesBeforeHandshakeAcceptance() async throws {
        let generation = UUID()
        let raw = try launchRawHelper(generation: generation, configuration: .init(purpose: .renderOnly))
        defer { raw.cleanUp() }

        let helloDeadline = ProcessInfo.processInfo.systemUptime + 5
        while raw.log.hello == nil && !raw.log.exited && ProcessInfo.processInfo.systemUptime < helloDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let hello = try XCTUnwrap(raw.log.hello, "Helper must send .hello before handshake acceptance")
        XCTAssertEqual(hello.senderPID, raw.process.processIdentifier)
        XCTAssertNotEqual(hello.first, 0)

        // Bug #16: send .stop while the helper is still in .awaitingAccepted (without sending .accepted).
        XCTAssertTrue(NetworkMachMailbox.send(.init(kind: .stop, generation: generation), to: hello.first))

        let exitDeadline = ProcessInfo.processInfo.systemUptime + 3
        while !raw.log.exited && ProcessInfo.processInfo.systemUptime < exitDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(raw.log.exited, "Helper must exit promptly when .stop arrives before .accepted")
        if raw.log.exited {
            XCTAssertEqual(raw.process.terminationReason, .exit)
            XCTAssertEqual(raw.process.terminationStatus, 0,
                "Stop arriving during .awaitingAccepted must exit cleanly (status 0), not as a protocol error (status 65)")
        }
    }

    func testHelperExitsCleanlyWithFailureWhenInitialHelloCannotBeSent() async throws {
        let generation = UUID()
        let fullParentPort = eucaly_mach_port_create()
        XCTAssertNotEqual(fullParentPort, mach_port_t(MACH_PORT_NULL))
        defer { eucaly_mach_receive_destroy(fullParentPort) }

        // Fill the 4-message kernel bound with no reader so the helper's
        // inherited send right is valid (passing bootstrap), while .hello times out.
        for _ in 0..<4 {
            XCTAssertTrue(NetworkMachMailbox.send(.init(kind: .ping, generation: generation), to: fullParentPort))
        }

        let exited = expectation(description: "helper exits after failed .hello send")
        let process = Process(), input = Pipe()
        process.executableURL = NetworkHelperSupervisor.bundledExecutable
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in exited.fulfill() }
        defer {
            if process.isRunning {
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }

        let bootstrapData = try withInheritedMachPort(fullParentPort) { slot in
            let encoded = try NetworkHelperWire.encode(NetworkHelperBootstrap(
                portIndex: slot, generation: generation,
                version: NetworkHelperWire.version, build: NetworkHelperWire.build,
                parentPID: getpid(), configuration: .init(purpose: .renderOnly)))
            try process.run()
            return encoded
        }
        try input.fileHandleForWriting.write(contentsOf: bootstrapData)
        try input.fileHandleForWriting.close()

        await fulfillment(of: [exited], timeout: 5)
        XCTAssertEqual(process.terminationReason, .exit)
        XCTAssertEqual(process.terminationStatus, 70,
            "Failed .hello send in NetworkHelperService.start must unwind cleanly and exit with status 70")
    }

    func testHelperRejectsRenderArrivingDuringAsyncPreparation() async throws {
        let generation = UUID()
        let raw = try launchRawHelper(
            generation: generation,
            configuration: .init(purpose: .sender, sourceName: "eucaly early-render \(generation)", technology: .omt)
        )
        defer { raw.cleanUp() }

        let helloDeadline = ProcessInfo.processInfo.systemUptime + 5
        while raw.log.hello == nil && !raw.log.exited && ProcessInfo.processInfo.systemUptime < helloDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let hello = try XCTUnwrap(raw.log.hello, "Helper must send .hello")
        XCTAssertEqual(hello.senderPID, raw.process.processIdentifier)

        // Bug #16: send .accepted and .render back-to-back so .render arrives on the helper's
        // control queue while asynchronous sender preparation is still in .preparing(peer:).
        XCTAssertTrue(NetworkMachMailbox.send(
            .init(kind: .accepted, generation: generation),
            to: hello.first, first: raw.control.port, second: raw.frames.port))
        XCTAssertTrue(NetworkMachMailbox.send(
            .init(kind: .render, generation: generation, revision: 1, request: request(generation, revision: 1)),
            to: hello.first))

        let eventDeadline = ProcessInfo.processInfo.systemUptime + 5
        while !raw.log.ready && !raw.log.rendered && raw.log.failure == nil && !raw.log.exited
                && ProcessInfo.processInfo.systemUptime < eventDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        if raw.log.exited && raw.log.failure == nil && !raw.log.ready && !raw.log.rendered {
            let drainDeadline = ProcessInfo.processInfo.systemUptime + 0.3
            while raw.log.failure == nil && !raw.log.ready && !raw.log.rendered
                    && ProcessInfo.processInfo.systemUptime < drainDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        if raw.log.failure != nil && !raw.log.exited {
            let exitDeadline = ProcessInfo.processInfo.systemUptime + 2
            while !raw.log.exited && ProcessInfo.processInfo.systemUptime < exitDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        XCTAssertFalse(raw.log.ready, "Early .render during .preparing must be rejected before .ready")
        XCTAssertFalse(raw.log.rendered, "Early .render during .preparing must not produce a rendered acknowledgement")
        XCTAssertNotNil(raw.log.failure, "Early .render during .preparing must report a helper failure")
        XCTAssertTrue(raw.log.exited, "Helper must exit after rejecting early .render")
        if raw.log.exited {
            XCTAssertEqual(raw.process.terminationReason, .exit)
            XCTAssertEqual(raw.process.terminationStatus, 70)
        }
    }

    func testHelperExitsCleanlyWhenStopArrivesDuringAsyncPreparation() async throws {
        let generation = UUID()
        let raw = try launchRawHelper(
            generation: generation,
            configuration: .init(purpose: .sender, sourceName: "eucaly early-stop \(generation)", technology: .omt)
        )
        defer { raw.cleanUp() }

        let helloDeadline = ProcessInfo.processInfo.systemUptime + 5
        while raw.log.hello == nil && !raw.log.exited && ProcessInfo.processInfo.systemUptime < helloDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let hello = try XCTUnwrap(raw.log.hello, "Helper must send .hello")
        XCTAssertEqual(hello.senderPID, raw.process.processIdentifier)

        // Bug #16: send .accepted and .stop back-to-back so .stop arrives on the helper's
        // control queue while asynchronous sender preparation is still in .preparing(peer:).
        XCTAssertTrue(NetworkMachMailbox.send(
            .init(kind: .accepted, generation: generation),
            to: hello.first, first: raw.control.port, second: raw.frames.port))
        XCTAssertTrue(NetworkMachMailbox.send(
            .init(kind: .stop, generation: generation),
            to: hello.first))

        let shutdownDeadline = ProcessInfo.processInfo.systemUptime + 7
        while !raw.log.shutdownComplete && raw.log.failure == nil && !raw.log.exited
                && ProcessInfo.processInfo.systemUptime < shutdownDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(raw.log.shutdownComplete, "Sender helper stopped during .preparing must emit .shutdownComplete")
        XCTAssertFalse(raw.log.ready, "Stopping during .preparing must suppress late .ready callbacks")
        XCTAssertNil(raw.log.failure, "Stopping during .preparing must not report a helper failure")

        if raw.log.shutdownComplete {
            XCTAssertTrue(NetworkMachMailbox.send(.init(kind: .shutdownAccepted, generation: generation), to: hello.first))
            let exitDeadline = ProcessInfo.processInfo.systemUptime + 3
            while !raw.log.exited && ProcessInfo.processInfo.systemUptime < exitDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        XCTAssertTrue(raw.log.exited, "Helper must exit promptly after .shutdownAccepted")
        if raw.log.exited {
            XCTAssertEqual(raw.process.terminationReason, .exit)
            XCTAssertEqual(raw.process.terminationStatus, 0,
                "Stop arriving during .preparing must finish clean shutdown with status 0")
        }
    }

    func testWithInheritedMachPortRestoresPortsOnReturnThrowAndNullPort() throws {
        enum SampleError: Error, Equatable { case boom }

        func registeredPorts() throws -> [mach_port_t] {
            var ports: mach_port_array_t?
            var count: mach_msg_type_number_t = 0
            XCTAssertEqual(mach_ports_lookup(mach_task_self_, &ports, &count), KERN_SUCCESS)
            defer {
                if let ports {
                    for index in 0..<Int(count) { eucaly_mach_send_release(ports[index]) }
                    vm_deallocate(mach_task_self_, vm_address_t(bitPattern: ports), vm_size_t(count) * vm_size_t(MemoryLayout<mach_port_t>.size))
                }
            }
            guard let ports, count > 0 else { return [] }
            return Array(UnsafeBufferPointer(start: ports, count: Int(count)))
        }

        let port = eucaly_mach_port_create()
        XCTAssertNotEqual(port, mach_port_t(MACH_PORT_NULL))
        defer { eucaly_mach_receive_destroy(port) }

        let baseline = try registeredPorts()

        // Null port must fail fast without deadlocking subsequent calls.
        XCTAssertThrowsError(try withInheritedMachPort(mach_port_t(MACH_PORT_NULL)) { _ in () })

        // Throwing from body must still restore registered ports and unlock the C mutex.
        var observedSlotOnThrow: Int32 = -1
        XCTAssertThrowsError(try withInheritedMachPort(port) { slot in
            observedSlotOnThrow = slot
            let active = try registeredPorts()
            XCTAssertGreaterThan(active.count, Int(slot))
            XCTAssertEqual(active[Int(slot)], port)
            throw SampleError.boom
        }) { error in
            XCTAssertEqual(error as? SampleError, .boom)
        }
        XCTAssertGreaterThanOrEqual(observedSlotOnThrow, 0)
        let afterThrow = try registeredPorts()
        XCTAssertEqual(afterThrow.count, baseline.count, "Failed launch scope must restore registered Mach port count")
        XCTAssertEqual(afterThrow[Int(observedSlotOnThrow)], baseline[Int(observedSlotOnThrow)], "Failed launch scope must vacate the borrowed slot")
        XCTAssertFalse(afterThrow.contains(port), "Failed launch scope must remove the borrowed port")

        // Normal return succeeds immediately after both error paths and restores ports cleanly.
        let returnedSlot: Int32 = try withInheritedMachPort(port) { slot in
            let active = try registeredPorts()
            XCTAssertGreaterThan(active.count, Int(slot))
            XCTAssertEqual(active[Int(slot)], port)
            return slot
        }
        XCTAssertEqual(returnedSlot, observedSlotOnThrow)
        let afterReturn = try registeredPorts()
        XCTAssertEqual(afterReturn.count, baseline.count)
        XCTAssertEqual(afterReturn[Int(returnedSlot)], baseline[Int(returnedSlot)])
        XCTAssertFalse(afterReturn.contains(port))
    }

    func testSupervisorRoutesInitialEpochZeroAndPreservesPreStartContentEpoch() async throws {
        // 1. Without selectContent, .unrouted must still route epoch 0 before admitting frames.
        let firstGeneration = UUID()
        let firstReady = expectation(description: "first helper ready")
        let firstFrame = expectation(description: "epoch 0 frame rendered")
        let firstSupervisor = NetworkHelperSupervisor { event in
            switch event {
            case .ready(let id): if id == firstGeneration { firstReady.fulfill() }
            case .frame(let id, let revision, _):
                if id == firstGeneration && revision == 1 { firstFrame.fulfill() }
            case .failed(_, let reason): XCTFail("Epoch 0 helper failed: \(reason)")
            default: break
            }
        }
        defer { firstSupervisor.stop() }
        firstSupervisor.start(generation: firstGeneration)
        await fulfillment(of: [firstReady], timeout: 5)
        firstSupervisor.renderMedia(.init(
            request: .init(generation: firstGeneration, revision: 1, contentEpoch: 0),
            foreground: nil, background: nil))
        await fulfillment(of: [firstFrame], timeout: 5)
        await firstSupervisor.stopAndWait()

        // 2. selectContent(epoch: 3) called before start() must survive startup admission.
        let secondGeneration = UUID()
        let secondReady = expectation(description: "pre-routed helper ready")
        let secondFrame = expectation(description: "epoch 3 frame rendered")
        let secondSupervisor = NetworkHelperSupervisor { event in
            switch event {
            case .ready(let id): if id == secondGeneration { secondReady.fulfill() }
            case .frame(let id, let revision, _):
                if id == secondGeneration {
                    XCTAssertEqual(revision, 2, "Stale epoch 0 frame must not supersede pre-start epoch 3")
                    secondFrame.fulfill()
                }
            case .failed(_, let reason): XCTFail("Pre-routed helper failed: \(reason)")
            default: break
            }
        }
        defer { secondSupervisor.stop() }
        secondSupervisor.selectContent(epoch: 3)
        secondSupervisor.start(generation: secondGeneration)
        await fulfillment(of: [secondReady], timeout: 5)
        // Stale epoch 0 must be dropped; epoch 3 must be admitted and rendered.
        secondSupervisor.renderMedia(.init(
            request: .init(generation: secondGeneration, revision: 1, contentEpoch: 0),
            foreground: nil, background: nil))
        secondSupervisor.renderMedia(.init(
            request: .init(generation: secondGeneration, revision: 2, contentEpoch: 3),
            foreground: nil, background: nil))
        await fulfillment(of: [secondFrame], timeout: 5)
        await secondSupervisor.stopAndWait()
    }

    func testSupervisorResetsReadinessAndAudioOverflowAcrossRetirementAndRestart() async throws {
        let firstGeneration = UUID(), secondGeneration = UUID()
        let firstReady = expectation(description: "first generation ready")
        let overflowFailed = expectation(description: "audio queue overrun failure")
        let firstExited = expectation(description: "first generation exited")
        let secondReady = expectation(description: "second generation ready after restart")
        let secondRendered = expectation(description: "second generation rendered epoch 0 frame")
        let secondExited = expectation(description: "second generation exited")

        let supervisor = NetworkHelperSupervisor { event in
            switch event {
            case .ready(let id):
                if id == firstGeneration { firstReady.fulfill() }
                else if id == secondGeneration { secondReady.fulfill() }
            case .rendered(let id, let revision):
                if id == secondGeneration && revision == 1 { secondRendered.fulfill() }
            case .failed(let id, let reason):
                if id == firstGeneration && reason.contains("audio queue overran") {
                    overflowFailed.fulfill()
                } else {
                    XCTFail("Unexpected failure for \(id): \(reason)")
                }
            case .exited(let id):
                if id == firstGeneration { firstExited.fulfill() }
                else if id == secondGeneration { secondExited.fulfill() }
            default: break
            }
        }
        defer { supervisor.stop() }

        // Generation 1: stall audio in the helper and overrun the bounded 8-block audio queue.
        supervisor.start(generation: firstGeneration,
            configuration: .init(purpose: .sender, sourceName: "eucaly overrun-1 \(firstGeneration)", technology: .omt))
        await fulfillment(of: [firstReady], timeout: 7)
        let faultArmed = expectation(description: "audio-stall fault armed")
        supervisor.injectFault("audio-stall") { faultArmed.fulfill() }
        await fulfillment(of: [faultArmed], timeout: 2)

        let silentPCM = Data(count: NetworkAudioBlock.samples * 2 * 4)
        for index in 0..<(NetworkHelperWire.maximumAudioBlocks + 3) {
            supervisor.sendAudio(.init(sampleTime: Int64(index * NetworkAudioBlock.samples), pcm: silentPCM),
                                 generation: firstGeneration, contentEpoch: 0)
        }
        await fulfillment(of: [overflowFailed, firstExited], timeout: 5)
        await supervisor.stopAndWait()

        // Generation 2: reusing the same supervisor must start clean with reset lifecycle,
        // fence (.unrouted -> epoch 0), and audioOverflow == false.
        supervisor.start(generation: secondGeneration,
            configuration: .init(purpose: .sender, sourceName: "eucaly overrun-2 \(secondGeneration)", technology: .omt))
        await fulfillment(of: [secondReady], timeout: 7)
        supervisor.renderMedia(.init(
            request: .init(generation: secondGeneration, revision: 1, contentEpoch: 0, colour: .chromaGreen),
            foreground: nil, background: nil))
        supervisor.sendAudio(.init(sampleTime: 0, pcm: silentPCM), generation: secondGeneration, contentEpoch: 0)
        let secondPing = expectation(description: "second generation control healthy after audio send")
        supervisor.ping { secondPing.fulfill() }
        await fulfillment(of: [secondRendered, secondPing], timeout: 5)
        await supervisor.stopAndWait()
        await fulfillment(of: [secondExited], timeout: 3)
    }

    private struct RawHelperLaunch {
        let process: Process
        let control: NetworkMachMailbox
        let frames: NetworkMachMailbox
        let log: RawHelperEventLog
        let storage: URL?

        func cleanUp() {
            if process.isRunning {
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
            control.close()
            frames.close()
            if let storage { try? FileManager.default.removeItem(at: storage) }
        }
    }

    private func launchRawHelper(generation: UUID, configuration: NetworkHelperConfiguration) throws -> RawHelperLaunch {
        let log = RawHelperEventLog()
        let control = try NetworkMachMailbox(label: "eucaly.tests.raw-helper-control") { message in
            log.recordControl(message, generation: generation)
        }
        let frames = try NetworkMachMailbox(label: "eucaly.tests.raw-helper-frames") { message in
            log.recordFrame(message, generation: generation)
        }
        let process = Process(), input = Pipe()
        process.executableURL = NetworkHelperSupervisor.bundledExecutable
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        var storage: URL?
        if configuration.technology == .omt {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("com.suku.eucaly.omt.test.\(generation.uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            storage = directory
            var environment = ProcessInfo.processInfo.environment
            environment.removeValue(forKey: "OMT_STORAGE_PATH")
            environment["EUCALY_OMT_STORAGE_PATH"] = directory.path
            process.environment = environment
        }
        process.terminationHandler = { _ in log.markExited() }
        do {
            let data = try withInheritedMachPort(control.port) { slot in
                let encoded = try NetworkHelperWire.encode(NetworkHelperBootstrap(
                    portIndex: slot, generation: generation,
                    version: NetworkHelperWire.version, build: NetworkHelperWire.build,
                    parentPID: getpid(), configuration: configuration))
                try process.run()
                return encoded
            }
            try input.fileHandleForWriting.write(contentsOf: data)
            try input.fileHandleForWriting.close()
            return RawHelperLaunch(process: process, control: control, frames: frames, log: log, storage: storage)
        } catch {
            if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL); process.waitUntilExit() }
            control.close(); frames.close()
            if let storage { try? FileManager.default.removeItem(at: storage) }
            throw error
        }
    }
}

nonisolated private final class RawHelperEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var helloMessage: NetworkMachMessage?
    private var sawReady = false
    private var sawRendered = false
    private var sawShutdownComplete = false
    private var failureDetail: String?
    private var didExit = false

    var hello: NetworkMachMessage? { lock.withLock { helloMessage } }
    var ready: Bool { lock.withLock { sawReady } }
    var rendered: Bool { lock.withLock { sawRendered } }
    var shutdownComplete: Bool { lock.withLock { sawShutdownComplete } }
    var failure: String? { lock.withLock { failureDetail } }
    var exited: Bool { lock.withLock { didExit } }

    func recordControl(_ message: NetworkMachMessage, generation: UUID) {
        guard message.packet.generation == generation else { return }
        lock.withLock {
            switch message.packet.kind {
            case .hello: if helloMessage == nil { helloMessage = message }
            case .ready: sawReady = true
            case .shutdownComplete: sawShutdownComplete = true
            case .failure: failureDetail = message.packet.detail ?? "failure"
            default: break
            }
        }
    }

    func recordFrame(_ message: NetworkMachMessage, generation: UUID) {
        guard message.packet.generation == generation else { return }
        lock.withLock {
            if message.packet.kind == .rendered { sawRendered = true }
        }
    }

    func markExited() { lock.withLock { didExit = true } }
}
