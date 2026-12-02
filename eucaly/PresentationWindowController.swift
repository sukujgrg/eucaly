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
final class PresentationSession: NSObject, ObservableObject {
    enum BackgroundAudioPlaybackState: Equatable {
        case stopped
        case paused
        case playing
    }

    private var isApplyingPresentationDocument = false
    @Published private(set) var presentationDocument: PresentationDocument? { didSet { scheduleOutputChange() } }
    /// Prefer `setSlides` / `setPresentationDocument`. Direct assignment syncs the
    /// presentation document for tests and legacy call sites.
    @Published var slides: [Slide] = [] {
        didSet {
            if !isApplyingPresentationDocument {
                isApplyingPresentationDocument = true
                presentationDocument = slides.isEmpty ? nil : .slides(slides)
                pdfSlideSource = nil
                currentDocumentRevision &+= 1
                isApplyingPresentationDocument = false
            }
            scheduleOutputChange()
        }
    }
    @Published private(set) var currentLyricsSourceURL: URL?
    @Published private(set) var pdfSlideSource: PDFSlideSource? { didSet { scheduleOutputChange() } }
    @Published var currentSlideID: Slide.ID? { didSet { scheduleOutputChange() } }
    private var isPresentingStorage = false
    var isPresenting: Bool {
        get { isPresentingStorage }
        set {
            guard isPresentingStorage != newValue else { return }
            objectWillChange.send()
            isPresentingStorage = newValue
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
    @Published private(set) var backgroundVisualURL: URL? = nil
    @Published var isBackgroundVisualVisible = true
    @Published private(set) var backgroundAudioURL: URL? = nil
    @Published private(set) var backgroundAudioPlaybackState = BackgroundAudioPlaybackState.stopped
    @Published private(set) var backgroundAudioLoop = true
    @Published private(set) var backgroundAudioVolume: Double = 1.0
    private var areSlidesVisibleStorage = true
    var areSlidesVisible: Bool {
        get { areSlidesVisibleStorage }
        set {
            guard areSlidesVisibleStorage != newValue else { return }
            objectWillChange.send()
            areSlidesVisibleStorage = newValue
            scheduleOutputChange()
        }
    }

    private var currentResourceScope: URL?
    private var audioResourceScope: URL?
    private var backgroundVisualResourceScope: URL?
    var backgroundSettings: WorkspaceBackgroundSettings {
        outputCoordinator.profiles.backgroundPreferences.settings(for: outputSourceID)
    }
    var referencedFileURLs: Set<URL> {
        var urls = Set((presentationDocument?.sourceURLs ?? []).map(\.standardizedFileURL))
        if let currentLyricsSourceURL { urls.insert(currentLyricsSourceURL.standardizedFileURL) }
        for url in [backgroundVisualURL, backgroundAudioURL, currentResourceScope, audioResourceScope,
                    (backgroundAudioPlayer?.currentItem?.asset as? AVURLAsset)?.url].compactMap({ $0 }) {
            urls.insert(url.standardizedFileURL)
        }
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
        guard currentResourceScope != url else { return }
        currentResourceScope?.stopAccessingSecurityScopedResource(); currentResourceScope = nil
        if let url, url.startAccessingSecurityScopedResource() { currentResourceScope = url }
    }
    private var backgroundAudioGeneration = UUID()
    private var backgroundAudioPlayer: AVPlayer?
    let backgroundAudioGain = ProgramAudioGain()
    // An explicit Play without an NDI route may request standalone local
    // music. Output transfers/closure never create that request implicitly.
    private(set) var backgroundAudioHasStandaloneLocalRoute = false
    var programBackgroundAudioPlayer: AVPlayer? { backgroundAudioPlayer }
    private var backgroundAudioEndObserver: NSObjectProtocol?
    private var backgroundAudioTimeObserver: Any?

    // The app owns injected coordinators; a standalone session owns its test/runtime
    // coordinator. Prepared Current retention must not form an app/session cycle.
    private let standaloneOutputCoordinator: OutputCoordinator?
    private unowned let linkedOutputCoordinator: OutputCoordinator
    var outputCoordinator: OutputCoordinator { linkedOutputCoordinator }
    let projectionDisplays: ProjectionDisplayManager
    var activePresentationTarget: ProjectionMonitorTarget? { outputCoordinator.audienceTarget(workspace: outputSourceID) }
    @Published var projectionDisplayIssue: String?
    private var currentThumbnailColumnCount: Int = 1
    private var currentDocumentRevision: UInt64 = 0
    var documentRevision: UInt64 { currentDocumentRevision }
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
        guard isPresentingStorage != running || areSlidesVisibleStorage != visible else { return }
        objectWillChange.send()
        isPresentingStorage = running
        areSlidesVisibleStorage = visible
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

    func requestCurrentProjection() {
        guard (isPresenting && areSlidesVisible) else { return }
        guard outputCoordinator.presentLocal(self, activation: .current) else { return }
    }

    var isBackgroundAudioPlaying: Bool {
        backgroundAudioPlaybackState == .playing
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
        self.outputCoordinator.attach(self)
        restoreBackgroundPreferences()
    }

    deinit {
        currentResourceScope?.stopAccessingSecurityScopedResource(); audioResourceScope?.stopAccessingSecurityScopedResource()
        backgroundVisualResourceScope?.stopAccessingSecurityScopedResource()
        if let backgroundAudioEndObserver { NotificationCenter.default.removeObserver(backgroundAudioEndObserver) }
        if let backgroundAudioTimeObserver, let backgroundAudioPlayer { backgroundAudioPlayer.removeTimeObserver(backgroundAudioTimeObserver) }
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
        if outputCoordinator.backgroundVisualVisibility(workspace: outputSourceID) != nil { return true }
        guard let url = backgroundVisualURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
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

        currentDocumentRevision &+= 1
        let previousSelection = currentSlideID
        isApplyingPresentationDocument = true
        presentationDocument = document.isEmpty ? nil : document
        pdfSlideSource = document.soleVirtualPDFSource
        slides = document.materializedSlides
        isApplyingPresentationDocument = false
        currentLyricsSourceURL = document.isEmpty ? nil : lyricsSourceURL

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
        currentDocumentRevision &+= 1
        pdfDocumentCache.clear()
        isApplyingPresentationDocument = true
        presentationDocument = nil
        slides = []
        pdfSlideSource = nil
        isApplyingPresentationDocument = false
        currentLyricsSourceURL = nil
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
        guard hasAvailableBackgroundVisual else { return }
        if !isPresenting && !outputCoordinator.hasOpenAudienceOutput(workspace: outputSourceID) {
            guard outputCoordinator.setAudienceBackgroundVisibility(true, for: self) else { return }
            guard outputCoordinator.openBackgroundOutputs(for: self) else { return }
            return
        }
        let visible = outputCoordinator.backgroundVisualVisibility(workspace: outputSourceID) ?? isBackgroundVisualVisible
        outputCoordinator.setAudienceBackgroundVisibility(!visible, for: self)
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
        let revision = currentDocumentRevision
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
            guard self.currentDocumentRevision == revision, !self.isEmpty else { return }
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
        if backgroundVisualURL != url {
            backgroundVisualResourceScope?.stopAccessingSecurityScopedResource()
            backgroundVisualResourceScope = nil
            if let url, url.startAccessingSecurityScopedResource() { backgroundVisualResourceScope = url }
        }
        backgroundVisualURL = url
        isBackgroundVisualVisible = (url != nil)
        return true
    }

    /// Restoration prepares the app-retained runtime once. Reopening controls
    /// observes that runtime rather than importing another selection into it.
    private func restoreBackgroundPreferences() {
        let preferences = outputCoordinator.profiles.backgroundPreferences
        let settings = backgroundSettings
        let values = settings.values
        backgroundAudioLoop = values.audioLoop
        backgroundAudioVolume = values.audioVolume
        backgroundAudioGain.set(Float(values.audioVolume))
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
        if backgroundAudioURL == url {
            if autoplay {
                playBackgroundAudio()
            }
            return true
        }
        backgroundAudioURL = url
        configureBackgroundAudioPlayer(for: url, autoplay: autoplay)
        return true
    }

    func playBackgroundAudio() {
        guard outputCoordinator.profiles.document.workspaces.contains(where: { $0.id == outputSourceID }),
              let url = backgroundAudioURL, canAcquireFile(url) else { return }
        guard let player = backgroundAudioPlayer else {
            configureBackgroundAudioPlayer(for: url, autoplay: true)
            return
        }
        backgroundAudioHasStandaloneLocalRoute = outputCoordinator.canPlayStandaloneBackgroundAudio(workspace: outputSourceID)
        outputCoordinator.claimBackgroundAudio(self)
        backgroundAudioGeneration = UUID()
        configureBackgroundAudioEndObserver()
        configureBackgroundAudioTimeObserver()
        outputCoordinator.refreshMedia()
        player.play()
        backgroundAudioPlaybackState = .playing
    }

    func pauseBackgroundAudio() {
        backgroundAudioGeneration = UUID()
        backgroundAudioPlayer?.pause()
        backgroundAudioPlaybackState = backgroundAudioURL == nil ? .stopped : .paused
        refreshBackgroundAudioProgress()
    }

    func stopBackgroundAudioPlayback() {
        backgroundAudioGeneration = UUID()
        backgroundAudioPlayer?.pause()
        backgroundAudioPlayer?.seek(to: .zero)
        playbackProgress.seekBackgroundAudio(to: 0)
        backgroundAudioPlaybackState = .stopped
    }

    @discardableResult
    func clearBackgroundAudio() -> Bool {
        if outputCoordinator.profiles.document.workspaces.contains(where: { $0.id == outputSourceID }),
           !saveBackgroundAudioPreference({ $0.setAudioBookmark("") }) { return false }
        stopBackgroundAudioPlayback()
        removeBackgroundAudioTimeObserver()
        backgroundAudioPlayer = nil
        backgroundAudioHasStandaloneLocalRoute = false
        audioResourceScope?.stopAccessingSecurityScopedResource(); audioResourceScope = nil
        backgroundAudioURL = nil
        playbackProgress.resetBackgroundAudio()
        removeBackgroundAudioEndObserver()
        outputCoordinator.releaseBackgroundAudio(self)
        return true
    }

    @discardableResult
    func setBackgroundAudioLoop(_ loop: Bool) -> Bool {
        guard saveBackgroundAudioPreference({ $0.setAudioLoop(loop) }) else { return false }
        backgroundAudioLoop = loop
        return true
    }

    @discardableResult
    func setBackgroundAudioVolume(_ volume: Double) -> Bool {
        let clamped = min(max(volume, 0.0), 1.0)
        guard saveBackgroundAudioPreference({ $0.setAudioVolume(clamped) }) else { return false }
        backgroundAudioVolume = clamped
        backgroundAudioGain.set(Float(clamped))
        updateBackgroundAudioLocalPlayback(enabled: outputCoordinator.localBackgroundAudioEnabled(workspace: outputSourceID))
        outputCoordinator.refreshMedia()
        return true
    }

    func updateBackgroundAudioLocalPlayback(enabled: Bool) {
        backgroundAudioPlayer?.volume = enabled ? Float(backgroundAudioVolume) : 0
    }

    func seekBackgroundAudio(to time: Double) {
        guard let player = backgroundAudioPlayer else { return }
        let clamped = min(max(time, 0), backgroundAudioDuration)
        playbackProgress.seekBackgroundAudio(to: clamped)
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600))
    }

    func refreshBackgroundAudioProgress() {
        guard let player = backgroundAudioPlayer else {
            playbackProgress.resetBackgroundAudio()
            return
        }
        let current = player.currentTime().seconds
        let duration = player.currentItem?.duration.seconds ?? 0
        playbackProgress.updateBackgroundAudio(currentTime: current, duration: duration)
    }

    private func configureBackgroundAudioPlayer(for url: URL?, autoplay: Bool) {
        guard canAcquireFile(url) else { return }
        backgroundAudioGeneration = UUID()
        backgroundAudioPlayer?.pause()
        removeBackgroundAudioTimeObserver()
        backgroundAudioPlayer = nil
        backgroundAudioPlaybackState = .stopped
        playbackProgress.resetBackgroundAudio()
        removeBackgroundAudioEndObserver()

        audioResourceScope?.stopAccessingSecurityScopedResource(); audioResourceScope = nil
        backgroundAudioHasStandaloneLocalRoute = false
        guard let url else { outputCoordinator.releaseBackgroundAudio(self); return }
        if url.startAccessingSecurityScopedResource() { audioResourceScope = url }
        backgroundAudioHasStandaloneLocalRoute = autoplay && outputCoordinator.canPlayStandaloneBackgroundAudio(workspace: outputSourceID)
        if autoplay { outputCoordinator.claimBackgroundAudio(self) }

        let player = AVPlayer(url: url)
        backgroundAudioGain.set(Float(backgroundAudioVolume))
        player.volume = outputCoordinator.localBackgroundAudioEnabled(workspace: outputSourceID) ? Float(backgroundAudioVolume) : 0
        backgroundAudioPlayer = player
        configureBackgroundAudioEndObserver()
        configureBackgroundAudioTimeObserver()
        refreshBackgroundAudioProgress()
        outputCoordinator.refreshMedia()
        if autoplay {
            player.play()
            backgroundAudioPlaybackState = .playing
        }
    }

    private func configureBackgroundAudioEndObserver() {
        removeBackgroundAudioEndObserver()
        guard let item = backgroundAudioPlayer?.currentItem else { return }
        let generation = backgroundAudioGeneration
        backgroundAudioEndObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self, weak coordinator = outputCoordinator] _ in
            Task { @MainActor [weak self, weak coordinator] in
                guard let self, let coordinator, self.backgroundAudioGeneration == generation,
                      coordinator.profiles.document.workspaces.contains(where: { $0.id == self.outputSourceID }),
                      coordinator.audioSession === self else { return }
                self.handleBackgroundAudioEnded()
            }
        }
    }
    private func handleBackgroundAudioEnded() {
        guard let player = backgroundAudioPlayer else { return }
        if backgroundAudioLoop {
            player.seek(to: .zero)
            playbackProgress.seekBackgroundAudio(to: 0)
            player.play()
            backgroundAudioPlaybackState = .playing
        } else {
            backgroundAudioPlaybackState = .stopped
            refreshBackgroundAudioProgress()
        }
    }

    private func removeBackgroundAudioEndObserver() {
        if let backgroundAudioEndObserver {
            NotificationCenter.default.removeObserver(backgroundAudioEndObserver)
            self.backgroundAudioEndObserver = nil
        }
    }

    private func configureBackgroundAudioTimeObserver() {
        removeBackgroundAudioTimeObserver()
        guard let backgroundAudioPlayer else { return }
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        backgroundAudioTimeObserver = backgroundAudioPlayer.addPeriodicTimeObserver(
            forInterval: interval,
            queue: .main
        ) { [weak self, weak coordinator = outputCoordinator, weak scheduledPlayer = backgroundAudioPlayer] _ in
            Task { @MainActor [weak self, weak coordinator, weak scheduledPlayer] in
                guard let self, let coordinator, let scheduledPlayer,
                      self.backgroundAudioPlayer === scheduledPlayer,
                      coordinator.profiles.document.workspaces.contains(where: { $0.id == self.outputSourceID }) else { return }
                self.refreshBackgroundAudioProgress()
            }
        }
    }

    private func removeBackgroundAudioTimeObserver() {
        guard let backgroundAudioTimeObserver, let backgroundAudioPlayer else { return }
        backgroundAudioPlayer.removeTimeObserver(backgroundAudioTimeObserver)
        self.backgroundAudioTimeObserver = nil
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
