import AppKit
import AVFoundation
import Combine

nonisolated enum OutputReadiness: String, Codable, Sendable {
    case closed, ready, starting, stopping, publishing, sending, displayMissing, unavailable, unsupported
    var title: String {
        switch self {
        case .closed: "Stopped"
        case .ready: "Open"
        case .starting: "Starting"
        case .stopping: "Stopping"
        case .publishing: "Publishing · No receivers"
        case .sending: "Sending"
        case .displayMissing: "Monitor unavailable"
        case .unavailable: "Unavailable"
        case .unsupported: "Not supported"
        }
    }
}

nonisolated enum WorkspaceBackgroundVisualState: Equatable, Sendable {
    case none
    case profileOwned(visible: Bool)
    case sessionFallback(url: URL, visible: Bool)

    var hasAvailableVisual: Bool {
        switch self {
        case .none:
            return false
        case .profileOwned:
            return true
        case .sessionFallback(let url, _):
            return FileManager.default.fileExists(atPath: url.path)
        }
    }

    var isVisible: Bool {
        switch self {
        case .none:
            return false
        case .profileOwned(let visible):
            return visible
        case .sessionFallback(let url, let visible):
            return visible && FileManager.default.fileExists(atPath: url.path)
        }
    }
}

/// Destinations and their native/helper lifetimes belong to the app. Accepted
/// program state, action ordering and playback belong to a durable workspace.
@MainActor
final class OutputCoordinator: ObservableObject {
    struct FileRemovalReservation: Equatable {
        let id: UUID
        let requesterWorkspaceID: UUID
        let url: URL
    }
    enum FileRemovalAdmission {
        case admitted(FileRemovalReservation)
        case blocked(String)
    }
    enum FileAcquisitionAdmission: Equatable {
        case allowed
        case deferred(UUID)
        case removed
    }
    @MainActor
    private final class FileRemovalFence {
        private enum State {
            case idle
            case removing(reservation: FileRemovalReservation, matches: (URL) -> Bool)
        }

        /// A request retains its own successful-removal fences only until its
        /// asynchronous completion or cancellation releases the returned guard.
        private final class Ticket {
            let knownURL: URL?
            var completedRemovals: [(URL) -> Bool] = []
            init(knownURL: URL?) { self.knownURL = knownURL }
        }

        private final class WeakTicket {
            weak var value: Ticket?
            init(_ value: Ticket) { self.value = value }
        }

        private var state: State = .idle
        private var tickets: [WeakTicket] = []

        var isRemoving: Bool {
            if case .removing = state { return true }
            return false
        }

        var referencedFileURLs: Set<URL> {
            var urls: Set<URL> = []
            for ticket in tickets.compactMap(\.value) {
                if let url = ticket.knownURL { urls.insert(url) }
            }
            return urls
        }

        func admissionProblem(for url: URL) -> String? {
            guard case .removing(_, let matches) = state, matches(url) else { return nil }
            return "This file is being moved to the Trash. Wait for that operation to finish."
        }

        func begin(at url: URL, requesterWorkspaceID: UUID, matches: @escaping (URL) -> Bool) -> FileRemovalReservation? {
            guard case .idle = state else { return nil }
            let reservation = FileRemovalReservation(id: UUID(), requesterWorkspaceID: requesterWorkspaceID, url: url)
            state = .removing(reservation: reservation, matches: matches)
            return reservation
        }

        func finish(_ reservation: FileRemovalReservation, removed: Bool, resultingURL: URL?) -> ((URL) -> Bool)? {
            guard case .removing(let active, let sourceMatches) = state, active == reservation else { return nil }
            let trashURL = resultingURL?.standardizedFileURL
            let completedMatches: (URL) -> Bool = { url in
                sourceMatches(url) || trashURL.map { $0 == url.standardizedFileURL } == true
            }
            tickets.removeAll { $0.value == nil }
            if removed {
                // Publish to every still-pending request before reopening admission.
                // Newly created requests afterward inherit no removal history.
                for ticket in tickets.compactMap(\.value) {
                    ticket.completedRemovals.append(completedMatches)
                }
            }
            state = .idle
            return completedMatches
        }

        func makeAcquisitionGuard(for knownURL: URL? = nil) -> (URL) -> FileAcquisitionAdmission {
            tickets.removeAll { $0.value == nil }
            let ticket = Ticket(knownURL: knownURL?.standardizedFileURL)
            tickets.append(WeakTicket(ticket))
            return { [weak self, ticket] url in
                guard let self else { return .removed }
                if ticket.completedRemovals.contains(where: { matches in
                    matches(url) || ticket.knownURL.map(matches) == true
                }) { return .removed }
                guard case .removing(let reservation, let matches) = self.state else { return .allowed }
                if ticket.knownURL == nil || matches(url) || ticket.knownURL.map(matches) == true {
                    return .deferred(reservation.id)
                }
                return .allowed
            }
        }
    }
    struct FileRemovalOutcome: Equatable {
        let finished: Bool
        let remainingPendingPreviewURLsByWorkspace: [UUID: [URL]]
    }
    private struct OpenNativeOutput {
        let driver: any OutputDestinationDriving
        let target: ProjectionMonitorTarget
    }
    private struct WorkspaceIssue: Equatable {
        let message: String
        let reason: IssueReason
    }
    @MainActor
    private final class ConfidenceStandbyController {
        enum StandbyState: Equatable {
            case eligible
            case suppressed
            case openAutomatic
            case openExplicit
        }

        enum ScheduleState: Equatable {
            case idle
            case scheduled(explicit: Set<UUID>)
        }

        struct ProfileReconciliation {
            let cancelledOwners: Set<UUID>
            let explicitStandbyIDs: Set<UUID>
            let automaticRetiredIDs: Set<UUID>
        }

        private var configurations: [OutputDestinationConfiguration]
        private var confidenceDestinationIDs: Set<UUID>
        private var states: [UUID: StandbyState] = [:]
        private var scheduleState: ScheduleState = .idle
        private var workspaceReady = false

        init(document: OutputProfileDocument, profile: (UUID) -> OutputProfile?) {
            configurations = document.destinations
            confidenceDestinationIDs = Set(document.destinations.filter { profile($0.profileID)?.kind == .confidence }.map(\.id))
        }

        func state(for id: UUID) -> StandbyState {
            states[id] ?? .eligible
        }

        func markWorkspaceReady() {
            workspaceReady = true
        }

        func markExplicitOpen(_ id: UUID) {
            states[id] = .openExplicit
        }

        func markAutomaticOpen(_ id: UUID) {
            states[id] = .openAutomatic
        }

        func suppress(_ id: UUID) {
            states[id] = .suppressed
        }

        func clearOpenIfNotSuppressed(_ id: UUID) {
            if states[id] == .openAutomatic || states[id] == .openExplicit {
                states[id] = .eligible
            }
        }

        func reconcileProfiles(
            document: OutputProfileDocument,
            profile: (UUID) -> OutputProfile?,
            openIDs: [UUID],
            isProgramActive: (UUID) -> Bool
        ) -> ProfileReconciliation {
            let previous = configurations
            configurations = document.destinations
            let previousConfidence = confidenceDestinationIDs
            confidenceDestinationIDs = Set(configurations.filter { profile($0.profileID)?.kind == .confidence }.map(\.id))

            var cancelledOwners: Set<UUID> = []
            for old in previous where old.enabled {
                let next = configurations.first { $0.id == old.id }
                if next == nil || next?.enabled == false || next?.workspaceID != old.workspaceID || next?.monitor != old.monitor {
                    if let owner = old.workspaceID { cancelledOwners.insert(owner) }
                }
            }

            let currentIDs = Set(configurations.map(\.id))
            states = states.filter { currentIDs.contains($0.key) }

            var explicitStandbyIDs: Set<UUID> = []
            for row in configurations where row.enabled {
                let old = previous.first { $0.id == row.id }
                if old?.enabled != true || old?.monitor != row.monitor || old?.workspaceID != row.workspaceID
                    || (!previousConfidence.contains(row.id) && confidenceDestinationIDs.contains(row.id)) {
                    if states[row.id] == .suppressed { states[row.id] = .eligible }
                    if row.isMonitorDestination, confidenceDestinationIDs.contains(row.id) {
                        explicitStandbyIDs.insert(row.id)
                    }
                }
            }

            var automaticRetiredIDs: Set<UUID> = []
            for id in openIDs {
                if states[id] == .openAutomatic, previousConfidence.contains(id), !confidenceDestinationIDs.contains(id),
                   let owner = configurations.first(where: { $0.id == id })?.workspaceID, !isProgramActive(owner) {
                    automaticRetiredIDs.insert(id)
                }
            }

            return ProfileReconciliation(
                cancelledOwners: cancelledOwners,
                explicitStandbyIDs: explicitStandbyIDs,
                automaticRetiredIDs: automaticRetiredIDs
            )
        }

        func schedule(explicitDestinationIDs: Set<UUID> = [], run: @escaping @MainActor (Set<UUID>) -> Void) {
            switch scheduleState {
            case .idle:
                guard workspaceReady || !explicitDestinationIDs.isEmpty else { return }
                scheduleState = .scheduled(explicit: explicitDestinationIDs)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    let explicit: Set<UUID>
                    if case .scheduled(let ids) = self.scheduleState { explicit = ids } else { explicit = [] }
                    self.scheduleState = .idle
                    run(explicit)
                }
            case .scheduled(var existing):
                existing.formUnion(explicitDestinationIDs)
                scheduleState = .scheduled(explicit: existing)
            }
        }

        func shouldAutoOpen(_ row: OutputDestinationConfiguration, explicit: Set<UUID>, isConfidence: Bool, isOpen: Bool) -> Bool {
            (workspaceReady || explicit.contains(row.id))
                && row.monitor != nil
                && row.workspaceID != nil
                && isConfidence
                && !isOpen
                && state(for: row.id) == .eligible
        }
    }
    enum PreviewStagingOrigin: Equatable, Sendable {
        case localSelection
        case remotePlaylistCue(entryID: UUID)
    }

    struct PendingRemoteCue: Equatable, Sendable {
        let token: UUID
        let entryID: UUID
        let baselineSelectionGeneration: UInt64
    }

    let profiles: OutputProfileStore
    let displays: ProjectionDisplayManager
    let network: any NetworkOutputDriving
    let playlists: WorkspacePlaylistCoordinator
    private let previewDocumentComposer: @Sendable ([URL]) -> PresentationDocumentComposer.CompositionResult
    private let retainsPreparedSessions: Bool
    private let sleepPrevention: ProjectionSleepPrevention
    private let keyWindow: @MainActor () -> NSWindow?
    private let driverFactory: @MainActor () -> any OutputDestinationDriving
    private let captureManager: ScreenCaptureManager?
    private var programs: [UUID: OutputWorkspaceProgram] = [:]
    private var openNativeOutputs: [UUID: OpenNativeOutput] = [:]
    private var displayObservation: UUID?
    private var profileObservation: UUID?
    private var captureObservation: AnyCancellable?
    private var legacyMonitorTarget: ProjectionMonitorTarget?
    private let standby: ConfidenceStandbyController
    private var dismissedNetworkPerformance: Set<UUID> = []
    private var dismissedNetworkFailures: [UUID: String] = [:]
    private var workspaceIssues: [UUID: WorkspaceIssue] = [:]
    private var pendingRemoteCues: [UUID: PendingRemoteCue] = [:]
    private let fileRemovalFence = FileRemovalFence()
    private enum IssueReason: Equatable { case presentation, contentAdmission, outputAction(UUID), background, assignment(UUID, ProjectionMonitorTarget), disconnected, transfer, capture, fileAction, appearanceEdit, backgroundAudioEdit }
    @Published private(set) var focusedWorkspaceID: UUID?
    @Published private(set) var revision: UInt64 = 0
    @Published private(set) var readiness: [UUID: OutputReadiness] = [:]
    @Published private(set) var issue: String?
    private weak var audioWeak: PresentationSession?
    private var retainedAudio: PresentationSession?
    var audioSession: PresentationSession? { retainedAudio ?? audioWeak }

    // These are operator editing conveniences only. Rendering always resolves a
    // destination's saved owner; focus never participates in output routing.
    var preferredLocalSession: PresentationSession? { focusedWorkspaceID.flatMap { programs[$0]?.session } }
    var commandWindow: NSWindow? { keyWindow() }
    var commandWorkspaceID: UUID? { commandWorkspaceID(for: commandWindow) }
    var commandSession: PresentationSession? { commandSession(for: commandWindow) }
    /// Standby outputs can exist without controls or a prepared session. Resolve
    /// their saved owner without preparing Current or falling back to focus.
    func commandWorkspaceID(for window: NSWindow?) -> UUID? {
        let owner: UUID?
        if let controls = window as? OutputWorkspaceWindow,
           let session = controls.workspaceSession, session.outputCoordinator === self {
            owner = session.outputSourceID
        } else if let output = window as? PresentationWindow, output.outputCoordinator === self,
           let id = output.outputDestinationID {
            owner = destination(id)?.workspaceID
        } else {
            owner = focusedWorkspaceID
        }
        return owner.flatMap { id in profiles.document.workspaces.contains { $0.id == id } ? id : nil }
    }
    func commandSession(for window: NSWindow?) -> PresentationSession? {
        commandWorkspaceID(for: window).flatMap { programs[$0]?.session }
    }
    private var commandProgram: OutputWorkspaceProgram { commandWorkspaceID.map(program) ?? focusedProgram }
    var localSession: PresentationSession? { isPresenting ? preferredLocalSession : nil }
    private var focusedProgram: OutputWorkspaceProgram { program(focusedWorkspaceID ?? profiles.document.workspaces[0].id) }
    var snapshot: OutputContentSnapshot { focusedProgram.snapshot }
    var visible: Bool { snapshot.visible }
    var text: OutputTextContent { snapshot.current }
    var nextText: OutputTextContent? { snapshot.next }
    var liveSlide: Slide? { snapshot.localMedia }
    var media: OutputMediaRuntime { focusedProgram.media }
    var ownership: OutputOwnership { focusedProgram.ownership }
    var actionClock: OutputActionClock { focusedProgram.actionClock }
    var isRunning: Bool { !openNativeOutputs.isEmpty || !network.activeIDs.isEmpty }
    var isPresenting: Bool { isPresenting(workspace: focusedProgram.id) }
    var hasEnabledConfidenceOutput: Bool { hasEnabledConfidenceOutput(workspace: focusedProgram.id) }
    var hasOpenAudienceOutput: Bool { hasOpenAudienceOutput(workspace: focusedProgram.id) }
    var audienceTarget: ProjectionMonitorTarget? { audienceTarget(workspace: focusedProgram.id) }
    func audienceTarget(workspace: UUID) -> ProjectionMonitorTarget? { audienceDestination(workspace: workspace).flatMap { openNativeOutputs[$0.id]?.target } }
    var audienceIdentity: (UInt32?, UUID?) {
        guard let destination = audienceDestination(workspace: focusedProgram.id), let output = openNativeOutputs[destination.id] else { return (nil, nil) }
        return (output.driver.windowNumber, output.driver.generation)
    }

    init(profiles: OutputProfileStore, displays: ProjectionDisplayManager, retainsPreparedSessions: Bool = false,
         media: OutputMediaRuntime? = nil, network: (any NetworkOutputDriving)? = nil,
         captureManager: ScreenCaptureManager? = nil,
         sleepPrevention: ProjectionSleepPrevention = ProjectionSleepPrevention(),
         keyWindow: @escaping @MainActor () -> NSWindow? = { NSApp.keyWindow },
         driverFactory: @escaping @MainActor () -> any OutputDestinationDriving = { OutputWindowDestination() },
         libraryDefaults: UserDefaults? = nil,
         libraryInventory: LibraryInventoryStore? = nil,
         previewDocumentComposer: @escaping @Sendable ([URL]) -> PresentationDocumentComposer.CompositionResult = PresentationDocumentComposer.compose(urls:)) {
        self.profiles = profiles; self.displays = displays; self.retainsPreparedSessions = retainsPreparedSessions
        self.keyWindow = keyWindow
        self.captureManager = captureManager ?? (AppLaunchContext.isRunningTests ? nil : .shared)
        self.network = network ?? NetworkOutputRouter(); self.sleepPrevention = sleepPrevention; self.driverFactory = driverFactory
        self.previewDocumentComposer = previewDocumentComposer
        self.playlists = WorkspacePlaylistCoordinator(
            defaults: libraryDefaults,
            inventory: libraryInventory ?? .shared,
            primaryWorkspaceExists: { [weak profiles] in
                profiles?.document.workspaces.contains { $0.id == OutputWorkspaceRecord.primaryID } ?? false
            }
        )
        legacyMonitorTarget = displays.target
        standby = ConfidenceStandbyController(document: profiles.document, profile: { profiles.profile($0) })
        for (index, record) in profiles.document.workspaces.enumerated() {
            programs[record.id] = makeProgram(id: record.id, media: index == 0 ? media ?? OutputMediaRuntime() : OutputMediaRuntime())
        }
        self.network.stateChanged = { [weak self] id, state in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.network.state(id) == state else { return }
                if state.failureReason != nil, let owner = self.destination(id)?.workspaceID {
                    self.programs[owner]?.session?.cancelPendingProjection()
                }
                self.changed()
            }
        }
        displays.selectionConstraint = { [weak profiles] target in
            guard let profiles, let primary = profiles.document.destinations.first, primary.isMonitorDestination else { return nil }
            return profiles.monitorAssignmentProblem(for: target, excluding: primary.id)
        }
        displayObservation = displays.observe { [weak self] in self?.displaysChanged() }
        profileObservation = profiles.observe { [weak self] in self?.profilesChanged() }
        captureObservation = self.captureManager?.issues.sink { [weak self] in self?.receiveWindowCaptureIssue($0) }
    }
    private func makeProgram(id: UUID, media: OutputMediaRuntime? = nil) -> OutputWorkspaceProgram {
        let value = OutputWorkspaceProgram(id: id, media: media ?? OutputMediaRuntime())
        playlists.observePreviewFlow(value.flow, workspaceID: id)
        return value
    }

    func program(_ id: UUID) -> OutputWorkspaceProgram {
        if let value = programs[id] { return value }
        objectWillChange.send()
        let value = makeProgram(id: id); programs[id] = value; return value
    }
    /// Passive lookup: never instantiates a program, session, or standby output.
    func existingProgram(workspace id: UUID) -> OutputWorkspaceProgram? { programs[id] }
    func programPhase(workspace id: UUID) -> WorkspaceProgramPhase { programs[id]?.phase ?? .stopped }

    var playlistCoordinatorDidChange: AnyPublisher<Void, Never> { playlists.didChange.eraseToAnyPublisher() }
    var playlistLibraryRootState: WorkspacePlaylistCoordinator.LibraryRootState { playlists.rootState }
    func existingPlaylistStore(workspace id: UUID) -> PlaylistStore? { playlists.existingStore(workspace: id) }
    func playlistStore(workspace id: UUID) -> PlaylistStore {
        playlists.store(workspace: id, validWorkspaces: Set(profiles.document.workspaces.map(\.id)))
    }
    func configurePlaylistLibraryRoot(_ root: URL?) { playlists.configureLibraryRoot(root) }
    func reloadPlaylists() { playlists.reloadAll() }
    func refreshPlaylistSidebarItems(workspace id: UUID? = nil, including urls: [URL] = []) {
        playlists.refreshSidebarItems(workspace: id, including: urls)
    }
    func mergePlaylistDisplayNames(_ names: [URL: String]) { playlists.mergeDisplayNames(names) }
    func pendingRemoteCue(workspace id: UUID) -> PendingRemoteCue? {
        pendingRemoteCues[id]
    }
    private func setPendingRemoteCue(_ cue: PendingRemoteCue?, for id: UUID) {
        if let cue {
            pendingRemoteCues[id] = cue
            objectWillChange.send()
        } else if pendingRemoteCues.removeValue(forKey: id) != nil {
            objectWillChange.send()
        }
    }
    func cancelPendingRemoteCue(workspace id: UUID) {
        guard let pending = pendingRemoteCues.removeValue(forKey: id) else { return }
        objectWillChange.send()
        if let flow = programs[id]?.flow, flow.previewLoadToken == pending.token {
            flow.cancelPreviewLoad()
        }
    }
    func stagePreviewFiles(
        _ urls: [URL],
        workspace workspaceID: UUID,
        preSkippedTitles: [String] = [],
        origin: PreviewStagingOrigin,
        canCommit: (@MainActor () -> Bool)? = nil,
        onCommit: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard profiles.document.workspaces.contains(where: { $0.id == workspaceID }) else { return }
        let ordered = urls.map(\.standardizedFileURL)
        let flow = program(workspaceID).flow
        guard !ordered.isEmpty else {
            switch origin {
            case .localSelection:
                setPendingRemoteCue(nil, for: workspaceID)
                onCommit?(false)
                if preSkippedTitles.isEmpty {
                    flow.clearPreviewDocument()
                } else {
                    flow.showUnavailablePreview(Self.unavailablePreviewMessage(skipped: preSkippedTitles))
                }
            case .remotePlaylistCue(let entryID):
                guard canCommit?() != false else { return }
                setPendingRemoteCue(nil, for: workspaceID)
                let hadWindowPreview = flow.previewContainsCaptureWindow()
                onCommit?(false)
                playlistStore(workspace: workspaceID).setSelection(.playlist(primary: entryID, entryIDs: [entryID]))
                flow.showUnavailablePreview(Self.unavailablePreviewMessage(skipped: preSkippedTitles))
                if hadWindowPreview {
                    releaseUnusedWindowCaptureSelection()
                }
            }
            return
        }
        guard ordered.allSatisfy({ fileAdmissionProblem(for: $0) == nil }) else { return }
        setPendingRemoteCue(nil, for: workspaceID)
        let source = PresentationFlowController.PreviewSource.files(ordered)
        let token = flow.beginPreviewLoad(to: source)
        if case .remotePlaylistCue(let entryID) = origin {
            let store = playlistStore(workspace: workspaceID)
            setPendingRemoteCue(
                PendingRemoteCue(
                    token: token,
                    entryID: entryID,
                    baselineSelectionGeneration: store.selectionGeneration
                ),
                for: workspaceID
            )
        }
        let composer = self.previewDocumentComposer
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let composed = composer(ordered)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let clearPendingIfMatching: () -> Void = {
                    if self.pendingRemoteCues[workspaceID]?.token == token {
                        self.setPendingRemoteCue(nil, for: workspaceID)
                    }
                }
                guard self.profiles.document.workspaces.contains(where: { $0.id == workspaceID }),
                      let flow = self.programs[workspaceID]?.flow else {
                    clearPendingIfMatching()
                    return
                }
                guard flow.previewLoadToken == token,
                      flow.pendingPreviewSource == source else {
                    clearPendingIfMatching()
                    return
                }
                guard ordered.allSatisfy({ self.fileAdmissionProblem(for: $0) == nil }) else {
                    clearPendingIfMatching()
                    flow.cancelPreviewLoad()
                    return
                }
                if case .remotePlaylistCue(let entryID) = origin {
                    let store = self.playlistStore(workspace: workspaceID)
                    guard let pending = self.pendingRemoteCues[workspaceID],
                          pending.token == token,
                          pending.entryID == entryID,
                          pending.baselineSelectionGeneration == store.selectionGeneration,
                          canCommit?() != false else {
                        clearPendingIfMatching()
                        flow.cancelPreviewLoad()
                        return
                    }
                    self.setPendingRemoteCue(nil, for: workspaceID)
                }
                let hadWindowPreview = flow.previewContainsCaptureWindow()
                let skipped = preSkippedTitles + composed.skippedTitles
                let hasSlides = !composed.document.isEmpty
                onCommit?(hasSlides)
                if case .remotePlaylistCue(let entryID) = origin {
                    self.playlistStore(workspace: workspaceID).setSelection(.playlist(primary: entryID, entryIDs: [entryID]))
                }
                guard flow.completePreviewLoad(
                    token: token,
                    source: source,
                    document: composed.document,
                    notice: Self.partialPreviewNotice(skipped: skipped),
                    soleLyricsURL: composed.soleLyricsURL,
                    unavailableMessage: Self.unavailablePreviewMessage(skipped: skipped)
                ) else { return }
                if hadWindowPreview {
                    self.releaseUnusedWindowCaptureSelection()
                }
            }
        }
    }
    private static func unavailablePreviewMessage(skipped: [String]) -> String {
        if skipped.count == 1 {
            return "Couldn’t load \(skipped[0])."
        } else if skipped.isEmpty {
            return "Couldn’t load the selected items."
        } else {
            return "Couldn’t load \(skipped.count) selected items."
        }
    }
    private static func partialPreviewNotice(skipped: [String]) -> String? {
        guard !skipped.isEmpty else { return nil }
        if skipped.count == 1 {
            return "Couldn’t load \(skipped[0])."
        }
        return "Couldn’t load \(skipped.count) selected items."
    }
    func isDestinationStopping(_ id: UUID) -> Bool {
        if case .stopping = network.state(id) { return true }
        return false
    }
    func makeControlPlane(
        badgeProvider: (@MainActor (UUID) -> OutputWorkspaceTabBadge)? = nil,
        controlsPreviewState: (@MainActor (UUID) -> WorkspaceControlsPreviewState)? = nil,
        endCleanEditorForPreview: (@MainActor (UUID, Bool) -> Void)? = nil,
        requireSecurityScopeForFilePreview: Bool = false
    ) -> WorkspaceControlPlane {
        WorkspaceControlPlane(
            outputs: self,
            badgeProvider: badgeProvider,
            controlsPreviewState: controlsPreviewState,
            endCleanEditorForPreview: endCleanEditorForPreview,
            requireSecurityScopeForFilePreview: requireSecurityScopeForFilePreview
        )
    }
    func session(workspace id: UUID) -> PresentationSession {
        if let value = programs[id]?.session { return value }
        return PresentationSession(projectionDisplays: displays, outputCoordinator: self, workspaceID: id)
    }
    func preparedSession(workspace id: UUID) -> PresentationSession? { programs[id]?.session }
    func preparedMedia(workspace id: UUID) -> OutputMediaRuntime? { programs[id]?.media }
    /// Read retained owners directly. File preparation uses this snapshot to
    /// resolve aliases off-main; asking about a file must never prepare controls,
    /// sessions, media or output destinations.
    var referencedFileURLs: Set<URL> {
        var urls = fileRemovalFence.referencedFileURLs
        for state in programs.values {
            urls.formUnion(state.flow.referencedFileURLs)
            urls.formUnion(acceptedFileURLs(in: state))
            urls.formUnion(state.media.referencedFileURLs)
            if let session = state.session {
                urls.formUnion(session.referencedFileURLs)
            }
        }
        if let audioSession { urls.formUnion(audioSession.referencedFileURLs) }
        return Set(urls.map(\.standardizedFileURL))
    }
    /// Preview is removable, but Current, accepted output and selected/retained
    /// backgrounds remain protected even when controls or outputs are closed.
    func fileRemovalProblem(matchingFile matches: (URL) -> Bool) -> String? {
        if fileRemovalFence.isRemoving { return "Another file is being moved to the Trash. Wait for it to finish." }
        for record in profiles.document.workspaces {
            guard let state = programs[record.id] else { continue }
            if let session = state.session, currentFileURLs(in: session).contains(where: matches) {
                return "This file is loaded in Current in \(record.name). Clear Current before moving it to the Trash."
            }
            if acceptedFileURLs(in: state).contains(where: matches) {
                return "An output in \(record.name) retains this file. Clear that workspace’s program before moving it to the Trash."
            }
            if let session = state.session, backgroundFileURLs(in: session).contains(where: matches) {
                return "This file is selected as a background in \(record.name). Clear that background before moving it to the Trash."
            }
            if let session = state.session, session.referencedFileURLs.contains(where: matches) {
                return "This file is still in use in \(record.name). Clear its source before moving it to the Trash."
            }
            if state.media.retainsFile(where: matches) {
                return "Playback in \(record.name) retains this file. Clear its source before moving it to the Trash."
            }
        }
        if let audioSession, audioSession.referencedFileURLs.contains(where: matches) {
            return "This file is selected as background audio. Clear that audio before moving it to the Trash."
        }
        return nil
    }
    /// Call synchronously after native confirmation and fresh editor/read-set
    /// checks. The matcher is immutable, prepared off-main by the file service.
    func beginFileRemoval(at url: URL, requesterWorkspaceID: UUID,
                          matchingFile matches: @escaping (URL) -> Bool) -> FileRemovalAdmission {
        guard profiles.document.workspaces.contains(where: { $0.id == requesterWorkspaceID }) else {
            return .blocked("This workspace is no longer available.")
        }
        if let problem = fileRemovalProblem(matchingFile: matches) { return .blocked(problem) }
        guard let reservation = fileRemovalFence.begin(at: url, requesterWorkspaceID: requesterWorkspaceID, matches: matches) else {
            return .blocked("Another file is being moved to the Trash. Wait for it to finish.")
        }
        objectWillChange.send()
        return .admitted(reservation)
    }
    /// Acceptance is fenced throughout the native operation, including while
    /// its requesting controls close or its workspace is deleted.
    func fileAdmissionProblem(for url: URL) -> String? {
        fileRemovalFence.admissionProblem(for: url)
    }
    /// Create before awaiting bookmark creation/resolution. Unknown sources
    /// defer during an active removal: their resolved path may already be the
    /// eventual Trash path, which is unavailable until that operation finishes.
    func makeFileAcquisitionGuard(for knownURL: URL? = nil) -> (URL) -> FileAcquisitionAdmission {
        fileRemovalFence.makeAcquisitionGuard(for: knownURL)
    }
    func reportFileActionIssue(_ message: String, workspace: UUID) {
        guard profiles.document.workspaces.contains(where: { $0.id == workspace }) else { return }
        setIssue(message, workspace: workspace, reason: .fileAction)
    }
    func reportAppearanceEditIssue(_ message: String?, workspace: UUID) {
        guard profiles.document.workspaces.contains(where: { $0.id == workspace }) else { return }
        if let message { setIssue(message, workspace: workspace, reason: .appearanceEdit) }
        else if case .appearanceEdit? = workspaceIssues[workspace]?.reason { setIssue(nil, workspace: workspace) }
    }
    func reportBackgroundAudioEditIssue(_ message: String?, workspace: UUID) {
        guard profiles.document.workspaces.contains(where: { $0.id == workspace }) else { return }
        if let message { setIssue(message, workspace: workspace, reason: .backgroundAudioEdit) }
        else if case .backgroundAudioEdit? = workspaceIssues[workspace]?.reason { setIssue(nil, workspace: workspace) }
    }
    @discardableResult
    func finishFileRemoval(_ reservation: FileRemovalReservation, removed: Bool, resultingURL: URL? = nil) -> Bool {
        completeFileRemoval(reservation, removed: removed, resultingURL: resultingURL).finished
    }
    func completeFileRemoval(_ reservation: FileRemovalReservation, removed: Bool, resultingURL: URL? = nil) -> FileRemovalOutcome {
        guard let completedMatches = fileRemovalFence.finish(reservation, removed: removed, resultingURL: resultingURL) else {
            return FileRemovalOutcome(finished: false, remainingPendingPreviewURLsByWorkspace: [:])
        }
        var remainingPendingByWorkspace: [UUID: [URL]] = [:]
        for state in Array(programs.values) {
            if removed {
                let remaining = state.flow.removePreviewFileReturningRemainingPendingURLs(matching: completedMatches)
                if !remaining.isEmpty {
                    remainingPendingByWorkspace[state.id] = remaining
                }
            }
            if state.media.finishFileRemoval(reservationID: reservation.id, matching: completedMatches, removed: removed) {
                // Retry only this operation's deferred unrelated/failed intents.
                // Other workspaces keep their playback untouched.
                refreshMedia(state, publish: true)
            }
        }
        if removed {
            playlists.refreshSidebarItems()
        }
        objectWillChange.send()
        return FileRemovalOutcome(finished: true, remainingPendingPreviewURLsByWorkspace: remainingPendingByWorkspace)
    }
    private func currentFileURLs(in session: PresentationSession) -> Set<URL> {
        var urls = Set((session.presentationDocument?.sourceURLs ?? []).map(\.standardizedFileURL))
        if let url = session.currentLyricsSourceURL { urls.insert(url.standardizedFileURL) }
        return urls
    }
    private func backgroundFileURLs(in session: PresentationSession) -> Set<URL> {
        Set([session.backgroundVisualURL, session.backgroundAudioURL].compactMap { $0 })
    }
    private func acceptedFileURLs(in state: OutputWorkspaceProgram) -> Set<URL> {
        var urls: Set<URL> = []
        if let url = state.snapshot.localMedia?.fileURL { urls.insert(url) }
        if let url = state.snapshot.acceptedPDF?.url { urls.insert(url) }
        return urls
    }
    private func fileAdmissionProblem(in session: PresentationSession) -> String? {
        currentFileURLs(in: session).compactMap { fileAdmissionProblem(for: $0) }.first
    }
    /// Capture is app-shared, so one pane cannot decide that the picked source
    /// is unused. Inspect retained state only; never prepare sessions or outputs.
    func retainsCapturedWindow(_ windowID: CGWindowID) -> Bool {
        programs.values.contains { state in
            state.flow.previewSlides.contains { $0.captureWindowID == windowID }
                || state.session?.slides.contains { $0.captureWindowID == windowID } == true
                || state.snapshot.localMedia?.captureWindowID == windowID
        }
    }
    /// Replacing the system pick must not retire a source retained by a native
    /// program, including its privately accepted picture while slides are hidden.
    func windowCaptureReplacementProblem() -> String? {
        let owners = profiles.document.workspaces.filter {
            programs[$0.id]?.snapshot.localMedia?.captureWindowID != nil && hasOpenNativeOutput(workspace: $0.id)
        }
        guard !owners.isEmpty else { return nil }
        return "Stop the window output in " + owners.map(\.name).joined(separator: ", ") + " before replacing the picked window."
    }
    func reportWindowCaptureIssue(_ message: String?, workspace: UUID) {
        guard profiles.document.workspaces.contains(where: { $0.id == workspace }) else { return }
        if message != nil { setIssue(message, workspace: workspace, reason: .capture) }
        else if case .capture? = workspaceIssues[workspace]?.reason { setIssue(nil, workspace: workspace) }
    }
    private func receiveWindowCaptureIssue(_ issue: WindowCaptureIssue) {
        if let workspace = issue.workspaceID {
            reportWindowCaptureIssue(issue.message, workspace: workspace)
            return
        }
        guard let windowID = issue.windowID else { return }
        for record in profiles.document.workspaces {
            guard let state = programs[record.id],
                  state.session?.slides.contains(where: { $0.captureWindowID == windowID }) == true
                    || state.snapshot.localMedia?.captureWindowID == windowID else { continue }
            reportWindowCaptureIssue(issue.message, workspace: record.id)
        }
    }
    func releaseUnusedWindowCaptureSelection(using captureManager: ScreenCaptureManager? = nil) {
        guard let captureManager = captureManager ?? self.captureManager else { return }
        captureManager.releaseUnusedWindowSelection { [weak self] in self?.retainsCapturedWindow($0) == true }
    }
    func isPlaybackRunning(workspace id: UUID) -> Bool {
        let session = programs[id]?.session
        let audio = session?.programBackgroundAudioPlayer
        return session?.isBackgroundAudioPlaying == true || audio.map { $0.rate != 0 || $0.timeControlStatus == .waitingToPlayAtSpecifiedRate } == true
            || programs[id]?.media.hasRunningPlayback == true
    }
    func workspaceDeletionProblem(_ id: UUID) -> String? {
        if let problem = profiles.workspaceRemovalProblem(id) { return problem }
        return isPlaybackRunning(workspace: id) ? "Stop playback in this workspace before deleting it." : nil
    }
    /// The controls owner obtains unsaved-edit approval before calling this.
    /// Recheck safety after approval, which can run a nested native event loop.
    @discardableResult
    func deleteWorkspace(_ id: UUID) -> Bool {
        guard workspaceDeletionProblem(id) == nil else { return false }
        profiles.edit { $0.workspaces.removeAll { $0.id == id } }
        guard !profiles.document.workspaces.contains(where: { $0.id == id }) else { return false }
        if let state = programs.removeValue(forKey: id) {
            cancelRequests(state); state.ownership.revoke(); state.media.stop()
            state.session?.clearBackgroundAudio()
            state.retainedSession = nil
        }
        setPendingRemoteCue(nil, for: id)
        playlists.deleteWorkspace(id)
        if audioSession?.outputSourceID == id { audioWeak = nil; retainedAudio = nil }
        workspaceIssues[id] = nil
        if focusedWorkspaceID == id { focusedWorkspaceID = profiles.document.workspaces.first?.id }
        changed()
        return true
    }
    func nextWorkspaceIdentity() -> UUID {
        profiles.document.workspaces.first(where: { programs[$0.id]?.session == nil })?.id
            ?? profiles.addWorkspace() ?? UUID()
    }
    func attach(_ session: PresentationSession) {
        let state = program(session.outputSourceID)
        if state.session !== session { objectWillChange.send() }
        state.session = session; state.retainedSession = retainsPreparedSessions ? session : nil
        if focusedWorkspaceID == nil { focusedWorkspaceID = state.id }
        session.applyOutputState(running: isPresenting(workspace: state.id), visible: state.snapshot.visible)
    }
    func focusWorkspace(_ session: PresentationSession) {
        guard profiles.document.workspaces.contains(where: { $0.id == session.outputSourceID }) else { return }
        guard focusedWorkspaceID != session.outputSourceID else { return }
        focusedWorkspaceID = session.outputSourceID; publishIssues()
    }
    func workspaceWindowReady(_ session: PresentationSession) {
        guard profiles.document.workspaces.contains(where: { $0.id == session.outputSourceID }) else { return }
        focusWorkspace(session); standby.markWorkspaceReady(); scheduleConfidenceStandby()
    }
    func destination(_ id: UUID) -> OutputDestinationConfiguration? { profiles.document.destinations.first { $0.id == id } }
    func destinations(workspace: UUID) -> [OutputDestinationConfiguration] { profiles.document.destinations.filter { $0.workspaceID == workspace } }
    func monitorAudioLocally(workspace: UUID) -> Bool {
        profiles.document.workspaces.first { $0.id == workspace }?.monitorAudioLocally ?? false
    }
    @discardableResult
    func setMonitorAudioLocally(_ enabled: Bool, workspace: UUID) -> Bool {
        guard profiles.isEditable,
              profiles.document.workspaces.contains(where: { $0.id == workspace }) else { return false }
        if monitorAudioLocally(workspace: workspace) == enabled { return true }
        guard profiles.edit({ document in
            if let index = document.workspaces.firstIndex(where: { $0.id == workspace }) {
                document.workspaces[index].monitorAudioLocally = enabled
            }
        }) else { return false }
        // This is an audio-level edit, never a presentation/ownership command.
        // Do not accept snapshots, start outputs, seek or recreate players.
        refreshMedia()
        return true
    }
    func localBackgroundAudioEnabled(workspace: UUID) -> Bool {
        return monitorAudioLocally(workspace: workspace)
            || hasOpenNativeOutput(workspace: workspace)
            // Retain explicit standalone local music. A saved network music route
            // never falls back to local speakers when its sender stops/moves.
            || hasStandaloneLocalAudio(workspace: workspace)
    }
    func hasOpenNativeOutput(workspace: UUID) -> Bool {
        destinations(workspace: workspace).contains { $0.enabled && $0.isMonitorDestination && openNativeOutputs[$0.id] != nil }
    }
    func hasStandaloneLocalAudio(workspace: UUID) -> Bool {
        programs[workspace]?.session?.backgroundAudioHasStandaloneLocalRoute == true
            && canPlayStandaloneBackgroundAudio(workspace: workspace)
    }
    func canPlayStandaloneBackgroundAudio(workspace: UUID) -> Bool {
        profiles.document.backgroundAudioDestinationID == nil && !destinations(workspace: workspace).contains { $0.isNetworkDestination }
    }
    func profile(for destination: UUID) -> OutputProfile? { self.destination(destination).flatMap { profiles.profile($0.profileID) } }
    func snapshot(for destination: UUID) -> OutputContentSnapshot {
        self.destination(destination)?.workspaceID.flatMap { programs[$0]?.snapshot } ?? .init(visible: false)
    }
    func session(for destination: UUID) -> PresentationSession? { self.destination(destination)?.workspaceID.flatMap { programs[$0]?.session } }
    func media(for destination: UUID) -> OutputMediaRuntime? { self.destination(destination)?.workspaceID.flatMap { programs[$0]?.media } }
    func isOpen(_ id: UUID) -> Bool { openNativeOutputs[id] != nil || network.activeIDs.contains(id) }
    func isRunning(workspace: UUID) -> Bool { destinations(workspace: workspace).contains { isOpen($0.id) } }
    func isPresenting(workspace: UUID) -> Bool { programs[workspace]?.isStarted == true && isRunning(workspace: workspace) }
    func hasEnabledConfidenceOutput(workspace: UUID) -> Bool {
        destinations(workspace: workspace).contains { $0.enabled && $0.isMonitorDestination && profiles.profile($0.profileID)?.kind == .confidence }
    }
    func hasOpenAudienceOutput(workspace: UUID) -> Bool {
        destinations(workspace: workspace).contains { $0.enabled && profiles.profile($0.profileID)?.kind == .audience && openNativeOutputs[$0.id] != nil }
    }
    /// Settings and sidebar selection feed the same output appearance model.
    /// Mixed configurations hide together, then show together on the next toggle.
    func backgroundVisualVisibility(workspace: UUID) -> Bool? {
        let backgrounds = destinations(workspace: workspace).filter(\.enabled).compactMap { profiles.profile($0.profileID)?.background }
            .filter { $0.bookmark.map { !$0.isEmpty } == true }
        return backgrounds.isEmpty ? nil : backgrounds.contains(where: \.visible)
    }
    /// Passive resolution of the single authoritative visual background owner
    /// (profile-owned bookmark first, then prepared session fallback, else `.none`).
    /// Never instantiates `PresentationSession` for unopened workspaces.
    func backgroundVisualState(workspace: UUID) -> WorkspaceBackgroundVisualState {
        if let visible = backgroundVisualVisibility(workspace: workspace) {
            return .profileOwned(visible: visible)
        }
        if let fallback = programs[workspace]?.session?.fallbackBackgroundVisual {
            return .sessionFallback(url: fallback.url, visible: fallback.visible)
        }
        return .none
    }
    private func audienceDestination(workspace: UUID) -> OutputDestinationConfiguration? {
        destinations(workspace: workspace).first { $0.enabled && $0.isMonitorDestination && profiles.profile($0.profileID)?.kind == .audience && openNativeOutputs[$0.id] != nil }
    }
    func thumbnailProfile(workspace: UUID) -> OutputProfile {
        let rows = destinations(workspace: workspace).filter(\.enabled)
        let row = rows.first { $0.isMonitorDestination && profiles.profile($0.profileID)?.kind == .audience } ?? rows.first
        return row.flatMap { profiles.profile($0.profileID) } ?? profiles.profile(OutputProfile.audienceID) ?? profiles.audience
    }
    func thumbnailGeometry(workspace: UUID) -> CGSize? {
        let rows = destinations(workspace: workspace).filter(\.enabled)
        let row = rows.first { $0.isMonitorDestination && profiles.profile($0.profileID)?.kind == .audience } ?? rows.first
        if let settings = row?.networkSettings { return .init(width: settings.width, height: settings.height) }
        return row?.monitor.flatMap { displays.resolve($0)?.frame.size }
    }
    func tabStatus(workspace: UUID) -> String {
        let rows = destinations(workspace: workspace).filter(\.enabled)
        let statuses = destinationStatuses().filter { status in rows.contains { $0.id == status.id } }
        if workspaceIssue(workspace) != nil || statuses.contains(where: { $0.readiness == .unavailable || $0.readiness == .displayMissing }) { return "Output issue" }
        let count = rows.filter { isOpen($0.id) }.count
        if count > 0 {
            let state = programs[workspace]
            let activity: String
            switch state?.phase ?? .standby {
            case .presenting(.live): activity = "Live"
            case .presenting(.hidden): activity = "Hidden"
            case .presenting(.cleared): activity = "Cleared"
            case .backgroundOnly: activity = "Background"
            case .standby, .stopped: activity = "Standby"
            }
            let blank = state?.snapshot.localMedia.map { !OutputContentClassifier.supportsNetworkOutput($0) } == true && rows.contains { $0.isNetworkDestination && isOpen($0.id) }
            return "\(count) output\(count == 1 ? "" : "s") · " + activity + (blank ? " · " + networkOutputNames(rows) + " blank" : "")
        }
        return rows.isEmpty ? "No outputs" : "Stopped"
    }

    /// Explicit reassignment is transactional. No destination is stopped or
    /// renamed. Its next publication is fenced from the previous owner's work.
    @discardableResult
    func moveOutput(_ id: UUID, toWorkspace workspaceID: UUID, reportingTo requesterID: UUID? = nil) -> Bool {
        // Native menus can retain an action beyond deletion or reconfiguration.
        // Validate all identities before constructing a closed workspace's Current.
        guard profiles.recoveryNotice == nil, destination(id) != nil,
              profiles.document.workspaces.contains(where: { $0.id == workspaceID }),
              requesterID.map({ id in profiles.document.workspaces.contains { $0.id == id } }) != false else { return false }
        return moveOutput(id, to: session(workspace: workspaceID), reportingTo: requesterID)
    }

    @discardableResult
    func moveOutput(_ id: UUID, to session: PresentationSession, reportingTo workspaceID: UUID? = nil) -> Bool {
        guard let row = destination(id), profiles.recoveryNotice == nil,
              profiles.document.workspaces.contains(where: { $0.id == session.outputSourceID }) else { return false }
        guard row.workspaceID != session.outputSourceID else { return true }
        if let problem = fileAdmissionProblem(in: session) {
            setIssue(problem, workspace: workspaceID ?? session.outputSourceID, reason: .transfer); return false
        }
        let transferringProgram = isOpen(id) && row.workspaceID.flatMap { programs[$0]?.isStarted } == true
        var proposed = destinations(workspace: session.outputSourceID); proposed.append(row)
        if let slide = session.currentSlide, row.isNetworkDestination, !OutputContentClassifier.supportsNetworkOutput(slide) {
            setIssue("Cannot move \(profiles.destinationLabel(row)) to \(profiles.workspaceName(session.outputSourceID)). \(networkOutputNames([row])) supports lyrics, PDFs, images and video files. Choose supported Current content before moving this output.",
                     workspace: workspaceID ?? session.outputSourceID, reason: .transfer)
            return false
        }
        if let problem = presentationTypeProblem(for: session.currentSlide, rows: proposed)
            ?? (transferringProgram ? networkRenderProblem(content: OutputContentAdapter.text(for: session.currentSlide),
                                                          rows: proposed.filter { $0.enabled && isOpen($0.id) }) : nil) {
            setIssue(problem, workspace: workspaceID ?? session.outputSourceID, reason: .transfer); return false
        }
        if transferringProgram, row.isMonitorDestination, session.currentSlide?.captureWindowID != nil,
           let problem = windowCaptureStartProblem {
            setIssue(problem, workspace: workspaceID ?? session.outputSourceID, reason: .capture); return false
        }
        let reassign: (inout OutputProfileDocument) -> Void = { doc in
            if let index = doc.destinations.firstIndex(where: { $0.id == id }) {
                doc.destinations[index].workspaceID = session.outputSourceID
            }
        }
        guard profiles.validateEdit(reassign) else { return false }
        // Commit the owner before accepting the program or advancing clocks.
        // A failed edit then leaves both programs and their queued navigation untouched.
        guard profiles.edit(notifying: false, reassign) else { return false }
        if let previous = row.workspaceID { cancelRequests(program(previous)) }
        let state = program(session.outputSourceID); cancelRequests(state)
        if transferringProgram {
            let show = state.isStarted ? state.snapshot.visible : true
            accept(session, into: state, visible: show, activate: true)
        }
        setIssue(nil, workspace: session.outputSourceID)
        if let workspaceID, case .transfer? = workspaceIssues[workspaceID]?.reason { setIssue(nil, workspace: workspaceID) }
        profiles.notifyObservers()
        return destination(id)?.workspaceID == session.outputSourceID
    }
    func startNetworkOutput(_ id: UUID) {
        guard let row = destination(id), row.enabled, row.isNetworkDestination, let owner = row.workspaceID,
              network.state(id).canStart || network.state(id).active else { return }
        let state = program(owner)
        // Joining a live program must use its accepted content and visibility.
        // Current may contain a rejected replacement, and Start is not Show.
        if state.isStarted && isRunning(workspace: owner) {
            let publishesText = state.snapshot.visible
                && (state.snapshot.localMedia.map(OutputContentClassifier.supportsNetworkOutput) ?? true)
            if let problem = networkRenderProblem(content: publishesText ? state.snapshot.current : .empty, rows: [row]) {
                setIssue(problem, workspace: owner, reason: .contentAdmission); return
            }
            guard openDestinations([row]) else {
                setIssue("This source could not be started. Check its configuration in Manage Outputs.", workspace: owner)
                return
            }
            let rejectedCurrent: Bool = {
                if case .contentAdmission? = workspaceIssues[owner]?.reason { return !currentMatchesAcceptedProgram(workspace: owner) }
                return false
            }()
            if !rejectedCurrent { setIssue(nil, workspace: owner) }
            changed(workspace: owner)
            return
        }
        let session = session(workspace: owner)
        if let slide = session.currentSlide, !OutputContentClassifier.supportsNetworkOutput(slide) {
            setIssue("\(networkOutputNames([row])) supports lyrics, PDFs, images and video files. Choose supported Current content before starting this source.", workspace: owner, reason: .contentAdmission); return
        }
        _ = presentLocal(session, onlyDestinationID: id)
    }
    enum PresentationActivation { case show, current }
    func presentLocal(_ session: PresentationSession, show: Bool = true, onlyDestinationID: UUID? = nil,
                      activation: PresentationActivation = .show) -> Bool {
        guard profiles.document.workspaces.contains(where: { $0.id == session.outputSourceID }) else { return false }
        if let problem = fileAdmissionProblem(in: session) {
            setIssue(problem, workspace: session.outputSourceID); return false
        }
        let state = program(session.outputSourceID)
        let rows = destinations(workspace: state.id).filter {
            $0.enabled && (onlyDestinationID == nil || $0.id == onlyDestinationID)
                && (activation == .show || isOpen($0.id))
        }
        if session.currentSlide?.captureWindowID != nil, rows.contains(where: \.isMonitorDestination),
           let problem = windowCaptureStartProblem {
            setIssue(problem, workspace: state.id, reason: .capture); return false
        }
        if let problem = presentationProblem(for: session.currentSlide, rows: rows) {
            setIssue(problem, workspace: state.id, reason: .contentAdmission); return false
        }
        let previouslyOpenNative = Set(openNativeOutputs.keys)
        let previouslyActiveNetwork = network.activeIDs
        // A Current activation updates the surviving consumers. Only explicit
        // Show/Start/Retry may reopen a closed window or restart a failed sender.
        guard activation == .show ? openDestinations(rows) : !rows.isEmpty else {
            setIssue(profiles.monitorConflictNotice ?? "Choose an available output assigned to this workspace in Manage Outputs before presenting.", workspace: state.id); return false
        }
        if let slide = session.currentSlide, !OutputContentClassifier.supportsNetworkOutput(slide),
           !rows.contains(where: { openNativeOutputs[$0.id] != nil }) {
            if activation == .show {
                for id in Set(openNativeOutputs.keys).subtracting(previouslyOpenNative) {
                    closeDestination(id)
                }
                for id in network.activeIDs.subtracting(previouslyActiveNetwork) {
                    network.stop(id)
                }
            }
            setIssue("This content needs an available native output.", workspace: state.id, reason: .contentAdmission); return false
        }
        cancelRequests(state)
        accept(session, into: state, visible: show, activate: true)
        setIssue(nil, workspace: state.id); changed(workspace: state.id)
        return true
    }
    private func accept(_ session: PresentationSession, into state: OutputWorkspaceProgram, visible: Bool, activate: Bool = true) {
        if activate { let order = state.ownership.beginAction(); _ = state.ownership.take(state.id, action: order) }
        let slide = session.currentSlide
        let acceptedPDF: AcceptedPDFSource? = if case .pdf(let url, _) = slide?.content {
            session.pdfDocumentCache.acceptedSource(for: url)
        } else {
            nil
        }
        let next = OutputContentSnapshot(source: state.id, current: OutputContentAdapter.text(for: slide),
            next: session.currentSlideID.flatMap { session.slideIndex(for: $0) }.flatMap { session.slide(at: $0 + 1) }.map { OutputContentAdapter.text(for: $0) },
            visible: visible, revision: state.snapshot.revision &+ 1, documentRevision: session.documentRevision,
            localMedia: slide, acceptedPDF: acceptedPDF)
        state.acceptSnapshot(next, activate: activate)
    }
    private func presentationProblem(for slide: Slide?, rows: [OutputDestinationConfiguration]) -> String? {
        presentationTypeProblem(for: slide, rows: rows)
            ?? networkRenderProblem(content: OutputContentAdapter.text(for: slide), rows: rows.filter(\.enabled))
    }
    private func presentationTypeProblem(for slide: Slide?, rows: [OutputDestinationConfiguration]) -> String? {
        let available = availableDestinations(rows)
        if let slide, !OutputContentClassifier.supportsNetworkOutput(slide), !available.contains(where: { $0.isMonitorDestination }) {
            let verb = rows.contains { $0.networkTechnology == .ndi } && rows.contains { $0.networkTechnology == .omt } ? "support" : "supports"
            return "\(networkOutputNames(rows)) \(verb) lyrics, PDFs, images and video files. Use a native monitor for picked windows."
        }
        return nil
    }
    private func networkRenderProblem(content: OutputTextContent, rows: [OutputDestinationConfiguration]) -> String? {
        for row in rows where row.isNetworkDestination {
            guard let profile = profiles.profile(row.profileID) else { continue }
            if let problem = NetworkRenderAdmission.problem(content: content, profile: profile) {
                return profiles.destinationLabel(row) + ": " + problem
            }
        }
        return nil
    }
    /// Passive UI query: never prepares a closed workspace or changes output.
    func currentMatchesAcceptedProgram(workspace: UUID) -> Bool {
        guard let state = programs[workspace], state.isStarted, let session = state.session else { return true }
        if state.snapshot.localMedia == nil && session.currentSlide == nil { return true }
        return state.snapshot.documentRevision == session.documentRevision
            && state.snapshot.localMedia?.id == session.currentSlide?.id
    }
    private func retainedProgramNotice(_ message: String, workspace: UUID) -> String {
        guard let state = programs[workspace], state.isStarted, isRunning(workspace: workspace),
              hasAcceptedForeground(workspace: workspace) else { return message }
        let slide = state.snapshot.localMedia
        let name = slide?.fileURL?.lastPathComponent
            ?? state.snapshot.current.label ?? slide?.title ?? "the accepted program"
        return message + " Live output retains “" + name + "”."
    }
    private func hasAcceptedForeground(workspace: UUID) -> Bool {
        guard let snapshot = programs[workspace]?.snapshot else { return false }
        return snapshot.localMedia != nil || !snapshot.current.isEmpty
    }
    private func networkOutputNames(_ rows: [OutputDestinationConfiguration]) -> String {
        let hasNDI = rows.contains { $0.networkTechnology == .ndi }
        let hasOMT = rows.contains { $0.networkTechnology == .omt }
        if hasOMT { return hasNDI ? "NDI and OMT" : "OMT" }
        return "NDI"
    }
    private var windowCaptureStartProblem: String? {
        captureManager?.pendingPickerRequest == nil ? nil : "Finish or cancel Pick Window before showing a picked window."
    }
    func passiveLocal(_ session: PresentationSession) {
        guard profiles.document.workspaces.contains(where: { $0.id == session.outputSourceID }) else { return }
        guard fileAdmissionProblem(in: session) == nil else { return }
        let state = program(session.outputSourceID)
        guard state.ownership.source == state.id else { return }
        // A model refresh only updates surviving consumers. A closed native
        // companion cannot make picked-window content supported by network outputs.
        let rows = destinations(workspace: state.id).filter { $0.enabled && isOpen($0.id) }
        if session.currentSlide?.captureWindowID != nil, rows.contains(where: \.isMonitorDestination),
           let problem = windowCaptureStartProblem {
            setIssue(problem, workspace: state.id, reason: .capture); return
        }
        if let problem = presentationProblem(for: session.currentSlide, rows: rows) {
            setIssue(problem, workspace: state.id, reason: .contentAdmission); return
        }
        accept(session, into: state, visible: state.snapshot.visible, activate: false); changed(workspace: state.id)
    }
    private func cancelRequests(_ state: OutputWorkspaceProgram) { _ = state.actionClock.next(); state.session?.cancelPendingProjection() }
    func hide(for session: PresentationSession? = nil) {
        if let session, !profiles.document.workspaces.contains(where: { $0.id == session.outputSourceID }) { return }
        let state = (session.map { program($0.outputSourceID) }) ?? commandProgram
        cancelRequests(state); state.ownership.revoke()
        state.hide()
        changed(workspace: state.id)
    }
    func clear(for session: PresentationSession? = nil) {
        if let session, !profiles.document.workspaces.contains(where: { $0.id == session.outputSourceID }) { return }
        let state = (session.map { program($0.outputSourceID) }) ?? commandProgram
        cancelRequests(state); state.ownership.revoke()
        state.clear()
        if case .contentAdmission? = workspaceIssues[state.id]?.reason { setIssue(nil, workspace: state.id) }
        changed(workspace: state.id)
    }
    /// Ordinary stop is workspace scoped. Stop All Outputs is deliberately separate.
    func stop(for session: PresentationSession? = nil) {
        guard let workspace = session?.outputSourceID ?? commandWorkspaceID else { return }
        stop(workspace: workspace)
    }
    func stop(workspace: UUID) {
        guard profiles.document.workspaces.contains(where: { $0.id == workspace }) else { return }
        stopProgram(workspace: workspace)
        changed()
    }
    private func stopProgram(workspace: UUID) {
        guard profiles.document.workspaces.contains(where: { $0.id == workspace }) else { return }
        let state = program(workspace); cancelRequests(state); state.stop()
        for row in destinations(workspace: workspace) {
            standby.suppress(row.id); closeDestination(row.id); network.stop(row.id)
        }
    }
    func stopAllOutputs() {
        for id in Array(programs.keys) { stopProgram(workspace: id) }
        for id in network.activeIDs { network.stop(id) }
        changed()
    }
    @discardableResult
    func closeOutput(_ id: UUID) -> Bool {
        guard let owner = destination(id)?.workspaceID else { return false }
        cancelRequests(program(owner)); standby.suppress(id)
        closeDestination(id); network.stop(id); changed(workspace: owner)
        return !isOpen(id)
    }
    func destinationClosed(_ id: UUID, generation: UUID) {
        guard openNativeOutputs[id]?.driver.generation == generation else { return }; closeOutput(id)
    }
    private func closeDestination(_ id: UUID) {
        standby.clearOpenIfNotSuppressed(id)
        openNativeOutputs.removeValue(forKey: id)?.driver.close(); displays.unlock(owner: id); readiness[id] = .closed
        if openNativeOutputs.isEmpty { sleepPrevention.stop() }
    }
    func openConfidence(_ id: UUID) {
        guard let row = destination(id), row.isMonitorDestination,
              profiles.profile(row.profileID)?.kind == .confidence else { return }
        openNativeOutput(id)
    }
    /// An explicit native-window action does not accept Current, start program
    /// media or require a controls window to have become key.
    func openNativeOutput(_ id: UUID) {
        guard profiles.recoveryNotice == nil, let row = destination(id), row.enabled,
              row.isMonitorDestination, row.workspaceID != nil else { return }
        displays.refresh()
        guard availableDestinations([row]).contains(where: { $0.id == id }) else {
            setIssue("Choose an available monitor for this output in Manage Outputs.", workspace: row.workspaceID)
            return
        }
        guard openDestination(row, activate: false) else {
            setIssue("This native output could not be opened on its assigned monitor. Choose Open Native Output to try again.",
                     workspace: row.workspaceID, reason: .outputAction(id))
            return
        }
        standby.markExplicitOpen(id)
        setIssue(nil, workspace: row.workspaceID); changed(workspace: row.workspaceID)
    }
    enum BackgroundVisualShowOutcome: Equatable {
        case shown
        case operationFailed(String)
        case appearanceEditRejected(String)
    }

    func showBackgroundVisualWithOutputs(for session: PresentationSession) -> BackgroundVisualShowOutcome {
        guard let id = backgroundWorkspace(for: session) else {
            return .operationFailed("Background visuals need an available native output.")
        }
        let enabledIDs = destinations(workspace: id).filter(\.enabled).map(\.id)
        if let problem = profiles.validateDestinationProfilesEdit(enabledIDs, { profile, _ in
            profile.background.visible = true
        }) {
            reportAppearanceEditIssue(problem, workspace: id)
            return .appearanceEditRejected(problem)
        }
        let state = program(id)
        let previouslyOpenNative = Set(openNativeOutputs.keys)
        let priorPhase = state.phase
        let priorVisible = state.snapshot.visible
        guard openBackgroundOutputs(for: session) else {
            return .operationFailed(outputIssue(workspace: id) ?? "Background visuals need an available native output.")
        }
        guard setAudienceBackgroundVisibility(true, for: session) else {
            for openedID in Set(openNativeOutputs.keys).subtracting(previouslyOpenNative) {
                closeDestination(openedID)
            }
            state.restorePhaseAfterFailedBackgroundOpen(priorPhase, visible: priorVisible)
            changed(workspace: id)
            return .appearanceEditRejected(outputIssue(workspace: id) ?? "Appearance edit could not be saved.")
        }
        return .shown
    }

    func openBackgroundOutputs(for session: PresentationSession? = nil) -> Bool {
        if let session, !profiles.document.workspaces.contains(where: { $0.id == session.outputSourceID }) { return false }
        guard let session = session ?? commandSession else { return false }
        let state = program(session.outputSourceID)
        if isPresenting(workspace: state.id) { return true }
        guard openDestinations(destinations(workspace: state.id).filter { $0.enabled && $0.isMonitorDestination }), isRunning(workspace: state.id) else {
            setIssue("Background visuals need an available native output.", workspace: state.id, reason: .background); return false
        }
        state.openBackground(); changed(workspace: state.id); return true
    }
    private func availableDestinations(_ rows: [OutputDestinationConfiguration]) -> [OutputDestinationConfiguration] {
        let conflicts = profiles.conflictingDestinationIDs
        return rows.filter { row in
            guard row.enabled, !conflicts.contains(row.id) else { return false }
            if row.networkSettings?.isValid == true { return true }
            guard let target = row.monitor, displays.resolve(target) != nil else { return false }
            return openNativeOutputs[row.id] != nil || !displays.isReserved(target)
        }
    }
    private func openDestinations(_ rows: [OutputDestinationConfiguration]) -> Bool {
        displays.refresh(); var ready = false
        for row in availableDestinations(rows) {
            if row.isNetworkDestination { if network.start(row) { ready = true } }
            else if openDestination(row, activate: true) { ready = true }
        }
        return ready
    }
    private func openDestination(_ row: OutputDestinationConfiguration, activate: Bool, automatic: Bool = false) -> Bool {
        guard row.workspaceID != nil, profiles.profile(row.profileID) != nil else { return false }
        if openNativeOutputs[row.id] != nil {
            if activate || !automatic { standby.markExplicitOpen(row.id) }
            return true
        }
        guard let target = row.monitor, let monitor = displays.resolve(target) else { readiness[row.id] = .displayMissing; return false }
        guard !displays.isReserved(target) else { readiness[row.id] = .unavailable; return false }
        let driver = driverFactory()
        guard driver.open(monitor: monitor, coordinator: self, destinationID: row.id, activate: activate) else { readiness[row.id] = .unavailable; return false }
        openNativeOutputs[row.id] = OpenNativeOutput(driver: driver, target: target); displays.lock(target, owner: row.id)
        readiness[row.id] = .ready
        if automatic { standby.markAutomaticOpen(row.id) } else { standby.markExplicitOpen(row.id) }
        sleepPrevention.start(); return true
    }
    private func scheduleConfidenceStandby(explicitDestinationIDs: Set<UUID> = []) {
        standby.schedule(explicitDestinationIDs: explicitDestinationIDs) { [weak self] explicit in
            guard let self, self.profiles.isEditable else { return }
            for row in self.availableDestinations(self.profiles.document.destinations)
                where self.standby.shouldAutoOpen(
                    row,
                    explicit: explicit,
                    isConfidence: self.profiles.profile(row.profileID)?.kind == .confidence,
                    isOpen: self.openNativeOutputs[row.id] != nil
                ) {
                if !self.openDestination(row, activate: false, automatic: true) {
                    self.standby.suppress(row.id)
                }
            }
            self.changed()
        }
    }
    func monitorAssignmentProblem(for target: ProjectionMonitorTarget, destinationID: UUID) -> String? {
        displays.problem(for: target) ?? profiles.monitorAssignmentProblem(for: target, excluding: destinationID)
    }
    @discardableResult func assignMonitor(_ target: ProjectionMonitorTarget?, to id: UUID) -> Bool {
        guard profiles.isEditable, openNativeOutputs[id] == nil,
              let row = destination(id), row.isMonitorDestination else { return false }
        if let target, let problem = monitorAssignmentProblem(for: target, destinationID: id) {
            // Keep a failed Show request eligible for revalidation after this
            // assignment attempt. Fixing one row need not resolve its content constraint.
            let reason: IssueReason
            if let owner = row.workspaceID, case .presentation? = workspaceIssues[owner]?.reason { reason = .presentation }
            else { reason = .assignment(id, target) }
            setIssue(problem, workspace: row.workspaceID, reason: reason); return false
        }
        if id == profiles.document.destinations.first?.id, !displays.setSelection(target, owner: id) { return false }
        guard profiles.edit({ doc in
            if let i = doc.destinations.firstIndex(where: { $0.id == id }) { doc.destinations[i].monitor = target }
        }) else { return false }
        if let owner = row.workspaceID, case .assignment? = workspaceIssues[owner]?.reason { setIssue(nil, workspace: owner) }
        refreshIssues(); return true
    }
    func destinationReadiness(_ row: OutputDestinationConfiguration) -> OutputReadiness {
        guard row.enabled else { return .closed }
        if profiles.conflictingDestinationIDs.contains(row.id) { return .unavailable }
        if row.isNetworkDestination {
            switch network.state(row.id) {
            case .stopped: return .closed
            case .starting: return .starting
            case .stopping: return .stopping
            case .publishing: return .publishing
            case .sending: return .sending
            case .failed: return .unavailable
            }
        }
        if let target = row.monitor, displays.resolve(target) != nil {
            return openNativeOutputs[row.id] != nil ? .ready : displays.isReserved(target) ? .unavailable : .closed
        }
        return .displayMissing
    }
    func destinationStatuses() -> [OutputDestinationStatus] {
        profiles.document.destinations.filter(\.enabled).map { row in
            .init(id: row.id, name: row.name, profileID: row.profileID, readiness: destinationReadiness(row))
        }
    }
    private func profilesChanged() {
        network.reconcile(profiles.document)
        let reconciliation = standby.reconcileProfiles(
            document: profiles.document,
            profile: { profiles.profile($0) },
            openIDs: Array(openNativeOutputs.keys),
            isProgramActive: { owner in
                programs[owner]?.isStarted == true || programs[owner]?.isBackgroundOpen == true
            }
        )
        for owner in reconciliation.cancelledOwners { cancelRequests(program(owner)) }
        for id in Array(openNativeOutputs.keys) {
            if reconciliation.automaticRetiredIDs.contains(id) {
                closeDestination(id); continue
            }
            if let row = destination(id), row.enabled, row.workspaceID != nil,
               row.monitor == openNativeOutputs[id]?.target, !profiles.conflictingDestinationIDs.contains(id) { continue }
            closeDestination(id)
        }
        // Resolve saved missing workspace IDs as unassigned, never as the focused tab.
        refreshIssues(); changed(); scheduleConfidenceStandby(explicitDestinationIDs: reconciliation.explicitStandbyIDs)
    }
    private func displaysChanged() {
        let selectionChanged = legacyMonitorTarget != displays.target; legacyMonitorTarget = displays.target
        if profiles.isEditable, selectionChanged,
           let first = profiles.document.destinations.first, first.isMonitorDestination,
           openNativeOutputs[first.id] == nil, first.monitor != displays.target {
            profiles.edit { $0.destinations[0].monitor = displays.target }
        }
        for (id, output) in Array(openNativeOutputs) {
            if let monitor = displays.resolve(output.target), output.driver.reposition(monitor: monitor) == true { continue }
            if let owner = destination(id)?.workspaceID {
                cancelRequests(program(owner)); setIssue("An output monitor disconnected. Show Slides to reopen it after reconnecting.", workspace: owner, reason: .disconnected)
            }
            standby.suppress(id); closeDestination(id); readiness[id] = .displayMissing
        }
        refreshIssues(); changed(); scheduleConfidenceStandby()
    }
    func claimBackgroundAudio(_ session: PresentationSession) {
        guard profiles.document.workspaces.contains(where: { $0.id == session.outputSourceID }) else { return }
        guard audioSession !== session else { return }; audioSession?.stopBackgroundAudioPlayback()
        audioWeak = session; retainedAudio = retainsPreparedSessions ? session : nil; refreshMedia()
    }
    func releaseBackgroundAudio(_ session: PresentationSession) {
        if audioSession === session { audioWeak = nil; retainedAudio = nil }
        refreshMedia()
    }
    @discardableResult
    func clearAllLayers(for session: PresentationSession? = nil) -> Bool {
        guard let session = session ?? commandSession,
              let id = backgroundWorkspace(for: session) else { return false }
        let enabledIDs = destinations(workspace: id).filter(\.enabled).map(\.id)
        if let problem = profiles.validateDestinationProfilesEdit(enabledIDs, { profile, _ in
            profile.clearBackground()
        }) {
            reportAppearanceEditIssue(problem, workspace: id)
            return false
        }
        guard profiles.backgroundPreferences.canEdit(workspace: id) else {
            reportBackgroundAudioEditIssue(
                profiles.recoveryNotice ?? "The workspace audio settings could not be saved.",
                workspace: id
            )
            return false
        }
        // Audio persistence can fail after the visual profile edit. Clear it
        // first so a rejected clear leaves the visual and the slides in place.
        guard session.clearBackgroundAudio() else { return false }
        guard clearBackgrounds(for: session) else { return false }
        hide(for: session)
        return true
    }
    @discardableResult
    func clearBackgrounds(for session: PresentationSession? = nil) -> Bool {
        guard let id = backgroundWorkspace(for: session) else { return false }
        let settings = profiles.backgroundPreferences.settings(for: id)
        let previousBookmark = settings.values.visualBookmark
        guard settings.setVisualBookmark("") else {
            reportBackgroundAudioEditIssue(
                profiles.recoveryNotice ?? "The background visual could not be cleared.",
                workspace: id
            )
            return false
        }
        let problem = profiles.editDestinationProfiles(destinations(workspace: id).filter(\.enabled).map(\.id)) { profile, _ in
            profile.clearBackground()
        }
        if let problem {
            _ = settings.setVisualBookmark(previousBookmark)
            reportAppearanceEditIssue(problem, workspace: id)
            return false
        }
        reportAppearanceEditIssue(nil, workspace: id)
        programs[id]?.session?.setBackgroundVisual(nil)
        return true
    }
    @discardableResult
    func setAudienceBackgroundVisibility(_ visible: Bool, for session: PresentationSession? = nil) -> Bool {
        guard let id = backgroundWorkspace(for: session) else { return false }
        let problem = profiles.editDestinationProfiles(destinations(workspace: id).filter(\.enabled).map(\.id)) { profile, _ in
            profile.background.visible = visible
        }
        reportAppearanceEditIssue(problem, workspace: id)
        guard problem == nil else { return false }
        programs[id]?.session?.setFallbackBackgroundVisualVisible(visible)
        return true
    }
    private func backgroundWorkspace(for session: PresentationSession?) -> UUID? {
        if let session, session.outputCoordinator !== self { return nil }
        guard let id = session?.outputSourceID ?? commandWorkspaceID,
              profiles.document.workspaces.contains(where: { $0.id == id }) else { return nil }
        return id
    }
    func refreshMedia(publish: Bool = true) {
        for state in Array(programs.values) { refreshMedia(state, publish: publish) }
    }
    private func refreshMedia(_ state: OutputWorkspaceProgram, publish: Bool) {
        let rows = destinations(workspace: state.id)
        let live = rows.filter { isOpen($0.id) }
        let playbackReady = live.contains { $0.isMonitorDestination || network.state($0.id) != .starting }
        state.session?.updateBackgroundAudioLocalPlayback(enabled: localBackgroundAudioEnabled(workspace: state.id))
        state.media.updateProgram(slide: state.snapshot.localMedia, session: state.session,
            running: state.isStarted && !live.isEmpty, visible: state.snapshot.visible && playbackReady,
            localAudioEnabled: monitorAudioLocally(workspace: state.id) || live.contains { $0.isMonitorDestination },
            documentRevision: state.snapshot.documentRevision,
            canAcquireFile: { [weak self] in self?.fileAdmissionProblem(for: $0) == nil })
        let active = Set(live.map(\.profileID))
        let workspaceID = state.id
        state.media.syncBackgrounds(profiles: profiles.document.profiles.filter { active.contains($0.id) }, visible: state.snapshot.visible,
            media: state.snapshot.localMedia.map { OutputContentClassifier.mode(for: $0) == .media } ?? false,
            canAcquireFile: { [weak self] in self?.fileAdmissionProblem(for: $0) == nil },
            makeFileAcquisitionGuard: { [weak self] in self?.makeFileAcquisitionGuard() ?? { _ in .removed } }) { [weak self] in self?.changed(workspace: workspaceID) }
        if publish {
            var document = profiles.document; document.destinations = rows
            network.publish(state.snapshot, document: document, media: state.media, audioSession: audioSession)
        }
    }
    private func changed(workspace: UUID? = nil) {
        for state in Array(programs.values) where workspace == nil || state.id == workspace {
            let running = isRunning(workspace: state.id)
            if state.reconcileRunning(running) {
                cancelRequests(state)
            }
            refreshMedia(state, publish: true)
            state.session?.applyOutputState(running: state.isStarted && running, visible: state.snapshot.visible)
        }
        publishIssues()
        // Observers must see the completed ownership/media transaction.
        revision &+= 1
    }
    private func networkMessage(_ message: String, id: UUID) -> String {
        guard let row = destination(id) else { return "Network output: " + message }
        let duplicate = profiles.document.destinations.filter { $0.name == row.name }.count > 1
        return row.name + (duplicate ? " (" + (row.networkSettings?.sourceName ?? profiles.workspaceName(row.workspaceID)) + ")" : "") + ": " + message
    }
    private func refreshIssues() {
        for (id, current) in workspaceIssues {
            let message: String?
            let rows = destinations(workspace: id).filter(\.enabled)
            switch current.reason {
            case .presentation:
                // Configuration failures can resolve without accepting Current.
                message = presentationProblem(for: programs[id]?.session?.currentSlide, rows: rows)
                    ?? (availableDestinations(rows).isEmpty ? "Choose an available output assigned to this workspace in Manage Outputs before presenting." : nil)
            case .contentAdmission:
                // Changing configuration or preparing a new Current does not
                // establish that the rejected replacement reached live output.
                message = current.message
            case .outputAction(let destinationID):
                message = destination(destinationID) == nil ? nil : current.message
            case .background:
                message = availableDestinations(rows).contains { $0.monitor != nil } ? nil : "Background visuals need an available native output."
            case .assignment(let destinationID, let target):
                message = destination(destinationID).map { _ in monitorAssignmentProblem(for: target, destinationID: destinationID) } ?? nil
            case .disconnected:
                message = "An output monitor disconnected. Show Slides to reopen it after reconnecting."
            case .transfer:
                // A failed move leaves ownership unchanged. Keep its explanation
                // in the requesting workspace until retry succeeds or dismissal.
                message = current.message
            case .capture, .fileAction, .appearanceEdit, .backgroundAudioEdit:
                message = current.message
            }
            setIssue(message, workspace: id, reason: current.reason)
        }
    }
    private func setIssue(_ message: String?, workspace: UUID?, reason: IssueReason = .presentation) {
        guard let workspace else { issue = message; return }
        let next = message.map { WorkspaceIssue(message: $0, reason: reason) }
        if workspaceIssues[workspace] != next { objectWillChange.send() }
        workspaceIssues[workspace] = next
        publishIssues()
    }
    /// Settings can inspect the saved owner's issue without changing controls
    /// focus or preparing a closed workspace's presentation session.
    func isSeekingProgramVideo(workspace id: UUID) -> Bool {
        programs[id]?.media.isSeekingProgram ?? false
    }

    func isNetworkOutputBlank(workspace id: UUID) -> Bool {
        let rows = destinations(workspace: id).filter(\.enabled)
        return programs[id]?.snapshot.localMedia.map { !OutputContentClassifier.supportsNetworkOutput($0) } == true
            && rows.contains { $0.isNetworkDestination && isOpen($0.id) }
    }

    func structuredIssues(workspace id: UUID) -> [WorkspaceIssueSnapshot] {
        var result: [WorkspaceIssueSnapshot] = []
        let actionIssue = workspaceIssues[id]
        if let current = actionIssue {
            let reason: WorkspaceIssueSnapshot.Reason
            let destinationID: UUID?
            let message: String
            switch current.reason {
            case .presentation:
                reason = .presentation
                destinationID = nil
                message = current.message
            case .contentAdmission:
                reason = .contentAdmission
                destinationID = nil
                message = retainedProgramNotice(current.message, workspace: id)
            case .outputAction(let destID):
                reason = .outputAction
                destinationID = destID
                message = current.message
            case .background:
                reason = .background
                destinationID = nil
                message = current.message
            case .assignment(let destID, _):
                reason = .monitorAssignment
                destinationID = destID
                message = current.message
            case .disconnected:
                reason = .disconnected
                destinationID = nil
                message = current.message
            case .transfer:
                reason = .transfer
                destinationID = nil
                message = current.message
            case .capture:
                reason = .capture
                destinationID = nil
                message = current.message
            case .fileAction:
                reason = .fileAction
                destinationID = nil
                message = current.message
            case .appearanceEdit:
                reason = .appearanceEdit
                destinationID = nil
                message = current.message
            case .backgroundAudioEdit:
                reason = .backgroundAudioEdit
                destinationID = nil
                message = current.message
            }
            result.append(WorkspaceIssueSnapshot(reason: reason, destinationID: destinationID, message: message))
        } else if programs[id]?.snapshot.visible == true,
                  hasAcceptedForeground(workspace: id),
                  !currentMatchesAcceptedProgram(workspace: id) {
            result.append(WorkspaceIssueSnapshot(
                reason: .unacceptedCurrent,
                destinationID: nil,
                message: retainedProgramNotice("Current has not been accepted by live output.", workspace: id)
            ))
        }

        let rows = destinations(workspace: id).filter(\.enabled)
        for row in rows {
            if let reason = network.state(row.id).failureReason, dismissedNetworkFailures[row.id] != reason {
                result.append(WorkspaceIssueSnapshot(
                    reason: .networkFailure,
                    destinationID: row.id,
                    message: networkMessage(reason, id: row.id)
                ))
            }
        }
        for row in rows {
            if !dismissedNetworkPerformance.contains(row.id), let notice = network.performanceNotice(row.id) {
                result.append(WorkspaceIssueSnapshot(
                    reason: .networkPerformance,
                    destinationID: row.id,
                    message: networkMessage(notice, id: row.id)
                ))
            }
        }
        return result
    }

    func outputIssue(workspace: UUID) -> String? { workspaceIssue(workspace) }
    func hasAppearanceEditIssue(workspace: UUID) -> Bool {
        if case .appearanceEdit? = workspaceIssues[workspace]?.reason { return true }
        return false
    }
    private func workspaceIssue(_ id: UUID) -> String? {
        let rows = destinations(workspace: id).filter(\.enabled)
        let failures = rows.compactMap { row -> String? in
            guard let reason = network.state(row.id).failureReason, dismissedNetworkFailures[row.id] != reason else { return nil }
            return networkMessage(reason, id: row.id)
        }
        let warnings = rows.compactMap { row -> String? in
            guard !dismissedNetworkPerformance.contains(row.id), let notice = network.performanceNotice(row.id) else { return nil }
            return networkMessage(notice, id: row.id)
        }
        let actionIssue = workspaceIssues[id].map { current in
            if case .contentAdmission = current.reason { return retainedProgramNotice(current.message, workspace: id) }
            return current.message
        }
        let retainedIssue = actionIssue == nil && programs[id]?.snapshot.visible == true
            && hasAcceptedForeground(workspace: id) && !currentMatchesAcceptedProgram(workspace: id)
            ? retainedProgramNotice("Current has not been accepted by live output.", workspace: id) : nil
        let messages = [actionIssue, retainedIssue].compactMap { $0 } + failures + warnings
        return messages.isEmpty ? nil : messages.joined(separator: "\n")
    }
    private func publishIssues() {
        dismissedNetworkPerformance = dismissedNetworkPerformance.filter { destination($0)?.enabled == true && network.performanceNotice($0) != nil }
        dismissedNetworkFailures = dismissedNetworkFailures.filter { destination($0.key)?.enabled == true && network.state($0.key).failureReason == $0.value }
        for state in programs.values {
            let message = workspaceIssue(state.id)
            if state.session?.projectionDisplayIssue != message { state.session?.projectionDisplayIssue = message }
        }
        let message = focusedWorkspaceID.flatMap(workspaceIssue) ?? profiles.monitorConflictNotice
        if issue != message { issue = message }
    }
    func dismissIssue(workspace: UUID? = nil) {
        let id = workspace ?? focusedProgram.id
        let previousIssue = workspaceIssue(id)
        for row in destinations(workspace: id) {
            if network.performanceNotice(row.id) != nil { dismissedNetworkPerformance.insert(row.id) }
            if let reason = network.state(row.id).failureReason { dismissedNetworkFailures[row.id] = reason }
        }
        setIssue(nil, workspace: id)
        if previousIssue != workspaceIssue(id) { objectWillChange.send() }
    }

    func managementWorkspaceName(_ id: UUID?) -> String { profiles.managementWorkspaceName(id) }
    func managementDestinationLabel(_ destination: OutputDestinationConfiguration) -> String {
        guard destination.isMonitorDestination else { return profiles.destinationLabel(destination) }
        return destination.name + " (" + (destination.monitor.map { displays.label(for: $0) } ?? "No monitor") + ")"
    }

    deinit {
        let displays = displays, profiles = profiles, displayObservation = displayObservation, profileObservation = profileObservation, openNativeOutputs = openNativeOutputs
        DispatchQueue.main.async {
            if let displayObservation { displays.removeObserver(displayObservation) }
            if let profileObservation { profiles.removeObserver(profileObservation) }
            for (id, output) in openNativeOutputs { output.driver.close(); displays.unlock(owner: id) }
        }
    }
}
