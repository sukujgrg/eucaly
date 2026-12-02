import SwiftUI
import AppKit
import UniformTypeIdentifiers
import CoreGraphics
import Combine

public struct ContentView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let workspaceCommands: OutputWorkspaceCommands
    private let workspaceMenu: OutputWorkspaceMenuController
    private let controlPreferences: UserDefaults
    private struct ImportIntentSnapshot: Equatable {
        let previewToken: UUID
        let editorFingerprint: LyricsEditorImportFingerprint
        let workspaceSelection: WorkspaceSidebarSelection
        let previewSelection: Slide.ID?
        let selectedAudio: URL?
        let activeAudio: URL?
        let audioPlaybackState: PresentationSession.BackgroundAudioPlaybackState
    }

    private struct ActiveImport {
        let id: UUID
        let cancellation: LibraryImportCancellation
        let baselineIntent: ImportIntentSnapshot
        var intentSuperseded = false
    }

    private enum ImportState {
        case idle
        case importing(ActiveImport)

        var isImporting: Bool {
            if case .importing = self { return true }
            return false
        }

        mutating func supersedeIntent() {
            if case .importing(var active) = self {
                active.intentSuperseded = true
                self = .importing(active)
            }
        }
    }

    private struct LibraryProjectionState {
        var folderURL: URL?
        var markdownFiles: [URL] = []
        var previewLibraryFiles: [URL] = []
        var backgroundAudioLibraryFiles: [URL] = []
        var backgroundAudioLibraryURLSet: Set<URL> = []
        var fileDisplayNames: [URL: String] = [:]
        var appliedInventoryRevision: UInt64?
        var isLoading = false
        var loadFailure: LibraryLoadFailure?
        var revision = 0
        var displayedRootURL: URL?
        var rootAccess: SecurityScopedAccess?

        var securityScopedRootURL: URL? { rootAccess?.url }

        mutating func updateRootAccess(_ url: URL?) -> Bool {
            guard rootAccess?.url != url else { return false }
            rootAccess?.release()
            rootAccess = url.map { SecurityScopedAccess(url: $0) }
            return true
        }

        mutating func releaseRootAccess() {
            rootAccess?.release()
            rootAccess = nil
        }
    }

    @State private var hasInitializedControls = false
    @State private var importPanel = LibraryImportPanelController()
    @State private var fileTrashController = LibraryFileTrashController()
    @State private var importState: ImportState = .idle
    @StateObject private var lyricsEditor = LyricsEditorSession()
    @State private var lyricsEditorFocusController = PlainTextEditorFocusController()
    @State private var lyricsCleanupController = LyricsCleanupController()
    @StateObject private var session: PresentationSession
    @ObservedObject private var outputProfiles: OutputProfileStore
    @ObservedObject private var backgroundSettings: WorkspaceBackgroundSettings
    @ObservedObject private var projectionDisplays: ProjectionDisplayManager
    @StateObject private var flow: PresentationFlowController
    @State private var libraryProjection = LibraryProjectionState()
    @State private var workspaceSelection: WorkspaceSidebarSelection = .none
    @StateObject private var playlistStore: PlaylistStore
    @AppStorage("libraryRootPath") private var libraryRootPath: String = ""
    @AppStorage("libraryRootBookmark") private var libraryRootBookmark: String = ""
    @AppStorage("thumbnailScale") private var thumbnailScale: Double = 1.0
    @AppStorage("windowCaptureFrameRate") private var windowCaptureFrameRate: Int = 30
    @State private var backgroundAudioVolumeDraft: Double = 1.0
    @State private var backgroundAudioVolumeDebounceToken = UUID()
    @State private var newFileWarning: String? = nil
    @State private var selectedAudioURL: URL? = nil
    @State private var librarySearch: LibrarySearchModel
    @State private var libraryScrollRequest: LibraryScrollRequest?
    private let libraryInventory: LibraryInventoryStore
    @State private var lyricsProjectionSize: CGSize?
    @FocusState private var focusedDetailTarget: DetailFocusTarget?
    @StateObject private var screenCaptureManager = ScreenCaptureManager.shared
    @EnvironmentObject private var appUpdateViewModel: AppUpdateViewModel
    @State private var isEditorPreviewAreaCollapsed: Bool = false
    private let playlistDirectoryName = "Playlist"
    private let windowCaptureFrameRateOptions = [24, 30, 60]
    private let libraryFileScanner = LibraryFileScannerService()

    private var isImporting: Bool { importState.isImporting }
    private var sidebarSelection: SidebarSelection? { workspaceSelection.primary }
    private var selectedLibraryURLs: [URL] { workspaceSelection.libraryURLs }
    private var selectedPlaylistEntryIDs: [UUID] { workspaceSelection.playlistEntryIDs }
    private var markdownFiles: [URL] { libraryProjection.markdownFiles }
    private var previewLibraryFiles: [URL] { libraryProjection.previewLibraryFiles }
    private var backgroundAudioLibraryFiles: [URL] { libraryProjection.backgroundAudioLibraryFiles }
    private var backgroundAudioLibraryURLSet: Set<URL> { libraryProjection.backgroundAudioLibraryURLSet }
    private var isLibraryLoading: Bool { libraryProjection.isLoading }
    private var libraryLoadFailure: LibraryLoadFailure? { libraryProjection.loadFailure }
    private var libraryRevision: Int { libraryProjection.revision }
    private var securityScopedRoot: URL? { libraryProjection.securityScopedRootURL }

    init(session: PresentationSession, commands: OutputWorkspaceCommands, workspaceMenu: OutputWorkspaceMenuController,
         librarySearch: LibrarySearchModel? = nil, playlistStore: PlaylistStore? = nil,
         libraryInventory: LibraryInventoryStore? = nil, controlPreferences: UserDefaults = .standard) {
        self.projectionDisplays = session.outputCoordinator.displays
        workspaceCommands = commands
        self.workspaceMenu = workspaceMenu
        self.controlPreferences = controlPreferences
        self.libraryInventory = libraryInventory ?? .shared
        _librarySearch = State(initialValue: librarySearch ?? LibrarySearchModel())
        _playlistStore = StateObject(wrappedValue: playlistStore ?? .shared)
        _session = StateObject(wrappedValue: session)
        _flow = StateObject(wrappedValue: session.outputCoordinator.program(session.outputSourceID).flow)
        _outputProfiles = ObservedObject(wrappedValue: session.outputCoordinator.profiles)
        _backgroundSettings = ObservedObject(wrappedValue: session.backgroundSettings)
    }

    private var backgroundAudioVolume: Double { backgroundSettings.values.audioVolume }
    private var backgroundAudioLoop: Bool { backgroundSettings.values.audioLoop }

    private typealias PreviewSource = PresentationFlowController.PreviewSource
    private var previewSource: PreviewSource {
        get { flow.previewSource }
    }
    private var previewLoadToken: UUID { flow.previewLoadToken }
    private var previewLoadError: String? { flow.previewLoadError }
    private var currentLyricsSourceURL: URL? { session.currentLyricsSourceURL }

    private enum EditorExitAction: Equatable {
        case closeEditor
        case newLyrics
        case sidebarSelection(SidebarSelectionRequest)
        case editLyrics(URL)
        case editCurrentLyrics(URL)
    }

    private enum EditorExitDecision {
        case save
        case discard
        case cancel
    }

    private struct SidebarSelectionRequest: Equatable {
        let change: SidebarSelectionChange
    }

    /// Editor is only available for a single selected lyrics file.
    private var isCurrentSelectionMediaFile: Bool {
        if workspaceSelection.isMultiSelection { return true }
        guard let url = currentSelectedURL else { return false }
        let kind = LibraryFileKind(url: url)
        switch kind {
        case .pdf, .image, .video:
            return true
        default:
            return false
        }
    }

    private var isWindowCaptureSupported: Bool { true }

    private var captureWindows: [ScreenCaptureManager.CapturedWindow] {
        guard isWindowCaptureSupported else { return [] }
        return screenCaptureManager.windows
    }

    private func deferSessionChange(_ action: @escaping () -> Void) {
        DispatchQueue.main.async {
            action()
        }
    }

    private func syncWindowCaptureFrameRate() {
        let normalized = windowCaptureFrameRateOptions.contains(windowCaptureFrameRate)
            ? windowCaptureFrameRate
            : 30
        if normalized != windowCaptureFrameRate {
            DispatchQueue.main.async {
                windowCaptureFrameRate = normalized
            }
        }
        if #available(macOS 14.0, *) {
            screenCaptureManager.preferredFrameRate = normalized
        }
    }

    public var body: some View {
        rootSplitView
            .onChange(of: lyricsEditor.documentID) { _, _ in lyricsCleanupController.cancel() }
            .onChange(of: lyricsEditor.isEditing) { _, isEditing in
                if !isEditing { lyricsCleanupController.cancel() }
            }
            .environment(\.lyricsProjectionSize, lyricsProjectionSize)
            .environment(\.audienceOutputProfile, session.outputCoordinator.thumbnailProfile(workspace: session.outputSourceID))
            .background(
                OutputWorkspaceCloseConfirmation(commands: workspaceCommands, shouldClose: confirmMainWindowClose,
                                                 willClose: handleControlsWillClose,
                                                 editorFileURL: { lyricsEditor.isEditing ? lyricsEditor.sourceURL : nil },
                                                 canSaveLyrics: { hasActiveEditorPane && canSaveEditorContent },
                                                 isEditingLyrics: { hasActiveEditorPane },
                                                 isEditorPreviewSynced: { lyricsEditor.isPreviewSynchronized },
                                                 hasSecurityScopedAccess: { libraryProjection.rootAccess != nil },
                                                 securityScopedRootURL: { securityScopedRoot },
                                                 didRemoveFile: handleRemovedLibraryFile)
                    .frame(width: 0, height: 0)
            )
    }

    private var rootSplitView: some View {
        rootSplitWithNotificationObservers
    }

    private var rootSplitBase: some View {
        WorkspaceSplitView(sidebarConfiguration: sidebarConfiguration,
            workspaceMenu: workspaceMenu, defaults: controlPreferences,
            session: session, updates: appUpdateViewModel,
            toggleSlides: toggleSlidesFromUI, searchLibrary: presentLibrarySearch,
            manageOutputs: showOutputSettings,
            manageProfiles: showProfileSettings,
            controlPlane: workspaceCommands.controlPlane,
            detail: detailPane.safeAreaInset(edge: .top, spacing: 0) { workspaceNotices })
    }

    private var workspaceNotices: some View {
        VStack(spacing: 0) {
            OutputIssueBanner(session: session, manageOutputs: showOutputSettings)
            if isImporting {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Importing files…")
                    Spacer()
                }
                .font(.caption)
                .padding(10)
            }
            if let newFileWarning, !hasActiveEditorPane || isEditorPreviewAreaCollapsed {
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.triangle")
                    Text(newFileWarning).frame(maxWidth: .infinity, alignment: .leading)
                    Button("Dismiss") { self.newFileWarning = nil }
                }
                .font(.caption)
                .foregroundStyle(.orange)
                .padding(10)
            }
        }
    }

    private var rootSplitWithStateObservers: some View {
        rootSplitBase
        .onAppear {
            guard !hasInitializedControls else { return }
            hasInitializedControls = true
            handleRootOnAppear()
            syncWindowCaptureFrameRate()
        }
        .onChange(of: libraryRootBookmark) { _, _ in
            refreshLibraryRootAccess()
        }
        .onChange(of: libraryRootPath) { _, _ in
            refreshLibraryRootAccess()
        }
        .onChange(of: playlistStore.entries) { _, _ in
            reconcilePlaylistSelection()
        }
        .onChange(of: session.backgroundAudioURL) { _, newValue in
            selectedAudioURL = newValue?.standardizedFileURL
        }
        .onChange(of: libraryProjection.revision) { _, _ in
            guard let selected = selectedAudioURL?.standardizedFileURL,
                  !backgroundAudioLibraryURLSet.contains(selected) else { return }
            importState.supersedeIntent()
            selectedAudioURL = session.backgroundAudioURL?.standardizedFileURL
        }
        .onChange(of: session.backgroundAudioPlaybackState) { _, _ in
            importState.supersedeIntent()
        }
        .onChange(of: backgroundAudioVolume) { _, newValue in
            handleBackgroundAudioVolumeChange(newValue)
        }
        .onChange(of: windowCaptureFrameRate) { _, _ in
            syncWindowCaptureFrameRate()
        }
        .onChange(of: outputProfiles.document.destinations) { _, _ in
            updateLyricsProjectionSize()
        }
        .onChange(of: projectionDisplays.revision) { _, _ in
            updateLyricsProjectionSize()
        }
    }

    private func handleControlsWillClose() {
        workspaceCommands.librarySearchPresenter.dismiss()
        lyricsCleanupController.cancel()
        fileTrashController.cancel()
        importPanel.cancel()
        cancelFileImport()
        cancelPreviewLoad()
        librarySearch.cancelDebounce()
        libraryProjection.isLoading = false
        librarySearch.setIndexing(false)
        releaseSecurityScopedAccess()
        // Capture views release their own streams when removed. The surviving
        // projection session (and app termination) owns global capture cleanup.
    }

    private var rootSplitWithNotificationObservers: some View {
        rootSplitWithStateObservers
            .onReceive(libraryInventory.changes, perform: applyLibraryInventory)
            .onReceive(screenCaptureManager.$windows, perform: handleCaptureWindowsUpdate)
            .onReceive(screenCaptureManager.windowPickerSelections, perform: handleWindowPickerSelection)
            .onReceive(NotificationCenter.default.publisher(for: .newLyrics), perform: handleNewLyricsNotification)
            .onReceive(NotificationCenter.default.publisher(for: .saveLyrics), perform: handleSaveLyricsNotification)
            .onReceive(NotificationCenter.default.publisher(for: .showLibrarySearch)) { _ in
                guard workspaceCommands.isActive else { return }
                presentLibrarySearch()
            }
            .onReceive(NotificationCenter.default.publisher(for: .refreshLibrary)) { _ in
                guard workspaceCommands.isActive else { return }
                refreshLibrary()
            }
    }

    private var sidebarConfiguration: SidebarConfiguration {
        SidebarConfiguration(
            session: session,
            isWindowCaptureSupported: isWindowCaptureSupported,
            libraryFiles: previewLibraryFiles,
            audioFiles: backgroundAudioLibraryFiles,
            isLibraryLoading: isLibraryLoading,
            libraryLoadFailure: libraryLoadFailure,
            libraryRevision: libraryRevision,
            playlistItems: playlistStore.sidebarItems,
            libraryRootURL: libraryRootURL,
            captureWindows: captureWindows,
            libraryScrollRequest: libraryScrollRequest,
            selectedLibraryURLs: selectedLibraryURLs,
            selectedPlaylistEntryIDs: selectedPlaylistEntryIDs,
            sidebarSelection: sidebarSelection,
            selectedAudioURL: selectedAudioURL,
            backgroundAudioLoop: backgroundAudioLoop,
            backgroundAudioVolumeDraft: backgroundAudioVolumeDraft,
            windowCaptureFrameRate: windowCaptureFrameRate,
            displayName: { displayName(for: $0) },
            onImportToLibrary: importFilesToLibrary,
            onRetryLibraryLoad: refreshLibrary,
            onImportToAudio: importAudioToLibrary,
            onAddLibraryItemToPlaylist: addLibraryItemToPlaylist,
            onMoveFileToTrash: moveLibraryFileToTrash,
            onRemovePlaylistItem: removePlaylistItem,
            onRemoveSelectedFromPlaylist: removeSelectedFromPlaylist,
            onMovePlaylistUp: moveSelectedPlaylistEntriesUp,
            onMovePlaylistDown: moveSelectedPlaylistEntriesDown,
            onSelectBackgroundAudio: selectBackgroundAudio,
            onPlayPauseBackgroundAudio: toggleBackgroundAudioPlayback,
            onStopBackgroundAudio: stopBackgroundAudioPlayback,
            onClearBackgroundAudio: clearBackgroundAudio,
            onApplyBackgroundAudioVolume: handleBackgroundAudioVolumeDraftChange,
            onSeekBackgroundAudio: seekBackgroundAudio,
            onSelectionRequest: { change in
                handleSidebarSelectionRequest(change)
            },
            onPickWindow: pickWindowForPreview,
            onClearSelectedWindow: clearSelectedWindowFromSidebar,
            setSelectedAudioURL: { selection in
                importState.supersedeIntent()
                selectedAudioURL = selection
            },
            setBackgroundAudioLoop: { session.setBackgroundAudioLoop($0) },
            setBackgroundAudioVolumeDraft: { backgroundAudioVolumeDraft = $0 },
            setWindowCaptureFrameRate: { windowCaptureFrameRate = $0 }
        )
    }

    @ViewBuilder
    private var detailPane: some View {
        detailView
    }

    private func showOutputSettings() {
        NotificationCenter.default.post(name: .showManageOutputsSettings, object: nil)
    }

    private func showProfileSettings() {
        let profileID = session.outputCoordinator.profiles.defaultDestination(for: session.outputSourceID)?.profileID
        AppDelegate.postShowManageProfiles(profileID: profileID)
    }

    private func handleRootOnAppear() {
        deferSessionChange {
            projectionDisplays.refresh()
            updateLyricsProjectionSize()
        }
        refreshLibraryRootAccess()
        loadPlaylists()
        selectedAudioURL = session.backgroundAudioURL?.standardizedFileURL
        backgroundAudioVolumeDraft = backgroundAudioVolume
    }

    private func handleBackgroundAudioVolumeChange(_ newValue: Double) {
        if abs(backgroundAudioVolumeDraft - newValue) > 0.0001 {
            backgroundAudioVolumeDraft = newValue
        }
    }

    private func handleCaptureWindowsUpdate(_ windows: [ScreenCaptureManager.CapturedWindow]) {
        guard isWindowCaptureSupported else { return }
        let windowIDs = Set(windows.map(\.windowID))
        if case .window(let currentID) = sidebarSelection,
           !windowIDs.contains(currentID) {
            setSidebarSelectionWithoutLoading(nil)
        }
        if flow.clearUnavailableWindowPreview(availableWindowIDs: windowIDs) {
            lyricsEditor.invalidatePreview()
            releaseWindowCaptureSelectionIfUnused()
        }
    }

    private func handleWindowPickerSelection(_ result: WindowCapturePickerRouting.Selection) {
        guard result.workspaceID == session.outputSourceID else { return }
        let windowID = result.windowID
        let selection = SidebarSelection.window(windowID)
        guard sidebarSelection != selection,
              captureWindows.contains(where: { $0.windowID == windowID }) else {
            return
        }
        handleSidebarSelectionRequest(SidebarSelectionChange(primary: selection))
    }

    private func handleNewLyricsNotification(_ notification: Notification) {
        guard workspaceCommands.isActive else { return }
        DispatchQueue.main.async {
            requestEditorExit(.newLyrics)
        }
    }

    private func handleSaveLyricsNotification(_ notification: Notification) {
        guard workspaceCommands.isActive else { return }
        guard lyricsEditor.isEditing, !isCurrentSelectionMediaFile else { return }
        deferSessionChange {
            _ = saveEditorDraft()
        }
    }

    private func beginNewLyrics() {
        var state = NewLyricsState(
            editor: lyricsEditor,
            selectedPlaylistEntryIDs: selectedPlaylistEntryIDs,
            sidebarSelection: sidebarSelection
        )
        NewLyricsAction.apply(state: &state, clearPreview: clearPreviewDocument)
        if case .playlist(let id) = state.sidebarSelection {
            workspaceSelection = .playlist(primary: id, entryIDs: state.selectedPlaylistEntryIDs)
        } else if !state.selectedPlaylistEntryIDs.isEmpty {
            workspaceSelection = .playlist(primary: nil, entryIDs: state.selectedPlaylistEntryIDs)
        } else {
            workspaceSelection = .single(state.sidebarSelection)
        }
        isEditorPreviewAreaCollapsed = false
        newFileWarning = nil
    }

    private var detailView: some View {
        DetailRootView(
            editorPane: EditorPaneContainerView(
                newFileWarning: newFileWarning,
                editor: lyricsEditor,
                saveButtonTitle: saveButtonTitle,
                focusController: lyricsEditorFocusController,
                onAction: handleEditorAction
            ),
            previewPane: PreviewPaneContainerView(
                flow: flow,
                isEditorPreviewAreaCollapsed: isEditorPreviewAreaCollapsed,
                hasEditorPane: hasActiveEditorPane,
                canEditSelection: canEditSelection && !isPreviewLoading && previewLoadError == nil,
                canLoadToCurrent: canLoadPreviewToCurrent,
                loadToCurrentHelp: loadToCurrentHelp,
                loadError: previewLoadError,
                loadNotice: flow.previewLoadNotice,
                thumbnailScale: thumbnailScale,
                onEdit: beginLyricsEditing,
                onLoadToCurrent: handleLoadPreviewToCurrent,
                onToggleEditorPreviewArea: toggleEditorPreviewArea
            ),
            currentPane: CurrentPaneContainerView(
                session: session,
                playbackProgress: session.playbackProgress,
                flow: flow,
                thumbnailScale: thumbnailScale,
                canEditCurrentLyrics: canEditCurrentLyrics,
                onEditCurrentLyrics: beginCurrentLyricsEditing,
                onClearCurrent: clearCurrentDocument,
                focusedDetailTarget: $focusedDetailTarget
            ),
            hasEditorPane: hasActiveEditorPane,
            isEditorPreviewAreaCollapsed: isEditorPreviewAreaCollapsed
        )
    }

    private var hasActiveEditorPane: Bool {
        lyricsEditor.isEditing && !isCurrentSelectionMediaFile
    }

    private var saveButtonTitle: String {
        editorSourceURL == nil ? "Save As…" : "Save"
    }

    private var canSaveEditorContent: Bool {
        lyricsEditor.canSave
    }

    private func handleEditorAction(_ action: EditorPaneAction) {
        importState.supersedeIntent()
        switch action {
        case .close:
            requestEditorExit(.closeEditor)
        case .save:
            _ = saveEditorDraft()
        case .previewDraft:
            guard hasActiveEditorPane, lyricsEditor.canPreviewDraft else { return }
            _ = syncEditorDraftToPreview()
        case .format:
            formatEditorDraft()
        case .cleanUp:
            cleanUpEditorDraft()
        case .clear:
            guard hasActiveEditorPane, !lyricsEditor.draft.isEmpty else { return }
            if !lyricsEditorFocusController.clearLyrics() { lyricsEditor.clearDraft() }
            clearPreviewDocument()
        }
    }

    @discardableResult
    private func requestEditorExit(_ action: EditorExitAction) -> Bool {
        lyricsCleanupController.cancel()
        importState.supersedeIntent()
        guard lyricsEditor.isEditing else {
            performEditorExit(action)
            return true
        }
        guard lyricsEditor.isDirty else {
            lyricsEditor.endEditing()
            performEditorExit(action)
            return true
        }

        switch presentDirtyEditorAlert() {
        case .save:
            guard saveEditorDraft() else { return false }
        case .discard:
            if action == .closeEditor {
                restoreSavedEditorPreview()
            }
        case .cancel:
            return false
        }

        lyricsEditor.endEditing()
        performEditorExit(action)
        return true
    }

    private func presentDirtyEditorAlert() -> EditorExitDecision {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Save changes to these lyrics?"
        alert.informativeText = "Your edits have not been saved to disk."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Discard Changes")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.isEnabled = lyricsEditor.hasLoadableDraft

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .save
        case .alertSecondButtonReturn:
            return .discard
        default:
            return .cancel
        }
    }

    private func performEditorExit(_ action: EditorExitAction) {
        switch action {
        case .closeEditor:
            break
        case .newLyrics:
            beginNewLyrics()
        case .sidebarSelection(let request):
            commitSidebarSelection(request)
        case .editLyrics(let url):
            startLyricsEditing(url: url)
        case .editCurrentLyrics(let url):
            startCurrentLyricsEditing(url: url)
        }
    }

    private func toggleEditorPreviewArea() {
        if !isEditorPreviewAreaCollapsed {
            lyricsEditorFocusController.resignFocus()
        }
        // Loads also change this flag; only an explicit disclosure animates it.
        InterfaceMotion.disclosure.animate(reduceMotion: reduceMotion) {
            isEditorPreviewAreaCollapsed.toggle()
        }
    }

    private func confirmMainWindowClose() -> Bool {
        guard lyricsEditor.isDirty else { return true }

        switch presentDirtyEditorAlert() {
        case .save:
            return saveEditorDraft()
        case .discard:
            lyricsEditor.endEditing()
            return true
        case .cancel:
            return false
        }
    }

    @discardableResult
    private func commitCurrentDocument(
        _ document: PresentationDocument,
        lyricsSourceURL: URL? = nil,
        preferredSelection: Slide.ID? = nil,
        preferredSelectionIndex: Int? = nil
    ) -> Bool {
        flow.setCurrentDocument(
            document,
            in: session,
            lyricsSourceURL: lyricsSourceURL,
            preferredSelection: preferredSelection,
            preferredSelectionIndex: preferredSelectionIndex
        )
    }

    @discardableResult
    private func commitCurrentSlides(
        _ slides: [Slide],
        lyricsSourceURL: URL? = nil,
        preferredSelection: Slide.ID? = nil,
        preferredSelectionIndex: Int? = nil
    ) -> Bool {
        commitCurrentDocument(
            .slides(slides),
            lyricsSourceURL: lyricsSourceURL,
            preferredSelection: preferredSelection,
            preferredSelectionIndex: preferredSelectionIndex
        )
    }

    private func clearPreviewDocument() {
        let clearedWindowFromPreview = flow.previewContainsCaptureWindow()
        flow.clearPreviewDocument()
        lyricsEditor.invalidatePreview()
        if clearedWindowFromPreview {
            releaseWindowCaptureSelectionIfUnused()
        }
    }

    private func clearCurrentDocument() {
        let clearedWindowFromCurrent = (0..<session.slideCount).contains {
            session.slide(at: $0)?.captureWindowID != nil
        }
        flow.clearCurrentDocument(in: session)
        flow.isCurrentCollapsed = true
        if clearedWindowFromCurrent, case .window = sidebarSelection {
            setSidebarSelectionWithoutLoading(nil)
        }
        if clearedWindowFromCurrent {
            releaseWindowCaptureSelectionIfUnused()
        }
    }

    private func releaseWindowCaptureSelectionIfUnused() {
        session.outputCoordinator.releaseUnusedWindowCaptureSelection()
    }

    private func selectCurrentSlide(_ slideID: Slide.ID) {
        flow.selectCurrentSlide(slideID, in: session)
    }

    private var controlPlane: WorkspaceControlPlane {
        if let hosted = workspaceCommands.controlPlane {
            return hosted
        }
        let isEditing = hasActiveEditorPane
        let editorURL = lyricsEditor.isEditing ? lyricsEditor.sourceURL : nil
        let isEditorPreview = WorkspaceControlsPreviewState.isEditorPreviewSource(
            isEditingLyrics: isEditing,
            editingFileURL: editorURL,
            previewSource: flow.previewSource
        )
        let previewState = WorkspaceControlsPreviewState(
            isControlsOpen: true,
            isEditorPreviewSource: isEditorPreview,
            isEditorPreviewSynced: lyricsEditor.isPreviewSynchronized,
            hasSecurityScopedAccess: libraryProjection.rootAccess != nil || securityScopedRoot != nil,
            securityScopedRootURL: securityScopedRoot,
            editorSourceURL: isEditing ? editorURL : nil
        )
        return WorkspaceControlPlane(
            outputs: session.outputCoordinator,
            controlsPreviewState: { id in
                id == session.outputSourceID ? previewState : .closed
            }
        )
    }

    private func handleLoadPreviewToCurrent() {
        let wasEditorPreview = WorkspaceControlsPreviewState.isEditorPreviewSource(
            isEditingLyrics: hasActiveEditorPane,
            editingFileURL: lyricsEditor.isEditing ? lyricsEditor.sourceURL : nil,
            previewSource: flow.previewSource
        )
        switch controlPlane.execute(.loadPreviewToCurrent(workspaceID: session.outputSourceID)) {
        case .rejected(.operationFailed(let message)):
            newFileWarning = message
            return
        case .rejected:
            return
        case .executed:
            if !wasEditorPreview {
                lyricsEditor.invalidatePreview()
                isEditorPreviewAreaCollapsed = true
            }
            flow.isCurrentCollapsed = false
            focusedDetailTarget = .currentThumbnails
        }
    }

    private var canLoadPreviewToCurrent: Bool {
        // Track admission transitions without depending on unpublished draft text.
        _ = lyricsEditor.previewAdmissionGeneration
        switch controlPlane.preflight(.loadPreviewToCurrent(workspaceID: session.outputSourceID)) {
        case nil, .operationFailed:
            return flow.canLoadPreview
        default:
            return false
        }
    }

    private var loadToCurrentHelp: String {
        _ = lyricsEditor.previewAdmissionGeneration
        if isPreviewLoading {
            return "Wait for Preview to finish loading."
        }
        if previewLoadError != nil {
            return "Resolve the Preview load error before loading to Current."
        }
        if lyricsEditor.isEditing && !lyricsEditor.isPreviewSynchronized {
            return lyricsEditor.hasLoadableDraft
                ? "Choose Preview Draft to update Preview before loading to Current."
                : "Add lyrics, then choose Preview Draft before loading to Current."
        }
        return "Load Preview into Current."
    }

    private func toggleSlidesFromUI() {
        let wasPresenting = session.isPresenting
        _ = controlPlane.execute(.toggleSlides(workspaceID: session.outputSourceID))
        if !wasPresenting && session.isPresenting {
            flow.isCurrentCollapsed = false
        }
    }

    private func updateLyricsProjectionSize() {
        let size = session.outputCoordinator.thumbnailGeometry(workspace: session.outputSourceID)
        deferSessionChange {
            lyricsProjectionSize = size
        }
    }

    private var canEditSelection: Bool {
        guard !isPreviewLoading, let url = previewLyricsSourceURL() else { return false }
        return !lyricsEditor.isEditing || editorSourceURL != url
    }

    private var canEditCurrentLyrics: Bool {
        guard let document = session.presentationDocument, !document.isEmpty,
              let currentLyricsSourceURL,
              document.sourceURLs.count <= 1 else { return false }
        return isLyricsFile(currentLyricsSourceURL)
    }



    private func buildPDFSlides(pageCount: Int, url: URL) -> [Slide] {
        PDFSlideCatalog.slides(url: url, pageCount: pageCount)
    }

    private func buildImageSlides(from url: URL) -> [Slide] {
        return [
            Slide(
                index: 1,
                lines: [],
                label: url.lastPathComponent,
                videoURL: nil,
                pdfURL: nil,
                pdfPageIndex: nil,
                imageURL: url,
                captureWindowID: nil
            )
        ]
    }

    private func buildVideoSlides(from url: URL) -> [Slide] {
        return [
            Slide(
                index: 1,
                lines: [],
                label: url.lastPathComponent,
                videoURL: url,
                pdfURL: nil,
                pdfPageIndex: nil,
                imageURL: nil,
                captureWindowID: nil
            )
        ]
    }

    private func buildWindowSlides(from window: ScreenCaptureManager.CapturedWindow) -> [Slide] {
        let trimmedTitle = window.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = trimmedTitle.isEmpty ? window.appName : trimmedTitle
        return [
            Slide(
                index: 1,
                lines: [],
                label: "Window: \(displayTitle)",
                videoURL: nil,
                pdfURL: nil,
                pdfPageIndex: nil,
                imageURL: nil,
                captureWindowID: window.windowID
            )
        ]
    }

    private func isLyricsFile(_ url: URL) -> Bool {
        LibraryFileKind(url: url).isEditableLyrics
    }

    private func importFilesToLibrary() {
        presentLibraryImport(source: .library)
    }

    private func importAudioToLibrary() {
        presentLibraryImport(source: .audio)
    }

    private func presentLibraryImport(source: LibraryImportPanelController.Source) {
        guard !isImporting else { return }
        guard let root = libraryRootURL else {
            newFileWarning = "Set a library root before importing files."
            return
        }
        guard let window = workspaceCommands.window else { return }
        importPanel.present(source: source, for: window, isCurrent: { workspaceCommands.window === window }) { urls in
            guard workspaceCommands.window === window,
                  libraryRootURL?.standardizedFileURL == root.standardizedFileURL else { return }
            startFileImport(urls, root: root, source: source)
        }
    }

    private func currentImportIntentSnapshot() -> ImportIntentSnapshot {
        ImportIntentSnapshot(
            previewToken: previewLoadToken,
            editorFingerprint: lyricsEditor.importFingerprint,
            workspaceSelection: workspaceSelection,
            previewSelection: flow.previewSelectionID,
            selectedAudio: selectedAudioURL,
            activeAudio: session.backgroundAudioURL,
            audioPlaybackState: session.backgroundAudioPlaybackState
        )
    }

    private func startFileImport(_ urls: [URL], root: URL, source: LibraryImportPanelController.Source) {
        guard !urls.isEmpty, !isImporting else { return }
        let requestID = UUID()
        let cancellation = LibraryImportCancellation()
        let activeImport = ActiveImport(
            id: requestID,
            cancellation: cancellation,
            baselineIntent: currentImportIntentSnapshot()
        )
        importState = .importing(activeImport)
        newFileWarning = nil
        Task {
            let result = await LibraryFileImportService.shared.importFiles(urls, into: root, cancellation: cancellation)
            guard case .importing(let active) = importState, active.id == requestID else { return }
            importState = .idle
            guard !active.cancellation.isCancelled,
                  libraryRootURL?.standardizedFileURL == root.standardizedFileURL else { return }
            if !result.importedURLs.isEmpty {
                libraryProjection.folderURL = root
                // The import service already publishes this completed mutation.
                if let snapshot = libraryInventory.snapshot(root: root) { applyLibraryInventory(snapshot) }
                loadPlaylists()
                // Copying can finish after the operator has selected or edited
                // something else. Keep the files and refresh, but preserve that
                // newer intent instead of opening a document or starting music.
                // Parked controls still own import results and inline feedback.
                // Follow-up selection can prompt to save or start audio, so it
                // additionally requires the requesting controls to remain active.
                let maySelectImport = workspaceCommands.isActive
                    && !active.intentSuperseded
                    && currentImportIntentSnapshot() == active.baselineIntent
                if maySelectImport {
                    switch source {
                    case .library:
                        if let first = result.importedURLs.first(where: { LibraryFileKind(url: $0).isPreviewLibraryItem }) {
                            libraryScrollRequest = LibraryScrollRequest(url: first)
                            handleSidebarSelectionRequest(
                                SidebarSelectionChange(primary: .library(first), libraryURLs: [first])
                            )
                        }
                    case .audio:
                        if let first = result.importedURLs.first(where: { LibraryFileKind(url: $0).isBackgroundAudioSource }) {
                            setSidebarSelectionWithoutLoading(nil)
                            selectBackgroundAudio(first)
                        }
                    }
                }
            }
            if let failureMessage = result.failureMessage { newFileWarning = failureMessage }
        }
    }

    private func cancelFileImport() {
        if case .importing(let active) = importState {
            active.cancellation.cancel()
            importState = .idle
        }
    }

    private func moveLibraryFileToTrash(_ url: URL) {
        guard let root = libraryRootURL, let window = workspaceCommands.window else { return }
        let isCurrent = {
            workspaceCommands.window === window
                && libraryRootURL?.standardizedFileURL == root.standardizedFileURL
                && markdownFiles.contains { $0.standardizedFileURL == url.standardizedFileURL }
        }
        guard isCurrent() else { return }
        newFileWarning = nil
        fileTrashController.present(url: url, under: root, for: window, workspace: workspaceCommands,
                                    knownFileURLs: Set(markdownFiles),
                                    isCurrent: isCurrent, reportError: { newFileWarning = $0 })
    }

    private func handleRemovedLibraryFile(_ candidate: LibraryFileActionService.Candidate,
                                          remainingPendingPreviewURLs: [URL]) {
        let shouldRestartPendingPreview = !remainingPendingPreviewURLs.isEmpty
        guard shouldRestartPendingPreview
                || libraryRootURL?.standardizedFileURL == candidate.rootURL.standardizedFileURL
                || markdownFiles.contains(where: candidate.matches) else { return }
        importState.supersedeIntent()
        if case .library(let url) = sidebarSelection, candidate.matches(url) {
            setSidebarSelectionWithoutLoading(nil)
        }
        if let selectedAudioURL, candidate.matches(selectedAudioURL) { self.selectedAudioURL = nil }
        // Current and active editors were checked before admission. The core
        // has already retired only this source's accepted/pending Preview.
        if shouldRestartPendingPreview {
            loadSelectedFiles(remainingPendingPreviewURLs)
        }
        refreshLibrary()
    }

    private func permitFileUse(_ url: URL?) -> Bool {
        guard let url, let problem = session.outputCoordinator.fileAdmissionProblem(for: url) else { return true }
        newFileWarning = problem
        return false
    }

    private func loadMarkdownFiles(from folder: URL) {
        libraryInventory.refresh(root: folder)
    }

    private func applyLibraryInventory(_ snapshot: LibraryInventoryStore.Snapshot) {
        guard libraryRootURL?.standardizedFileURL == snapshot.root else { return }
        let rootChanged = libraryProjection.displayedRootURL != snapshot.root
        if rootChanged { libraryProjection.appliedInventoryRevision = nil }
        _ = applyLibraryMetadata(snapshot.metadata, for: snapshot.root)
        libraryProjection.isLoading = snapshot.isLoading
        libraryProjection.loadFailure = snapshot.failure
        librarySearch.setIndexing(snapshot.isLoading)
        if !snapshot.isLoading, libraryProjection.appliedInventoryRevision != snapshot.revision {
            libraryProjection.appliedInventoryRevision = snapshot.revision
            // Content/title edits can retain identical URLs. Refresh each private
            // query against the newly committed index without resetting it.
            librarySearch.refreshSearch(currentSelectedURL: currentSelectedURL)
        }
    }

    @discardableResult
    private func applyLibraryMetadata(
        _ metadata: [LibraryTextSearchIndex.FileMetadata],
        for root: URL
    ) -> [URL] {
        libraryProjection.displayedRootURL = root.standardizedFileURL
        let state = LibrarySidebarState.make(from: metadata)
        let listsUnchanged = state.listsMatch(
            markdownFiles: libraryProjection.markdownFiles,
            previewLibraryFiles: libraryProjection.previewLibraryFiles,
            backgroundAudioLibraryFiles: libraryProjection.backgroundAudioLibraryFiles
        )
        let titlesUnchanged = state.titlesMatch(libraryProjection.fileDisplayNames)

        if !listsUnchanged {
            libraryProjection.markdownFiles = state.markdownFiles
            libraryProjection.previewLibraryFiles = state.previewLibraryFiles
            libraryProjection.backgroundAudioLibraryFiles = state.backgroundAudioLibraryFiles
            libraryProjection.backgroundAudioLibraryURLSet = state.backgroundAudioURLs
        }
        librarySearch.setScopeFiles(state.previewLibraryFiles)
        if !titlesUnchanged {
            libraryProjection.fileDisplayNames.merge(state.displayNames) { _, new in new }
        }
        if !listsUnchanged || !titlesUnchanged {
            libraryProjection.revision &+= 1
            playlistStore.refreshResolvedSidebarItems(titleForURL: displayName(for:))
        }
        reconcileLibrarySelection()
        return state.previewLibraryFiles
    }


    private func loadSelectedFile(url: URL) {
        loadSelectedFiles([url])
    }

    private func loadSelectedFiles(_ urls: [URL], preSkippedTitles: [String] = []) {
        let ordered = urls.map(\.standardizedFileURL)
        guard !ordered.isEmpty else {
            lyricsEditor.endEditing()
            if preSkippedTitles.isEmpty {
                clearPreviewDocument()
            } else if preSkippedTitles.count == 1 {
                flow.showUnavailablePreview("Couldn’t load \(preSkippedTitles[0]).")
            } else {
                flow.showUnavailablePreview("Couldn’t load \(preSkippedTitles.count) selected items.")
            }
            return
        }
        guard ordered.allSatisfy({ permitFileUse($0) }) else { return }
        let source = PreviewSource.files(ordered)
        let token = beginPreviewLoad(to: source)
        newFileWarning = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let composed = PresentationDocumentComposer.compose(urls: ordered)
            DispatchQueue.main.async {
                guard completePreviewLoad(token: token, source: source) else { return }
                var skipped = preSkippedTitles
                skipped.append(contentsOf: composed.skippedTitles)
                if composed.document.isEmpty {
                    lyricsEditor.endEditing()
                    let message: String
                    if skipped.count == 1 {
                        message = "Couldn’t load \(skipped[0])."
                    } else if skipped.isEmpty {
                        message = "Couldn’t load the selected items."
                    } else {
                        message = "Couldn’t load \(skipped.count) selected items."
                    }
                    flow.showUnavailablePreview(message)
                    return
                }
                let notice: String?
                if skipped.isEmpty {
                    notice = nil
                } else if skipped.count == 1 {
                    notice = "Couldn’t load \(skipped[0])."
                } else {
                    notice = "Couldn’t load \(skipped.count) selected items."
                }
                applyPreviewDocumentLoad(
                    composed.document,
                    notice: notice,
                    soleLyricsURL: composed.soleLyricsURL
                )
            }
        }
    }

    private func applyPreviewDocumentLoad(
        _ document: PresentationDocument,
        notice: String? = nil,
        soleLyricsURL: URL? = nil
    ) {
        lyricsEditor.endEditing()
        if !document.isEmpty {
            isEditorPreviewAreaCollapsed = false
        }
        if let soleLyricsURL {
            // Partial multi-select that resolved to one lyrics file stays editable.
            flow.setPreviewSource(.file(soleLyricsURL))
        }
        flow.setPreviewDocument(document)
        flow.setPreviewLoadNotice(notice)
    }

    private func applyPreviewMediaLoad(slides: [Slide]) {
        applyPreviewDocumentLoad(.slides(slides))
    }

    private func setPreviewSlides(_ slides: [Slide], preferredSelection: Slide.ID? = nil) {
        setPreviewSlides(slides, preferredSelection: preferredSelection, preferredSelectionIndex: nil)
    }

    private func setPreviewSlides(
        _ slides: [Slide],
        preferredSelection: Slide.ID? = nil,
        preferredSelectionIndex: Int?
    ) {
        if !slides.isEmpty {
            isEditorPreviewAreaCollapsed = false
        }
        flow.setPreviewSlides(
            slides,
            preferredSelection: preferredSelection,
            preferredSelectionIndex: preferredSelectionIndex
        )
    }

    private var libraryRootURL: URL? {
        if let securityScopedRoot {
            return securityScopedRoot
        }
        if libraryRootPath.isEmpty {
            return nil
        }
        return URL(fileURLWithPath: libraryRootPath)
    }

    private func refreshLibraryRootAccess() {
        fileTrashController.cancel()
        cancelFileImport()
        importPanel.cancel()
        if libraryRootPath.isEmpty {
            let defaultRoot = URL(fileURLWithPath: NSString(string: "~/Documents/eucaly").expandingTildeInPath)
            libraryRootPath = defaultRoot.path
        }

        if let result = SecurityScopedBookmarks.resolve(libraryRootBookmark) {
            if let updated = result.updatedBookmark {
                libraryRootBookmark = updated
            }
            updateLibraryRootAccess(result.url)
        } else {
            updateLibraryRootAccess(nil)
        }

        if let root = libraryRootURL {
            configureLibraryRoot(root)
        }
    }

    private func updateLibraryRootAccess(_ url: URL?) {
        guard libraryProjection.updateRootAccess(url) else { return }
        fileTrashController.cancel()
    }

    private func releaseSecurityScopedAccess() {
        libraryProjection.releaseRootAccess()
    }

    private func selectBackgroundAudio(_ url: URL) {
        guard permitFileUse(url) else { return }
        importState.supersedeIntent()
        session.selectBackgroundAudio(url)
    }

    @discardableResult
    private func clearBackgroundAudio() -> Bool {
        importState.supersedeIntent()
        return session.clearBackgroundAudio()
    }

    private func applyBackgroundAudioVolume(_ value: Double) {
        let clamped = min(max(value, 0.0), 1.0)
        deferSessionChange {
            if !session.setBackgroundAudioVolume(clamped) {
                backgroundAudioVolumeDraft = session.backgroundAudioVolume
            }
        }
    }

    private func configureLibraryRoot(_ root: URL) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: root.path) {
            try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        }
        ensurePlaylistDirectory(in: root)
        playlistStore.load(fromRoot: root)
        libraryProjection.folderURL = root
        libraryInventory.ensureLoaded(root: root)
        if let snapshot = libraryInventory.snapshot(root: root) { applyLibraryInventory(snapshot) }
        // Load does not publish labels; refresh once after inventory titles are warm.
        refreshPlaylistSidebarTitles()
        reconcilePlaylistSelection()
    }

    private func ensurePlaylistDirectory(in root: URL) {
        let fm = FileManager.default
        let url = root.appendingPathComponent(playlistDirectoryName, isDirectory: true)
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    private func displayName(for url: URL) -> String {
        let standardizedURL = url.standardizedFileURL
        if let name = libraryProjection.fileDisplayNames[standardizedURL], !name.isEmpty { return name }
        return standardizedURL.lastPathComponent
    }

    @MainActor
    private func presentLibrarySearch() {
        let presenter = workspaceCommands.librarySearchPresenter
        if presenter.isPresented {
            presenter.focusExistingSearch()
            return
        }
        guard let window = workspaceCommands.window, window.attachedSheet == nil else { return }
        librarySearch.refreshSearch(currentSelectedURL: currentSelectedURL)
        librarySearch.syncSelection(currentSelectedURL: currentSelectedURL, preferFirstResult: true)
        presenter.present(in: window, model: librarySearch,
            currentSelectedURL: { currentSelectedURL },
            onRunAction: runLibrarySearchAction,
            onOpenResult: previewLibrarySearchResult,
            onAddResultToPlaylist: addLibrarySearchResultToPlaylist)
    }

    @MainActor
    private func previewLibrarySearchResult(_ url: URL) {
        if let root = libraryRootURL, libraryProjection.folderURL?.standardizedFileURL != root.standardizedFileURL {
            libraryProjection.folderURL = root
            loadMarkdownFiles(from: root)
        }

        handleSidebarSelectionRequest(
            SidebarSelectionChange(primary: .library(url), libraryURLs: [url])
        )
        libraryScrollRequest = LibraryScrollRequest(url: url)
    }

    @MainActor
    private func addLibrarySearchResultToPlaylist(_ url: URL) -> LibrarySearchPlaylistAddResult {
        guard libraryRootURL != nil else {
            return .failed("Set a library root before adding to playlists.")
        }

        guard commitPlaylistAdd(url, after: selectedPlaylistEntryID) != nil else {
            return .failed(playlistStore.lastError ?? "Could not add this file to Playlist.")
        }

        // The store already publishes the committed order. A second disk read
        // must not turn a successful add into an apparent failure and retry.
        reconcilePlaylistSelection()
        return .added
    }

    @MainActor
    private func runLibrarySearchAction(_ action: LibraryCommandPaletteAction) {
        switch action {
        case .newLyrics:
            requestEditorExit(.newLyrics)
        case .refreshLibrary:
            refreshLibrary()
        }
    }

    private func refreshPlaylistSidebarTitles(including urls: [URL] = []) {
        LibraryFileDisplayNames.ensureMissing(
            urls: urls + playlistStore.resolvedURLs,
            in: &libraryProjection.fileDisplayNames,
            using: libraryFileScanner
        )
        playlistStore.refreshResolvedSidebarItems(titleForURL: displayName(for:))
    }

    @discardableResult
    private func commitPlaylistAdd(_ url: URL, after anchorID: UUID?) -> UUID? {
        LibraryFileDisplayNames.ensureMissing(
            urls: [url], in: &libraryProjection.fileDisplayNames, using: libraryFileScanner)
        return playlistStore.add(url: url, after: anchorID, titleForURL: displayName(for:))
    }

    private func loadPlaylists() {
        let loaded = playlistStore.load(fromRoot: libraryRootURL)
        reconcilePlaylistSelection()
        guard loaded else {
            newFileWarning = playlistStore.lastError
            return
        }
        refreshPlaylistSidebarTitles()
    }

    private func reconcilePlaylistSelection() {
        let next = workspaceSelection.reconciledPlaylist(orderedAvailableIDs: playlistStore.entries.map(\.id))
        if workspaceSelection != next {
            workspaceSelection = next
        }
    }

    private func reconcileLibrarySelection() {
        let available = Set(previewLibraryFiles.map(\.standardizedFileURL))
        let next = workspaceSelection.reconciledLibrary(availableURLs: available)
        if workspaceSelection != next {
            workspaceSelection = next
        }
    }

    private func addLibraryItemToPlaylist(_ source: URL) {
        guard libraryRootURL != nil else {
            newFileWarning = "Set a library root before adding to playlists."
            return
        }

        if commitPlaylistAdd(source, after: selectedPlaylistEntryID) != nil {
            newFileWarning = nil
            reconcilePlaylistSelection()
            return
        }

        newFileWarning = playlistStore.lastError
    }

    private func removeSelectedFromPlaylist() {
        reconcilePlaylistSelection()
        guard !selectedPlaylistEntryIDs.isEmpty else { return }
        guard playlistStore.remove(
            ids: Set(selectedPlaylistEntryIDs), titleForURL: displayName(for:)
        ) else {
            newFileWarning = playlistStore.lastError
            return
        }
        newFileWarning = nil
        reconcilePlaylistSelection()
    }

    private func removePlaylistItem(_ id: UUID) {
        reconcilePlaylistSelection()
        guard playlistStore.entries.contains(where: { $0.id == id }) else { return }
        guard playlistStore.remove(ids: [id], titleForURL: displayName(for:)) else {
            newFileWarning = playlistStore.lastError
            return
        }
        newFileWarning = nil
        reconcilePlaylistSelection()
    }

    private func moveSelectedPlaylistEntriesUp() {
        reconcilePlaylistSelection()
        let availability = PlaylistMoveAvailability(
            selectedIDs: Set(selectedPlaylistEntryIDs), orderedIDs: playlistStore.entries.map(\.id))
        guard availability.canMoveUp else { return }
        guard playlistStore.moveUp(
            ids: Set(selectedPlaylistEntryIDs), titleForURL: displayName(for:)
        ) else {
            newFileWarning = playlistStore.lastError
            return
        }
        newFileWarning = nil
        reconcilePlaylistSelection()
        refreshPlaylistMultiPreviewIfNeeded()
    }

    private func moveSelectedPlaylistEntriesDown() {
        reconcilePlaylistSelection()
        let availability = PlaylistMoveAvailability(
            selectedIDs: Set(selectedPlaylistEntryIDs), orderedIDs: playlistStore.entries.map(\.id))
        guard availability.canMoveDown else { return }
        guard playlistStore.moveDown(
            ids: Set(selectedPlaylistEntryIDs), titleForURL: displayName(for:)
        ) else {
            newFileWarning = playlistStore.lastError
            return
        }
        newFileWarning = nil
        reconcilePlaylistSelection()
        refreshPlaylistMultiPreviewIfNeeded()
    }

    /// Keep Preview deck order aligned with playlist store order after moves.
    private func refreshPlaylistMultiPreviewIfNeeded() {
        guard case .playlist(let primary) = sidebarSelection else { return }
        guard selectedPlaylistEntryIDs.count > 1 else { return }
        // After a store reorder, keep the operator's click order rather than
        // rewriting Preview to playlist-store order.
        guard !selectedPlaylistEntryIDs.isEmpty else { return }
        applySidebarSelectionChange(
            SidebarSelectionChange(primary: .playlist(primary), playlistEntryIDs: selectedPlaylistEntryIDs)
        )
    }

    private func refreshLibrary() {
        if let root = libraryRootURL {
            ensurePlaylistDirectory(in: root)
            libraryProjection.folderURL = root
            loadMarkdownFiles(
                from: root
            )
            loadPlaylists()
            return
        }
        libraryProjection.isLoading = false
        libraryProjection.loadFailure = nil
        loadPlaylists()
    }

    private func toggleBackgroundAudioPlayback() {
        importState.supersedeIntent()
        deferSessionChange {
            if session.isBackgroundAudioPlaying {
                session.pauseBackgroundAudio()
            } else {
                session.playBackgroundAudio()
            }
        }
    }

    private func stopBackgroundAudioPlayback() {
        importState.supersedeIntent()
        deferSessionChange {
            session.stopBackgroundAudioPlayback()
        }
    }

    private func seekBackgroundAudio(to time: Double) {
        importState.supersedeIntent()
        deferSessionChange {
            session.seekBackgroundAudio(to: time)
        }
    }

    private func handleBackgroundAudioVolumeDraftChange(_ newValue: Double) {
        let token = UUID()
        backgroundAudioVolumeDebounceToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            guard backgroundAudioVolumeDebounceToken == token else { return }
            applyBackgroundAudioVolume(newValue)
        }
    }

    @discardableResult
    private func handleSidebarSelectionRequest(_ change: SidebarSelectionChange) -> Bool {
        guard permitSidebarSelection(change) else { return false }
        // An explicit same-file selection also supersedes import auto-opening.
        importState.supersedeIntent()
        let request = SidebarSelectionRequest(change: change)
        let selection = change.primary

        if change.admitsWithoutRecomposingPreview(against: workspaceSelection) {
            return true
        }

        guard selection != nil else {
            guard !lyricsEditor.isEditing else { return false }
            setSidebarSelectionWithoutLoading(nil)
            return true
        }

        if lyricsEditor.isEditing {
            return requestEditorExit(.sidebarSelection(request))
        }

        commitSidebarSelection(request)
        return true
    }

    private func commitSidebarSelection(_ request: SidebarSelectionRequest) {
        guard permitSidebarSelection(request.change) else { return }
        applySidebarSelectionState(request.change)
        guard request.change.primary != nil else { return }
        applySidebarSelectionChange(request.change)
    }

    private func applySidebarSelectionState(_ change: SidebarSelectionChange) {
        workspaceSelection = .from(change)
    }

    private func permitSidebarSelection(_ change: SidebarSelectionChange) -> Bool {
        switch change.primary {
        case .library:
            let urls = change.libraryURLs.isEmpty
                ? change.primary.flatMap { if case .library(let url) = $0 { return [url] }; return nil } ?? []
                : change.libraryURLs
            return urls.allSatisfy { permitFileUse($0) }
        case .playlist:
            let ids = change.playlistEntryIDs.isEmpty
                ? change.primary.flatMap { if case .playlist(let id) = $0 { return [id] }; return nil } ?? []
                : change.playlistEntryIDs
            return ids.allSatisfy { permitFileUse(playlistStore.resolvedURL(for: $0)) }
        default:
            return true
        }
    }

    private func applySidebarSelectionChange(_ change: SidebarSelectionChange) {
        switch change.primary {
        case .library:
            let urls = change.libraryURLs.isEmpty
                ? change.primary.flatMap { if case .library(let url) = $0 { return [url] }; return nil } ?? []
                : change.libraryURLs
            loadSelectedFiles(urls)
        case .playlist:
            let ids = change.playlistEntryIDs.isEmpty
                ? change.primary.flatMap { if case .playlist(let id) = $0 { return [id] }; return nil } ?? []
                : change.playlistEntryIDs
            let hadWindowPreview = flow.previewContainsCaptureWindow()
            let resolved = flow.resolvedPlaylistURLs(ids, from: playlistStore)
            if resolved.urls.isEmpty {
                lyricsEditor.invalidatePreview()
                if resolved.skippedTitles.count == 1 {
                    flow.showUnavailablePreview(
                        "Couldn’t load \(resolved.skippedTitles[0]). The file is missing or unavailable."
                    )
                } else if resolved.skippedTitles.isEmpty {
                    flow.showUnavailablePreview("Couldn’t load the selected Playlist items.")
                } else {
                    flow.showUnavailablePreview(
                        "Couldn’t load \(resolved.skippedTitles.count) selected Playlist items."
                    )
                }
                if hadWindowPreview { releaseWindowCaptureSelectionIfUnused() }
                return
            }
            loadSelectedFiles(resolved.urls, preSkippedTitles: resolved.skippedTitles)
        case .window(let windowID):
            loadWindowPreview(for: windowID)
        case .none:
            break
        }
    }

    private var currentSelectedURL: URL? {
        switch sidebarSelection {
        case .library(let url):
            return url
        case .playlist(let id):
            return playlistStore.resolvedURL(for: id)
        default:
            return nil
        }
    }

    private var selectedPlaylistEntryID: UUID? {
        workspaceSelection.primaryPlaylistEntryID
    }

    private func saveEditorDraft() -> Bool {
        guard lyricsEditor.isEditing else { return false }
        guard permitFileUse(editorSourceURL) else { return false }
        guard lyricsEditor.hasLoadableDraft else {
            newFileWarning = "Add some content before saving lyrics."
            return false
        }
        guard lyricsEditorFocusController.committedLyrics() == lyricsEditor.draft else {
            newFileWarning = "Finish composing the current text before saving lyrics."
            return false
        }
        if editorSourceURL != nil, !lyricsEditor.isDirty {
            return true
        }
        if editorSourceURL == nil {
            return createNewFile()
        }
        return saveCurrentFile()
    }

    private func createNewFile() -> Bool {
        guard !isCurrentSelectionMediaFile else { return false }
        let baseDir = libraryRootURL ?? URL(fileURLWithPath: NSString(string: "~/Documents/eucaly").expandingTildeInPath)
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)

        if lyricsEditor.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            newFileWarning = "Add some content before creating a new file."
            return false
        }
        newFileWarning = nil

        let panel = NSSavePanel()
        panel.directoryURL = baseDir
        panel.nameFieldStringValue = LyricsFileNaming.suggestedFileName(from: lyricsEditor.draft) + ".txt"
        panel.allowedContentTypes = [UTType.plainText]
        panel.allowsOtherFileTypes = false
        let saveDelegate = NewLyricsSavePanelDelegate(libraryRootURL: libraryRootURL)
        panel.delegate = saveDelegate

        let response = withExtendedLifetime(saveDelegate) { panel.runModal() }
        guard response == .OK, let url = panel.url else { return false }

        do {
            // The selected URL is also the native panel's overwrite-confirmed target.
            let fileURL = try NewLyricsSavePolicy.validatedDestination(url, libraryRootURL: libraryRootURL)
            guard permitFileUse(fileURL) else { return false }
            let parentDir = fileURL.deletingLastPathComponent()
            let rootURL = libraryRootURL
            let rootAccess = rootURL.map { SecurityScopedAccess(url: $0) }
            let parentAccess = SecurityScopedAccess(url: parentDir)
            defer {
                parentAccess.release()
                rootAccess?.release()
            }

            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            try lyricsEditor.draft.write(to: fileURL, atomically: true, encoding: .utf8)
            if let rootURL { libraryInventory.refresh(root: rootURL) }
            lyricsEditor.markSaved(to: fileURL)
            if let root = libraryRootURL {
                libraryRootPath = root.path
                libraryProjection.folderURL = root
            }
            loadPlaylists()
            setSidebarSelectionWithoutLoading(.library(fileURL))
            libraryScrollRequest = LibraryScrollRequest(url: fileURL)
            _ = syncEditorDraftToPreview()
            return true
        } catch {
            newFileWarning = "Could not save file: \(error.localizedDescription)"
            return false
        }
    }

    private func cleanUpEditorDraft() {
        guard hasActiveEditorPane, let window = workspaceCommands.window,
              window.isVisible, window.attachedSheet == nil else { return }
        guard let source = lyricsEditorFocusController.committedLyrics(), source == lyricsEditor.draft else {
            newFileWarning = "Finish composing the current text before cleaning up lyrics."
            return
        }
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let documentID = lyricsEditor.documentID
        let sourceURL = editorSourceURL
        lyricsCleanupController.present(source: source, documentID: documentID, sourceFileName: sourceURL?.lastPathComponent, for: window,
            isCurrent: { [weak window] in
                hasActiveEditorPane && lyricsEditor.documentID == documentID && lyricsEditor.draft == source
                    && editorSourceURL == sourceURL
                    && window?.isVisible == true && workspaceCommands.window === window
            }, apply: { proposed in
                guard hasActiveEditorPane, lyricsEditor.documentID == documentID, lyricsEditor.draft == source,
                      editorSourceURL == sourceURL else {
                    return false
                }
                return lyricsEditorFocusController.applyLyricsCleanup(proposed, replacing: source)
            })
    }

    private func formatEditorDraft() {
        guard hasActiveEditorPane else { return }
        do {
            if try LyricsEditorDraftActions.normalizeFormatting(editor: lyricsEditor, focus: lyricsEditorFocusController) {
                newFileWarning = nil
            }
        } catch {
            newFileWarning = error.localizedDescription
        }
    }

    private func saveCurrentFile() -> Bool {
        guard !isCurrentSelectionMediaFile, let url = editorSourceURL else { return false }
        guard permitFileUse(url) else { return false }
        let documentID = lyricsEditor.documentID
        let draft = lyricsEditor.draft
        let baseline = lyricsEditor.savedText
        let controlsWindow = workspaceCommands.window
        let isStillCurrent = {
            controlsWindow != nil && workspaceCommands.window === controlsWindow
                && lyricsEditor.isEditing && lyricsEditor.documentID == documentID
                && lyricsEditor.sourceURL == url && lyricsEditor.draft == draft && lyricsEditor.savedText == baseline
                && session.outputCoordinator.fileAdmissionProblem(for: url) == nil
        }
        do {
            guard try LyricsFileSave.save(draft, replacing: baseline, at: url, isStillCurrent: isStillCurrent,
                                         confirmOverwrite: { confirmLyricsOverwrite(url) }) else { return false }
            if let root = libraryRootURL { libraryInventory.refresh(root: root) }
            guard isStillCurrent() else { return false }
            lyricsEditor.markSaved(to: url)
            if libraryRootURL == nil {
                refreshPlaylistSidebarTitles(including: [url])
            }
            newFileWarning = nil
            _ = syncEditorDraftToPreview()
            return true
        } catch {
            newFileWarning = "Could not save file: \(error.localizedDescription)"
            return false
        }
    }

    private func confirmLyricsOverwrite(_ url: URL) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Overwrite changes to \(url.lastPathComponent)?"
        alert.informativeText = "This file has changed since you opened it. Overwrite replaces those saved changes with your draft."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Overwrite")
        return alert.runModal() == .alertSecondButtonReturn
    }

    @discardableResult
    private func syncEditorDraftToPreview() -> Bool {
        guard hasActiveEditorPane else { return false }
        do {
            guard try LyricsEditorDraftActions.updatePreview(
                editor: lyricsEditor, focus: lyricsEditorFocusController, flow: flow
            ) else { return false }
            isEditorPreviewAreaCollapsed = false
            newFileWarning = nil
            return true
        } catch {
            newFileWarning = error.localizedDescription
            return false
        }
    }

    private func restoreSavedEditorPreview() {
        guard let sourceURL = lyricsEditor.sourceURL else {
            clearPreviewDocument()
            return
        }

        let document = LyricsParser.parseDocument(
            lyricsEditor.savedText,
            fileName: sourceURL.lastPathComponent
        )
        setPreviewSource(.file(sourceURL))
        setPreviewSlides(document.slides)
    }

    private func pickWindowForPreview() {
        guard isWindowCaptureSupported else { return }
        screenCaptureManager.presentWindowPicker(workspaceID: session.outputSourceID,
            replacementProblem: { [weak coordinator = session.outputCoordinator] in
                coordinator?.windowCaptureReplacementProblem()
            })
    }

    private func clearSelectedWindowFromSidebar() {
        let windowID: CGWindowID?
        if case .window(let selectedWindowID) = sidebarSelection {
            windowID = selectedWindowID
        } else {
            windowID = captureWindows.first?.windowID
        }
        guard let windowID else { return }
        if flow.previewContainsCaptureWindow(windowID) {
            clearPreviewDocument()
        }
        if (0..<session.slideCount).contains(where: { session.slide(at: $0)?.captureWindowID == windowID }) {
            clearCurrentDocument()
        }
        releaseWindowCaptureSelectionIfUnused()
        if case .window(let selectedID) = sidebarSelection, selectedID == windowID {
            setSidebarSelectionWithoutLoading(nil)
        }
    }

    private func setSidebarSelectionWithoutLoading(_ selection: SidebarSelection?) {
        workspaceSelection = .single(selection)
    }

    private func loadWindowPreview(for windowID: CGWindowID) {
        setPreviewSource(.window(windowID))
        workspaceSelection = .window(windowID)
        lyricsEditor.endEditing()

        guard isWindowCaptureSupported else {
            clearPreviewDocument()
            return
        }
        guard let window = captureWindows.first(where: { $0.windowID == windowID }) else {
            clearPreviewDocument()
            return
        }
        applyPreviewDocumentLoad(PresentationDocumentComposer.composeWindow(window))
    }

    @discardableResult
    private func beginPreviewLoad(to source: PreviewSource) -> UUID {
        flow.beginPreviewLoad(to: source)
    }

    @discardableResult
    private func completePreviewLoad(token: UUID, source: PreviewSource) -> Bool {
        if !source.fileURLs.allSatisfy({ permitFileUse($0) }) {
            if flow.previewLoadToken == token { flow.cancelPreviewLoad() }
            return false
        }
        return flow.completePreviewLoad(token: token, source: source)
    }

    private func failPreviewLoad(token: UUID, source: PreviewSource) {
        let clearedWindowFromPreview = flow.previewContainsCaptureWindow()
        guard flow.failPreviewLoad(token: token, source: source) else { return }
        if clearedWindowFromPreview {
            releaseWindowCaptureSelectionIfUnused()
        }
    }

    private func setPreviewSource(_ source: PreviewSource) {
        flow.setPreviewSource(source)
    }

    private func cancelPreviewLoad() {
        flow.cancelPreviewLoad()
    }

    private var isPreviewLoading: Bool {
        flow.isPreviewLoading
    }

    private var editorSourceURL: URL? {
        lyricsEditor.sourceURL
    }

    private func beginLyricsEditing() {
        importState.supersedeIntent()
        guard canEditSelection, let url = previewLyricsSourceURL() else { return }
        if lyricsEditor.isEditing {
            requestEditorExit(.editLyrics(url))
        } else {
            startLyricsEditing(url: url)
        }
    }

    private func startLyricsEditing(url: URL) {
        guard permitFileUse(url) else { return }
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else {
            newFileWarning = "Could not open lyrics for editing."
            return
        }

        lyricsEditor.beginEditing(text: contents, sourceURL: url)
        isEditorPreviewAreaCollapsed = false
        newFileWarning = lyricsEditor.isDirty
            ? "Characters and line endings were normalized in the draft. Review these pending changes before saving; the saved file has not changed."
            : nil
    }

    private func beginCurrentLyricsEditing() {
        importState.supersedeIntent()
        guard canEditCurrentLyrics, let url = currentLyricsSourceURL else { return }
        if lyricsEditor.isEditing {
            requestEditorExit(.editCurrentLyrics(url))
        } else {
            startCurrentLyricsEditing(url: url)
        }
    }

    private func startCurrentLyricsEditing(url: URL) {
        guard permitFileUse(url) else { return }
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else {
            newFileWarning = "Could not open lyrics for editing."
            return
        }

        let doc = LyricsParser.parseDocument(contents, fileName: url.lastPathComponent)
        setPreviewSource(.file(url))
        setSidebarSelectionWithoutLoading(.library(url))
        lyricsEditor.beginEditing(text: contents, sourceURL: url)
        isEditorPreviewAreaCollapsed = false
        newFileWarning = lyricsEditor.isDirty
            ? "Characters and line endings were normalized in the draft. Review these pending changes before saving; the saved file has not changed."
            : nil
        setPreviewSlides(doc.slides)
    }

    private func previewLyricsSourceURL() -> URL? {
        flow.previewEditableLyricsURL()
    }

}
