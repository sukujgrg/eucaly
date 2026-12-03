import SwiftUI
import AppKit
import AVKit
import AVFoundation
import Combine
import PDFKit

nonisolated enum VideoPlaybackState: Equatable {
    case stopped, waiting, playing, paused, ended
    case failed(String)

    var title: String {
        switch self {
        case .stopped: "Ready"
        case .waiting: "Waiting"
        case .playing: "Playing"
        case .paused: "Paused"
        case .ended: "Ended"
        case .failed: "Playback failed"
        }
    }
    var failure: String? { if case .failed(let message) = self { message } else { nil } }
}

@MainActor
final class PlaybackProgressStore: ObservableObject {
    @Published private(set) var videoPlaybackState = VideoPlaybackState.stopped
    @Published private(set) var videoCurrentTime: Double = 0
    @Published private(set) var videoDuration: Double = 0
    @Published private(set) var backgroundAudioCurrentTime: Double = 0
    @Published private(set) var backgroundAudioDuration: Double = 0

    func updateVideo(currentTime: Double, duration: Double) {
        let normalizedDuration = duration.isFinite && duration > 0 ? duration : 0
        let normalizedTime = currentTime.isFinite && currentTime >= 0 ? currentTime : 0
        // Progress ticks must not republish an unchanged duration or paused
        // position: @Published emits even when the assigned value is equal.
        if videoDuration != normalizedDuration { videoDuration = normalizedDuration }
        let nextTime = min(normalizedTime, max(normalizedDuration, normalizedTime))
        if videoCurrentTime != nextTime { videoCurrentTime = nextTime }
    }

    func resetVideo() {
        videoCurrentTime = 0
        videoDuration = 0
    }

    func seekVideo(to seconds: Double) {
        videoCurrentTime = seconds
    }

    func updateVideoPlaybackState(_ state: VideoPlaybackState) {
        if videoPlaybackState != state { videoPlaybackState = state }
    }

    func updateBackgroundAudio(currentTime: Double, duration: Double) {
        let normalizedTime = currentTime.isFinite ? max(0, currentTime) : 0
        let normalizedDuration = duration.isFinite && duration > 0 ? duration : 0

        if abs(backgroundAudioCurrentTime - normalizedTime) > 0.05 {
            backgroundAudioCurrentTime = normalizedTime
        }
        if abs(backgroundAudioDuration - normalizedDuration) > 0.05 {
            backgroundAudioDuration = normalizedDuration
        }
    }

    func resetBackgroundAudio() {
        backgroundAudioCurrentTime = 0
        backgroundAudioDuration = 0
    }

    func seekBackgroundAudio(to seconds: Double) {
        backgroundAudioCurrentTime = seconds
    }
}

@MainActor
private final class BackgroundAudioSlot {
    private(set) var url: URL? = nil
    private(set) var playbackState: PresentationSession.BackgroundAudioPlaybackState = .stopped
    private(set) var loop = true
    private(set) var volume: Double = 1.0
    let gain = ProgramAudioGain()
    // An explicit Play without an NDI route may request standalone local
    // music. Output transfers/closure never create that request implicitly.
    var hasStandaloneLocalRoute = false
    private var generation = UUID()
    private(set) var player: AVPlayer?
    private var resourceScope: URL?
    private var endObserver: NSObjectProtocol?
    private var timeObserver: Any?
    var onWillChange: (() -> Void)?

    var isPlaying: Bool { playbackState == .playing }

    var referencedFileURLs: Set<URL> {
        var urls: Set<URL> = []
        for url in [url, resourceScope, (player?.currentItem?.asset as? AVURLAsset)?.url].compactMap({ $0 }) {
            urls.insert(url.standardizedFileURL)
        }
        return urls
    }

    func restorePreferences(loop: Bool, volume: Double) {
        self.loop = loop
        self.volume = volume
        gain.set(Float(volume))
    }

    func setURL(_ next: URL?) {
        guard url != next else { return }
        onWillChange?()
        url = next
    }

    func setPlaybackState(_ next: PresentationSession.BackgroundAudioPlaybackState) {
        guard playbackState != next else { return }
        onWillChange?()
        playbackState = next
    }

    func setLoop(_ next: Bool) {
        guard loop != next else { return }
        onWillChange?()
        loop = next
    }

    func setVolume(_ next: Double) {
        if volume != next {
            onWillChange?()
            volume = next
        }
        gain.set(Float(next))
    }

    func updateLocalPlayback(enabled: Bool) {
        player?.volume = enabled ? Float(volume) : 0
    }

    func bumpGeneration() {
        generation = UUID()
    }

    func pause(hasSource: Bool) {
        bumpGeneration()
        player?.pause()
        setPlaybackState(hasSource ? .paused : .stopped)
    }

    func stopPlayback() {
        bumpGeneration()
        player?.pause()
        player?.seek(to: .zero)
        setPlaybackState(.stopped)
    }

    func teardownPlayerAndScope() {
        bumpGeneration()
        player?.pause()
        removeTimeObserver()
        removeEndObserver()
        player = nil
        hasStandaloneLocalRoute = false
        resourceScope?.stopAccessingSecurityScopedResource()
        resourceScope = nil
        setPlaybackState(.stopped)
    }

    func installPlayer(
        for url: URL,
        localVolumeEnabled: Bool,
        standaloneLocalRoute: Bool,
        onDidEnd: @escaping @MainActor () -> Void,
        onPeriodicTick: @escaping @MainActor () -> Void
    ) -> AVPlayer {
        if url.startAccessingSecurityScopedResource() { resourceScope = url }
        hasStandaloneLocalRoute = standaloneLocalRoute
        let newPlayer = AVPlayer(url: url)
        gain.set(Float(volume))
        newPlayer.volume = localVolumeEnabled ? Float(volume) : 0
        player = newPlayer
        installEndObserver(onDidEnd: onDidEnd)
        installTimeObserver(onPeriodicTick: onPeriodicTick)
        return newPlayer
    }

    func installEndObserver(onDidEnd: @escaping @MainActor () -> Void) {
        removeEndObserver()
        guard let item = player?.currentItem else { return }
        let token = generation
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                onDidEnd()
            }
        }
    }

    func installTimeObserver(onPeriodicTick: @escaping @MainActor () -> Void) {
        removeTimeObserver()
        guard let scheduledPlayer = player else { return }
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = scheduledPlayer.addPeriodicTimeObserver(
            forInterval: interval,
            queue: .main
        ) { [weak self, weak scheduledPlayer] _ in
            Task { @MainActor [weak self, weak scheduledPlayer] in
                guard let self, let scheduledPlayer, self.player === scheduledPlayer else { return }
                onPeriodicTick()
            }
        }
    }

    func removeEndObserver() {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }

    func removeTimeObserver() {
        guard let timeObserver, let player else { return }
        player.removeTimeObserver(timeObserver)
        self.timeObserver = nil
    }

    deinit {
        player?.pause()
        resourceScope?.stopAccessingSecurityScopedResource()
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let timeObserver, let player { player.removeTimeObserver(timeObserver) }
    }
}

@MainActor
final class PresentationSession: NSObject, ObservableObject {
    enum BackgroundAudioPlaybackState: Equatable {
        case stopped
        case paused
        case playing
    }

    enum OutputPresentationState: Equatable {
        case stopped
        case presenting(slidesVisible: Bool)
    }

    struct CurrentDeckState: Equatable {
        var document: PresentationDocument? = nil
        var lyricsSourceURL: URL? = nil
        var documentRevision: UInt64 = 0

        var slides: [Slide] { document?.materializedSlides ?? [] }
        var pdfSlideSource: PDFSlideSource? { document?.soleVirtualPDFSource }
        var isEmpty: Bool { document?.isEmpty ?? true }
        var slideCount: Int { document?.slideCount ?? 0 }
        var firstSlideID: Slide.ID? { document?.firstSlideID }
    }

    @Published private(set) var currentDeck = CurrentDeckState()
    var presentationDocument: PresentationDocument? { currentDeck.document }
    /// Prefer `setSlides` / `setPresentationDocument`. Direct assignment syncs the
    /// presentation document for tests and legacy call sites.
    var slides: [Slide] {
        get { currentDeck.slides }
        set {
            currentDeck = CurrentDeckState(
                document: newValue.isEmpty ? nil : .slides(newValue),
                lyricsSourceURL: newValue.isEmpty ? nil : currentDeck.lyricsSourceURL,
                documentRevision: currentDeck.documentRevision &+ 1
            )
            scheduleOutputChange()
        }
    }
    var currentLyricsSourceURL: URL? { currentDeck.lyricsSourceURL }
    var pdfSlideSource: PDFSlideSource? { currentDeck.pdfSlideSource }
    @Published var currentSlideID: Slide.ID? { didSet { scheduleOutputChange() } }
    private(set) var outputPresentationState: OutputPresentationState = .stopped
    var isPresenting: Bool {
        get {
            if case .presenting = outputPresentationState { return true }
            return false
        }
        set {
            let next: OutputPresentationState = newValue
                ? .presenting(slidesVisible: isPresenting ? areSlidesVisible : true)
                : .stopped
            guard outputPresentationState != next else { return }
            objectWillChange.send()
            outputPresentationState = next
            scheduleOutputChange()
        }
    }
    @Published var videoMuted = false { didSet { outputCoordinator.refreshMedia() } }
    @Published var videoPaused = false { didSet { outputCoordinator.refreshMedia() } }
    @Published var videoLoop = false { didSet { outputCoordinator.refreshMedia() } }
    @Published var videoFill = false { didSet { outputCoordinator.refreshMedia() } }
    @Published private(set) var videoSeekRevision = 0
    private(set) var videoSeekTarget: Double = 0
    let playbackProgress = PlaybackProgressStore()
    private enum BackgroundVisualSlot {
        case empty
        case selected(url: URL, access: SecurityScopedAccess, visible: Bool)
    }
    private var backgroundVisual: BackgroundVisualSlot = .empty
    var backgroundVisualURL: URL? {
        if case .selected(let url, _, _) = backgroundVisual { return url }
        return nil
    }
    var isBackgroundVisualVisible: Bool {
        get { outputCoordinator.backgroundVisualState(workspace: outputSourceID).isVisible }
        set { setFallbackBackgroundVisualVisible(newValue) }
    }
    var fallbackBackgroundVisual: (url: URL, visible: Bool)? {
        guard case .selected(let url, _, let visible) = backgroundVisual else { return nil }
        return (url, visible)
    }
    func setFallbackBackgroundVisualVisible(_ visible: Bool) {
        guard case .selected(let url, let access, let current) = backgroundVisual,
              current != visible else { return }
        objectWillChange.send()
        backgroundVisual = .selected(url: url, access: access, visible: visible)
    }
    private let backgroundAudio = BackgroundAudioSlot()
    var backgroundAudioURL: URL? { backgroundAudio.url }
    var backgroundAudioPlaybackState: BackgroundAudioPlaybackState { backgroundAudio.playbackState }
    var backgroundAudioLoop: Bool { backgroundAudio.loop }
    var backgroundAudioVolume: Double { backgroundAudio.volume }
    var areSlidesVisible: Bool {
        get {
            if case .presenting(let slidesVisible) = outputPresentationState { return slidesVisible }
            return false
        }
        set {
            guard case .presenting(let current) = outputPresentationState, current != newValue else { return }
            objectWillChange.send()
            outputPresentationState = .presenting(slidesVisible: newValue)
            scheduleOutputChange()
        }
    }

    private var currentResourceScope: SecurityScopedAccess?
    var backgroundSettings: WorkspaceBackgroundSettings {
        outputCoordinator.profiles.backgroundPreferences.settings(for: outputSourceID)
    }
    var referencedFileURLs: Set<URL> {
        var urls = Set((presentationDocument?.sourceURLs ?? []).map(\.standardizedFileURL))
        if let currentLyricsSourceURL { urls.insert(currentLyricsSourceURL.standardizedFileURL) }
        for url in [backgroundVisualURL, currentResourceScope?.url].compactMap({ $0 }) {
            urls.insert(url.standardizedFileURL)
        }
        urls.formUnion(backgroundAudio.referencedFileURLs)
        return urls
    }

    private static func sourceFileURLs(in document: PresentationDocument, lyricsSourceURL: URL?) -> [URL] {
        var urls = document.sourceURLs
        if !document.isEmpty, let lyricsSourceURL { urls.append(lyricsSourceURL) }
        return urls
    }

    private func canAcquireFile(_ url: URL?) -> Bool {
        url.map { outputCoordinator.fileAdmissionProblem(for: $0) == nil } ?? true
    }

    func setCurrentResourceScope(_ url: URL?) {
        guard canAcquireFile(url) else { return }
        guard currentResourceScope?.url != url else { return }
        currentResourceScope?.release()
        currentResourceScope = nil
        if let url {
            let access = SecurityScopedAccess(url: url)
            if access.didStartAccess { currentResourceScope = access }
        }
    }
    var backgroundAudioGain: ProgramAudioGain { backgroundAudio.gain }
    var backgroundAudioHasStandaloneLocalRoute: Bool { backgroundAudio.hasStandaloneLocalRoute }
    var programBackgroundAudioPlayer: AVPlayer? { backgroundAudio.player }

    // The app owns injected coordinators; a standalone session owns its test/runtime
    // coordinator. Prepared Current retention must not form an app/session cycle.
    private let standaloneOutputCoordinator: OutputCoordinator?
    private unowned let linkedOutputCoordinator: OutputCoordinator
    var outputCoordinator: OutputCoordinator { linkedOutputCoordinator }
    let projectionDisplays: ProjectionDisplayManager
    var activePresentationTarget: ProjectionMonitorTarget? { outputCoordinator.audienceTarget(workspace: outputSourceID) }
    @Published var projectionDisplayIssue: String?
    private var currentThumbnailColumnCount: Int = 1
    var documentRevision: UInt64 { currentDeck.documentRevision }
    let pdfDocumentCache = AcceptedPDFSourceCache()
    private enum PendingSlideNavigation {
        case idle
        case queued(count: Int, generation: UUID, actionOrder: UInt64?)
    }
    private var pendingSlideNavigation: PendingSlideNavigation = .idle

    let outputSourceID: UUID
    let outputActionClock: OutputActionClock
    func cancelPendingProjection() {
        pendingSlideNavigation = .idle
    }

    func applyOutputState(running: Bool, visible: Bool) {
        let next: OutputPresentationState = running ? .presenting(slidesVisible: visible) : .stopped
        guard outputPresentationState != next else { return }
        objectWillChange.send()
        outputPresentationState = next
    }

    private var outputChangeScheduled = false

    private func scheduleOutputChange() {
        guard !outputChangeScheduled else { return }
        outputChangeScheduled = true
        // Read the completed model transaction, never @Published's willSet
        // values or an intermediate selection while replacing Current.
        // Controls may outlive their app-owned coordinator during teardown.
        // Deferred work belongs to that exact runtime, not just to the session.
        DispatchQueue.main.async { [weak self, weak coordinator = outputCoordinator] in
            guard let self, let coordinator else { return }
            self.outputChangeScheduled = false
            coordinator.passiveLocal(self)
        }
    }

    /// User activation is distinct from model refreshes and hidden navigation.
    func selectCurrentSlide(_ slideID: Slide.ID) {
        guard containsSlide(id: slideID) else { return }
        if currentSlideID != slideID { currentSlideID = slideID }
        requestCurrentProjection()
    }

    /// Synchronous slide step for direct/remote control. Cancels any queued
    /// SwiftUI key-repeat moves and advances the workspace action clock first so
    /// older queued navigation closures can never overwrite this selection.
    @discardableResult
    func stepCurrentSlide(delta: Int) -> Bool {
        guard !isEmpty else { return false }
        let targetIndex: Int
        if let currentID = currentSlideID, let index = slideIndex(for: currentID) {
            targetIndex = max(0, min(slideCount - 1, index + delta))
        } else {
            targetIndex = delta < 0 ? slideCount - 1 : 0
        }
        return selectCurrentSlide(at: targetIndex)
    }

    /// Synchronous slide selection by 0-based index for direct/remote control.
    /// Cancels any queued SwiftUI navigation and advances the workspace action clock.
    @discardableResult
    func selectCurrentSlide(at index: Int) -> Bool {
        guard let target = slide(at: index) else { return false }
        cancelPendingProjection()
        _ = outputActionClock.next()
        selectCurrentSlide(target.id)
        return true
    }

    func requestCurrentProjection() {
        guard (isPresenting && areSlidesVisible) else { return }
        guard outputCoordinator.presentLocal(self, activation: .current) else { return }
    }

    var isBackgroundAudioPlaying: Bool {
        backgroundAudio.isPlaying
    }

    override convenience init() {
        self.init(projectionDisplays: ProjectionDisplayManager())
    }

    init(projectionDisplays: ProjectionDisplayManager,
         sleepPrevention: ProjectionSleepPrevention = ProjectionSleepPrevention(),
         outputCoordinator: OutputCoordinator? = nil, workspaceID: UUID? = nil) {
        self.projectionDisplays = projectionDisplays
        if let outputCoordinator {
            standaloneOutputCoordinator = nil
            linkedOutputCoordinator = outputCoordinator
        } else {
            let coordinator = OutputCoordinator(profiles: OutputProfileStore(monitor: projectionDisplays.target), displays: projectionDisplays, sleepPrevention: sleepPrevention)
            standaloneOutputCoordinator = coordinator
            linkedOutputCoordinator = coordinator
        }
        outputSourceID = workspaceID ?? linkedOutputCoordinator.nextWorkspaceIdentity()
        outputActionClock = linkedOutputCoordinator.program(outputSourceID).actionClock
        super.init()
        backgroundAudio.onWillChange = { [weak self] in self?.objectWillChange.send() }
        self.outputCoordinator.attach(self)
        restoreBackgroundPreferences()
    }

    var currentSlide: Slide? {
        guard let currentSlideID, let presentationDocument else { return nil }
        guard presentationDocument.containsSlide(id: currentSlideID) else { return nil }
        guard let index = presentationDocument.index(of: currentSlideID) else { return nil }
        return presentationDocument.slide(at: index)
    }

    var isEmpty: Bool {
        presentationDocument?.isEmpty ?? true
    }

    var slideCount: Int {
        presentationDocument?.slideCount ?? 0
    }

    var firstSlideID: Slide.ID? {
        presentationDocument?.firstSlideID
    }

    func containsSlide(id: Slide.ID) -> Bool {
        presentationDocument?.containsSlide(id: id) ?? false
    }

    func slide(at index: Int) -> Slide? {
        guard let presentationDocument, index >= 0, index < presentationDocument.slideCount else { return nil }
        return presentationDocument.slide(at: index)
    }

    func slideIndex(for slideID: Slide.ID) -> Int? {
        presentationDocument?.index(of: slideID)
    }

    var hasAvailableBackgroundVisual: Bool {
        outputCoordinator.backgroundVisualState(workspace: outputSourceID).hasAvailableVisual
    }

    @discardableResult
    func setPresentationDocument(
        _ document: PresentationDocument,
        lyricsSourceURL: URL? = nil,
        preferredSelection: Slide.ID? = nil,
        preferredSelectionIndex: Int? = nil
    ) -> Bool {
        guard Self.sourceFileURLs(in: document, lyricsSourceURL: lyricsSourceURL).allSatisfy({ canAcquireFile($0) }) else {
            return false
        }
        // Accept PDF bytes before publishing Current so a failed Load leaves
        // the previous document and its accepted sources intact.
        if document.pdfURLs.isEmpty {
            pdfDocumentCache.clear()
        } else {
            guard pdfDocumentCache.replaceDocumentSources(document.pdfURLs) != nil else { return false }
        }

        let previousSelection = currentSlideID
        currentDeck = CurrentDeckState(
            document: document.isEmpty ? nil : document,
            lyricsSourceURL: document.isEmpty ? nil : lyricsSourceURL,
            documentRevision: currentDeck.documentRevision &+ 1
        )
        scheduleOutputChange()

        // Explicit preferredSelection / preferredSelectionIndex win over a
        // surviving prior Current ID (same-URL reload can keep old page IDs).
        if let preferredSelection, document.containsSlide(id: preferredSelection) {
            currentSlideID = preferredSelection
        } else if let preferredSelectionIndex,
                  (0..<document.slideCount).contains(preferredSelectionIndex) {
            currentSlideID = document.slide(at: preferredSelectionIndex).id
        } else if let previousSelection, document.containsSlide(id: previousSelection) {
            currentSlideID = previousSelection
        } else {
            currentSlideID = document.firstSlideID
        }

        resetVideoPlaybackProgress()
        return true
    }

    @discardableResult
    func setSlides(
        _ slides: [Slide],
        lyricsSourceURL: URL? = nil,
        preferredSelection: Slide.ID? = nil,
        preferredSelectionIndex: Int? = nil
    ) -> Bool {
        setPresentationDocument(
            .slides(slides),
            lyricsSourceURL: lyricsSourceURL,
            preferredSelection: preferredSelection,
            preferredSelectionIndex: preferredSelectionIndex
        )
    }

    @discardableResult
    func setPDFSlideSource(
        _ source: PDFSlideSource,
        preferredSelection: Slide.ID? = nil,
        preferredSelectionIndex: Int? = nil
    ) -> Bool {
        setPresentationDocument(
            .virtualPDF(source),
            preferredSelection: preferredSelection,
            preferredSelectionIndex: preferredSelectionIndex
        )
    }

    func clearSlides() {
        cancelPendingProjection()
        outputCoordinator.clear(for: self)
        pdfDocumentCache.clear()
        currentDeck = CurrentDeckState(
            document: nil,
            lyricsSourceURL: nil,
            documentRevision: currentDeck.documentRevision &+ 1
        )
        scheduleOutputChange()
        currentSlideID = nil
        setCurrentResourceScope(nil)
        resetVideoPlaybackProgress()
    }

    func stopPresentation() {
        outputCoordinator.stop(for: self)
        isPresenting = false
    }

    func showSlides() {
        guard outputCoordinator.presentLocal(self) else { return }
        areSlidesVisible = true
    }

    /// Slide commands require Current content; output and background controls
    /// can still open their destinations independently.
    func toggleSlidesVisibility() {
        guard !isEmpty else { return }
        if isPresenting && areSlidesVisible {
            hideSlides()
        } else {
            if currentSlide == nil { currentSlideID = firstSlideID }
            showSlides()
        }
    }

    func hideSlides() {
        guard isPresenting else { return }
        areSlidesVisible = false
        if outputCoordinator.isRunning(workspace: outputSourceID) { outputCoordinator.hide(for: self) }
    }

    func toggleBackgroundVisualVisibility() {
        let state = outputCoordinator.backgroundVisualState(workspace: outputSourceID)
        guard state.hasAvailableVisual else { return }
        if !isPresenting && !outputCoordinator.hasOpenAudienceOutput(workspace: outputSourceID) {
            guard outputCoordinator.setAudienceBackgroundVisibility(true, for: self) else { return }
            guard outputCoordinator.openBackgroundOutputs(for: self) else { return }
            return
        }
        outputCoordinator.setAudienceBackgroundVisibility(!state.isVisible, for: self)
    }

    func moveSelection(_ delta: Int) {
        enqueueSelectionMove { index, count, _ in
            max(0, min(count - 1, index + delta))
        }
    }

    func setCurrentThumbnailColumnCount(_ columnCount: Int) {
        currentThumbnailColumnCount = max(1, columnCount)
    }

    func moveSelection(direction: ThumbnailGridNavigationDirection) {
        enqueueSelectionMove { index, count, columnCount in
            ThumbnailGridLayout.fixedColumnCount(columnCount).selectionTargetIndex(
                from: index,
                itemCount: count,
                direction: direction
            )
        }
    }

    private func enqueueSelectionMove(_ targetIndex: @escaping (Int, Int, Int) -> Int) {
        let revision = documentRevision
        let generation: UUID
        let nextCount: Int
        let nextActionOrder: UInt64?
        switch pendingSlideNavigation {
        case .idle:
            generation = UUID()
            nextCount = 1
            nextActionOrder = (isPresenting && areSlidesVisible) ? outputActionClock.next() : nil
        case .queued(let count, let existingGeneration, let existingOrder):
            generation = existingGeneration
            nextCount = count + 1
            nextActionOrder = (isPresenting && areSlidesVisible) ? outputActionClock.next() : existingOrder
        }
        pendingSlideNavigation = .queued(count: nextCount, generation: generation, actionOrder: nextActionOrder)
        // SwiftUI can invoke onKeyPress during its update pass. Resolve each
        // queued move in order, after that pass, against the same Current document.
        DispatchQueue.main.async { [weak self, weak coordinator = outputCoordinator] in
            guard let self, let coordinator,
                  coordinator.preparedSession(workspace: self.outputSourceID) === self else { return }
            guard case .queued(let count, let activeGeneration, let actionOrder) = self.pendingSlideNavigation,
                  activeGeneration == generation else { return }
            let remainingCount = count - 1
            if remainingCount > 0 {
                self.pendingSlideNavigation = .queued(
                    count: remainingCount,
                    generation: activeGeneration,
                    actionOrder: actionOrder
                )
            } else {
                self.pendingSlideNavigation = .idle
            }
            guard self.documentRevision == revision, !self.isEmpty else { return }
            if let order = actionOrder, order != self.outputActionClock.current { return }
            let nextID: Slide.ID?
            if let currentID = self.currentSlideID, let index = self.slideIndex(for: currentID) {
                let nextIndex = targetIndex(index, self.slideCount, self.currentThumbnailColumnCount)
                nextID = self.slide(at: nextIndex)?.id
            } else {
                nextID = self.firstSlideID
            }
            if self.currentSlideID != nextID, let nextID {
                if remainingCount == 0 { self.selectCurrentSlide(nextID) }
                else { self.currentSlideID = nextID }
            }
        }
    }

    func seekVideo(to seconds: Double) {
        let clamped = min(max(seconds, 0), max(videoDuration, 0))
        videoSeekTarget = clamped
        playbackProgress.seekVideo(to: clamped)
        videoSeekRevision += 1
        outputCoordinator.refreshMedia()
    }

    var videoPlaybackActionTitle: String {
        playbackProgress.videoPlaybackState == .ended ? "Replay" : videoPaused ? "Play" : "Pause"
    }

    func toggleVideoPlayback() {
        if playbackProgress.videoPlaybackState == .ended {
            // One explicit seek command, preserving the shared player and all
            // destination/audio owners. The runtime resumes after this seek.
            videoSeekTarget = 0
            playbackProgress.seekVideo(to: 0)
            videoSeekRevision += 1
            if videoPaused { videoPaused = false }
            else { outputCoordinator.refreshMedia() }
        } else {
            videoPaused.toggle()
        }
    }

    var videoCurrentTime: Double {
        playbackProgress.videoCurrentTime
    }

    var videoDuration: Double {
        playbackProgress.videoDuration
    }

    var backgroundAudioCurrentTime: Double {
        playbackProgress.backgroundAudioCurrentTime
    }

    var backgroundAudioDuration: Double {
        playbackProgress.backgroundAudioDuration
    }

    func updateVideoPlaybackProgress(currentTime: Double, duration: Double) {
        playbackProgress.updateVideo(currentTime: currentTime, duration: duration)
    }

    func resetVideoPlaybackProgress() {
        playbackProgress.resetVideo()
        videoSeekTarget = 0
        videoSeekRevision += 1
        outputCoordinator.refreshMedia()
    }

    @discardableResult
    func setBackgroundVisual(_ url: URL?) -> Bool {
        guard outputCoordinator.profiles.document.workspaces.contains(where: { $0.id == outputSourceID }),
              canAcquireFile(url) else { return false }
        switch (backgroundVisual, url) {
        case (.empty, nil):
            return true
        case (.selected(let currentURL, let access, let visible), .some(let nextURL)) where currentURL == nextURL:
            if !visible {
                objectWillChange.send()
                backgroundVisual = .selected(url: currentURL, access: access, visible: true)
            }
            return true
        case (.selected(_, let oldAccess, _), nil):
            objectWillChange.send()
            oldAccess.release()
            backgroundVisual = .empty
            return true
        case (.selected(_, let oldAccess, _), .some(let nextURL)):
            objectWillChange.send()
            oldAccess.release()
            backgroundVisual = .selected(url: nextURL, access: SecurityScopedAccess(url: nextURL), visible: true)
            return true
        case (.empty, .some(let nextURL)):
            objectWillChange.send()
            backgroundVisual = .selected(url: nextURL, access: SecurityScopedAccess(url: nextURL), visible: true)
            return true
        }
    }

    /// Restoration prepares the app-retained runtime once. Reopening controls
    /// observes that runtime rather than importing another selection into it.
    private func restoreBackgroundPreferences() {
        let preferences = outputCoordinator.profiles.backgroundPreferences
        let settings = backgroundSettings
        let values = settings.values
        backgroundAudio.restorePreferences(loop: values.audioLoop, volume: values.audioVolume)
        if let visual = preferences.resolveBookmark(values.visualBookmark), canAcquireFile(visual.url) {
            if let updated = visual.updatedBookmark { settings.setVisualBookmark(updated) }
            setBackgroundVisual(visual.url)
        }
        if let audio = preferences.resolveBookmark(values.audioBookmark), canAcquireFile(audio.url) {
            if let updated = audio.updatedBookmark { settings.setAudioBookmark(updated) }
            setBackgroundAudio(url: audio.url, autoplay: false)
        }
    }

    @discardableResult
    func selectBackgroundAudio(_ url: URL) -> Bool {
        guard outputCoordinator.profiles.document.workspaces.contains(where: { $0.id == outputSourceID }),
              canAcquireFile(url) else { return false }
        guard let bookmark = outputCoordinator.profiles.backgroundPreferences.createBookmark(url) else {
            outputCoordinator.reportBackgroundAudioEditIssue("The selected audio file could not be saved. Choose the file again.", workspace: outputSourceID)
            return false
        }
        guard saveBackgroundAudioPreference({ $0.setAudioBookmark(bookmark) }) else { return false }
        return setBackgroundAudio(url: url, autoplay: true)
    }

    private func saveBackgroundAudioPreference(_ change: (WorkspaceBackgroundSettings) -> Bool) -> Bool {
        guard change(backgroundSettings) else {
            outputCoordinator.reportBackgroundAudioEditIssue(outputCoordinator.profiles.recoveryNotice
                ?? "The workspace audio settings could not be saved.", workspace: outputSourceID)
            return false
        }
        outputCoordinator.reportBackgroundAudioEditIssue(nil, workspace: outputSourceID)
        return true
    }

    @discardableResult
    func setBackgroundAudio(url: URL?, autoplay: Bool) -> Bool {
        guard outputCoordinator.profiles.document.workspaces.contains(where: { $0.id == outputSourceID }),
              canAcquireFile(url) else { return false }
        if backgroundAudio.url == url {
            if autoplay {
                playBackgroundAudio()
            }
            return true
        }
        backgroundAudio.setURL(url)
        configureBackgroundAudioPlayer(for: url, autoplay: autoplay)
        return true
    }

    func playBackgroundAudio() {
        guard outputCoordinator.profiles.document.workspaces.contains(where: { $0.id == outputSourceID }),
              let url = backgroundAudio.url, canAcquireFile(url) else { return }
        guard let player = backgroundAudio.player else {
            configureBackgroundAudioPlayer(for: url, autoplay: true)
            return
        }
        backgroundAudio.hasStandaloneLocalRoute = outputCoordinator.canPlayStandaloneBackgroundAudio(workspace: outputSourceID)
        outputCoordinator.claimBackgroundAudio(self)
        backgroundAudio.bumpGeneration()
        configureBackgroundAudioObservers()
        outputCoordinator.refreshMedia()
        player.play()
        backgroundAudio.setPlaybackState(.playing)
    }

    func pauseBackgroundAudio() {
        backgroundAudio.pause(hasSource: backgroundAudio.url != nil)
        refreshBackgroundAudioProgress()
    }

    func stopBackgroundAudioPlayback() {
        backgroundAudio.stopPlayback()
        playbackProgress.seekBackgroundAudio(to: 0)
    }

    @discardableResult
    func clearBackgroundAudio() -> Bool {
        if outputCoordinator.profiles.document.workspaces.contains(where: { $0.id == outputSourceID }),
           !saveBackgroundAudioPreference({ $0.setAudioBookmark("") }) { return false }
        backgroundAudio.teardownPlayerAndScope()
        backgroundAudio.setURL(nil)
        playbackProgress.resetBackgroundAudio()
        outputCoordinator.releaseBackgroundAudio(self)
        return true
    }

    @discardableResult
    func setBackgroundAudioLoop(_ loop: Bool) -> Bool {
        guard saveBackgroundAudioPreference({ $0.setAudioLoop(loop) }) else { return false }
        backgroundAudio.setLoop(loop)
        return true
    }

    @discardableResult
    func setBackgroundAudioVolume(_ volume: Double) -> Bool {
        let clamped = min(max(volume, 0.0), 1.0)
        guard saveBackgroundAudioPreference({ $0.setAudioVolume(clamped) }) else { return false }
        backgroundAudio.setVolume(clamped)
        updateBackgroundAudioLocalPlayback(enabled: outputCoordinator.localBackgroundAudioEnabled(workspace: outputSourceID))
        outputCoordinator.refreshMedia()
        return true
    }

    func updateBackgroundAudioLocalPlayback(enabled: Bool) {
        backgroundAudio.updateLocalPlayback(enabled: enabled)
    }

    func seekBackgroundAudio(to time: Double) {
        guard let player = backgroundAudio.player else { return }
        let clamped = min(max(time, 0), backgroundAudioDuration)
        playbackProgress.seekBackgroundAudio(to: clamped)
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600))
    }

    func refreshBackgroundAudioProgress() {
        guard let player = backgroundAudio.player else {
            playbackProgress.resetBackgroundAudio()
            return
        }
        let current = player.currentTime().seconds
        let duration = player.currentItem?.duration.seconds ?? 0
        playbackProgress.updateBackgroundAudio(currentTime: current, duration: duration)
    }

    private func configureBackgroundAudioPlayer(for url: URL?, autoplay: Bool) {
        guard canAcquireFile(url) else { return }
        backgroundAudio.teardownPlayerAndScope()
        playbackProgress.resetBackgroundAudio()
        guard let url else { outputCoordinator.releaseBackgroundAudio(self); return }
        let standalone = autoplay && outputCoordinator.canPlayStandaloneBackgroundAudio(workspace: outputSourceID)
        if autoplay { outputCoordinator.claimBackgroundAudio(self) }
        let player = backgroundAudio.installPlayer(
            for: url,
            localVolumeEnabled: outputCoordinator.localBackgroundAudioEnabled(workspace: outputSourceID),
            standaloneLocalRoute: standalone,
            onDidEnd: { [weak self, weak coordinator = outputCoordinator] in
                guard let self, let coordinator,
                      coordinator.profiles.document.workspaces.contains(where: { $0.id == self.outputSourceID }),
                      coordinator.audioSession === self else { return }
                self.handleBackgroundAudioEnded()
            },
            onPeriodicTick: { [weak self, weak coordinator = outputCoordinator] in
                guard let self, let coordinator,
                      coordinator.profiles.document.workspaces.contains(where: { $0.id == self.outputSourceID }) else { return }
                self.refreshBackgroundAudioProgress()
            }
        )
        refreshBackgroundAudioProgress()
        outputCoordinator.refreshMedia()
        if autoplay {
            player.play()
            backgroundAudio.setPlaybackState(.playing)
        }
    }

    private func configureBackgroundAudioObservers() {
        backgroundAudio.installEndObserver { [weak self, weak coordinator = outputCoordinator] in
            guard let self, let coordinator,
                  coordinator.profiles.document.workspaces.contains(where: { $0.id == self.outputSourceID }),
                  coordinator.audioSession === self else { return }
            self.handleBackgroundAudioEnded()
        }
        backgroundAudio.installTimeObserver { [weak self, weak coordinator = outputCoordinator] in
            guard let self, let coordinator,
                  coordinator.profiles.document.workspaces.contains(where: { $0.id == self.outputSourceID }) else { return }
            self.refreshBackgroundAudioProgress()
        }
    }

    private func handleBackgroundAudioEnded() {
        guard let player = backgroundAudio.player else { return }
        if backgroundAudio.loop {
            player.seek(to: .zero)
            playbackProgress.seekBackgroundAudio(to: 0)
            player.play()
            backgroundAudio.setPlaybackState(.playing)
        } else {
            backgroundAudio.setPlaybackState(.stopped)
            refreshBackgroundAudioProgress()
        }
    }

}

struct PDFSlideView: NSViewRepresentable {
    let source: AcceptedPDFSource?
    let pageIndex: Int

    func makeNSView(context: Context) -> PDFSlideNSView {
        let view = PDFSlideNSView(frame: .zero)
        update(view)
        return view
    }

    func updateNSView(_ nsView: PDFSlideNSView, context: Context) {
        update(nsView)
    }

    private func update(_ view: PDFSlideNSView) {
        view.display(source: source, pageIndex: pageIndex)
    }
}

/// Native output owns a parsed view of accepted immutable bytes. It never
/// reopens a path or consults private Current's preparation cache.
final class PDFSlideNSView: PDFView {
    private var displayedSourceID: UUID?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        autoScales = true
        displayMode = .singlePage
        displayDirection = .vertical
        backgroundColor = .clear
        displaysPageBreaks = false
        pageBreakMargins = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        displaysAsBook = false
    }

    func display(source: AcceptedPDFSource?, pageIndex: Int) {
        if displayedSourceID != source?.id {
            document = source.flatMap { PDFDocument(data: $0.data) }
            displayedSourceID = source?.id
        }
        if let page = document?.page(at: pageIndex) { go(to: page) }
    }
}

/// Explicit Load validates and retains immutable PDF bytes for every URL in the
/// Current document. Accepted output snapshots keep their own source after clear.
@MainActor
final class AcceptedPDFSourceCache {
    private var sources: [URL: AcceptedPDFSource] = [:]

    init() {}

    /// Replace the document-owned set. Always re-reads bytes so an explicit
    /// same-URL Load replaces the previously accepted document. Prepare the
    /// full set before dropping the previous cache so a mid-flight failure
    /// cannot leave Current without any accepted PDF bytes.
    @discardableResult
    func replaceDocumentSources(_ urls: [URL]) -> [AcceptedPDFSource]? {
        let keys = urls.map(\.standardizedFileURL)
        var preparedSources: [URL: AcceptedPDFSource] = [:]
        var prepared: [AcceptedPDFSource] = []
        for key in keys {
            guard let source = AcceptedPDFSource(url: key), PDFDocument(data: source.data) != nil else {
                return nil
            }
            preparedSources[key] = source
            prepared.append(source)
        }
        sources = preparedSources
        return prepared
    }

    @discardableResult
    func prepareAcceptedSource(for url: URL) -> AcceptedPDFSource? {
        let key = url.standardizedFileURL
        if let cached = sources[key] {
            return cached
        }

        guard let source = AcceptedPDFSource(url: key), PDFDocument(data: source.data) != nil else { return nil }
        sources[key] = source
        return source
    }

    // Acceptance and publication only look up the source captured by explicit
    // Load. They must never reopen a path while an accepted PDF is on output.
    func acceptedSource(for url: URL) -> AcceptedPDFSource? {
        sources[url.standardizedFileURL]
    }

    func clear() {
        sources.removeAll()
    }
}

struct AVPlayerViewRepresentable: NSViewRepresentable {
    let player: AVPlayer?
    let isMuted: Bool
    let isFill: Bool

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = isFill ? .resizeAspectFill : .resizeAspect
        view.player = player
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        nsView.player = player
        nsView.player?.isMuted = isMuted
        nsView.videoGravity = isFill ? .resizeAspectFill : .resizeAspect
    }
}

final class PresentationWindow: NSWindow {
    weak var outputCoordinator: OutputCoordinator?
    var outputDestinationID: UUID?

    override var canBecomeKey: Bool { true }
    // Projection can receive slide shortcuts without replacing the workspace
    // as the app's main document window.
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        WorkspacePresentationCommand.handleKeyEquivalent(event, in: self) || super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: // Esc
            cancelOperation(nil)
        case 123: // Left
            requestMoveSelection(direction: .previousItem)
        case 124: // Right
            requestMoveSelection(direction: .nextItem)
        case 126: // Up
            requestMoveSelection(direction: .previousRow)
        case 125: // Down
            requestMoveSelection(direction: .nextRow)
        case 116: // Page Up
            requestMoveSelection(-1)
        case 121: // Page Down
            requestMoveSelection(1)
        default:
            super.keyDown(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        requestHideSlides()
    }

    private var commandSession: PresentationSession? { outputCoordinator?.commandSession(for: self) }

    private func requestHideSlides() { commandSession?.hideSlides() }

    private func requestMoveSelection(_ delta: Int) {
        commandSession?.moveSelection(delta)
    }

    private func requestMoveSelection(direction: ThumbnailGridNavigationDirection) {
        commandSession?.moveSelection(direction: direction)
    }
}
