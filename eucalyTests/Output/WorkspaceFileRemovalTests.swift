import AppKit
import SwiftUI
import XCTest
@testable import eucaly

@MainActor
final class WorkspaceFileRemovalTests: XCTestCase {
    func testClosedWorkspaceCurrentProtectsLyricsEveryMediaURLAndVirtualPDF() throws {
        let f = Fixture(); defer { f.close() }
        let owner = try XCTUnwrap(f.store.addWorkspace(name: "Closed controls"))
        let unopened = try XCTUnwrap(f.store.addWorkspace(name: "Never opened"))
        let session = f.outputs.session(workspace: owner)
        let lyrics = f.url("song.txt")
        session.setSlides(LyricsParser.parseDocument("Verse\nRetained lyrics").slides, lyricsSourceURL: lyrics)
        XCTAssertTrue(f.outputs.fileRemovalProblem(matchingFile: f.matcher(lyrics))?.contains("Closed controls") == true)

        let video = f.url("movie.mp4"), image = f.url("picture.png"), pdf = f.url("document.pdf")
        try f.writePDF(to: pdf)
        session.setSlides([
            slide(video: video), slide(image: image), PDFSlideCatalog.slide(url: pdf, pageIndex: 0)
        ])
        for url in [video, image, pdf] {
            XCTAssertNotNil(f.outputs.fileRemovalProblem(matchingFile: f.matcher(url)), "Every Current slide counts, including unselected media")
            XCTAssertTrue(f.outputs.referencedFileURLs.contains(url.standardizedFileURL))
        }
        session.setPDFSlideSource(.init(url: pdf, pageCount: 1000))
        XCTAssertTrue(session.slides.isEmpty)
        XCTAssertNotNil(f.outputs.fileRemovalProblem(matchingFile: f.matcher(pdf)), "Virtual PDFs have no materialized slide array")
        XCTAssertTrue(f.outputs.referencedFileURLs.contains(pdf.standardizedFileURL))
        XCTAssertNil(f.outputs.preparedSession(workspace: unopened))
        XCTAssertTrue(f.windows.controllers.isEmpty)
        XCTAssertTrue(f.ndi.starts.isEmpty)
        XCTAssertFalse(f.outputs.isRunning)
    }

    func testRejectedCurrentAndHiddenOutputKeepAcceptedSourceProtected() throws {
        let f = Fixture(); defer { f.close() }
        var output = OutputDestinationConfiguration(name: "Online", profileID: OutputProfile.audienceID, monitor: nil)
        output.ndi = .init(sourceName: "Isolated file-removal test")
        f.store.edit { $0.destinations.append(output) }
        let image = f.url("accepted.png")
        f.session.setSlides([slide(image: image)])
        XCTAssertTrue(f.outputs.presentLocal(f.session))
        f.session.setSlides([slide(window: 42)])
        XCTAssertFalse(f.outputs.presentLocal(f.session), "Picked windows cannot replace accepted NDI-only content")
        f.outputs.hide(for: f.session)
        let snapshot = f.outputs.snapshot(for: output.id)
        let revision = f.outputs.revision

        XCTAssertNotNil(f.outputs.fileRemovalProblem(matchingFile: f.matcher(image)))
        XCTAssertTrue(f.outputs.referencedFileURLs.contains(image.standardizedFileURL))
        XCTAssertEqual(f.outputs.snapshot(for: output.id).localMedia?.id, snapshot.localMedia?.id)
        XCTAssertEqual(f.outputs.snapshot(for: output.id).revision, snapshot.revision)
        XCTAssertEqual(f.outputs.revision, revision, "A safety query must not issue an output command")
        XCTAssertTrue(f.outputs.isOpen(output.id))
    }

    func testSelectedBackgroundRemainsProtectedWithoutPlaybackOrControls() throws {
        let f = Fixture(); defer { f.close() }
        let owner = try XCTUnwrap(f.store.addWorkspace(name: "Background"))
        let session = f.outputs.session(workspace: owner)
        let background = f.url("background.png")
        session.setBackgroundVisual(background)
        XCTAssertNotNil(f.outputs.fileRemovalProblem(matchingFile: f.matcher(background)))
        XCTAssertTrue(f.outputs.referencedFileURLs.contains(background.standardizedFileURL))
        XCTAssertFalse(f.outputs.isPlaybackRunning(workspace: owner))
        session.setBackgroundVisual(nil)
        XCTAssertNil(f.outputs.fileRemovalProblem(matchingFile: f.matcher(background)))
    }

    func testPreviewRemovalDoesNotRepublishAnUnrelatedLiveProgram() throws {
        let f = Fixture(); defer { f.close() }
        var output = OutputDestinationConfiguration(name: "Online", profileID: OutputProfile.audienceID, monitor: nil)
        output.ndi = .init(sourceName: "Unchanged file-removal program")
        f.store.edit { $0.destinations.append(output) }
        f.session.setSlides(LyricsParser.parseDocument("Verse\nKeep presenting").slides)
        XCTAssertTrue(f.outputs.presentLocal(f.session))
        let target = f.url("preview-only.txt")
        let flow = f.outputs.program(f.session.outputSourceID).flow
        flow.setPreviewSlides(LyricsParser.parseDocument("Verse\nRemove Preview").slides)
        flow.setPreviewSource(.file(target))
        let reservation = try reserve(f, at: target)
        let sent = f.ndi.snapshots.count, revision = f.outputs.revision
        let accepted = f.outputs.snapshot(for: output.id)

        XCTAssertTrue(f.outputs.finishFileRemoval(reservation, removed: true))
        XCTAssertTrue(flow.previewIsEmpty)
        XCTAssertEqual(f.ndi.snapshots.count, sent, "Removing a Preview source must not republish or refresh another program")
        XCTAssertEqual(f.outputs.revision, revision)
        XCTAssertEqual(f.outputs.snapshot(for: output.id).revision, accepted.revision)
        XCTAssertTrue(f.outputs.isOpen(output.id))
        XCTAssertEqual(f.session.currentSlideID, accepted.localMedia?.id)
    }

    func testPreviewRemovalCancelsOnlyMatchingSourceAndKeepsNewerPendingLoad() throws {
        let f = Fixture(); defer { f.close() }
        let flow = f.outputs.program(f.session.outputSourceID).flow
        let removed = f.url("removed.pdf"), next = f.url("next.txt")
        flow.setPreviewPDFSource(.init(url: removed, pageCount: 200))
        flow.setPreviewSource(.file(removed))
        let pending = flow.beginPreviewLoad(to: .file(next))
        let current = LyricsParser.parseDocument("Verse\nCurrent survives").slides
        f.session.setSlides(current)
        let currentRevision = f.session.documentRevision
        let reservation = try reserve(f, at: removed)

        XCTAssertFalse(flow.canLoadPreview)
        XCTAssertTrue(f.outputs.finishFileRemoval(reservation, removed: true))
        XCTAssertTrue(flow.previewIsEmpty)
        XCTAssertEqual(flow.pendingPreviewSource, .file(next))
        XCTAssertEqual(flow.previewLoadToken, pending)
        XCTAssertTrue(flow.completePreviewLoad(token: pending, source: .file(next)))
        XCTAssertEqual(f.session.currentSlideID, current.first?.id)
        XCTAssertEqual(f.session.documentRevision, currentRevision)
    }

    func testRemovingPendingSourcePreservesUnrelatedAcceptedPreviewAndRejectsLateCompletion() throws {
        let f = Fixture(); defer { f.close() }
        let flow = f.outputs.program(f.session.outputSourceID).flow
        let accepted = f.url("accepted.txt"), removed = f.url("pending.txt")
        let slides = LyricsParser.parseDocument("Verse\nKeep Preview").slides
        flow.setPreviewSlides(slides)
        flow.setPreviewSource(.file(accepted))
        let token = flow.beginPreviewLoad(to: .file(removed))
        XCTAssertTrue(f.outputs.referencedFileURLs.isSuperset(of: [accepted, removed]))
        let reservation = try reserve(f, at: removed)
        XCTAssertTrue(f.outputs.finishFileRemoval(reservation, removed: true))
        XCTAssertEqual(flow.previewSource, .file(accepted))
        XCTAssertEqual(flow.previewSelectionID, slides.first?.id)
        XCTAssertNil(flow.pendingPreviewSource)
        XCTAssertFalse(flow.completePreviewLoad(token: token, source: .file(removed)))
    }

    func testFailedRemovalKeepsPreviewAndStaleFinishCannotReleaseNewReservation() throws {
        let f = Fixture(); defer { f.close() }
        let flow = f.outputs.program(f.session.outputSourceID).flow
        let target = f.url("song.txt")
        let slides = LyricsParser.parseDocument("Verse\nKeep on failure").slides
        flow.setPreviewSlides(slides); flow.setPreviewSource(.file(target))
        let first = try reserve(f, at: target)
        XCTAssertNotNil(f.outputs.fileAdmissionProblem(for: target))
        XCTAssertTrue(f.outputs.finishFileRemoval(first, removed: false))
        XCTAssertEqual(flow.previewSource, .file(target))
        XCTAssertEqual(flow.previewSelectionID, slides.first?.id)
        let second = try reserve(f, at: target)
        XCTAssertFalse(f.outputs.finishFileRemoval(first, removed: true))
        XCTAssertNotNil(f.outputs.fileAdmissionProblem(for: target))
        XCTAssertEqual(flow.previewSelectionID, slides.first?.id)
        XCTAssertTrue(f.outputs.finishFileRemoval(second, removed: false))
        XCTAssertNil(f.outputs.fileAdmissionProblem(for: target))
    }

    func testFlowRefusesReservedSourceWithoutReplacingCurrentOrPreview() throws {
        let f = Fixture(); defer { f.close() }
        let flow = f.outputs.program(f.session.outputSourceID).flow
        let target = f.url("reserved.pdf")
        let old = LyricsParser.parseDocument("Verse\nKeep Current").slides
        f.session.setSlides(old)
        flow.setPreviewPDFSource(.init(url: target, pageCount: 200))
        flow.setPreviewSource(.file(target))
        let reservation = try reserve(f, at: target)
        let revision = f.session.documentRevision
        XCTAssertFalse(flow.setCurrentPDFSource(.init(url: target, pageCount: 200), in: f.session))
        XCTAssertFalse(flow.setCurrentSlides([slide(image: target)], in: f.session))
        XCTAssertEqual(f.session.currentSlideID, old.first?.id)
        XCTAssertEqual(f.session.documentRevision, revision)
        XCTAssertEqual(flow.previewSource, .file(target))
        XCTAssertEqual(flow.previewSlideCount, 200)
        XCTAssertTrue(f.outputs.finishFileRemoval(reservation, removed: false))
    }

    func testReservationSurvivesRequesterWorkspaceDeletionUntilExactCompletion() throws {
        let f = Fixture(); defer { f.close() }
        let remaining = try XCTUnwrap(f.store.addWorkspace(name: "Remaining"))
        let target = f.url("removing.txt")
        let reservation = try reserve(f, at: target)
        XCTAssertTrue(f.outputs.deleteWorkspace(f.session.outputSourceID))
        XCTAssertNotNil(f.outputs.fileAdmissionProblem(for: target))
        let otherSession = f.outputs.session(workspace: remaining)
        XCTAssertFalse(otherSession.setSlides(LyricsParser.parseDocument("Verse\nDo not accept").slides, lyricsSourceURL: target))
        XCTAssertTrue(otherSession.isEmpty)
        XCTAssertTrue(f.outputs.finishFileRemoval(reservation, removed: false))
        XCTAssertNil(f.outputs.fileAdmissionProblem(for: target))
        XCTAssertNil(f.outputs.preparedSession(workspace: f.session.outputSourceID))
    }

    func testPendingAcquisitionRejectsLateOriginalAndTrashPathsAfterSuccessWithoutBlockingFreshRequests() throws {
        let f = Fixture(); defer { f.close() }
        let original = f.url("late.txt"), trash = f.url("Trash/late.txt"), unrelated = f.url("other.txt")
        let pending = f.outputs.makeFileAcquisitionGuard()
        let reservation = try reserve(f, at: original)
        XCTAssertTrue(f.outputs.finishFileRemoval(reservation, removed: true, resultingURL: trash))

        XCTAssertEqual(pending(original), .removed)
        XCTAssertEqual(pending(trash), .removed, "A bookmark can follow the moved file before its resolver returns")
        XCTAssertEqual(pending(unrelated), .allowed)
        let fresh = f.outputs.makeFileAcquisitionGuard()
        XCTAssertEqual(fresh(original), .allowed)
        XCTAssertEqual(fresh(trash), .allowed, "Completed requests must not leave global permanent path bans")
        XCTAssertNil(f.outputs.fileAdmissionProblem(for: original))
    }

    func testUnknownRequestsDeferByExactReservationWhileKnownUnrelatedRequestCanComplete() throws {
        let f = Fixture(); defer { f.close() }
        let target = f.url("target.txt"), other = f.url("unrelated.txt")
        let unknown = f.outputs.makeFileAcquisitionGuard()
        let knownTarget = f.outputs.makeFileAcquisitionGuard(for: target)
        let knownOther = f.outputs.makeFileAcquisitionGuard(for: other)
        XCTAssertTrue(f.outputs.referencedFileURLs.isSuperset(of: [target, other]), "Pending picker sources participate in alias preparation")
        let reservation = try reserve(f, at: target)

        XCTAssertEqual(unknown(target), .deferred(reservation.id))
        XCTAssertEqual(unknown(other), .deferred(reservation.id), "Opaque results may already name an unknown Trash destination")
        XCTAssertEqual(knownTarget(target), .deferred(reservation.id))
        XCTAssertEqual(knownOther(other), .allowed)
        XCTAssertTrue(f.outputs.finishFileRemoval(reservation, removed: true))
        XCTAssertEqual(unknown(target), .removed)
        XCTAssertEqual(unknown(other), .allowed)
        XCTAssertEqual(knownOther(other), .allowed)
    }

    func testFailedRemovalDoesNotPoisonPendingAcquisitionAndStaleReceiptCannotAddFence() throws {
        let f = Fixture(); defer { f.close() }
        let target = f.url("kept.txt"), trash = f.url("Trash/kept.txt")
        let pending = f.outputs.makeFileAcquisitionGuard()
        let reservation = try reserve(f, at: target)
        let stale = OutputCoordinator.FileRemovalReservation(id: UUID(), requesterWorkspaceID: reservation.requesterWorkspaceID, url: target)
        XCTAssertFalse(f.outputs.finishFileRemoval(stale, removed: true, resultingURL: trash))
        XCTAssertEqual(pending(trash), .deferred(reservation.id))
        XCTAssertTrue(f.outputs.finishFileRemoval(reservation, removed: false))
        XCTAssertEqual(pending(target), .allowed)
        XCTAssertEqual(pending(trash), .allowed)
    }

    func testKnownSourceTicketRejectsChangedLateResultAndEndsWithItsGuardLifetime() throws {
        let f = Fixture(); defer { f.close() }
        let target = f.url("picked.txt"), changedResult = f.url("changed.txt")
        var guardRequest: ((URL) -> OutputCoordinator.FileAcquisitionAdmission)? = f.outputs.makeFileAcquisitionGuard(for: target)
        XCTAssertTrue(f.outputs.referencedFileURLs.contains(target))
        let reservation = try reserve(f, at: target)
        XCTAssertTrue(f.outputs.finishFileRemoval(reservation, removed: true))
        XCTAssertEqual(guardRequest?(changedResult), .removed, "A pending picker cannot commit its removed original through a changed result")
        guardRequest = nil
        XCTAssertFalse(f.outputs.referencedFileURLs.contains(target), "The coordinator must not retain request tickets after cancellation/completion")
        let next = f.outputs.makeFileAcquisitionGuard(for: changedResult)
        XCTAssertEqual(next(changedResult), .allowed)
        XCTAssertFalse(f.outputs.referencedFileURLs.contains(target))
    }

    func testNativeEditorQueriesUseLiveSourceInInactiveControlsWithoutClosingIt() throws {
        let f = Fixture(); defer { f.close() }
        let other = try XCTUnwrap(f.store.addWorkspace(name: "Editor"))
        _ = try XCTUnwrap(f.windows.restoreWindow(identifier: OutputWorkspaceWindows.identifier(for: other)))
        let commands = try XCTUnwrap(f.windows.controllers[other]?.commands)
        let view = OutputWorkspaceCloseConfirmation.ConfirmationView(frame: .zero)
        var source: URL? = f.url("open.txt")
        var closeChecks = 0
        view.editorFileURL = { source }
        view.shouldClose = { closeChecks += 1; return false }
        commands.closeConfirmation = view
        let target = try XCTUnwrap(source)
        XCTAssertTrue(f.windows.referencedFileURLs.contains(target))
        XCTAssertTrue(f.windows.fileRemovalProblem(matchingFile: f.matcher(target))?.contains("Editor") == true)
        switch f.windows.beginFileRemoval(at: target, requesterWorkspaceID: f.session.outputSourceID, matchingFile: f.matcher(target)) {
        case .admitted: XCTFail("An open editor source is protected even without unsaved changes")
        case .blocked: break
        }
        source = f.url("different.txt")
        XCTAssertNil(f.windows.fileRemovalProblem(matchingFile: f.matcher(target)))
        XCTAssertFalse(f.windows.referencedFileURLs.contains(target))
        XCTAssertEqual(closeChecks, 0, "File actions cannot implicitly close or prompt for an unrelated editor")
    }

    func testClosedRequesterStillFinishesAndNotifiesRemainingControlsWithPreparedIdentity() async throws {
        let f = Fixture(); defer { f.close() }
        let other = try XCTUnwrap(f.store.addWorkspace(name: "Other controls"))
        _ = try XCTUnwrap(f.windows.restoreWindow(identifier: OutputWorkspaceWindows.identifier(for: f.session.outputSourceID)))
        _ = try XCTUnwrap(f.windows.restoreWindow(identifier: OutputWorkspaceWindows.identifier(for: other)))
        let requester = try XCTUnwrap(f.windows.controllers[f.session.outputSourceID])
        let observer = try XCTUnwrap(f.windows.controllers[other])
        let view = OutputWorkspaceCloseConfirmation.ConfirmationView(frame: .zero)
        let target = f.url("remove.txt")
        try "Verse\nA file action fixture".write(to: target, atomically: true, encoding: .utf8)
        let candidate = try await LibraryFileActionService().prepareMoveToTrash(url: target, under: f.root,
            knownFileURLs: requester.commands.referencedFileURLs, cancellation: LibraryFileActionCancellation())
        var removedPaths: [URL] = []
        view.didRemoveFile = { prepared, _ in
            XCTAssertTrue(prepared === candidate)
            XCTAssertTrue(prepared.matches(target))
            removedPaths.append(prepared.url)
        }
        observer.commands.closeConfirmation = view
        let flow = f.outputs.program(other).flow
        flow.setPreviewSlides(LyricsParser.parseDocument("Verse\nRemove this Preview").slides)
        flow.setPreviewSource(.file(target))
        let reservation: OutputCoordinator.FileRemovalReservation
        switch requester.commands.beginFileRemoval(at: target, matchingFile: candidate.matches) {
        case .admitted(let token): reservation = token
        case .blocked(let message): XCTFail(message); return
        }
        requester.window?.close()
        XCTAssertNil(requester.commands.window)
        XCTAssertNotNil(f.outputs.fileAdmissionProblem(for: target))
        XCTAssertTrue(requester.commands.finishFileRemoval(reservation, candidate: candidate, removed: true))
        XCTAssertEqual(removedPaths, [target])
        XCTAssertTrue(flow.previewIsEmpty)
        XCTAssertNil(f.outputs.fileAdmissionProblem(for: target))
        XCTAssertFalse(requester.commands.finishFileRemoval(reservation, candidate: candidate, removed: true))
        XCTAssertEqual(removedPaths.count, 1)
    }

    func testPendingMultiFilePreviewRemovalRestartsRemainingFilesAndSettles() async throws {
        let f = try RealContentFixture(); defer { f.close() }
        let fileA = f.url("song-a.txt"), fileB = f.url("song-b.txt")
        try "Verse\nSong A".write(to: fileA, atomically: true, encoding: .utf8)
        try "Verse\nSong B".write(to: fileB, atomically: true, encoding: .utf8)

        let host = try await f.openWorkspace(OutputWorkspaceRecord.primaryID)
        let flow = f.outputs.program(OutputWorkspaceRecord.primaryID).flow
        let staleToken = flow.beginPreviewLoad(to: .files([fileA, fileB]))
        XCTAssertTrue(flow.isPreviewLoading)
        XCTAssertFalse(flow.canLoadPreview)

        let candidate = try await LibraryFileActionService().prepareMoveToTrash(
            url: fileA,
            under: f.root,
            knownFileURLs: host.commands.referencedFileURLs,
            cancellation: LibraryFileActionCancellation()
        )
        let reservation: OutputCoordinator.FileRemovalReservation
        switch host.commands.beginFileRemoval(at: fileA, matchingFile: candidate.matches) {
        case .admitted(let token): reservation = token
        case .blocked(let message): XCTFail(message); return
        }
        try FileManager.default.removeItem(at: fileA)

        XCTAssertTrue(f.windows.finishFileRemoval(reservation, candidate: candidate, removed: true))
        XCTAssertFalse(flow.completePreviewLoad(token: staleToken, source: .files([fileA, fileB])))
        XCTAssertNotEqual(
            flow.previewLoadToken,
            staleToken,
            "Removing A while pending [A, B] must cancel the stale token and restart load for [B]."
        )
        guard flow.previewLoadToken != staleToken else {
            XCTAssertFalse(flow.isPreviewLoading, "Pending [A, B] removal must not wedge isPreviewLoading == true.")
            return
        }

        try await until("restarted preview load settles on B") { !flow.isPreviewLoading }
        XCTAssertFalse(flow.isPreviewLoading)
        XCTAssertTrue(flow.canLoadPreview)
        XCTAssertEqual(flow.previewSource, .file(fileB))
        XCTAssertEqual(flow.previewSlides.first?.lines.first?.text, "Song B")
    }

    func testPendingMultiFilePreviewRemovalRestartsOnlyAffectedWorkspaceAndLeavesPeersUntouched() async throws {
        let f = try RealContentFixture(); defer { f.close() }
        let imageA = f.url("image-a.png"), songB = f.url("song-b.txt")
        let imageC = f.url("image-c.png"), songD = f.url("song-d.txt")
        try f.writePNG(to: imageA)
        try "Verse\nSong B".write(to: songB, atomically: true, encoding: .utf8)
        try f.writePNG(to: imageC)
        try "Verse\nSong D".write(to: songD, atomically: true, encoding: .utf8)

        let workspace1 = OutputWorkspaceRecord.primaryID
        let workspace2 = try XCTUnwrap(f.store.addWorkspace(name: "Filtered peer"))
        let workspace3 = try XCTUnwrap(f.store.addWorkspace(name: "Unrelated peer"))
        let host1 = try await f.openWorkspace(workspace1)
        _ = try await f.openWorkspace(workspace2)
        _ = try await f.openWorkspace(workspace3)

        let flow1 = f.outputs.program(workspace1).flow
        let flow2 = f.outputs.program(workspace2).flow
        let flow3 = f.outputs.program(workspace3).flow

        // Workspace 1: in-flight pending multi-file load [A, B].
        let staleToken1 = flow1.beginPreviewLoad(to: .files([imageA, songB]))
        // Workspace 2: already-loaded multi-file preview [A, C] (uses existing content filter).
        flow2.setPreviewSlides([slide(image: imageA), slide(image: imageC)])
        flow2.setPreviewSource(.files([imageA, imageC]))
        let token2Before = flow2.previewLoadToken
        // Workspace 3: unrelated already-loaded preview [D].
        flow3.setPreviewSlides(LyricsParser.parseDocument("Verse\nSong D").slides)
        flow3.setPreviewSource(.file(songD))
        let token3Before = flow3.previewLoadToken

        let candidate = try await LibraryFileActionService().prepareMoveToTrash(
            url: imageA,
            under: f.root,
            knownFileURLs: host1.commands.referencedFileURLs,
            cancellation: LibraryFileActionCancellation()
        )
        let reservation: OutputCoordinator.FileRemovalReservation
        switch host1.commands.beginFileRemoval(at: imageA, matchingFile: candidate.matches) {
        case .admitted(let token): reservation = token
        case .blocked(let message): XCTFail(message); return
        }
        try FileManager.default.removeItem(at: imageA)

        XCTAssertTrue(f.windows.finishFileRemoval(reservation, candidate: candidate, removed: true))

        // Peer workspaces must NOT receive workspace 1's remaining pending URLs [B].
        XCTAssertEqual(flow2.previewLoadToken, token2Before)
        XCTAssertFalse(flow2.isPreviewLoading)
        XCTAssertEqual(flow2.previewSource, .file(imageC))
        XCTAssertEqual(flow2.previewSlides.map(\.imageURL), [imageC])

        XCTAssertEqual(flow3.previewLoadToken, token3Before)
        XCTAssertFalse(flow3.isPreviewLoading)
        XCTAssertEqual(flow3.previewSource, .file(songD))
        XCTAssertEqual(flow3.previewSlides.first?.lines.first?.text, "Song D")

        // Workspace 1 must cancel stale [A, B], restart [B], and settle cleanly on B.
        XCTAssertFalse(flow1.completePreviewLoad(token: staleToken1, source: .files([imageA, songB])))
        XCTAssertNotEqual(
            flow1.previewLoadToken,
            staleToken1,
            "Workspace 1 must cancel stale [A, B] and restart preview load for [B]."
        )
        guard flow1.previewLoadToken != staleToken1 else {
            XCTAssertFalse(flow1.isPreviewLoading, "Workspace 1 must not wedge isPreviewLoading == true.")
            return
        }

        try await until("workspace 1 settles on B") { !flow1.isPreviewLoading }
        XCTAssertFalse(flow1.isPreviewLoading)
        XCTAssertTrue(flow1.canLoadPreview)
        XCTAssertEqual(flow1.previewSource, .file(songB))
        XCTAssertEqual(flow1.previewSlides.first?.lines.first?.text, "Song B")

        // Peers remain untouched after workspace 1 settles.
        XCTAssertEqual(flow2.previewLoadToken, token2Before)
        XCTAssertFalse(flow2.isPreviewLoading)
        XCTAssertEqual(flow2.previewSource, .file(imageC))
        XCTAssertEqual(flow2.previewSlides.map(\.imageURL), [imageC])
        XCTAssertEqual(flow3.previewLoadToken, token3Before)
        XCTAssertFalse(flow3.isPreviewLoading)
        XCTAssertEqual(flow3.previewSource, .file(songD))
        XCTAssertEqual(flow3.previewSlides.first?.lines.first?.text, "Song D")
    }

    private func until(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard condition() else {
            XCTFail("Timed out waiting for: \(description)")
            throw NSError(domain: "WorkspaceFileRemovalTests", code: 1)
        }
    }

    private func reserve(_ f: Fixture, at url: URL) throws -> OutputCoordinator.FileRemovalReservation {
        switch f.outputs.beginFileRemoval(at: url, requesterWorkspaceID: f.session.outputSourceID, matchingFile: f.matcher(url)) {
        case .admitted(let token): return token
        case .blocked(let message):
            XCTFail(message)
            return try XCTUnwrap(nil as OutputCoordinator.FileRemovalReservation?)
        }
    }

    private func slide(video: URL? = nil, image: URL? = nil, window: CGWindowID? = nil) -> Slide {
        let content: SlideContent
        if let video { content = .video(video) }
        else if let image { content = .image(image) }
        else if let window { content = .capturedWindow(window) }
        else { content = .lyrics([]) }
        return Slide(index: 0, content: content, label: "Fixture")
    }

    @MainActor private final class Fixture {
        let suite = "WorkspaceFileRemoval.\(UUID())"
        let defaults: UserDefaults
        let root: URL
        let store: OutputProfileStore
        let ndi = RecordingNetworkOutput()
        let outputs: OutputCoordinator
        let session: PresentationSession
        let windows: OutputWorkspaceWindows
        init() {
            defaults = UserDefaults(suiteName: suite)!
            root = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-file-removal-\(UUID())", isDirectory: true)
            try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            store = OutputProfileStore(defaults: defaults)
            store.edit { $0.destinations = []; $0.profileTargets = [:] }
            outputs = OutputCoordinator(profiles: store, displays: ProjectionDisplayManager(displays: { [] }),
                                        retainsPreparedSessions: true, network: ndi)
            session = outputs.session(workspace: OutputWorkspaceRecord.primaryID)
            windows = makeWorkspaceWindows(outputs: outputs, defaults: defaults)
        }
        func url(_ name: String) -> URL { root.appendingPathComponent(name).standardizedFileURL }
        func matcher(_ url: URL) -> (URL) -> Bool { { $0.standardizedFileURL == url.standardizedFileURL } }
        func writePDF(to url: URL) throws {
            let consumer = try XCTUnwrap(CGDataConsumer(url: url as CFURL))
            var box = CGRect(x: 0, y: 0, width: 64, height: 64)
            let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
            context.beginPDFPage(nil); context.endPDFPage(); context.closePDF()
        }
        func close() {
            for window in windows.windows.values { window.close() }
            outputs.stopAllOutputs()
            store.flush(); defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }

    func testTrashingSharedLibraryFileMarksUnopenedWorkspacePlaylistEntryUnavailable() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileRemovalPlaylist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let song = root.appendingPathComponent("Shared.txt")
        try "Verse\nShared".write(to: song, atomically: true, encoding: .utf8)

        let profiles = OutputProfileStore(defaults: nil)
        let secondaryID = try XCTUnwrap(profiles.addWorkspace(name: "Secondary"))
        let outputs = OutputCoordinator(profiles: profiles, displays: ProjectionDisplayManager(displays: { [] }))
        outputs.configurePlaylistLibraryRoot(root)

        let homeStore = outputs.playlistStore(workspace: OutputWorkspaceRecord.primaryID)
        let secondaryStore = outputs.playlistStore(workspace: secondaryID)
        let homeEntry = try XCTUnwrap(homeStore.add(url: song, after: nil, titleForURL: { $0.lastPathComponent }))
        let secondaryEntry = try XCTUnwrap(secondaryStore.add(url: song, after: nil, titleForURL: { $0.lastPathComponent }))
        XCTAssertNil(outputs.preparedSession(workspace: secondaryID))

        let plane = outputs.makeControlPlane()
        XCTAssertEqual(plane.workspaceSnapshot(workspace: secondaryID)?.playlist.items, [
            .init(entryID: secondaryEntry, title: "Shared.txt", isAvailable: true)
        ])

        let reservation: OutputCoordinator.FileRemovalReservation
        switch outputs.beginFileRemoval(
            at: song,
            requesterWorkspaceID: OutputWorkspaceRecord.primaryID,
            matchingFile: { $0.standardizedFileURL == song.standardizedFileURL }
        ) {
        case .admitted(let r): reservation = r
        case .blocked(let msg): XCTFail(msg); return
        }
        try FileManager.default.removeItem(at: song)
        XCTAssertTrue(outputs.finishFileRemoval(reservation, removed: true))

        XCTAssertEqual(plane.workspaceSnapshot(workspace: OutputWorkspaceRecord.primaryID)?.playlist.items, [
            .init(entryID: homeEntry, title: "Shared.txt", isAvailable: false)
        ])
        XCTAssertEqual(plane.workspaceSnapshot(workspace: secondaryID)?.playlist.items, [
            .init(entryID: secondaryEntry, title: "Shared.txt", isAvailable: false)
        ])
        XCTAssertNil(outputs.preparedSession(workspace: secondaryID))
    }

    @MainActor private final class RealContentFixture {
        let suite = "WorkspaceFileRemovalContent.\(UUID())"
        let defaults: UserDefaults
        let root: URL
        let dbRoot: URL
        let index: LibraryTextSearchIndex
        let inventory: LibraryInventoryStore
        let store: OutputProfileStore
        let outputs: OutputCoordinator
        let updates = AppUpdateViewModel(driver: WorkspaceUpdateDriver())
        let windows: OutputWorkspaceWindows
        private let searchModelsBox = SearchModelsBox()

        init() throws {
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("workspace-file-removal-content-\(UUID())", isDirectory: true)
            dbRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("workspace-file-removal-db-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dbRoot, withIntermediateDirectories: true)
            defaults.set(root.path, forKey: "libraryRootPath")
            index = LibraryTextSearchIndex(databaseURL: dbRoot.appendingPathComponent("index.sqlite"))
            inventory = LibraryInventoryStore(index: index)
            store = OutputProfileStore(defaults: defaults)
            store.edit { $0.destinations = []; $0.profileTargets = [:] }
            outputs = OutputCoordinator(
                profiles: store,
                displays: ProjectionDisplayManager(displays: { [] }),
                retainsPreparedSessions: true,
                network: RecordingNetworkOutput()
            )
            let defaultsRef = defaults
            let indexRef = index
            let inventoryRef = inventory
            let updatesRef = updates
            let box = searchModelsBox
            windows = OutputWorkspaceWindows(
                outputs: outputs,
                updates: updatesRef,
                defaults: defaultsRef,
                autosavesWindowFrames: false,
                contentFactory: { session, commands in
                    let menu = OutputWorkspaceMenuController(
                        workspaces: commands.workspaceWindows!,
                        workspaceID: session.outputSourceID
                    )
                    let model = LibrarySearchModel(index: indexRef)
                    box.models.append(model)
                    return OutputWorkspaceWindowController.hostingController(
                        rootView: ContentView(
                            session: session,
                            commands: commands,
                            workspaceMenu: menu,
                            librarySearch: model,
                            libraryInventory: inventoryRef,
                            controlPreferences: defaultsRef
                        )
                        .environmentObject(updatesRef)
                        .defaultAppStorage(defaultsRef)
                    )
                }
            )
        }

        func url(_ name: String) -> URL { root.appendingPathComponent(name).standardizedFileURL }

        func writePNG(to url: URL) throws {
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: 2,
                pixelsHigh: 2,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ))
            let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try data.write(to: url, options: .atomic)
        }

        func openWorkspace(_ id: UUID) async throws -> OutputWorkspaceWindowController {
            let host = try XCTUnwrap(windows.openInNewWindow(id))
            let window = try XCTUnwrap(host.window)
            window.layoutIfNeeded()
            window.contentView?.layoutSubtreeIfNeeded()
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while (host.commands.closeConfirmation == nil || inventory.snapshot(root: root)?.isLoading != false),
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard host.commands.closeConfirmation != nil else {
                XCTFail("Controls closeConfirmation did not mount for workspace \(id)")
                throw NSError(domain: "WorkspaceFileRemovalTests", code: 2)
            }
            return host
        }

        func close() {
            for model in searchModelsBox.models { model.cancelDebounce() }
            for window in windows.windows.values { window.close() }
            outputs.stopAllOutputs()
            store.flush()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbRoot)
        }

        @MainActor private final class SearchModelsBox {
            var models: [LibrarySearchModel] = []
        }
    }
}
