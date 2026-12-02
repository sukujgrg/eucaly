import CoreGraphics
import Foundation

/// Typed sidebar selection payload. Library and Playlist each own an ordered
/// multi-select set; primary drives focus, context menus, and editor entry.
nonisolated struct SidebarSelectionChange: Equatable, Sendable {
    var primary: SidebarSelection?
    /// Library URLs in outline order. Empty when primary is not library.
    var libraryURLs: [URL]
    /// Playlist entry IDs in playlist order. Empty when primary is not playlist.
    var playlistEntryIDs: [UUID]

    init(
        primary: SidebarSelection? = nil,
        libraryURLs: [URL] = [],
        playlistEntryIDs: [UUID] = []
    ) {
        self.primary = primary
        self.libraryURLs = libraryURLs.map(\.standardizedFileURL)
        self.playlistEntryIDs = playlistEntryIDs
    }

    static var cleared: SidebarSelectionChange { SidebarSelectionChange() }

    /// Media-flow admission: selection already matches Preview ownership.
    /// Same primary/URLs/IDs must not recompose Preview (no disk reload on re-click).
    func admitsWithoutRecomposingPreview(
        currentPrimary: SidebarSelection?,
        selectedLibraryURLs: [URL],
        selectedPlaylistEntryIDs: [UUID]
    ) -> Bool {
        primary == currentPrimary
            && libraryURLs == selectedLibraryURLs.map(\.standardizedFileURL)
            && playlistEntryIDs == selectedPlaylistEntryIDs
    }

    func admitsWithoutRecomposingPreview(against current: WorkspaceSidebarSelection) -> Bool {
        admitsWithoutRecomposingPreview(
            currentPrimary: current.primary,
            selectedLibraryURLs: current.libraryURLs,
            selectedPlaylistEntryIDs: current.playlistEntryIDs
        )
    }
}

/// Canonical single-section sidebar selection state. Only one sidebar section
/// can hold selection at a time; passive removal of the primary item may retain
/// surviving multi-select highlights with `primary == nil` without accepting a
/// replacement Preview.
nonisolated enum WorkspaceSidebarSelection: Equatable, Sendable {
    case none
    case library(primary: URL?, urls: [URL])
    case playlist(primary: UUID?, entryIDs: [UUID])
    case window(CGWindowID)

    var primary: SidebarSelection? {
        switch self {
        case .none: return nil
        case .library(let primary, _): return primary.map { .library($0) }
        case .playlist(let primary, _): return primary.map { .playlist($0) }
        case .window(let id): return .window(id)
        }
    }

    var libraryURLs: [URL] {
        if case .library(_, let urls) = self { return urls }
        return []
    }

    var playlistEntryIDs: [UUID] {
        if case .playlist(_, let ids) = self { return ids }
        return []
    }

    var primaryPlaylistEntryID: UUID? {
        if case .playlist(let primary, _) = self { return primary }
        return nil
    }

    var isMultiSelection: Bool {
        switch self {
        case .library(_, let urls): return urls.count > 1
        case .playlist(_, let ids): return ids.count > 1
        case .none, .window: return false
        }
    }

    static func from(_ change: SidebarSelectionChange) -> WorkspaceSidebarSelection {
        switch change.primary {
        case .library(let primary):
            let standardized = primary.standardizedFileURL
            let urls = change.libraryURLs.isEmpty ? [standardized] : change.libraryURLs
            return .library(primary: standardized, urls: urls)
        case .playlist(let primary):
            let ids = change.playlistEntryIDs.isEmpty ? [primary] : change.playlistEntryIDs
            return .playlist(primary: primary, entryIDs: ids)
        case .window(let id):
            return .window(id)
        case .none:
            return .none
        }
    }

    static func single(_ selection: SidebarSelection?) -> WorkspaceSidebarSelection {
        switch selection {
        case .library(let url):
            let standardized = url.standardizedFileURL
            return .library(primary: standardized, urls: [standardized])
        case .playlist(let id):
            return .playlist(primary: id, entryIDs: [id])
        case .window(let id):
            return .window(id)
        case .none:
            return .none
        }
    }

    func reconciledLibrary(availableURLs: Set<URL>) -> WorkspaceSidebarSelection {
        guard case .library(let primary, let urls) = self else { return self }
        let reconciled = LibrarySelectionReconciliation(
            selectedURLs: urls,
            primaryURL: primary,
            availableURLs: availableURLs
        )
        if reconciled.primaryURL == nil && reconciled.selectedURLs.isEmpty {
            return .none
        }
        return .library(primary: reconciled.primaryURL, urls: reconciled.selectedURLs)
    }

    func reconciledPlaylist(orderedAvailableIDs: [UUID]) -> WorkspaceSidebarSelection {
        guard case .playlist(let primary, let entryIDs) = self else { return self }
        let reconciled = PlaylistSelectionReconciliation(
            selectedIDs: Set(entryIDs),
            primaryID: primary,
            availableIDs: Set(orderedAvailableIDs),
            orderedAvailableIDs: orderedAvailableIDs
        )
        let survivingOrder = entryIDs.filter { reconciled.selectedIDs.contains($0) }
        if reconciled.primaryID == nil && survivingOrder.isEmpty {
            return .none
        }
        return .playlist(primary: reconciled.primaryID, entryIDs: survivingOrder)
    }
}

/// Retires deleted library identities without accepting a different Preview source.
nonisolated struct LibrarySelectionReconciliation: Equatable, Sendable {
    let selectedURLs: [URL]
    let primaryURL: URL?

    init(selectedURLs: [URL], primaryURL: URL?, availableURLs: Set<URL>) {
        let available = Set(availableURLs.map(\.standardizedFileURL))
        var seen = Set<URL>()
        var ordered: [URL] = []
        for url in selectedURLs.map(\.standardizedFileURL) where available.contains(url) {
            if seen.insert(url).inserted { ordered.append(url) }
        }
        self.selectedURLs = ordered
        let standardizedPrimary = primaryURL?.standardizedFileURL
        self.primaryURL = standardizedPrimary.flatMap { available.contains($0) ? $0 : nil }
    }
}
