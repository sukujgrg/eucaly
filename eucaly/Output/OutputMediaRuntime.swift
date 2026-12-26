import AVFoundation
import Combine

/// One program playback owner. Destinations render the same AVPlayer; closing
/// an individual view never resets playback or adds an audio owner.
@MainActor
final class OutputMediaRuntime {
    private nonisolated enum PlaybackPhase: Equatable {
        case live
        case seeking(UUID)
        case ended
        case failed(String)

        var failure: String? {
            if case .failed(let message) = self { return message }
            return nil
        }
    }

    private nonisolated final class ActiveProgram {
        let generation = UUID()
        let url: URL
        let player: AVPlayer
        weak var session: PresentationSession?
        var documentRevision: UInt64?
        var fill = false
        var visible = false
        var seekRevision = -1
        // EOF/failure are runtime facts, independent of the operator's pause intent.
        // They survive unrelated appearance/audio refreshes until an explicit seek
        // or a new program replaces them.
        var phase: PlaybackPhase = .live
        var endObserver: NSObjectProtocol?
        var failureObserver: NSObjectProtocol?
        var playbackObservations: [NSKeyValueObservation] = []
        var timeObserver: Any?
        var durationTask: Task<Void, Never>?

        init(url: URL, player: AVPlayer, session: PresentationSession?) {
            self.url = url
            self.player = player
            self.session = session
        }

        func invalidateMediaHandles() {
            durationTask?.cancel()
            durationTask = nil
            for observation in playbackObservations { observation.invalidate() }
            playbackObservations.removeAll()
            player.pause()
            if let timeObserver { player.removeTimeObserver(timeObserver) }
            if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
            if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
            timeObserver = nil
            endObserver = nil
            failureObserver = nil
        }
    }

    private nonisolated enum ProgramState {
        case idle
        case active(ActiveProgram)
    }

    private nonisolated enum BookmarkState {
        case resolving(task: Task<Void, Never>, admission: (URL) -> OutputCoordinator.FileAcquisitionAdmission)
        // A deferred resolution is intent, not an acquired resource. Its exact
        // reservation releases it for retry after failure or an unrelated removal.
        case deferred(url: URL, reservationID: UUID)
        case resolved(url: URL, access: SecurityScopedAccess)
        case unavailable
    }

    let networkVideoFrames = NetworkSharedVideoFrames()
    let programAudioGain = ProgramAudioGain()
    private let bookmarkResolver: @Sendable (String) async -> URL?
    init(bookmarkResolver: @escaping @Sendable (String) async -> URL? = { bookmark in
        await Task.detached { SecurityScopedBookmarks.resolve(bookmark)?.url }.value
    }) { self.bookmarkResolver = bookmarkResolver }

    private var programState: ProgramState = .idle
    private var activeProgram: ActiveProgram? {
        if case .active(let active) = programState { return active }
        return nil
    }
    var program: AVPlayer? { activeProgram?.player }
    var hasRunningPlayback: Bool {
        program.map { $0.rate != 0 || $0.timeControlStatus == .waitingToPlayAtSpecifiedRate } == true
            || backgrounds.values.contains { $0.wantsPlayback }
    }
    var programFill: Bool { activeProgram?.fill ?? false }
    var isSeekingProgram: Bool {
        if case .seeking = activeProgram?.phase { return true }
        return false
    }
    private var backgrounds: [String: BackgroundResource] = [:]
    // A source belongs to all active profiles that use its bookmark. Appearance
    // customization changes profile identity, not the source or its lifetime.
    private var bookmarks: [String: BookmarkState] = [:]

    var referencedFileURLs: Set<URL> {
        var urls: Set<URL> = []
        for state in bookmarks.values {
            if case .resolved(let url, _) = state { urls.insert(url.standardizedFileURL) }
        }
        urls.formUnion(backgrounds.values.map { $0.url.standardizedFileURL })
        if let url = activeProgram?.url { urls.insert(url.standardizedFileURL) }
        return urls
    }

    func retainsFile(where matches: (URL) -> Bool) -> Bool {
        referencedFileURLs.contains(where: matches)
    }

    private final class BackgroundResource {
        let url: URL
        let player: AVPlayer
        var endObserver: NSObjectProtocol?
        var wantsPlayback = false
        func setPlayback(_ play: Bool) { wantsPlayback = play; if play { player.play() } else { player.pause() } }
        init(url: URL) {
            self.url = url
            player = AVPlayer(url: url); player.allowsExternalPlayback = false; player.isMuted = true
            endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.wantsPlayback else { return }
                    self.player.seek(to: .zero); self.player.play()
                }
            }
        }
        deinit {
            player.pause()
            if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        }
    }

    func updateProgram(slide: Slide?, session: PresentationSession?, running: Bool, visible: Bool,
                       localAudioEnabled: Bool = true, documentRevision: UInt64? = nil,
                       canAcquireFile: (URL) -> Bool = { _ in true }) {
        let url = running ? slide?.videoURL : nil
        let current = activeProgram
        let retryFailedLoad = current?.phase.failure != nil && documentRevision != nil
            && documentRevision != current?.documentRevision
        let replacesProgram = current?.url != url || current?.session !== session || retryFailedLoad
        if let url, replacesProgram, !canAcquireFile(url) { return }
        programAudioGain.set(session?.videoMuted == true ? 0 : 1)
        if replacesProgram {
            stopProgram()
            if let url {
                let player = AVPlayer(url: url); player.allowsExternalPlayback = false
                // Set the local output level before the first play/preroll.
                // NDI reads programme gain separately, before this output gain.
                player.volume = localAudioEnabled ? 1 : 0
                let active = ActiveProgram(url: url, player: player, session: session)
                programState = .active(active)
                let generation = active.generation
                active.timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, let active = self.activeProgram, active.generation == generation else { return }
                        active.session?.updateVideoPlaybackProgress(
                            currentTime: active.player.currentTime().seconds,
                            duration: active.player.currentItem?.duration.seconds ?? 0
                        )
                    }
                }
                active.playbackObservations = [
                    player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
                        Task { @MainActor [weak self] in
                            guard let self, self.activeProgram?.generation == generation else { return }
                            self.refreshProgramPlaybackState()
                        }
                    },
                    player.observe(\.status, options: [.new]) { [weak self] _, _ in
                        Task { @MainActor [weak self] in
                            guard let self, self.activeProgram?.generation == generation else { return }
                            self.refreshProgramPlaybackState()
                        }
                    }
                ]
                if let item = player.currentItem {
                    active.playbackObservations.append(item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
                        Task { @MainActor [weak self] in
                            guard let self, self.activeProgram?.generation == generation else { return }
                            self.refreshProgramPlaybackState()
                        }
                    })
                }
                active.endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, let active = self.activeProgram, active.generation == generation else { return }
                        if case .seeking = active.phase { return }
                        if case .failed = active.phase { return }
                        active.phase = .ended
                        active.session?.updateVideoPlaybackProgress(
                            currentTime: active.player.currentTime().seconds,
                            duration: active.player.currentItem?.duration.seconds ?? 0
                        )
                        if active.session?.videoLoop == true, active.visible, active.session?.videoPaused != true {
                            self.seekProgram(to: 0)
                        }
                        self.refreshProgramPlaybackState()
                    }
                }
                active.failureObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: player.currentItem, queue: .main) { [weak self] note in
                    let message = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
                        ?? "The video could not finish playing. Load it to Current again to retry."
                    MainActor.assumeIsolated {
                        guard let self, let active = self.activeProgram, active.generation == generation else { return }
                        active.phase = .failed(message)
                        self.applyProgramPlaybackIntent()
                        self.refreshProgramPlaybackState()
                    }
                }
                active.durationTask = Task { [weak self] in
                    let duration = try? await AVURLAsset(url: url).load(.duration)
                    guard !Task.isCancelled, let self, let active = self.activeProgram, active.generation == generation else { return }
                    active.session?.updateVideoPlaybackProgress(
                        currentTime: active.player.currentTime().seconds,
                        duration: duration?.seconds ?? 0
                    )
                }
            }
        }
        guard let active = activeProgram else { return }
        active.fill = session?.videoFill ?? false
        active.visible = visible && running
        active.documentRevision = documentRevision
        active.player.volume = localAudioEnabled ? 1 : 0
        active.player.isMuted = session?.videoMuted ?? false
        // Current can hold a replacement document before output accepts it.
        // Its progress reset must not seek the previously accepted live video,
        // including when a later appearance/audio edit refreshes that program.
        if let session, documentRevision == nil || documentRevision == session.documentRevision,
           session.videoSeekRevision != active.seekRevision {
            active.seekRevision = session.videoSeekRevision
            seekProgram(to: session.videoSeekTarget)
        } else if active.phase == .ended, session?.videoLoop == true, active.visible, session?.videoPaused != true {
            seekProgram(to: 0)
        }
        applyProgramPlaybackIntent()
        refreshProgramPlaybackState()
    }

    private func seekProgram(to seconds: Double) {
        guard let active = activeProgram else { return }
        let generation = active.generation, ticket = UUID()
        let wasSeeking: Bool
        if case .seeking = active.phase { wasSeeking = true } else { wasSeeking = false }
        active.phase = .seeking(ticket)
        if !wasSeeking {
            active.session?.objectWillChange.send()
        }
        active.player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] completed in
            Task { @MainActor [weak self] in
                guard let self, let active = self.activeProgram,
                      active.generation == generation,
                      case .seeking(ticket) = active.phase else { return }
                if completed, let duration = active.player.currentItem?.duration.seconds, duration.isFinite,
                   duration > 0, seconds >= duration {
                    active.phase = .ended
                } else {
                    active.phase = .live
                }
                active.session?.objectWillChange.send()
                self.applyProgramPlaybackIntent()
                self.refreshProgramPlaybackState()
            }
        }
    }

    private func applyProgramPlaybackIntent() {
        guard let active = activeProgram else { return }
        if active.visible, active.session?.videoPaused != true, active.phase == .live {
            active.player.play()
        } else { active.player.pause() }
    }

    private func refreshProgramPlaybackState() {
        guard let active = activeProgram else { return }
        if active.player.status == .failed || active.player.currentItem?.status == .failed {
            active.phase = .failed(active.player.currentItem?.error?.localizedDescription ?? active.player.error?.localizedDescription
                ?? "The video could not be played. Load it to Current again to retry.")
        }
        let state: VideoPlaybackState
        switch active.phase {
        case .ended:
            state = .ended
        case .failed(let message):
            state = .failed(message)
        case .seeking:
            state = .waiting
        case .live:
            if active.player.currentItem?.status == .unknown {
                state = .waiting
            } else {
                switch active.player.timeControlStatus {
                case .playing: state = .playing
                case .waitingToPlayAtSpecifiedRate: state = .waiting
                case .paused: state = .paused
                @unknown default: state = .waiting
                }
            }
        }
        active.session?.playbackProgress.updateVideoPlaybackState(state)
    }

    private func stopProgram() {
        guard case .active(let active) = programState else { return }
        let wasSeeking: Bool
        if case .seeking = active.phase { wasSeeking = true } else { wasSeeking = false }
        programState = .idle
        networkVideoFrames.stop(player: active.player)
        active.invalidateMediaHandles()
        if wasSeeking {
            active.session?.objectWillChange.send()
        }
        active.session?.playbackProgress.updateVideoPlaybackState(.stopped)
        active.session = nil
    }

    static func isVideo(_ url: URL) -> Bool { ["mp4", "mov", "m4v", "avi", "mkv"].contains(url.pathExtension.lowercased()) }
    func backgroundURL(for profile: OutputProfile) -> URL? {
        profile.background.bookmark.flatMap {
            if case .resolved(let url, _) = bookmarks[$0] { return url }
            return nil
        }
    }
    private func backgroundKey(_ profile: OutputProfile, url: URL) -> String {
        "\(url.standardizedFileURL.absoluteString)|\(profile.background.whenTextShown)|\(profile.background.whenHidden)|\(profile.background.whenMediaShown)"
    }
    func backgroundPlayer(for profile: OutputProfile) -> AVPlayer? {
        guard let url = backgroundURL(for: profile) else { return nil }
        return backgrounds[backgroundKey(profile, url: url)]?.player
    }
    private func releaseBookmarkState(_ state: BookmarkState) {
        switch state {
        case .resolving(let task, _):
            task.cancel()
        case .resolved(_, let access):
            access.release()
        case .deferred, .unavailable:
            break
        }
    }
    func syncBackgrounds(profiles: [OutputProfile], visible: Bool, media: Bool,
                         canAcquireFile: (URL) -> Bool = { _ in true },
                         makeFileAcquisitionGuard: () -> (URL) -> OutputCoordinator.FileAcquisitionAdmission = { { _ in .allowed } },
                         changed: @escaping () -> Void) {
        let wantedBookmarks = Set(profiles.compactMap(\.background.bookmark).filter { !$0.isEmpty })
        for bookmark in Array(bookmarks.keys) where !wantedBookmarks.contains(bookmark) {
            if let removed = bookmarks.removeValue(forKey: bookmark) {
                releaseBookmarkState(removed)
            }
        }
        for bookmark in wantedBookmarks where bookmarks[bookmark] == nil {
            // Bookmark resolution and filesystem access never run in a View body.
            let resolve = bookmarkResolver
            // Keep the ticket outside the awaiting task: cancellation must
            // release it even if the resolver does not finish cooperatively.
            let admission = makeFileAcquisitionGuard()
            let task = Task { [weak self] in
                let url = await resolve(bookmark)
                guard !Task.isCancelled, let self,
                      case .resolving(_, let admission) = self.bookmarks[bookmark] else { return }
                if let url {
                    switch admission(url) {
                    case .deferred(let reservationID):
                        self.bookmarks[bookmark] = .deferred(url: url, reservationID: reservationID)
                        changed()
                        return
                    case .removed:
                        self.bookmarks[bookmark] = .unavailable
                        changed()
                        return
                    case .allowed:
                        self.bookmarks[bookmark] = .resolved(url: url, access: SecurityScopedAccess(url: url))
                        changed()
                        return
                    }
                }
                self.bookmarks[bookmark] = .unavailable
                changed()
            }
            bookmarks[bookmark] = .resolving(task: task, admission: admission)
        }
        var wanted: [String: (URL, Bool)] = [:]
        for profile in profiles {
            guard let url = backgroundURL(for: profile), Self.isVideo(url) else { continue }
            let config = profile.background
            let showing = config.visible && (!visible ? config.whenHidden : media ? config.whenMediaShown : config.whenTextShown)
            let key = backgroundKey(profile, url: url)
            wanted[key] = (url, (wanted[key]?.1 ?? false) || showing)
        }
        for key in Array(backgrounds.keys) where wanted[key] == nil {
            if let resource = backgrounds.removeValue(forKey: key) { networkVideoFrames.stop(player: resource.player) }
        }
        for (key, value) in wanted {
            if backgrounds[key] == nil {
                guard canAcquireFile(value.0) else { continue }
                backgrounds[key] = BackgroundResource(url: value.0)
            }
            backgrounds[key]?.setPlayback(value.1)
        }
    }
    @discardableResult
    func finishFileRemoval(reservationID: UUID, matching matches: (URL) -> Bool, removed: Bool) -> Bool {
        var needsRetry = false
        for (bookmark, state) in Array(bookmarks) {
            guard case .deferred(let url, let pendingReservationID) = state,
                  pendingReservationID == reservationID else { continue }
            // The coordinator releases its reservation before the next normal
            // refresh. A successful removal must never follow a bookmark into Trash.
            if !removed || !matches(url) {
                bookmarks.removeValue(forKey: bookmark)
                needsRetry = true
            } else {
                bookmarks[bookmark] = .unavailable
            }
        }
        return needsRetry
    }
    var backgroundResourceCount: Int { backgrounds.count }
    func stop() {
        networkVideoFrames.stop()
        stopProgram(); backgrounds.removeAll()
        let previous = bookmarks
        bookmarks.removeAll()
        for state in previous.values { releaseBookmarkState(state) }
    }
    deinit {
        if case .active(let active) = programState {
            active.invalidateMediaHandles()
        }
        for state in bookmarks.values {
            if case .resolving(let task, _) = state {
                task.cancel()
            }
        }
    }
}
