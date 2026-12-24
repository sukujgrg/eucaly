import Combine
import Foundation

/// Owns per-workspace `PlaylistStore` instances, shared Library root resolution
/// and RAII security scope, and `PresentationFlowController` -> Playlist cue
/// reconciliation.
@MainActor
final class WorkspacePlaylistCoordinator {
    enum LibraryRootState {
        case unconfigured
        case pathOnly(rootURL: URL)
        case securityScoped(rootURL: URL, access: SecurityScopedAccess)

        var rootURL: URL? {
            switch self {
            case .unconfigured:
                return nil
            case .pathOnly(let rootURL), .securityScoped(let rootURL, _):
                return rootURL
            }
        }

        var hasSecurityScopedAccess: Bool {
            if case .securityScoped = self { return true }
            return false
        }

        var securityScopedRootURL: URL? {
            if case .securityScoped(let rootURL, _) = self { return rootURL }
            return nil
        }
    }

    private struct ObservedDefaults: Equatable {
        let bookmark: String
        let path: String
    }

    nonisolated private final class DefaultsObserver: NSObject, @unchecked Sendable {
        private let lock = NSLock()
        private let defaults: UserDefaults
        private let keys = ["libraryRootBookmark", "libraryRootPath"]
        private let onChange: @Sendable () -> Void
        private var isObserving = false

        init(defaults: UserDefaults, onChange: @escaping @Sendable () -> Void) {
            self.defaults = defaults
            self.onChange = onChange
            super.init()
            for key in keys {
                defaults.addObserver(self, forKeyPath: key, options: [], context: nil)
            }
            lock.withLock { isObserving = true }
        }

        override func observeValue(
            forKeyPath keyPath: String?,
            of object: Any?,
            change: [NSKeyValueChangeKey: Any]?,
            context: UnsafeMutableRawPointer?
        ) {
            guard let keyPath, keyPath == "libraryRootBookmark" || keyPath == "libraryRootPath" else {
                super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
                return
            }
            onChange()
        }

        func invalidate() {
            let shouldRemove = lock.withLock {
                let active = isObserving
                isObserving = false
                return active
            }
            guard shouldRemove else { return }
            for key in keys {
                defaults.removeObserver(self, forKeyPath: key)
            }
        }

        deinit {
            invalidate()
        }
    }

    let didChange = PassthroughSubject<Void, Never>()
    private(set) var rootState: LibraryRootState = .unconfigured

    private var stores: [UUID: PlaylistStore] = [:]
    private var flowCancellables: [UUID: AnyCancellable] = [:]
    private var fileDisplayNames: [URL: String] = [:]
    private let inventory: LibraryInventoryStore
    private var inventoryCancellable: AnyCancellable?
    private let defaults: UserDefaults?
    private var defaultsObserver: DefaultsObserver?
    private var lastObservedDefaults: ObservedDefaults?
    private let primaryWorkspaceExists: () -> Bool
    private let fileManager = FileManager.default
    private let scanner = LibraryFileScannerService()

#if DEBUG
    private(set) var defaultsReloadCountForTests: Int = 0
#endif

    init(
        defaults: UserDefaults? = nil,
        inventory: LibraryInventoryStore? = nil,
        primaryWorkspaceExists: @escaping () -> Bool
    ) {
        let resolvedInventory = inventory ?? .shared
        self.defaults = defaults
        self.inventory = resolvedInventory
        self.primaryWorkspaceExists = primaryWorkspaceExists

        self.inventoryCancellable = resolvedInventory.changes.sink { [weak self] snapshot in
            self?.handleInventorySnapshot(snapshot)
        }

        if let defaults {
            reloadFromDefaults(defaults, countReload: false)
            self.defaultsObserver = DefaultsObserver(defaults: defaults) { [weak self] in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        guard let self, let defaults = self.defaults else { return }
                        self.reloadFromDefaults(defaults, countReload: true)
                    }
                } else {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, let defaults = self.defaults else { return }
                        self.reloadFromDefaults(defaults, countReload: true)
                    }
                }
            }
        }
    }

    /// Passive lookup: never creates a store or reads from disk.
    func existingStore(workspace id: UUID) -> PlaylistStore? {
        stores[id]
    }

    /// Returns the workspace's `PlaylistStore`, creating and loading it when
    /// `id` is present in `validWorkspaces`. Unknown IDs receive a detached
    /// store that is not retained in the registry.
    func store(workspace id: UUID, validWorkspaces: Set<UUID>) -> PlaylistStore {
        if let existing = stores[id] {
            return existing
        }
        let store = PlaylistStore(workspaceID: id)
        guard validWorkspaces.contains(id) else {
            return store
        }
        stores[id] = store
        if let root = rootState.rootURL {
            loadStore(store, from: root)
        }
        didChange.send()
        return store
    }

    func observePreviewFlow(_ flow: PresentationFlowController, workspaceID: UUID) {
        flowCancellables[workspaceID]?.cancel()
        flowCancellables[workspaceID] = flow.$previewState.sink { [weak self] state in
            guard let self,
                  state.playlistCueDisposition == .clearPlaylistCue,
                  let store = self.stores[workspaceID],
                  case .playlist = store.selection else { return }
            store.setSelection(.none)
        }
    }

    func configureLibraryRoot(_ root: URL?) {
        let nextState: LibraryRootState
        if let root {
            if case .securityScoped(let existingURL, let access) = rootState,
               existingURL.standardizedFileURL == root.standardizedFileURL {
                nextState = .securityScoped(rootURL: existingURL, access: access)
            } else {
                nextState = .pathOnly(rootURL: root)
            }
        } else {
            nextState = .unconfigured
        }
        applyRootState(nextState)
    }

    func reloadAll() {
        let root = rootState.rootURL
        if let root {
            _ = PlaylistStore.migrateLegacyPlaylistIfNeeded(
                in: root,
                primaryWorkspaceExists: primaryWorkspaceExists(),
                fileManager: fileManager
            )
            seedDisplayNamesFromInventory(root: root)
        }
        for store in stores.values {
            if let root {
                loadStore(store, from: root)
            } else {
                store.load(fromRoot: nil)
            }
        }
        didChange.send()
    }

    func refreshSidebarItems(workspace id: UUID? = nil, including urls: [URL] = []) {
        let targets: [PlaylistStore]
        if let id {
            targets = stores[id].map { [$0] } ?? []
        } else {
            targets = Array(stores.values)
        }
        guard !targets.isEmpty else { return }
        if !urls.isEmpty {
            LibraryFileDisplayNames.ensureMissing(urls: urls, in: &fileDisplayNames, using: scanner)
        }
        for store in targets {
            LibraryFileDisplayNames.ensureMissing(urls: store.resolvedURLs, in: &fileDisplayNames, using: scanner)
            store.refreshResolvedSidebarItems(titleForURL: displayName(for:))
        }
        didChange.send()
    }

    func mergeDisplayNames(_ names: [URL: String]) {
        guard !names.isEmpty else { return }
        fileDisplayNames.merge(names) { _, new in new }
    }

    func displayName(for url: URL) -> String {
        let standardized = url.standardizedFileURL
        if let cached = fileDisplayNames[standardized], !cached.isEmpty {
            return cached
        }
        return standardized.lastPathComponent
    }

    func deleteWorkspace(_ id: UUID) {
        flowCancellables.removeValue(forKey: id)?.cancel()
        let removedStore = stores.removeValue(forKey: id)
        let root = removedStore?.rootURL ?? rootState.rootURL
        removedStore?.load(fromRoot: nil)
        if let root {
            let documentURL = PlaylistStore.playlistDocumentURL(for: id, in: root)
            try? fileManager.removeItem(at: documentURL)
        }
        didChange.send()
    }

    // MARK: - Private

    private func reloadFromDefaults(_ defaults: UserDefaults, countReload: Bool) {
        let bookmark = defaults.string(forKey: "libraryRootBookmark") ?? ""
        let path = defaults.string(forKey: "libraryRootPath") ?? ""
        let current = ObservedDefaults(bookmark: bookmark, path: path)
        guard current != lastObservedDefaults else { return }
        lastObservedDefaults = current

#if DEBUG
        if countReload {
            defaultsReloadCountForTests += 1
        }
#endif

        let nextState: LibraryRootState
        if !bookmark.isEmpty, let result = SecurityScopedBookmarks.resolve(bookmark) {
            if let updated = result.updatedBookmark {
                lastObservedDefaults = ObservedDefaults(bookmark: updated, path: path)
                defaults.set(updated, forKey: "libraryRootBookmark")
            }
            if case .securityScoped(let existingURL, let access) = rootState,
               existingURL.standardizedFileURL == result.url.standardizedFileURL {
                nextState = .securityScoped(rootURL: existingURL, access: access)
            } else {
                let access = SecurityScopedAccess(url: result.url)
                nextState = .securityScoped(rootURL: result.url, access: access)
            }
        } else if !path.isEmpty {
            nextState = .pathOnly(rootURL: URL(fileURLWithPath: path))
        } else {
            nextState = .unconfigured
        }

        applyRootState(nextState)
    }

    private func applyRootState(_ nextState: LibraryRootState) {
        let previousRoot = rootState.rootURL?.standardizedFileURL
        let nextRoot = nextState.rootURL?.standardizedFileURL
        let rootChanged = previousRoot != nextRoot
        let scopeChanged = rootState.hasSecurityScopedAccess != nextState.hasSecurityScopedAccess
        rootState = nextState

        guard rootChanged || scopeChanged else { return }

        if rootChanged {
            fileDisplayNames.removeAll(keepingCapacity: true)
            if let root = nextState.rootURL {
                _ = PlaylistStore.migrateLegacyPlaylistIfNeeded(
                    in: root,
                    primaryWorkspaceExists: primaryWorkspaceExists(),
                    fileManager: fileManager
                )
                seedDisplayNamesFromInventory(root: root)
            }
            for store in stores.values {
                if let root = nextState.rootURL {
                    loadStore(store, from: root)
                } else {
                    store.load(fromRoot: nil)
                }
            }
        }
        didChange.send()
    }

    private func loadStore(_ store: PlaylistStore, from root: URL) {
        let loaded = store.load(fromRoot: root)
        if loaded {
            seedDisplayNamesFromInventory(root: root)
            LibraryFileDisplayNames.ensureMissing(urls: store.resolvedURLs, in: &fileDisplayNames, using: scanner)
            store.refreshResolvedSidebarItems(titleForURL: displayName(for:))
        }
    }

    private func seedDisplayNamesFromInventory(root: URL) {
        guard let snapshot = inventory.snapshot(root: root) else { return }
        let state = LibrarySidebarState.make(from: snapshot.metadata)
        fileDisplayNames.merge(state.displayNames) { _, new in new }
    }

    private func handleInventorySnapshot(_ snapshot: LibraryInventoryStore.Snapshot) {
        guard let root = rootState.rootURL,
              snapshot.root.standardizedFileURL == root.standardizedFileURL else { return }
        let state = LibrarySidebarState.make(from: snapshot.metadata)
        fileDisplayNames.merge(state.displayNames) { _, new in new }
        refreshSidebarItems()
    }
}
