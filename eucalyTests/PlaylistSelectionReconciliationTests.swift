import XCTest
@testable import eucaly

final class PlaylistSelectionReconciliationTests: XCTestCase {
    func testRemovingThePrimaryRetainsOtherSelectedIDsWithoutAcceptingAReplacement() {
        let first = UUID(), primary = UUID(), third = UUID()
        let reconciled = PlaylistSelectionReconciliation(
            selectedIDs: [first, primary, third], primaryID: primary, availableIDs: [first, third])
        XCTAssertEqual(reconciled.selectedIDs, [first, third])
        XCTAssertNil(reconciled.primaryID, "Surviving highlights are not a new Preview acceptance")
    }

    func testRemovingANonprimaryRetainsThePrimaryAndEverySurvivingHighlight() {
        let first = UUID(), primary = UUID(), third = UUID()
        let reconciled = PlaylistSelectionReconciliation(
            selectedIDs: [first, primary, third], primaryID: primary, availableIDs: [primary, third])
        XCTAssertEqual(reconciled.selectedIDs, [primary, third])
        XCTAssertEqual(reconciled.primaryID, primary)
    }

    func testAnUnrelatedRemovalDoesNotChangeSelection() {
        let first = UUID(), primary = UUID(), unselected = UUID()
        let before = PlaylistSelectionReconciliation(
            selectedIDs: [first, primary], primaryID: primary, availableIDs: [first, primary, unselected])
        let after = PlaylistSelectionReconciliation(
            selectedIDs: before.selectedIDs, primaryID: before.primaryID, availableIDs: [first, primary])
        XCTAssertEqual(after, before)
    }

    func testRemovingTheLastSelectedIdentityDoesNotSelectAnUnrelatedRemainingRow() {
        let primary = UUID(), unselected = UUID()
        let reconciled = PlaylistSelectionReconciliation(
            selectedIDs: [primary], primaryID: primary, availableIDs: [unselected])
        XCTAssertTrue(reconciled.selectedIDs.isEmpty)
        XCTAssertNil(reconciled.primaryID)
    }

    func testAnEmptySavedPlaylistRetiresStaleSelection() {
        let primary = UUID(), stale = UUID()
        let reconciled = PlaylistSelectionReconciliation(
            selectedIDs: [primary, stale], primaryID: primary, availableIDs: [])
        XCTAssertTrue(reconciled.selectedIDs.isEmpty)
        XCTAssertNil(reconciled.primaryID)
    }

    func testMoveAvailabilityRetiresStaleIDsAndDisablesEmptySelections() {
        let first = UUID(), last = UUID(), stale = UUID()
        let staleOnly = PlaylistMoveAvailability(selectedIDs: [stale], orderedIDs: [first, last])
        XCTAssertTrue(staleOnly.selectedIDs.isEmpty)
        XCTAssertFalse(staleOnly.canMoveUp)
        XCTAssertFalse(staleOnly.canMoveDown)

        let emptyPlaylist = PlaylistMoveAvailability(selectedIDs: [first], orderedIDs: [])
        XCTAssertTrue(emptyPlaylist.selectedIDs.isEmpty)
        XCTAssertFalse(emptyPlaylist.canMoveUp)
        XCTAssertFalse(emptyPlaylist.canMoveDown)
    }

    func testMoveAvailabilityAccountsForBoundariesAndDisjointSelectedBlocks() {
        let first = UUID(), second = UUID(), third = UUID(), last = UUID()
        let ordered = [first, second, third, last]
        let topBlock = PlaylistMoveAvailability(selectedIDs: [first, second], orderedIDs: ordered)
        XCTAssertFalse(topBlock.canMoveUp)
        XCTAssertTrue(topBlock.canMoveDown)
        let bottomBlock = PlaylistMoveAvailability(selectedIDs: [third, last], orderedIDs: ordered)
        XCTAssertTrue(bottomBlock.canMoveUp)
        XCTAssertFalse(bottomBlock.canMoveDown)
        let allRows = PlaylistMoveAvailability(selectedIDs: Set(ordered), orderedIDs: ordered)
        XCTAssertFalse(allRows.canMoveUp)
        XCTAssertFalse(allRows.canMoveDown)
        let disjoint = PlaylistMoveAvailability(selectedIDs: [first, third], orderedIDs: ordered)
        XCTAssertTrue(disjoint.canMoveUp)
        XCTAssertTrue(disjoint.canMoveDown)
    }

    @MainActor
    func testMoveAvailabilityMatchesSavedOrderChangesForEverySelection() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PlaylistStore()
        XCTAssertTrue(store.load(fromRoot: root))
        var ordered: [UUID] = []
        for title in ["First", "Second", "Third", "Fourth"] {
            ordered.append(try XCTUnwrap(store.add(
                url: root.appendingPathComponent(title + ".txt"),
                after: nil,
                titleForURL: { $0.lastPathComponent }
            )))
        }
        let document = PlaylistStore.playlistDocumentURL(for: store.workspaceID, in: root)
        let originalDocument = try Data(contentsOf: document)
        let staleID = UUID()
        for mask in 0..<(1 << ordered.count) {
            var selected = Set(ordered.enumerated().compactMap { index, id in
                mask & (1 << index) == 0 ? nil : id
            })
            selected.insert(staleID)
            let availability = PlaylistMoveAvailability(selectedIDs: selected, orderedIDs: ordered)

            XCTAssertTrue(store.moveUp(ids: selected, titleForURL: { $0.lastPathComponent }))
            XCTAssertEqual(availability.canMoveUp, store.entries.map(\.id) != ordered, "Up for selection mask \(mask)")
            try originalDocument.write(to: document, options: .atomic)
            XCTAssertTrue(store.load(fromRoot: root))

            XCTAssertTrue(store.moveDown(ids: selected, titleForURL: { $0.lastPathComponent }))
            XCTAssertEqual(availability.canMoveDown, store.entries.map(\.id) != ordered, "Down for selection mask \(mask)")
            try originalDocument.write(to: document, options: .atomic)
            XCTAssertTrue(store.load(fromRoot: root))
        }
    }

    @MainActor
    func testOneSavedRemovalReconcilesIndependentWorkspaceSelections() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PlaylistStore()
        XCTAssertTrue(store.load(fromRoot: root))
        let first = try XCTUnwrap(store.add(
            url: root.appendingPathComponent("First.txt"), after: nil, titleForURL: { $0.lastPathComponent }))
        let primary = try XCTUnwrap(store.add(
            url: root.appendingPathComponent("Second.txt"), after: nil, titleForURL: { $0.lastPathComponent }))
        let third = try XCTUnwrap(store.add(
            url: root.appendingPathComponent("Third.txt"), after: nil, titleForURL: { $0.lastPathComponent }))
        XCTAssertTrue(store.remove(ids: [primary], titleForURL: { $0.lastPathComponent }))
        let available = Set(store.entries.map(\.id))
        let firstWorkspace = PlaylistSelectionReconciliation(
            selectedIDs: [first, primary], primaryID: primary, availableIDs: available)
        let secondWorkspace = PlaylistSelectionReconciliation(
            selectedIDs: [primary, third], primaryID: third, availableIDs: available)
        XCTAssertEqual(firstWorkspace.selectedIDs, [first])
        XCTAssertNil(firstWorkspace.primaryID)
        XCTAssertEqual(secondWorkspace.selectedIDs, [third])
        XCTAssertEqual(secondWorkspace.primaryID, third)
        XCTAssertEqual(store.entries.map(\.id), [first, third])
    }

    @MainActor
    func testFailedRemovalRetainsSelectionFromTheLastReadableSavedPlaylist() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PlaylistStore()
        XCTAssertTrue(store.load(fromRoot: root))
        let first = try XCTUnwrap(store.add(
            url: root.appendingPathComponent("First.txt"), after: nil, titleForURL: { $0.lastPathComponent }))
        let primary = try XCTUnwrap(store.add(
            url: root.appendingPathComponent("Second.txt"), after: nil, titleForURL: { $0.lastPathComponent }))
        let before = PlaylistSelectionReconciliation(
            selectedIDs: [first, primary], primaryID: primary, availableIDs: Set(store.entries.map(\.id)))
        let document = PlaylistStore.playlistDocumentURL(for: store.workspaceID, in: root)
        let unreadable = Data("not a readable playlist".utf8)
        try unreadable.write(to: document)
        XCTAssertFalse(store.remove(ids: [primary], titleForURL: { $0.lastPathComponent }))
        let after = PlaylistSelectionReconciliation(
            selectedIDs: before.selectedIDs, primaryID: before.primaryID, availableIDs: Set(store.entries.map(\.id)))
        XCTAssertEqual(after, before)
        XCTAssertEqual(try Data(contentsOf: document), unreadable)
        XCTAssertNotNil(store.lastError)
    }

    @MainActor
    func testPreviewStatePlaylistCueDispositionExhaustiveMatrix() {
        let doc = PresentationDocument.slides(LyricsParser.parseDocument("Verse\nHello").slides)
        let sampleURL = URL(fileURLWithPath: "/tmp/song.txt")
        let contents: [(String, PresentationFlowController.PreviewContentState, PresentationFlowController.PreviewState.PlaylistCueDisposition)] = [
            ("empty.none", .empty(source: .none), .clearPlaylistCue),
            ("empty.files", .empty(source: .files([sampleURL])), .clearPlaylistCue),
            ("empty.window", .empty(source: .window(1)), .clearPlaylistCue),
            ("empty.lyrics", .empty(source: .lyrics), .clearPlaylistCue),
            ("loaded.none", .loaded(document: doc, source: .none), .clearPlaylistCue),
            ("loaded.files", .loaded(document: doc, source: .files([sampleURL])), .retainPlaylistCue),
            ("loaded.window", .loaded(document: doc, source: .window(1)), .clearPlaylistCue),
            ("loaded.lyrics", .loaded(document: doc, source: .lyrics), .clearPlaylistCue),
            ("unavailable", .unavailable(message: "Missing"), .retainPlaylistCue),
        ]
        for (name, content, expected) in contents {
            let settled = PresentationFlowController.PreviewState(content: content, pendingLoad: nil)
            XCTAssertEqual(settled.playlistCueDisposition, expected, "settled \(name)")

            let pendingFiles = PresentationFlowController.PreviewState(
                content: content,
                pendingLoad: .init(source: .files([sampleURL]))
            )
            XCTAssertEqual(pendingFiles.playlistCueDisposition, .retainPlaylistCue, "pending files over \(name)")

            for clearingSource in [
                PresentationFlowController.PreviewSource.none,
                .window(9),
                .lyrics,
            ] {
                let pendingOther = PresentationFlowController.PreviewState(
                    content: content,
                    pendingLoad: .init(source: clearingSource)
                )
                XCTAssertEqual(pendingOther.playlistCueDisposition, .clearPlaylistCue, "pending \(clearingSource) over \(name)")
            }
        }
    }

    @MainActor
    func testUnifiedSelectionAndUnavailableCueRemovalAndDraftToPreviewClearing() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let song = root.appendingPathComponent("Song.txt")
        let missing = root.appendingPathComponent("Missing.txt")
        try "Verse\nHello".write(to: song, atomically: true, encoding: .utf8)

        let outputs = OutputCoordinator(
            profiles: OutputProfileStore(defaults: nil),
            displays: ProjectionDisplayManager(displays: { [] })
        )
        outputs.configurePlaylistLibraryRoot(root)
        let store = outputs.playlistStore(workspace: OutputWorkspaceRecord.primaryID)
        let flow = outputs.program(OutputWorkspaceRecord.primaryID).flow

        let songID = try XCTUnwrap(store.add(url: song, after: nil, titleForURL: { $0.lastPathComponent }))
        let missingID = try XCTUnwrap(store.add(url: missing, after: nil, titleForURL: { $0.lastPathComponent }))

        // Cue missing entry and show unavailable preview -> cue retained.
        store.setSelection(.playlist(primary: missingID, entryIDs: [missingID]))
        flow.showUnavailablePreview("Missing")
        XCTAssertEqual(store.cuedEntryID, missingID)

        // Removing missing entry clears cue with no stuck highlight.
        XCTAssertTrue(store.remove(ids: [missingID], titleForURL: { $0.lastPathComponent }))
        XCTAssertNil(store.cuedEntryID)
        XCTAssertEqual(store.selection, .none)

        // Cue song entry -> clearPreviewDocument clears cue.
        store.setSelection(.playlist(primary: songID, entryIDs: [songID]))
        XCTAssertEqual(store.cuedEntryID, songID)
        flow.clearPreviewDocument()
        XCTAssertNil(store.cuedEntryID)
        XCTAssertEqual(store.selection, .none)

        // Cue song entry -> setting .lyrics (e.g. Draft -> Preview) clears cue.
        store.setSelection(.playlist(primary: songID, entryIDs: [songID]))
        flow.setPreviewSource(.lyrics)
        XCTAssertNil(store.cuedEntryID)
        XCTAssertEqual(store.selection, .none)

        // Library selection is untouched when flow clears.
        store.setSelection(.library(primary: song, urls: [song]))
        flow.clearPreviewDocument()
        XCTAssertEqual(store.selection, .library(primary: song.standardizedFileURL, urls: [song.standardizedFileURL]))
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("eucaly-playlist-selection-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}
