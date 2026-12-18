import Foundation
import Combine

struct PlaylistEntry: Codable, Hashable, Identifiable {
    let id: UUID
    let relativePath: String
    let addedAt: Date
}

private struct PlaylistDocument: Codable {
    let version: Int
    let entries: [PlaylistEntry]
}

nonisolated enum PlaylistLegacyMigrationOutcome: Equatable, Sendable {
    case noLegacyDocument
    case skippedPrimaryWorkspaceAbsent
    case keptExistingPrimaryDocument
    case migrated(entryCount: Int)
    case failed(String)
}

@MainActor
final class PlaylistStore: ObservableObject {
    struct RootLocation: Equatable {
        let rootURL: URL
        let playlistDirectoryURL: URL
        let playlistDocumentURL: URL

        init(rootURL: URL, directoryName: String, fileName: String) {
            self.rootURL = rootURL
            let directory = rootURL.appendingPathComponent(directoryName, isDirectory: true)
            self.playlistDirectoryURL = directory
            self.playlistDocumentURL = directory.appendingPathComponent(fileName)
        }
    }

    enum StorageState: Equatable {
        case detached
        case attached(RootLocation)
    }

    static let playlistDirectoryName = "Playlist"
    static let legacyPlaylistFileName = "playlist.json"

    let workspaceID: UUID

    @Published private(set) var entries: [PlaylistEntry] = []
    /// Sidebar rows resolved at mutation/refresh time — not during SwiftUI body eval.
    @Published private(set) var sidebarItems: [PlaylistSidebarItem] = []
    @Published private(set) var selection: WorkspaceSidebarSelection = .none
    @Published private(set) var lastError: String?
    private(set) var storage: StorageState = .detached
    private(set) var selectionGeneration: UInt64 = 0

    var cuedEntryID: UUID? { selection.primaryPlaylistEntryID }
    var rootURL: URL? { location?.rootURL }

    private var location: RootLocation? {
        if case .attached(let location) = storage { return location }
        return nil
    }
    private var resolvedURLsByID: [UUID: URL] = [:]
    private var pendingMissingSidebarIDs: Set<UUID> = []
    private var missingSidebarTask: Task<Void, Never>?
    private var missingSidebarGeneration: UInt64 = 0
    private let fileManager = FileManager.default

    init(workspaceID: UUID = OutputWorkspaceRecord.primaryID) {
        self.workspaceID = workspaceID
    }

    deinit {
        missingSidebarTask?.cancel()
    }

    static func playlistDirectoryURL(in root: URL) -> URL {
        root.appendingPathComponent(playlistDirectoryName, isDirectory: true)
    }

    static func playlistDocumentURL(for workspaceID: UUID, in root: URL) -> URL {
        playlistDirectoryURL(in: root).appendingPathComponent("\(workspaceID.uuidString).json")
    }

    static func legacyPlaylistDocumentURL(in root: URL) -> URL {
        playlistDirectoryURL(in: root).appendingPathComponent(legacyPlaylistFileName)
    }

    @discardableResult
    static func migrateLegacyPlaylistIfNeeded(
        in root: URL,
        primaryWorkspaceExists: Bool = true,
        fileManager: FileManager = .default,
        verifyReadBack: ((URL, Data) throws -> Void)? = nil
    ) -> PlaylistLegacyMigrationOutcome {
        let legacyURL = legacyPlaylistDocumentURL(in: root)
        guard fileManager.fileExists(atPath: legacyURL.path) else {
            return .noLegacyDocument
        }
        guard primaryWorkspaceExists else {
            return .skippedPrimaryWorkspaceAbsent
        }
        let primaryURL = playlistDocumentURL(for: OutputWorkspaceRecord.primaryID, in: root)
        if fileManager.fileExists(atPath: primaryURL.path) {
            return .keptExistingPrimaryDocument
        }

        let decoded: PlaylistDocument
        do {
            let legacyData = try Data(contentsOf: legacyURL)
            decoded = try JSONDecoder().decode(PlaylistDocument.self, from: legacyData)
        } catch {
            return .failed(error.localizedDescription)
        }

        do {
            let encoded = try JSONEncoder().encode(PlaylistDocument(version: 1, entries: decoded.entries))
            try fileManager.createDirectory(at: playlistDirectoryURL(in: root), withIntermediateDirectories: true)
            try encoded.write(to: primaryURL, options: .atomic)
            if let verifyReadBack {
                try verifyReadBack(primaryURL, encoded)
            } else {
                let readBackData = try Data(contentsOf: primaryURL)
                let readBack = try JSONDecoder().decode(PlaylistDocument.self, from: readBackData)
                guard readBack.entries == decoded.entries else {
                    throw NSError(
                        domain: "PlaylistStore",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "Migrated playlist read-back did not match legacy entries."]
                    )
                }
            }
        } catch {
            try? fileManager.removeItem(at: primaryURL)
            return .failed(error.localizedDescription)
        }

        do {
            try fileManager.removeItem(at: legacyURL)
        } catch {
            return .failed(error.localizedDescription)
        }

        return .migrated(entryCount: decoded.entries.count)
    }

    func setSelection(_ newSelection: WorkspaceSidebarSelection) {
        let reconciled = newSelection.reconciledPlaylist(orderedAvailableIDs: entries.map(\.id))
        if selection != reconciled {
            selection = reconciled
            selectionGeneration &+= 1
        }
    }

    private func reconcileSelection() {
        setSelection(selection)
    }

    /// Loads entries and rebuilds the resolve map. Never creates the `Playlist/`
    /// directory on read. Does not publish sidebar labels — callers must
    /// `refreshResolvedSidebarItems` after filling inventory titles.
    @discardableResult
    func load(fromRoot root: URL?) -> Bool {
        cancelPendingMissingSidebarUpdate()
        let previousRoot = location?.rootURL
        lastError = nil
        guard let root else {
            storage = .detached
            entries = []
            resolvedURLsByID = [:]
            sidebarItems = []
            reconcileSelection()
            return true
        }

        let nextLocation = RootLocation(
            rootURL: root,
            directoryName: Self.playlistDirectoryName,
            fileName: "\(workspaceID.uuidString).json"
        )
        storage = .attached(nextLocation)

        do {
            entries = try readEntries()
            rebuildResolvedURLs()
            reconcileSelection()
            return true
        } catch {
            if previousRoot?.standardizedFileURL != root.standardizedFileURL {
                entries = []
                resolvedURLsByID = [:]
                sidebarItems = []
                reconcileSelection()
            }
            lastError = "Could not read Playlist: \(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    func add(url: URL, after anchorID: UUID?, titleForURL: (URL) -> String) -> UUID? {
        guard let root = location?.rootURL else {
            lastError = "Set a library root before adding to Playlist."
            return nil
        }
        guard let relativePath = makeRelativePath(for: url, fromRoot: root) else {
            lastError = "Only files inside the library root can be added to Playlist."
            return nil
        }

        let newEntry = PlaylistEntry(id: UUID(), relativePath: relativePath, addedAt: Date())
        let saved = updateEntries(titleForURL: titleForURL) { entries in
            if let anchorID, let anchorIndex = entries.firstIndex(where: { $0.id == anchorID }) {
                entries.insert(newEntry, at: anchorIndex + 1)
            } else {
                entries.append(newEntry)
            }
        }
        return saved ? newEntry.id : nil
    }

    @discardableResult
    func remove(ids: Set<UUID>, titleForURL: (URL) -> String) -> Bool {
        guard !ids.isEmpty else { return true }
        return updateEntries(titleForURL: titleForURL) { $0.removeAll { ids.contains($0.id) } }
    }

    @discardableResult
    func moveUp(ids: Set<UUID>, titleForURL: (URL) -> String) -> Bool {
        guard !ids.isEmpty else { return true }
        return updateEntries(titleForURL: titleForURL) { entries in
            guard entries.count > 1 else { return }
            for index in 1..<entries.count where ids.contains(entries[index].id) && !ids.contains(entries[index - 1].id) {
                entries.swapAt(index, index - 1)
            }
        }
    }

    @discardableResult
    func moveDown(ids: Set<UUID>, titleForURL: (URL) -> String) -> Bool {
        guard !ids.isEmpty else { return true }
        return updateEntries(titleForURL: titleForURL) { entries in
            guard entries.count > 1 else { return }
            for index in stride(from: entries.count - 2, through: 0, by: -1) where ids.contains(entries[index].id) && !ids.contains(entries[index + 1].id) {
                entries.swapAt(index, index + 1)
            }
        }
    }

    func resolvedURL(for entry: PlaylistEntry) -> URL? {
        verifiedResolvedURL(id: entry.id, entry: entry)
    }

    func resolvedURL(for id: UUID) -> URL? {
        verifiedResolvedURL(id: id, entry: entries.first(where: { $0.id == id }))
    }

    var resolvedURLs: [URL] {
        entries.compactMap { resolvedURL(for: $0) }
    }

    /// Rebuild sidebar rows by re-statting existence and applying titles in one pass.
    /// Title-only refresh is not offered — cached existence must never assert present
    /// without a filesystem check.
    func refreshResolvedSidebarItems(titleForURL: (URL) -> String) {
        republishSidebarItems(titleForURL: titleForURL)
    }

    /// Cache accelerates path reuse only after a fresh existence check. A missing
    /// file drops the cache entry and schedules an honest sidebar `exists` update
    /// off the current turn so view evaluation never publishes inline.
    private func verifiedResolvedURL(id: UUID, entry: PlaylistEntry?) -> URL? {
        if let cached = resolvedURLsByID[id] {
            if fileManager.fileExists(atPath: cached.path) { return cached }
            resolvedURLsByID.removeValue(forKey: id)
            scheduleSidebarMissing(id)
            return nil
        }
        guard let entry else { return nil }
        return resolveExistingURL(for: entry)
    }

    private func resolveExistingURL(for entry: PlaylistEntry) -> URL? {
        guard let root = location?.rootURL else { return nil }
        let url = root.appendingPathComponent(entry.relativePath).standardizedFileURL
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        return url
    }

    private func rebuildResolvedURLs() {
        var map: [UUID: URL] = [:]
        map.reserveCapacity(entries.count)
        for entry in entries {
            if let url = resolveExistingURL(for: entry) {
                map[entry.id] = url
            }
        }
        resolvedURLsByID = map
    }

    private func cancelPendingMissingSidebarUpdate() {
        missingSidebarGeneration &+= 1
        missingSidebarTask?.cancel()
        missingSidebarTask = nil
        pendingMissingSidebarIDs.removeAll(keepingCapacity: true)
    }

    private func scheduleSidebarMissing(_ id: UUID) {
        pendingMissingSidebarIDs.insert(id)
        guard missingSidebarTask == nil else { return }
        let generation = missingSidebarGeneration
        missingSidebarTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, self.missingSidebarGeneration == generation else { return }
            self.missingSidebarTask = nil
            let ids = self.pendingMissingSidebarIDs
            self.pendingMissingSidebarIDs.removeAll(keepingCapacity: true)
            guard !ids.isEmpty else { return }
            var items = self.sidebarItems
            var changed = false
            for id in ids {
                guard let index = items.firstIndex(where: { $0.id == id }), items[index].exists else { continue }
                if let entry = self.entries.first(where: { $0.id == id }),
                   let url = self.resolveExistingURL(for: entry) {
                    self.resolvedURLsByID[id] = url
                    continue
                }
                items[index] = PlaylistSidebarItem(id: id, title: items[index].title, exists: false)
                changed = true
            }
            if changed { self.sidebarItems = items }
        }
    }

    private func republishSidebarItems(titleForURL: (URL) -> String) {
        cancelPendingMissingSidebarUpdate()
        var map: [UUID: URL] = [:]
        let items = entries.map { entry -> PlaylistSidebarItem in
            if let url = resolveExistingURL(for: entry) {
                map[entry.id] = url
                // `url` is already standardized by resolveExistingURL.
                return PlaylistSidebarItem(id: entry.id, title: titleForURL(url), exists: true)
            }
            return PlaylistSidebarItem(
                id: entry.id,
                title: URL(fileURLWithPath: entry.relativePath).lastPathComponent,
                exists: false
            )
        }
        resolvedURLsByID = map
        sidebarItems = items
    }

    private func readEntries() throws -> [PlaylistEntry] {
        guard case .attached(let location) = storage else { return [] }
        do {
            let data = try Data(contentsOf: location.playlistDocumentURL)
            return try JSONDecoder().decode(PlaylistDocument.self, from: data).entries
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            if workspaceID == OutputWorkspaceRecord.primaryID,
               fileManager.fileExists(atPath: Self.legacyPlaylistDocumentURL(in: location.rootURL).path) {
                switch Self.migrateLegacyPlaylistIfNeeded(
                    in: location.rootURL,
                    primaryWorkspaceExists: true,
                    fileManager: fileManager
                ) {
                case .migrated, .keptExistingPrimaryDocument:
                    let data = try Data(contentsOf: location.playlistDocumentURL)
                    return try JSONDecoder().decode(PlaylistDocument.self, from: data).entries
                case .noLegacyDocument, .skippedPrimaryWorkspaceAbsent:
                    return []
                case .failed(let message):
                    throw NSError(
                        domain: "PlaylistStore",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: message]
                    )
                }
            }
            return []
        }
    }

    /// Mutations use the latest saved order, even for separately constructed stores.
    /// An unreadable document must not be replaced by an empty fallback snapshot.
    @discardableResult
    private func updateEntries(
        titleForURL: (URL) -> String,
        _ update: (inout [PlaylistEntry]) -> Void
    ) -> Bool {
        lastError = nil
        guard case .attached(let location) = storage else {
            lastError = "Set a library root before changing Playlist."
            return false
        }
        do {
            var latestEntries = try readEntries()
            update(&latestEntries)
            let data = try JSONEncoder().encode(PlaylistDocument(version: 1, entries: latestEntries))
            try fileManager.createDirectory(at: location.playlistDirectoryURL, withIntermediateDirectories: true)
            try data.write(to: location.playlistDocumentURL, options: .atomic)
            entries = latestEntries
            republishSidebarItems(titleForURL: titleForURL)
            reconcileSelection()
            return true
        } catch {
            lastError = "Could not save Playlist: \(error.localizedDescription)"
            return false
        }
    }

    private func makeRelativePath(for url: URL, fromRoot root: URL) -> String? {
        LibraryRootPath.relativePath(for: url, from: root)
    }

#if DEBUG
    var hasPendingMissingSidebarTaskForTests: Bool { missingSidebarTask != nil }
#endif
}
