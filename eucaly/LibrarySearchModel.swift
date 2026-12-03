import Foundation
import Combine

nonisolated enum LibrarySearchEntryID: Hashable, Sendable {
    case action(LibraryCommandPaletteAction)
    case result(URL)

    var resultURL: URL? {
        guard case .result(let url) = self else { return nil }
        return url
    }
}

nonisolated enum LibrarySearchQueryPhase: Equatable, Sendable {
    case idle
    case pending
    case completed
}

@MainActor
final class LibrarySearchModel: ObservableObject {
    nonisolated static let minimumCharacterCount = 3
    typealias Search = @Sendable (String, [URL]) async -> [LibraryTextSearchIndex.SearchResult]
    typealias Debounce = @Sendable () async throws -> Void

    // Only derived indexing is shared. Queries, scope and entry selection belong
    // to the workspace, including command rows that do not require the index.
    static let sharedIndex = LibraryTextSearchIndex()
    let index: LibraryTextSearchIndex

    @Published private(set) var query = ""
    @Published private(set) var filteredResults: [LibraryTextSearchIndex.SearchResult] = []
    @Published var selectedEntry: LibrarySearchEntryID? = .action(.newLyrics) {
        didSet { selectionGeneration &+= 1 }
    }
    @Published private(set) var queryPhase: LibrarySearchQueryPhase = .idle
    @Published private(set) var isIndexing = false

    private var scope: Scope = .empty
    private var searchState: SearchState = .idle(lastCompleted: nil)
    private var selectionGeneration: UInt64 = 0
    private let search: Search
    private let debounce: Debounce

    nonisolated private struct Scope: Equatable {
        let files: [URL]
        let fileSet: Set<URL>

        static let empty = Scope(files: [], fileSet: [])

        init(files: [URL]) {
            let standardized = files.map(\.standardizedFileURL)
            self.files = standardized
            self.fileSet = Set(standardized)
        }

        private init(files: [URL], fileSet: Set<URL>) {
            self.files = files
            self.fileSet = fileSet
        }

        static func == (lhs: Scope, rhs: Scope) -> Bool {
            lhs.fileSet == rhs.fileSet
        }
    }

    nonisolated private struct CompletedResults {
        let query: String
        let items: [LibraryTextSearchIndex.SearchResult]
    }

    nonisolated private struct Request {
        let generation: UUID
        let query: String
        let scope: Scope
        let selectionGeneration: UInt64
    }

    nonisolated private enum SearchState {
        case idle(lastCompleted: CompletedResults?)
        case pending(request: Request, task: Task<Void, Never>?, lastCompleted: CompletedResults?)
        case completed(CompletedResults)

        var phase: LibrarySearchQueryPhase {
            switch self {
            case .idle: .idle
            case .pending: .pending
            case .completed: .completed
            }
        }

        var lastCompleted: CompletedResults? {
            switch self {
            case .idle(let completed), .pending(_, _, let completed): completed
            case .completed(let completed): completed
            }
        }

        var pendingTask: Task<Void, Never>? {
            guard case .pending(_, let task, _) = self else { return nil }
            return task
        }
    }

    init(
        index: LibraryTextSearchIndex? = nil,
        debounce: @escaping Debounce = { try await Task.sleep(for: .milliseconds(220)) },
        search: Search? = nil
    ) {
        let index = index ?? Self.sharedIndex
        self.index = index
        self.debounce = debounce
        self.search = search ?? { query, files in
            await index.search(query: query, scopeFiles: files)
        }
    }

    deinit { searchState.pendingTask?.cancel() }

    var results: [LibraryTextSearchIndex.SearchResult] { searchState.lastCompleted?.items ?? [] }
    var resultsQuery: String { searchState.lastCompleted?.query ?? "" }
    var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var scopeFilesSnapshot: [URL] { scope.files }

    /// A URL adapter for Preview integration, never another selection owner.
    var selectedResult: URL? { selectedEntry?.resultURL }

    var matchingActions: [LibraryCommandPaletteAction] {
        LibraryCommandPaletteAction.allCases.filter { $0.matches(query) }
    }

    var selectableEntries: [LibrarySearchEntryID] {
        matchingActions.map(LibrarySearchEntryID.action)
            + filteredResults.map { .result($0.url) }
    }

    func setQuery(_ newQuery: String, currentSelectedURL: URL?) {
        guard query != newQuery else { return }
        query = newQuery
        refreshFilteredResults()
        syncSelection(currentSelectedURL: currentSelectedURL)
        refreshSearch(currentSelectedURL: currentSelectedURL)
    }

    func setScopeFiles(_ files: [URL]) {
        let previousScope = scope
        scope = Scope(files: files)
        refreshFilteredResults()
        syncSelection(currentSelectedURL: selectedResult)
        if previousScope != scope {
            refreshSearch(currentSelectedURL: selectedResult)
        }
    }

    func setIndexing(_ isIndexing: Bool) { self.isIndexing = isIndexing }

    func cancelDebounce() {
        searchState.pendingTask?.cancel()
        transition(to: .idle(lastCompleted: searchState.lastCompleted))
    }

    /// Library refreshes request the workspace's current query here instead of
    /// applying externally captured responses that bypass query generations.
    func refreshSearch(currentSelectedURL: URL?) {
        guard let request = beginSearch() else { return }
        let search = search
        let debounce = debounce
        let task = Task {
            do {
                try await debounce()
            } catch {
                settleCancellation(of: request)
                return
            }
            guard !Task.isCancelled else {
                settleCancellation(of: request)
                return
            }
            let response = await search(request.query, request.scope.files)
            complete(response, request: request, currentSelectedURL: currentSelectedURL)
        }
        if case .pending(let current, _, let lastCompleted) = searchState,
           current.generation == request.generation {
            transition(to: .pending(request: current, task: task, lastCompleted: lastCompleted))
        }
    }

    func syncSelection(currentSelectedURL: URL?, preferFirstResult: Bool = false) {
        let entries = selectableEntries
        if !preferFirstResult, let selectedEntry, entries.contains(selectedEntry) { return }
        if !preferFirstResult, let url = currentSelectedURL?.standardizedFileURL,
           entries.contains(.result(url)) {
            selectedEntry = .result(url)
            return
        }
        selectedEntry = filteredResults.first.map { .result($0.url) } ?? entries.first
    }

    func searchImmediately(currentSelectedURL: URL?) async -> URL? {
        guard let request = beginSearch() else { return nil }
        let response = await search(request.query, request.scope.files)
        guard complete(response, request: request, currentSelectedURL: currentSelectedURL) else { return nil }
        return selectedResult
    }

    private func beginSearch() -> Request? {
        searchState.pendingTask?.cancel()
        let searchQuery = trimmedQuery
        guard searchQuery.count >= Self.minimumCharacterCount else {
            transition(to: .idle(lastCompleted: nil))
            refreshFilteredResults()
            syncSelection(currentSelectedURL: nil)
            return nil
        }
        guard !scope.files.isEmpty else {
            transition(to: .completed(CompletedResults(query: searchQuery, items: [])))
            refreshFilteredResults()
            syncSelection(currentSelectedURL: nil)
            return nil
        }
        let request = Request(
            generation: UUID(),
            query: searchQuery,
            scope: scope,
            selectionGeneration: selectionGeneration
        )
        transition(to: .pending(request: request, task: nil, lastCompleted: searchState.lastCompleted))
        return request
    }

    private func transition(to nextState: SearchState) {
        searchState = nextState
        if queryPhase != nextState.phase {
            queryPhase = nextState.phase
        }
    }

    private func isCurrent(_ request: Request) -> Bool {
        guard case .pending(let active, _, _) = searchState else { return false }
        return active.generation == request.generation
            && request.query == trimmedQuery
            && request.scope == scope
    }

    private func settleCancellation(of request: Request) {
        guard isCurrent(request) else { return }
        transition(to: .idle(lastCompleted: searchState.lastCompleted))
    }

    @discardableResult
    private func complete(
        _ response: [LibraryTextSearchIndex.SearchResult], request: Request, currentSelectedURL: URL?
    ) -> Bool {
        guard isCurrent(request) else { return false }
        guard !Task.isCancelled else {
            settleCancellation(of: request)
            return false
        }
        let normalized = response.map {
            LibraryTextSearchIndex.SearchResult(
                url: $0.url.standardizedFileURL,
                snippet: $0.snippet,
                title: $0.title
            )
        }
        transition(to: .completed(CompletedResults(query: request.query, items: normalized)))
        refreshFilteredResults()
        // A completed file search may choose its first match, but an operator's
        // intervening command/result selection is retained when still available.
        syncSelection(
            currentSelectedURL: currentSelectedURL,
            preferFirstResult: selectionGeneration == request.selectionGeneration
        )
        return true
    }

    private func refreshFilteredResults() {
        let next: [LibraryTextSearchIndex.SearchResult]
        if let completed = searchState.lastCompleted, trimmedQuery == completed.query {
            next = completed.items.filter { scope.fileSet.contains($0.url) }
        } else {
            next = []
        }
        if filteredResults != next {
            filteredResults = next
        }
    }

#if DEBUG
    /// Fixtures may install a completed response synchronously. Production
    /// responses enter only through the generation-checked request owner above.
    func setResultsForTests(
        _ response: [LibraryTextSearchIndex.SearchResult], query searchQuery: String,
        currentSelectedURL: URL?, preferFirstResult: Bool
    ) {
        guard searchQuery == trimmedQuery else { return }
        searchState.pendingTask?.cancel()
        let normalized = response.map {
            LibraryTextSearchIndex.SearchResult(
                url: $0.url.standardizedFileURL,
                snippet: $0.snippet,
                title: $0.title
            )
        }
        transition(to: .completed(CompletedResults(query: searchQuery, items: normalized)))
        refreshFilteredResults()
        syncSelection(currentSelectedURL: currentSelectedURL, preferFirstResult: preferFirstResult)
    }

    var pendingSearchTaskForTests: Task<Void, Never>? { searchState.pendingTask }
#endif
}
