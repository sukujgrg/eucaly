import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import XCTest
@testable import eucaly

@MainActor
final class WorkspaceControlPlaneTests: XCTestCase {
    func testSlideMediaKindClassifiesAllFiveMediaKinds() {
        let lyrics = Slide(index: 0, content: .lyrics([SlideLine(kind: .verse, languageTag: "", text: "Grace")]),
                           label: "Verse")
        let video = Slide(index: 1, content: .video(URL(fileURLWithPath: "/tmp/video.mov")), label: "Video")
        let pdf = Slide(index: 2, content: .pdf(url: URL(fileURLWithPath: "/tmp/doc.pdf"), pageIndex: 0), label: "PDF")
        let image = Slide(index: 3, content: .image(URL(fileURLWithPath: "/tmp/img.png")), label: "Image")
        let window = Slide(index: 4, content: .capturedWindow(99), label: "Window")

        XCTAssertEqual(lyrics.mediaKind, .lyrics)
        XCTAssertEqual(video.mediaKind, .video)
        XCTAssertEqual(pdf.mediaKind, .pdf)
        XCTAssertEqual(image.mediaKind, .image)
        XCTAssertEqual(window.mediaKind, .capturedWindow)
    }

    func testDiscreteSnapshotCodableRoundTripAndZeroProgressFlood() async throws {
        let f = try Fixture(); defer { f.tearDown() }
        let plane = f.outputs.makeControlPlane()
        let session = f.outputs.session(workspace: f.homeID)
        session.setSlides(LyricsParser.parseDocument("Verse\nDiscrete tally fixture").slides)
        XCTAssertTrue(plane.execute(.show(workspaceID: f.homeID)).isExecuted)

        let initial = plane.snapshot()
        let encoded = try JSONEncoder().encode(initial)
        let decoded = try JSONDecoder().decode(ControlPlaneSnapshot.self, from: encoded)
        XCTAssertEqual(decoded, initial)

        let command = WorkspaceCommand.selectSlide(workspaceID: f.homeID, index: 0)
        let decodedCommand = try JSONDecoder().decode(WorkspaceCommand.self, from: try JSONEncoder().encode(command))
        XCTAssertEqual(decodedCommand, command)

        let result = plane.execute(.hide(workspaceID: f.homeID))
        let decodedResult = try JSONDecoder().decode(WorkspaceCommandResult.self, from: try JSONEncoder().encode(result))
        XCTAssertEqual(decodedResult, result)
        XCTAssertTrue(result.isExecuted)

        // Drain prior command notifications before subscribing so initial state is settled.
        await drainMainQueue()

        // Discrete snapshotStream() must NOT flood when 4 Hz playback time ticks change.
        var snapshots: [ControlPlaneSnapshot] = []
        let stream = plane.snapshotStream()
        let reader = Task { @MainActor in
            for await snap in stream {
                snapshots.append(snap)
            }
        }
        defer { reader.cancel() }

        await waitUntil { !snapshots.isEmpty }
        let countAfterInitial = snapshots.count
        XCTAssertEqual(countAfterInitial, 1)

        // Simulate 4 Hz video & background audio currentTime ticks without discrete state changes.
        session.playbackProgress.updateVideo(currentTime: 0.25, duration: 12.0)
        session.playbackProgress.updateVideo(currentTime: 0.50, duration: 12.0)
        session.playbackProgress.updateVideo(currentTime: 1.75, duration: 12.0)
        session.playbackProgress.updateBackgroundAudio(currentTime: 0.5, duration: 60.0)
        session.playbackProgress.updateBackgroundAudio(currentTime: 1.5, duration: 60.0)
        await drainMainQueue()
        await Task.yield()
        XCTAssertEqual(snapshots.count, countAfterInitial, "Discrete tally stream must not emit on ticking playback time.")

        // Discrete state change (mute) MUST emit a new snapshot.
        session.videoMuted = true
        await waitUntil { snapshots.count > countAfterInitial }
        XCTAssertEqual(snapshots.count, countAfterInitial + 1)
        XCTAssertEqual(snapshots.last?.workspaces.first?.video.isMuted, true)
    }

    func testSnapshotStreamObservesLateAttachedSessionAndStoppedDiscreteMutations() async throws {
        let f = try Fixture(); defer { f.tearDown() }
        let plane = f.outputs.makeControlPlane()
        XCTAssertNil(f.outputs.preparedSession(workspace: f.unopenedID))

        var snapshots: [ControlPlaneSnapshot] = []
        let stream = plane.snapshotStream()
        let reader = Task { @MainActor in
            for await snap in stream {
                snapshots.append(snap)
            }
        }
        defer { reader.cancel() }

        await waitUntil { !snapshots.isEmpty }
        XCTAssertEqual(
            snapshots.last?.workspaces.first(where: { $0.workspaceID == f.unopenedID })?.currentDeck.isPrepared,
            false
        )

        // Attach a session to the previously unopened workspace after snapshotStream() started.
        let lateSession = f.outputs.session(workspace: f.unopenedID)
        await waitUntil {
            snapshots.last?.workspaces.first(where: { $0.workspaceID == f.unopenedID })?.currentDeck.isPrepared == true
        }
        let afterAttach = try XCTUnwrap(snapshots.last?.workspaces.first(where: { $0.workspaceID == f.unopenedID }))
        XCTAssertTrue(afterAttach.currentDeck.isPrepared, "snapshotStream() must observe late session attachment.")

        // Stopped discrete mutations on the late-attached session must also emit on snapshotStream().
        lateSession.setSlides(LyricsParser.parseDocument("Verse\nOne\n\nChorus\nTwo").slides)
        await waitUntil {
            snapshots.last?.workspaces.first(where: { $0.workspaceID == f.unopenedID })?.currentDeck.slideCount == 2
        }
        XCTAssertEqual(
            snapshots.last?.workspaces.first(where: { $0.workspaceID == f.unopenedID })?.currentDeck.slideCount,
            2
        )

        lateSession.videoMuted = true
        await waitUntil {
            snapshots.last?.workspaces.first(where: { $0.workspaceID == f.unopenedID })?.video.isMuted == true
        }
        XCTAssertEqual(
            snapshots.last?.workspaces.first(where: { $0.workspaceID == f.unopenedID })?.video.isMuted,
            true
        )

        f.outputs.program(f.unopenedID).flow.setPreviewSlides(LyricsParser.parseDocument("Verse\nLate Preview").slides)
        await waitUntil {
            snapshots.last?.workspaces.first(where: { $0.workspaceID == f.unopenedID })?.preview.slideCount == 1
        }
        XCTAssertEqual(
            snapshots.last?.workspaces.first(where: { $0.workspaceID == f.unopenedID })?.preview.slideCount,
            1
        )
    }

    func testSnapshotStreamEmitsNonFocusedUnopenedWorkspaceIssueAndDismissal() async throws {
        let f = try Fixture(); defer { f.tearDown() }
        let plane = f.outputs.makeControlPlane()
        let home = f.outputs.session(workspace: f.homeID)
        f.outputs.focusWorkspace(home)
        XCTAssertEqual(f.outputs.focusedWorkspaceID, f.homeID)
        XCTAssertNil(f.outputs.preparedSession(workspace: f.unopenedID))

        var snapshots: [ControlPlaneSnapshot] = []
        let stream = plane.snapshotStream()
        let reader = Task { @MainActor in
            for await snap in stream {
                snapshots.append(snap)
            }
        }
        defer { reader.cancel() }

        await waitUntil { !snapshots.isEmpty }
        XCTAssertNil(snapshots.last?.workspaces.first(where: { $0.workspaceID == f.unopenedID })?.issue)

        // Setting an issue on a non-focused unopened workspace must emit on snapshotStream() without opening it.
        f.outputs.reportFileActionIssue("Unopened workspace file error", workspace: f.unopenedID)
        await waitUntil {
            snapshots.last?.workspaces.first(where: { $0.workspaceID == f.unopenedID })?.issue == "Unopened workspace file error"
        }
        XCTAssertEqual(
            snapshots.last?.workspaces.first(where: { $0.workspaceID == f.unopenedID })?.issue,
            "Unopened workspace file error"
        )
        XCTAssertNil(f.outputs.preparedSession(workspace: f.unopenedID))

        // Dismissing that issue must also emit on snapshotStream().
        XCTAssertTrue(plane.execute(.dismissIssue(workspaceID: f.unopenedID)).isExecuted)
        await waitUntil {
            snapshots.last?.workspaces.first(where: { $0.workspaceID == f.unopenedID })?.issue == nil
        }
        XCTAssertNil(snapshots.last?.workspaces.first(where: { $0.workspaceID == f.unopenedID })?.issue)
        XCTAssertNil(f.outputs.preparedSession(workspace: f.unopenedID))
    }

    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline {
            await drainMainQueue()
            await Task.yield()
        }
    }

    func testPassiveSnapshotAndPlaybackProgressNeverInstantiateSessionOrOpenConfidenceStandby() async throws {
        let confidenceMonitor = ProjectionMonitor(
            id: 2,
            identity: UUID().uuidString,
            name: "Stage",
            frame: CGRect(x: 1920, y: 0, width: 1920, height: 1080)
        )
        let f = try Fixture(extraMonitors: [confidenceMonitor], configureStore: { store, _, unopenedID in
            let confidence = OutputDestinationConfiguration(
                name: "Confidence",
                profileID: OutputProfile.confidenceID,
                monitor: confidenceMonitor.target,
                workspaceID: unopenedID
            )
            store.edit { $0.destinations.append(confidence) }
        })
        defer { f.tearDown() }
        let confidence = try XCTUnwrap(f.store.document.destinations.first { $0.workspaceID == f.unopenedID && $0.profileID == OutputProfile.confidenceID })

        let plane = f.outputs.makeControlPlane()

        XCTAssertNil(f.outputs.preparedSession(workspace: f.unopenedID))
        XCTAssertFalse(f.outputs.isOpen(confidence.id), "Persisted unopened Confidence destination must stay closed before workspace activation.")
        let snapshot = plane.snapshot()
        let unopened = try XCTUnwrap(snapshot.workspaces.first { $0.workspaceID == f.unopenedID })
        XCTAssertFalse(unopened.currentDeck.isPrepared)
        XCTAssertEqual(unopened.programPhase, .stopped)

        let progress = try XCTUnwrap(plane.playbackProgress(workspace: f.unopenedID))
        XCTAssertEqual(progress.videoCurrentSeconds, 0)
        XCTAssertEqual(progress.backgroundAudioCurrentSeconds, 0)

        let stream = plane.snapshotStream()
        let streamTask = Task { @MainActor in
            for await _ in stream { break }
        }
        await streamTask.value

        let progressStream = plane.playbackProgressStream(workspace: f.unopenedID, interval: .milliseconds(5))
        let progressTask = Task { @MainActor in
            for await _ in progressStream { break }
        }
        await progressTask.value

        XCTAssertEqual(plane.preflight(.show(workspaceID: f.unopenedID)), .emptyCurrent)
        XCTAssertEqual(plane.preflight(.nextSlide(workspaceID: f.unopenedID)), .emptyCurrent)
        await drainMainQueue()

        XCTAssertNil(f.outputs.preparedSession(workspace: f.unopenedID), "Passive inspection must never instantiate a PresentationSession.")
        XCTAssertFalse(f.outputs.isOpen(confidence.id), "Passive inspection must never open Confidence standby.")
    }

    func testNeverOpenedWorkspaceRejectsRemoteSlideAndPlaybackCommandsWithoutOpeningControls() throws {
        let f = try Fixture(); defer { f.tearDown() }
        let plane = f.outputs.makeControlPlane()

        let commands: [WorkspaceCommand] = [
            .show(workspaceID: f.unopenedID),
            .toggleSlides(workspaceID: f.unopenedID),
            .hide(workspaceID: f.unopenedID),
            .clear(workspaceID: f.unopenedID),
            .nextSlide(workspaceID: f.unopenedID),
            .previousSlide(workspaceID: f.unopenedID),
            .selectSlide(workspaceID: f.unopenedID, index: 0),
            .toggleVideoPlayback(workspaceID: f.unopenedID),
            .playVideo(workspaceID: f.unopenedID),
            .pauseVideo(workspaceID: f.unopenedID),
            .seekVideo(workspaceID: f.unopenedID, seconds: 1),
            .setVideoMuted(workspaceID: f.unopenedID, muted: true),
            .toggleBackgroundVisual(workspaceID: f.unopenedID),
            .playBackgroundAudio(workspaceID: f.unopenedID),
            .clearAllLayers(workspaceID: f.unopenedID)
        ]

        for command in commands {
            XCTAssertEqual(plane.preflight(command), .emptyCurrent, "Expected .emptyCurrent for \(command)")
            XCTAssertEqual(plane.execute(command), .rejected(.emptyCurrent), "Expected rejection for \(command)")
        }
        XCTAssertNil(f.outputs.preparedSession(workspace: f.unopenedID))
        XCTAssertFalse(f.outputs.isRunning)
    }

    func testPlaybackProgressQueryAndOptInStreamEmitIntegerSecondUpdates() async throws {
        let f = try Fixture(); defer { f.tearDown() }
        let plane = f.outputs.makeControlPlane()
        let session = f.outputs.session(workspace: f.homeID)
        session.playbackProgress.updateVideo(currentTime: 1.2, duration: 10.9)
        session.playbackProgress.updateBackgroundAudio(currentTime: 3.8, duration: 45.4)

        let progress = try XCTUnwrap(plane.playbackProgress(workspace: f.homeID))
        XCTAssertEqual(progress, WorkspacePlaybackProgress(
            workspaceID: f.homeID,
            videoCurrentSeconds: 1,
            videoDurationSeconds: 10,
            backgroundAudioCurrentSeconds: 3,
            backgroundAudioDurationSeconds: 45
        ))
        XCTAssertNil(plane.playbackProgress(workspace: UUID()))

        let encoded = try JSONEncoder().encode(progress)
        XCTAssertEqual(try JSONDecoder().decode(WorkspacePlaybackProgress.self, from: encoded), progress)

        let stream = plane.playbackProgressStream(workspace: f.homeID, interval: .milliseconds(5))
        var received: [WorkspacePlaybackProgress] = []
        for await item in stream {
            received.append(item)
            if received.count == 1 {
                // Fractional change inside the same integer second should not emit; crossing to 2s emits.
                session.playbackProgress.updateVideo(currentTime: 1.9, duration: 10.9)
                session.playbackProgress.updateVideo(currentTime: 2.1, duration: 10.9)
            } else {
                break
            }
        }
        XCTAssertEqual(received.map(\.videoCurrentSeconds), [1, 2])
    }

    func testShowStartStopHideClearRemainStrictlyDistinctAndValidated() throws {
        let f = try Fixture(); defer { f.tearDown() }
        let plane = f.outputs.makeControlPlane()
        let session = f.outputs.session(workspace: f.homeID)
        session.setSlides(LyricsParser.parseDocument("Verse\nOne\n\nChorus\nTwo").slides)

        let unknown = UUID()
        XCTAssertEqual(plane.preflight(.show(workspaceID: unknown)), .unknownWorkspace(unknown))
        XCTAssertEqual(plane.preflight(.stop(workspaceID: unknown)), .unknownWorkspace(unknown))
        XCTAssertEqual(plane.preflight(.dismissIssue(workspaceID: unknown)), .unknownWorkspace(unknown))
        XCTAssertEqual(plane.preflight(.startNetworkOutput(destinationID: unknown)), .unknownDestination(unknown))
        XCTAssertEqual(plane.preflight(.openNativeOutput(destinationID: unknown)), .unknownDestination(unknown))
        XCTAssertEqual(plane.preflight(.openConfidence(destinationID: unknown)), .unknownDestination(unknown))
        XCTAssertEqual(plane.preflight(.stopAllOutputs), .noRunningOutputs)
        XCTAssertEqual(plane.preflight(.hide(workspaceID: f.homeID)), .notPresenting)

        // Destination type mismatches
        XCTAssertEqual(plane.preflight(.startNetworkOutput(destinationID: f.houseID)), .destinationTypeMismatch)
        XCTAssertEqual(plane.preflight(.openNativeOutput(destinationID: f.ndiID)), .destinationTypeMismatch)
        XCTAssertEqual(plane.preflight(.openConfidence(destinationID: f.houseID)), .destinationTypeMismatch)
        XCTAssertEqual(plane.preflight(.setGlobalBackgroundAudioDestination(destinationID: f.houseID)), .destinationTypeMismatch)

        // Disabled & stopping checks
        XCTAssertNil(f.store.setEnabled(false, for: f.ndiID))
        XCTAssertEqual(plane.preflight(.startNetworkOutput(destinationID: f.ndiID)), .destinationDisabled)
        XCTAssertNil(f.store.setEnabled(true, for: f.ndiID))

        f.network.stoppingIDs.insert(f.ndiID)
        XCTAssertEqual(plane.preflight(.startNetworkOutput(destinationID: f.ndiID)), .destinationStopping)
        f.network.stoppingIDs.remove(f.ndiID)

        // Start network output only opens NDI (not native house monitor).
        XCTAssertTrue(plane.execute(.startNetworkOutput(destinationID: f.ndiID)).isExecuted)
        XCTAssertTrue(f.outputs.isOpen(f.ndiID))
        XCTAssertFalse(f.outputs.isOpen(f.houseID))

        // Show opens remaining assigned destinations and presents Live.
        let shown = plane.execute(.show(workspaceID: f.homeID))
        XCTAssertTrue(shown.isExecuted)
        XCTAssertTrue(f.outputs.isOpen(f.houseID))
        XCTAssertEqual(plane.workspaceSnapshot(workspace: f.homeID)?.programPhase, .presenting(.live))

        // Hide keeps Current & outputs open, transitioning to .hidden.
        XCTAssertTrue(plane.execute(.hide(workspaceID: f.homeID)).isExecuted)
        XCTAssertEqual(plane.workspaceSnapshot(workspace: f.homeID)?.programPhase, .presenting(.hidden))
        XCTAssertFalse(session.isEmpty)

        // Clear removes foreground while keeping outputs open and reporting .cleared.
        XCTAssertTrue(plane.execute(.clear(workspaceID: f.homeID)).isExecuted)
        XCTAssertEqual(plane.workspaceSnapshot(workspace: f.homeID)?.programPhase, .presenting(.cleared(slidesVisible: false)))
        XCTAssertTrue(session.isEmpty)
        XCTAssertTrue(f.outputs.isOpen(f.houseID))

        // Stop closes workspace outputs without affecting other workspaces.
        XCTAssertTrue(plane.execute(.stop(workspaceID: f.homeID)).isExecuted)
        XCTAssertEqual(plane.workspaceSnapshot(workspace: f.homeID)?.programPhase, .stopped)
        XCTAssertFalse(f.outputs.isRunning)

        // Open native output opens standby without starting a program.
        XCTAssertTrue(plane.execute(.openNativeOutput(destinationID: f.houseID)).isExecuted)
        XCTAssertTrue(f.outputs.isOpen(f.houseID))
        XCTAssertEqual(plane.workspaceSnapshot(workspace: f.homeID)?.programPhase, .standby)

        // Global stopAllOutputs closes everything.
        XCTAssertTrue(plane.execute(.stopAllOutputs).isExecuted)
        XCTAssertFalse(f.outputs.isRunning)

        // Audio routing & moveOutput
        XCTAssertTrue(plane.execute(.setMonitorAudioLocally(workspaceID: f.homeID, enabled: false)).isExecuted)
        XCTAssertFalse(f.outputs.monitorAudioLocally(workspace: f.homeID))
        XCTAssertTrue(plane.execute(.setGlobalBackgroundAudioDestination(destinationID: f.ndiID)).isExecuted)
        XCTAssertEqual(f.store.document.backgroundAudioDestinationID, f.ndiID)
        XCTAssertTrue(plane.execute(.moveOutput(destinationID: f.ndiID, toWorkspaceID: f.unopenedID)).isExecuted)
        XCTAssertEqual(f.outputs.destination(f.ndiID)?.workspaceID, f.unopenedID)
        XCTAssertTrue(plane.execute(.dismissIssue(workspaceID: f.homeID)).isExecuted)
    }

    func testSynchronousNavigationClockCancelsQueuedSwiftUIMoves() async throws {
        let f = try Fixture(); defer { f.tearDown() }
        let plane = f.outputs.makeControlPlane()
        let session = f.outputs.session(workspace: f.homeID)
        let slides = LyricsParser.parseDocument("One\n\nTwo\n\nThree\n\nFour").slides
        session.setSlides(slides)
        XCTAssertTrue(plane.execute(.show(workspaceID: f.homeID)).isExecuted)
        await drainMainQueue()

        XCTAssertEqual(plane.preflight(.selectSlide(workspaceID: f.homeID, index: -1)), .invalidArgument("Slide index -1 is out of range 0..<4."))
        XCTAssertEqual(plane.preflight(.selectSlide(workspaceID: f.homeID, index: 4)), .invalidArgument("Slide index 4 is out of range 0..<4."))

        // Queue SwiftUI navigation moves, then invoke synchronous control-plane selectSlide before main drains.
        session.moveSelection(1)
        session.moveSelection(1)
        let clockBefore = session.outputActionClock.current

        let result = plane.execute(.selectSlide(workspaceID: f.homeID, index: 3))
        XCTAssertTrue(result.isExecuted)
        XCTAssertGreaterThan(session.outputActionClock.current, clockBefore)
        XCTAssertEqual(session.currentSlideID, slides[3].id)

        // Drain queued SwiftUI moves; they must be cancelled and must not overwrite index 3.
        await drainMainQueue()
        XCTAssertEqual(session.currentSlideID, slides[3].id)
        XCTAssertEqual(f.outputs.snapshot(for: f.houseID).current.components.first?.text, "Four")

        // previousSlide & nextSlide work synchronously too.
        XCTAssertTrue(plane.execute(.previousSlide(workspaceID: f.homeID)).isExecuted)
        XCTAssertEqual(session.currentSlideID, slides[2].id)
        XCTAssertTrue(plane.execute(.nextSlide(workspaceID: f.homeID)).isExecuted)
        XCTAssertEqual(session.currentSlideID, slides[3].id)
    }

    func testLoadPreviewToCurrentFollowsOptionAContract() async throws {
        let f = try Fixture(); defer { f.tearDown() }
        var controlsState = WorkspaceControlsPreviewState.closed
        let plane = f.outputs.makeControlPlane(
            controlsPreviewState: { _ in controlsState },
            requireSecurityScopeForFilePreview: true
        )
        let flow = f.outputs.program(f.homeID).flow
        XCTAssertEqual(plane.preflight(.loadPreviewToCurrent(workspaceID: f.homeID)), .previewUnavailable)

        // Canonical WorkspaceControlsPreviewState.isEditorPreviewSource classification rules.
        let songURL = URL(fileURLWithPath: "/tmp/cp-song.txt").standardizedFileURL
        let otherTxtURL = URL(fileURLWithPath: "/tmp/cp-other.txt").standardizedFileURL
        let otherPDFURL = URL(fileURLWithPath: "/tmp/cp-other.pdf").standardizedFileURL
        XCTAssertTrue(WorkspaceControlsPreviewState.isEditorPreviewSource(
            isEditingLyrics: true, editingFileURL: songURL, previewSource: .lyrics
        ))
        XCTAssertTrue(WorkspaceControlsPreviewState.isEditorPreviewSource(
            isEditingLyrics: false, editingFileURL: nil, previewSource: .lyrics
        ))
        XCTAssertTrue(WorkspaceControlsPreviewState.isEditorPreviewSource(
            isEditingLyrics: true, editingFileURL: songURL, previewSource: .files([songURL])
        ))
        XCTAssertTrue(WorkspaceControlsPreviewState.isEditorPreviewSource(
            isEditingLyrics: true, editingFileURL: nil, previewSource: PresentationFlowController.PreviewSource.none
        ))
        XCTAssertFalse(WorkspaceControlsPreviewState.isEditorPreviewSource(
            isEditingLyrics: true, editingFileURL: songURL, previewSource: .files([otherPDFURL])
        ))
        XCTAssertFalse(WorkspaceControlsPreviewState.isEditorPreviewSource(
            isEditingLyrics: true, editingFileURL: songURL, previewSource: .files([otherTxtURL])
        ))
        XCTAssertFalse(WorkspaceControlsPreviewState.isEditorPreviewSource(
            isEditingLyrics: true, editingFileURL: songURL, previewSource: .window(1)
        ))
        XCTAssertFalse(WorkspaceControlsPreviewState.isEditorPreviewSource(
            isEditingLyrics: true, editingFileURL: nil, previewSource: .files([otherPDFURL])
        ))
        XCTAssertFalse(WorkspaceControlsPreviewState.isEditorPreviewSource(
            isEditingLyrics: true, editingFileURL: nil, previewSource: .files([otherTxtURL])
        ))
        XCTAssertFalse(WorkspaceControlsPreviewState.isEditorPreviewSource(
            isEditingLyrics: true, editingFileURL: nil, previewSource: .window(1)
        ))
        XCTAssertFalse(WorkspaceControlsPreviewState.isEditorPreviewSource(
            isEditingLyrics: true, editingFileURL: songURL, previewSource: PresentationFlowController.PreviewSource.none
        ))
        XCTAssertFalse(WorkspaceControlsPreviewState.isEditorPreviewSource(
            isEditingLyrics: true, editingFileURL: nil, previewSource: nil
        ))

        // 1. Admitted in-memory non-editor Preview succeeds even when controls are closed, and clears Preview.
        let slides = LyricsParser.parseDocument("Verse\nAdmitted Preview").slides
        flow.setPreviewSlides(slides)
        XCTAssertNil(plane.preflight(.loadPreviewToCurrent(workspaceID: f.homeID)))
        XCTAssertTrue(plane.execute(.loadPreviewToCurrent(workspaceID: f.homeID)).isExecuted)
        let session = try XCTUnwrap(f.outputs.preparedSession(workspace: f.homeID))
        XCTAssertEqual(session.slides.first?.lines.first?.text, "Admitted Preview")
        XCTAssertTrue(flow.previewIsEmpty, "Non-editor Load must clear Preview after committing to Current.")

        // 2. Editor is preview source + controls closed -> .controlsClosed.
        let editorSlides = LyricsParser.parseDocument("Verse\nEditor Draft").slides
        flow.setPreviewSource(.lyrics)
        flow.setPreviewSlides(editorSlides)
        controlsState = WorkspaceControlsPreviewState(
            isControlsOpen: false,
            isEditorPreviewSource: true,
            isEditorPreviewSynced: true,
            hasSecurityScopedAccess: false,
            editorSourceURL: songURL
        )
        XCTAssertEqual(plane.preflight(.loadPreviewToCurrent(workspaceID: f.homeID)), .controlsClosed)

        // 3. Editor is preview source + controls open + out of sync -> .editorPreviewOutOfSync.
        controlsState = WorkspaceControlsPreviewState(
            isControlsOpen: true,
            isEditorPreviewSource: true,
            isEditorPreviewSynced: false,
            hasSecurityScopedAccess: true,
            editorSourceURL: songURL
        )
        XCTAssertEqual(plane.preflight(.loadPreviewToCurrent(workspaceID: f.homeID)), .editorPreviewOutOfSync)

        // 4. Editor-backed Load preserves Preview and passes editorSourceURL into Current.
        controlsState = WorkspaceControlsPreviewState(
            isControlsOpen: true,
            isEditorPreviewSource: true,
            isEditorPreviewSynced: true,
            hasSecurityScopedAccess: true,
            editorSourceURL: songURL
        )
        XCTAssertTrue(plane.execute(.loadPreviewToCurrent(workspaceID: f.homeID)).isExecuted)
        XCTAssertEqual(session.slides.first?.lines.first?.text, "Editor Draft")
        XCTAssertEqual(session.currentLyricsSourceURL, songURL)
        XCTAssertFalse(flow.previewIsEmpty, "Editor-backed Load must preserve Preview.")

        // 5. Editor is NOT preview source (even if unsynced) -> allowed!
        flow.setPreviewSource(.none)
        flow.setPreviewSlides(slides)
        controlsState = WorkspaceControlsPreviewState(
            isControlsOpen: true,
            isEditorPreviewSource: false,
            isEditorPreviewSynced: false,
            hasSecurityScopedAccess: true
        )
        XCTAssertNil(plane.preflight(.loadPreviewToCurrent(workspaceID: f.homeID)))

        // 6. File-backed Preview with controls closed & released security scope -> .controlsClosed.
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("cp-preview-\(UUID()).txt")
        try "Verse\nFile Preview\n\nChorus\nSecond Slide".write(to: fileURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        flow.setPreviewSource(.file(fileURL))
        flow.setPreviewSlides(LyricsParser.parseDocument("Verse\nFile Preview\n\nChorus\nSecond Slide").slides)
        controlsState = WorkspaceControlsPreviewState(
            isControlsOpen: false,
            isEditorPreviewSource: false,
            isEditorPreviewSynced: true,
            hasSecurityScopedAccess: false
        )
        XCTAssertEqual(plane.preflight(.loadPreviewToCurrent(workspaceID: f.homeID)), .controlsClosed)

        // 7. Active file-removal fence on flow.referencedFileURLs blocks Load until finished.
        controlsState = WorkspaceControlsPreviewState(
            isControlsOpen: true,
            isEditorPreviewSource: false,
            isEditorPreviewSynced: true,
            hasSecurityScopedAccess: true
        )
        let reservation: OutputCoordinator.FileRemovalReservation
        switch f.outputs.beginFileRemoval(
            at: fileURL,
            requesterWorkspaceID: f.homeID,
            matchingFile: { $0.standardizedFileURL == fileURL.standardizedFileURL }
        ) {
        case .admitted(let token): reservation = token
        case .blocked(let message): XCTFail(message); return
        }
        if case .operationFailed(let message)? = plane.preflight(.loadPreviewToCurrent(workspaceID: f.homeID)) {
            XCTAssertTrue(message.contains("Trash"))
        } else {
            XCTFail("Expected .operationFailed while preview file is fenced for removal.")
        }
        XCTAssertTrue(f.outputs.finishFileRemoval(reservation, removed: false))

        // 8. Executing Load cancels pending slide navigation, bumps outputActionClock, updates live output, and clears Preview.
        session.setSlides(LyricsParser.parseDocument("One\n\nTwo\n\nThree").slides)
        XCTAssertTrue(plane.execute(.show(workspaceID: f.homeID)).isExecuted)
        await drainMainQueue()
        session.moveSelection(1)
        let clockBefore = session.outputActionClock.current

        XCTAssertTrue(plane.execute(.loadPreviewToCurrent(workspaceID: f.homeID)).isExecuted)
        XCTAssertGreaterThan(session.outputActionClock.current, clockBefore)
        XCTAssertTrue(flow.previewIsEmpty)
        XCTAssertEqual(session.currentSlide?.lines.first?.text, "File Preview")
        XCTAssertEqual(f.outputs.snapshot(for: f.houseID).current.components.first?.text, "File Preview")

        // Draining the previously queued moveSelection(1) must NOT advance the newly loaded Current deck.
        await drainMainQueue()
        XCTAssertEqual(session.currentSlide?.lines.first?.text, "File Preview")
    }

    func testSetMonitorAudioLocallyReportsWriteFailuresAndRecoveryRejections() throws {
        // 1. Editable store whose edit(_:) fails validation: preflight passes, execute returns .rejected(.operationFailed).
        let invalidSuite = "WorkspaceControlPlaneMonitorAudioFail.\(UUID())"
        let invalidDefaults = try XCTUnwrap(UserDefaults(suiteName: invalidSuite))
        defer { invalidDefaults.removePersistentDomain(forName: invalidSuite) }
        invalidDefaults.set("unsupported-legacy-layout", forKey: "presentationLyricsLayout")
        let invalidStore = OutputProfileStore(defaults: invalidDefaults)
        XCTAssertTrue(invalidStore.isEditable)
        XCTAssertFalse(invalidStore.document.isValid)
        let invalidOutputs = OutputCoordinator(
            profiles: invalidStore,
            displays: ProjectionDisplayManager(displays: { [] }),
            network: ControlPlaneNetworkStub(),
            driverFactory: { FakeOutputDriver() }
        )
        defer { invalidOutputs.stopAllOutputs(); invalidStore.flush() }
        let invalidPlane = invalidOutputs.makeControlPlane()

        XCTAssertTrue(invalidOutputs.setMonitorAudioLocally(true, workspace: OutputWorkspaceRecord.primaryID),
                      "Same-value monitorAudioLocally must remain a successful no-op.")
        XCTAssertFalse(invalidOutputs.setMonitorAudioLocally(false, workspace: UUID()),
                       "Unknown workspace must return false.")
        XCTAssertFalse(invalidOutputs.setMonitorAudioLocally(false, workspace: OutputWorkspaceRecord.primaryID),
                       "Failing profiles.edit must return false.")
        XCTAssertEqual(
            invalidPlane.execute(.setMonitorAudioLocally(workspaceID: OutputWorkspaceRecord.primaryID, enabled: false)),
            .rejected(.operationFailed("Local audio monitoring setting could not be saved."))
        )
        XCTAssertTrue(invalidOutputs.monitorAudioLocally(workspace: OutputWorkspaceRecord.primaryID))

        // 2. Recovery mode store: both coordinator and control plane reject mutations.
        let recoverySuite = "WorkspaceControlPlaneMonitorAudioRecovery.\(UUID())"
        let recoveryDefaults = try XCTUnwrap(UserDefaults(suiteName: recoverySuite))
        defer { recoveryDefaults.removePersistentDomain(forName: recoverySuite) }
        recoveryDefaults.set(Data("corrupted".utf8), forKey: OutputProfileStore.key)
        let recoveryStore = OutputProfileStore(defaults: recoveryDefaults)
        XCTAssertFalse(recoveryStore.isEditable)
        let recoveryOutputs = OutputCoordinator(
            profiles: recoveryStore,
            displays: ProjectionDisplayManager(displays: { [] }),
            network: ControlPlaneNetworkStub(),
            driverFactory: { FakeOutputDriver() }
        )
        defer { recoveryOutputs.stopAllOutputs(); recoveryStore.flush() }
        let recoveryPlane = recoveryOutputs.makeControlPlane()

        XCTAssertFalse(recoveryOutputs.setMonitorAudioLocally(false, workspace: OutputWorkspaceRecord.primaryID))
        XCTAssertEqual(
            recoveryPlane.execute(.setMonitorAudioLocally(workspaceID: OutputWorkspaceRecord.primaryID, enabled: false)),
            .rejected(.recoveryModeActive)
        )
    }

    func testVideoAndBackgroundLayerCommandsAndRejections() throws {
        let f = try Fixture(); defer { f.tearDown() }
        let plane = f.outputs.makeControlPlane()
        let session = f.outputs.session(workspace: f.homeID)
        session.setSlides(LyricsParser.parseDocument("Verse\nLyrics only").slides)

        // Video commands rejected on non-video slide.
        XCTAssertEqual(plane.preflight(.playVideo(workspaceID: f.homeID)), .notVideoSlide)
        XCTAssertEqual(plane.preflight(.seekVideo(workspaceID: f.homeID, seconds: 1)), .notVideoSlide)

        // Load video slide -> video commands work & invalid seek rejected.
        session.setSlides([
            Slide(index: 0, content: .video(URL(fileURLWithPath: "/tmp/cp-clip.mov")), label: "Clip")
        ])
        XCTAssertEqual(
            plane.preflight(.seekVideo(workspaceID: f.homeID, seconds: -1)),
            .invalidArgument("Video seek position must be finite and non-negative.")
        )
        XCTAssertEqual(
            plane.preflight(.seekVideo(workspaceID: f.homeID, seconds: .nan)),
            .invalidArgument("Video seek position must be finite and non-negative.")
        )
        XCTAssertTrue(plane.execute(.pauseVideo(workspaceID: f.homeID)).isExecuted)
        XCTAssertTrue(session.videoPaused)
        XCTAssertTrue(plane.execute(.playVideo(workspaceID: f.homeID)).isExecuted)
        XCTAssertFalse(session.videoPaused)
        XCTAssertTrue(plane.execute(.setVideoMuted(workspaceID: f.homeID, muted: true)).isExecuted)
        XCTAssertTrue(session.videoMuted)
        XCTAssertTrue(plane.execute(.setVideoLooping(workspaceID: f.homeID, looping: true)).isExecuted)
        XCTAssertTrue(session.videoLoop)
        XCTAssertTrue(plane.execute(.setVideoFillMode(workspaceID: f.homeID, fill: true)).isExecuted)
        XCTAssertTrue(session.videoFill)

        // Background visual commands & .noBackgroundVisual
        XCTAssertEqual(plane.preflight(.toggleBackgroundVisual(workspaceID: f.homeID)), .noBackgroundVisual)
        f.store.editDestinationProfile(f.houseID) { $0.background.bookmark = "visual-bookmark" }
        XCTAssertTrue(plane.execute(.toggleBackgroundVisual(workspaceID: f.homeID)).isExecuted)
        XCTAssertTrue(f.outputs.isOpen(f.houseID))
        XCTAssertEqual(plane.workspaceSnapshot(workspace: f.homeID)?.programPhase, .backgroundOnly)
        XCTAssertTrue(plane.execute(.setBackgroundVisualVisible(workspaceID: f.homeID, visible: false)).isExecuted)
        XCTAssertEqual(f.outputs.backgroundVisualVisibility(workspace: f.homeID), false)
        XCTAssertTrue(plane.execute(.clearBackgroundVisual(workspaceID: f.homeID)).isExecuted)
        XCTAssertNil(f.outputs.profile(for: f.houseID)?.background.bookmark)

        // Background audio commands & validation
        XCTAssertEqual(plane.preflight(.playBackgroundAudio(workspaceID: f.homeID)), .noBackgroundAudio)
        XCTAssertEqual(
            plane.preflight(.setBackgroundAudioVolume(workspaceID: f.homeID, volume: 1.5)),
            .invalidArgument("Background audio volume must be between 0 and 1.")
        )
        let audioURL = FileManager.default.temporaryDirectory.appendingPathComponent("cp-audio-\(UUID()).mov")
        FileManager.default.createFile(atPath: audioURL.path, contents: Data([0x00]))
        defer { try? FileManager.default.removeItem(at: audioURL) }
        XCTAssertTrue(session.setBackgroundAudio(url: audioURL, autoplay: false))
        XCTAssertEqual(
            plane.preflight(.seekBackgroundAudio(workspaceID: f.homeID, seconds: -2)),
            .invalidArgument("Background audio seek position must be finite and non-negative.")
        )
        XCTAssertTrue(plane.execute(.setBackgroundAudioLooping(workspaceID: f.homeID, looping: false)).isExecuted)
        XCTAssertFalse(session.backgroundAudioLoop)
        XCTAssertTrue(plane.execute(.setBackgroundAudioVolume(workspaceID: f.homeID, volume: 0.4)).isExecuted)
        XCTAssertEqual(session.backgroundAudioVolume, 0.4, accuracy: 0.001)
        XCTAssertTrue(plane.execute(.playBackgroundAudio(workspaceID: f.homeID)).isExecuted)
        XCTAssertTrue(session.isBackgroundAudioPlaying)
        XCTAssertTrue(plane.execute(.pauseBackgroundAudio(workspaceID: f.homeID)).isExecuted)
        XCTAssertEqual(session.backgroundAudioPlaybackState, .paused)
        XCTAssertTrue(plane.execute(.stopBackgroundAudio(workspaceID: f.homeID)).isExecuted)
        XCTAssertEqual(session.backgroundAudioPlaybackState, .stopped)

        // clearAllLayers hides slides + clears backgrounds + clears audio
        XCTAssertTrue(plane.execute(.show(workspaceID: f.homeID)).isExecuted)
        f.store.editDestinationProfile(f.houseID) { $0.background.bookmark = "visual-again" }
        XCTAssertTrue(plane.execute(.clearAllLayers(workspaceID: f.homeID)).isExecuted)
        XCTAssertFalse(session.areSlidesVisible)
        XCTAssertNil(session.backgroundAudioURL)
        XCTAssertNil(f.outputs.profile(for: f.houseID)?.background.bookmark)
    }

    func testUnifiedBackgroundVisualOwnershipSyncsProfileFallbackRecoveryAndPassiveState() throws {
        let f = try Fixture(); defer { f.tearDown() }
        let plane = f.outputs.makeControlPlane()

        // 1. Passive query on never-opened workspace never instantiates PresentationSession.
        XCTAssertEqual(f.outputs.backgroundVisualState(workspace: f.unopenedID), .none)
        XCTAssertNil(f.outputs.preparedSession(workspace: f.unopenedID))
        XCTAssertEqual(
            plane.workspaceSnapshot(workspace: f.unopenedID)?.backgroundVisual,
            .init(hasAvailableVisual: false, isVisible: false)
        )
        XCTAssertNil(f.outputs.preparedSession(workspace: f.unopenedID))

        // 2. Fresh open workspace with no visual reports hasAvailableVisual == false AND isVisible == false.
        let session = f.outputs.session(workspace: f.homeID)
        XCTAssertEqual(f.outputs.backgroundVisualState(workspace: f.homeID), .none)
        XCTAssertFalse(session.hasAvailableBackgroundVisual)
        XCTAssertFalse(session.isBackgroundVisualVisible)
        XCTAssertEqual(
            plane.workspaceSnapshot(workspace: f.homeID)?.backgroundVisual,
            .init(hasAvailableVisual: false, isVisible: false)
        )

        // 3. Direct profile visibility edit syncs immediately into session and control-plane snapshot with zero drift.
        f.store.editDestinationProfile(f.houseID) {
            $0.background.bookmark = "profile-visual-bookmark"
            $0.background.visible = false
        }
        XCTAssertEqual(f.outputs.backgroundVisualState(workspace: f.homeID), .profileOwned(visible: false))
        XCTAssertTrue(session.hasAvailableBackgroundVisual)
        XCTAssertFalse(session.isBackgroundVisualVisible)
        XCTAssertEqual(
            plane.workspaceSnapshot(workspace: f.homeID)?.backgroundVisual,
            .init(hasAvailableVisual: true, isVisible: false)
        )

        f.store.editDestinationProfile(f.houseID) { $0.background.visible = true }
        XCTAssertEqual(f.outputs.backgroundVisualState(workspace: f.homeID), .profileOwned(visible: true))
        XCTAssertTrue(session.isBackgroundVisualVisible)
        XCTAssertEqual(
            plane.workspaceSnapshot(workspace: f.homeID)?.backgroundVisual,
            .init(hasAvailableVisual: true, isVisible: true)
        )

        // 4. Recovery mode rejection in setAudienceBackgroundVisibility leaves fallback visibility intact.
        let recoverySuite = "WorkspaceControlPlaneBackgroundRecovery.\(UUID())"
        let recoveryDefaults = try XCTUnwrap(UserDefaults(suiteName: recoverySuite))
        defer { recoveryDefaults.removePersistentDomain(forName: recoverySuite) }
        recoveryDefaults.set(Data("corrupted".utf8), forKey: OutputProfileStore.key)
        let recoveryStore = OutputProfileStore(defaults: recoveryDefaults)
        XCTAssertFalse(recoveryStore.isEditable)
        let recoveryOutputs = OutputCoordinator(
            profiles: recoveryStore,
            displays: f.displays,
            retainsPreparedSessions: true,
            network: ControlPlaneNetworkStub(),
            driverFactory: { FakeOutputDriver() }
        )
        defer { recoveryOutputs.stopAllOutputs(); recoveryStore.flush() }

        let fallbackURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cp-recovery-fallback-\(UUID().uuidString).jpg")
        try Data([0xFF]).write(to: fallbackURL)
        defer { try? FileManager.default.removeItem(at: fallbackURL) }

        let recoverySession = recoveryOutputs.session(workspace: OutputWorkspaceRecord.primaryID)
        XCTAssertTrue(recoverySession.setBackgroundVisual(fallbackURL))
        XCTAssertEqual(
            recoveryOutputs.backgroundVisualState(workspace: OutputWorkspaceRecord.primaryID),
            .sessionFallback(url: fallbackURL, visible: true)
        )
        XCTAssertFalse(recoveryOutputs.setAudienceBackgroundVisibility(false, for: recoverySession))
        XCTAssertEqual(recoverySession.fallbackBackgroundVisual?.visible, true)
        XCTAssertTrue(recoverySession.isBackgroundVisualVisible)

        // 5. Missing-on-disk session fallback visual reports both hasAvailableVisual == false and isVisible == false.
        let recoveryPlane = recoveryOutputs.makeControlPlane()
        try FileManager.default.removeItem(at: fallbackURL)
        let missingState = recoveryOutputs.backgroundVisualState(workspace: OutputWorkspaceRecord.primaryID)
        XCTAssertEqual(missingState, .sessionFallback(url: fallbackURL, visible: true))
        XCTAssertFalse(missingState.hasAvailableVisual)
        XCTAssertFalse(missingState.isVisible)
        XCTAssertFalse(recoverySession.hasAvailableBackgroundVisual)
        XCTAssertFalse(recoverySession.isBackgroundVisualVisible)
        XCTAssertEqual(
            recoveryPlane.workspaceSnapshot(workspace: OutputWorkspaceRecord.primaryID)?.backgroundVisual,
            .init(hasAvailableVisual: false, isVisible: false)
        )
    }

    func testSnapshotStreamEmitsOnDirectProfileBackgroundVisibilityEdit() async throws {
        let f = try Fixture(); defer { f.tearDown() }
        let plane = f.outputs.makeControlPlane()
        _ = f.outputs.session(workspace: f.homeID)
        f.store.editDestinationProfile(f.houseID) {
            $0.background.bookmark = "stream-profile-visual"
            $0.background.visible = true
        }

        let stream = plane.snapshotStream()
        var iterator = stream.makeAsyncIterator()
        let initial = await iterator.next()
        XCTAssertEqual(
            initial?.workspaces.first(where: { $0.workspaceID == f.homeID })?.backgroundVisual,
            .init(hasAvailableVisual: true, isVisible: true)
        )

        f.store.editDestinationProfile(f.houseID) { $0.background.visible = false }
        let updated = await iterator.next()
        XCTAssertEqual(
            updated?.workspaces.first(where: { $0.workspaceID == f.homeID })?.backgroundVisual,
            .init(hasAvailableVisual: true, isVisible: false)
        )
    }

    func testBackgroundVisualCommandsDoNotMutateVisibilityWhenNoNativeOutputIsAvailable() throws {
        let f = try Fixture(); defer { f.tearDown() }
        let plane = f.outputs.makeControlPlane()
        _ = f.outputs.session(workspace: f.homeID)
        f.store.editDestinationProfile(f.houseID) {
            $0.background.bookmark = "visual-bookmark"
            $0.background.visible = false
        }
        let originalMonitor = try XCTUnwrap(f.monitors.first)
        f.monitors = []
        f.displays.refresh()

        let toggleResult = plane.execute(.toggleBackgroundVisual(workspaceID: f.homeID))
        if case .rejected(.operationFailed) = toggleResult {
            // Expected failure when no native monitor is available.
        } else {
            XCTFail("Expected .rejected(.operationFailed), got \(toggleResult)")
        }
        XCTAssertEqual(
            f.outputs.profile(for: f.houseID)?.background.visible,
            false,
            "Failed toggleBackgroundVisual must not mutate profile.background.visible to true."
        )
        XCTAssertEqual(f.outputs.backgroundVisualVisibility(workspace: f.homeID), false)
        XCTAssertEqual(f.outputs.programPhase(workspace: f.homeID), .stopped)
        XCTAssertFalse(f.outputs.isOpen(f.houseID))

        let setVisibleResult = plane.execute(.setBackgroundVisualVisible(workspaceID: f.homeID, visible: true))
        if case .rejected(.operationFailed) = setVisibleResult {
            // Expected failure when no native monitor is available.
        } else {
            XCTFail("Expected .rejected(.operationFailed), got \(setVisibleResult)")
        }
        XCTAssertEqual(
            f.outputs.profile(for: f.houseID)?.background.visible,
            false,
            "Failed setBackgroundVisualVisible(true) must not mutate profile.background.visible to true."
        )
        XCTAssertEqual(f.outputs.backgroundVisualVisibility(workspace: f.homeID), false)
        XCTAssertEqual(f.outputs.programPhase(workspace: f.homeID), .stopped)
        XCTAssertFalse(f.outputs.isOpen(f.houseID))

        // Reconnecting the monitor allows opening background output and setting visibility.
        f.monitors = [originalMonitor]
        f.displays.refresh()
        XCTAssertTrue(plane.execute(.setBackgroundVisualVisible(workspaceID: f.homeID, visible: true)).isExecuted)
        XCTAssertEqual(f.outputs.profile(for: f.houseID)?.background.visible, true)
        XCTAssertTrue(f.outputs.isOpen(f.houseID))
        XCTAssertEqual(f.outputs.programPhase(workspace: f.homeID), .backgroundOnly)
    }

    func testClearAllLayersReturnsFalseWhenBackgroundAudioClearFails() throws {
        // 1. Background audio persistence fails: clearAllLayers must reject without
        // clearing visual backgrounds, hiding slides, or bumping outputActionClock.
        let f = try Fixture(); defer { f.tearDown() }
        let plane = f.outputs.makeControlPlane()
        let session = f.outputs.session(workspace: f.homeID)
        session.setSlides(LyricsParser.parseDocument("Verse\nAudio failure test").slides)
        f.store.editDestinationProfile(f.houseID) {
            $0.background.bookmark = "visual-must-survive"
            $0.background.visible = true
        }
        XCTAssertTrue(plane.execute(.show(workspaceID: f.homeID)).isExecuted)

        let audioURL = FileManager.default.temporaryDirectory.appendingPathComponent("cp-clear-audio-fail-\(UUID()).mov")
        FileManager.default.createFile(atPath: audioURL.path, contents: Data([0x00]))
        defer { try? FileManager.default.removeItem(at: audioURL) }
        XCTAssertTrue(session.setBackgroundAudio(url: audioURL, autoplay: false))

        let clockBefore = session.outputActionClock.current
        f.store.backgroundPreferences.prepare(document: f.store.document, access: .recoveryPreview)
        XCTAssertFalse(
            f.outputs.clearAllLayers(for: session),
            "clearAllLayers must propagate false when clearBackgroundAudio fails."
        )
        XCTAssertEqual(session.backgroundAudioURL, audioURL)
        XCTAssertEqual(f.outputs.profile(for: f.houseID)?.background.bookmark, "visual-must-survive")
        XCTAssertTrue(session.areSlidesVisible)
        XCTAssertEqual(session.outputActionClock.current, clockBefore)

        let planeResult = plane.execute(.clearAllLayers(workspaceID: f.homeID))
        if case .rejected(.operationFailed) = planeResult {
            // Expected operationFailed when audio persistence is non-editable.
        } else {
            XCTFail("Expected .rejected(.operationFailed), got \(planeResult)")
        }
        XCTAssertEqual(f.outputs.profile(for: f.houseID)?.background.bookmark, "visual-must-survive")
        XCTAssertTrue(session.areSlidesVisible)
        XCTAssertEqual(session.outputActionClock.current, clockBefore)

        // 2. Full recovery mode rejects clearAllLayers at both coordinator and controlPlane levels.
        let recoverySuite = "WorkspaceControlPlaneClearAllRecovery.\(UUID())"
        let recoveryDefaults = try XCTUnwrap(UserDefaults(suiteName: recoverySuite))
        defer { recoveryDefaults.removePersistentDomain(forName: recoverySuite) }
        recoveryDefaults.set(Data("corrupted".utf8), forKey: OutputProfileStore.key)
        let recoveryStore = OutputProfileStore(defaults: recoveryDefaults)
        XCTAssertFalse(recoveryStore.isEditable)
        let recoveryOutputs = OutputCoordinator(
            profiles: recoveryStore,
            displays: f.displays,
            retainsPreparedSessions: true,
            network: ControlPlaneNetworkStub(),
            driverFactory: { FakeOutputDriver() }
        )
        defer { recoveryOutputs.stopAllOutputs(); recoveryStore.flush() }
        let recoverySession = recoveryOutputs.session(workspace: OutputWorkspaceRecord.primaryID)
        XCTAssertTrue(recoverySession.setBackgroundAudio(url: audioURL, autoplay: false))

        XCTAssertFalse(recoveryOutputs.clearAllLayers(for: recoverySession))
        XCTAssertEqual(recoverySession.backgroundAudioURL, audioURL)
        XCTAssertEqual(
            recoveryOutputs.makeControlPlane().execute(.clearAllLayers(workspaceID: OutputWorkspaceRecord.primaryID)),
            .rejected(.recoveryModeActive)
        )
    }

    func testMoveOutputHelperReportsFailureToRequesterWorkspace() throws {
        let f = try Fixture(); defer { f.tearDown() }
        let plane = f.outputs.makeControlPlane()
        let home = f.outputs.session(workspace: f.homeID)
        let peer = f.outputs.session(workspace: f.unopenedID)
        home.setSlides(LyricsParser.parseDocument("Verse\nHome live").slides)
        XCTAssertTrue(plane.execute(.show(workspaceID: f.homeID)).isExecuted)
        peer.setSlides([Slide(index: 0, content: .capturedWindow(42), label: "Window")])

        let failed = plane.moveOutput(f.ndiID, toWorkspaceID: f.unopenedID, reportingTo: f.homeID)
        if case .rejected(.operationFailed(let message)) = failed {
            XCTAssertTrue(message.contains("NDI"))
        } else {
            XCTFail("Expected .rejected(.operationFailed), got \(failed)")
        }
        XCTAssertEqual(f.outputs.destination(f.ndiID)?.workspaceID, f.homeID)
        XCTAssertNotNil(f.outputs.outputIssue(workspace: f.homeID))
        XCTAssertNil(f.outputs.outputIssue(workspace: f.unopenedID))

        peer.setSlides(LyricsParser.parseDocument("Verse\nSupported lyrics").slides)
        let moved = plane.moveOutput(f.ndiID, toWorkspaceID: f.unopenedID, reportingTo: f.homeID)
        XCTAssertTrue(moved.isExecuted)
        XCTAssertEqual(f.outputs.destination(f.ndiID)?.workspaceID, f.unopenedID)
        XCTAssertNil(f.outputs.outputIssue(workspace: f.homeID))
    }

    func testRejectedShowAndLoadPreserveQueuedArrowMoveAndActionClock() async throws {
        let f = try Fixture(); defer { f.tearDown() }
        let plane = f.outputs.makeControlPlane()
        let session = f.outputs.session(workspace: f.homeID)
        let slides = LyricsParser.parseDocument("Verse 1\nFirst\n\nVerse 2\nSecond").slides
        session.setSlides(slides)
        XCTAssertEqual(session.currentSlideID, slides[0].id)

        // 1. Rejected .show (no available monitor and disabled network) must not bump
        // outputActionClock or cancel an in-flight queued arrow step.
        f.store.edit { doc in
            if let index = doc.destinations.firstIndex(where: { $0.id == f.ndiID }) {
                doc.destinations[index].enabled = false
            }
        }
        f.monitors = []
        f.displays.refresh()

        let clockBeforeShow = session.outputActionClock.current
        session.moveSelection(1)
        let showResult = plane.execute(.show(workspaceID: f.homeID))
        if case .rejected(.operationFailed) = showResult {
            // Expected when no destination can open.
        } else {
            XCTFail("Expected .rejected(.operationFailed), got \(showResult)")
        }
        XCTAssertEqual(session.outputActionClock.current, clockBeforeShow)
        await drainMainQueue()
        XCTAssertEqual(session.currentSlideID, slides[1].id, "Rejected Show must not cancel an in-flight arrow move.")

        // 2. Rejected .loadPreviewToCurrent (unreadable PDF fails setCurrentDocument)
        // must not bump outputActionClock or cancel an in-flight queued arrow step.
        let invalidPDF = FileManager.default.temporaryDirectory
            .appendingPathComponent("cp-invalid-pdf-\(UUID().uuidString).pdf")
        try Data("not-a-valid-pdf".utf8).write(to: invalidPDF)
        defer { try? FileManager.default.removeItem(at: invalidPDF) }

        let flow = try XCTUnwrap(f.outputs.existingProgram(workspace: f.homeID)?.flow)
        let pdfSlide = Slide(index: 0, content: .pdf(url: invalidPDF, pageIndex: 0), label: "Page 1")
        flow.setPreviewSlides([pdfSlide])

        let clockBeforeLoad = session.outputActionClock.current
        session.moveSelection(-1)
        let loadResult = plane.execute(.loadPreviewToCurrent(workspaceID: f.homeID))
        if case .rejected(.operationFailed) = loadResult {
            // Expected when PDF bytes cannot be accepted into Current.
        } else {
            XCTFail("Expected .rejected(.operationFailed), got \(loadResult)")
        }
        XCTAssertEqual(session.outputActionClock.current, clockBeforeLoad)
        await drainMainQueue()
        XCTAssertEqual(session.currentSlideID, slides[0].id, "Rejected Load must not cancel an in-flight arrow move.")
    }

    func testShowBackgroundVisualRejectsBeforeOpeningOutputsWhenProfileEditCannotSave() throws {
        let suite = "WorkspaceControlPlaneBgAtomic.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("corrupted".utf8), forKey: OutputProfileStore.key)
        let monitor = ProjectionMonitor(
            id: 21,
            identity: UUID().uuidString,
            name: "House",
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080)
        )
        let displays = ProjectionDisplayManager(displays: { [monitor] })
        let store = OutputProfileStore(defaults: defaults, monitor: monitor.target)
        XCTAssertFalse(store.isEditable)
        let outputs = OutputCoordinator(
            profiles: store,
            displays: displays,
            retainsPreparedSessions: true,
            network: ControlPlaneNetworkStub(),
            driverFactory: { FakeOutputDriver() }
        )
        defer { outputs.stopAllOutputs(); store.flush() }

        let fallbackURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cp-bg-atomic-\(UUID().uuidString).jpg")
        try Data([0xFF]).write(to: fallbackURL)
        defer { try? FileManager.default.removeItem(at: fallbackURL) }

        let session = outputs.session(workspace: OutputWorkspaceRecord.primaryID)
        XCTAssertTrue(session.setBackgroundVisual(fallbackURL))
        let outcome = outputs.showBackgroundVisualWithOutputs(for: session)
        if case .appearanceEditRejected = outcome {
            // Expected when store is not editable.
        } else {
            XCTFail("Expected .appearanceEditRejected, got \(outcome)")
        }
        XCTAssertFalse(outputs.isRunning, "Rejected background visual show must not leave native outputs open.")
        XCTAssertEqual(outputs.programPhase(workspace: OutputWorkspaceRecord.primaryID), .stopped)
    }

    func testCloseOutputCommandAndSettingsEditorsUseSharedControlPlane() throws {
        let f = try Fixture(); defer { f.tearDown() }
        let updates = AppUpdateViewModel(driver: WorkspaceUpdateDriver())
        let windows = OutputWorkspaceWindows(
            outputs: f.outputs,
            updates: updates,
            defaults: f.defaults,
            autosavesWindowFrames: false,
            contentFactory: { _, _ in NSViewController() }
        )
        let settings = SettingsWindowController(
            outputs: f.outputs,
            workspaces: windows,
            updates: updates,
            defaults: f.defaults
        )
        defer { settings.close() }
        XCTAssertTrue(settings.settings.outputs.controlPlane === windows.controlPlane)

        // Codable round-trip for .closeOutput
        let closeCmd = WorkspaceCommand.closeOutput(destinationID: f.houseID)
        let decodedClose = try JSONDecoder().decode(WorkspaceCommand.self, from: try JSONEncoder().encode(closeCmd))
        XCTAssertEqual(decodedClose, closeCmd)

        // Closed destination rejects with .noRunningOutputs and unknown rejects with .unknownDestination.
        let plane = windows.controlPlane
        XCTAssertEqual(plane.preflight(.closeOutput(destinationID: UUID())).map {
            if case .unknownDestination = $0 { return true }
            return false
        }, true)
        XCTAssertEqual(plane.preflight(.closeOutput(destinationID: f.houseID)), .noRunningOutputs)

        // Native editor shares the control plane and opens/closes/moves through it.
        settings.settings.selectDestination(f.houseID)
        let nativeEditor = try XCTUnwrap(settings.settings.outputs.destinationEditor)
        XCTAssertTrue(nativeEditor.controlPlane === windows.controlPlane)
        XCTAssertTrue(nativeEditor.confidenceButton.isEnabled)
        nativeEditor.confidenceButton.performClick(nil)
        XCTAssertTrue(f.outputs.isOpen(f.houseID))
        nativeEditor.confidenceButton.performClick(nil)
        XCTAssertFalse(f.outputs.isOpen(f.houseID))

        // Move through OutputDestinationEditor uses focusedWorkspaceID via controlPlane.
        f.outputs.focusWorkspace(f.outputs.session(workspace: f.unopenedID))
        nativeEditor.render()
        XCTAssertTrue(nativeEditor.moveWorkspaceButton.isEnabled)
        nativeEditor.moveWorkspaceButton.performClick(nil)
        XCTAssertEqual(f.outputs.destination(f.houseID)?.workspaceID, f.unopenedID)

        // Network editor shares the control plane for Start, Close, and Global Music routing.
        let homeSession = f.outputs.session(workspace: f.homeID)
        homeSession.setSlides(LyricsParser.parseDocument("Verse\nNetwork settings").slides)
        settings.settings.selectDestination(f.ndiID)
        let networkWrapper = try XCTUnwrap(settings.settings.outputs.destinationEditor)
        let networkEditor = try XCTUnwrap(networkWrapper.networkEditor)
        XCTAssertTrue(networkEditor.controlPlane === windows.controlPlane)
        XCTAssertTrue(networkEditor.startButton.isEnabled)
        networkEditor.startButton.performClick(nil)
        XCTAssertTrue(f.outputs.isOpen(f.ndiID))
        networkEditor.startButton.performClick(nil)
        XCTAssertFalse(f.outputs.isOpen(f.ndiID))

        homeSession.setSlides([Slide(index: 0, content: .capturedWindow(42), label: "Window")])
        networkEditor.startButton.performClick(nil)
        XCTAssertFalse(f.outputs.isOpen(f.ndiID))
        XCTAssertFalse(networkEditor.validationLabel.isHidden)
        XCTAssertTrue(networkEditor.validationLabel.stringValue.contains("lyrics"))
        XCTAssertFalse(f.outputs.closeOutput(UUID()))

        XCTAssertTrue(networkEditor.audioRoute.isEnabled)
        networkEditor.audioRoute.selectItem(at: 1)
        networkEditor.audioRoute.sendAction(networkEditor.audioRoute.action, to: networkEditor.audioRoute.target)
        XCTAssertEqual(f.store.document.backgroundAudioDestinationID, f.ndiID)

        // Recovery mode disables Open/Move/Global Music in editors; .closeOutput never rejects on recovery mode.
        let recoverySuite = "WorkspaceControlPlaneSettingsRecovery.\(UUID())"
        let recoveryDefaults = try XCTUnwrap(UserDefaults(suiteName: recoverySuite))
        defer { recoveryDefaults.removePersistentDomain(forName: recoverySuite) }
        recoveryDefaults.set(Data("corrupted".utf8), forKey: OutputProfileStore.key)
        let recoveryStore = OutputProfileStore(defaults: recoveryDefaults, monitor: f.monitors[0].target)
        let recoveryOutputs = OutputCoordinator(
            profiles: recoveryStore,
            displays: f.displays,
            retainsPreparedSessions: true,
            network: ControlPlaneNetworkStub(),
            driverFactory: { FakeOutputDriver() }
        )
        defer { recoveryOutputs.stopAllOutputs(); recoveryStore.flush() }
        let recoveryPlane = recoveryOutputs.makeControlPlane()
        let recoveryDestID = try XCTUnwrap(recoveryStore.document.destinations.first?.id)
        let recoveryEditor = OutputDestinationEditor(
            coordinator: recoveryOutputs,
            destinationID: recoveryDestID,
            controlPlane: recoveryPlane
        )
        _ = recoveryEditor.view
        XCTAssertFalse(recoveryEditor.confidenceButton.isEnabled, "Recovery mode must disable Open Native Output.")
        XCTAssertFalse(recoveryEditor.moveWorkspaceButton.isEnabled, "Recovery mode must disable Move.")
        XCTAssertEqual(
            recoveryPlane.preflight(.closeOutput(destinationID: recoveryDestID)),
            .noRunningOutputs,
            ".closeOutput must gate on running state rather than recoveryModeActive."
        )
        XCTAssertEqual(
            recoveryPlane.preflight(.setGlobalBackgroundAudioDestination(destinationID: nil)),
            .recoveryModeActive
        )
    }

    func testSelectBackgroundAudioAdmittedThroughControlPlane() throws {
        let f = try Fixture(); defer { f.tearDown() }
        let plane = f.outputs.makeControlPlane()

        let audioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cp-select-audio-\(UUID().uuidString).caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let samples = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
        samples.frameLength = samples.frameCapacity
        for channel in 0..<2 { samples.floatChannelData?[channel].update(repeating: 0, count: Int(samples.frameLength)) }
        try AVAudioFile(forWriting: audioURL, settings: format.settings).write(from: samples)
        defer { try? FileManager.default.removeItem(at: audioURL) }

        // Unopened workspace rejects .emptyCurrent without instantiating session.
        XCTAssertEqual(plane.preflightSelectBackgroundAudio(workspaceID: f.unopenedID, url: audioURL), .emptyCurrent)
        XCTAssertNil(f.outputs.preparedSession(workspace: f.unopenedID))

        // Unknown workspace rejects .unknownWorkspace.
        let unknownID = UUID()
        XCTAssertEqual(plane.preflightSelectBackgroundAudio(workspaceID: unknownID, url: audioURL), .unknownWorkspace(unknownID))

        // Prepared workspace admits, persists, and plays background audio through the plane.
        let session = f.outputs.session(workspace: f.homeID)
        XCTAssertNil(plane.preflightSelectBackgroundAudio(workspaceID: f.homeID, url: audioURL))
        let result = plane.selectBackgroundAudio(workspaceID: f.homeID, url: audioURL)
        XCTAssertTrue(result.isExecuted)
        XCTAssertEqual(session.backgroundAudioURL?.standardizedFileURL, audioURL.standardizedFileURL)
        XCTAssertTrue(session.isBackgroundAudioPlaying)
        session.stopBackgroundAudioPlayback()
        session.clearBackgroundAudio()

        // Recovery mode rejects selectBackgroundAudio with .recoveryModeActive.
        let recoverySuite = "WorkspaceControlPlaneAudioSelectRecovery.\(UUID())"
        let recoveryDefaults = try XCTUnwrap(UserDefaults(suiteName: recoverySuite))
        defer { recoveryDefaults.removePersistentDomain(forName: recoverySuite) }
        recoveryDefaults.set(Data("corrupted".utf8), forKey: OutputProfileStore.key)
        let recoveryStore = OutputProfileStore(defaults: recoveryDefaults, monitor: f.monitors[0].target)
        let recoveryOutputs = OutputCoordinator(
            profiles: recoveryStore,
            displays: f.displays,
            retainsPreparedSessions: true,
            network: ControlPlaneNetworkStub(),
            driverFactory: { FakeOutputDriver() }
        )
        defer { recoveryOutputs.stopAllOutputs(); recoveryStore.flush() }
        _ = recoveryOutputs.session(workspace: OutputWorkspaceRecord.primaryID)
        let recoveryPlane = recoveryOutputs.makeControlPlane()
        XCTAssertEqual(
            recoveryPlane.preflightSelectBackgroundAudio(workspaceID: OutputWorkspaceRecord.primaryID, url: audioURL),
            .recoveryModeActive
        )
        XCTAssertEqual(
            recoveryPlane.selectBackgroundAudio(workspaceID: OutputWorkspaceRecord.primaryID, url: audioURL),
            .rejected(.recoveryModeActive)
        )
    }

    func testPlaylistSnapshotAndCommandCodableRoundTrips() throws {
        let workspaceID = UUID()
        let entryID = UUID()
        let playlist = WorkspaceStatusSnapshot.Playlist(
            items: [
                .init(entryID: entryID, title: "Amazing Grace", isAvailable: true),
                .init(entryID: UUID(), title: "Missing.txt", isAvailable: false),
            ],
            cuedEntryID: entryID
        )
        let encodedPlaylist = try JSONEncoder().encode(playlist)
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceStatusSnapshot.Playlist.self, from: encodedPlaylist), playlist)

        let commands: [WorkspaceCommand] = [
            .previewPlaylistEntry(workspaceID: workspaceID, entryID: entryID),
            .selectPreviewSlide(workspaceID: workspaceID, index: 2),
        ]
        for command in commands {
            let data = try JSONEncoder().encode(command)
            XCTAssertEqual(try JSONDecoder().decode(WorkspaceCommand.self, from: data), command)
        }

        let rejection = WorkspaceCommandRejection.editorHasUnsavedChanges
        let rejectionData = try JSONEncoder().encode(rejection)
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceCommandRejection.self, from: rejectionData), rejection)
    }

    func testUnopenedAndDynamicWorkspacePlaylistCueingAndStreamEmissions() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ControlPlanePlaylist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let songA = root.appendingPathComponent("SongA.txt")
        let songB = root.appendingPathComponent("SongB.txt")
        let missing = root.appendingPathComponent("Missing.txt")
        try "Verse 1\nLine A\n\nChorus\nLine B".write(to: songA, atomically: true, encoding: .utf8)
        try "Verse 1\nSong B".write(to: songB, atomically: true, encoding: .utf8)

        let f = try Fixture(); defer { f.tearDown() }
        f.outputs.configurePlaylistLibraryRoot(root)

        let dynamicID = try XCTUnwrap(f.store.addWorkspace(name: "Dynamic"))
        let dynamicStore = f.outputs.playlistStore(workspace: dynamicID)
        let entryA = try XCTUnwrap(dynamicStore.add(url: songA, after: nil, titleForURL: { $0.lastPathComponent }))
        let entryMissing = try XCTUnwrap(dynamicStore.add(url: missing, after: nil, titleForURL: { $0.lastPathComponent }))

        XCTAssertNil(f.outputs.preparedSession(workspace: dynamicID))
        let plane = f.outputs.makeControlPlane()

        // Snapshot exposes playlist items without instantiating session.
        let initial = try XCTUnwrap(plane.workspaceSnapshot(workspace: dynamicID))
        XCTAssertEqual(initial.playlist.items, [
            .init(entryID: entryA, title: "SongA.txt", isAvailable: true),
            .init(entryID: entryMissing, title: "Missing.txt", isAvailable: false),
        ])
        XCTAssertNil(initial.playlist.cuedEntryID)
        XCTAssertNil(f.outputs.preparedSession(workspace: dynamicID))

        // Unknown entry / workspace rejections.
        XCTAssertEqual(plane.preflight(.previewPlaylistEntry(workspaceID: UUID(), entryID: entryA)).map {
            if case .unknownWorkspace = $0 { return true }; return false
        }, true)
        if case .invalidArgument? = plane.preflight(.previewPlaylistEntry(workspaceID: dynamicID, entryID: UUID())) {
            // expected
        } else {
            XCTFail("Expected invalidArgument for unknown entryID")
        }

        // Observe discrete snapshot stream for dynamic workspace.
        let stream = plane.snapshotStream()
        let streamTask = Task<[ControlPlaneSnapshot], Never> {
            var collected: [ControlPlaneSnapshot] = []
            for await snap in stream {
                collected.append(snap)
                if collected.last?.workspaces.first(where: { $0.workspaceID == dynamicID })?.playlist.cuedEntryID == entryA {
                    break
                }
            }
            return collected
        }
        await drainMainQueue()

        // Cue missing entry -> commits synchronously with preview error.
        let missingResult = plane.execute(.previewPlaylistEntry(workspaceID: dynamicID, entryID: entryMissing))
        guard case .executed(let missingSnap) = missingResult else {
            XCTFail("Expected executed for missing entry"); return
        }
        let dynMissing = try XCTUnwrap(missingSnap.workspaces.first { $0.workspaceID == dynamicID })
        XCTAssertEqual(dynMissing.playlist.cuedEntryID, entryMissing)
        XCTAssertNotNil(dynMissing.preview.error)
        XCTAssertFalse(dynMissing.preview.isLoading)

        // Cue valid entry -> starts async load, cue stays entryMissing until completion.
        let cueResult = plane.execute(.previewPlaylistEntry(workspaceID: dynamicID, entryID: entryA))
        XCTAssertTrue(cueResult.isExecuted)
        XCTAssertNil(f.outputs.preparedSession(workspace: dynamicID), "Cueing Preview must never instantiate session")
        XCTAssertFalse(f.outputs.isRunning)

        let snapshots = await streamTask.value
        let finalDyn = try XCTUnwrap(snapshots.last?.workspaces.first { $0.workspaceID == dynamicID })
        XCTAssertEqual(finalDyn.playlist.cuedEntryID, entryA)
        XCTAssertEqual(finalDyn.preview.slideCount, 2)
        XCTAssertFalse(finalDyn.preview.isLoading)
        XCTAssertNil(f.outputs.preparedSession(workspace: dynamicID))

        // selectPreviewSlide across materialized slides and invalid bounds.
        if case .invalidArgument? = plane.preflight(.selectPreviewSlide(workspaceID: dynamicID, index: -1)) {} else {
            XCTFail("Expected invalidArgument for negative index")
        }
        if case .invalidArgument? = plane.preflight(.selectPreviewSlide(workspaceID: dynamicID, index: 2)) {} else {
            XCTFail("Expected invalidArgument for out-of-range index")
        }
        guard case .executed(let selectedSnap) = plane.execute(.selectPreviewSlide(workspaceID: dynamicID, index: 1)) else {
            XCTFail("Expected selectPreviewSlide to succeed"); return
        }
        XCTAssertEqual(selectedSnap.workspaces.first { $0.workspaceID == dynamicID }?.preview.selectedSlideIndex, 1)
    }

    func testRemotePlaylistCueEditorDirtyMidLoadCancelAndLoadTokenRace() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ControlPlaneCueGate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let songA = root.appendingPathComponent("SongA.txt")
        let songB = root.appendingPathComponent("SongB.txt")
        try "Verse\nA".write(to: songA, atomically: true, encoding: .utf8)
        try "Verse\nB".write(to: songB, atomically: true, encoding: .utf8)

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let suite = "ControlPlaneCueGate.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profiles = OutputProfileStore(defaults: defaults)
        let outputs = OutputCoordinator(
            profiles: profiles,
            displays: ProjectionDisplayManager(displays: { [] }),
            previewDocumentComposer: { urls in
                if urls.first?.lastPathComponent == "SongA.txt" {
                    entered.signal()
                    _ = release.wait(timeout: .now() + 5)
                }
                return PresentationDocumentComposer.compose(urls: urls)
            }
        )
        outputs.configurePlaylistLibraryRoot(root)
        let homeID = OutputWorkspaceRecord.primaryID
        let store = outputs.playlistStore(workspace: homeID)
        let entryA = try XCTUnwrap(store.add(url: songA, after: nil, titleForURL: { $0.lastPathComponent }))
        let entryB = try XCTUnwrap(store.add(url: songB, after: nil, titleForURL: { $0.lastPathComponent }))

        var controlsState = WorkspaceControlsPreviewState(
            lifecycle: .open(editor: .dirty(sourceURL: nil, isPreviewSource: true, isPreviewSynced: false), resourceScope: .none)
        )
        var events: [WorkspaceControlPlane.Event] = []
        let plane = outputs.makeControlPlane(
            controlsPreviewState: { _ in controlsState },
            onEvent: { events.append($0) }
        )

        // 1. Dirty editor rejects preflight.
        XCTAssertEqual(plane.preflight(.previewPlaylistEntry(workspaceID: homeID, entryID: entryA)), .editorHasUnsavedChanges)

        // 2. Clean editor starts load, becomes dirty mid-load -> cancels cleanly without committing cue.
        controlsState = WorkspaceControlsPreviewState(
            lifecycle: .open(editor: .clean(sourceURL: nil, isPreviewSource: true, isPreviewSynced: true), resourceScope: .none)
        )
        guard case .executed(let loadingSnap) = plane.execute(.previewPlaylistEntry(workspaceID: homeID, entryID: entryA)) else {
            XCTFail("Expected executed"); return
        }
        XCTAssertEqual(loadingSnap.workspaces.first?.preview.isLoading, true)
        XCTAssertNil(loadingSnap.workspaces.first?.playlist.cuedEntryID, "Cue must not change while isPreviewLoading == true")

        // selectPreviewSlide is rejected while loading.
        XCTAssertEqual(plane.preflight(.selectPreviewSlide(workspaceID: homeID, index: 0)), .previewUnavailable)

        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        controlsState = WorkspaceControlsPreviewState(
            lifecycle: .open(editor: .dirty(sourceURL: nil, isPreviewSource: true, isPreviewSynced: false), resourceScope: .none)
        )
        release.signal()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while outputs.program(homeID).flow.isPreviewLoading, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(outputs.program(homeID).flow.isPreviewLoading)
        XCTAssertNil(store.cuedEntryID, "Cancelled mid-load cue must not flicker or commit")
        XCTAssertTrue(events.isEmpty)

        // 3. Clean editor with captureManager == nil over existing .window preview succeeds and ends clean editor.
        controlsState = WorkspaceControlsPreviewState(
            lifecycle: .open(editor: .clean(sourceURL: nil, isPreviewSource: false, isPreviewSynced: true), resourceScope: .none)
        )
        outputs.program(homeID).flow.setPreviewSource(.window(77))
        XCTAssertTrue(plane.execute(.previewPlaylistEntry(workspaceID: homeID, entryID: entryB)).isExecuted)
        let deadlineB = ContinuousClock.now.advanced(by: .seconds(2))
        while store.cuedEntryID != entryB, ContinuousClock.now < deadlineB {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.cuedEntryID, entryB)
        XCTAssertEqual(events, [.didCompleteRemotePreview(workspaceID: homeID, hasSlides: true)])
    }

    func testControlPlanePaneDisclosureAndSynchronousEventsForLoadClearShowToggle() throws {
        let f = try Fixture()
        defer { f.tearDown() }

        var controlsState = WorkspaceControlsPreviewState.closed
        var events: [WorkspaceControlPlane.Event] = []
        let plane = f.outputs.makeControlPlane(
            controlsPreviewState: { _ in controlsState },
            onEvent: { events.append($0) }
        )
        let flow = f.outputs.program(f.homeID).flow

        // 1. Rejected clear on empty Current preserves disclosure and emits no event.
        flow.apply(.toggleCurrent)
        XCTAssertEqual(flow.detailPaneDisclosure.current, .expanded)
        XCTAssertEqual(plane.execute(.clear(workspaceID: f.homeID)), .rejected(.emptyCurrent))
        XCTAssertEqual(flow.detailPaneDisclosure.current, .expanded)
        XCTAssertTrue(events.isEmpty)
        flow.apply(.clearedCurrent)

        // 2. Non-editor loadPreviewToCurrent collapses Preview, expands Current, and emits event synchronously.
        flow.setPreviewSlides(LyricsParser.parseDocument("Verse\nAPI Load").slides)
        XCTAssertEqual(flow.detailPaneDisclosure, DetailPaneDisclosure(preview: .expanded, current: .collapsed))
        XCTAssertTrue(plane.execute(.loadPreviewToCurrent(workspaceID: f.homeID)).isExecuted)
        XCTAssertEqual(flow.detailPaneDisclosure, DetailPaneDisclosure(preview: .collapsed, current: .expanded))
        XCTAssertEqual(events, [.didLoadPreviewToCurrent(workspaceID: f.homeID, wasEditorPreview: false)])

        // 3. Successful clear collapses Current and emits event synchronously.
        events.removeAll()
        XCTAssertTrue(plane.execute(.clear(workspaceID: f.homeID)).isExecuted)
        XCTAssertEqual(flow.detailPaneDisclosure.current, .collapsed)
        XCTAssertEqual(events, [.didClearCurrent(workspaceID: f.homeID, clearedCaptureWindow: false)])

        // 4. Editor preview loadPreviewToCurrent keeps Preview expanded and expands Current.
        events.removeAll()
        let songURL = URL(fileURLWithPath: "/tmp/editor-parity.txt")
        controlsState = WorkspaceControlsPreviewState(
            isControlsOpen: true,
            isEditorPreviewSource: true,
            isEditorPreviewSynced: true,
            hasSecurityScopedAccess: true,
            editorSourceURL: songURL
        )
        flow.setPreviewSource(.lyrics)
        flow.setPreviewSlides(LyricsParser.parseDocument("Verse\nEditor Load").slides)
        XCTAssertEqual(flow.detailPaneDisclosure.preview, .expanded)
        XCTAssertTrue(plane.execute(.loadPreviewToCurrent(workspaceID: f.homeID)).isExecuted)
        XCTAssertEqual(flow.detailPaneDisclosure, DetailPaneDisclosure(preview: .expanded, current: .expanded))
        XCTAssertEqual(events, [.didLoadPreviewToCurrent(workspaceID: f.homeID, wasEditorPreview: true)])

        // 5. show and toggleSlides expand Current when becoming visible; hiding preserves disclosure.
        flow.apply(.clearedCurrent)
        XCTAssertEqual(flow.detailPaneDisclosure.current, .collapsed)
        XCTAssertTrue(plane.execute(.show(workspaceID: f.homeID)).isExecuted)
        XCTAssertEqual(flow.detailPaneDisclosure.current, .expanded)

        // toggleSlides hides -> preserves expanded disclosure.
        XCTAssertTrue(plane.execute(.toggleSlides(workspaceID: f.homeID)).isExecuted)
        XCTAssertEqual(flow.detailPaneDisclosure.current, .expanded)

        // Collapse manually, then toggleSlides shows -> expands Current again.
        flow.apply(.clearedCurrent)
        XCTAssertEqual(flow.detailPaneDisclosure.current, .collapsed)
        XCTAssertTrue(plane.execute(.toggleSlides(workspaceID: f.homeID)).isExecuted)
        XCTAssertEqual(flow.detailPaneDisclosure.current, .expanded)
    }

    func testRemoteCueCancelledWhenLocalSelectionChangesOrExplicitlyCancelled() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ControlPlaneCueCancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let songA = root.appendingPathComponent("SongA.txt")
        let songB = root.appendingPathComponent("SongB.txt")
        let other = root.appendingPathComponent("Other.txt")
        try "Verse\nA".write(to: songA, atomically: true, encoding: .utf8)
        try "Verse\nB".write(to: songB, atomically: true, encoding: .utf8)
        try "Verse\nOther".write(to: other, atomically: true, encoding: .utf8)

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let suite = "ControlPlaneCueCancel.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let outputs = OutputCoordinator(
            profiles: OutputProfileStore(defaults: defaults),
            displays: ProjectionDisplayManager(displays: { [] }),
            previewDocumentComposer: { urls in
                if urls.first?.lastPathComponent == "SongA.txt" || urls.first?.lastPathComponent == "SongB.txt" {
                    entered.signal()
                    _ = release.wait(timeout: .now() + 5)
                }
                return PresentationDocumentComposer.compose(urls: urls)
            }
        )
        outputs.configurePlaylistLibraryRoot(root)
        let homeID = OutputWorkspaceRecord.primaryID
        let store = outputs.playlistStore(workspace: homeID)
        let flow = outputs.program(homeID).flow
        let entryA = try XCTUnwrap(store.add(url: songA, after: nil, titleForURL: { $0.lastPathComponent }))
        let entryB = try XCTUnwrap(store.add(url: songB, after: nil, titleForURL: { $0.lastPathComponent }))
        let plane = outputs.makeControlPlane()

        // 1. Direct local selection change (e.g. setSelection(.library) / setSelection(.none)) invalidates pending remote cue.
        XCTAssertTrue(plane.execute(.previewPlaylistEntry(workspaceID: homeID, entryID: entryA)).isExecuted)
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(outputs.pendingRemoteCue(workspace: homeID)?.entryID, entryA)
        store.setSelection(.library(primary: other, urls: [other]))
        release.signal()
        let deadlineA = ContinuousClock.now.advanced(by: .seconds(2))
        while flow.isPreviewLoading, ContinuousClock.now < deadlineA {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.selection, .library(primary: other.standardizedFileURL, urls: [other.standardizedFileURL]))
        XCTAssertNil(store.cuedEntryID)
        XCTAssertNil(outputs.pendingRemoteCue(workspace: homeID))
        XCTAssertTrue(flow.previewIsEmpty)

        // 2. Explicit cancelPendingRemoteCue (as called by setSidebarSelectionWithoutLoading / re-clicking same selection).
        store.setSelection(.none)
        XCTAssertTrue(plane.execute(.previewPlaylistEntry(workspaceID: homeID, entryID: entryB)).isExecuted)
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(outputs.pendingRemoteCue(workspace: homeID)?.entryID, entryB)
        outputs.cancelPendingRemoteCue(workspace: homeID)
        XCTAssertNil(outputs.pendingRemoteCue(workspace: homeID))
        XCTAssertFalse(flow.isPreviewLoading)
        release.signal()
        await drainMainQueue()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(store.selection, .none)
        XCTAssertNil(store.cuedEntryID)
        XCTAssertTrue(flow.previewIsEmpty)

        // 3. Atomic completePreviewLoad preserves local .playlist selection from an empty Preview.
        let localStore = outputs.playlistStore(workspace: homeID)
        localStore.setSelection(.playlist(primary: entryA, entryIDs: [entryA]))
        let localOutputs = OutputCoordinator(
            profiles: OutputProfileStore(defaults: defaults),
            displays: ProjectionDisplayManager(displays: { [] })
        )
        localOutputs.configurePlaylistLibraryRoot(root)
        let localPlaylist = localOutputs.playlistStore(workspace: homeID)
        let localFlow = localOutputs.program(homeID).flow
        localPlaylist.setSelection(.playlist(primary: entryA, entryIDs: [entryA]))
        XCTAssertTrue(localFlow.previewIsEmpty)
        localOutputs.stagePreviewFiles([songA], workspace: homeID, origin: .localSelection)
        let deadlineLocal = ContinuousClock.now.advanced(by: .seconds(2))
        while localFlow.previewIsEmpty, ContinuousClock.now < deadlineLocal {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(localPlaylist.cuedEntryID, entryA)
    }

    func testRejectedStagePreviewFilesDoesNotOrphanInFlightRemoteCue() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ControlPlaneCueReject-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let songA = root.appendingPathComponent("SongA.txt")
        let fenced = root.appendingPathComponent("Fenced.txt")
        try "Verse\nA".write(to: songA, atomically: true, encoding: .utf8)
        try "Verse\nFenced".write(to: fenced, atomically: true, encoding: .utf8)

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let suite = "ControlPlaneCueReject.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let outputs = OutputCoordinator(
            profiles: OutputProfileStore(defaults: defaults),
            displays: ProjectionDisplayManager(displays: { [] }),
            previewDocumentComposer: { urls in
                if urls.first?.lastPathComponent == "SongA.txt" {
                    entered.signal()
                    _ = release.wait(timeout: .now() + 5)
                }
                return PresentationDocumentComposer.compose(urls: urls)
            }
        )
        outputs.configurePlaylistLibraryRoot(root)
        let homeID = OutputWorkspaceRecord.primaryID
        let store = outputs.playlistStore(workspace: homeID)
        let entryA = try XCTUnwrap(store.add(url: songA, after: nil, titleForURL: { $0.lastPathComponent }))
        let entryFenced = try XCTUnwrap(store.add(url: fenced, after: nil, titleForURL: { $0.lastPathComponent }))
        let plane = outputs.makeControlPlane()

        XCTAssertTrue(plane.execute(.previewPlaylistEntry(workspaceID: homeID, entryID: entryA)).isExecuted)
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        let originalPending = try XCTUnwrap(outputs.pendingRemoteCue(workspace: homeID))

        // 1. Empty remote cue rejected by canCommit == false must leave originalPending intact.
        outputs.stagePreviewFiles(
            [],
            workspace: homeID,
            preSkippedTitles: ["Missing.txt"],
            origin: .remotePlaylistCue(entryID: entryFenced),
            canCommit: { false }
        )
        XCTAssertEqual(outputs.pendingRemoteCue(workspace: homeID), originalPending)

        // 2. Admission-blocked stage call must leave originalPending intact.
        let reservation: OutputCoordinator.FileRemovalReservation
        switch outputs.beginFileRemoval(
            at: fenced,
            requesterWorkspaceID: homeID,
            matchingFile: { $0.standardizedFileURL == fenced.standardizedFileURL }
        ) {
        case .admitted(let r): reservation = r
        case .blocked(let msg): XCTFail(msg); return
        }
        outputs.stagePreviewFiles(
            [fenced],
            workspace: homeID,
            origin: .remotePlaylistCue(entryID: entryFenced)
        )
        XCTAssertEqual(outputs.pendingRemoteCue(workspace: homeID), originalPending)
        XCTAssertTrue(outputs.finishFileRemoval(reservation, removed: false))

        // Original cue completes normally.
        release.signal()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while store.cuedEntryID != entryA, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.cuedEntryID, entryA)
        XCTAssertNil(outputs.pendingRemoteCue(workspace: homeID))
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor
    private final class ControlPlaneNetworkStub: NetworkOutputDriving {
        private let inner = RecordingNetworkOutput()
        var stoppingIDs: Set<UUID> = []
        var stateChanged: ((UUID, NetworkOutputState) -> Void)? {
            get { inner.stateChanged }
            set { inner.stateChanged = newValue }
        }
        var activeIDs: Set<UUID> { inner.activeIDs }
        func state(_ id: UUID) -> NetworkOutputState {
            stoppingIDs.contains(id) ? .stopping(nil) : inner.state(id)
        }
        func performanceNotice(_ id: UUID) -> String? { inner.performanceNotice(id) }
        func start(_ destination: OutputDestinationConfiguration) -> Bool { inner.start(destination) }
        func stop(_ id: UUID) { inner.stop(id) }
        func reconcile(_ document: OutputProfileDocument) { inner.reconcile(document) }
        func publish(_ snapshot: OutputContentSnapshot, document: OutputProfileDocument, media: OutputMediaRuntime,
                     audioSession: PresentationSession?) {
            inner.publish(snapshot, document: document, media: media, audioSession: audioSession)
        }
    }

    @MainActor
    private final class Fixture {
        let suite = "WorkspaceControlPlaneTests.\(UUID())"
        let defaults: UserDefaults
        let monitorBox: MonitorBox
        var monitors: [ProjectionMonitor] {
            get { monitorBox.monitors }
            set { monitorBox.monitors = newValue }
        }
        let displays: ProjectionDisplayManager
        let store: OutputProfileStore
        let network = ControlPlaneNetworkStub()
        let outputs: OutputCoordinator
        let homeID = OutputWorkspaceRecord.primaryID
        let unopenedID: UUID
        let houseID: UUID
        let ndiID: UUID

        init(
            extraMonitors: [ProjectionMonitor] = [],
            configureStore: ((OutputProfileStore, UUID, UUID) -> Void)? = nil
        ) throws {
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let houseMonitor = ProjectionMonitor(
                id: 1,
                identity: UUID().uuidString,
                name: "House",
                frame: CGRect(x: 0, y: 0, width: 1920, height: 1080)
            )
            let box = MonitorBox(monitors: [houseMonitor] + extraMonitors)
            monitorBox = box
            displays = ProjectionDisplayManager(displays: { box.monitors })
            store = OutputProfileStore(defaults: defaults, monitor: houseMonitor.target)
            houseID = try XCTUnwrap(store.document.destinations.first?.id)
            var ndi = OutputDestinationConfiguration(
                name: "Stream NDI",
                profileID: OutputProfile.audienceID,
                monitor: nil,
                workspaceID: homeID
            )
            ndi.ndi = .init(sourceName: "ControlPlane NDI")
            ndiID = ndi.id
            store.edit { $0.destinations.append(ndi) }
            unopenedID = try XCTUnwrap(store.addWorkspace(name: "Unopened"))
            configureStore?(store, homeID, unopenedID)
            outputs = OutputCoordinator(
                profiles: store,
                displays: displays,
                retainsPreparedSessions: true,
                network: network,
                driverFactory: { FakeOutputDriver() }
            )
        }

        func tearDown() {
            outputs.stopAllOutputs()
            store.flush()
            defaults.removePersistentDomain(forName: suite)
        }

        @MainActor
        final class MonitorBox {
            var monitors: [ProjectionMonitor]
            init(monitors: [ProjectionMonitor]) { self.monitors = monitors }
        }
    }
}
