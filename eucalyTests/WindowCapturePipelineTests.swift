import XCTest
@testable import eucaly
import CoreMedia
import CoreVideo
import IOSurface
import ScreenCaptureKit

final class WindowCapturePipelineTests: XCTestCase {
    func testFrameRateNormalizationAllowsSupportedValues() {
        XCTAssertEqual(WindowCaptureFrameRate.normalized(24), 24)
        XCTAssertEqual(WindowCaptureFrameRate.normalized(30), 30)
        XCTAssertEqual(WindowCaptureFrameRate.normalized(60), 60)
    }

    func testFrameRateNormalizationDefaultsUnsupportedValuesToSixty() {
        XCTAssertEqual(WindowCaptureFrameRate.normalized(0), 60)
        XCTAssertEqual(WindowCaptureFrameRate.normalized(15), 60)
        XCTAssertEqual(WindowCaptureFrameRate.normalized(120), 60)
    }

    @MainActor
    func testFrameRateChangesDuringStartApplyLatestOnlyAfterStartCompletes() async {
        let manager = ScreenCaptureManager(), generation = UUID()
        manager.preferredFrameRate = 30
        let applied = expectation(description: "Apply latest setting after startup")
        let probe = CaptureConfigurationProbe { rate in
            XCTAssertEqual(rate, 24); applied.fulfill()
        }
        var consumerRates: [Int] = []
        manager.frameRateUpdates.add(generation, initialFrameRate: 30,
            updateConsumers: { consumerRates.append($0) }, applyConfiguration: { try await probe.apply($0) },
            failure: { _ in XCTFail("The isolated update should succeed") })
        defer { manager.frameRateUpdates.removeAll() }
        manager.preferredFrameRate = 60
        manager.preferredFrameRate = 24
        XCTAssertEqual(consumerRates, [60, 24])
        XCTAssertTrue(probe.requested.isEmpty, "SCStream configuration must wait for startCapture to finish.")
        manager.frameRateUpdates.didStart(generation)
        await fulfillment(of: [applied], timeout: 3)
        probe.finishNext()
        let pending = manager.frameRateUpdates.remove(generation)
        await pending?.value
        XCTAssertEqual(probe.requested, [24])
    }

    @MainActor
    func testLiveFrameRateChangesSerializeAndCoalesceWithoutRestartingCapture() async {
        let manager = ScreenCaptureManager(), generation = UUID()
        manager.preferredFrameRate = 30
        let first = expectation(description: "First live configuration")
        let latest = expectation(description: "Latest live configuration")
        let probe = CaptureConfigurationProbe { rate in
            if rate == 24 { first.fulfill() }
            else { XCTAssertEqual(rate, 60); latest.fulfill() }
        }
        var consumerRates: [Int] = [], failures = 0
        manager.frameRateUpdates.add(generation, initialFrameRate: 30,
            updateConsumers: { consumerRates.append($0) }, applyConfiguration: { try await probe.apply($0) },
            failure: { _ in failures += 1 })
        defer { manager.frameRateUpdates.removeAll() }
        manager.frameRateUpdates.didStart(generation)
        manager.preferredFrameRate = 24
        await fulfillment(of: [first], timeout: 3)
        manager.preferredFrameRate = 60
        manager.preferredFrameRate = 30
        manager.preferredFrameRate = 60
        XCTAssertEqual(probe.requested, [24], "Do not enqueue work behind an in-flight update.")
        probe.finishNext(error: CaptureConfigurationProbe.Failure.rejected)
        await fulfillment(of: [latest], timeout: 3)
        XCTAssertEqual(probe.requested, [24, 60])
        XCTAssertEqual(probe.maximumPending, 1)
        XCTAssertEqual(failures, 0, "An obsolete setting's failure must not describe the new setting.")
        XCTAssertEqual(consumerRates, [24, 60, 30, 60])
        probe.finishNext()
        await manager.frameRateUpdates.remove(generation)?.value
    }

    @MainActor
    func testStoppedCaptureRejectsLateRateCompletionAndReplacementKeepsItsOwnLane() async {
        let manager = ScreenCaptureManager(), old = UUID(), replacement = UUID()
        manager.preferredFrameRate = 30
        let oldApplied = expectation(description: "Old update entered async configuration")
        let newApplied = expectation(description: "Replacement update entered async configuration")
        let oldProbe = CaptureConfigurationProbe { _ in oldApplied.fulfill() }
        let newProbe = CaptureConfigurationProbe { rate in XCTAssertEqual(rate, 24); newApplied.fulfill() }
        var oldRates: [Int] = [], newRates: [Int] = [], failures = 0
        manager.frameRateUpdates.add(old, initialFrameRate: 30,
            updateConsumers: { oldRates.append($0) }, applyConfiguration: { try await oldProbe.apply($0) },
            failure: { _ in failures += 1 })
        manager.frameRateUpdates.didStart(old)
        manager.preferredFrameRate = 60
        await fulfillment(of: [oldApplied], timeout: 3)
        let retired = manager.frameRateUpdates.remove(old)
        manager.frameRateUpdates.add(replacement, initialFrameRate: 60,
            updateConsumers: { newRates.append($0) }, applyConfiguration: { try await newProbe.apply($0) },
            failure: { _ in failures += 1 })
        manager.frameRateUpdates.didStart(replacement)
        manager.preferredFrameRate = 24
        await fulfillment(of: [newApplied], timeout: 3)
        oldProbe.finishNext(error: CaptureConfigurationProbe.Failure.rejected)
        await retired?.value
        manager.frameRateUpdates.didStart(old)
        XCTAssertEqual(oldRates, [60], "Retired generations cannot receive the replacement's frame-rate setting.")
        XCTAssertEqual(newRates, [24])
        XCTAssertEqual(oldProbe.requested, [60])
        XCTAssertEqual(failures, 0, "A stopped stream's late failure is no longer an operator error.")
        newProbe.finishNext()
        await manager.frameRateUpdates.remove(replacement)?.value
    }

    @MainActor
    func testCurrentFrameRateUpdateFailureReportsOnceAndNextChoiceCanRecover() async {
        let manager = ScreenCaptureManager(), generation = UUID()
        manager.preferredFrameRate = 30
        let rejected = expectation(description: "Rate configuration was attempted")
        let reported = expectation(description: "Current failure was reported")
        let recovered = expectation(description: "New rate was attempted")
        let probe = CaptureConfigurationProbe { rate in
            if rate == 24 { rejected.fulfill() } else { XCTAssertEqual(rate, 60); recovered.fulfill() }
        }
        var failures = 0
        manager.frameRateUpdates.add(generation, initialFrameRate: 30, updateConsumers: { _ in },
            applyConfiguration: { try await probe.apply($0) }, failure: { _ in failures += 1; reported.fulfill() })
        manager.frameRateUpdates.didStart(generation)
        manager.preferredFrameRate = 24
        await fulfillment(of: [rejected], timeout: 3)
        probe.finishNext(error: CaptureConfigurationProbe.Failure.rejected)
        await fulfillment(of: [reported], timeout: 3)
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(probe.requested, [24], "A failed configuration must not spin or retry by itself.")
        manager.preferredFrameRate = 60
        await fulfillment(of: [recovered], timeout: 3)
        probe.finishNext()
        await manager.frameRateUpdates.remove(generation)?.value
        XCTAssertEqual(failures, 1)
    }

    @MainActor
    func testLiveRateChangesReachExistingAndNewConsumersWithoutChangingMembership() async {
        let manager = ScreenCaptureManager(), generation = UUID()
        manager.preferredFrameRate = 30
        let fanout = SharedCaptureOutput(frameRate: 30)
        let one = RateAwareCaptureOutput(), two = RateAwareCaptureOutput(), three = RateAwareCaptureOutput()
        let firstID = UUID(), secondID = UUID(), thirdID = UUID()
        fanout.add(firstID, output: one); fanout.add(secondID, output: two)
        manager.frameRateUpdates.add(generation, initialFrameRate: 30,
            updateConsumers: { fanout.setFrameRate($0) }, applyConfiguration: { _ in XCTFail("Capture has not started.") },
            failure: { _ in XCTFail("Capture has not started.") })
        manager.preferredFrameRate = 24
        XCTAssertEqual(fanout.consumerCount, 2)
        XCTAssertEqual(one.rates, [30, 24]); XCTAssertEqual(two.rates, [30, 24])
        fanout.remove(firstID)
        manager.preferredFrameRate = 60
        fanout.add(thirdID, output: three)
        XCTAssertEqual(fanout.consumerCount, 2)
        XCTAssertEqual(one.rates, [30, 24])
        XCTAssertEqual(two.rates, [30, 24, 60]); XCTAssertEqual(three.rates, [60])
        manager.frameRateUpdates.removeAll()
        manager.preferredFrameRate = 30
        XCTAssertEqual(two.rates, [30, 24, 60], "Stopped configuration lanes cannot publish late gate updates.")
        XCTAssertEqual(fanout.consumerCount, 2, "Frame-rate teardown does not own consumer membership.")
        fanout.removeAll()
    }

    @MainActor
    func testStopAllCapturesDeactivatesIdlePickerAndPreservesActiveSelectionOrPendingRequest() async throws {
        let picker = PipelineTestPickerDriver()
        let manager = ScreenCaptureManager(pickerDriver: picker, resolvePickedWindows: { _ in [] })
        let sampleWindow = ScreenCaptureManager.CapturedWindow(
            id: 951,
            windowID: 951,
            title: "Sample",
            appName: "TestApp",
            appBundleIdentifier: nil,
            frame: CGRect(x: 0, y: 0, width: 640, height: 360)
        )

        // While a picked window is still tracked, stopAllCaptures must not deactivate the picker.
        manager.windows = [sampleWindow]
        await manager.stopAllCaptures()
        XCTAssertEqual(picker.deactivations, 0, "stopAllCaptures must not deactivate while a picked window remains.")

        // While a picker presentation is pending, stopAllCaptures must not deactivate the picker.
        manager.windows = []
        XCTAssertTrue(manager.presentWindowPicker(workspaceID: UUID()))
        await manager.stopAllCaptures()
        XCTAssertEqual(picker.deactivations, 0, "stopAllCaptures must not deactivate while a picker request is pending.")

        // Cancel the pending picker request cleanly so the manager becomes fully idle.
        let cancelled = expectation(description: "Pending picker request cancelled")
        picker.didRemove = { cancelled.fulfill() }
        try XCTUnwrap(picker.observer).contentSharingPicker(.shared, didCancelFor: nil)
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertNil(manager.pendingPickerRequest)

        let deactivationsBefore = picker.deactivations
        await manager.stopAllCaptures()
        XCTAssertEqual(
            picker.deactivations,
            deactivationsBefore + 1,
            "stopAllCaptures() must run idle teardown including deactivatePickerIfIdle() when no windows, streams, or picker requests remain."
        )
    }

    @MainActor
    func testFrameRateUpdateDuplicateDidStartAndRepeatedFailureDoNotDuplicateWork() async {
        let manager = ScreenCaptureManager(), generation = UUID()
        manager.preferredFrameRate = 30
        let attempted = expectation(description: "First rate update entered async configuration")
        let failed = expectation(description: "Failed rate update reported once")
        let probe = CaptureConfigurationProbe { rate in
            XCTAssertEqual(rate, 24)
            attempted.fulfill()
        }
        var failures = 0
        manager.frameRateUpdates.add(
            generation,
            initialFrameRate: 30,
            updateConsumers: { _ in },
            applyConfiguration: { try await probe.apply($0) },
            failure: { _ in failures += 1; failed.fulfill() }
        )
        defer { manager.frameRateUpdates.removeAll() }

        manager.preferredFrameRate = 24
        manager.frameRateUpdates.didStart(generation)
        manager.frameRateUpdates.didStart(generation)
        await fulfillment(of: [attempted], timeout: 3)
        XCTAssertEqual(probe.maximumPending, 1)
        XCTAssertEqual(probe.requested, [24])

        probe.finishNext(error: CaptureConfigurationProbe.Failure.rejected)
        await fulfillment(of: [failed], timeout: 3)

        // Repeating the same failed selection or redundant didStart must not re-run or re-report.
        manager.frameRateUpdates.didStart(generation)
        manager.preferredFrameRate = 24
        for _ in 0..<3 { await Task.yield() }
        XCTAssertEqual(probe.requested, [24])
        XCTAssertEqual(failures, 1)
        await manager.frameRateUpdates.remove(generation)?.value
    }

    @MainActor
    func testStreamDidStopWithErrorClearsFanoutAndRunsIdleTeardown() async throws {
        let picker = PipelineTestPickerDriver()
        let fakeStream = FakeWindowCaptureStream()
        let windowID: CGWindowID = 961
        let sampleWindow = ScreenCaptureManager.CapturedWindow(
            id: windowID,
            windowID: windowID,
            title: "Stopped Window",
            appName: "TestApp",
            appBundleIdentifier: nil,
            frame: CGRect(x: 0, y: 0, width: 640, height: 360)
        )
        let manager = ScreenCaptureManager(
            pickerDriver: picker,
            resolvePickedWindows: { _ in [sampleWindow] },
            streamFactory: { _, _, _ in fakeStream }
        )
        let picked = expectation(description: "Window picked")
        picker.didRemove = { picked.fulfill() }
        XCTAssertTrue(manager.presentWindowPicker(workspaceID: UUID()))
        try XCTUnwrap(picker.observer).contentSharingPicker(.shared, didUpdateWith: SCContentFilter(), for: nil)
        await fulfillment(of: [picked], timeout: 2)

        let consumer = RateAwareCaptureOutput()
        _ = try await manager.startCapture(windowID: windowID, ownerID: UUID(), outputHandler: consumer)
        let fanout = try XCTUnwrap(fakeStream.capturedFanout)
        XCTAssertEqual(fanout.consumerCount, 1)
        XCTAssertTrue(manager.hasAvailabilityMonitorForTests)

        let deactivationsBefore = picker.deactivations
        manager.simulateStreamStoppedWithErrorForTests(
            fakeStream,
            error: NSError(domain: "WindowCapturePipelineTests", code: 12)
        )

        XCTAssertTrue(fanout.isEmpty, "didStopWithError must clear all fanout consumers via fanout.removeAll().")
        XCTAssertFalse(manager.hasPickedWindow(windowID))
        XCTAssertFalse(manager.hasAvailabilityMonitorForTests, "didStopWithError must stop availability monitor when idle.")
        XCTAssertEqual(
            picker.deactivations,
            deactivationsBefore + 1,
            "didStopWithError must deactivate the picker when idle."
        )
    }

    @MainActor
    func testStartCaptureFailureClearsFanoutAndRunsIdleTeardown() async throws {
        let picker = PipelineTestPickerDriver()
        let startEntered = expectation(description: "startCapture entered stream startup")
        let fakeStream = FakeWindowCaptureStream(suspendStart: true, onStartEntered: { startEntered.fulfill() })
        let windowID: CGWindowID = 962
        let sampleWindow = ScreenCaptureManager.CapturedWindow(
            id: windowID,
            windowID: windowID,
            title: "Failing Window",
            appName: "TestApp",
            appBundleIdentifier: nil,
            frame: CGRect(x: 0, y: 0, width: 640, height: 360)
        )
        let manager = ScreenCaptureManager(
            pickerDriver: picker,
            resolvePickedWindows: { _ in [sampleWindow] },
            streamFactory: { _, _, _ in fakeStream }
        )
        let picked = expectation(description: "Window picked")
        picker.didRemove = { picked.fulfill() }
        XCTAssertTrue(manager.presentWindowPicker(workspaceID: UUID()))
        try XCTUnwrap(picker.observer).contentSharingPicker(.shared, didUpdateWith: SCContentFilter(), for: nil)
        await fulfillment(of: [picked], timeout: 2)
        XCTAssertTrue(manager.hasAvailabilityMonitorForTests)

        let consumer = RateAwareCaptureOutput()
        let startTask = Task {
            try await manager.startCapture(windowID: windowID, ownerID: UUID(), outputHandler: consumer)
        }
        await fulfillment(of: [startEntered], timeout: 2)

        // Release the picked window while startCapture is in flight, then fail startup.
        manager.windows = []
        let deactivationsBefore = picker.deactivations
        fakeStream.resumeStart(error: NSError(domain: "WindowCapturePipelineTests", code: 13))

        do {
            _ = try await startTask.value
            XCTFail("Expected startCapture to propagate stream startup failure.")
        } catch {
            // Expected failure
        }

        XCTAssertTrue(try XCTUnwrap(fakeStream.capturedFanout).isEmpty, "startCapture failure must clear fanout consumers.")
        XCTAssertEqual(manager.activeConsumerCountForTests(windowID: windowID), 0)
        XCTAssertFalse(manager.hasAvailabilityMonitorForTests, "startCapture failure must stop availability monitor when idle.")
        XCTAssertEqual(
            picker.deactivations,
            deactivationsBefore + 1,
            "startCapture failure must deactivate the picker when idle."
        )
    }

    @MainActor
    func testStartCaptureFailureWithPendingUnusedSelectionReleaseDrainsWindowsAndDeactivatesPicker() async throws {
        let picker = PipelineTestPickerDriver()
        let startEntered = expectation(description: "startCapture entered stream startup")
        let fakeStream = FakeWindowCaptureStream(suspendStart: true, onStartEntered: { startEntered.fulfill() })
        let windowID: CGWindowID = 965
        let sampleWindow = ScreenCaptureManager.CapturedWindow(
            id: windowID,
            windowID: windowID,
            title: "Pending Release Failing Window",
            appName: "TestApp",
            appBundleIdentifier: nil,
            frame: CGRect(x: 0, y: 0, width: 640, height: 360)
        )
        let manager = ScreenCaptureManager(
            pickerDriver: picker,
            resolvePickedWindows: { _ in [sampleWindow] },
            streamFactory: { _, _, _ in fakeStream }
        )
        let picked = expectation(description: "Window picked")
        picker.didRemove = { picked.fulfill() }
        XCTAssertTrue(manager.presentWindowPicker(workspaceID: UUID()))
        try XCTUnwrap(picker.observer).contentSharingPicker(.shared, didUpdateWith: SCContentFilter(), for: nil)
        await fulfillment(of: [picked], timeout: 2)
        XCTAssertTrue(manager.hasPickedWindow(windowID))
        XCTAssertTrue(manager.hasAvailabilityMonitorForTests)

        let ownerTask = Task {
            try await manager.startCapture(windowID: windowID, ownerID: UUID(), outputHandler: RateAwareCaptureOutput())
        }
        await fulfillment(of: [startEntered], timeout: 2)

        // Queue a pending unused-window release while the consumer is still attached to the starting stream.
        manager.releaseUnusedWindowSelection(isRetained: { _ in false })
        XCTAssertTrue(manager.hasPickedWindow(windowID), "Pending release must wait while the starting stream holds a consumer.")

        let deactivationsBefore = picker.deactivations
        fakeStream.resumeStart(error: NSError(domain: "WindowCapturePipelineTests", code: 15))

        do {
            _ = try await ownerTask.value
            XCTFail("Expected startCapture to propagate stream startup failure.")
        } catch {
            // Expected failure
        }

        XCTAssertFalse(manager.hasPickedWindow(windowID), "Failed startCapture must drain pending unused-window release.")
        XCTAssertTrue(manager.windows.isEmpty)
        XCTAssertEqual(manager.activeConsumerCountForTests(windowID: windowID), 0)
        XCTAssertFalse(manager.hasAvailabilityMonitorForTests, "Draining pending release on failed start must stop availability monitor.")
        XCTAssertGreaterThanOrEqual(
            picker.deactivations,
            deactivationsBefore + 1,
            "Draining pending release on failed start must deactivate the idle picker."
        )
    }

    @MainActor
    func testStopAllCapturesWithPendingUnusedSelectionReleaseDrainsWindowsAndDeactivatesPicker() async throws {
        let picker = PipelineTestPickerDriver()
        let fakeStream = FakeWindowCaptureStream()
        let windowID: CGWindowID = 966
        let sampleWindow = ScreenCaptureManager.CapturedWindow(
            id: windowID,
            windowID: windowID,
            title: "StopAll Pending Release Window",
            appName: "TestApp",
            appBundleIdentifier: nil,
            frame: CGRect(x: 0, y: 0, width: 640, height: 360)
        )
        let manager = ScreenCaptureManager(
            pickerDriver: picker,
            resolvePickedWindows: { _ in [sampleWindow] },
            streamFactory: { _, _, _ in fakeStream }
        )
        let picked = expectation(description: "Window picked")
        picker.didRemove = { picked.fulfill() }
        XCTAssertTrue(manager.presentWindowPicker(workspaceID: UUID()))
        try XCTUnwrap(picker.observer).contentSharingPicker(.shared, didUpdateWith: SCContentFilter(), for: nil)
        await fulfillment(of: [picked], timeout: 2)

        _ = try await manager.startCapture(windowID: windowID, ownerID: UUID(), outputHandler: RateAwareCaptureOutput())
        manager.releaseUnusedWindowSelection(isRetained: { _ in false })
        XCTAssertTrue(manager.hasPickedWindow(windowID), "Pending release must wait while an active stream consumer exists.")

        let deactivationsBefore = picker.deactivations
        await manager.stopAllCaptures()

        XCTAssertFalse(manager.hasPickedWindow(windowID), "stopAllCaptures must drain pending unused-window releases.")
        XCTAssertTrue(manager.windows.isEmpty)
        XCTAssertFalse(manager.hasAvailabilityMonitorForTests)
        XCTAssertGreaterThanOrEqual(picker.deactivations, deactivationsBefore + 1)
    }

    @MainActor
    func testCaptureSlideControllerSupersededFailureDoesNotClearNewerActiveCaptureFrame() async throws {
        let firstStartEntered = expectation(description: "First capture start entered")
        let secondStartEntered = expectation(description: "Replacement capture start entered")
        var firstContinuation: CheckedContinuation<Void, Error>?
        var clearCount = 0

        let backend = WindowCaptureSlideBackend(
            startCapture: { windowID, _, _ in
                if windowID == 711 {
                    try await withCheckedThrowingContinuation { continuation in
                        firstContinuation = continuation
                        firstStartEntered.fulfill()
                    }
                } else {
                    secondStartEntered.fulfill()
                }
            },
            stopCapture: { _, _ in }
        )
        let controller = WindowCaptureSlideController(
            outputHandler: RateAwareCaptureOutput(),
            backend: backend,
            onClearFrame: { clearCount += 1 }
        )

        let firstTask = Task {
            await controller.runCaptureTask(for: 711)
        }
        await fulfillment(of: [firstStartEntered], timeout: 2)

        let secondTask = Task {
            await controller.runCaptureTask(for: 712)
        }
        await fulfillment(of: [secondStartEntered], timeout: 2)
        while case .starting = controller.captureState {
            await Task.yield()
        }
        guard case .active(windowID: 712, let activeOwnerID) = controller.captureState else {
            secondTask.cancel()
            firstContinuation?.resume(throwing: CancellationError())
            await firstTask.value
            await secondTask.value
            return XCTFail("Expected replacement capture to be active.")
        }

        let clearsBeforeSupersededFailure = clearCount
        firstContinuation?.resume(throwing: ScreenCaptureError.windowNotFound)
        await firstTask.value

        XCTAssertEqual(
            clearCount,
            clearsBeforeSupersededFailure,
            "A superseded failed startCapture must not invoke onClearFrame() for the newer active capture."
        )
        XCTAssertEqual(controller.captureState, .active(windowID: 712, ownerID: activeOwnerID))

        secondTask.cancel()
        await secondTask.value
    }

    @MainActor
    func testStopCaptureRunsIdleTeardownIncludingPickerDeactivation() async throws {
        let picker = PipelineTestPickerDriver()
        let fakeStream = FakeWindowCaptureStream()
        let windowID: CGWindowID = 963
        let sampleWindow = ScreenCaptureManager.CapturedWindow(
            id: windowID,
            windowID: windowID,
            title: "Stop Capture Window",
            appName: "TestApp",
            appBundleIdentifier: nil,
            frame: CGRect(x: 0, y: 0, width: 640, height: 360)
        )
        let manager = ScreenCaptureManager(
            pickerDriver: picker,
            resolvePickedWindows: { _ in [sampleWindow] },
            streamFactory: { _, _, _ in fakeStream }
        )
        let picked = expectation(description: "Window picked")
        picker.didRemove = { picked.fulfill() }
        XCTAssertTrue(manager.presentWindowPicker(workspaceID: UUID()))
        try XCTUnwrap(picker.observer).contentSharingPicker(.shared, didUpdateWith: SCContentFilter(), for: nil)
        await fulfillment(of: [picked], timeout: 2)

        let ownerID = UUID()
        _ = try await manager.startCapture(windowID: windowID, ownerID: ownerID, outputHandler: RateAwareCaptureOutput())
        XCTAssertTrue(manager.hasAvailabilityMonitorForTests)

        manager.windows = []
        let deactivationsBefore = picker.deactivations
        try await manager.stopCapture(windowID: windowID, ownerID: ownerID)

        XCTAssertEqual(fakeStream.stopCallCount, 1)
        XCTAssertTrue(try XCTUnwrap(fakeStream.capturedFanout).isEmpty)
        XCTAssertFalse(manager.hasAvailabilityMonitorForTests, "stopCapture must stop availability monitor when idle.")
        XCTAssertEqual(
            picker.deactivations,
            deactivationsBefore + 1,
            "stopCapture must deactivate the picker when idle."
        )
    }

    @MainActor
    func testCaptureSlideControllerCancellationDuringStartTearsDownConsumerWithoutError() async {
        let startEntered = expectation(description: "Backend startCapture entered")
        var startContinuation: CheckedContinuation<Void, Error>?
        var startedOwners: [(CGWindowID, UUID)] = []
        var stoppedOwners: [(CGWindowID, UUID)] = []
        var clearCount = 0

        let backend = WindowCaptureSlideBackend(
            startCapture: { windowID, ownerID, _ in
                startedOwners.append((windowID, ownerID))
                try await withCheckedThrowingContinuation { continuation in
                    startContinuation = continuation
                    startEntered.fulfill()
                }
            },
            stopCapture: { windowID, ownerID in
                stoppedOwners.append((windowID, ownerID))
            }
        )
        let controller = WindowCaptureSlideController(
            outputHandler: RateAwareCaptureOutput(),
            backend: backend,
            onClearFrame: { clearCount += 1 }
        )

        let task = Task {
            await controller.runCaptureTask(for: 701)
        }
        await fulfillment(of: [startEntered], timeout: 2)
        XCTAssertEqual(startedOwners.count, 1)

        // Cancel the task while startCapture is in flight, then let startCapture return normally.
        task.cancel()
        startContinuation?.resume()
        await task.value

        XCTAssertEqual(controller.captureState, .idle, "Post-start cancellation must return to .idle without surfacing an error.")
        XCTAssertNil(controller.captureState.errorMessage)
        XCTAssertEqual(stoppedOwners.count, 1, "Cancelling during startCapture must tear down the registered consumer instead of orphaning it.")
        XCTAssertEqual(stoppedOwners.first?.0, startedOwners.first?.0)
        XCTAssertEqual(stoppedOwners.first?.1, startedOwners.first?.1)
        XCTAssertGreaterThanOrEqual(clearCount, 1)
    }

    @MainActor
    func testCaptureSlideControllerIgnoresCancellationErrorAndExitsImmediatelyOnFailure() async {
        var stopCount = 0
        var clearCount = 0

        // 1. CancellationError thrown by startCapture is ignored (never shown as Capture Error) and exits immediately.
        let cancelledController = WindowCaptureSlideController(
            outputHandler: RateAwareCaptureOutput(),
            backend: WindowCaptureSlideBackend(
                startCapture: { _, _, _ in throw CancellationError() },
                stopCapture: { _, _ in stopCount += 1 }
            ),
            onClearFrame: { clearCount += 1 }
        )
        await cancelledController.runCaptureTask(for: 702)
        XCTAssertEqual(cancelledController.captureState, .idle, "CancellationError must not surface as a user-visible failure.")
        XCTAssertNil(cancelledController.captureState.errorMessage)
        XCTAssertEqual(stopCount, 1)
        XCTAssertGreaterThanOrEqual(clearCount, 1)

        // 2. Real startCapture failure records .failed and exits immediately without spinning the 1s keepalive loop.
        var failedStops = 0
        let failedController = WindowCaptureSlideController(
            outputHandler: RateAwareCaptureOutput(),
            backend: WindowCaptureSlideBackend(
                startCapture: { _, _, _ in throw ScreenCaptureError.windowNotFound },
                stopCapture: { _, _ in failedStops += 1 }
            )
        )
        let finished = expectation(description: "Failed capture task returns immediately without keepalive loop")
        let failedTask = Task {
            await failedController.runCaptureTask(for: 703)
            finished.fulfill()
        }
        // Must complete immediately without waiting for task cancellation or a 1s keepalive tick.
        await fulfillment(of: [finished], timeout: 0.5)
        await failedTask.value
        XCTAssertEqual(
            failedController.captureState,
            .failed(ScreenCaptureError.windowNotFound.localizedDescription)
        )
        XCTAssertEqual(failedStops, 0)
    }

    @MainActor
    func testStopCaptureThrowingStreamErrorStillRunsIdleTeardown() async throws {
        let picker = PipelineTestPickerDriver()
        let stopFailure = NSError(domain: "WindowCapturePipelineTests", code: 14)
        let fakeStream = FakeWindowCaptureStream(stopError: stopFailure)
        let windowID: CGWindowID = 964
        let sampleWindow = ScreenCaptureManager.CapturedWindow(
            id: windowID,
            windowID: windowID,
            title: "Already Closed Window",
            appName: "TestApp",
            appBundleIdentifier: nil,
            frame: CGRect(x: 0, y: 0, width: 640, height: 360)
        )
        let manager = ScreenCaptureManager(
            pickerDriver: picker,
            resolvePickedWindows: { _ in [sampleWindow] },
            streamFactory: { _, _, _ in fakeStream }
        )
        let picked = expectation(description: "Window picked")
        picker.didRemove = { picked.fulfill() }
        XCTAssertTrue(manager.presentWindowPicker(workspaceID: UUID()))
        try XCTUnwrap(picker.observer).contentSharingPicker(.shared, didUpdateWith: SCContentFilter(), for: nil)
        await fulfillment(of: [picked], timeout: 2)

        let ownerID = UUID()
        _ = try await manager.startCapture(windowID: windowID, ownerID: ownerID, outputHandler: RateAwareCaptureOutput())
        XCTAssertTrue(manager.hasAvailabilityMonitorForTests)

        manager.windows = []
        let deactivationsBefore = picker.deactivations
        do {
            try await manager.stopCapture(windowID: windowID, ownerID: ownerID)
            XCTFail("Expected stopCapture to propagate stream stop error.")
        } catch {
            // Expected error from stream.stopCapture()
        }

        XCTAssertEqual(fakeStream.stopCallCount, 1)
        XCTAssertTrue(try XCTUnwrap(fakeStream.capturedFanout).isEmpty)
        XCTAssertFalse(
            manager.hasAvailabilityMonitorForTests,
            "stopCapture throwing a stream error must still stop the availability monitor when idle."
        )
        XCTAssertEqual(
            picker.deactivations,
            deactivationsBefore + 1,
            "stopCapture throwing a stream error must still deactivate the picker when idle."
        )
    }

    @MainActor
    func testCaptureSlideControllerDroppingExternalReferenceBeforeCancelStillStopsAndDeallocates() async throws {
        let started = expectation(description: "Capture entered active state")
        var stopCount = 0
        var stopSawCancelledTask = false
        var controller: WindowCaptureSlideController? = WindowCaptureSlideController(
            outputHandler: RateAwareCaptureOutput(),
            backend: WindowCaptureSlideBackend(
                startCapture: { _, _, _ in
                    started.fulfill()
                },
                stopCapture: { _, _ in
                    stopSawCancelledTask = Task.isCancelled
                    stopCount += 1
                }
            )
        )
        weak var weakController = controller
        var task: Task<Void, Never>? = Task { [controller] in
            await controller?.runCaptureTask(for: 704)
        }
        await fulfillment(of: [started], timeout: 2)
        // Wait until switchCapture finishes transitioning .starting -> .active before dropping external ref.
        while case .starting = controller?.captureState {
            await Task.yield()
        }
        guard case .active(windowID: 704, _) = try XCTUnwrap(controller?.captureState) else {
            return XCTFail("Expected controller to be active before view destruction.")
        }

        // Simulate SwiftUI destroying WindowCaptureSlideView: drop the external @StateObject reference and cancel the task.
        controller = nil
        task?.cancel()
        await task?.value
        task = nil

        XCTAssertEqual(stopCount, 1, "Cancelling after dropping the external controller reference must still invoke stopCapture once.")
        XCTAssertFalse(stopSawCancelledTask, "stopCapture teardown must run in an uncancelled task.")
        XCTAssertNil(weakController, "Controller must deallocate cleanly after teardown completes.")
    }

    func testValidTimestampGateAcceptsFirstFrameAndDropsFramesInsideInterval() {
        var gate = WindowCaptureFrameGate(frameRate: 30)

        XCTAssertTrue(
            gate.shouldAcceptFrame(
                at: .zero,
                fallbackUptimeNanoseconds: 0
            )
        )
        XCTAssertFalse(
            gate.shouldAcceptFrame(
                at: CMTime(value: 1, timescale: 60),
                fallbackUptimeNanoseconds: 0
            )
        )
        XCTAssertTrue(
            gate.shouldAcceptFrame(
                at: CMTime(value: 1, timescale: 30),
                fallbackUptimeNanoseconds: 0
            )
        )
    }

    func testFrameRateUpdateChangesIntervalAndResetsPriorState() {
        var gate = WindowCaptureFrameGate(frameRate: 30)

        XCTAssertTrue(
            gate.shouldAcceptFrame(
                at: .zero,
                fallbackUptimeNanoseconds: 0
            )
        )
        XCTAssertFalse(
            gate.shouldAcceptFrame(
                at: CMTime(value: 1, timescale: 60),
                fallbackUptimeNanoseconds: 0
            )
        )

        gate.updateFrameRate(60)

        XCTAssertTrue(
            gate.shouldAcceptFrame(
                at: CMTime(value: 1, timescale: 60),
                fallbackUptimeNanoseconds: 0
            )
        )
        XCTAssertFalse(
            gate.shouldAcceptFrame(
                at: CMTime(value: 1, timescale: 120),
                fallbackUptimeNanoseconds: 0
            )
        )
    }

    func testInvalidTimestampGateUsesFallbackUptime() {
        var gate = WindowCaptureFrameGate(frameRate: 60)

        XCTAssertTrue(
            gate.shouldAcceptFrame(
                at: .invalid,
                fallbackUptimeNanoseconds: 1_000
            )
        )
        XCTAssertFalse(
            gate.shouldAcceptFrame(
                at: .invalid,
                fallbackUptimeNanoseconds: 10_001_000
            )
        )
        XCTAssertTrue(
            gate.shouldAcceptFrame(
                at: .invalid,
                fallbackUptimeNanoseconds: 17_001_000
            )
        )
    }

    func testCommitGenerationRejectsStaleCommitsAfterAdvance() {
        var generation = WindowCaptureCommitGeneration()
        let staleGeneration = generation.current

        XCTAssertTrue(generation.allowsCommit(staleGeneration))

        generation.advance()

        XCTAssertFalse(generation.allowsCommit(staleGeneration))
        XCTAssertTrue(generation.allowsCommit(generation.current))
    }

    func testCompleteFrameUsesOriginalCaptureSurface() throws {
        let buffer = try makePixelBuffer()
        let sample = try makeSampleBuffer(pixelBuffer: buffer)
        let originalSurface = try XCTUnwrap(CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue())
        let frame = try XCTUnwrap(WindowCaptureFrame(sampleBuffer: sample))

        XCTAssertEqual(frame.surface.surfaceID, IOSurfaceGetID(originalSurface))
        XCTAssertEqual(frame.surface.width, CVPixelBufferGetWidth(buffer))
        XCTAssertEqual(frame.surface.height, CVPixelBufferGetHeight(buffer))
    }

    func testIncompleteAndUnclassifiedFramesAreIgnored() throws {
        let buffer = try makePixelBuffer()
        let statuses: [SCFrameStatus?] = [.idle, .blank, .suspended, .started, .stopped, nil]

        for status in statuses {
            let sample = try makeSampleBuffer(pixelBuffer: buffer, status: status)
            XCTAssertNil(WindowCaptureFrame(sampleBuffer: sample), "Status: \(String(describing: status))")
        }
    }

    func testInvalidSampleBufferIsIgnored() throws {
        let sample = try makeSampleBuffer(pixelBuffer: makePixelBuffer())
        CMSampleBufferInvalidate(sample)

        XCTAssertNil(WindowCaptureFrame(sampleBuffer: sample))
    }

    func testFrameWithoutSurfaceIsIgnored() throws {
        let buffer = try makePixelBuffer(surfaceBacked: false)
        XCTAssertNil(CVPixelBufferGetIOSurface(buffer))
        let sample = try makeSampleBuffer(pixelBuffer: buffer)

        XCTAssertNil(WindowCaptureFrame(sampleBuffer: sample))
    }

    @MainActor
    func testQueuedAndDisplayedFrameKeepPooledBufferAliveUntilCleared() throws {
        var pool: CVPixelBufferPool?
        XCTAssertEqual(
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, pixelBufferAttributes as CFDictionary, &pool),
            kCVReturnSuccess
        )
        let capturePool = try XCTUnwrap(pool)
        let allocationLimit = [kCVPixelBufferPoolAllocationThresholdKey: 1] as CFDictionary

        var frame: WindowCaptureFrame? = try autoreleasepool {
            var buffer: CVPixelBuffer?
            XCTAssertEqual(
                CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
                    kCFAllocatorDefault, capturePool, allocationLimit, &buffer
                ),
                kCVReturnSuccess
            )
            let sample = try makeSampleBuffer(pixelBuffer: XCTUnwrap(buffer))
            return try XCTUnwrap(WindowCaptureFrame(sampleBuffer: sample))
        }
        XCTAssertNotNil(frame)

        var nextBuffer: CVPixelBuffer?
        withExtendedLifetime(frame) {
            XCTAssertEqual(
                CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
                    kCFAllocatorDefault, capturePool, allocationLimit, &nextBuffer
                ),
                kCVReturnWouldExceedAllocationThreshold
            )
        }

        let view = WindowCaptureLayerHostView(frame: .zero)
        view.displayFrame(try XCTUnwrap(frame))
        frame = nil
        XCTAssertEqual(
            CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
                kCFAllocatorDefault, capturePool, allocationLimit, &nextBuffer
            ),
            kCVReturnWouldExceedAllocationThreshold
        )

        view.clearFrame()
        XCTAssertEqual(
            CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
                kCFAllocatorDefault, capturePool, allocationLimit, &nextBuffer
            ),
            kCVReturnSuccess
        )
    }

    @MainActor
    func testLayerDisplaysSurfaceAndClearsIt() throws {
        let sample = try makeSampleBuffer(pixelBuffer: makePixelBuffer())
        let frame = try XCTUnwrap(WindowCaptureFrame(sampleBuffer: sample))
        let view = WindowCaptureLayerHostView(frame: .zero)

        view.displayFrame(frame)

        let displayedSurface = try XCTUnwrap(view.layer?.contents as? IOSurface)
        XCTAssertEqual(displayedSurface.surfaceID, frame.surface.surfaceID)
        XCTAssertEqual(view.layer?.contentsGravity, .resizeAspect)
        XCTAssertTrue(view.layer?.animationKeys()?.isEmpty ?? true)

        view.clearFrame()
        XCTAssertNil(view.layer?.contents)
    }

    private var pixelBufferAttributes: [CFString: Any] {
        [
            kCVPixelBufferWidthKey: 16,
            kCVPixelBufferHeightKey: 8,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
    }

    private func makePixelBuffer(surfaceBacked: Bool = true) throws -> CVPixelBuffer {
        var attributes = pixelBufferAttributes
        if !surfaceBacked {
            attributes.removeValue(forKey: kCVPixelBufferIOSurfacePropertiesKey)
        }
        var buffer: CVPixelBuffer?
        XCTAssertEqual(
            CVPixelBufferCreate(
                kCFAllocatorDefault, 16, 8, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer
            ),
            kCVReturnSuccess
        )
        return try XCTUnwrap(buffer)
    }

    private func makeSampleBuffer(
        pixelBuffer: CVPixelBuffer,
        status: SCFrameStatus? = .complete
    ) throws -> CMSampleBuffer {
        var format: CMVideoFormatDescription?
        XCTAssertEqual(
            CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &format
            ),
            noErr
        )
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 60),
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        XCTAssertEqual(
            CMSampleBufferCreateReadyWithImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescription: try XCTUnwrap(format),
                sampleTiming: &timing,
                sampleBufferOut: &sample
            ),
            noErr
        )
        let sampleBuffer = try XCTUnwrap(sample)
        if let status {
            let attachments = try XCTUnwrap(
                CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true)
            ) as NSArray
            let frameInfo = try XCTUnwrap(attachments.firstObject as? NSMutableDictionary)
            frameInfo[SCStreamFrameInfo.status.rawValue] = status.rawValue
        }
        return sampleBuffer
    }
}

@MainActor
private final class CaptureConfigurationProbe {
    enum Failure: Error { case rejected }
    private let onRequest: (Int) -> Void
    private var pending: [CheckedContinuation<Void, Error>] = []
    private(set) var requested: [Int] = []
    private(set) var maximumPending = 0

    init(onRequest: @escaping (Int) -> Void) { self.onRequest = onRequest }

    func apply(_ frameRate: Int) async throws {
        requested.append(frameRate)
        try await withCheckedThrowingContinuation { continuation in
            pending.append(continuation)
            maximumPending = max(maximumPending, pending.count)
            onRequest(frameRate)
        }
    }

    func finishNext(error: Error? = nil) {
        guard !pending.isEmpty else { XCTFail("No configuration is pending"); return }
        let continuation = pending.removeFirst()
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }
}

nonisolated private final class RateAwareCaptureOutput: NSObject, SCStreamOutput, WindowCaptureFrameRateConsumer, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int] = []
    var rates: [Int] { lock.withLock { values } }
    func setFrameRate(_ frameRate: Int) { lock.withLock { values.append(frameRate) } }
}

@MainActor
private final class PipelineTestPickerDriver: WindowCapturePickerPresenting {
    private(set) var observer: (any SCContentSharingPickerObserver)?
    private(set) var presentations = 0
    private(set) var deactivations = 0
    var didRemove: (() -> Void)?

    func present(observer: any SCContentSharingPickerObserver) {
        XCTAssertNil(self.observer, "Only one picker presentation can be registered at a time.")
        self.observer = observer
        presentations += 1
    }

    func remove(observer: any SCContentSharingPickerObserver) {
        XCTAssertTrue(self.observer as AnyObject? === observer as AnyObject)
        self.observer = nil
        didRemove?()
    }

    func deactivate() {
        deactivations += 1
    }
}

@MainActor
private final class FakeWindowCaptureStream: WindowCaptureStreamHandle {
    var scStream: SCStream? { nil }
    private let suspendStart: Bool
    private let stopError: Error?
    private let onStartEntered: (@MainActor () -> Void)?
    private var startContinuation: CheckedContinuation<Void, Error>?
    private(set) var capturedFanout: SharedCaptureOutput?
    private(set) var stopCallCount = 0

    init(suspendStart: Bool = false, stopError: Error? = nil, onStartEntered: (@MainActor () -> Void)? = nil) {
        self.suspendStart = suspendStart
        self.stopError = stopError
        self.onStartEntered = onStartEntered
    }

    func addOutput(_ output: SharedCaptureOutput, sampleHandlerQueue: DispatchQueue) throws {
        capturedFanout = output
    }

    func startCapture() async throws {
        if suspendStart {
            try await withCheckedThrowingContinuation { continuation in
                startContinuation = continuation
                onStartEntered?()
            }
        } else {
            onStartEntered?()
        }
    }

    func resumeStart(error: Error? = nil) {
        guard let continuation = startContinuation else {
            XCTFail("No startCapture call is suspended")
            return
        }
        startContinuation = nil
        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }

    func stopCapture() async throws {
        stopCallCount += 1
        if let stopError {
            throw stopError
        }
    }

    func updateFrameRate(_ frameRate: Int) async throws {}
}
