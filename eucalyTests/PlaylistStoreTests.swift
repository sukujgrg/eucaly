import XCTest
import Combine
@testable import eucaly

@MainActor
final class PlaylistStoreTests: XCTestCase {
    private let filenameTitle: (URL) -> String = { $0.lastPathComponent }

    func testLoadFromRootNeverCreatesPlaylistDirectoryOnRead() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let playlistDir = PlaylistStore.playlistDirectoryURL(in: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: playlistDir.path))

        let store = PlaylistStore()
        XCTAssertTrue(store.load(fromRoot: root))
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: playlistDir.path),
                       "Reading an empty library must not create Playlist/ directory")

        // Writing creates Playlist/ and <workspaceID>.json.
        let id = try XCTUnwrap(store.add(
            url: root.appendingPathComponent("First.txt"), after: nil, titleForURL: filenameTitle))
        XCTAssertTrue(FileManager.default.fileExists(atPath: playlistDir.path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: PlaylistStore.playlistDocumentURL(for: OutputWorkspaceRecord.primaryID, in: root).path))
        XCTAssertEqual(store.entries.map(\.id), [id])
    }

    func testDifferentWorkspaceIDsAreIsolatedAndSameIDSharesPersistence() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let idA = OutputWorkspaceRecord.primaryID
        let idB = UUID()

        let storeA1 = PlaylistStore(workspaceID: idA)
        let storeA2 = PlaylistStore(workspaceID: idA)
        let storeB = PlaylistStore(workspaceID: idB)
        storeA1.load(fromRoot: root)
        storeA2.load(fromRoot: root)
        storeB.load(fromRoot: root)

        let firstID = try XCTUnwrap(storeA1.add(
            url: root.appendingPathComponent("First.txt"), after: nil, titleForURL: filenameTitle))
        let secondID = try XCTUnwrap(storeA2.add(
            url: root.appendingPathComponent("Second.txt"), after: firstID, titleForURL: filenameTitle))
        let thirdID = try XCTUnwrap(storeA1.add(
            url: root.appendingPathComponent("Third.txt"), after: firstID, titleForURL: filenameTitle))
        let bID = try XCTUnwrap(storeB.add(
            url: root.appendingPathComponent("Other.txt"), after: nil, titleForURL: filenameTitle))

        let reopenedA = PlaylistStore(workspaceID: idA)
        reopenedA.load(fromRoot: root)
        XCTAssertEqual(reopenedA.entries.map(\.id), [firstID, thirdID, secondID])
        XCTAssertEqual(reopenedA.entries, storeA1.entries)

        let reopenedB = PlaylistStore(workspaceID: idB)
        reopenedB.load(fromRoot: root)
        XCTAssertEqual(reopenedB.entries.map(\.id), [bID])
        XCTAssertEqual(reopenedB.entries.map(\.relativePath), ["Other.txt"])
    }

    func testStaleStoreWithSameIDReordersAndRemovesUsingLatestSavedSnapshot() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspaceID = UUID()
        let first = PlaylistStore(workspaceID: workspaceID)
        let second = PlaylistStore(workspaceID: workspaceID)
        first.load(fromRoot: root)
        second.load(fromRoot: root)

        let firstID = try XCTUnwrap(first.add(
            url: root.appendingPathComponent("First.txt"), after: nil, titleForURL: filenameTitle))
        let secondID = try XCTUnwrap(first.add(
            url: root.appendingPathComponent("Second.txt"), after: nil, titleForURL: filenameTitle))
        second.moveUp(ids: [secondID], titleForURL: filenameTitle)
        XCTAssertEqual(second.entries.map(\.id), [secondID, firstID])

        first.moveDown(ids: [secondID], titleForURL: filenameTitle)
        XCTAssertEqual(first.entries.map(\.id), [firstID, secondID])
        second.remove(ids: [firstID], titleForURL: filenameTitle)
        first.load(fromRoot: root)
        XCTAssertEqual(first.entries.map(\.id), [secondID])
    }

    func testAnUnreadablePlaylistIsNotOverwrittenByAMutation() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspaceID = UUID()
        let store = PlaylistStore(workspaceID: workspaceID)
        store.load(fromRoot: root)
        let firstID = try XCTUnwrap(store.add(
            url: root.appendingPathComponent("First.txt"), after: nil, titleForURL: filenameTitle))
        let documentURL = PlaylistStore.playlistDocumentURL(for: workspaceID, in: root)
        let unreadableDocument = Data("not a playlist document".utf8)
        try unreadableDocument.write(to: documentURL)

        XCTAssertNil(store.add(
            url: root.appendingPathComponent("Second.txt"), after: nil, titleForURL: filenameTitle))
        XCTAssertTrue(store.lastError?.hasPrefix("Could not save Playlist:") == true)
        XCTAssertFalse(store.remove(ids: [firstID], titleForURL: filenameTitle))
        XCTAssertEqual(try Data(contentsOf: documentURL), unreadableDocument)
        XCTAssertEqual(store.entries.map(\.id), [firstID])
    }

    func testFailedRemoveAndReorderKeepSavedEntriesAndReportFailure() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PlaylistStore()
        store.load(fromRoot: root)
        let firstID = try XCTUnwrap(store.add(
            url: root.appendingPathComponent("First.txt"), after: nil, titleForURL: filenameTitle))
        let secondID = try XCTUnwrap(store.add(
            url: root.appendingPathComponent("Second.txt"), after: nil, titleForURL: filenameTitle))
        let savedEntries = store.entries
        let document = PlaylistStore.playlistDocumentURL(for: store.workspaceID, in: root)
        let savedData = try Data(contentsOf: document)
        try Data("invalid playlist".utf8).write(to: document)

        XCTAssertFalse(store.remove(ids: [firstID], titleForURL: filenameTitle))
        XCTAssertEqual(store.entries, savedEntries)
        XCTAssertTrue(store.lastError?.hasPrefix("Could not save Playlist:") == true)
        XCTAssertFalse(store.moveUp(ids: [secondID], titleForURL: filenameTitle))
        XCTAssertFalse(store.moveDown(ids: [firstID], titleForURL: filenameTitle))
        XCTAssertEqual(store.entries, savedEntries)

        try savedData.write(to: document)
        XCTAssertTrue(store.moveUp(ids: [secondID], titleForURL: filenameTitle))
        XCTAssertEqual(store.entries.map(\.id), [secondID, firstID])
        XCTAssertNil(store.lastError)
    }

    func testReloadFailureRetainsExistingPlaylistButClearsOnRootRetarget() throws {
        let root = try makeRoot(), otherRoot = try makeRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: otherRoot)
        }
        let store = PlaylistStore()
        XCTAssertTrue(store.load(fromRoot: root))
        let id = try XCTUnwrap(store.add(
            url: root.appendingPathComponent("First.txt"), after: nil, titleForURL: filenameTitle))
        try Data("invalid playlist".utf8).write(to: PlaylistStore.playlistDocumentURL(for: store.workspaceID, in: root))

        XCTAssertFalse(store.load(fromRoot: root))
        XCTAssertEqual(store.entries.map(\.id), [id])
        XCTAssertTrue(store.lastError?.hasPrefix("Could not read Playlist:") == true)

        try FileManager.default.createDirectory(at: PlaylistStore.playlistDirectoryURL(in: otherRoot), withIntermediateDirectories: true)
        try Data("invalid playlist".utf8).write(to: PlaylistStore.playlistDocumentURL(for: store.workspaceID, in: otherRoot))
        XCTAssertFalse(store.load(fromRoot: otherRoot))
        XCTAssertTrue(store.entries.isEmpty)
    }

    func testLegacyMigrationOutcomesAndReadBackCleanupAndCorruptLock() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let playlistDir = PlaylistStore.playlistDirectoryURL(in: root)
        let legacyURL = PlaylistStore.legacyPlaylistDocumentURL(in: root)
        let primaryURL = PlaylistStore.playlistDocumentURL(for: OutputWorkspaceRecord.primaryID, in: root)
        let unknownURL = playlistDir.appendingPathComponent("custom-notes.json")

        // 1. No legacy document.
        XCTAssertEqual(PlaylistStore.migrateLegacyPlaylistIfNeeded(in: root), .noLegacyDocument)
        XCTAssertFalse(FileManager.default.fileExists(atPath: playlistDir.path))

        try FileManager.default.createDirectory(at: playlistDir, withIntermediateDirectories: true)
        let entryID = UUID()
        let legacyJSON = Data("""
        {"version":1,"entries":[{"id":"\(entryID.uuidString)","relativePath":"Song.txt","addedAt":0}]}
        """.utf8)
        try legacyJSON.write(to: legacyURL)
        let unknownData = Data("{\"keep\":true}".utf8)
        try unknownData.write(to: unknownURL)

        // 2. Primary workspace absent -> skipped.
        XCTAssertEqual(
            PlaylistStore.migrateLegacyPlaylistIfNeeded(in: root, primaryWorkspaceExists: false),
            .skippedPrimaryWorkspaceAbsent
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: primaryURL.path))

        // 3. Read-back verification failure cleans up <primaryID>.json and keeps legacy.
        let verifyOutcome = PlaylistStore.migrateLegacyPlaylistIfNeeded(
            in: root,
            primaryWorkspaceExists: true,
            verifyReadBack: { _, _ in
                throw NSError(domain: "Test", code: 99, userInfo: [NSLocalizedDescriptionKey: "verify failed"])
            }
        )
        XCTAssertEqual(verifyOutcome, .failed("verify failed"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: primaryURL.path),
                       "Failed read-back verification must delete partial <primaryID>.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyURL.path))

        // 4. Successful migration moves entries, removes legacy, and preserves unknown JSON.
        XCTAssertEqual(
            PlaylistStore.migrateLegacyPlaylistIfNeeded(in: root, primaryWorkspaceExists: true),
            .migrated(entryCount: 1)
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: primaryURL.path))
        XCTAssertEqual(try Data(contentsOf: unknownURL), unknownData)

        let primaryStore = PlaylistStore(workspaceID: OutputWorkspaceRecord.primaryID)
        XCTAssertTrue(primaryStore.load(fromRoot: root))
        XCTAssertEqual(primaryStore.entries.map(\.id), [entryID])

        // 5. Existing primary document is kept when a legacy file reappears.
        try legacyJSON.write(to: legacyURL)
        XCTAssertEqual(
            PlaylistStore.migrateLegacyPlaylistIfNeeded(in: root, primaryWorkspaceExists: true),
            .keptExistingPrimaryDocument
        )

        // 6. Corrupt legacy file locks both load and updateEntries on primaryID without affecting other workspaces.
        let corruptRoot = try makeRoot()
        defer { try? FileManager.default.removeItem(at: corruptRoot) }
        try FileManager.default.createDirectory(at: PlaylistStore.playlistDirectoryURL(in: corruptRoot), withIntermediateDirectories: true)
        try Data("corrupt legacy".utf8).write(to: PlaylistStore.legacyPlaylistDocumentURL(in: corruptRoot))

        let lockedPrimary = PlaylistStore(workspaceID: OutputWorkspaceRecord.primaryID)
        XCTAssertFalse(lockedPrimary.load(fromRoot: corruptRoot))
        XCTAssertNotNil(lockedPrimary.lastError)
        XCTAssertNil(lockedPrimary.add(
            url: corruptRoot.appendingPathComponent("New.txt"), after: nil, titleForURL: filenameTitle))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: PlaylistStore.playlistDocumentURL(for: OutputWorkspaceRecord.primaryID, in: corruptRoot).path))

        let secondary = PlaylistStore(workspaceID: UUID())
        XCTAssertTrue(secondary.load(fromRoot: corruptRoot))
        XCTAssertNotNil(secondary.add(
            url: corruptRoot.appendingPathComponent("New.txt"), after: nil, titleForURL: filenameTitle))
    }

    func testDetachedStorageBlocksWrites() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PlaylistStore(workspaceID: UUID())
        XCTAssertEqual(store.storage, .detached)
        XCTAssertNil(store.add(url: root.appendingPathComponent("Song.txt"), after: nil, titleForURL: filenameTitle))

        XCTAssertTrue(store.load(fromRoot: root))
        XCTAssertNotEqual(store.storage, .detached)
        XCTAssertTrue(store.load(fromRoot: nil))
        XCTAssertEqual(store.storage, .detached)
        XCTAssertNil(store.add(url: root.appendingPathComponent("Song.txt"), after: nil, titleForURL: filenameTitle))
        XCTAssertFalse(FileManager.default.fileExists(atPath: PlaylistStore.playlistDirectoryURL(in: root).path))
    }

    func testOutsideRootFailureIsDistinctFromPlaylistWriteFailure() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PlaylistStore()
        store.load(fromRoot: root)
        XCTAssertNil(store.add(
            url: root.deletingLastPathComponent().appendingPathComponent("Outside.txt"),
            after: nil,
            titleForURL: filenameTitle
        ))
        XCTAssertEqual(store.lastError, "Only files inside the library root can be added to Playlist.")
    }

    func testRefreshResolvedSidebarItemsReStatsDeletedFiles() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileURL = root.appendingPathComponent("Song.txt")
        try "Verse\nHello".write(to: fileURL, atomically: true, encoding: .utf8)
        let store = PlaylistStore()
        store.load(fromRoot: root)
        let id = try XCTUnwrap(store.add(url: fileURL, after: nil, titleForURL: filenameTitle))
        XCTAssertEqual(store.sidebarItems, [PlaylistSidebarItem(id: id, title: "Song.txt", exists: true)])
        XCTAssertEqual(store.resolvedURL(for: id), fileURL.standardizedFileURL)

        try FileManager.default.removeItem(at: fileURL)
        store.refreshResolvedSidebarItems(titleForURL: filenameTitle)

        XCTAssertEqual(store.sidebarItems, [PlaylistSidebarItem(id: id, title: "Song.txt", exists: false)])
        XCTAssertNil(store.resolvedURL(for: id))
    }

    func testTitleAwareAddPublishesFinalTitlesOnce() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("220192.txt")
        let second = root.appendingPathComponent("anthem.txt")
        try "#title: Holy Forever\nVerse\nWe sing".write(to: first, atomically: true, encoding: .utf8)
        try "Verse\nWe gather".write(to: second, atomically: true, encoding: .utf8)
        let store = PlaylistStore()
        store.load(fromRoot: root)
        let titles: [URL: String] = [
            first.standardizedFileURL: "Holy Forever",
            second.standardizedFileURL: "We gather"
        ]
        let titleForURL: (URL) -> String = { titles[$0.standardizedFileURL] ?? $0.lastPathComponent }

        let firstID = try XCTUnwrap(store.add(url: first, after: nil, titleForURL: titleForURL))
        var emissions: [[PlaylistSidebarItem]] = []
        let cancellable = store.$sidebarItems.dropFirst().sink { emissions.append($0) }
        defer { cancellable.cancel() }

        let secondID = try XCTUnwrap(store.add(url: second, after: firstID, titleForURL: titleForURL))
        XCTAssertEqual(emissions.count, 1)
        XCTAssertEqual(emissions[0], [
            PlaylistSidebarItem(id: firstID, title: "Holy Forever", exists: true),
            PlaylistSidebarItem(id: secondID, title: "We gather", exists: true)
        ])
    }

    func testLoadDefersSidebarTitlesUntilRefresh() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("220192.txt")
        try "#title: Holy Forever\nVerse\nWe sing".write(to: first, atomically: true, encoding: .utf8)
        let writer = PlaylistStore()
        writer.load(fromRoot: root)
        let titles: [URL: String] = [first.standardizedFileURL: "Holy Forever"]
        let titleForURL: (URL) -> String = { titles[$0.standardizedFileURL] ?? $0.lastPathComponent }
        _ = try XCTUnwrap(writer.add(url: first, after: nil, titleForURL: titleForURL))

        let store = PlaylistStore()
        XCTAssertTrue(store.load(fromRoot: root))
        XCTAssertTrue(store.sidebarItems.isEmpty)
        store.refreshResolvedSidebarItems(titleForURL: titleForURL)
        XCTAssertEqual(store.sidebarItems.map(\.title), ["Holy Forever"])
    }

    func testResolvedURLReStatsDeletedFilesWithoutWaitingForRefresh() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileURL = root.appendingPathComponent("Song.txt")
        try "Verse\nHello".write(to: fileURL, atomically: true, encoding: .utf8)
        let store = PlaylistStore()
        store.load(fromRoot: root)
        let id = try XCTUnwrap(store.add(url: fileURL, after: nil, titleForURL: filenameTitle))

        try FileManager.default.removeItem(at: fileURL)
        XCTAssertNil(store.resolvedURL(for: id))
        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline, store.sidebarItems.first?.exists != false {
            await Task.yield()
        }
        XCTAssertEqual(store.sidebarItems, [PlaylistSidebarItem(id: id, title: "Song.txt", exists: false)])
    }

    func testReloadAndRepublishCancelDeferredMissingFileTask() async throws {
        let rootA = try makeRoot()
        let rootB = try makeRoot()
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }
        let songA = rootA.appendingPathComponent("SongA.txt")
        let songB = rootB.appendingPathComponent("SongB.txt")
        try "Verse\nA".write(to: songA, atomically: true, encoding: .utf8)
        try "Verse\nB".write(to: songB, atomically: true, encoding: .utf8)

        let store = PlaylistStore()
        XCTAssertTrue(store.load(fromRoot: rootA))
        let sharedID = try XCTUnwrap(store.add(url: songA, after: nil, titleForURL: filenameTitle))

        try FileManager.default.removeItem(at: songA)
        XCTAssertNil(store.resolvedURL(for: sharedID))
        XCTAssertTrue(store.hasPendingMissingSidebarTaskForTests)
        store.refreshResolvedSidebarItems(titleForURL: filenameTitle)
        XCTAssertFalse(store.hasPendingMissingSidebarTaskForTests)

        try "Verse\nA restored".write(to: songA, atomically: true, encoding: .utf8)
        store.refreshResolvedSidebarItems(titleForURL: filenameTitle)

        let playlistBDir = PlaylistStore.playlistDirectoryURL(in: rootB)
        try FileManager.default.createDirectory(at: playlistBDir, withIntermediateDirectories: true)
        let documentB = """
        {"version":1,"entries":[{"id":"\(sharedID.uuidString)","relativePath":"SongB.txt","addedAt":0}]}
        """
        try Data(documentB.utf8).write(to: PlaylistStore.playlistDocumentURL(for: store.workspaceID, in: rootB))

        try FileManager.default.removeItem(at: songA)
        XCTAssertNil(store.resolvedURL(for: sharedID))
        XCTAssertTrue(store.hasPendingMissingSidebarTaskForTests)

        XCTAssertTrue(store.load(fromRoot: rootB))
        XCTAssertFalse(store.hasPendingMissingSidebarTaskForTests)
        store.refreshResolvedSidebarItems(titleForURL: filenameTitle)
        XCTAssertEqual(store.sidebarItems, [PlaylistSidebarItem(id: sharedID, title: "SongB.txt", exists: true)])

        try FileManager.default.removeItem(at: songB)
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(store.sidebarItems, [PlaylistSidebarItem(id: sharedID, title: "SongB.txt", exists: true)])
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("eucaly-playlist-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}
