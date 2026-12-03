import XCTest
@testable import eucaly

@MainActor
final class NetworkMediaClockTests: XCTestCase {
    func testNewCurrentInvalidatesQueuedReadFailureAndContinuesRendering() async throws {
        let log = MediaClockLog(), generation = UUID()
        let clock = NetworkMediaFrameClock(read: { plan in
            if plan.request.colour.red == 1 { throw NetworkHelperWire.Failure.unavailable }
            return (nil, nil)
        }, deliver: log.receive, failure: log.failed)
        defer { clock.stop() }
        clock.update(.init(request: .init(generation: generation, revision: 1, colour: .init(red: 1))))
        try await until { log.failedVersion != nil }
        let old = try XCTUnwrap(log.failedVersion)
        XCTAssertTrue(clock.acceptsFailure(version: old), "An unchanged failed Current must still report its failure")
        clock.update(.init(request: .init(generation: generation, revision: 2, colour: .init(blue: 1))))
        XCTAssertFalse(clock.acceptsFailure(version: old), "Delivery of the old failure cannot retire the new Current")
        try await until { log.lastPicture?.request.colour.blue == 1 }
        XCTAssertFalse(clock.acceptsFailure(version: old))
    }

    func testStopInvalidatesQueuedFailureAndRejectsLaterUpdates() async throws {
        let log = MediaClockLog(), clock = NetworkMediaFrameClock(read: { _ in throw NetworkHelperWire.Failure.unavailable },
            deliver: log.receive, failure: log.failed)
        defer { clock.stop() }
        clock.update(.init(request: .init(generation: UUID(), revision: 1)))
        try await until { log.failedVersion != nil }
        let old = try XCTUnwrap(log.failedVersion)
        clock.stop()
        XCTAssertFalse(clock.acceptsFailure(version: old))
        clock.update(.init(request: .init(generation: UUID(), revision: 2)))
        clock.forceNextFrame()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(log.failureCount, 1)
        XCTAssertNil(log.lastPicture)
    }

    func testFailureCompletingAfterNewPlanCannotDiscardTheNewPlan() async throws {
        let log = MediaClockLog(), entered = expectation(description: "Old frame read entered")
        let resume = DispatchSemaphore(value: 0), generation = UUID()
        let clock = NetworkMediaFrameClock(read: { plan in
            if plan.request.colour.red == 1 {
                entered.fulfill()
                _ = resume.wait(timeout: .now() + 2)
                throw NetworkHelperWire.Failure.unavailable
            }
            return (nil, nil)
        }, deliver: log.receive, failure: log.failed)
        defer { resume.signal(); clock.stop() }
        clock.update(.init(request: .init(generation: generation, revision: 1, colour: .init(red: 1))))
        await fulfillment(of: [entered], timeout: 2)
        clock.update(.init(request: .init(generation: generation, revision: 2, colour: .init(blue: 1))))
        resume.signal()
        try await until { log.lastPicture?.request.colour.blue == 1 }
        XCTAssertEqual(log.failureCount, 0)
    }

    func testIdleClockRejectsFailuresAndFailedPlanQuiescesUntilReplaced() async throws {
        let log = MediaClockLog(), generation = UUID()
        let clock = NetworkMediaFrameClock(read: { plan in
            if plan.request.colour.red == 1 { throw NetworkHelperWire.Failure.unavailable }
            return (nil, nil)
        }, deliver: log.receive, failure: log.failed)
        defer { clock.stop() }

        // Idle clock accepts no failure version and emits nothing on forceNextFrame.
        XCTAssertFalse(clock.acceptsFailure(version: 0))
        XCTAssertFalse(clock.acceptsFailure(version: 1))
        clock.forceNextFrame()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(log.failureCount, 0)
        XCTAssertNil(log.lastPicture)

        // Failed plan reports once and quiesces across forced ticks until replaced.
        clock.update(.init(request: .init(generation: generation, revision: 1, colour: .init(red: 1))))
        try await until { log.failedVersion != nil }
        let failedVersion = try XCTUnwrap(log.failedVersion)
        clock.forceNextFrame()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(log.failureCount, 1, "A failed plan must quiesce instead of re-firing on subsequent ticks.")
        XCTAssertTrue(clock.acceptsFailure(version: failedVersion))

        // Replacing with a valid plan exits failed state and resumes delivery.
        clock.update(.init(request: .init(generation: generation, revision: 2, colour: .init(green: 1))))
        XCTAssertFalse(clock.acceptsFailure(version: failedVersion))
        try await until { log.lastPicture?.request.colour.green == 1 }
        XCTAssertEqual(log.failureCount, 1)

        // Repeated stop() calls are idempotent and ignore subsequent updates.
        clock.stop()
        clock.stop()
        clock.update(.init(request: .init(generation: generation, revision: 3, colour: .init(blue: 1))))
        clock.forceNextFrame()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(log.lastPicture?.request.colour.green, 1)
    }

    func testDeliverCallbackReenteringUpdateAndStopSynchronouslyDoesNotDeadlock() async throws {
        let holder = ReentrantClockHolder()
        let generation = UUID()
        let finished = expectation(description: "Reentrant deliver callbacks completed without deadlocking")
        let clock = NetworkMediaFrameClock(
            read: { _ in (nil, nil) },
            deliver: { submission in
                if submission.request.colour.red == 1 {
                    holder.record("red")
                    _ = holder.clock?.acceptsFailure(version: 1)
                    holder.clock?.update(.init(request: .init(generation: generation, revision: 2, colour: .init(blue: 1))))
                } else if submission.request.colour.blue == 1 {
                    holder.record("blue")
                    holder.clock?.stop()
                    finished.fulfill()
                } else {
                    holder.record("unexpected")
                }
            },
            failure: { _, _, reason in
                XCTFail("Unexpected failure: \(reason)")
            }
        )
        holder.clock = clock
        defer { clock.stop() }

        clock.update(.init(request: .init(generation: generation, revision: 1, colour: .init(red: 1))))
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(holder.delivered, ["red", "blue"])

        clock.update(.init(request: .init(generation: generation, revision: 3, colour: .init(green: 1))))
        clock.forceNextFrame()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(holder.delivered, ["red", "blue"])
    }

    private func until(_ check: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while !check(), ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard check() else { XCTFail("Timed out waiting for the media clock"); throw NetworkHelperWire.Failure.unavailable }
    }
}

nonisolated private final class MediaClockLog: @unchecked Sendable {
    private let lock = NSLock()
    private var version: UInt64?
    private var failures = 0
    private var picture: NetworkMediaSubmission?
    var failedVersion: UInt64? { lock.withLock { version } }
    var failureCount: Int { lock.withLock { failures } }
    var lastPicture: NetworkMediaSubmission? { lock.withLock { picture } }
    func receive(_ value: NetworkMediaSubmission) { lock.withLock { picture = value } }
    func failed(_ clock: NetworkMediaFrameClock, _ version: UInt64, _ reason: String) {
        lock.withLock { self.version = version; failures += 1 }
    }
}

nonisolated private final class ReentrantClockHolder: @unchecked Sendable {
    private let lock = NSLock()
    private weak var storedClock: NetworkMediaFrameClock?
    private var events: [String] = []
    var clock: NetworkMediaFrameClock? {
        get { lock.withLock { storedClock } }
        set { lock.withLock { storedClock = newValue } }
    }
    var delivered: [String] { lock.withLock { events } }
    func record(_ event: String) { lock.withLock { events.append(event) } }
}
