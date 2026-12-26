import Combine
import Foundation

// MARK: - Discrete Remote-Control Snapshots (Codable, Sendable, Zero 4 Hz Flood)

nonisolated enum WorkspaceProgramPhaseSnapshot: Codable, Equatable, Sendable {
    enum PresentationState: Codable, Equatable, Sendable {
        case live
        case hidden
        case cleared(slidesVisible: Bool)
    }

    case stopped
    case standby
    case backgroundOnly
    case presenting(PresentationState)

    init(_ phase: WorkspaceProgramPhase) {
        switch phase {
        case .stopped: self = .stopped
        case .standby: self = .standby
        case .backgroundOnly: self = .backgroundOnly
        case .presenting(.live): self = .presenting(.live)
        case .presenting(.hidden): self = .presenting(.hidden)
        case .presenting(.cleared(let slidesVisible)):
            self = .presenting(.cleared(slidesVisible: slidesVisible))
        }
    }
}

nonisolated struct ControlPlaneSnapshot: Codable, Equatable, Sendable {
    let workspaces: [WorkspaceStatusSnapshot]
    let isInRecoveryMode: Bool
    let recoveryNotice: String?
    let globalBackgroundAudioDestinationID: UUID?
    let isAnyOutputRunning: Bool
}

nonisolated struct WorkspaceStatusSnapshot: Codable, Equatable, Identifiable, Sendable {
    struct CurrentDeck: Codable, Equatable, Sendable {
        let isPrepared: Bool
        let slideCount: Int
        let currentSlideIndex: Int?
        let currentSlideTitle: String?
        let currentSlideMediaKind: Slide.MediaKind?
        let isPresenting: Bool
        let areSlidesVisible: Bool
        let matchesAcceptedProgram: Bool
    }

    struct Preview: Codable, Equatable, Sendable {
        let slideCount: Int
        let selectedSlideIndex: Int?
        let isLoading: Bool
        let canLoadToCurrent: Bool
        let error: String?
        let notice: String?
    }

    struct Video: Codable, Equatable, Sendable {
        enum PlaybackState: Codable, Equatable, Sendable {
            case stopped
            case waiting
            case playing
            case paused
            case ended
            case failed(String)

            init(_ state: VideoPlaybackState) {
                switch state {
                case .stopped: self = .stopped
                case .waiting: self = .waiting
                case .playing: self = .playing
                case .paused: self = .paused
                case .ended: self = .ended
                case .failed(let message): self = .failed(message)
                }
            }
        }

        let isActive: Bool
        let state: PlaybackState
        let isPaused: Bool
        let isMuted: Bool
        let isLooping: Bool
        let isFill: Bool
        let actionTitle: String
    }

    struct BackgroundVisual: Codable, Equatable, Sendable {
        let hasAvailableVisual: Bool
        let isVisible: Bool
    }

    struct BackgroundAudio: Codable, Equatable, Sendable {
        enum PlaybackState: String, Codable, Equatable, Sendable {
            case stopped
            case paused
            case playing
        }

        let hasSource: Bool
        let sourceName: String?
        let state: PlaybackState
        let isLooping: Bool
        let volume: Double
    }

    struct OutputDestination: Codable, Equatable, Identifiable, Sendable {
        enum Kind: String, Codable, Equatable, Sendable {
            case native
            case ndi
            case omt
        }

        let id: UUID
        let name: String
        let kind: Kind
        let profileID: UUID
        let profileKind: OutputProfile.Kind?
        let enabled: Bool
        let isOpen: Bool
        let readiness: OutputReadiness
        let monitorName: String?
        let networkSourceName: String?
    }

    struct PlaylistItem: Codable, Equatable, Identifiable, Sendable {
        var id: UUID { entryID }
        let entryID: UUID
        let title: String
        let isAvailable: Bool
    }

    struct Playlist: Codable, Equatable, Sendable {
        let items: [PlaylistItem]
        /// The *committed* playlist cue driving Preview/Sidebar selection.
        ///
        /// When staged remotely via `WorkspaceCommand.previewPlaylistEntry`,
        /// this value stays unchanged while `preview.isLoading == true` and
        /// updates atomically once composition finishes (or synchronously for
        /// missing or scope-blocked files). Remote clients should observe
        /// `preview.isLoading` to show an in-flight cue state.
        let cuedEntryID: UUID?
    }

    var id: UUID { workspaceID }
    let workspaceID: UUID
    let name: String
    let badge: String
    let programPhase: WorkspaceProgramPhaseSnapshot
    let tabStatus: String
    let monitorAudioLocally: Bool
    let currentDeck: CurrentDeck
    let preview: Preview
    let playlist: Playlist
    let video: Video
    let backgroundVisual: BackgroundVisual
    let backgroundAudio: BackgroundAudio
    let outputs: [OutputDestination]
    let issue: String?
}

/// Opt-in integer-second progress snapshot (never bundled into discrete tally snapshots).
nonisolated struct WorkspacePlaybackProgress: Codable, Equatable, Sendable {
    let workspaceID: UUID
    let videoCurrentSeconds: Int
    let videoDurationSeconds: Int
    let backgroundAudioCurrentSeconds: Int
    let backgroundAudioDurationSeconds: Int
}

/// Optional controls-window state supplied by the host UI layer so
/// `WorkspaceControlPlane` enforces Preview Option A without depending on AppKit windows.
nonisolated struct WorkspaceControlsPreviewState: Equatable, Sendable {
    enum EditorState: Equatable, Sendable {
        case inactive
        case clean(sourceURL: URL?, isPreviewSource: Bool, isPreviewSynced: Bool)
        case dirty(sourceURL: URL?, isPreviewSource: Bool, isPreviewSynced: Bool)

        var sourceURL: URL? {
            switch self {
            case .inactive: nil
            case .clean(let url, _, _), .dirty(let url, _, _): url
            }
        }

        var isPreviewSource: Bool {
            switch self {
            case .inactive: false
            case .clean(_, let isSource, _), .dirty(_, let isSource, _): isSource
            }
        }

        var isPreviewSynced: Bool {
            switch self {
            case .inactive: true
            case .clean(_, _, let isSynced), .dirty(_, _, let isSynced): isSynced
            }
        }

        var isDirty: Bool {
            if case .dirty = self { return true }
            return false
        }
    }

    enum ResourceScope: Equatable, Sendable {
        case none
        case active(rootURL: URL?)

        var hasAccess: Bool {
            if case .active = self { return true }
            return false
        }

        var rootURL: URL? {
            if case .active(let rootURL) = self { return rootURL }
            return nil
        }
    }

    enum Lifecycle: Equatable, Sendable {
        case closed
        case open(editor: EditorState, resourceScope: ResourceScope)
    }

    let lifecycle: Lifecycle

    var isControlsOpen: Bool {
        if case .open = lifecycle { return true }
        return false
    }

    var isEditorPreviewSource: Bool {
        if case .open(let editor, _) = lifecycle { return editor.isPreviewSource }
        return false
    }

    var isEditorPreviewSynced: Bool {
        if case .open(let editor, _) = lifecycle { return editor.isPreviewSynced }
        return true
    }

    var hasSecurityScopedAccess: Bool {
        if case .open(_, let scope) = lifecycle { return scope.hasAccess }
        return false
    }

    var securityScopedRootURL: URL? {
        if case .open(_, let scope) = lifecycle { return scope.rootURL }
        return nil
    }

    var editorSourceURL: URL? {
        if case .open(let editor, _) = lifecycle { return editor.sourceURL }
        return nil
    }

    var hasUnsavedEditorChanges: Bool {
        if case .open(let editor, _) = lifecycle { return editor.isDirty }
        return false
    }

    init(lifecycle: Lifecycle) {
        self.lifecycle = lifecycle
    }

    init(
        isControlsOpen: Bool,
        isEditorPreviewSource: Bool,
        isEditorPreviewSynced: Bool,
        hasSecurityScopedAccess: Bool,
        securityScopedRootURL: URL? = nil,
        editorSourceURL: URL? = nil,
        hasUnsavedEditorChanges: Bool = false
    ) {
        guard isControlsOpen else {
            self.lifecycle = .closed
            return
        }
        let editor: EditorState
        if hasUnsavedEditorChanges {
            editor = .dirty(
                sourceURL: editorSourceURL,
                isPreviewSource: isEditorPreviewSource,
                isPreviewSynced: isEditorPreviewSynced
            )
        } else if isEditorPreviewSource || !isEditorPreviewSynced || editorSourceURL != nil {
            editor = .clean(
                sourceURL: editorSourceURL,
                isPreviewSource: isEditorPreviewSource,
                isPreviewSynced: isEditorPreviewSynced
            )
        } else {
            editor = .inactive
        }
        let resourceScope: ResourceScope = hasSecurityScopedAccess
            ? .active(rootURL: securityScopedRootURL)
            : .none
        self.lifecycle = .open(editor: editor, resourceScope: resourceScope)
    }

    nonisolated static func isEditorPreviewSource(
        isEditingLyrics: Bool,
        editingFileURL: URL?,
        previewSource: PresentationFlowController.PreviewSource?
    ) -> Bool {
        guard let previewSource else { return false }
        switch previewSource {
        case .lyrics:
            return true
        case .files(let urls):
            return isEditingLyrics
                && urls.count == 1
                && editingFileURL?.standardizedFileURL == urls[0].standardizedFileURL
        case .none:
            return isEditingLyrics && editingFileURL == nil
        case .window:
            return false
        }
    }

    static let closed = Self(lifecycle: .closed)
}

nonisolated struct WorkspaceIssueSnapshot: Codable, Equatable, Sendable {
    enum Reason: String, Codable, Equatable, Sendable, CaseIterable {
        case presentation = "presentation"
        case contentAdmission = "content_admission"
        case outputAction = "output_action"
        case background = "background"
        case monitorAssignment = "monitor_assignment"
        case disconnected = "disconnected"
        case transfer = "transfer"
        case capture = "capture"
        case fileAction = "file_action"
        case appearanceEdit = "appearance_edit"
        case backgroundAudioEdit = "background_audio_edit"
        case unacceptedCurrent = "unaccepted_current"
        case networkFailure = "network_failure"
        case networkPerformance = "network_performance"
    }

    let reason: Reason
    let destinationID: UUID?
    let message: String
}

// MARK: - Typed Commands & Results

nonisolated enum WorkspaceCommand: Codable, Equatable, Sendable {
    // Program lifecycle (Show, Start, Stop, Hide, Clear remain strictly distinct)
    case show(workspaceID: UUID)
    case startNetworkOutput(destinationID: UUID)
    case stop(workspaceID: UUID)
    case stopAllOutputs
    case hide(workspaceID: UUID)
    case clear(workspaceID: UUID)
    case toggleSlides(workspaceID: UUID)

    // Current navigation & Preview -> Current
    case nextSlide(workspaceID: UUID)
    case previousSlide(workspaceID: UUID)
    case selectSlide(workspaceID: UUID, index: Int)
    case loadPreviewToCurrent(workspaceID: UUID)
    /// Stages a workspace playlist entry into **Preview** only (never Current).
    ///
    /// For readable files, `snapshot.playlist.cuedEntryID` remains unchanged
    /// while `snapshot.preview.isLoading == true` and commits atomically on
    /// load completion. Missing or scope-blocked entries commit synchronously
    /// with an unavailable `preview.error`.
    case previewPlaylistEntry(workspaceID: UUID, entryID: UUID)
    case selectPreviewSlide(workspaceID: UUID, index: Int)

    // Program video controls
    case toggleVideoPlayback(workspaceID: UUID)
    case playVideo(workspaceID: UUID)
    case pauseVideo(workspaceID: UUID)
    case seekVideo(workspaceID: UUID, seconds: Double)
    case setVideoMuted(workspaceID: UUID, muted: Bool)
    case setVideoLooping(workspaceID: UUID, looping: Bool)
    case setVideoFillMode(workspaceID: UUID, fill: Bool)

    // Background visual controls
    case toggleBackgroundVisual(workspaceID: UUID)
    case setBackgroundVisualVisible(workspaceID: UUID, visible: Bool)
    case clearBackgroundVisual(workspaceID: UUID)

    // Background audio controls
    case toggleBackgroundAudio(workspaceID: UUID)
    case playBackgroundAudio(workspaceID: UUID)
    case pauseBackgroundAudio(workspaceID: UUID)
    case stopBackgroundAudio(workspaceID: UUID)
    case setBackgroundAudioLooping(workspaceID: UUID, looping: Bool)
    case seekBackgroundAudio(workspaceID: UUID, seconds: Double)
    case setBackgroundAudioVolume(workspaceID: UUID, volume: Double)
    case clearBackgroundAudio(workspaceID: UUID)

    // Layers, audio routing & output management
    case clearAllLayers(workspaceID: UUID)
    case setMonitorAudioLocally(workspaceID: UUID, enabled: Bool)
    case setGlobalBackgroundAudioDestination(destinationID: UUID?)
    case openNativeOutput(destinationID: UUID)
    case openConfidence(destinationID: UUID)
    case closeOutput(destinationID: UUID)
    case moveOutput(destinationID: UUID, toWorkspaceID: UUID)
    case dismissIssue(workspaceID: UUID)

    /// Layer-clean 1:1 descriptor for remote control adapters. Uses `.loadPreview`
    /// so files outside `WorkspaceControlPlane.swift` never spell `loadPreviewToCurrent`.
    enum ControlCommand: Equatable, Sendable {
        case show(workspaceID: UUID)
        case startNetworkOutput(destinationID: UUID)
        case stop(workspaceID: UUID)
        case stopAllOutputs
        case hide(workspaceID: UUID)
        case clear(workspaceID: UUID)
        case toggleSlides(workspaceID: UUID)

        case nextSlide(workspaceID: UUID)
        case previousSlide(workspaceID: UUID)
        case selectSlide(workspaceID: UUID, index: Int)
        case loadPreview(workspaceID: UUID)
        case previewPlaylistEntry(workspaceID: UUID, entryID: UUID)
        case selectPreviewSlide(workspaceID: UUID, index: Int)

        case toggleVideoPlayback(workspaceID: UUID)
        case playVideo(workspaceID: UUID)
        case pauseVideo(workspaceID: UUID)
        case seekVideo(workspaceID: UUID, seconds: Double)
        case setVideoMuted(workspaceID: UUID, muted: Bool)
        case setVideoLooping(workspaceID: UUID, looping: Bool)
        case setVideoFillMode(workspaceID: UUID, fill: Bool)

        case toggleBackgroundVisual(workspaceID: UUID)
        case setBackgroundVisualVisible(workspaceID: UUID, visible: Bool)
        case clearBackgroundVisual(workspaceID: UUID)

        case toggleBackgroundAudio(workspaceID: UUID)
        case playBackgroundAudio(workspaceID: UUID)
        case pauseBackgroundAudio(workspaceID: UUID)
        case stopBackgroundAudio(workspaceID: UUID)
        case setBackgroundAudioLooping(workspaceID: UUID, looping: Bool)
        case seekBackgroundAudio(workspaceID: UUID, seconds: Double)
        case setBackgroundAudioVolume(workspaceID: UUID, volume: Double)
        case clearBackgroundAudio(workspaceID: UUID)

        case clearAllLayers(workspaceID: UUID)
        case setMonitorAudioLocally(workspaceID: UUID, enabled: Bool)
        case setGlobalBackgroundAudioDestination(destinationID: UUID?)
        case openNativeOutput(destinationID: UUID)
        case openConfidence(destinationID: UUID)
        case closeOutput(destinationID: UUID)
        case moveOutput(destinationID: UUID, toWorkspaceID: UUID)
        case dismissIssue(workspaceID: UUID)

        init(_ command: WorkspaceCommand) {
            switch command {
            case .show(let id): self = .show(workspaceID: id)
            case .startNetworkOutput(let id): self = .startNetworkOutput(destinationID: id)
            case .stop(let id): self = .stop(workspaceID: id)
            case .stopAllOutputs: self = .stopAllOutputs
            case .hide(let id): self = .hide(workspaceID: id)
            case .clear(let id): self = .clear(workspaceID: id)
            case .toggleSlides(let id): self = .toggleSlides(workspaceID: id)
            case .nextSlide(let id): self = .nextSlide(workspaceID: id)
            case .previousSlide(let id): self = .previousSlide(workspaceID: id)
            case .selectSlide(let id, let index): self = .selectSlide(workspaceID: id, index: index)
            case .loadPreviewToCurrent(let id): self = .loadPreview(workspaceID: id)
            case .previewPlaylistEntry(let id, let entryID): self = .previewPlaylistEntry(workspaceID: id, entryID: entryID)
            case .selectPreviewSlide(let id, let index): self = .selectPreviewSlide(workspaceID: id, index: index)
            case .toggleVideoPlayback(let id): self = .toggleVideoPlayback(workspaceID: id)
            case .playVideo(let id): self = .playVideo(workspaceID: id)
            case .pauseVideo(let id): self = .pauseVideo(workspaceID: id)
            case .seekVideo(let id, let seconds): self = .seekVideo(workspaceID: id, seconds: seconds)
            case .setVideoMuted(let id, let muted): self = .setVideoMuted(workspaceID: id, muted: muted)
            case .setVideoLooping(let id, let looping): self = .setVideoLooping(workspaceID: id, looping: looping)
            case .setVideoFillMode(let id, let fill): self = .setVideoFillMode(workspaceID: id, fill: fill)
            case .toggleBackgroundVisual(let id): self = .toggleBackgroundVisual(workspaceID: id)
            case .setBackgroundVisualVisible(let id, let visible): self = .setBackgroundVisualVisible(workspaceID: id, visible: visible)
            case .clearBackgroundVisual(let id): self = .clearBackgroundVisual(workspaceID: id)
            case .toggleBackgroundAudio(let id): self = .toggleBackgroundAudio(workspaceID: id)
            case .playBackgroundAudio(let id): self = .playBackgroundAudio(workspaceID: id)
            case .pauseBackgroundAudio(let id): self = .pauseBackgroundAudio(workspaceID: id)
            case .stopBackgroundAudio(let id): self = .stopBackgroundAudio(workspaceID: id)
            case .setBackgroundAudioLooping(let id, let looping): self = .setBackgroundAudioLooping(workspaceID: id, looping: looping)
            case .seekBackgroundAudio(let id, let seconds): self = .seekBackgroundAudio(workspaceID: id, seconds: seconds)
            case .setBackgroundAudioVolume(let id, let volume): self = .setBackgroundAudioVolume(workspaceID: id, volume: volume)
            case .clearBackgroundAudio(let id): self = .clearBackgroundAudio(workspaceID: id)
            case .clearAllLayers(let id): self = .clearAllLayers(workspaceID: id)
            case .setMonitorAudioLocally(let id, let enabled): self = .setMonitorAudioLocally(workspaceID: id, enabled: enabled)
            case .setGlobalBackgroundAudioDestination(let id): self = .setGlobalBackgroundAudioDestination(destinationID: id)
            case .openNativeOutput(let id): self = .openNativeOutput(destinationID: id)
            case .openConfidence(let id): self = .openConfidence(destinationID: id)
            case .closeOutput(let id): self = .closeOutput(destinationID: id)
            case .moveOutput(let id, let toID): self = .moveOutput(destinationID: id, toWorkspaceID: toID)
            case .dismissIssue(let id): self = .dismissIssue(workspaceID: id)
            }
        }

        var workspaceCommand: WorkspaceCommand {
            switch self {
            case .show(let id): .show(workspaceID: id)
            case .startNetworkOutput(let id): .startNetworkOutput(destinationID: id)
            case .stop(let id): .stop(workspaceID: id)
            case .stopAllOutputs: .stopAllOutputs
            case .hide(let id): .hide(workspaceID: id)
            case .clear(let id): .clear(workspaceID: id)
            case .toggleSlides(let id): .toggleSlides(workspaceID: id)
            case .nextSlide(let id): .nextSlide(workspaceID: id)
            case .previousSlide(let id): .previousSlide(workspaceID: id)
            case .selectSlide(let id, let index): .selectSlide(workspaceID: id, index: index)
            case .loadPreview(let id): .loadPreviewToCurrent(workspaceID: id)
            case .previewPlaylistEntry(let id, let entryID): .previewPlaylistEntry(workspaceID: id, entryID: entryID)
            case .selectPreviewSlide(let id, let index): .selectPreviewSlide(workspaceID: id, index: index)
            case .toggleVideoPlayback(let id): .toggleVideoPlayback(workspaceID: id)
            case .playVideo(let id): .playVideo(workspaceID: id)
            case .pauseVideo(let id): .pauseVideo(workspaceID: id)
            case .seekVideo(let id, let seconds): .seekVideo(workspaceID: id, seconds: seconds)
            case .setVideoMuted(let id, let muted): .setVideoMuted(workspaceID: id, muted: muted)
            case .setVideoLooping(let id, let looping): .setVideoLooping(workspaceID: id, looping: looping)
            case .setVideoFillMode(let id, let fill): .setVideoFillMode(workspaceID: id, fill: fill)
            case .toggleBackgroundVisual(let id): .toggleBackgroundVisual(workspaceID: id)
            case .setBackgroundVisualVisible(let id, let visible): .setBackgroundVisualVisible(workspaceID: id, visible: visible)
            case .clearBackgroundVisual(let id): .clearBackgroundVisual(workspaceID: id)
            case .toggleBackgroundAudio(let id): .toggleBackgroundAudio(workspaceID: id)
            case .playBackgroundAudio(let id): .playBackgroundAudio(workspaceID: id)
            case .pauseBackgroundAudio(let id): .pauseBackgroundAudio(workspaceID: id)
            case .stopBackgroundAudio(let id): .stopBackgroundAudio(workspaceID: id)
            case .setBackgroundAudioLooping(let id, let looping): .setBackgroundAudioLooping(workspaceID: id, looping: looping)
            case .seekBackgroundAudio(let id, let seconds): .seekBackgroundAudio(workspaceID: id, seconds: seconds)
            case .setBackgroundAudioVolume(let id, let volume): .setBackgroundAudioVolume(workspaceID: id, volume: volume)
            case .clearBackgroundAudio(let id): .clearBackgroundAudio(workspaceID: id)
            case .clearAllLayers(let id): .clearAllLayers(workspaceID: id)
            case .setMonitorAudioLocally(let id, let enabled): .setMonitorAudioLocally(workspaceID: id, enabled: enabled)
            case .setGlobalBackgroundAudioDestination(let id): .setGlobalBackgroundAudioDestination(destinationID: id)
            case .openNativeOutput(let id): .openNativeOutput(destinationID: id)
            case .openConfidence(let id): .openConfidence(destinationID: id)
            case .closeOutput(let id): .closeOutput(destinationID: id)
            case .moveOutput(let id, let toID): .moveOutput(destinationID: id, toWorkspaceID: toID)
            case .dismissIssue(let id): .dismissIssue(workspaceID: id)
            }
        }
    }
}

nonisolated enum WorkspaceCommandRejection: Codable, Equatable, Sendable {
    case unknownWorkspace(UUID)
    case unknownDestination(UUID)
    case invalidArgument(String)
    case recoveryModeActive
    case emptyCurrent
    case notPresenting
    case notVideoSlide
    case noBackgroundVisual
    case noBackgroundAudio
    case noRunningOutputs
    case destinationTypeMismatch
    case destinationDisabled
    case destinationStopping
    case appearanceEditRejected(String)
    case controlsClosed
    case editorPreviewOutOfSync
    case editorHasUnsavedChanges
    case previewUnavailable
    case operationFailed(String)
}

nonisolated enum WorkspaceCommandResult: Codable, Equatable, Sendable {
    case executed(ControlPlaneSnapshot)
    case rejected(WorkspaceCommandRejection)

    var isExecuted: Bool {
        if case .executed = self { return true }
        return false
    }

    var rejection: WorkspaceCommandRejection? {
        if case .rejected(let reason) = self { return reason }
        return nil
    }
}

// MARK: - WorkspaceControlPlane

/// Pure-Swift, UUID-addressed control plane shared by native macOS menus/shortcuts
/// and future remote-control adapters (Stream Deck, Companion, OSC/WebSocket/MIDI).
///
/// Passive invariants:
/// - `snapshot()`, `snapshotStream()`, `playbackProgress(workspace:)`,
///   `playbackProgressStream(workspace:)`, and `preflight(_:)` NEVER instantiate a
///   `PresentationSession`, NEVER prepare an unopened workspace, and NEVER trigger
///   Confidence standby.
@MainActor
final class WorkspaceControlPlane {
    let outputs: OutputCoordinator
    private let badgeProvider: (@MainActor (UUID) -> OutputWorkspaceTabBadge)?
    private let controlsPreviewState: (@MainActor (UUID) -> WorkspaceControlsPreviewState)?
    nonisolated enum Event: Equatable, Sendable {
        case didLoadPreviewToCurrent(workspaceID: UUID, wasEditorPreview: Bool)
        case didClearCurrent(workspaceID: UUID, clearedCaptureWindow: Bool)
        case didCompleteRemotePreview(workspaceID: UUID, hasSlides: Bool)

        var workspaceID: UUID {
            switch self {
            case .didLoadPreviewToCurrent(let id, _),
                 .didClearCurrent(let id, _),
                 .didCompleteRemotePreview(let id, _):
                return id
            }
        }
    }

    private let onEvent: (@MainActor (Event) -> Void)?
    private let requireSecurityScopeForFilePreview: Bool
    fileprivate let externalChanges: AnyPublisher<Void, Never>?

    init(
        outputs: OutputCoordinator,
        badgeProvider: (@MainActor (UUID) -> OutputWorkspaceTabBadge)? = nil,
        controlsPreviewState: (@MainActor (UUID) -> WorkspaceControlsPreviewState)? = nil,
        onEvent: (@MainActor (Event) -> Void)? = nil,
        requireSecurityScopeForFilePreview: Bool = false,
        externalChanges: AnyPublisher<Void, Never>? = nil
    ) {
        self.outputs = outputs
        self.badgeProvider = badgeProvider
        self.controlsPreviewState = controlsPreviewState
        self.onEvent = onEvent
        self.requireSecurityScopeForFilePreview = requireSecurityScopeForFilePreview
        self.externalChanges = externalChanges
    }

    func badge(workspace workspaceID: UUID, fallbackIndex: Int) -> OutputWorkspaceTabBadge {
        badgeProvider?(workspaceID)
            ?? OutputWorkspaceTabBadge.allCases[fallbackIndex % OutputWorkspaceTabBadge.allCases.count]
    }

    func controlsState(workspace workspaceID: UUID) -> WorkspaceControlsPreviewState {
        controlsPreviewState?(workspaceID) ?? .closed
    }

    func preflightLoadPreview(workspace workspaceID: UUID) -> WorkspaceCommandRejection? {
        preflightLoadPreviewToCurrent(workspaceID)
    }

    // MARK: - Passive Snapshots & Streams

    func snapshot() -> ControlPlaneSnapshot {
        let document = outputs.profiles.document
        let workspaces = document.workspaces.enumerated().map { index, record in
            workspaceSnapshot(record: record, fallbackIndex: index)
        }
        return ControlPlaneSnapshot(
            workspaces: workspaces,
            isInRecoveryMode: !outputs.profiles.isEditable,
            recoveryNotice: outputs.profiles.recoveryNotice,
            globalBackgroundAudioDestinationID: document.backgroundAudioDestinationID,
            isAnyOutputRunning: outputs.isRunning
        )
    }

    func workspaceSnapshot(workspace workspaceID: UUID) -> WorkspaceStatusSnapshot? {
        guard let index = outputs.profiles.document.workspaces.firstIndex(where: { $0.id == workspaceID }) else {
            return nil
        }
        return workspaceSnapshot(record: outputs.profiles.document.workspaces[index], fallbackIndex: index)
    }

    /// Opt-in discrete tally stream. Never emits 4 Hz playback progress ticks and
    /// never instantiates sessions for unopened workspaces.
    func snapshotStream() -> AsyncStream<ControlPlaneSnapshot> {
        makeObservedStream { self.snapshot() }
    }

    /// Passive observed stream over any `Equatable & Sendable` projection derived
    /// from the control plane's discrete state (zero 4 Hz playback progress ticks).
    func makeObservedStream<Value: Equatable & Sendable>(
        build: @escaping @MainActor () -> Value
    ) -> AsyncStream<Value> {
        AsyncStream { continuation in
            let subscription = DiscreteStateSubscription(
                controlPlane: self,
                build: build,
                continuation: continuation
            )
            continuation.onTermination = { _ in
                Task { @MainActor in subscription.cancel() }
            }
        }
    }

    /// Passive on-demand integer-second playback progress query.
    func playbackProgress(workspace workspaceID: UUID) -> WorkspacePlaybackProgress? {
        guard workspaceExists(workspaceID) else { return nil }
        guard let session = outputs.preparedSession(workspace: workspaceID) else {
            return WorkspacePlaybackProgress(
                workspaceID: workspaceID,
                videoCurrentSeconds: 0,
                videoDurationSeconds: 0,
                backgroundAudioCurrentSeconds: 0,
                backgroundAudioDurationSeconds: 0
            )
        }
        return WorkspacePlaybackProgress(
            workspaceID: workspaceID,
            videoCurrentSeconds: Self.integerSeconds(session.videoCurrentTime),
            videoDurationSeconds: Self.integerSeconds(session.videoDuration),
            backgroundAudioCurrentSeconds: Self.integerSeconds(session.backgroundAudioCurrentTime),
            backgroundAudioDurationSeconds: Self.integerSeconds(session.backgroundAudioDuration)
        )
    }

    /// Opt-in 1 Hz integer-second playback progress stream (emits initial value, then on change).
    func playbackProgressStream(
        workspace workspaceID: UUID,
        interval: Duration = .seconds(1)
    ) -> AsyncStream<WorkspacePlaybackProgress> {
        AsyncStream { continuation in
            let task = Task { @MainActor [weak self] in
                guard let self, var last = self.playbackProgress(workspace: workspaceID) else {
                    continuation.finish()
                    return
                }
                continuation.yield(last)
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: interval)
                    } catch {
                        break
                    }
                    guard !Task.isCancelled, let current = self.playbackProgress(workspace: workspaceID) else {
                        break
                    }
                    if current != last {
                        last = current
                        continuation.yield(current)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Side-Effect-Free Preflight

    func preflight(_ command: WorkspaceCommand) -> WorkspaceCommandRejection? {
        switch command {
        case .show(let workspaceID), .toggleSlides(let workspaceID):
            return requireNonEmptyCurrent(workspaceID)

        case .hide(let workspaceID):
            guard workspaceExists(workspaceID) else { return .unknownWorkspace(workspaceID) }
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .emptyCurrent }
            guard session.isPresenting else { return .notPresenting }
            return nil

        case .clear(let workspaceID):
            guard workspaceExists(workspaceID) else { return .unknownWorkspace(workspaceID) }
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .emptyCurrent }
            guard !session.isEmpty || outputs.isPresenting(workspace: workspaceID) else { return .emptyCurrent }
            return nil

        case .stop(let workspaceID):
            return workspaceExists(workspaceID) ? nil : .unknownWorkspace(workspaceID)

        case .stopAllOutputs:
            return outputs.isRunning ? nil : .noRunningOutputs

        case .nextSlide(let workspaceID), .previousSlide(let workspaceID):
            return requireNonEmptyCurrent(workspaceID)

        case .selectSlide(let workspaceID, let index):
            guard workspaceExists(workspaceID) else { return .unknownWorkspace(workspaceID) }
            guard let session = outputs.preparedSession(workspace: workspaceID), !session.isEmpty else {
                return .emptyCurrent
            }
            guard (0..<session.slideCount).contains(index) else {
                return .invalidArgument("Slide index \(index) is out of range 0..<\(session.slideCount).")
            }
            return nil

        case .loadPreviewToCurrent(let workspaceID):
            return preflightLoadPreviewToCurrent(workspaceID)

        case .previewPlaylistEntry(let workspaceID, let entryID):
            guard workspaceExists(workspaceID) else { return .unknownWorkspace(workspaceID) }
            if case .open(editor: .dirty, _) = controlsPreviewState?(workspaceID).lifecycle {
                return .editorHasUnsavedChanges
            }
            let store = outputs.playlistStore(workspace: workspaceID)
            guard let entry = store.entries.first(where: { $0.id == entryID }) else {
                return .invalidArgument("Playlist entry \(entryID.uuidString) was not found.")
            }
            if let url = store.resolvedURL(for: entry),
               let problem = outputs.fileAdmissionProblem(for: url) {
                return .operationFailed(problem)
            }
            return nil

        case .selectPreviewSlide(let workspaceID, let index):
            guard workspaceExists(workspaceID) else { return .unknownWorkspace(workspaceID) }
            guard let flow = outputs.existingProgram(workspace: workspaceID)?.flow,
                  !flow.isPreviewLoading,
                  let document = flow.previewDocument,
                  !document.isEmpty else {
                return .previewUnavailable
            }
            guard (0..<document.slideCount).contains(index) else {
                return .invalidArgument("Preview slide index \(index) is out of range 0..<\(document.slideCount).")
            }
            return nil

        case .toggleVideoPlayback(let workspaceID),
             .playVideo(let workspaceID),
             .pauseVideo(let workspaceID),
             .setVideoMuted(let workspaceID, _),
             .setVideoLooping(let workspaceID, _),
             .setVideoFillMode(let workspaceID, _):
            return requireVideoSlide(workspaceID)

        case .seekVideo(let workspaceID, let seconds):
            if let rejection = requireVideoSlide(workspaceID) { return rejection }
            guard seconds.isFinite, seconds >= 0 else {
                return .invalidArgument("Video seek position must be finite and non-negative.")
            }
            return nil

        case .toggleBackgroundVisual(let workspaceID),
             .setBackgroundVisualVisible(let workspaceID, _):
            guard workspaceExists(workspaceID) else { return .unknownWorkspace(workspaceID) }
            guard outputs.preparedSession(workspace: workspaceID) != nil else { return .emptyCurrent }
            guard outputs.backgroundVisualState(workspace: workspaceID).hasAvailableVisual else {
                return .noBackgroundVisual
            }
            guard outputs.profiles.isEditable else { return .recoveryModeActive }
            return nil

        case .clearBackgroundVisual(let workspaceID):
            guard workspaceExists(workspaceID) else { return .unknownWorkspace(workspaceID) }
            guard outputs.preparedSession(workspace: workspaceID) != nil else { return .emptyCurrent }
            guard outputs.profiles.isEditable else { return .recoveryModeActive }
            return nil

        case .toggleBackgroundAudio(let workspaceID),
             .playBackgroundAudio(let workspaceID),
             .pauseBackgroundAudio(let workspaceID),
             .stopBackgroundAudio(let workspaceID):
            return requireBackgroundAudioSource(workspaceID)

        case .setBackgroundAudioLooping(let workspaceID, _):
            if let rejection = requireBackgroundAudioSource(workspaceID) { return rejection }
            guard outputs.profiles.isEditable else { return .recoveryModeActive }
            return nil

        case .seekBackgroundAudio(let workspaceID, let seconds):
            if let rejection = requireBackgroundAudioSource(workspaceID) { return rejection }
            guard seconds.isFinite, seconds >= 0 else {
                return .invalidArgument("Background audio seek position must be finite and non-negative.")
            }
            return nil

        case .setBackgroundAudioVolume(let workspaceID, let volume):
            guard workspaceExists(workspaceID) else { return .unknownWorkspace(workspaceID) }
            guard outputs.preparedSession(workspace: workspaceID) != nil else { return .emptyCurrent }
            guard volume.isFinite, (0...1).contains(volume) else {
                return .invalidArgument("Background audio volume must be between 0 and 1.")
            }
            guard outputs.profiles.isEditable else { return .recoveryModeActive }
            return nil

        case .clearBackgroundAudio(let workspaceID):
            guard workspaceExists(workspaceID) else { return .unknownWorkspace(workspaceID) }
            guard outputs.preparedSession(workspace: workspaceID) != nil else { return .emptyCurrent }
            guard outputs.profiles.isEditable else { return .recoveryModeActive }
            return nil

        case .clearAllLayers(let workspaceID):
            guard workspaceExists(workspaceID) else { return .unknownWorkspace(workspaceID) }
            guard outputs.preparedSession(workspace: workspaceID) != nil else { return .emptyCurrent }
            guard outputs.profiles.isEditable else { return .recoveryModeActive }
            return nil

        case .setMonitorAudioLocally(let workspaceID, _):
            guard workspaceExists(workspaceID) else { return .unknownWorkspace(workspaceID) }
            guard outputs.profiles.isEditable else { return .recoveryModeActive }
            return nil

        case .setGlobalBackgroundAudioDestination(let destinationID):
            guard outputs.profiles.isEditable else { return .recoveryModeActive }
            if let destinationID {
                guard let row = outputs.destination(destinationID) else { return .unknownDestination(destinationID) }
                guard row.isNetworkDestination else { return .destinationTypeMismatch }
            }
            return nil

        case .startNetworkOutput(let destinationID):
            guard let row = outputs.destination(destinationID) else { return .unknownDestination(destinationID) }
            guard row.isNetworkDestination else { return .destinationTypeMismatch }
            guard row.enabled else { return .destinationDisabled }
            guard row.workspaceID != nil else { return .invalidArgument("Destination has no assigned workspace.") }
            guard !outputs.isDestinationStopping(destinationID) else { return .destinationStopping }
            return nil

        case .openNativeOutput(let destinationID):
            guard outputs.profiles.isEditable else { return .recoveryModeActive }
            guard let row = outputs.destination(destinationID) else { return .unknownDestination(destinationID) }
            guard row.isMonitorDestination else { return .destinationTypeMismatch }
            guard row.enabled else { return .destinationDisabled }
            guard row.workspaceID != nil else { return .invalidArgument("Destination has no assigned workspace.") }
            return nil

        case .openConfidence(let destinationID):
            guard outputs.profiles.isEditable else { return .recoveryModeActive }
            guard let row = outputs.destination(destinationID) else { return .unknownDestination(destinationID) }
            guard row.isMonitorDestination, outputs.profile(for: destinationID)?.kind == .confidence else {
                return .destinationTypeMismatch
            }
            guard row.enabled else { return .destinationDisabled }
            guard row.workspaceID != nil else { return .invalidArgument("Destination has no assigned workspace.") }
            return nil

        case .closeOutput(let destinationID):
            guard outputs.destination(destinationID) != nil else { return .unknownDestination(destinationID) }
            guard outputs.isOpen(destinationID) else { return .noRunningOutputs }
            return nil

        case .moveOutput(let destinationID, let toWorkspaceID):
            guard outputs.profiles.isEditable else { return .recoveryModeActive }
            guard outputs.destination(destinationID) != nil else { return .unknownDestination(destinationID) }
            guard workspaceExists(toWorkspaceID) else { return .unknownWorkspace(toWorkspaceID) }
            return nil

        case .dismissIssue(let workspaceID):
            return workspaceExists(workspaceID) ? nil : .unknownWorkspace(workspaceID)
        }
    }

    // MARK: - Execution

    @discardableResult
    func execute(_ command: WorkspaceCommand) -> WorkspaceCommandResult {
        if let rejection = preflight(command) {
            return .rejected(rejection)
        }

        switch command {
        case .show(let workspaceID):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            if session.currentSlide == nil { session.currentSlideID = session.firstSlideID }
            guard outputs.presentLocal(session, activation: .show) else {
                return .rejected(.operationFailed(outputs.outputIssue(workspace: workspaceID) ?? "Unable to show slides."))
            }
            if session.isPresenting && session.areSlidesVisible {
                outputs.existingProgram(workspace: workspaceID)?.flow.apply(.currentBecameVisible)
            }
            return .executed(snapshot())

        case .startNetworkOutput(let destinationID):
            let owner = outputs.destination(destinationID)?.workspaceID
            outputs.startNetworkOutput(destinationID)
            guard outputs.isOpen(destinationID) else {
                let reason = owner.flatMap { outputs.outputIssue(workspace: $0) } ?? "Unable to start network output."
                return .rejected(.operationFailed(reason))
            }
            return .executed(snapshot())

        case .stop(let workspaceID):
            outputs.stop(workspace: workspaceID)
            return .executed(snapshot())

        case .stopAllOutputs:
            outputs.stopAllOutputs()
            return .executed(snapshot())

        case .hide(let workspaceID):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            session.hideSlides()
            return .executed(snapshot())

        case .clear(let workspaceID):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            let clearedCaptureWindow = (0..<session.slideCount).contains {
                session.slide(at: $0)?.captureWindowID != nil
            }
            session.clearSlides()
            outputs.existingProgram(workspace: workspaceID)?.flow.apply(.clearedCurrent)
            if clearedCaptureWindow {
                outputs.releaseUnusedWindowCaptureSelection()
            }
            onEvent?(.didClearCurrent(workspaceID: workspaceID, clearedCaptureWindow: clearedCaptureWindow))
            return .executed(snapshot())

        case .toggleSlides(let workspaceID):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            if session.isPresenting && session.areSlidesVisible {
                session.hideSlides()
            } else {
                if session.currentSlide == nil { session.currentSlideID = session.firstSlideID }
                guard outputs.presentLocal(session, activation: .show) else {
                    return .rejected(.operationFailed(outputs.outputIssue(workspace: workspaceID) ?? "Unable to show slides."))
                }
                if session.isPresenting && session.areSlidesVisible {
                    outputs.existingProgram(workspace: workspaceID)?.flow.apply(.currentBecameVisible)
                }
            }
            return .executed(snapshot())

        case .nextSlide(let workspaceID):
            guard let session = outputs.preparedSession(workspace: workspaceID),
                  session.stepCurrentSlide(delta: 1) else { return .rejected(.emptyCurrent) }
            return .executed(snapshot())

        case .previousSlide(let workspaceID):
            guard let session = outputs.preparedSession(workspace: workspaceID),
                  session.stepCurrentSlide(delta: -1) else { return .rejected(.emptyCurrent) }
            return .executed(snapshot())

        case .selectSlide(let workspaceID, let index):
            guard let session = outputs.preparedSession(workspace: workspaceID),
                  session.selectCurrentSlide(at: index) else {
                return .rejected(.invalidArgument("Slide index \(index) could not be selected."))
            }
            return .executed(snapshot())

        case .loadPreviewToCurrent(let workspaceID):
            guard let flow = outputs.existingProgram(workspace: workspaceID)?.flow,
                  let document = flow.previewDocument, !document.isEmpty else {
                return .rejected(.previewUnavailable)
            }
            let controls = controlsPreviewState?(workspaceID)
            let isEditorPreview = isEditorPreviewSource(flow: flow, controls: controls)
            let session = outputs.session(workspace: workspaceID)
            let lyricsURL = isEditorPreview
                ? (controls?.editorSourceURL ?? flow.previewEditableLyricsURL())
                : flow.previewEditableLyricsURL()
            guard flow.setCurrentDocument(
                document,
                in: session,
                lyricsSourceURL: lyricsURL,
                preferredSelection: flow.previewSelectionID
            ) else {
                return .rejected(.operationFailed("Couldn’t load Preview into Current. One or more files are unavailable."))
            }
            session.cancelPendingProjection()
            _ = session.outputActionClock.next()
            if let controls {
                session.setCurrentResourceScope(controls.securityScopedRootURL)
            }
            if !isEditorPreview {
                let clearedWindowFromPreview = flow.previewContainsCaptureWindow()
                flow.clearPreviewDocument()
                if clearedWindowFromPreview {
                    outputs.releaseUnusedWindowCaptureSelection()
                }
            }
            flow.apply(.loadedPreviewToCurrent(wasEditorPreview: isEditorPreview))
            session.requestCurrentProjection()
            onEvent?(.didLoadPreviewToCurrent(workspaceID: workspaceID, wasEditorPreview: isEditorPreview))
            return .executed(snapshot())

        case .previewPlaylistEntry(let workspaceID, let entryID):
            let store = outputs.playlistStore(workspace: workspaceID)
            guard let entry = store.entries.first(where: { $0.id == entryID }) else {
                return .rejected(.invalidArgument("Playlist entry \(entryID.uuidString) was not found."))
            }
            let hasScope = (controlsPreviewState?(workspaceID).hasSecurityScopedAccess == true)
                || outputs.playlistLibraryRootState.hasSecurityScopedAccess
            let resolvedURL = store.resolvedURL(for: entry)
            let isScopeBlocked = requireSecurityScopeForFilePreview && !hasScope
            let title = URL(fileURLWithPath: entry.relativePath).lastPathComponent
            let canCommit: @MainActor () -> Bool = { [weak self] in
                guard let self else { return false }
                if case .open(editor: .dirty, _) = self.controlsPreviewState?(workspaceID).lifecycle {
                    return false
                }
                return true
            }
            let onCommit: @MainActor (Bool) -> Void = { [weak self] hasSlides in
                self?.onEvent?(.didCompleteRemotePreview(workspaceID: workspaceID, hasSlides: hasSlides))
            }
            if let resolvedURL, !isScopeBlocked {
                outputs.stagePreviewFiles(
                    [resolvedURL],
                    workspace: workspaceID,
                    origin: .remotePlaylistCue(entryID: entryID),
                    canCommit: canCommit,
                    onCommit: onCommit
                )
            } else {
                outputs.stagePreviewFiles(
                    [],
                    workspace: workspaceID,
                    preSkippedTitles: [title],
                    origin: .remotePlaylistCue(entryID: entryID),
                    canCommit: canCommit,
                    onCommit: onCommit
                )
            }
            return .executed(snapshot())

        case .selectPreviewSlide(let workspaceID, let index):
            guard let flow = outputs.existingProgram(workspace: workspaceID)?.flow,
                  let slide = flow.previewSlide(at: index) else {
                return .rejected(.invalidArgument("Preview slide index \(index) could not be selected."))
            }
            flow.selectPreviewSlide(slide.id)
            return .executed(snapshot())

        case .toggleVideoPlayback(let workspaceID):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            session.toggleVideoPlayback()
            return .executed(snapshot())

        case .playVideo(let workspaceID):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            if session.playbackProgress.videoPlaybackState == .ended {
                session.toggleVideoPlayback()
            } else {
                session.videoPaused = false
            }
            return .executed(snapshot())

        case .pauseVideo(let workspaceID):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            session.videoPaused = true
            return .executed(snapshot())

        case .seekVideo(let workspaceID, let seconds):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            session.seekVideo(to: seconds)
            return .executed(snapshot())

        case .setVideoMuted(let workspaceID, let muted):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            session.videoMuted = muted
            return .executed(snapshot())

        case .setVideoLooping(let workspaceID, let looping):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            session.videoLoop = looping
            return .executed(snapshot())

        case .setVideoFillMode(let workspaceID, let fill):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            session.videoFill = fill
            return .executed(snapshot())

        case .toggleBackgroundVisual(let workspaceID):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            if !session.isPresenting && !outputs.hasOpenAudienceOutput(workspace: workspaceID) {
                switch outputs.showBackgroundVisualWithOutputs(for: session) {
                case .shown:
                    return .executed(snapshot())
                case .operationFailed(let reason):
                    return .rejected(.operationFailed(reason))
                case .appearanceEditRejected(let reason):
                    return .rejected(.appearanceEditRejected(reason))
                }
            }
            let state = outputs.backgroundVisualState(workspace: workspaceID)
            guard outputs.setAudienceBackgroundVisibility(!state.isVisible, for: session) else {
                return .rejected(.appearanceEditRejected(outputs.outputIssue(workspace: workspaceID) ?? "Appearance edit could not be saved."))
            }
            return .executed(snapshot())

        case .setBackgroundVisualVisible(let workspaceID, let visible):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            if visible && !session.isPresenting && !outputs.hasOpenAudienceOutput(workspace: workspaceID) {
                switch outputs.showBackgroundVisualWithOutputs(for: session) {
                case .shown:
                    return .executed(snapshot())
                case .operationFailed(let reason):
                    return .rejected(.operationFailed(reason))
                case .appearanceEditRejected(let reason):
                    return .rejected(.appearanceEditRejected(reason))
                }
            }
            guard outputs.setAudienceBackgroundVisibility(visible, for: session) else {
                return .rejected(.appearanceEditRejected(outputs.outputIssue(workspace: workspaceID) ?? "Appearance edit could not be saved."))
            }
            return .executed(snapshot())

        case .clearBackgroundVisual(let workspaceID):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            guard outputs.clearBackgrounds(for: session) else {
                return .rejected(.appearanceEditRejected(outputs.outputIssue(workspace: workspaceID) ?? "Appearance edit could not be saved."))
            }
            return .executed(snapshot())

        case .toggleBackgroundAudio(let workspaceID):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            if session.isBackgroundAudioPlaying {
                session.pauseBackgroundAudio()
            } else {
                session.playBackgroundAudio()
            }
            return .executed(snapshot())

        case .playBackgroundAudio(let workspaceID):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            session.playBackgroundAudio()
            return .executed(snapshot())

        case .pauseBackgroundAudio(let workspaceID):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            session.pauseBackgroundAudio()
            return .executed(snapshot())

        case .stopBackgroundAudio(let workspaceID):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            session.stopBackgroundAudioPlayback()
            return .executed(snapshot())

        case .setBackgroundAudioLooping(let workspaceID, let looping):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            guard session.setBackgroundAudioLoop(looping) else {
                return .rejected(.operationFailed(outputs.outputIssue(workspace: workspaceID) ?? "Background audio loop setting could not be saved."))
            }
            return .executed(snapshot())

        case .seekBackgroundAudio(let workspaceID, let seconds):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            session.seekBackgroundAudio(to: seconds)
            return .executed(snapshot())

        case .setBackgroundAudioVolume(let workspaceID, let volume):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            guard session.setBackgroundAudioVolume(volume) else {
                return .rejected(.operationFailed(outputs.outputIssue(workspace: workspaceID) ?? "Background audio volume could not be saved."))
            }
            return .executed(snapshot())

        case .clearBackgroundAudio(let workspaceID):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            guard session.clearBackgroundAudio() else {
                return .rejected(.operationFailed(outputs.outputIssue(workspace: workspaceID) ?? "Background audio could not be cleared."))
            }
            return .executed(snapshot())

        case .clearAllLayers(let workspaceID):
            guard let session = outputs.preparedSession(workspace: workspaceID) else { return .rejected(.emptyCurrent) }
            guard outputs.clearAllLayers(for: session) else {
                let message = outputs.outputIssue(workspace: workspaceID)
                if outputs.hasAppearanceEditIssue(workspace: workspaceID) {
                    return .rejected(.appearanceEditRejected(message ?? "Appearance edit could not be saved."))
                }
                return .rejected(.operationFailed(message ?? "Layers could not be cleared."))
            }
            return .executed(snapshot())

        case .setMonitorAudioLocally(let workspaceID, let enabled):
            guard outputs.setMonitorAudioLocally(enabled, workspace: workspaceID) else {
                return .rejected(.operationFailed("Local audio monitoring setting could not be saved."))
            }
            return .executed(snapshot())

        case .setGlobalBackgroundAudioDestination(let destinationID):
            guard outputs.profiles.edit({ $0.backgroundAudioDestinationID = destinationID }) else {
                return .rejected(.operationFailed("Background audio destination could not be updated."))
            }
            return .executed(snapshot())

        case .openNativeOutput(let destinationID):
            let owner = outputs.destination(destinationID)?.workspaceID
            outputs.openNativeOutput(destinationID)
            guard outputs.isOpen(destinationID) else {
                let reason = owner.flatMap { outputs.outputIssue(workspace: $0) } ?? "Unable to open native output."
                return .rejected(.operationFailed(reason))
            }
            return .executed(snapshot())

        case .openConfidence(let destinationID):
            let owner = outputs.destination(destinationID)?.workspaceID
            outputs.openConfidence(destinationID)
            guard outputs.isOpen(destinationID) else {
                let reason = owner.flatMap { outputs.outputIssue(workspace: $0) } ?? "Unable to open Confidence output."
                return .rejected(.operationFailed(reason))
            }
            return .executed(snapshot())

        case .closeOutput(let destinationID):
            guard outputs.closeOutput(destinationID) else {
                let owner = outputs.destination(destinationID)?.workspaceID
                let reason = owner.flatMap { outputs.outputIssue(workspace: $0) } ?? "Unable to close output."
                return .rejected(.operationFailed(reason))
            }
            return .executed(snapshot())

        case .moveOutput(let destinationID, let toWorkspaceID):
            guard outputs.moveOutput(destinationID, toWorkspace: toWorkspaceID) else {
                return .rejected(.operationFailed(outputs.outputIssue(workspace: toWorkspaceID) ?? "Unable to move output."))
            }
            return .executed(snapshot())

        case .dismissIssue(let workspaceID):
            outputs.dismissIssue(workspace: workspaceID)
            return .executed(snapshot())
        }
    }

    @discardableResult
    func moveOutput(
        _ destinationID: UUID,
        toWorkspaceID: UUID,
        reportingTo requesterWorkspaceID: UUID?
    ) -> WorkspaceCommandResult {
        if let rejection = preflight(.moveOutput(destinationID: destinationID, toWorkspaceID: toWorkspaceID)) {
            return .rejected(rejection)
        }
        guard outputs.moveOutput(destinationID, toWorkspace: toWorkspaceID, reportingTo: requesterWorkspaceID) else {
            let reason = requesterWorkspaceID.flatMap { outputs.outputIssue(workspace: $0) }
                ?? outputs.outputIssue(workspace: toWorkspaceID)
                ?? "Unable to move output."
            return .rejected(.operationFailed(reason))
        }
        return .executed(snapshot())
    }

    /// Local-only admission for choosing a background audio file. Keeps raw
    /// filesystem URLs off the Codable remote `WorkspaceCommand` schema while
    /// enforcing recovery-mode and file-admission checks on the shared plane.
    func preflightSelectBackgroundAudio(workspaceID: UUID, url: URL? = nil) -> WorkspaceCommandRejection? {
        guard workspaceExists(workspaceID) else { return .unknownWorkspace(workspaceID) }
        guard outputs.preparedSession(workspace: workspaceID) != nil else { return .emptyCurrent }
        guard outputs.profiles.isEditable else { return .recoveryModeActive }
        if let url, let problem = outputs.fileAdmissionProblem(for: url) {
            return .operationFailed(problem)
        }
        return nil
    }

    @discardableResult
    func selectBackgroundAudio(workspaceID: UUID, url: URL) -> WorkspaceCommandResult {
        if let rejection = preflightSelectBackgroundAudio(workspaceID: workspaceID, url: url) {
            return .rejected(rejection)
        }
        guard let session = outputs.preparedSession(workspace: workspaceID) else {
            return .rejected(.emptyCurrent)
        }
        guard session.selectBackgroundAudio(url) else {
            return .rejected(.operationFailed(
                outputs.outputIssue(workspace: workspaceID)
                    ?? "The selected audio file could not be loaded."
            ))
        }
        return .executed(snapshot())
    }

    // MARK: - Private Helpers

    private func workspaceExists(_ id: UUID) -> Bool {
        outputs.profiles.document.workspaces.contains { $0.id == id }
    }

    private func requireNonEmptyCurrent(_ workspaceID: UUID) -> WorkspaceCommandRejection? {
        guard workspaceExists(workspaceID) else { return .unknownWorkspace(workspaceID) }
        guard let session = outputs.preparedSession(workspace: workspaceID), !session.isEmpty else {
            return .emptyCurrent
        }
        return nil
    }

    private func requireVideoSlide(_ workspaceID: UUID) -> WorkspaceCommandRejection? {
        guard workspaceExists(workspaceID) else { return .unknownWorkspace(workspaceID) }
        guard let session = outputs.preparedSession(workspace: workspaceID), !session.isEmpty else {
            return .emptyCurrent
        }
        guard session.currentSlide?.mediaKind == .video else { return .notVideoSlide }
        return nil
    }

    private func requireBackgroundAudioSource(_ workspaceID: UUID) -> WorkspaceCommandRejection? {
        guard workspaceExists(workspaceID) else { return .unknownWorkspace(workspaceID) }
        guard let session = outputs.preparedSession(workspace: workspaceID) else { return .emptyCurrent }
        guard session.backgroundAudioURL != nil else { return .noBackgroundAudio }
        return nil
    }

    private func isEditorPreviewSource(
        flow: PresentationFlowController?,
        controls: WorkspaceControlsPreviewState?
    ) -> Bool {
        (controls?.isEditorPreviewSource == true) || flow?.previewSource == .lyrics
    }

    private func preflightLoadPreviewToCurrent(_ workspaceID: UUID) -> WorkspaceCommandRejection? {
        guard workspaceExists(workspaceID) else { return .unknownWorkspace(workspaceID) }
        let flow = outputs.existingProgram(workspace: workspaceID)?.flow
        let controls = controlsPreviewState?(workspaceID)
        let isEditorPreview = isEditorPreviewSource(flow: flow, controls: controls)

        // Option A: editor-backed Preview requires open controls and an in-sync preview.
        if isEditorPreview, let controls {
            guard controls.isControlsOpen else { return .controlsClosed }
            guard controls.isEditorPreviewSynced else { return .editorPreviewOutOfSync }
        }

        guard let flow, flow.canLoadPreview, let document = flow.previewDocument, !document.isEmpty else {
            return .previewUnavailable
        }

        var sourceURLs = Set(flow.referencedFileURLs.map(\.standardizedFileURL))
        for url in document.sourceURLs { sourceURLs.insert(url.standardizedFileURL) }
        if let lyricsURL = flow.previewEditableLyricsURL() {
            sourceURLs.insert(lyricsURL.standardizedFileURL)
        }
        if isEditorPreview, let editorURL = controls?.editorSourceURL {
            sourceURLs.insert(editorURL.standardizedFileURL)
        }
        if !sourceURLs.isEmpty, let controls, !controls.isControlsOpen, !controls.hasSecurityScopedAccess {
            if requireSecurityScopeForFilePreview
                || !sourceURLs.allSatisfy({ FileManager.default.isReadableFile(atPath: $0.path) }) {
                return .controlsClosed
            }
        }
        for url in sourceURLs {
            if let problem = outputs.fileAdmissionProblem(for: url) {
                return .operationFailed(problem)
            }
        }
        return nil
    }

    private func workspaceSnapshot(record: OutputWorkspaceRecord, fallbackIndex: Int) -> WorkspaceStatusSnapshot {
        let workspaceID = record.id
        let program = outputs.existingProgram(workspace: workspaceID)
        let session = program?.session
        let flow = program?.flow
        let badge = badgeProvider?(workspaceID)
            ?? OutputWorkspaceTabBadge.allCases[fallbackIndex % OutputWorkspaceTabBadge.allCases.count]

        let currentSlide = session?.currentSlide
        let currentIndex = session.flatMap { s in s.currentSlideID.flatMap { s.slideIndex(for: $0) } }
        let currentDeck = WorkspaceStatusSnapshot.CurrentDeck(
            isPrepared: session != nil,
            slideCount: session?.slideCount ?? 0,
            currentSlideIndex: currentIndex,
            currentSlideTitle: currentSlide?.title,
            currentSlideMediaKind: currentSlide?.mediaKind,
            isPresenting: session?.isPresenting ?? false,
            areSlidesVisible: session?.areSlidesVisible ?? false,
            matchesAcceptedProgram: outputs.currentMatchesAcceptedProgram(workspace: workspaceID)
        )

        let previewSelectedIndex = flow.flatMap { f in f.previewSelectionID.flatMap { f.previewSlideIndex(for: $0) } }
        let preview = WorkspaceStatusSnapshot.Preview(
            slideCount: flow?.previewSlideCount ?? 0,
            selectedSlideIndex: previewSelectedIndex,
            isLoading: flow?.isPreviewLoading ?? false,
            canLoadToCurrent: flow?.canLoadPreview ?? false,
            error: flow?.previewLoadError,
            notice: flow?.previewLoadNotice
        )

        let video = WorkspaceStatusSnapshot.Video(
            isActive: currentSlide?.mediaKind == .video,
            state: .init(session?.playbackProgress.videoPlaybackState ?? .stopped),
            isPaused: session?.videoPaused ?? false,
            isMuted: session?.videoMuted ?? false,
            isLooping: session?.videoLoop ?? false,
            isFill: session?.videoFill ?? false,
            actionTitle: session?.videoPlaybackActionTitle ?? "Pause"
        )

        let visualState = outputs.backgroundVisualState(workspace: workspaceID)
        let backgroundVisual = WorkspaceStatusSnapshot.BackgroundVisual(
            hasAvailableVisual: visualState.hasAvailableVisual,
            isVisible: visualState.isVisible
        )

        let audioState: WorkspaceStatusSnapshot.BackgroundAudio.PlaybackState = {
            switch session?.backgroundAudioPlaybackState ?? .stopped {
            case .stopped: .stopped
            case .paused: .paused
            case .playing: .playing
            }
        }()
        let backgroundAudio = WorkspaceStatusSnapshot.BackgroundAudio(
            hasSource: session?.backgroundAudioURL != nil,
            sourceName: session?.backgroundAudioURL?.lastPathComponent,
            state: audioState,
            isLooping: session?.backgroundAudioLoop ?? true,
            volume: session?.backgroundAudioVolume ?? 1.0
        )

        let destinationSnapshots = outputs.destinations(workspace: workspaceID).map { row in
            let kind: WorkspaceStatusSnapshot.OutputDestination.Kind = {
                switch row.networkTechnology {
                case .ndi: .ndi
                case .omt: .omt
                case nil: .native
                }
            }()
            return WorkspaceStatusSnapshot.OutputDestination(
                id: row.id,
                name: row.name,
                kind: kind,
                profileID: row.profileID,
                profileKind: outputs.profile(for: row.id)?.kind,
                enabled: row.enabled,
                isOpen: outputs.isOpen(row.id),
                readiness: outputs.destinationReadiness(row),
                monitorName: row.monitor.map { outputs.displays.label(for: $0) },
                networkSourceName: row.networkSettings?.sourceName
            )
        }

        let playlistStore = outputs.playlistStore(workspace: workspaceID)
        let sidebarItemsByID = Dictionary(uniqueKeysWithValues: playlistStore.sidebarItems.map { ($0.id, $0) })
        let playlistItems = playlistStore.entries.map { entry -> WorkspaceStatusSnapshot.PlaylistItem in
            if let item = sidebarItemsByID[entry.id] {
                return WorkspaceStatusSnapshot.PlaylistItem(
                    entryID: entry.id,
                    title: item.title,
                    isAvailable: item.exists
                )
            }
            let title = URL(fileURLWithPath: entry.relativePath).lastPathComponent
            return WorkspaceStatusSnapshot.PlaylistItem(
                entryID: entry.id,
                title: title,
                isAvailable: playlistStore.resolvedURL(for: entry) != nil
            )
        }
        let playlist = WorkspaceStatusSnapshot.Playlist(
            items: playlistItems,
            cuedEntryID: playlistStore.cuedEntryID
        )

        return WorkspaceStatusSnapshot(
            workspaceID: workspaceID,
            name: record.name,
            badge: badge.rawValue,
            programPhase: WorkspaceProgramPhaseSnapshot(outputs.programPhase(workspace: workspaceID)),
            tabStatus: outputs.tabStatus(workspace: workspaceID),
            monitorAudioLocally: record.monitorAudioLocally,
            currentDeck: currentDeck,
            preview: preview,
            playlist: playlist,
            video: video,
            backgroundVisual: backgroundVisual,
            backgroundAudio: backgroundAudio,
            outputs: destinationSnapshots,
            issue: outputs.outputIssue(workspace: workspaceID)
        )
    }

    private static func integerSeconds(_ value: Double) -> Int {
        guard value.isFinite, value > 0 else { return 0 }
        return Int(floor(value))
    }
}

// MARK: - Discrete Snapshot Stream Subscription

@MainActor
private final class DiscreteStateSubscription<Value: Equatable & Sendable> {
    private weak var controlPlane: WorkspaceControlPlane?
    private let build: @MainActor () -> Value
    private let continuation: AsyncStream<Value>.Continuation
    private var coordinatorCancellables: Set<AnyCancellable> = []
    private var workspaceCancellables: [UUID: Set<AnyCancellable>] = [:]
    private var observedSessions: [UUID: ObjectIdentifier] = [:]
    private var playlistCancellables: [UUID: Set<AnyCancellable>] = [:]
    private var observedPlaylistStores: [UUID: ObjectIdentifier] = [:]
    private var lastValue: Value?
    private var refreshScheduled = false
    private var cancelled = false

    init(
        controlPlane: WorkspaceControlPlane,
        build: @escaping @MainActor () -> Value,
        continuation: AsyncStream<Value>.Continuation
    ) {
        self.controlPlane = controlPlane
        self.build = build
        self.continuation = continuation
        let outputs = controlPlane.outputs

        outputs.objectWillChange.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &coordinatorCancellables)
        outputs.profiles.$document.dropFirst().sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &coordinatorCancellables)
        outputs.profiles.$mode.dropFirst().sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &coordinatorCancellables)
        outputs.playlistCoordinatorDidChange.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &coordinatorCancellables)
        controlPlane.externalChanges?.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &coordinatorCancellables)

        refresh()
    }

    private func scheduleRefresh() {
        guard !cancelled, !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.refresh()
        }
    }

    private func refresh() {
        guard !cancelled, let controlPlane else { return }
        let next = build()
        reconcileWorkspaceObservers(outputs: controlPlane.outputs)
        guard next != lastValue else { return }
        lastValue = next
        continuation.yield(next)
    }

    private func reconcileWorkspaceObservers(outputs: OutputCoordinator) {
        let validIDs = Set(outputs.profiles.document.workspaces.map(\.id))
        for staleID in Array(workspaceCancellables.keys) where !validIDs.contains(staleID) {
            workspaceCancellables.removeValue(forKey: staleID)
            observedSessions.removeValue(forKey: staleID)
        }
        for staleID in Array(playlistCancellables.keys) where !validIDs.contains(staleID) {
            playlistCancellables.removeValue(forKey: staleID)
            observedPlaylistStores.removeValue(forKey: staleID)
        }
        for id in validIDs {
            if let store = outputs.existingPlaylistStore(workspace: id) {
                let storeID = ObjectIdentifier(store)
                if observedPlaylistStores[id] != storeID {
                    var playlistBag: Set<AnyCancellable> = []
                    store.objectWillChange.sink { [weak self] _ in
                        self?.scheduleRefresh()
                    }.store(in: &playlistBag)
                    playlistCancellables[id] = playlistBag
                    observedPlaylistStores[id] = storeID
                }
            } else {
                playlistCancellables.removeValue(forKey: id)
                observedPlaylistStores.removeValue(forKey: id)
            }

            // Strictly passive: only observe programs/sessions that already exist.
            guard let program = outputs.existingProgram(workspace: id) else { continue }
            let sessionID = program.session.map(ObjectIdentifier.init)
            if workspaceCancellables[id] != nil && observedSessions[id] == sessionID { continue }

            var bag: Set<AnyCancellable> = []
            program.flow.objectWillChange.sink { [weak self] _ in
                self?.scheduleRefresh()
            }.store(in: &bag)
            program.flow.previewSelection.objectWillChange.sink { [weak self] _ in
                self?.scheduleRefresh()
            }.store(in: &bag)
            if let session = program.session {
                session.objectWillChange.sink { [weak self] _ in
                    self?.scheduleRefresh()
                }.store(in: &bag)
                // Subscribe ONLY to discrete video playback state, never 4 Hz videoCurrentTime!
                session.playbackProgress.$videoPlaybackState.dropFirst().sink { [weak self] _ in
                    self?.scheduleRefresh()
                }.store(in: &bag)
            }
            workspaceCancellables[id] = bag
            observedSessions[id] = sessionID
        }
    }

    func cancel() {
        cancelled = true
        coordinatorCancellables.removeAll()
        workspaceCancellables.removeAll()
        observedSessions.removeAll()
        playlistCancellables.removeAll()
        observedPlaylistStores.removeAll()
    }
}
