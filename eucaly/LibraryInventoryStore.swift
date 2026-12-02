import Foundation
import Combine

/// App-owned, root-scoped derived inventory. Workspace controls subscribe to
/// metadata only; selections, queries, editors and presentation stay private.
@MainActor
final class LibraryInventoryStore {
    static let shared = LibraryInventoryStore(index: LibrarySearchModel.sharedIndex)

    struct Snapshot {
        let root: URL
        var metadata: [LibraryTextSearchIndex.FileMetadata]
        var revision: UInt64
        var isLoading: Bool
        var failure: LibraryLoadFailure?
    }

    private struct RootEntry {
        struct InFlightRefresh {
            let generation: UUID
            let task: Task<Void, Never>
        }

        var snapshot: Snapshot
        var inFlight: InFlightRefresh?
    }

    let changes = PassthroughSubject<Snapshot, Never>()
    private let index: LibraryTextSearchIndex
    private var entries: [URL: RootEntry] = [:]

    init(index: LibraryTextSearchIndex) { self.index = index }

    func snapshot(root: URL) -> Snapshot? { entries[root.standardizedFileURL]?.snapshot }

    func ensureLoaded(root: URL) {
        guard entries[root.standardizedFileURL] == nil else { return }
        refresh(root: root)
    }

    /// A completed mutation always requests a fresh scan. Its lifetime belongs
    /// to this app service, including when the requesting controls have closed.
    func refresh(root: URL) {
        let root = root.standardizedFileURL
        let generation = UUID()
        entries[root]?.inFlight?.task.cancel()
        let previous = entries[root]?.snapshot
        publish(Snapshot(
            root: root,
            metadata: previous?.metadata ?? [],
            revision: previous?.revision ?? 0,
            isLoading: true,
            failure: nil
        ))
        let didAccess = root.startAccessingSecurityScopedResource()
        let task = Task { [self] in
            defer {
                if didAccess { root.stopAccessingSecurityScopedResource() }
                if entries[root]?.inFlight?.generation == generation {
                    entries[root]?.inFlight = nil
                }
            }
            if entries[root]?.snapshot.metadata.isEmpty == true {
                let cached = await index.cachedLibraryMetadata(root: root)
                guard !Task.isCancelled, entries[root]?.inFlight?.generation == generation else { return }
                if !cached.isEmpty {
                    publish(Snapshot(
                        root: root,
                        metadata: cached,
                        revision: entries[root]?.snapshot.revision ?? 0,
                        isLoading: true,
                        failure: nil
                    ))
                }
            }
            do {
                let result = try await index.refreshLibraryMetadata(root: root)
                guard !Task.isCancelled, entries[root]?.inFlight?.generation == generation else { return }
                if case .cancelled = result { return }
                publish(Snapshot(
                    root: root,
                    metadata: result.metadata,
                    revision: (entries[root]?.snapshot.revision ?? 0) &+ 1,
                    isLoading: false,
                    failure: result.failure.map { LibraryLoadFailure(url: root, error: $0) }
                ))
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, entries[root]?.inFlight?.generation == generation else { return }
                publish(Snapshot(
                    root: root,
                    metadata: entries[root]?.snapshot.metadata ?? [],
                    revision: (entries[root]?.snapshot.revision ?? 0) &+ 1,
                    isLoading: false,
                    failure: error as? LibraryLoadFailure ?? LibraryLoadFailure(url: root, error: error)
                ))
            }
        }
        entries[root]?.inFlight = RootEntry.InFlightRefresh(generation: generation, task: task)
    }

    func waitForRefresh(root: URL) async { await entries[root.standardizedFileURL]?.inFlight?.task.value }

    private func publish(_ snapshot: Snapshot) {
        if var entry = entries[snapshot.root] {
            entry.snapshot = snapshot
            entries[snapshot.root] = entry
        } else {
            entries[snapshot.root] = RootEntry(snapshot: snapshot, inFlight: nil)
        }
        changes.send(snapshot)
    }
}
