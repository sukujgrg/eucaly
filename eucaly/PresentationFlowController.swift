import Foundation
import Combine
import AppKit
import CoreGraphics

@MainActor
final class PreviewSelectionState: ObservableObject {
    @Published var selectedSlideID: Slide.ID?
}

nonisolated enum PaneDisclosure: Equatable, Sendable {
    case collapsed
    case expanded

    var isCollapsed: Bool { self == .collapsed }
    var isExpanded: Bool { self == .expanded }

    mutating func toggle() {
        self = (self == .collapsed) ? .expanded : .collapsed
    }
}

nonisolated struct DetailPaneDisclosure: Equatable, Sendable {
    var preview: PaneDisclosure = .expanded
    var current: PaneDisclosure = .collapsed
}

nonisolated enum PaneDisclosureEvent: Equatable, Sendable {
    case togglePreview
    case toggleCurrent
    case previewCommitted(hasSlides: Bool)
    case editorOpened
    case loadedPreviewToCurrent(wasEditorPreview: Bool)
    case clearedCurrent
    case currentBecameVisible
}

@MainActor
final class PresentationFlowController: ObservableObject {
    nonisolated enum PreviewSource: Equatable {
        case none
        case files([URL])
        case window(CGWindowID)
        case lyrics

        static func file(_ url: URL) -> PreviewSource {
            .files([url.standardizedFileURL])
        }

        var fileURLs: [URL] {
            if case .files(let urls) = self { return urls.map(\.standardizedFileURL) }
            return []
        }
    }

    struct PendingPreviewLoad: Equatable {
        let source: PreviewSource
    }

    enum PreviewContentState: Equatable {
        case empty(source: PreviewSource = .none)
        case loaded(document: PresentationDocument, source: PreviewSource, notice: String? = nil)
        case unavailable(message: String)
    }

    struct PreviewState: Equatable {
        enum PlaylistCueDisposition: Equatable, Sendable {
            case retainPlaylistCue
            case clearPlaylistCue
        }

        var content: PreviewContentState = .empty()
        var pendingLoad: PendingPreviewLoad? = nil
        var loadToken = UUID()

        /// Exhaustive disposition for whether an active Playlist cue/selection
        /// should stay attached to Preview (no `default:` branches).
        var playlistCueDisposition: PlaylistCueDisposition {
            if let pendingLoad {
                switch pendingLoad.source {
                case .files:
                    return .retainPlaylistCue
                case .none, .window, .lyrics:
                    return .clearPlaylistCue
                }
            }
            switch content {
            case .empty(let source):
                switch source {
                case .none, .files, .window, .lyrics:
                    return .clearPlaylistCue
                }
            case .loaded(_, let source, _):
                switch source {
                case .files:
                    return .retainPlaylistCue
                case .none, .window, .lyrics:
                    return .clearPlaylistCue
                }
            case .unavailable:
                return .retainPlaylistCue
            }
        }
    }

    @Published private(set) var previewState = PreviewState()
    @Published private(set) var detailPaneDisclosure = DetailPaneDisclosure()
    let previewSelection = PreviewSelectionState()

    func apply(_ event: PaneDisclosureEvent) {
        switch event {
        case .togglePreview:
            detailPaneDisclosure.preview.toggle()
        case .toggleCurrent:
            detailPaneDisclosure.current.toggle()
        case .previewCommitted(let hasSlides):
            if hasSlides {
                detailPaneDisclosure.preview = .expanded
            }
        case .editorOpened:
            detailPaneDisclosure.preview = .expanded
        case .loadedPreviewToCurrent(let wasEditorPreview):
            detailPaneDisclosure.current = .expanded
            if !wasEditorPreview {
                detailPaneDisclosure.preview = .collapsed
            }
        case .clearedCurrent:
            detailPaneDisclosure.current = .collapsed
        case .currentBecameVisible:
            detailPaneDisclosure.current = .expanded
        }
    }

    var previewLoadToken: UUID {
        previewState.loadToken
    }

    var previewDocument: PresentationDocument? {
        if case .loaded(let document, _, _) = previewState.content { return document }
        return nil
    }

    var previewSource: PreviewSource {
        switch previewState.content {
        case .empty(let source): source
        case .loaded(_, let source, _): source
        case .unavailable: .none
        }
    }

    var pendingPreviewSource: PreviewSource? {
        previewState.pendingLoad?.source
    }

    var previewLoadError: String? {
        if case .unavailable(let message) = previewState.content { return message }
        return nil
    }

    var previewLoadNotice: String? {
        if case .loaded(_, _, let notice) = previewState.content { return notice }
        return nil
    }

    var previewPDFSource: PDFSlideSource? {
        previewDocument?.soleVirtualPDFSource
    }

    var previewIsEmpty: Bool {
        previewDocument?.isEmpty ?? true
    }

    var previewSlideCount: Int {
        previewDocument?.slideCount ?? 0
    }

    /// Materialized slide array for documents without virtual PDF segments.
    /// Virtual or mixed virtual decks return `[]`; use `previewSlide(at:)` instead.
    var previewSlides: [Slide] {
        previewDocument?.materializedSlides ?? []
    }

    func previewContainsCaptureWindow(_ windowID: CGWindowID? = nil) -> Bool {
        previewDocument?.containsCaptureWindow(windowID) ?? false
    }

    /// Editable lyrics URL for the current Preview deck, without materializing slides.
    func previewEditableLyricsURL() -> URL? {
        guard !previewIsEmpty else { return nil }
        let urls = previewSource.fileURLs
        if urls.count == 1, LibraryFileKind(url: urls[0]).isEditableLyrics {
            return urls[0]
        }
        return previewDocument?.soleEditableLyricsURL
    }

    var previewSelectionID: Slide.ID? {
        previewSelection.selectedSlideID
    }

    /// Snapshot source paths without resolving files or preparing documents.
    /// Pending loads count so a prepared file operation can recheck its read set.
    var referencedFileURLs: Set<URL> {
        var urls = Set(previewDocument?.sourceURLs.map(\.standardizedFileURL) ?? [])
        for url in previewSource.fileURLs { urls.insert(url) }
        for url in pendingPreviewSource?.fileURLs ?? [] { urls.insert(url) }
        return urls
    }

    var isPreviewLoading: Bool {
        pendingPreviewSource != nil
    }

    var canLoadPreview: Bool {
        !isPreviewLoading && previewLoadError == nil && !previewIsEmpty
    }

    func previewSlide(at index: Int) -> Slide? {
        guard let previewDocument, (0..<previewDocument.slideCount).contains(index) else { return nil }
        return previewDocument.slide(at: index)
    }

    func previewSlideIndex(for slideID: Slide.ID) -> Int? {
        previewDocument?.index(of: slideID)
    }

    func setPreviewDocument(
        _ document: PresentationDocument,
        preferredSelection: Slide.ID? = nil,
        preferredSelectionIndex: Int? = nil
    ) {
        guard !document.isEmpty else {
            clearPreviewDocument()
            return
        }
        let selectedByID = preferredSelection.flatMap { id in
            document.containsSlide(id: id) ? id : nil
        }
        let selectedByIndex = preferredSelectionIndex.flatMap { index in
            (0..<document.slideCount).contains(index) ? document.slide(at: index).id : nil
        }
        previewState.content = .loaded(document: document, source: previewSource, notice: previewLoadNotice)
        previewSelection.selectedSlideID = selectedByID ?? selectedByIndex ?? document.firstSlideID
        apply(.previewCommitted(hasSlides: true))
    }

    func setPreviewSlides(
        _ slides: [Slide],
        preferredSelection: Slide.ID? = nil,
        preferredSelectionIndex: Int? = nil
    ) {
        setPreviewDocument(
            .slides(slides),
            preferredSelection: preferredSelection,
            preferredSelectionIndex: preferredSelectionIndex
        )
    }

    func setPreviewPDFSource(
        _ source: PDFSlideSource,
        preferredSelectionIndex: Int? = nil
    ) {
        setPreviewDocument(
            .virtualPDF(source),
            preferredSelectionIndex: preferredSelectionIndex
        )
    }

    func clearPreviewDocument() {
        previewState = PreviewState(content: .empty(source: .none), pendingLoad: nil, loadToken: UUID())
        previewSelection.selectedSlideID = nil
    }

    private func clearPreviewContent() {
        previewState.content = .empty(source: .none)
        previewSelection.selectedSlideID = nil
    }

    /// Source removal is explicit. Drop matching files from a multi-source deck
    /// without inventing a substitute primary. A newer unrelated load keeps its token.
    @discardableResult
    func removePreviewFile(matching matches: (URL) -> Bool) -> Bool {
        removePreviewFileResult(matching: matches).didChange
    }

    /// Removes matching files from pending/accepted Preview state, cancelling any
    /// affected in-flight load and returning its remaining URLs so only the owning
    /// workspace restarts composition for surviving selections.
    func removePreviewFileReturningRemainingPendingURLs(matching matches: (URL) -> Bool) -> [URL] {
        removePreviewFileResult(matching: matches).remainingPendingURLs
    }

    private func removePreviewFileResult(matching matches: (URL) -> Bool) -> (didChange: Bool, remainingPendingURLs: [URL]) {
        let pendingURLs = pendingPreviewSource?.fileURLs ?? []
        let pendingMatches = pendingURLs.contains(where: matches)
        let sourceURLs = previewSource.fileURLs
        let sourceMatches = sourceURLs.contains(where: matches)
        let contentMatches = previewDocument?.sourceURLs.contains(where: matches) == true
        guard pendingMatches || sourceMatches || contentMatches else { return (false, []) }

        var remainingPendingURLs: [URL] = []
        if pendingMatches {
            remainingPendingURLs = pendingURLs.filter { !matches($0) }
            // Cancel the stale in-flight load instead of mutating pending source in place;
            // otherwise the superseded load fails source matching and permanently wedges loading.
            cancelPreviewLoad()
        }

        if contentMatches || sourceMatches {
            let remainingSourceURLs = sourceURLs.filter { !matches($0) }
            // Lyrics-only decks have no per-slide URLs; ownership is previewSource.
            // When every owning file is removed, retire the whole Preview.
            if remainingSourceURLs.isEmpty && sourceMatches {
                clearPreviewContent()
            } else if let document = previewDocument, !document.isEmpty, contentMatches {
                let remaining = document.removingSources(matching: matches)
                if remaining.isEmpty {
                    clearPreviewContent()
                } else {
                    let previousSelection = previewSelection.selectedSlideID
                    let nextSource: PreviewSource = remainingSourceURLs.isEmpty ? .none : .files(remainingSourceURLs)
                    previewState.content = .loaded(document: remaining, source: nextSource, notice: nil)
                    if let previousSelection, remaining.containsSlide(id: previousSelection) {
                        previewSelection.selectedSlideID = previousSelection
                    } else {
                        previewSelection.selectedSlideID = remaining.firstSlideID
                    }
                }
            } else if remainingSourceURLs.isEmpty {
                clearPreviewContent()
            } else if sourceMatches {
                if let document = previewDocument, !document.isEmpty {
                    previewState.content = .loaded(document: document, source: .files(remainingSourceURLs), notice: nil)
                } else {
                    previewState.content = .empty(source: .files(remainingSourceURLs))
                }
            }
        } else {
            switch previewState.content {
            case .loaded(let document, let source, _):
                previewState.content = .loaded(document: document, source: source, notice: nil)
            case .unavailable:
                previewState.content = .empty(source: .none)
            case .empty:
                break
            }
        }
        return (true, remainingPendingURLs)
    }

    @discardableResult
    func beginPreviewLoad(to source: PreviewSource) -> UUID {
        let token = UUID()
        let nextContent: PreviewContentState
        switch previewState.content {
        case .loaded(let document, let existingSource, _):
            nextContent = .loaded(document: document, source: existingSource, notice: nil)
        case .unavailable:
            nextContent = .empty(source: .none)
        case .empty(let existingSource):
            nextContent = .empty(source: existingSource)
        }
        previewState = PreviewState(
            content: nextContent,
            pendingLoad: PendingPreviewLoad(source: source),
            loadToken: token
        )
        return token
    }

    /// Atomically finishes a pending preview load directly into `.loaded` or
    /// `.unavailable` without publishing an intermediate settled `.empty(.files)` state.
    @discardableResult
    func completePreviewLoad(
        token: UUID,
        source: PreviewSource,
        document: PresentationDocument,
        notice: String? = nil,
        soleLyricsURL: URL? = nil,
        unavailableMessage: String? = nil
    ) -> Bool {
        guard let pending = previewState.pendingLoad,
              previewState.loadToken == token,
              pending.source == source else { return false }
        if document.isEmpty {
            let message = unavailableMessage ?? "Couldn’t load \(previewSourceName(source))."
            previewState = PreviewState(
                content: .unavailable(message: message),
                pendingLoad: nil,
                loadToken: token
            )
            previewSelection.selectedSlideID = nil
        } else {
            let effectiveSource = soleLyricsURL.map(PreviewSource.file) ?? source
            previewState = PreviewState(
                content: .loaded(document: document, source: effectiveSource, notice: notice),
                pendingLoad: nil,
                loadToken: token
            )
            previewSelection.selectedSlideID = document.firstSlideID
            apply(.previewCommitted(hasSlides: true))
        }
        return true
    }

    @discardableResult
    func completePreviewLoad(token: UUID, source: PreviewSource) -> Bool {
        guard let pending = previewState.pendingLoad,
              previewState.loadToken == token,
              pending.source == source else { return false }
        let nextContent: PreviewContentState
        switch previewState.content {
        case .loaded(let document, _, let notice):
            nextContent = .loaded(document: document, source: source, notice: notice)
        case .empty, .unavailable:
            nextContent = .empty(source: source)
        }
        previewState = PreviewState(content: nextContent, pendingLoad: nil, loadToken: token)
        return true
    }

    @discardableResult
    func failPreviewLoad(token: UUID, source: PreviewSource) -> Bool {
        guard let pending = previewState.pendingLoad,
              previewState.loadToken == token,
              pending.source == source else { return false }
        showUnavailablePreview("Couldn’t load \(previewSourceName(source)).")
        return true
    }

    func cancelPreviewLoad() {
        previewState = PreviewState(
            content: previewState.content,
            pendingLoad: nil,
            loadToken: UUID()
        )
    }

    func setPreviewSource(_ source: PreviewSource) {
        let nextContent: PreviewContentState
        switch previewState.content {
        case .loaded(let document, _, _):
            nextContent = .loaded(document: document, source: source, notice: nil)
        case .empty, .unavailable:
            nextContent = .empty(source: source)
        }
        previewState = PreviewState(content: nextContent, pendingLoad: nil, loadToken: UUID())
    }

    func setPreviewLoadNotice(_ notice: String?) {
        if case .loaded(let document, let source, _) = previewState.content {
            previewState.content = .loaded(document: document, source: source, notice: notice)
        }
    }

    /// Missing Playlist rows remain selectable for removal, but cannot leave a
    /// previously accepted or pending source available under their selection.
    @discardableResult
    func previewPlaylistEntry(_ id: UUID, from playlist: PlaylistStore, loadFile: (URL) -> Void) -> Bool {
        guard let url = playlist.resolvedURL(for: id) else {
            let title = playlist.entries.first(where: { $0.id == id }).map {
                URL(fileURLWithPath: $0.relativePath).lastPathComponent
            } ?? "the selected Playlist item"
            showUnavailablePreview("Couldn’t load \(title). The file is missing or unavailable.")
            return false
        }
        loadFile(url)
        return true
    }

    /// Resolve ordered playlist entry IDs to readable file URLs; missing entries
    /// become skipped titles without inventing a substitute primary.
    func resolvedPlaylistURLs(
        _ ids: [UUID],
        from playlist: PlaylistStore
    ) -> (urls: [URL], skippedTitles: [String]) {
        var urls: [URL] = []
        var skipped: [String] = []
        for id in ids {
            if let url = playlist.resolvedURL(for: id) {
                urls.append(url)
            } else {
                let title = playlist.entries.first(where: { $0.id == id }).map {
                    URL(fileURLWithPath: $0.relativePath).lastPathComponent
                } ?? "Playlist item"
                skipped.append(title)
            }
        }
        return (urls, skipped)
    }

    /// The picker can retire an old window while a newer file selection is
    /// loading. Remove that window's Preview without canceling the newer load.
    @discardableResult
    func clearUnavailableWindowPreview(availableWindowIDs: Set<CGWindowID>) -> Bool {
        let unavailableSource: Bool
        if case .window(let id) = previewSource {
            unavailableSource = !availableWindowIDs.contains(id)
        } else {
            unavailableSource = false
        }
        let hasUnavailableSlide = (0..<(previewDocument?.slideCount ?? 0)).contains { index in
            guard let id = previewDocument?.slide(at: index).captureWindowID else { return false }
            return !availableWindowIDs.contains(id)
        }
        guard unavailableSource || hasUnavailableSlide else { return false }

        switch pendingPreviewSource {
        case .files?, .lyrics?:
            clearPreviewContent()
        case .window(let id)? where availableWindowIDs.contains(id):
            clearPreviewContent()
        default:
            clearPreviewDocument()
        }
        return true
    }

    func showUnavailablePreview(_ message: String) {
        previewState = PreviewState(content: .unavailable(message: message), pendingLoad: nil, loadToken: UUID())
        previewSelection.selectedSlideID = nil
    }

    private func previewSourceName(_ source: PreviewSource) -> String {
        switch source {
        case .files(let urls):
            if urls.count == 1 { return urls[0].lastPathComponent }
            if urls.isEmpty { return "the selected items" }
            return "\(urls.count) selected items"
        case .window: return "the selected window"
        case .lyrics: return "the lyrics draft"
        case .none: return "the selected item"
        }
    }

    func selectPreviewSlide(_ slideID: Slide.ID) {
        guard previewDocument?.index(of: slideID) != nil else { return }
        previewSelection.selectedSlideID = slideID
    }

    func movePreviewSelection(delta: Int) {
        guard let document = previewDocument, document.slideCount > 0 else { return }
        guard let selectedSlideID = previewSelection.selectedSlideID,
              let index = document.index(of: selectedSlideID) else {
            previewSelection.selectedSlideID = document.slide(at: 0).id
            return
        }

        let nextIndex = max(0, min(document.slideCount - 1, index + delta))
        previewSelection.selectedSlideID = document.slide(at: nextIndex).id
    }

    @discardableResult
    func setCurrentDocument(
        _ document: PresentationDocument,
        in session: PresentationSession,
        lyricsSourceURL: URL? = nil,
        preferredSelection: Slide.ID? = nil,
        preferredSelectionIndex: Int? = nil
    ) -> Bool {
        session.setPresentationDocument(
            document,
            lyricsSourceURL: lyricsSourceURL,
            preferredSelection: preferredSelection,
            preferredSelectionIndex: preferredSelectionIndex
        )
    }

    @discardableResult
    func setCurrentSlides(
        _ slides: [Slide],
        in session: PresentationSession,
        lyricsSourceURL: URL? = nil,
        preferredSelection: Slide.ID? = nil,
        preferredSelectionIndex: Int? = nil
    ) -> Bool {
        setCurrentDocument(
            .slides(slides),
            in: session,
            lyricsSourceURL: lyricsSourceURL,
            preferredSelection: preferredSelection,
            preferredSelectionIndex: preferredSelectionIndex
        )
    }

    @discardableResult
    func setCurrentPDFSource(
        _ source: PDFSlideSource,
        in session: PresentationSession,
        preferredSelection: Slide.ID? = nil,
        preferredSelectionIndex: Int? = nil
    ) -> Bool {
        setCurrentDocument(
            .virtualPDF(source),
            in: session,
            preferredSelection: preferredSelection,
            preferredSelectionIndex: preferredSelectionIndex
        )
    }

    func clearCurrentDocument(in session: PresentationSession) {
        session.clearSlides()
    }

    func selectCurrentSlide(_ slideID: Slide.ID, in session: PresentationSession) {
        session.selectCurrentSlide(slideID)
    }
}
