import CryptoKit
import Foundation

nonisolated enum IdempotencyAuthScope: Hashable, Sendable {
    case bearerTokenHash(Data)
    case unauthenticatedLocalhost
}

nonisolated struct CommandExecutionOutput: Equatable, Sendable {
    let revision: UInt64
    let resolvedCommand: ControlPlaneCanonicalCommand
    let snapshot: ControlPlaneWireSnapshot
    let replayed: Bool
}

@MainActor
final class ControlPlaneWireAdapter {
    nonisolated static let apiVersion = 1
    nonisolated static let maxSlidesPerDeck = 500
    nonisolated static let idempotencyMaxEntries = 64
    nonisolated static let idempotencyTTLSeconds: TimeInterval = 30.0

    let controlPlane: WorkspaceControlPlane
    let serverInstanceId: UUID
    let appVersion: String

    private var revision: UInt64 = 0
    private var lastPublishedState: ControlPlaneWireState?

    private struct IdempotencyKey: Hashable {
        let scope: IdempotencyAuthScope
        let key: String
    }

    private struct IdempotencyEntry {
        let key: IdempotencyKey
        let request: ControlPlaneCommandRequest
        let resolvedCommand: ControlPlaneCanonicalCommand
        let timestamp: TimeInterval
    }

    private var idempotencyOrder: [IdempotencyEntry] = []
    private let nowProvider: () -> TimeInterval

    init(
        controlPlane: WorkspaceControlPlane,
        serverInstanceId: UUID = UUID(),
        appVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0",
        nowProvider: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.controlPlane = controlPlane
        self.serverInstanceId = serverInstanceId
        self.appVersion = appVersion
        self.nowProvider = nowProvider
    }

    // MARK: - Passive Snapshot & Streams

    func currentSnapshot() -> ControlPlaneWireSnapshot {
        publishIfChanged(buildWireState()).snapshot
    }

    func wireSnapshotStream() -> AsyncStream<ControlPlaneWireSnapshot> {
        let baseStream = controlPlane.makeObservedStream { [weak self] in
            self?.buildWireState()
        }
        return AsyncStream { continuation in
            let task = Task { @MainActor [weak self] in
                var lastYieldedRevision: UInt64?
                for await maybeState in baseStream {
                    guard let self, let state = maybeState else { break }
                    let (snapshot, _) = self.publishIfChanged(state)
                    if lastYieldedRevision != snapshot.revision {
                        lastYieldedRevision = snapshot.revision
                        continuation.yield(snapshot)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func workspaceSnapshot(target: WorkspaceTargetWire) -> Result<WorkspaceWireSnapshot, ControlPlaneWireRejection> {
        resolveTarget(target).flatMap { workspaceID in
            let snap = currentSnapshot()
            guard let ws = snap.workspaces.first(where: { $0.workspaceId == workspaceID }) else {
                return .failure(.unknownWorkspace(workspaceTarget: target.rawTargetString))
            }
            return .success(ws)
        }
    }

    func workspaceSlides(target: WorkspaceTargetWire) -> Result<WorkspaceSlidesWire, ControlPlaneWireRejection> {
        resolveTarget(target).map { workspaceID in
            let snap = currentSnapshot()
            let program = controlPlane.outputs.existingProgram(workspace: workspaceID)

            let currentDoc = program?.session?.presentationDocument
            let (currentSlides, currentTruncated) = Self.slideSummaries(from: currentDoc)

            let flow = program?.flow
            let previewDoc: PresentationDocument? = (flow?.isPreviewLoading == true) ? nil : flow?.previewDocument
            let (previewSlides, previewTruncated) = Self.slideSummaries(from: previewDoc)

            return WorkspaceSlidesWire(
                workspaceId: workspaceID,
                revision: snap.revision,
                current: currentSlides,
                currentTruncated: currentTruncated,
                preview: previewSlides,
                previewTruncated: previewTruncated
            )
        }
    }

    func workspaceProgress(target: WorkspaceTargetWire) -> Result<WorkspacePlaybackProgressWire, ControlPlaneWireRejection> {
        resolveTarget(target).flatMap { workspaceID in
            guard let progress = controlPlane.playbackProgress(workspace: workspaceID) else {
                return .failure(.unknownWorkspace(workspaceTarget: target.rawTargetString))
            }
            return .success(Self.wireProgress(from: progress))
        }
    }

    func resolveWorkspaceIDs(for targets: [WorkspaceTargetWire]?) -> [UUID] {
        guard let targets, !targets.isEmpty else {
            return controlPlane.outputs.profiles.document.workspaces.map(\.id)
        }
        var seen = Set<UUID>()
        var ids: [UUID] = []
        for target in targets {
            if case .success(let id) = resolveTarget(target), seen.insert(id).inserted {
                ids.append(id)
            }
        }
        return ids
    }

    func playbackProgressSnapshot(for workspaceIDs: [UUID]) -> [WorkspacePlaybackProgressWire] {
        workspaceIDs.compactMap { id in
            controlPlane.playbackProgress(workspace: id).map(Self.wireProgress(from:))
        }
    }

    // MARK: - Preflight & Execution

    func preflight(_ request: ControlPlaneCommandRequest) -> Result<ControlPlaneCanonicalCommand, ControlPlaneWireRejection> {
        resolveToCanonical(request).flatMap { canonical in
            let controlCmd = Self.toControlCommand(canonical)
            if let rejection = controlPlane.preflight(controlCmd.workspaceCommand) {
                return .failure(ControlPlaneWireRejection(rejection))
            }
            return .success(canonical)
        }
    }

    func execute(
        _ request: ControlPlaneCommandRequest,
        idempotencyScope: IdempotencyAuthScope,
        idempotencyKey: String?
    ) -> Result<CommandExecutionOutput, ControlPlaneWireRejection> {
        let now = nowProvider()
        pruneExpiredIdempotency(now: now)

        if let key = idempotencyKey {
            let cacheKey = IdempotencyKey(scope: idempotencyScope, key: key)
            if let idx = idempotencyOrder.firstIndex(where: { $0.key == cacheKey }) {
                let entry = idempotencyOrder[idx]
                if entry.request == request {
                    // Refresh LRU position without altering TTL timestamp
                    idempotencyOrder.remove(at: idx)
                    idempotencyOrder.append(entry)
                    let current = currentSnapshot()
                    return .success(CommandExecutionOutput(
                        revision: current.revision,
                        resolvedCommand: entry.resolvedCommand,
                        snapshot: current,
                        replayed: true
                    ))
                } else {
                    return .failure(.idempotencyKeyConflict)
                }
            }
        }

        // Ensure baseline state is captured before executing so no-op commands do not bump revision.
        _ = currentSnapshot()

        let resolvedResult = resolveToCanonical(request)
        guard case .success(let canonical) = resolvedResult else {
            if case .failure(let err) = resolvedResult { return .failure(err) }
            return .failure(.invalidArgument(message: "Unable to resolve command."))
        }

        let controlCmd = Self.toControlCommand(canonical)
        let domainResult = controlPlane.execute(controlCmd.workspaceCommand)
        switch domainResult {
        case .rejected(let rejection):
            return .failure(ControlPlaneWireRejection(rejection))
        case .executed:
            let after = currentSnapshot()
            if let key = idempotencyKey {
                recordIdempotency(
                    key: IdempotencyKey(scope: idempotencyScope, key: key),
                    request: request,
                    resolvedCommand: canonical,
                    now: now
                )
            }
            return .success(CommandExecutionOutput(
                revision: after.revision,
                resolvedCommand: canonical,
                snapshot: after,
                replayed: false
            ))
        }
    }

    // MARK: - Target & Sugar Resolution

    func resolveTarget(_ target: WorkspaceTargetWire) -> Result<UUID, ControlPlaneWireRejection> {
        let workspaces = controlPlane.outputs.profiles.document.workspaces
        switch target {
        case .primary:
            if workspaces.contains(where: { $0.id == OutputWorkspaceRecord.primaryID }) {
                return .success(OutputWorkspaceRecord.primaryID)
            }
            return .failure(.unknownWorkspace(workspaceTarget: "primary"))
        case .uuid(let id):
            if workspaces.contains(where: { $0.id == id }) {
                return .success(id)
            }
            return .failure(.unknownWorkspace(workspaceTarget: id.uuidString))
        case .slot(let index):
            let zeroBased = index - 1
            guard zeroBased >= 0 && zeroBased < workspaces.count else {
                return .failure(.unknownWorkspace(workspaceTarget: "slot:\(index)"))
            }
            return .success(workspaces[zeroBased].id)
        }
    }

    private func resolveToCanonical(
        _ request: ControlPlaneCommandRequest
    ) -> Result<ControlPlaneCanonicalCommand, ControlPlaneWireRejection> {
        switch request {
        case .show(let ws): return resolveTarget(ws).map { .show(workspaceId: $0) }
        case .startNetworkOutput(let dest): return .success(.startNetworkOutput(destinationId: dest))
        case .stop(let ws): return resolveTarget(ws).map { .stop(workspaceId: $0) }
        case .stopAllOutputs: return .success(.stopAllOutputs)
        case .hide(let ws): return resolveTarget(ws).map { .hide(workspaceId: $0) }
        case .clear(let ws): return resolveTarget(ws).map { .clear(workspaceId: $0) }
        case .toggleSlides(let ws): return resolveTarget(ws).map { .toggleSlides(workspaceId: $0) }
        case .nextSlide(let ws): return resolveTarget(ws).map { .nextSlide(workspaceId: $0) }
        case .previousSlide(let ws): return resolveTarget(ws).map { .previousSlide(workspaceId: $0) }
        case .selectSlide(let ws, let index): return resolveTarget(ws).map { .selectSlide(workspaceId: $0, index: index) }
        case .loadPreview(let ws): return resolveTarget(ws).map { .loadPreview(workspaceId: $0) }
        case .previewPlaylistEntry(let ws, let entryId): return resolveTarget(ws).map { .previewPlaylistEntry(workspaceId: $0, entryId: entryId) }
        case .selectPreviewSlide(let ws, let index): return resolveTarget(ws).map { .selectPreviewSlide(workspaceId: $0, index: index) }
        case .toggleVideoPlayback(let ws): return resolveTarget(ws).map { .toggleVideoPlayback(workspaceId: $0) }
        case .playVideo(let ws): return resolveTarget(ws).map { .playVideo(workspaceId: $0) }
        case .pauseVideo(let ws): return resolveTarget(ws).map { .pauseVideo(workspaceId: $0) }
        case .seekVideo(let ws, let seconds): return resolveTarget(ws).map { .seekVideo(workspaceId: $0, seconds: seconds) }
        case .setVideoMuted(let ws, let muted): return resolveTarget(ws).map { .setVideoMuted(workspaceId: $0, muted: muted) }
        case .setVideoLooping(let ws, let looping): return resolveTarget(ws).map { .setVideoLooping(workspaceId: $0, looping: looping) }
        case .setVideoFillMode(let ws, let fill): return resolveTarget(ws).map { .setVideoFillMode(workspaceId: $0, fill: fill) }
        case .toggleBackgroundVisual(let ws): return resolveTarget(ws).map { .toggleBackgroundVisual(workspaceId: $0) }
        case .setBackgroundVisualVisible(let ws, let visible): return resolveTarget(ws).map { .setBackgroundVisualVisible(workspaceId: $0, visible: visible) }
        case .clearBackgroundVisual(let ws): return resolveTarget(ws).map { .clearBackgroundVisual(workspaceId: $0) }
        case .toggleBackgroundAudio(let ws): return resolveTarget(ws).map { .toggleBackgroundAudio(workspaceId: $0) }
        case .playBackgroundAudio(let ws): return resolveTarget(ws).map { .playBackgroundAudio(workspaceId: $0) }
        case .pauseBackgroundAudio(let ws): return resolveTarget(ws).map { .pauseBackgroundAudio(workspaceId: $0) }
        case .stopBackgroundAudio(let ws): return resolveTarget(ws).map { .stopBackgroundAudio(workspaceId: $0) }
        case .setBackgroundAudioLooping(let ws, let looping): return resolveTarget(ws).map { .setBackgroundAudioLooping(workspaceId: $0, looping: looping) }
        case .seekBackgroundAudio(let ws, let seconds): return resolveTarget(ws).map { .seekBackgroundAudio(workspaceId: $0, seconds: seconds) }
        case .setBackgroundAudioVolume(let ws, let volume): return resolveTarget(ws).map { .setBackgroundAudioVolume(workspaceId: $0, volume: volume) }
        case .clearBackgroundAudio(let ws): return resolveTarget(ws).map { .clearBackgroundAudio(workspaceId: $0) }
        case .clearAllLayers(let ws): return resolveTarget(ws).map { .clearAllLayers(workspaceId: $0) }
        case .setMonitorAudioLocally(let ws, let enabled): return resolveTarget(ws).map { .setMonitorAudioLocally(workspaceId: $0, enabled: enabled) }
        case .setGlobalBackgroundAudioDestination(let dest): return .success(.setGlobalBackgroundAudioDestination(destinationId: dest))
        case .openNativeOutput(let dest): return .success(.openNativeOutput(destinationId: dest))
        case .openConfidence(let dest): return .success(.openConfidence(destinationId: dest))
        case .closeOutput(let dest): return .success(.closeOutput(destinationId: dest))
        case .moveOutput(let dest, let toWs): return resolveTarget(toWs).map { .moveOutput(destinationId: dest, toWorkspaceId: $0) }
        case .dismissIssue(let ws): return resolveTarget(ws).map { .dismissIssue(workspaceId: $0) }
        case .sugar(let sugar): return resolveSugar(sugar)
        }
    }

    private func resolveSugar(
        _ sugar: ControlPlaneCommandSugar
    ) -> Result<ControlPlaneCanonicalCommand, ControlPlaneWireRejection> {
        let outputs = controlPlane.outputs
        switch sugar {
        case .adjustBackgroundAudioVolume(let ws, let delta):
            return resolveTarget(ws).flatMap { id in
                guard let session = outputs.preparedSession(workspace: id) else { return .failure(.emptyCurrent) }
                guard delta.isFinite else { return .failure(.invalidArgument(message: "Volume delta must be finite.")) }
                guard outputs.profiles.isEditable else { return .failure(.recoveryModeActive) }
                let clamped = min(1.0, max(0.0, session.backgroundAudioVolume + delta))
                return .success(.setBackgroundAudioVolume(workspaceId: id, volume: clamped))
            }

        case .stepVideoSeek(let ws, let deltaSeconds):
            return resolveTarget(ws).flatMap { id in
                guard let session = outputs.preparedSession(workspace: id), !session.isEmpty else { return .failure(.emptyCurrent) }
                guard session.currentSlide?.mediaKind == .video else { return .failure(.notVideoSlide) }
                guard deltaSeconds.isFinite else { return .failure(.invalidArgument(message: "Seek delta must be finite.")) }
                let duration = session.videoDuration
                guard duration.isFinite, duration > 0 else {
                    return .failure(.operationFailed(message: "Media duration is not available yet."))
                }
                let current = session.videoCurrentTime.isFinite ? session.videoCurrentTime : 0
                let clamped = min(duration, max(0.0, current + deltaSeconds))
                return .success(.seekVideo(workspaceId: id, seconds: clamped))
            }

        case .stepBackgroundAudioSeek(let ws, let deltaSeconds):
            return resolveTarget(ws).flatMap { id in
                guard let session = outputs.preparedSession(workspace: id) else { return .failure(.emptyCurrent) }
                guard session.backgroundAudioURL != nil else { return .failure(.noBackgroundAudio) }
                guard deltaSeconds.isFinite else { return .failure(.invalidArgument(message: "Seek delta must be finite.")) }
                let duration = session.backgroundAudioDuration
                guard duration.isFinite, duration > 0 else {
                    return .failure(.operationFailed(message: "Media duration is not available yet."))
                }
                let current = session.backgroundAudioCurrentTime.isFinite ? session.backgroundAudioCurrentTime : 0
                let clamped = min(duration, max(0.0, current + deltaSeconds))
                return .success(.seekBackgroundAudio(workspaceId: id, seconds: clamped))
            }

        case .stepPreviewSlide(let ws, let delta):
            return resolveTarget(ws).flatMap { id in
                guard let flow = outputs.existingProgram(workspace: id)?.flow,
                      !flow.isPreviewLoading,
                      let doc = flow.previewDocument,
                      !doc.isEmpty else {
                    return .failure(.previewUnavailable)
                }
                let count = doc.slideCount
                let currentIndex = flow.previewSelectionID.flatMap { flow.previewSlideIndex(for: $0) }
                let nextIndex: Int
                if let currentIndex {
                    nextIndex = min(count - 1, max(0, currentIndex + delta))
                } else {
                    nextIndex = delta >= 0 ? 0 : (count - 1)
                }
                return .success(.selectPreviewSlide(workspaceId: id, index: nextIndex))
            }

        case .stepPlaylistEntry(let ws, let delta):
            return resolveTarget(ws).flatMap { id in
                if case .open(editor: .dirty, _) = controlPlane.controlsState(workspace: id).lifecycle {
                    return .failure(.editorHasUnsavedChanges)
                }
                let store = outputs.playlistStore(workspace: id)
                guard !store.entries.isEmpty else { return .failure(.previewUnavailable) }
                let baseEntryID = outputs.pendingRemoteCue(workspace: id)?.entryID ?? store.cuedEntryID
                let nextIndex: Int
                if let baseEntryID, let currentIdx = store.entries.firstIndex(where: { $0.id == baseEntryID }) {
                    nextIndex = min(store.entries.count - 1, max(0, currentIdx + delta))
                } else {
                    nextIndex = delta >= 0 ? 0 : (store.entries.count - 1)
                }
                return .success(.previewPlaylistEntry(workspaceId: id, entryId: store.entries[nextIndex].id))
            }

        case .toggleVideoMute(let ws):
            return resolveTarget(ws).flatMap { id in
                guard let session = outputs.preparedSession(workspace: id), !session.isEmpty else { return .failure(.emptyCurrent) }
                guard session.currentSlide?.mediaKind == .video else { return .failure(.notVideoSlide) }
                return .success(.setVideoMuted(workspaceId: id, muted: !session.videoMuted))
            }

        case .toggleVideoLoop(let ws):
            return resolveTarget(ws).flatMap { id in
                guard let session = outputs.preparedSession(workspace: id), !session.isEmpty else { return .failure(.emptyCurrent) }
                guard session.currentSlide?.mediaKind == .video else { return .failure(.notVideoSlide) }
                return .success(.setVideoLooping(workspaceId: id, looping: !session.videoLoop))
            }

        case .toggleVideoFill(let ws):
            return resolveTarget(ws).flatMap { id in
                guard let session = outputs.preparedSession(workspace: id), !session.isEmpty else { return .failure(.emptyCurrent) }
                guard session.currentSlide?.mediaKind == .video else { return .failure(.notVideoSlide) }
                return .success(.setVideoFillMode(workspaceId: id, fill: !session.videoFill))
            }

        case .toggleBackgroundAudioLoop(let ws):
            return resolveTarget(ws).flatMap { id in
                guard let session = outputs.preparedSession(workspace: id) else { return .failure(.emptyCurrent) }
                guard session.backgroundAudioURL != nil else { return .failure(.noBackgroundAudio) }
                guard outputs.profiles.isEditable else { return .failure(.recoveryModeActive) }
                return .success(.setBackgroundAudioLooping(workspaceId: id, looping: !session.backgroundAudioLoop))
            }

        case .toggleMonitorAudioLocally(let ws):
            return resolveTarget(ws).flatMap { id in
                guard outputs.profiles.isEditable else { return .failure(.recoveryModeActive) }
                let current = outputs.profiles.document.workspaces.first(where: { $0.id == id })?.monitorAudioLocally ?? true
                return .success(.setMonitorAudioLocally(workspaceId: id, enabled: !current))
            }
        }
    }

    // MARK: - Exhaustive 39-Case Bidirectional Mapping

    nonisolated static func toControlCommand(_ canonical: ControlPlaneCanonicalCommand) -> WorkspaceCommand.ControlCommand {
        switch canonical {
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
        case .loadPreview(let id): .loadPreview(workspaceID: id)
        case .previewPlaylistEntry(let id, let entryId): .previewPlaylistEntry(workspaceID: id, entryID: entryId)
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
        case .moveOutput(let id, let toId): .moveOutput(destinationID: id, toWorkspaceID: toId)
        case .dismissIssue(let id): .dismissIssue(workspaceID: id)
        }
    }

    nonisolated static func fromControlCommand(_ command: WorkspaceCommand.ControlCommand) -> ControlPlaneCanonicalCommand {
        switch command {
        case .show(let id): .show(workspaceId: id)
        case .startNetworkOutput(let id): .startNetworkOutput(destinationId: id)
        case .stop(let id): .stop(workspaceId: id)
        case .stopAllOutputs: .stopAllOutputs
        case .hide(let id): .hide(workspaceId: id)
        case .clear(let id): .clear(workspaceId: id)
        case .toggleSlides(let id): .toggleSlides(workspaceId: id)
        case .nextSlide(let id): .nextSlide(workspaceId: id)
        case .previousSlide(let id): .previousSlide(workspaceId: id)
        case .selectSlide(let id, let index): .selectSlide(workspaceId: id, index: index)
        case .loadPreview(let id): .loadPreview(workspaceId: id)
        case .previewPlaylistEntry(let id, let entryID): .previewPlaylistEntry(workspaceId: id, entryId: entryID)
        case .selectPreviewSlide(let id, let index): .selectPreviewSlide(workspaceId: id, index: index)
        case .toggleVideoPlayback(let id): .toggleVideoPlayback(workspaceId: id)
        case .playVideo(let id): .playVideo(workspaceId: id)
        case .pauseVideo(let id): .pauseVideo(workspaceId: id)
        case .seekVideo(let id, let seconds): .seekVideo(workspaceId: id, seconds: seconds)
        case .setVideoMuted(let id, let muted): .setVideoMuted(workspaceId: id, muted: muted)
        case .setVideoLooping(let id, let looping): .setVideoLooping(workspaceId: id, looping: looping)
        case .setVideoFillMode(let id, let fill): .setVideoFillMode(workspaceId: id, fill: fill)
        case .toggleBackgroundVisual(let id): .toggleBackgroundVisual(workspaceId: id)
        case .setBackgroundVisualVisible(let id, let visible): .setBackgroundVisualVisible(workspaceId: id, visible: visible)
        case .clearBackgroundVisual(let id): .clearBackgroundVisual(workspaceId: id)
        case .toggleBackgroundAudio(let id): .toggleBackgroundAudio(workspaceId: id)
        case .playBackgroundAudio(let id): .playBackgroundAudio(workspaceId: id)
        case .pauseBackgroundAudio(let id): .pauseBackgroundAudio(workspaceId: id)
        case .stopBackgroundAudio(let id): .stopBackgroundAudio(workspaceId: id)
        case .setBackgroundAudioLooping(let id, let looping): .setBackgroundAudioLooping(workspaceId: id, looping: looping)
        case .seekBackgroundAudio(let id, let seconds): .seekBackgroundAudio(workspaceId: id, seconds: seconds)
        case .setBackgroundAudioVolume(let id, let volume): .setBackgroundAudioVolume(workspaceId: id, volume: volume)
        case .clearBackgroundAudio(let id): .clearBackgroundAudio(workspaceId: id)
        case .clearAllLayers(let id): .clearAllLayers(workspaceId: id)
        case .setMonitorAudioLocally(let id, let enabled): .setMonitorAudioLocally(workspaceId: id, enabled: enabled)
        case .setGlobalBackgroundAudioDestination(let id): .setGlobalBackgroundAudioDestination(destinationId: id)
        case .openNativeOutput(let id): .openNativeOutput(destinationId: id)
        case .openConfidence(let id): .openConfidence(destinationId: id)
        case .closeOutput(let id): .closeOutput(destinationId: id)
        case .moveOutput(let id, let toID): .moveOutput(destinationId: id, toWorkspaceId: toID)
        case .dismissIssue(let id): .dismissIssue(workspaceId: id)
        }
    }

    // MARK: - Wire State Projection

    private func publishIfChanged(_ state: ControlPlaneWireState) -> (snapshot: ControlPlaneWireSnapshot, changed: Bool) {
        if let last = lastPublishedState, last == state {
            return (ControlPlaneWireSnapshot(state: state, revision: revision), false)
        }
        revision &+= 1
        lastPublishedState = state
        return (ControlPlaneWireSnapshot(state: state, revision: revision), true)
    }

    func buildWireState() -> ControlPlaneWireState {
        let outputs = controlPlane.outputs
        let document = outputs.profiles.document
        let workspaces = document.workspaces.enumerated().map { index, record in
            buildWorkspaceWire(record: record, fallbackIndex: index)
        }
        return ControlPlaneWireState(
            apiVersion: Self.apiVersion,
            serverInstanceId: serverInstanceId,
            isInRecoveryMode: !outputs.profiles.isEditable,
            recoveryNotice: outputs.profiles.recoveryNotice,
            globalBackgroundAudioDestinationId: document.backgroundAudioDestinationID,
            isAnyOutputRunning: outputs.isRunning,
            capabilities: GlobalCapabilitiesWire(
                canStopAllOutputs: controlPlane.preflight(.stopAllOutputs) == nil
            ),
            workspaces: workspaces
        )
    }

    private func buildWorkspaceWire(record: OutputWorkspaceRecord, fallbackIndex: Int) -> WorkspaceWireSnapshot {
        let outputs = controlPlane.outputs
        let id = record.id
        let program = outputs.existingProgram(workspace: id)
        let session = program?.session
        let flow = program?.flow
        let badge = controlPlane.badge(workspace: id, fallbackIndex: fallbackIndex)

        // Current deck
        let currentDoc = session?.presentationDocument
        let slideCount = session?.slideCount ?? 0
        let currentIndex = session.flatMap { s in s.currentSlideID.flatMap { s.slideIndex(for: $0) } }
        let currentSlide = session?.currentSlide
        let nextSlideTitle: String? = {
            guard let idx = currentIndex, idx + 1 < slideCount, let currentDoc else { return nil }
            return currentDoc.slide(at: idx + 1).title
        }()
        let currentDeck = CurrentDeckWire(
            isPrepared: session != nil,
            slideCount: slideCount,
            currentSlideIndex: currentIndex,
            currentSlideTitle: currentSlide?.title,
            nextSlideTitle: nextSlideTitle,
            currentSlideMediaKind: currentSlide.map { SlideMediaKindWire($0.mediaKind) },
            deckFingerprint: Self.deckFingerprint(for: currentDoc),
            matchesAcceptedProgram: outputs.currentMatchesAcceptedProgram(workspace: id)
        )

        // Preview
        let previewSelectedIndex = flow.flatMap { f in f.previewSelectionID.flatMap { f.previewSlideIndex(for: $0) } }
        let loadPreviewRejection = controlPlane.preflightLoadPreview(workspace: id)
        let preview: PreviewWire = {
            if flow?.isPreviewLoading == true {
                return .loading(selectedSlideIndex: previewSelectedIndex)
            }
            if let error = flow?.previewLoadError {
                return .failed(message: error)
            }
            guard let doc = flow?.previewDocument, !doc.isEmpty,
                  let fp = Self.deckFingerprint(for: doc) else {
                return .idle
            }
            if let rejection = loadPreviewRejection {
                let reason: PreviewBlockReasonWire = {
                    switch rejection {
                    case .controlsClosed: return .controlsClosed
                    case .editorPreviewOutOfSync: return .editorPreviewOutOfSync
                    case .operationFailed(let message): return .fileAdmissionBlocked(message: message)
                    default: return .previewUnavailable
                    }
                }()
                return .blocked(
                    reason: reason,
                    slideCount: doc.slideCount,
                    selectedSlideIndex: previewSelectedIndex,
                    deckFingerprint: fp,
                    notice: flow?.previewLoadNotice
                )
            }
            return .ready(
                slideCount: doc.slideCount,
                selectedSlideIndex: previewSelectedIndex,
                deckFingerprint: fp,
                notice: flow?.previewLoadNotice
            )
        }()

        // Playlist
        let playlistStore = outputs.playlistStore(workspace: id)
        let sidebarItemsByID = Dictionary(uniqueKeysWithValues: playlistStore.sidebarItems.map { ($0.id, $0) })
        let playlistItems = playlistStore.entries.map { entry -> PlaylistItemWire in
            if let item = sidebarItemsByID[entry.id] {
                return PlaylistItemWire(entryId: entry.id, title: item.title, isAvailable: item.exists)
            }
            let title = URL(fileURLWithPath: entry.relativePath).lastPathComponent
            return PlaylistItemWire(
                entryId: entry.id,
                title: title,
                isAvailable: playlistStore.resolvedURL(for: entry) != nil
            )
        }
        let playlist = PlaylistWire(
            items: playlistItems,
            cuedEntryId: playlistStore.cuedEntryID,
            pendingEntryId: outputs.pendingRemoteCue(workspace: id)?.entryID
        )

        // Video
        let video: VideoWire = {
            guard let session, currentSlide?.mediaKind == .video else { return .inactive }
            let playback: VideoPlaybackWire
            if outputs.isSeekingProgramVideo(workspace: id) {
                playback = .seeking
            } else {
                switch session.playbackProgress.videoPlaybackState {
                case .stopped: playback = .stopped
                case .waiting: playback = .waiting
                case .playing: playback = .playing
                case .paused: playback = .paused
                case .ended: playback = .ended
                case .failed(let reason): playback = .failed(reason: reason)
                }
            }
            return .active(
                playback: playback,
                userPaused: session.videoPaused,
                muted: session.videoMuted,
                looping: session.videoLoop,
                fill: session.videoFill
            )
        }()

        // Background visual
        let backgroundVisual: BackgroundVisualWire = {
            switch outputs.backgroundVisualState(workspace: id) {
            case .none: .none
            case .profileOwned(let visible): .profileOwned(visible: visible)
            case .sessionFallback(_, let visible): .sessionFallback(visible: visible)
            }
        }()

        // Background audio
        let backgroundAudio: BackgroundAudioWire = {
            guard let session, let url = session.backgroundAudioURL else { return .none }
            let playback: BackgroundAudioPlaybackWire = {
                switch session.backgroundAudioPlaybackState {
                case .stopped: .stopped
                case .paused: .paused
                case .playing: .playing
                }
            }()
            return .loaded(
                name: url.lastPathComponent,
                playback: playback,
                looping: session.backgroundAudioLoop,
                volume: session.backgroundAudioVolume
            )
        }()

        // Outputs
        let outputDestinations = outputs.destinations(workspace: id).map { row -> OutputDestinationWire in
            let isOpen = outputs.isOpen(row.id)
            let transport: DestinationTransportWire = {
                switch row.networkTechnology {
                case .ndi: .ndi(sourceName: row.networkSettings?.sourceName ?? row.name)
                case .omt: .omt(sourceName: row.networkSettings?.sourceName ?? row.name)
                case nil: .native(monitorName: row.monitor.map { outputs.displays.label(for: $0) })
                }
            }()
            let caps = DestinationCapabilitiesWire(
                canStartNetwork: !isOpen && controlPlane.preflight(.startNetworkOutput(destinationID: row.id)) == nil,
                canOpenNative: !isOpen && controlPlane.preflight(.openNativeOutput(destinationID: row.id)) == nil,
                canOpenConfidence: !isOpen && controlPlane.preflight(.openConfidence(destinationID: row.id)) == nil,
                canClose: controlPlane.preflight(.closeOutput(destinationID: row.id)) == nil
            )
            return OutputDestinationWire(
                id: row.id,
                name: row.name,
                profileId: row.profileID,
                profileKind: outputs.profile(for: row.id).map { OutputProfileKindWire($0.kind) },
                enabled: row.enabled,
                readiness: outputs.destinationReadiness(row),
                transport: transport,
                capabilities: caps
            )
        }

        // Structured issues & network blank
        let issues = outputs.structuredIssues(workspace: id).map {
            WorkspaceIssueWire(reason: $0.reason, destinationId: $0.destinationID, message: $0.message)
        }
        let isBlankOnNetworkOutput = outputs.isNetworkOutputBlank(workspace: id)

        // Capabilities
        let controlsState = controlPlane.controlsState(workspace: id)
        let capabilities = WorkspaceCapabilitiesWire(
            canShow: controlPlane.preflight(.show(workspaceID: id)) == nil,
            canHide: controlPlane.preflight(.hide(workspaceID: id)) == nil,
            canClear: controlPlane.preflight(.clear(workspaceID: id)) == nil,
            canToggleSlides: controlPlane.preflight(.toggleSlides(workspaceID: id)) == nil,
            canStop: controlPlane.preflight(.stop(workspaceID: id)) == nil,
            canNextSlide: controlPlane.preflight(.nextSlide(workspaceID: id)) == nil,
            canPreviousSlide: controlPlane.preflight(.previousSlide(workspaceID: id)) == nil,
            canLoadPreview: loadPreviewRejection == nil,
            canToggleVideoPlayback: controlPlane.preflight(.toggleVideoPlayback(workspaceID: id)) == nil,
            canToggleBackgroundVisual: controlPlane.preflight(.toggleBackgroundVisual(workspaceID: id)) == nil,
            canClearBackgroundVisual: controlPlane.preflight(.clearBackgroundVisual(workspaceID: id)) == nil,
            canToggleBackgroundAudio: controlPlane.preflight(.toggleBackgroundAudio(workspaceID: id)) == nil,
            canStopBackgroundAudio: controlPlane.preflight(.stopBackgroundAudio(workspaceID: id)) == nil,
            canClearBackgroundAudio: controlPlane.preflight(.clearBackgroundAudio(workspaceID: id)) == nil,
            canClearAllLayers: controlPlane.preflight(.clearAllLayers(workspaceID: id)) == nil,
            canDismissIssue: !issues.isEmpty,
            canCuePlaylist: !controlsState.hasUnsavedEditorChanges && !playlistItems.isEmpty
        )

        return WorkspaceWireSnapshot(
            workspaceId: id,
            name: record.name,
            badge: badge.rawValue,
            monitorAudioLocally: record.monitorAudioLocally,
            programPhase: ProgramPhaseWire(outputs.programPhase(workspace: id)),
            currentDeck: currentDeck,
            preview: preview,
            playlist: playlist,
            video: video,
            backgroundVisual: backgroundVisual,
            backgroundAudio: backgroundAudio,
            outputs: outputDestinations,
            issues: issues,
            isBlankOnNetworkOutput: isBlankOnNetworkOutput,
            capabilities: capabilities
        )
    }

    // MARK: - Helpers

    nonisolated static func deckFingerprint(for document: PresentationDocument?) -> String? {
        guard let document, !document.isEmpty else { return nil }
        var hasher = SHA256()
        for index in 0..<document.slideCount {
            let slide = document.slide(at: index)
            let line = "\(index):\(slide.id.uuidString):\(slide.title):\(slide.mediaKind.rawValue)\n"
            hasher.update(data: Data(line.utf8))
        }
        let digest = hasher.finalize()
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func slideSummaries(from document: PresentationDocument?) -> ([SlideSummaryWire], Bool) {
        guard let document, !document.isEmpty else { return ([], false) }
        let total = document.slideCount
        let limit = min(total, maxSlidesPerDeck)
        var items: [SlideSummaryWire] = []
        items.reserveCapacity(limit)
        for index in 0..<limit {
            let slide = document.slide(at: index)
            items.append(SlideSummaryWire(
                index: index,
                title: slide.title,
                mediaKind: SlideMediaKindWire(slide.mediaKind)
            ))
        }
        return (items, total > maxSlidesPerDeck)
    }

    nonisolated static func wireProgress(from progress: WorkspacePlaybackProgress) -> WorkspacePlaybackProgressWire {
        WorkspacePlaybackProgressWire(
            workspaceId: progress.workspaceID,
            videoCurrentSeconds: progress.videoCurrentSeconds,
            videoDurationSeconds: progress.videoDurationSeconds,
            backgroundAudioCurrentSeconds: progress.backgroundAudioCurrentSeconds,
            backgroundAudioDurationSeconds: progress.backgroundAudioDurationSeconds
        )
    }

    private func pruneExpiredIdempotency(now: TimeInterval) {
        idempotencyOrder.removeAll { now - $0.timestamp > Self.idempotencyTTLSeconds }
    }

    private func recordIdempotency(
        key: IdempotencyKey,
        request: ControlPlaneCommandRequest,
        resolvedCommand: ControlPlaneCanonicalCommand,
        now: TimeInterval
    ) {
        idempotencyOrder.removeAll { $0.key == key }
        idempotencyOrder.append(IdempotencyEntry(
            key: key,
            request: request,
            resolvedCommand: resolvedCommand,
            timestamp: now
        ))
        while idempotencyOrder.count > Self.idempotencyMaxEntries {
            idempotencyOrder.removeFirst()
        }
    }
}
