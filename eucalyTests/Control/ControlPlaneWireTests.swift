import AppKit
import Combine
import XCTest
@testable import eucaly

@MainActor
final class ControlPlaneWireTests: XCTestCase {
    private func makeFixture() -> (OutputProfileStore, OutputCoordinator, WorkspaceControlPlane, ControlPlaneWireAdapter) {
        let store = OutputProfileStore(defaults: nil)
        let displays = ProjectionDisplayManager(displays: { [] })
        let outputs = OutputCoordinator(
            profiles: store,
            displays: displays,
            retainsPreparedSessions: true,
            driverFactory: { FakeOutputDriver() }
        )
        let controlPlane = outputs.makeControlPlane()
        let adapter = ControlPlaneWireAdapter(controlPlane: controlPlane, appVersion: "1.2.3")
        return (store, outputs, controlPlane, adapter)
    }

    func testAll39CanonicalCommandsRoundTripThroughControlCommandAndJSON() throws {
        let ws = OutputWorkspaceRecord.primaryID
        let ws2 = UUID()
        let dest = UUID()
        let entry = UUID()

        let commands: [ControlPlaneCanonicalCommand] = [
            .show(workspaceId: ws),
            .startNetworkOutput(destinationId: dest),
            .stop(workspaceId: ws),
            .stopAllOutputs,
            .hide(workspaceId: ws),
            .clear(workspaceId: ws),
            .toggleSlides(workspaceId: ws),
            .nextSlide(workspaceId: ws),
            .previousSlide(workspaceId: ws),
            .selectSlide(workspaceId: ws, index: 2),
            .loadPreview(workspaceId: ws),
            .previewPlaylistEntry(workspaceId: ws, entryId: entry),
            .selectPreviewSlide(workspaceId: ws, index: 1),
            .toggleVideoPlayback(workspaceId: ws),
            .playVideo(workspaceId: ws),
            .pauseVideo(workspaceId: ws),
            .seekVideo(workspaceId: ws, seconds: 12.5),
            .setVideoMuted(workspaceId: ws, muted: true),
            .setVideoLooping(workspaceId: ws, looping: false),
            .setVideoFillMode(workspaceId: ws, fill: true),
            .toggleBackgroundVisual(workspaceId: ws),
            .setBackgroundVisualVisible(workspaceId: ws, visible: true),
            .clearBackgroundVisual(workspaceId: ws),
            .toggleBackgroundAudio(workspaceId: ws),
            .playBackgroundAudio(workspaceId: ws),
            .pauseBackgroundAudio(workspaceId: ws),
            .stopBackgroundAudio(workspaceId: ws),
            .setBackgroundAudioLooping(workspaceId: ws, looping: true),
            .seekBackgroundAudio(workspaceId: ws, seconds: 30),
            .setBackgroundAudioVolume(workspaceId: ws, volume: 0.75),
            .clearBackgroundAudio(workspaceId: ws),
            .clearAllLayers(workspaceId: ws),
            .setMonitorAudioLocally(workspaceId: ws, enabled: false),
            .setGlobalBackgroundAudioDestination(destinationId: nil),
            .openNativeOutput(destinationId: dest),
            .openConfidence(destinationId: dest),
            .closeOutput(destinationId: dest),
            .moveOutput(destinationId: dest, toWorkspaceId: ws2),
            .dismissIssue(workspaceId: ws),
        ]
        XCTAssertEqual(commands.count, 39)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for cmd in commands {
            let controlCmd = ControlPlaneWireAdapter.toControlCommand(cmd)
            let domainCmd = controlCmd.workspaceCommand
            let roundTrippedControl = WorkspaceCommand.ControlCommand(domainCmd)
            let roundTrippedCanonical = ControlPlaneWireAdapter.fromControlCommand(roundTrippedControl)
            XCTAssertEqual(roundTrippedCanonical, cmd)

            let data = try encoder.encode(cmd)
            let decoded = try decoder.decode(ControlPlaneCanonicalCommand.self, from: data)
            XCTAssertEqual(decoded, cmd)
        }

        // Verify outbound setGlobalBackgroundAudioDestination(nil) explicitly emits "destinationId": null
        let nilDestData = try encoder.encode(ControlPlaneCanonicalCommand.setGlobalBackgroundAudioDestination(destinationId: nil))
        let jsonString = try XCTUnwrap(String(data: nilDestData, encoding: .utf8))
        XCTAssertTrue(jsonString.contains("\"destinationId\":null"))
    }

    func testAll21RejectionsRoundTripAndRejectUnknownKeys() throws {
        let dest = UUID()
        let rejections: [ControlPlaneWireRejection] = [
            .unknownCommand(action: "bogus"),
            .invalidArgument(message: "bad"),
            .unknownWorkspace(workspaceTarget: "primary"),
            .unknownDestination(destinationId: dest),
            .appearanceEditRejected(message: "locked"),
            .operationFailed(message: "failed"),
            .idempotencyKeyConflict,
            .recoveryModeActive,
            .emptyCurrent,
            .notPresenting,
            .notVideoSlide,
            .noBackgroundVisual,
            .noBackgroundAudio,
            .noRunningOutputs,
            .destinationTypeMismatch,
            .destinationDisabled,
            .destinationStopping,
            .controlsClosed,
            .editorPreviewOutOfSync,
            .editorHasUnsavedChanges,
            .previewUnavailable,
        ]
        XCTAssertEqual(rejections.count, 21)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for rej in rejections {
            let data = try encoder.encode(rej)
            let decoded = try decoder.decode(ControlPlaneWireRejection.self, from: data)
            XCTAssertEqual(decoded, rej)
        }

        // Unknown extra key must fail decoding
        let extraKeyJSON = Data(#"{"code":"empty_current","extra":123}"#.utf8)
        XCTAssertThrowsError(try decoder.decode(ControlPlaneWireRejection.self, from: extraKeyJSON))

        // Unknown tag must fail decoding
        let unknownTagJSON = Data(#"{"code":"not_a_real_code"}"#.utf8)
        XCTAssertThrowsError(try decoder.decode(ControlPlaneWireRejection.self, from: unknownTagJSON))
    }

    func testCommandParserHandlesEmptyBodyConflictsAndSugar() {
        // Empty POST body for zero-arg action route
        let emptyResult = ControlPlaneCommandParser.parseHTTPBody(
            Data(),
            route: .init(action: "toggleVideoMute", workspace: "primary")
        )
        XCTAssertEqual(
            emptyResult,
            .success(.init(request: .sugar(.toggleVideoMute(workspace: .primary)), idempotencyKey: nil))
        )

        // Conflicting URL workspace vs body workspace -> invalid_argument
        let conflictBody = Data(#"{"workspace":"slot:2"}"#.utf8)
        let conflictResult = ControlPlaneCommandParser.parseHTTPBody(
            conflictBody,
            route: .init(action: "show", workspace: "primary")
        )
        if case .failure(.invalidArgument) = conflictResult {
            // expected
        } else {
            XCTFail("Expected invalid_argument on conflicting workspace, got \(conflictResult)")
        }

        // Conflicting Idempotency-Key header vs JSON idempotencyKey -> invalid_argument
        let idemConflict = ControlPlaneCommandParser.parseHTTPBody(
            Data(#"{"action":"stopAllOutputs","idempotencyKey":"body-key"}"#.utf8),
            route: .init(headerIdempotencyKey: "header-key")
        )
        if case .failure(.invalidArgument) = idemConflict {
            // expected
        } else {
            XCTFail("Expected invalid_argument on conflicting idempotencyKey, got \(idemConflict)")
        }

        // Unknown action -> unknown_command
        let unknown = ControlPlaneCommandParser.parseHTTPBody(Data(#"{"action":"doMagic"}"#.utf8))
        XCTAssertEqual(unknown, .failure(.unknownCommand(action: "doMagic")))
    }

    func testAdapterPassiveInvariantNextSlideTitleAndDeckFingerprint() {
        let (_, outputs, _, adapter) = makeFixture()
        defer { outputs.stop() }

        // Passive query never prepares a PresentationSession
        let initial = adapter.currentSnapshot()
        XCTAssertNil(outputs.preparedSession(workspace: OutputWorkspaceRecord.primaryID))
        XCTAssertEqual(initial.revision, 1)
        XCTAssertEqual(initial.workspaces.count, 1)
        XCTAssertFalse(initial.workspaces[0].capabilities.canDismissIssue)

        let slidesBefore = adapter.workspaceSlides(target: .primary)
        XCTAssertNil(outputs.preparedSession(workspace: OutputWorkspaceRecord.primaryID))
        if case .success(let payload) = slidesBefore {
            XCTAssertTrue(payload.current.isEmpty)
            XCTAssertTrue(payload.preview.isEmpty)
        } else {
            XCTFail("Expected slides payload")
        }

        // Load a 2-slide deck into Current
        let session = outputs.session(workspace: OutputWorkspaceRecord.primaryID)
        let s1 = Slide(id: UUID(), index: 1, content: .lyrics([SlideLine(kind: .verse, languageTag: "", text: "Line 1")]), label: "Verse 1")
        let s2 = Slide(id: UUID(), index: 2, content: .lyrics([SlideLine(kind: .chorus, languageTag: "", text: "Line 2")]), label: "Chorus")
        session.setSlides([s1, s2])
        session.currentSlideID = s1.id

        let snap1 = adapter.currentSnapshot()
        XCTAssertEqual(snap1.revision, 2)
        XCTAssertEqual(snap1.workspaces[0].currentDeck.currentSlideTitle, "Verse 1")
        XCTAssertEqual(snap1.workspaces[0].currentDeck.nextSlideTitle, "Chorus")
        let fp1 = snap1.workspaces[0].currentDeck.deckFingerprint
        XCTAssertNotNil(fp1)

        // Move to last slide -> nextSlideTitle must be nil (never clamped)
        session.currentSlideID = s2.id
        let snap2 = adapter.currentSnapshot()
        XCTAssertEqual(snap2.revision, 3)
        XCTAssertEqual(snap2.workspaces[0].currentDeck.currentSlideTitle, "Chorus")
        XCTAssertNil(snap2.workspaces[0].currentDeck.nextSlideTitle)

        // Same-count deck swap with different title bumps deckFingerprint and revision
        let s1b = Slide(id: s1.id, index: 1, content: .lyrics([SlideLine(kind: .verse, languageTag: "", text: "Line 1")]), label: "Verse 1 Edited")
        session.setSlides([s1b, s2])
        let snap3 = adapter.currentSnapshot()
        XCTAssertEqual(snap3.revision, 4)
        XCTAssertNotEqual(snap3.workspaces[0].currentDeck.deckFingerprint, fp1)
    }

    func testNonRewindingIdempotentReplayAndNoOpRevisionRule() {
        let (_, outputs, _, adapter) = makeFixture()
        defer { outputs.stop() }

        let baseline = adapter.currentSnapshot()
        let baselineRev = baseline.revision

        // No-op command: monitorAudioLocally is already true -> revision stays unchanged
        let noop = adapter.execute(
            .setMonitorAudioLocally(workspace: .primary, enabled: true),
            idempotencyScope: .unauthenticatedLocalhost,
            idempotencyKey: nil
        )
        guard case .success(let noopOut) = noop else {
            return XCTFail("Expected no-op to succeed")
        }
        XCTAssertEqual(noopOut.revision, baselineRev)

        // Real state change with idempotencyKey
        let toggle1 = adapter.execute(
            .setMonitorAudioLocally(workspace: .primary, enabled: false),
            idempotencyScope: .unauthenticatedLocalhost,
            idempotencyKey: "req-1"
        )
        guard case .success(let out1) = toggle1 else {
            return XCTFail("Expected first command to succeed")
        }
        XCTAssertEqual(out1.revision, baselineRev + 1)
        XCTAssertFalse(out1.replayed)
        XCTAssertFalse(out1.snapshot.workspaces[0].monitorAudioLocally)

        // Subsequent state change advances revision
        let toggle2 = adapter.execute(
            .setMonitorAudioLocally(workspace: .primary, enabled: true),
            idempotencyScope: .unauthenticatedLocalhost,
            idempotencyKey: nil
        )
        guard case .success(let out2) = toggle2 else {
            return XCTFail("Expected second command to succeed")
        }
        XCTAssertEqual(out2.revision, baselineRev + 2)
        XCTAssertTrue(out2.snapshot.workspaces[0].monitorAudioLocally)

        // Replaying req-1 returns cached resolvedCommand paired with CURRENT snapshot & CURRENT revision (never rewinding!)
        let replay = adapter.execute(
            .setMonitorAudioLocally(workspace: .primary, enabled: false),
            idempotencyScope: .unauthenticatedLocalhost,
            idempotencyKey: "req-1"
        )
        guard case .success(let replayOut) = replay else {
            return XCTFail("Expected replay to succeed")
        }
        XCTAssertTrue(replayOut.replayed)
        XCTAssertEqual(replayOut.resolvedCommand, out1.resolvedCommand)
        XCTAssertEqual(replayOut.revision, out2.revision)
        XCTAssertTrue(replayOut.snapshot.workspaces[0].monitorAudioLocally)

        // Same key + different request -> idempotency_key_conflict
        let conflict = adapter.execute(
            .setMonitorAudioLocally(workspace: .primary, enabled: true),
            idempotencyScope: .unauthenticatedLocalhost,
            idempotencyKey: "req-1"
        )
        XCTAssertEqual(conflict, .failure(.idempotencyKeyConflict))
    }

    func testIdempotencyTTLSurvivesClientTimeoutAndWireStreamEmitsAfterExecute() async throws {
        let store = OutputProfileStore(defaults: nil)
        let outputs = OutputCoordinator(
            profiles: store,
            displays: ProjectionDisplayManager(displays: { [] }),
            retainsPreparedSessions: true,
            driverFactory: { FakeOutputDriver() }
        )
        defer { outputs.stop() }

        var fakeNow: TimeInterval = 100.0
        let adapter = ControlPlaneWireAdapter(
            controlPlane: outputs.makeControlPlane(),
            nowProvider: { fakeNow }
        )

        // Start wireSnapshotStream and consume the initial snapshot
        var iterator = adapter.wireSnapshotStream().makeAsyncIterator()
        let initial = await iterator.next()
        let initialRev = try XCTUnwrap(initial?.revision)
        XCTAssertTrue(try XCTUnwrap(initial?.workspaces.first?.monitorAudioLocally))

        // Execute a state-mutating command (which eagerly calls currentSnapshot() before the stream wakes up)
        let execResult = adapter.execute(
            .setMonitorAudioLocally(workspace: .primary, enabled: false),
            idempotencyScope: .unauthenticatedLocalhost,
            idempotencyKey: "toggle-key-1"
        )
        guard case .success(let output) = execResult else {
            return XCTFail("Expected command to succeed")
        }
        XCTAssertEqual(output.revision, initialRev + 1)

        // Stream must still yield the new revision despite currentSnapshot() running first
        let updated = await iterator.next()
        XCTAssertEqual(updated?.revision, output.revision)
        XCTAssertFalse(try XCTUnwrap(updated?.workspaces.first?.monitorAudioLocally))

        // Retry at +12s (past the 10s client timeout) must still replay from idempotency cache
        fakeNow = 112.0
        let replay = adapter.execute(
            .setMonitorAudioLocally(workspace: .primary, enabled: false),
            idempotencyScope: .unauthenticatedLocalhost,
            idempotencyKey: "toggle-key-1"
        )
        guard case .success(let replayOut) = replay else {
            return XCTFail("Expected replay at +12s to succeed")
        }
        XCTAssertTrue(replayOut.replayed)

        // Past the 30s TTL, the key expires and executes fresh
        fakeNow = 131.0
        let expired = adapter.execute(
            .setMonitorAudioLocally(workspace: .primary, enabled: false),
            idempotencyScope: .unauthenticatedLocalhost,
            idempotencyKey: "toggle-key-1"
        )
        guard case .success(let expiredOut) = expired else {
            return XCTFail("Expected post-TTL execution to succeed")
        }
        XCTAssertFalse(expiredOut.replayed)
    }

    func testEditorDirtyEdgeSignalAndIMECallback() {
        let editor = LyricsEditorSession()
        var dirtyEmissions: [Bool] = []
        let cancellable = editor.$hasUnsavedChanges.dropFirst().sink { dirtyEmissions.append($0) }
        defer { cancellable.cancel() }

        let fileURL = URL(fileURLWithPath: "/tmp/test-song.txt")
        editor.beginEditing(text: "Hello", sourceURL: fileURL)
        XCTAssertFalse(editor.hasUnsavedChanges)

        // Multiple keystrokes only flip clean -> dirty once
        editor.draft = "Hello 1"
        editor.draft = "Hello 12"
        editor.draft = "Hello 123"
        XCTAssertEqual(dirtyEmissions, [true])

        // Reverting back to savedText flips dirty -> clean
        editor.draft = "Hello"
        XCTAssertEqual(dirtyEmissions, [true, false])

        // IME marked text edge callback on PlainTextEditorFocusController
        let focus = PlainTextEditorFocusController()
        var markedEvents: [Bool] = []
        focus.onMarkedTextStateChanged = { markedEvents.append($0) }
        let textView = LyricsTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        focus.attach(textView)
        textView.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.unmarkText()
        XCTAssertEqual(markedEvents, [true, false])
    }
}
