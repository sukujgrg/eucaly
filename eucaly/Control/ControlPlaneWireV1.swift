import Foundation

// MARK: - Strict Coding Key Helper

nonisolated struct AnyCodingKey: CodingKey, Hashable, Sendable {
    let stringValue: String
    let intValue: Int?

    init(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
    }
}

nonisolated enum StrictWireDecodeError: Error, Sendable {
    case unknownKeys([String])
    case unknownTag(field: String, value: String)
    case invalidValue(String)
}

nonisolated func validateStrictKeys(
    in container: KeyedDecodingContainer<AnyCodingKey>,
    allowed: Set<String>
) throws {
    let extras = container.allKeys.map(\.stringValue).filter { !allowed.contains($0) }.sorted()
    if !extras.isEmpty {
        throw StrictWireDecodeError.unknownKeys(extras)
    }
}

// MARK: - Wire Snapshot Types

nonisolated struct GlobalCapabilitiesWire: Codable, Equatable, Sendable {
    let canStopAllOutputs: Bool

    private enum CodingKeys: String, CodingKey {
        case canStopAllOutputs
    }

    init(canStopAllOutputs: Bool) {
        self.canStopAllOutputs = canStopAllOutputs
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        try validateStrictKeys(in: raw, allowed: ["canStopAllOutputs"])
        canStopAllOutputs = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canStopAllOutputs"))
    }
}

nonisolated struct ControlPlaneWireState: Equatable, Sendable {
    let apiVersion: Int
    let serverInstanceId: UUID
    let isInRecoveryMode: Bool
    let recoveryNotice: String?
    let globalBackgroundAudioDestinationId: UUID?
    let isAnyOutputRunning: Bool
    let capabilities: GlobalCapabilitiesWire
    let workspaces: [WorkspaceWireSnapshot]
}

nonisolated struct ControlPlaneWireSnapshot: Codable, Equatable, Sendable {
    let apiVersion: Int
    let serverInstanceId: UUID
    let revision: UInt64
    let isInRecoveryMode: Bool
    let recoveryNotice: String?
    let globalBackgroundAudioDestinationId: UUID?
    let isAnyOutputRunning: Bool
    let capabilities: GlobalCapabilitiesWire
    let workspaces: [WorkspaceWireSnapshot]

    init(state: ControlPlaneWireState, revision: UInt64) {
        self.apiVersion = state.apiVersion
        self.serverInstanceId = state.serverInstanceId
        self.revision = revision
        self.isInRecoveryMode = state.isInRecoveryMode
        self.recoveryNotice = state.recoveryNotice
        self.globalBackgroundAudioDestinationId = state.globalBackgroundAudioDestinationId
        self.isAnyOutputRunning = state.isAnyOutputRunning
        self.capabilities = state.capabilities
        self.workspaces = state.workspaces
    }

    private enum CodingKeys: String, CodingKey {
        case apiVersion
        case serverInstanceId
        case revision
        case isInRecoveryMode
        case recoveryNotice
        case globalBackgroundAudioDestinationId
        case isAnyOutputRunning
        case capabilities
        case workspaces
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(apiVersion, forKey: .apiVersion)
        try c.encode(serverInstanceId, forKey: .serverInstanceId)
        try c.encode(revision, forKey: .revision)
        try c.encode(isInRecoveryMode, forKey: .isInRecoveryMode)
        try c.encode(recoveryNotice, forKey: .recoveryNotice)
        try c.encode(globalBackgroundAudioDestinationId, forKey: .globalBackgroundAudioDestinationId)
        try c.encode(isAnyOutputRunning, forKey: .isAnyOutputRunning)
        try c.encode(capabilities, forKey: .capabilities)
        try c.encode(workspaces, forKey: .workspaces)
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        try validateStrictKeys(in: raw, allowed: [
            "apiVersion", "serverInstanceId", "revision", "isInRecoveryMode",
            "recoveryNotice", "globalBackgroundAudioDestinationId",
            "isAnyOutputRunning", "capabilities", "workspaces",
        ])
        apiVersion = try raw.decode(Int.self, forKey: AnyCodingKey(stringValue: "apiVersion"))
        serverInstanceId = try raw.decode(UUID.self, forKey: AnyCodingKey(stringValue: "serverInstanceId"))
        revision = try raw.decode(UInt64.self, forKey: AnyCodingKey(stringValue: "revision"))
        isInRecoveryMode = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "isInRecoveryMode"))
        recoveryNotice = try raw.decodeIfPresent(String.self, forKey: AnyCodingKey(stringValue: "recoveryNotice"))
        globalBackgroundAudioDestinationId = try raw.decodeIfPresent(UUID.self, forKey: AnyCodingKey(stringValue: "globalBackgroundAudioDestinationId"))
        isAnyOutputRunning = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "isAnyOutputRunning"))
        capabilities = try raw.decode(GlobalCapabilitiesWire.self, forKey: AnyCodingKey(stringValue: "capabilities"))
        workspaces = try raw.decode([WorkspaceWireSnapshot].self, forKey: AnyCodingKey(stringValue: "workspaces"))
    }
}

nonisolated enum SlideMediaKindWire: String, Codable, Equatable, Sendable {
    case lyrics
    case video
    case pdf
    case image
    case capturedWindow

    init(_ kind: Slide.MediaKind) {
        switch kind {
        case .lyrics: self = .lyrics
        case .video: self = .video
        case .pdf: self = .pdf
        case .image: self = .image
        case .capturedWindow: self = .capturedWindow
        }
    }
}

nonisolated enum ProgramPhaseWire: Codable, Equatable, Sendable {
    case stopped
    case standby
    case backgroundOnly
    case live
    case hidden
    case cleared(slidesVisible: Bool)

    init(_ phase: WorkspaceProgramPhase) {
        switch phase {
        case .stopped: self = .stopped
        case .standby: self = .standby
        case .backgroundOnly: self = .backgroundOnly
        case .presenting(.live): self = .live
        case .presenting(.hidden): self = .hidden
        case .presenting(.cleared(let slidesVisible)): self = .cleared(slidesVisible: slidesVisible)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case state
        case slidesVisible
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .stopped: try c.encode("stopped", forKey: .state)
        case .standby: try c.encode("standby", forKey: .state)
        case .backgroundOnly: try c.encode("backgroundOnly", forKey: .state)
        case .live: try c.encode("live", forKey: .state)
        case .hidden: try c.encode("hidden", forKey: .state)
        case .cleared(let slidesVisible):
            try c.encode("cleared", forKey: .state)
            try c.encode(slidesVisible, forKey: .slidesVisible)
        }
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        let state = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "state"))
        switch state {
        case "stopped":
            try validateStrictKeys(in: raw, allowed: ["state"])
            self = .stopped
        case "standby":
            try validateStrictKeys(in: raw, allowed: ["state"])
            self = .standby
        case "backgroundOnly":
            try validateStrictKeys(in: raw, allowed: ["state"])
            self = .backgroundOnly
        case "live":
            try validateStrictKeys(in: raw, allowed: ["state"])
            self = .live
        case "hidden":
            try validateStrictKeys(in: raw, allowed: ["state"])
            self = .hidden
        case "cleared":
            try validateStrictKeys(in: raw, allowed: ["state", "slidesVisible"])
            let visible = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "slidesVisible"))
            self = .cleared(slidesVisible: visible)
        default:
            throw StrictWireDecodeError.unknownTag(field: "state", value: state)
        }
    }
}

nonisolated struct CurrentDeckWire: Codable, Equatable, Sendable {
    let isPrepared: Bool
    let slideCount: Int
    let currentSlideIndex: Int?
    let currentSlideTitle: String?
    let nextSlideTitle: String?
    let currentSlideMediaKind: SlideMediaKindWire?
    let deckFingerprint: String?
    let matchesAcceptedProgram: Bool

    private enum CodingKeys: String, CodingKey {
        case isPrepared
        case slideCount
        case currentSlideIndex
        case currentSlideTitle
        case nextSlideTitle
        case currentSlideMediaKind
        case deckFingerprint
        case matchesAcceptedProgram
    }

    init(
        isPrepared: Bool,
        slideCount: Int,
        currentSlideIndex: Int?,
        currentSlideTitle: String?,
        nextSlideTitle: String?,
        currentSlideMediaKind: SlideMediaKindWire?,
        deckFingerprint: String?,
        matchesAcceptedProgram: Bool
    ) {
        self.isPrepared = isPrepared
        self.slideCount = slideCount
        self.currentSlideIndex = currentSlideIndex
        self.currentSlideTitle = currentSlideTitle
        self.nextSlideTitle = nextSlideTitle
        self.currentSlideMediaKind = currentSlideMediaKind
        self.deckFingerprint = deckFingerprint
        self.matchesAcceptedProgram = matchesAcceptedProgram
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(isPrepared, forKey: .isPrepared)
        try c.encode(slideCount, forKey: .slideCount)
        try c.encode(currentSlideIndex, forKey: .currentSlideIndex)
        try c.encode(currentSlideTitle, forKey: .currentSlideTitle)
        try c.encode(nextSlideTitle, forKey: .nextSlideTitle)
        try c.encode(currentSlideMediaKind, forKey: .currentSlideMediaKind)
        try c.encode(deckFingerprint, forKey: .deckFingerprint)
        try c.encode(matchesAcceptedProgram, forKey: .matchesAcceptedProgram)
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        try validateStrictKeys(in: raw, allowed: [
            "isPrepared", "slideCount", "currentSlideIndex", "currentSlideTitle",
            "nextSlideTitle", "currentSlideMediaKind", "deckFingerprint", "matchesAcceptedProgram",
        ])
        isPrepared = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "isPrepared"))
        slideCount = try raw.decode(Int.self, forKey: AnyCodingKey(stringValue: "slideCount"))
        currentSlideIndex = try raw.decodeIfPresent(Int.self, forKey: AnyCodingKey(stringValue: "currentSlideIndex"))
        currentSlideTitle = try raw.decodeIfPresent(String.self, forKey: AnyCodingKey(stringValue: "currentSlideTitle"))
        nextSlideTitle = try raw.decodeIfPresent(String.self, forKey: AnyCodingKey(stringValue: "nextSlideTitle"))
        currentSlideMediaKind = try raw.decodeIfPresent(SlideMediaKindWire.self, forKey: AnyCodingKey(stringValue: "currentSlideMediaKind"))
        deckFingerprint = try raw.decodeIfPresent(String.self, forKey: AnyCodingKey(stringValue: "deckFingerprint"))
        matchesAcceptedProgram = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "matchesAcceptedProgram"))
    }
}

nonisolated enum PreviewBlockReasonWire: Codable, Equatable, Sendable {
    case controlsClosed
    case editorPreviewOutOfSync
    case fileAdmissionBlocked(message: String)
    case previewUnavailable

    private enum CodingKeys: String, CodingKey {
        case code
        case message
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .controlsClosed:
            try c.encode("controls_closed", forKey: .code)
        case .editorPreviewOutOfSync:
            try c.encode("editor_preview_out_of_sync", forKey: .code)
        case .fileAdmissionBlocked(let message):
            try c.encode("file_admission_blocked", forKey: .code)
            try c.encode(message, forKey: .message)
        case .previewUnavailable:
            try c.encode("preview_unavailable", forKey: .code)
        }
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        let code = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "code"))
        switch code {
        case "controls_closed":
            try validateStrictKeys(in: raw, allowed: ["code"])
            self = .controlsClosed
        case "editor_preview_out_of_sync":
            try validateStrictKeys(in: raw, allowed: ["code"])
            self = .editorPreviewOutOfSync
        case "file_admission_blocked":
            try validateStrictKeys(in: raw, allowed: ["code", "message"])
            let msg = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "message"))
            self = .fileAdmissionBlocked(message: msg)
        case "preview_unavailable":
            try validateStrictKeys(in: raw, allowed: ["code"])
            self = .previewUnavailable
        default:
            throw StrictWireDecodeError.unknownTag(field: "code", value: code)
        }
    }
}

nonisolated enum PreviewWire: Codable, Equatable, Sendable {
    case loading(selectedSlideIndex: Int?)
    case failed(message: String)
    case idle
    case ready(slideCount: Int, selectedSlideIndex: Int?, deckFingerprint: String, notice: String?)
    case blocked(reason: PreviewBlockReasonWire, slideCount: Int, selectedSlideIndex: Int?, deckFingerprint: String, notice: String?)

    private enum CodingKeys: String, CodingKey {
        case state
        case selectedSlideIndex
        case message
        case slideCount
        case deckFingerprint
        case notice
        case reason
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .loading(let selectedSlideIndex):
            try c.encode("loading", forKey: .state)
            try c.encode(selectedSlideIndex, forKey: .selectedSlideIndex)
        case .failed(let message):
            try c.encode("failed", forKey: .state)
            try c.encode(message, forKey: .message)
        case .idle:
            try c.encode("idle", forKey: .state)
        case .ready(let slideCount, let selectedSlideIndex, let deckFingerprint, let notice):
            try c.encode("ready", forKey: .state)
            try c.encode(slideCount, forKey: .slideCount)
            try c.encode(selectedSlideIndex, forKey: .selectedSlideIndex)
            try c.encode(deckFingerprint, forKey: .deckFingerprint)
            try c.encode(notice, forKey: .notice)
        case .blocked(let reason, let slideCount, let selectedSlideIndex, let deckFingerprint, let notice):
            try c.encode("blocked", forKey: .state)
            try c.encode(reason, forKey: .reason)
            try c.encode(slideCount, forKey: .slideCount)
            try c.encode(selectedSlideIndex, forKey: .selectedSlideIndex)
            try c.encode(deckFingerprint, forKey: .deckFingerprint)
            try c.encode(notice, forKey: .notice)
        }
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        let state = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "state"))
        switch state {
        case "loading":
            try validateStrictKeys(in: raw, allowed: ["state", "selectedSlideIndex"])
            let idx = try raw.decodeIfPresent(Int.self, forKey: AnyCodingKey(stringValue: "selectedSlideIndex"))
            self = .loading(selectedSlideIndex: idx)
        case "failed":
            try validateStrictKeys(in: raw, allowed: ["state", "message"])
            let msg = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "message"))
            self = .failed(message: msg)
        case "idle":
            try validateStrictKeys(in: raw, allowed: ["state"])
            self = .idle
        case "ready":
            try validateStrictKeys(in: raw, allowed: ["state", "slideCount", "selectedSlideIndex", "deckFingerprint", "notice"])
            let count = try raw.decode(Int.self, forKey: AnyCodingKey(stringValue: "slideCount"))
            let idx = try raw.decodeIfPresent(Int.self, forKey: AnyCodingKey(stringValue: "selectedSlideIndex"))
            let fp = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "deckFingerprint"))
            let notice = try raw.decodeIfPresent(String.self, forKey: AnyCodingKey(stringValue: "notice"))
            self = .ready(slideCount: count, selectedSlideIndex: idx, deckFingerprint: fp, notice: notice)
        case "blocked":
            try validateStrictKeys(in: raw, allowed: ["state", "reason", "slideCount", "selectedSlideIndex", "deckFingerprint", "notice"])
            let reason = try raw.decode(PreviewBlockReasonWire.self, forKey: AnyCodingKey(stringValue: "reason"))
            let count = try raw.decode(Int.self, forKey: AnyCodingKey(stringValue: "slideCount"))
            let idx = try raw.decodeIfPresent(Int.self, forKey: AnyCodingKey(stringValue: "selectedSlideIndex"))
            let fp = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "deckFingerprint"))
            let notice = try raw.decodeIfPresent(String.self, forKey: AnyCodingKey(stringValue: "notice"))
            self = .blocked(reason: reason, slideCount: count, selectedSlideIndex: idx, deckFingerprint: fp, notice: notice)
        default:
            throw StrictWireDecodeError.unknownTag(field: "state", value: state)
        }
    }
}

nonisolated struct PlaylistItemWire: Codable, Equatable, Sendable {
    let entryId: UUID
    let title: String
    let isAvailable: Bool

    init(entryId: UUID, title: String, isAvailable: Bool) {
        self.entryId = entryId
        self.title = title
        self.isAvailable = isAvailable
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        try validateStrictKeys(in: raw, allowed: ["entryId", "title", "isAvailable"])
        entryId = try raw.decode(UUID.self, forKey: AnyCodingKey(stringValue: "entryId"))
        title = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "title"))
        isAvailable = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "isAvailable"))
    }
}

nonisolated struct PlaylistWire: Codable, Equatable, Sendable {
    let items: [PlaylistItemWire]
    let cuedEntryId: UUID?
    let pendingEntryId: UUID?

    private enum CodingKeys: String, CodingKey {
        case items
        case cuedEntryId
        case pendingEntryId
    }

    init(items: [PlaylistItemWire], cuedEntryId: UUID?, pendingEntryId: UUID?) {
        self.items = items
        self.cuedEntryId = cuedEntryId
        self.pendingEntryId = pendingEntryId
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(items, forKey: .items)
        try c.encode(cuedEntryId, forKey: .cuedEntryId)
        try c.encode(pendingEntryId, forKey: .pendingEntryId)
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        try validateStrictKeys(in: raw, allowed: ["items", "cuedEntryId", "pendingEntryId"])
        items = try raw.decode([PlaylistItemWire].self, forKey: AnyCodingKey(stringValue: "items"))
        cuedEntryId = try raw.decodeIfPresent(UUID.self, forKey: AnyCodingKey(stringValue: "cuedEntryId"))
        pendingEntryId = try raw.decodeIfPresent(UUID.self, forKey: AnyCodingKey(stringValue: "pendingEntryId"))
    }
}

nonisolated enum VideoPlaybackWire: Codable, Equatable, Sendable {
    case stopped
    case waiting
    case seeking
    case playing
    case paused
    case ended
    case failed(reason: String)

    private enum CodingKeys: String, CodingKey {
        case state
        case reason
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .stopped: try c.encode("stopped", forKey: .state)
        case .waiting: try c.encode("waiting", forKey: .state)
        case .seeking: try c.encode("seeking", forKey: .state)
        case .playing: try c.encode("playing", forKey: .state)
        case .paused: try c.encode("paused", forKey: .state)
        case .ended: try c.encode("ended", forKey: .state)
        case .failed(let reason):
            try c.encode("failed", forKey: .state)
            try c.encode(reason, forKey: .reason)
        }
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        let state = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "state"))
        switch state {
        case "stopped":
            try validateStrictKeys(in: raw, allowed: ["state"])
            self = .stopped
        case "waiting":
            try validateStrictKeys(in: raw, allowed: ["state"])
            self = .waiting
        case "seeking":
            try validateStrictKeys(in: raw, allowed: ["state"])
            self = .seeking
        case "playing":
            try validateStrictKeys(in: raw, allowed: ["state"])
            self = .playing
        case "paused":
            try validateStrictKeys(in: raw, allowed: ["state"])
            self = .paused
        case "ended":
            try validateStrictKeys(in: raw, allowed: ["state"])
            self = .ended
        case "failed":
            try validateStrictKeys(in: raw, allowed: ["state", "reason"])
            let reason = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "reason"))
            self = .failed(reason: reason)
        default:
            throw StrictWireDecodeError.unknownTag(field: "state", value: state)
        }
    }
}

nonisolated enum VideoWire: Codable, Equatable, Sendable {
    case inactive
    case active(playback: VideoPlaybackWire, userPaused: Bool, muted: Bool, looping: Bool, fill: Bool)

    private enum CodingKeys: String, CodingKey {
        case state
        case playback
        case userPaused
        case muted
        case looping
        case fill
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .inactive:
            try c.encode("inactive", forKey: .state)
        case .active(let playback, let userPaused, let muted, let looping, let fill):
            try c.encode("active", forKey: .state)
            try c.encode(playback, forKey: .playback)
            try c.encode(userPaused, forKey: .userPaused)
            try c.encode(muted, forKey: .muted)
            try c.encode(looping, forKey: .looping)
            try c.encode(fill, forKey: .fill)
        }
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        let state = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "state"))
        switch state {
        case "inactive":
            try validateStrictKeys(in: raw, allowed: ["state"])
            self = .inactive
        case "active":
            try validateStrictKeys(in: raw, allowed: ["state", "playback", "userPaused", "muted", "looping", "fill"])
            let playback = try raw.decode(VideoPlaybackWire.self, forKey: AnyCodingKey(stringValue: "playback"))
            let userPaused = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "userPaused"))
            let muted = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "muted"))
            let looping = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "looping"))
            let fill = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "fill"))
            self = .active(playback: playback, userPaused: userPaused, muted: muted, looping: looping, fill: fill)
        default:
            throw StrictWireDecodeError.unknownTag(field: "state", value: state)
        }
    }
}

nonisolated enum BackgroundVisualWire: Codable, Equatable, Sendable {
    case none
    case profileOwned(visible: Bool)
    case sessionFallback(visible: Bool)

    private enum CodingKeys: String, CodingKey {
        case state
        case visible
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .none:
            try c.encode("none", forKey: .state)
        case .profileOwned(let visible):
            try c.encode("profileOwned", forKey: .state)
            try c.encode(visible, forKey: .visible)
        case .sessionFallback(let visible):
            try c.encode("sessionFallback", forKey: .state)
            try c.encode(visible, forKey: .visible)
        }
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        let state = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "state"))
        switch state {
        case "none":
            try validateStrictKeys(in: raw, allowed: ["state"])
            self = .none
        case "profileOwned":
            try validateStrictKeys(in: raw, allowed: ["state", "visible"])
            let visible = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "visible"))
            self = .profileOwned(visible: visible)
        case "sessionFallback":
            try validateStrictKeys(in: raw, allowed: ["state", "visible"])
            let visible = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "visible"))
            self = .sessionFallback(visible: visible)
        default:
            throw StrictWireDecodeError.unknownTag(field: "state", value: state)
        }
    }
}

nonisolated enum BackgroundAudioPlaybackWire: String, Codable, Equatable, Sendable {
    case stopped
    case paused
    case playing
}

nonisolated enum BackgroundAudioWire: Codable, Equatable, Sendable {
    case none
    case loaded(name: String, playback: BackgroundAudioPlaybackWire, looping: Bool, volume: Double)

    private enum CodingKeys: String, CodingKey {
        case state
        case name
        case playback
        case looping
        case volume
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .none:
            try c.encode("none", forKey: .state)
        case .loaded(let name, let playback, let looping, let volume):
            try c.encode("loaded", forKey: .state)
            try c.encode(name, forKey: .name)
            try c.encode(playback, forKey: .playback)
            try c.encode(looping, forKey: .looping)
            try c.encode(volume, forKey: .volume)
        }
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        let state = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "state"))
        switch state {
        case "none":
            try validateStrictKeys(in: raw, allowed: ["state"])
            self = .none
        case "loaded":
            try validateStrictKeys(in: raw, allowed: ["state", "name", "playback", "looping", "volume"])
            let name = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "name"))
            let playback = try raw.decode(BackgroundAudioPlaybackWire.self, forKey: AnyCodingKey(stringValue: "playback"))
            let looping = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "looping"))
            let volume = try raw.decode(Double.self, forKey: AnyCodingKey(stringValue: "volume"))
            self = .loaded(name: name, playback: playback, looping: looping, volume: volume)
        default:
            throw StrictWireDecodeError.unknownTag(field: "state", value: state)
        }
    }
}

nonisolated enum OutputProfileKindWire: String, Codable, Equatable, Sendable {
    case audience
    case confidence
    case lowerThird

    init(_ kind: OutputProfile.Kind) {
        switch kind {
        case .audience: self = .audience
        case .confidence: self = .confidence
        case .lowerThird: self = .lowerThird
        }
    }
}

nonisolated enum DestinationTransportWire: Codable, Equatable, Sendable {
    case native(monitorName: String?)
    case ndi(sourceName: String)
    case omt(sourceName: String)

    private enum CodingKeys: String, CodingKey {
        case kind
        case monitorName
        case sourceName
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .native(let monitorName):
            try c.encode("native", forKey: .kind)
            try c.encode(monitorName, forKey: .monitorName)
        case .ndi(let sourceName):
            try c.encode("ndi", forKey: .kind)
            try c.encode(sourceName, forKey: .sourceName)
        case .omt(let sourceName):
            try c.encode("omt", forKey: .kind)
            try c.encode(sourceName, forKey: .sourceName)
        }
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        let kind = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "kind"))
        switch kind {
        case "native":
            try validateStrictKeys(in: raw, allowed: ["kind", "monitorName"])
            let monitorName = try raw.decodeIfPresent(String.self, forKey: AnyCodingKey(stringValue: "monitorName"))
            self = .native(monitorName: monitorName)
        case "ndi":
            try validateStrictKeys(in: raw, allowed: ["kind", "sourceName"])
            let sourceName = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "sourceName"))
            self = .ndi(sourceName: sourceName)
        case "omt":
            try validateStrictKeys(in: raw, allowed: ["kind", "sourceName"])
            let sourceName = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "sourceName"))
            self = .omt(sourceName: sourceName)
        default:
            throw StrictWireDecodeError.unknownTag(field: "kind", value: kind)
        }
    }
}

nonisolated struct DestinationCapabilitiesWire: Codable, Equatable, Sendable {
    let canStartNetwork: Bool
    let canOpenNative: Bool
    let canOpenConfidence: Bool
    let canClose: Bool

    init(canStartNetwork: Bool, canOpenNative: Bool, canOpenConfidence: Bool, canClose: Bool) {
        self.canStartNetwork = canStartNetwork
        self.canOpenNative = canOpenNative
        self.canOpenConfidence = canOpenConfidence
        self.canClose = canClose
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        try validateStrictKeys(in: raw, allowed: ["canStartNetwork", "canOpenNative", "canOpenConfidence", "canClose"])
        canStartNetwork = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canStartNetwork"))
        canOpenNative = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canOpenNative"))
        canOpenConfidence = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canOpenConfidence"))
        canClose = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canClose"))
    }
}

nonisolated struct OutputDestinationWire: Codable, Equatable, Sendable {
    let id: UUID
    let name: String
    let profileId: UUID
    let profileKind: OutputProfileKindWire?
    let enabled: Bool
    let readiness: OutputReadiness
    let transport: DestinationTransportWire
    let capabilities: DestinationCapabilitiesWire

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case profileId
        case profileKind
        case enabled
        case readiness
        case transport
        case capabilities
    }

    init(
        id: UUID,
        name: String,
        profileId: UUID,
        profileKind: OutputProfileKindWire?,
        enabled: Bool,
        readiness: OutputReadiness,
        transport: DestinationTransportWire,
        capabilities: DestinationCapabilitiesWire
    ) {
        self.id = id
        self.name = name
        self.profileId = profileId
        self.profileKind = profileKind
        self.enabled = enabled
        self.readiness = readiness
        self.transport = transport
        self.capabilities = capabilities
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(profileId, forKey: .profileId)
        try c.encode(profileKind, forKey: .profileKind)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(readiness, forKey: .readiness)
        try c.encode(transport, forKey: .transport)
        try c.encode(capabilities, forKey: .capabilities)
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        try validateStrictKeys(in: raw, allowed: [
            "id", "name", "profileId", "profileKind", "enabled", "readiness", "transport", "capabilities",
        ])
        id = try raw.decode(UUID.self, forKey: AnyCodingKey(stringValue: "id"))
        name = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "name"))
        profileId = try raw.decode(UUID.self, forKey: AnyCodingKey(stringValue: "profileId"))
        profileKind = try raw.decodeIfPresent(OutputProfileKindWire.self, forKey: AnyCodingKey(stringValue: "profileKind"))
        enabled = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "enabled"))
        readiness = try raw.decode(OutputReadiness.self, forKey: AnyCodingKey(stringValue: "readiness"))
        transport = try raw.decode(DestinationTransportWire.self, forKey: AnyCodingKey(stringValue: "transport"))
        capabilities = try raw.decode(DestinationCapabilitiesWire.self, forKey: AnyCodingKey(stringValue: "capabilities"))
    }
}

typealias IssueReasonWire = WorkspaceIssueSnapshot.Reason

nonisolated struct WorkspaceIssueWire: Codable, Equatable, Sendable {
    let reason: IssueReasonWire
    let destinationId: UUID?
    let message: String

    private enum CodingKeys: String, CodingKey {
        case reason
        case destinationId
        case message
    }

    init(reason: IssueReasonWire, destinationId: UUID?, message: String) {
        self.reason = reason
        self.destinationId = destinationId
        self.message = message
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(reason, forKey: .reason)
        try c.encode(destinationId, forKey: .destinationId)
        try c.encode(message, forKey: .message)
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        try validateStrictKeys(in: raw, allowed: ["reason", "destinationId", "message"])
        reason = try raw.decode(IssueReasonWire.self, forKey: AnyCodingKey(stringValue: "reason"))
        destinationId = try raw.decodeIfPresent(UUID.self, forKey: AnyCodingKey(stringValue: "destinationId"))
        message = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "message"))
    }
}

nonisolated struct WorkspaceCapabilitiesWire: Codable, Equatable, Sendable {
    let canShow: Bool
    let canHide: Bool
    let canClear: Bool
    let canToggleSlides: Bool
    let canStop: Bool
    let canNextSlide: Bool
    let canPreviousSlide: Bool
    let canLoadPreview: Bool
    let canToggleVideoPlayback: Bool
    let canToggleBackgroundVisual: Bool
    let canClearBackgroundVisual: Bool
    let canToggleBackgroundAudio: Bool
    let canStopBackgroundAudio: Bool
    let canClearBackgroundAudio: Bool
    let canClearAllLayers: Bool
    let canDismissIssue: Bool
    let canCuePlaylist: Bool

    init(
        canShow: Bool,
        canHide: Bool,
        canClear: Bool,
        canToggleSlides: Bool,
        canStop: Bool,
        canNextSlide: Bool,
        canPreviousSlide: Bool,
        canLoadPreview: Bool,
        canToggleVideoPlayback: Bool,
        canToggleBackgroundVisual: Bool,
        canClearBackgroundVisual: Bool,
        canToggleBackgroundAudio: Bool,
        canStopBackgroundAudio: Bool,
        canClearBackgroundAudio: Bool,
        canClearAllLayers: Bool,
        canDismissIssue: Bool,
        canCuePlaylist: Bool
    ) {
        self.canShow = canShow
        self.canHide = canHide
        self.canClear = canClear
        self.canToggleSlides = canToggleSlides
        self.canStop = canStop
        self.canNextSlide = canNextSlide
        self.canPreviousSlide = canPreviousSlide
        self.canLoadPreview = canLoadPreview
        self.canToggleVideoPlayback = canToggleVideoPlayback
        self.canToggleBackgroundVisual = canToggleBackgroundVisual
        self.canClearBackgroundVisual = canClearBackgroundVisual
        self.canToggleBackgroundAudio = canToggleBackgroundAudio
        self.canStopBackgroundAudio = canStopBackgroundAudio
        self.canClearBackgroundAudio = canClearBackgroundAudio
        self.canClearAllLayers = canClearAllLayers
        self.canDismissIssue = canDismissIssue
        self.canCuePlaylist = canCuePlaylist
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        try validateStrictKeys(in: raw, allowed: [
            "canShow", "canHide", "canClear", "canToggleSlides", "canStop",
            "canNextSlide", "canPreviousSlide", "canLoadPreview",
            "canToggleVideoPlayback", "canToggleBackgroundVisual", "canClearBackgroundVisual",
            "canToggleBackgroundAudio", "canStopBackgroundAudio", "canClearBackgroundAudio",
            "canClearAllLayers", "canDismissIssue", "canCuePlaylist",
        ])
        canShow = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canShow"))
        canHide = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canHide"))
        canClear = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canClear"))
        canToggleSlides = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canToggleSlides"))
        canStop = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canStop"))
        canNextSlide = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canNextSlide"))
        canPreviousSlide = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canPreviousSlide"))
        canLoadPreview = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canLoadPreview"))
        canToggleVideoPlayback = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canToggleVideoPlayback"))
        canToggleBackgroundVisual = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canToggleBackgroundVisual"))
        canClearBackgroundVisual = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canClearBackgroundVisual"))
        canToggleBackgroundAudio = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canToggleBackgroundAudio"))
        canStopBackgroundAudio = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canStopBackgroundAudio"))
        canClearBackgroundAudio = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canClearBackgroundAudio"))
        canClearAllLayers = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canClearAllLayers"))
        canDismissIssue = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canDismissIssue"))
        canCuePlaylist = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "canCuePlaylist"))
    }
}

nonisolated struct WorkspaceWireSnapshot: Codable, Equatable, Sendable {
    let workspaceId: UUID
    let name: String
    let badge: String
    let monitorAudioLocally: Bool
    let programPhase: ProgramPhaseWire
    let currentDeck: CurrentDeckWire
    let preview: PreviewWire
    let playlist: PlaylistWire
    let video: VideoWire
    let backgroundVisual: BackgroundVisualWire
    let backgroundAudio: BackgroundAudioWire
    let outputs: [OutputDestinationWire]
    let issues: [WorkspaceIssueWire]
    let isBlankOnNetworkOutput: Bool
    let capabilities: WorkspaceCapabilitiesWire

    init(
        workspaceId: UUID,
        name: String,
        badge: String,
        monitorAudioLocally: Bool,
        programPhase: ProgramPhaseWire,
        currentDeck: CurrentDeckWire,
        preview: PreviewWire,
        playlist: PlaylistWire,
        video: VideoWire,
        backgroundVisual: BackgroundVisualWire,
        backgroundAudio: BackgroundAudioWire,
        outputs: [OutputDestinationWire],
        issues: [WorkspaceIssueWire],
        isBlankOnNetworkOutput: Bool,
        capabilities: WorkspaceCapabilitiesWire
    ) {
        self.workspaceId = workspaceId
        self.name = name
        self.badge = badge
        self.monitorAudioLocally = monitorAudioLocally
        self.programPhase = programPhase
        self.currentDeck = currentDeck
        self.preview = preview
        self.playlist = playlist
        self.video = video
        self.backgroundVisual = backgroundVisual
        self.backgroundAudio = backgroundAudio
        self.outputs = outputs
        self.issues = issues
        self.isBlankOnNetworkOutput = isBlankOnNetworkOutput
        self.capabilities = capabilities
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        try validateStrictKeys(in: raw, allowed: [
            "workspaceId", "name", "badge", "monitorAudioLocally", "programPhase",
            "currentDeck", "preview", "playlist", "video", "backgroundVisual",
            "backgroundAudio", "outputs", "issues", "isBlankOnNetworkOutput", "capabilities",
        ])
        workspaceId = try raw.decode(UUID.self, forKey: AnyCodingKey(stringValue: "workspaceId"))
        name = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "name"))
        badge = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "badge"))
        monitorAudioLocally = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "monitorAudioLocally"))
        programPhase = try raw.decode(ProgramPhaseWire.self, forKey: AnyCodingKey(stringValue: "programPhase"))
        currentDeck = try raw.decode(CurrentDeckWire.self, forKey: AnyCodingKey(stringValue: "currentDeck"))
        preview = try raw.decode(PreviewWire.self, forKey: AnyCodingKey(stringValue: "preview"))
        playlist = try raw.decode(PlaylistWire.self, forKey: AnyCodingKey(stringValue: "playlist"))
        video = try raw.decode(VideoWire.self, forKey: AnyCodingKey(stringValue: "video"))
        backgroundVisual = try raw.decode(BackgroundVisualWire.self, forKey: AnyCodingKey(stringValue: "backgroundVisual"))
        backgroundAudio = try raw.decode(BackgroundAudioWire.self, forKey: AnyCodingKey(stringValue: "backgroundAudio"))
        outputs = try raw.decode([OutputDestinationWire].self, forKey: AnyCodingKey(stringValue: "outputs"))
        issues = try raw.decode([WorkspaceIssueWire].self, forKey: AnyCodingKey(stringValue: "issues"))
        isBlankOnNetworkOutput = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "isBlankOnNetworkOutput"))
        capabilities = try raw.decode(WorkspaceCapabilitiesWire.self, forKey: AnyCodingKey(stringValue: "capabilities"))
    }
}

nonisolated struct WorkspacePlaybackProgressWire: Codable, Equatable, Sendable {
    let workspaceId: UUID
    let videoCurrentSeconds: Int
    let videoDurationSeconds: Int
    let backgroundAudioCurrentSeconds: Int
    let backgroundAudioDurationSeconds: Int

    init(
        workspaceId: UUID,
        videoCurrentSeconds: Int,
        videoDurationSeconds: Int,
        backgroundAudioCurrentSeconds: Int,
        backgroundAudioDurationSeconds: Int
    ) {
        self.workspaceId = workspaceId
        self.videoCurrentSeconds = videoCurrentSeconds
        self.videoDurationSeconds = videoDurationSeconds
        self.backgroundAudioCurrentSeconds = backgroundAudioCurrentSeconds
        self.backgroundAudioDurationSeconds = backgroundAudioDurationSeconds
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        try validateStrictKeys(in: raw, allowed: [
            "workspaceId", "videoCurrentSeconds", "videoDurationSeconds",
            "backgroundAudioCurrentSeconds", "backgroundAudioDurationSeconds",
        ])
        workspaceId = try raw.decode(UUID.self, forKey: AnyCodingKey(stringValue: "workspaceId"))
        videoCurrentSeconds = try raw.decode(Int.self, forKey: AnyCodingKey(stringValue: "videoCurrentSeconds"))
        videoDurationSeconds = try raw.decode(Int.self, forKey: AnyCodingKey(stringValue: "videoDurationSeconds"))
        backgroundAudioCurrentSeconds = try raw.decode(Int.self, forKey: AnyCodingKey(stringValue: "backgroundAudioCurrentSeconds"))
        backgroundAudioDurationSeconds = try raw.decode(Int.self, forKey: AnyCodingKey(stringValue: "backgroundAudioDurationSeconds"))
    }
}

nonisolated struct SlideSummaryWire: Codable, Equatable, Sendable {
    let index: Int
    let title: String
    let mediaKind: SlideMediaKindWire

    init(index: Int, title: String, mediaKind: SlideMediaKindWire) {
        self.index = index
        self.title = title
        self.mediaKind = mediaKind
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        try validateStrictKeys(in: raw, allowed: ["index", "title", "mediaKind"])
        index = try raw.decode(Int.self, forKey: AnyCodingKey(stringValue: "index"))
        title = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "title"))
        mediaKind = try raw.decode(SlideMediaKindWire.self, forKey: AnyCodingKey(stringValue: "mediaKind"))
    }
}

nonisolated struct WorkspaceSlidesWire: Codable, Equatable, Sendable {
    let workspaceId: UUID
    let revision: UInt64
    let current: [SlideSummaryWire]
    let currentTruncated: Bool
    let preview: [SlideSummaryWire]
    let previewTruncated: Bool

    init(
        workspaceId: UUID,
        revision: UInt64,
        current: [SlideSummaryWire],
        currentTruncated: Bool,
        preview: [SlideSummaryWire],
        previewTruncated: Bool
    ) {
        self.workspaceId = workspaceId
        self.revision = revision
        self.current = current
        self.currentTruncated = currentTruncated
        self.preview = preview
        self.previewTruncated = previewTruncated
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        try validateStrictKeys(in: raw, allowed: [
            "workspaceId", "revision", "current", "currentTruncated", "preview", "previewTruncated",
        ])
        workspaceId = try raw.decode(UUID.self, forKey: AnyCodingKey(stringValue: "workspaceId"))
        revision = try raw.decode(UInt64.self, forKey: AnyCodingKey(stringValue: "revision"))
        current = try raw.decode([SlideSummaryWire].self, forKey: AnyCodingKey(stringValue: "current"))
        currentTruncated = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "currentTruncated"))
        preview = try raw.decode([SlideSummaryWire].self, forKey: AnyCodingKey(stringValue: "preview"))
        previewTruncated = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "previewTruncated"))
    }
}

nonisolated struct HealthWire: Codable, Equatable, Sendable {
    let apiVersion: Int
    let appVersion: String
    let serverInstanceId: UUID
    let authRequired: Bool

    init(apiVersion: Int, appVersion: String, serverInstanceId: UUID, authRequired: Bool) {
        self.apiVersion = apiVersion
        self.appVersion = appVersion
        self.serverInstanceId = serverInstanceId
        self.authRequired = authRequired
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        try validateStrictKeys(in: raw, allowed: ["apiVersion", "appVersion", "serverInstanceId", "authRequired"])
        apiVersion = try raw.decode(Int.self, forKey: AnyCodingKey(stringValue: "apiVersion"))
        appVersion = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "appVersion"))
        serverInstanceId = try raw.decode(UUID.self, forKey: AnyCodingKey(stringValue: "serverInstanceId"))
        authRequired = try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "authRequired"))
    }
}

// MARK: - Workspace Target

nonisolated enum WorkspaceTargetWire: Equatable, Hashable, Sendable {
    case primary
    case uuid(UUID)
    case slot(Int) // 1...32

    var rawTargetString: String {
        switch self {
        case .primary: "primary"
        case .uuid(let id): id.uuidString
        case .slot(let index): "slot:\(index)"
        }
    }

    init?(rawString: String) {
        if rawString == "primary" {
            self = .primary
            return
        }
        if rawString.hasPrefix("slot:") {
            let suffix = String(rawString.dropFirst("slot:".count))
            guard !suffix.isEmpty, suffix.allSatisfy(\.isASCII), suffix.allSatisfy(\.isNumber),
                  let index = Int(suffix), (1...32).contains(index) else {
                return nil
            }
            self = .slot(index)
            return
        }
        if let id = UUID(uuidString: rawString) {
            self = .uuid(id)
            return
        }
        return nil
    }
}

extension WorkspaceTargetWire: Codable {
    func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawTargetString)
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        let raw = try c.decode(String.self)
        guard let parsed = WorkspaceTargetWire(rawString: raw) else {
            throw StrictWireDecodeError.invalidValue("Invalid workspace target '\(raw)'. Expected 'primary', 'slot:1'..'slot:32', or a UUID.")
        }
        self = parsed
    }
}

// MARK: - 39 Canonical Commands

nonisolated enum ControlPlaneCanonicalCommand: Codable, Equatable, Sendable {
    case show(workspaceId: UUID)
    case startNetworkOutput(destinationId: UUID)
    case stop(workspaceId: UUID)
    case stopAllOutputs
    case hide(workspaceId: UUID)
    case clear(workspaceId: UUID)
    case toggleSlides(workspaceId: UUID)

    case nextSlide(workspaceId: UUID)
    case previousSlide(workspaceId: UUID)
    case selectSlide(workspaceId: UUID, index: Int)
    case loadPreview(workspaceId: UUID)
    case previewPlaylistEntry(workspaceId: UUID, entryId: UUID)
    case selectPreviewSlide(workspaceId: UUID, index: Int)

    case toggleVideoPlayback(workspaceId: UUID)
    case playVideo(workspaceId: UUID)
    case pauseVideo(workspaceId: UUID)
    case seekVideo(workspaceId: UUID, seconds: Double)
    case setVideoMuted(workspaceId: UUID, muted: Bool)
    case setVideoLooping(workspaceId: UUID, looping: Bool)
    case setVideoFillMode(workspaceId: UUID, fill: Bool)

    case toggleBackgroundVisual(workspaceId: UUID)
    case setBackgroundVisualVisible(workspaceId: UUID, visible: Bool)
    case clearBackgroundVisual(workspaceId: UUID)

    case toggleBackgroundAudio(workspaceId: UUID)
    case playBackgroundAudio(workspaceId: UUID)
    case pauseBackgroundAudio(workspaceId: UUID)
    case stopBackgroundAudio(workspaceId: UUID)
    case setBackgroundAudioLooping(workspaceId: UUID, looping: Bool)
    case seekBackgroundAudio(workspaceId: UUID, seconds: Double)
    case setBackgroundAudioVolume(workspaceId: UUID, volume: Double)
    case clearBackgroundAudio(workspaceId: UUID)

    case clearAllLayers(workspaceId: UUID)
    case setMonitorAudioLocally(workspaceId: UUID, enabled: Bool)
    case setGlobalBackgroundAudioDestination(destinationId: UUID?)
    case openNativeOutput(destinationId: UUID)
    case openConfidence(destinationId: UUID)
    case closeOutput(destinationId: UUID)
    case moveOutput(destinationId: UUID, toWorkspaceId: UUID)
    case dismissIssue(workspaceId: UUID)

    private enum CodingKeys: String, CodingKey {
        case action
        case workspaceId
        case destinationId
        case toWorkspaceId
        case index
        case entryId
        case seconds
        case muted
        case looping
        case fill
        case visible
        case volume
        case enabled
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .show(let id):
            try c.encode("show", forKey: .action); try c.encode(id, forKey: .workspaceId)
        case .startNetworkOutput(let id):
            try c.encode("startNetworkOutput", forKey: .action); try c.encode(id, forKey: .destinationId)
        case .stop(let id):
            try c.encode("stop", forKey: .action); try c.encode(id, forKey: .workspaceId)
        case .stopAllOutputs:
            try c.encode("stopAllOutputs", forKey: .action)
        case .hide(let id):
            try c.encode("hide", forKey: .action); try c.encode(id, forKey: .workspaceId)
        case .clear(let id):
            try c.encode("clear", forKey: .action); try c.encode(id, forKey: .workspaceId)
        case .toggleSlides(let id):
            try c.encode("toggleSlides", forKey: .action); try c.encode(id, forKey: .workspaceId)
        case .nextSlide(let id):
            try c.encode("nextSlide", forKey: .action); try c.encode(id, forKey: .workspaceId)
        case .previousSlide(let id):
            try c.encode("previousSlide", forKey: .action); try c.encode(id, forKey: .workspaceId)
        case .selectSlide(let id, let index):
            try c.encode("selectSlide", forKey: .action); try c.encode(id, forKey: .workspaceId); try c.encode(index, forKey: .index)
        case .loadPreview(let id):
            try c.encode("loadPreview", forKey: .action); try c.encode(id, forKey: .workspaceId)
        case .previewPlaylistEntry(let id, let entryId):
            try c.encode("previewPlaylistEntry", forKey: .action); try c.encode(id, forKey: .workspaceId); try c.encode(entryId, forKey: .entryId)
        case .selectPreviewSlide(let id, let index):
            try c.encode("selectPreviewSlide", forKey: .action); try c.encode(id, forKey: .workspaceId); try c.encode(index, forKey: .index)
        case .toggleVideoPlayback(let id):
            try c.encode("toggleVideoPlayback", forKey: .action); try c.encode(id, forKey: .workspaceId)
        case .playVideo(let id):
            try c.encode("playVideo", forKey: .action); try c.encode(id, forKey: .workspaceId)
        case .pauseVideo(let id):
            try c.encode("pauseVideo", forKey: .action); try c.encode(id, forKey: .workspaceId)
        case .seekVideo(let id, let seconds):
            try c.encode("seekVideo", forKey: .action); try c.encode(id, forKey: .workspaceId); try c.encode(seconds, forKey: .seconds)
        case .setVideoMuted(let id, let muted):
            try c.encode("setVideoMuted", forKey: .action); try c.encode(id, forKey: .workspaceId); try c.encode(muted, forKey: .muted)
        case .setVideoLooping(let id, let looping):
            try c.encode("setVideoLooping", forKey: .action); try c.encode(id, forKey: .workspaceId); try c.encode(looping, forKey: .looping)
        case .setVideoFillMode(let id, let fill):
            try c.encode("setVideoFillMode", forKey: .action); try c.encode(id, forKey: .workspaceId); try c.encode(fill, forKey: .fill)
        case .toggleBackgroundVisual(let id):
            try c.encode("toggleBackgroundVisual", forKey: .action); try c.encode(id, forKey: .workspaceId)
        case .setBackgroundVisualVisible(let id, let visible):
            try c.encode("setBackgroundVisualVisible", forKey: .action); try c.encode(id, forKey: .workspaceId); try c.encode(visible, forKey: .visible)
        case .clearBackgroundVisual(let id):
            try c.encode("clearBackgroundVisual", forKey: .action); try c.encode(id, forKey: .workspaceId)
        case .toggleBackgroundAudio(let id):
            try c.encode("toggleBackgroundAudio", forKey: .action); try c.encode(id, forKey: .workspaceId)
        case .playBackgroundAudio(let id):
            try c.encode("playBackgroundAudio", forKey: .action); try c.encode(id, forKey: .workspaceId)
        case .pauseBackgroundAudio(let id):
            try c.encode("pauseBackgroundAudio", forKey: .action); try c.encode(id, forKey: .workspaceId)
        case .stopBackgroundAudio(let id):
            try c.encode("stopBackgroundAudio", forKey: .action); try c.encode(id, forKey: .workspaceId)
        case .setBackgroundAudioLooping(let id, let looping):
            try c.encode("setBackgroundAudioLooping", forKey: .action); try c.encode(id, forKey: .workspaceId); try c.encode(looping, forKey: .looping)
        case .seekBackgroundAudio(let id, let seconds):
            try c.encode("seekBackgroundAudio", forKey: .action); try c.encode(id, forKey: .workspaceId); try c.encode(seconds, forKey: .seconds)
        case .setBackgroundAudioVolume(let id, let volume):
            try c.encode("setBackgroundAudioVolume", forKey: .action); try c.encode(id, forKey: .workspaceId); try c.encode(volume, forKey: .volume)
        case .clearBackgroundAudio(let id):
            try c.encode("clearBackgroundAudio", forKey: .action); try c.encode(id, forKey: .workspaceId)
        case .clearAllLayers(let id):
            try c.encode("clearAllLayers", forKey: .action); try c.encode(id, forKey: .workspaceId)
        case .setMonitorAudioLocally(let id, let enabled):
            try c.encode("setMonitorAudioLocally", forKey: .action); try c.encode(id, forKey: .workspaceId); try c.encode(enabled, forKey: .enabled)
        case .setGlobalBackgroundAudioDestination(let destinationId):
            try c.encode("setGlobalBackgroundAudioDestination", forKey: .action)
            try c.encode(destinationId, forKey: .destinationId)
        case .openNativeOutput(let id):
            try c.encode("openNativeOutput", forKey: .action); try c.encode(id, forKey: .destinationId)
        case .openConfidence(let id):
            try c.encode("openConfidence", forKey: .action); try c.encode(id, forKey: .destinationId)
        case .closeOutput(let id):
            try c.encode("closeOutput", forKey: .action); try c.encode(id, forKey: .destinationId)
        case .moveOutput(let id, let toId):
            try c.encode("moveOutput", forKey: .action); try c.encode(id, forKey: .destinationId); try c.encode(toId, forKey: .toWorkspaceId)
        case .dismissIssue(let id):
            try c.encode("dismissIssue", forKey: .action); try c.encode(id, forKey: .workspaceId)
        }
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        let action = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "action"))
        func ws() throws -> UUID { try raw.decode(UUID.self, forKey: AnyCodingKey(stringValue: "workspaceId")) }
        func dest() throws -> UUID { try raw.decode(UUID.self, forKey: AnyCodingKey(stringValue: "destinationId")) }
        switch action {
        case "show":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId"]); self = .show(workspaceId: try ws())
        case "startNetworkOutput":
            try validateStrictKeys(in: raw, allowed: ["action", "destinationId"]); self = .startNetworkOutput(destinationId: try dest())
        case "stop":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId"]); self = .stop(workspaceId: try ws())
        case "stopAllOutputs":
            try validateStrictKeys(in: raw, allowed: ["action"]); self = .stopAllOutputs
        case "hide":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId"]); self = .hide(workspaceId: try ws())
        case "clear":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId"]); self = .clear(workspaceId: try ws())
        case "toggleSlides":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId"]); self = .toggleSlides(workspaceId: try ws())
        case "nextSlide":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId"]); self = .nextSlide(workspaceId: try ws())
        case "previousSlide":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId"]); self = .previousSlide(workspaceId: try ws())
        case "selectSlide":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId", "index"])
            self = .selectSlide(workspaceId: try ws(), index: try raw.decode(Int.self, forKey: AnyCodingKey(stringValue: "index")))
        case "loadPreview":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId"]); self = .loadPreview(workspaceId: try ws())
        case "previewPlaylistEntry":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId", "entryId"])
            self = .previewPlaylistEntry(workspaceId: try ws(), entryId: try raw.decode(UUID.self, forKey: AnyCodingKey(stringValue: "entryId")))
        case "selectPreviewSlide":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId", "index"])
            self = .selectPreviewSlide(workspaceId: try ws(), index: try raw.decode(Int.self, forKey: AnyCodingKey(stringValue: "index")))
        case "toggleVideoPlayback":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId"]); self = .toggleVideoPlayback(workspaceId: try ws())
        case "playVideo":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId"]); self = .playVideo(workspaceId: try ws())
        case "pauseVideo":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId"]); self = .pauseVideo(workspaceId: try ws())
        case "seekVideo":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId", "seconds"])
            self = .seekVideo(workspaceId: try ws(), seconds: try raw.decode(Double.self, forKey: AnyCodingKey(stringValue: "seconds")))
        case "setVideoMuted":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId", "muted"])
            self = .setVideoMuted(workspaceId: try ws(), muted: try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "muted")))
        case "setVideoLooping":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId", "looping"])
            self = .setVideoLooping(workspaceId: try ws(), looping: try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "looping")))
        case "setVideoFillMode":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId", "fill"])
            self = .setVideoFillMode(workspaceId: try ws(), fill: try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "fill")))
        case "toggleBackgroundVisual":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId"]); self = .toggleBackgroundVisual(workspaceId: try ws())
        case "setBackgroundVisualVisible":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId", "visible"])
            self = .setBackgroundVisualVisible(workspaceId: try ws(), visible: try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "visible")))
        case "clearBackgroundVisual":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId"]); self = .clearBackgroundVisual(workspaceId: try ws())
        case "toggleBackgroundAudio":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId"]); self = .toggleBackgroundAudio(workspaceId: try ws())
        case "playBackgroundAudio":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId"]); self = .playBackgroundAudio(workspaceId: try ws())
        case "pauseBackgroundAudio":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId"]); self = .pauseBackgroundAudio(workspaceId: try ws())
        case "stopBackgroundAudio":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId"]); self = .stopBackgroundAudio(workspaceId: try ws())
        case "setBackgroundAudioLooping":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId", "looping"])
            self = .setBackgroundAudioLooping(workspaceId: try ws(), looping: try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "looping")))
        case "seekBackgroundAudio":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId", "seconds"])
            self = .seekBackgroundAudio(workspaceId: try ws(), seconds: try raw.decode(Double.self, forKey: AnyCodingKey(stringValue: "seconds")))
        case "setBackgroundAudioVolume":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId", "volume"])
            self = .setBackgroundAudioVolume(workspaceId: try ws(), volume: try raw.decode(Double.self, forKey: AnyCodingKey(stringValue: "volume")))
        case "clearBackgroundAudio":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId"]); self = .clearBackgroundAudio(workspaceId: try ws())
        case "clearAllLayers":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId"]); self = .clearAllLayers(workspaceId: try ws())
        case "setMonitorAudioLocally":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId", "enabled"])
            self = .setMonitorAudioLocally(workspaceId: try ws(), enabled: try raw.decode(Bool.self, forKey: AnyCodingKey(stringValue: "enabled")))
        case "setGlobalBackgroundAudioDestination":
            try validateStrictKeys(in: raw, allowed: ["action", "destinationId"])
            self = .setGlobalBackgroundAudioDestination(destinationId: try raw.decodeIfPresent(UUID.self, forKey: AnyCodingKey(stringValue: "destinationId")))
        case "openNativeOutput":
            try validateStrictKeys(in: raw, allowed: ["action", "destinationId"]); self = .openNativeOutput(destinationId: try dest())
        case "openConfidence":
            try validateStrictKeys(in: raw, allowed: ["action", "destinationId"]); self = .openConfidence(destinationId: try dest())
        case "closeOutput":
            try validateStrictKeys(in: raw, allowed: ["action", "destinationId"]); self = .closeOutput(destinationId: try dest())
        case "moveOutput":
            try validateStrictKeys(in: raw, allowed: ["action", "destinationId", "toWorkspaceId"])
            self = .moveOutput(destinationId: try dest(), toWorkspaceId: try raw.decode(UUID.self, forKey: AnyCodingKey(stringValue: "toWorkspaceId")))
        case "dismissIssue":
            try validateStrictKeys(in: raw, allowed: ["action", "workspaceId"]); self = .dismissIssue(workspaceId: try ws())
        default:
            throw StrictWireDecodeError.unknownTag(field: "action", value: action)
        }
    }
}

// MARK: - Inbound Command Requests (39 Canonical + 10 Sugar)

nonisolated enum ControlPlaneCommandSugar: Equatable, Sendable {
    case adjustBackgroundAudioVolume(workspace: WorkspaceTargetWire, delta: Double)
    case stepVideoSeek(workspace: WorkspaceTargetWire, deltaSeconds: Double)
    case stepBackgroundAudioSeek(workspace: WorkspaceTargetWire, deltaSeconds: Double)
    case stepPreviewSlide(workspace: WorkspaceTargetWire, delta: Int)
    case stepPlaylistEntry(workspace: WorkspaceTargetWire, delta: Int)
    case toggleVideoMute(workspace: WorkspaceTargetWire)
    case toggleVideoLoop(workspace: WorkspaceTargetWire)
    case toggleVideoFill(workspace: WorkspaceTargetWire)
    case toggleBackgroundAudioLoop(workspace: WorkspaceTargetWire)
    case toggleMonitorAudioLocally(workspace: WorkspaceTargetWire)
}

nonisolated enum ControlPlaneCommandRequest: Equatable, Sendable {
    // 39 Canonical requests (addressed by WorkspaceTargetWire where applicable)
    case show(workspace: WorkspaceTargetWire)
    case startNetworkOutput(destinationId: UUID)
    case stop(workspace: WorkspaceTargetWire)
    case stopAllOutputs
    case hide(workspace: WorkspaceTargetWire)
    case clear(workspace: WorkspaceTargetWire)
    case toggleSlides(workspace: WorkspaceTargetWire)

    case nextSlide(workspace: WorkspaceTargetWire)
    case previousSlide(workspace: WorkspaceTargetWire)
    case selectSlide(workspace: WorkspaceTargetWire, index: Int)
    case loadPreview(workspace: WorkspaceTargetWire)
    case previewPlaylistEntry(workspace: WorkspaceTargetWire, entryId: UUID)
    case selectPreviewSlide(workspace: WorkspaceTargetWire, index: Int)

    case toggleVideoPlayback(workspace: WorkspaceTargetWire)
    case playVideo(workspace: WorkspaceTargetWire)
    case pauseVideo(workspace: WorkspaceTargetWire)
    case seekVideo(workspace: WorkspaceTargetWire, seconds: Double)
    case setVideoMuted(workspace: WorkspaceTargetWire, muted: Bool)
    case setVideoLooping(workspace: WorkspaceTargetWire, looping: Bool)
    case setVideoFillMode(workspace: WorkspaceTargetWire, fill: Bool)

    case toggleBackgroundVisual(workspace: WorkspaceTargetWire)
    case setBackgroundVisualVisible(workspace: WorkspaceTargetWire, visible: Bool)
    case clearBackgroundVisual(workspace: WorkspaceTargetWire)

    case toggleBackgroundAudio(workspace: WorkspaceTargetWire)
    case playBackgroundAudio(workspace: WorkspaceTargetWire)
    case pauseBackgroundAudio(workspace: WorkspaceTargetWire)
    case stopBackgroundAudio(workspace: WorkspaceTargetWire)
    case setBackgroundAudioLooping(workspace: WorkspaceTargetWire, looping: Bool)
    case seekBackgroundAudio(workspace: WorkspaceTargetWire, seconds: Double)
    case setBackgroundAudioVolume(workspace: WorkspaceTargetWire, volume: Double)
    case clearBackgroundAudio(workspace: WorkspaceTargetWire)

    case clearAllLayers(workspace: WorkspaceTargetWire)
    case setMonitorAudioLocally(workspace: WorkspaceTargetWire, enabled: Bool)
    case setGlobalBackgroundAudioDestination(destinationId: UUID?)
    case openNativeOutput(destinationId: UUID)
    case openConfidence(destinationId: UUID)
    case closeOutput(destinationId: UUID)
    case moveOutput(destinationId: UUID, toWorkspace: WorkspaceTargetWire)
    case dismissIssue(workspace: WorkspaceTargetWire)

    // 10 Sugar requests
    case sugar(ControlPlaneCommandSugar)

    var actionName: String {
        switch self {
        case .show: "show"
        case .startNetworkOutput: "startNetworkOutput"
        case .stop: "stop"
        case .stopAllOutputs: "stopAllOutputs"
        case .hide: "hide"
        case .clear: "clear"
        case .toggleSlides: "toggleSlides"
        case .nextSlide: "nextSlide"
        case .previousSlide: "previousSlide"
        case .selectSlide: "selectSlide"
        case .loadPreview: "loadPreview"
        case .previewPlaylistEntry: "previewPlaylistEntry"
        case .selectPreviewSlide: "selectPreviewSlide"
        case .toggleVideoPlayback: "toggleVideoPlayback"
        case .playVideo: "playVideo"
        case .pauseVideo: "pauseVideo"
        case .seekVideo: "seekVideo"
        case .setVideoMuted: "setVideoMuted"
        case .setVideoLooping: "setVideoLooping"
        case .setVideoFillMode: "setVideoFillMode"
        case .toggleBackgroundVisual: "toggleBackgroundVisual"
        case .setBackgroundVisualVisible: "setBackgroundVisualVisible"
        case .clearBackgroundVisual: "clearBackgroundVisual"
        case .toggleBackgroundAudio: "toggleBackgroundAudio"
        case .playBackgroundAudio: "playBackgroundAudio"
        case .pauseBackgroundAudio: "pauseBackgroundAudio"
        case .stopBackgroundAudio: "stopBackgroundAudio"
        case .setBackgroundAudioLooping: "setBackgroundAudioLooping"
        case .seekBackgroundAudio: "seekBackgroundAudio"
        case .setBackgroundAudioVolume: "setBackgroundAudioVolume"
        case .clearBackgroundAudio: "clearBackgroundAudio"
        case .clearAllLayers: "clearAllLayers"
        case .setMonitorAudioLocally: "setMonitorAudioLocally"
        case .setGlobalBackgroundAudioDestination: "setGlobalBackgroundAudioDestination"
        case .openNativeOutput: "openNativeOutput"
        case .openConfidence: "openConfidence"
        case .closeOutput: "closeOutput"
        case .moveOutput: "moveOutput"
        case .dismissIssue: "dismissIssue"
        case .sugar(let sugar):
            switch sugar {
            case .adjustBackgroundAudioVolume: "adjustBackgroundAudioVolume"
            case .stepVideoSeek: "stepVideoSeek"
            case .stepBackgroundAudioSeek: "stepBackgroundAudioSeek"
            case .stepPreviewSlide: "stepPreviewSlide"
            case .stepPlaylistEntry: "stepPlaylistEntry"
            case .toggleVideoMute: "toggleVideoMute"
            case .toggleVideoLoop: "toggleVideoLoop"
            case .toggleVideoFill: "toggleVideoFill"
            case .toggleBackgroundAudioLoop: "toggleBackgroundAudioLoop"
            case .toggleMonitorAudioLocally: "toggleMonitorAudioLocally"
            }
        }
    }
}

// MARK: - 21 Closed Typed Rejections (Zero httpStatus field)

nonisolated enum ControlPlaneWireRejection: Codable, Equatable, Error, Sendable {
    // 6 data-carrying rejections
    case unknownCommand(action: String)
    case invalidArgument(message: String)
    case unknownWorkspace(workspaceTarget: String)
    case unknownDestination(destinationId: UUID)
    case appearanceEditRejected(message: String)
    case operationFailed(message: String)

    // 15 unit rejections
    case idempotencyKeyConflict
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
    case controlsClosed
    case editorPreviewOutOfSync
    case editorHasUnsavedChanges
    case previewUnavailable

    var diagnosticSummary: String {
        switch self {
        case .unknownCommand(let action): "unknown_command(\(action))"
        case .invalidArgument(let message): "invalid_argument: \(message)"
        case .unknownWorkspace(let target): "unknown_workspace(\(target))"
        case .unknownDestination(let id): "unknown_destination(\(id.uuidString))"
        case .appearanceEditRejected(let message): "appearance_edit_rejected: \(message)"
        case .operationFailed(let message): "operation_failed: \(message)"
        case .idempotencyKeyConflict: "idempotency_key_conflict"
        case .recoveryModeActive: "recovery_mode_active"
        case .emptyCurrent: "empty_current"
        case .notPresenting: "not_presenting"
        case .notVideoSlide: "not_video_slide"
        case .noBackgroundVisual: "no_background_visual"
        case .noBackgroundAudio: "no_background_audio"
        case .noRunningOutputs: "no_running_outputs"
        case .destinationTypeMismatch: "destination_type_mismatch"
        case .destinationDisabled: "destination_disabled"
        case .destinationStopping: "destination_stopping"
        case .controlsClosed: "controls_closed"
        case .editorPreviewOutOfSync: "editor_preview_out_of_sync"
        case .editorHasUnsavedChanges: "editor_has_unsaved_changes"
        case .previewUnavailable: "preview_unavailable"
        }
    }

    private enum CodingKeys: String, CodingKey {
        case code
        case action
        case message
        case workspaceTarget
        case destinationId
    }

    init(_ domain: WorkspaceCommandRejection) {
        switch domain {
        case .unknownWorkspace(let id): self = .unknownWorkspace(workspaceTarget: id.uuidString)
        case .unknownDestination(let id): self = .unknownDestination(destinationId: id)
        case .invalidArgument(let msg): self = .invalidArgument(message: msg)
        case .recoveryModeActive: self = .recoveryModeActive
        case .emptyCurrent: self = .emptyCurrent
        case .notPresenting: self = .notPresenting
        case .notVideoSlide: self = .notVideoSlide
        case .noBackgroundVisual: self = .noBackgroundVisual
        case .noBackgroundAudio: self = .noBackgroundAudio
        case .noRunningOutputs: self = .noRunningOutputs
        case .destinationTypeMismatch: self = .destinationTypeMismatch
        case .destinationDisabled: self = .destinationDisabled
        case .destinationStopping: self = .destinationStopping
        case .appearanceEditRejected(let msg): self = .appearanceEditRejected(message: msg)
        case .controlsClosed: self = .controlsClosed
        case .editorPreviewOutOfSync: self = .editorPreviewOutOfSync
        case .editorHasUnsavedChanges: self = .editorHasUnsavedChanges
        case .previewUnavailable: self = .previewUnavailable
        case .operationFailed(let msg): self = .operationFailed(message: msg)
        }
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .unknownCommand(let action):
            try c.encode("unknown_command", forKey: .code); try c.encode(action, forKey: .action)
        case .invalidArgument(let message):
            try c.encode("invalid_argument", forKey: .code); try c.encode(message, forKey: .message)
        case .unknownWorkspace(let target):
            try c.encode("unknown_workspace", forKey: .code); try c.encode(target, forKey: .workspaceTarget)
        case .unknownDestination(let id):
            try c.encode("unknown_destination", forKey: .code); try c.encode(id, forKey: .destinationId)
        case .appearanceEditRejected(let message):
            try c.encode("appearance_edit_rejected", forKey: .code); try c.encode(message, forKey: .message)
        case .operationFailed(let message):
            try c.encode("operation_failed", forKey: .code); try c.encode(message, forKey: .message)
        case .idempotencyKeyConflict: try c.encode("idempotency_key_conflict", forKey: .code)
        case .recoveryModeActive: try c.encode("recovery_mode_active", forKey: .code)
        case .emptyCurrent: try c.encode("empty_current", forKey: .code)
        case .notPresenting: try c.encode("not_presenting", forKey: .code)
        case .notVideoSlide: try c.encode("not_video_slide", forKey: .code)
        case .noBackgroundVisual: try c.encode("no_background_visual", forKey: .code)
        case .noBackgroundAudio: try c.encode("no_background_audio", forKey: .code)
        case .noRunningOutputs: try c.encode("no_running_outputs", forKey: .code)
        case .destinationTypeMismatch: try c.encode("destination_type_mismatch", forKey: .code)
        case .destinationDisabled: try c.encode("destination_disabled", forKey: .code)
        case .destinationStopping: try c.encode("destination_stopping", forKey: .code)
        case .controlsClosed: try c.encode("controls_closed", forKey: .code)
        case .editorPreviewOutOfSync: try c.encode("editor_preview_out_of_sync", forKey: .code)
        case .editorHasUnsavedChanges: try c.encode("editor_has_unsaved_changes", forKey: .code)
        case .previewUnavailable: try c.encode("preview_unavailable", forKey: .code)
        }
    }

    init(from decoder: any Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        let code = try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "code"))
        switch code {
        case "unknown_command":
            try validateStrictKeys(in: raw, allowed: ["code", "action"])
            self = .unknownCommand(action: try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "action")))
        case "invalid_argument":
            try validateStrictKeys(in: raw, allowed: ["code", "message"])
            self = .invalidArgument(message: try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "message")))
        case "unknown_workspace":
            try validateStrictKeys(in: raw, allowed: ["code", "workspaceTarget"])
            self = .unknownWorkspace(workspaceTarget: try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "workspaceTarget")))
        case "unknown_destination":
            try validateStrictKeys(in: raw, allowed: ["code", "destinationId"])
            self = .unknownDestination(destinationId: try raw.decode(UUID.self, forKey: AnyCodingKey(stringValue: "destinationId")))
        case "appearance_edit_rejected":
            try validateStrictKeys(in: raw, allowed: ["code", "message"])
            self = .appearanceEditRejected(message: try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "message")))
        case "operation_failed":
            try validateStrictKeys(in: raw, allowed: ["code", "message"])
            self = .operationFailed(message: try raw.decode(String.self, forKey: AnyCodingKey(stringValue: "message")))
        case "idempotency_key_conflict":
            try validateStrictKeys(in: raw, allowed: ["code"]); self = .idempotencyKeyConflict
        case "recovery_mode_active":
            try validateStrictKeys(in: raw, allowed: ["code"]); self = .recoveryModeActive
        case "empty_current":
            try validateStrictKeys(in: raw, allowed: ["code"]); self = .emptyCurrent
        case "not_presenting":
            try validateStrictKeys(in: raw, allowed: ["code"]); self = .notPresenting
        case "not_video_slide":
            try validateStrictKeys(in: raw, allowed: ["code"]); self = .notVideoSlide
        case "no_background_visual":
            try validateStrictKeys(in: raw, allowed: ["code"]); self = .noBackgroundVisual
        case "no_background_audio":
            try validateStrictKeys(in: raw, allowed: ["code"]); self = .noBackgroundAudio
        case "no_running_outputs":
            try validateStrictKeys(in: raw, allowed: ["code"]); self = .noRunningOutputs
        case "destination_type_mismatch":
            try validateStrictKeys(in: raw, allowed: ["code"]); self = .destinationTypeMismatch
        case "destination_disabled":
            try validateStrictKeys(in: raw, allowed: ["code"]); self = .destinationDisabled
        case "destination_stopping":
            try validateStrictKeys(in: raw, allowed: ["code"]); self = .destinationStopping
        case "controls_closed":
            try validateStrictKeys(in: raw, allowed: ["code"]); self = .controlsClosed
        case "editor_preview_out_of_sync":
            try validateStrictKeys(in: raw, allowed: ["code"]); self = .editorPreviewOutOfSync
        case "editor_has_unsaved_changes":
            try validateStrictKeys(in: raw, allowed: ["code"]); self = .editorHasUnsavedChanges
        case "preview_unavailable":
            try validateStrictKeys(in: raw, allowed: ["code"]); self = .previewUnavailable
        default:
            throw StrictWireDecodeError.unknownTag(field: "code", value: code)
        }
    }
}

// MARK: - Unified Command Parser

nonisolated struct ParsedCommandSubmission: Equatable, Sendable {
    let request: ControlPlaneCommandRequest
    let idempotencyKey: String?
}

nonisolated enum ControlPlaneCommandParser {
    struct RouteContext: Sendable {
        var action: String?
        var workspace: String?
        var destinationId: String?
        var headerIdempotencyKey: String?

        init(
            action: String? = nil,
            workspace: String? = nil,
            destinationId: String? = nil,
            headerIdempotencyKey: String? = nil
        ) {
            self.action = action
            self.workspace = workspace
            self.destinationId = destinationId
            self.headerIdempotencyKey = headerIdempotencyKey
        }
    }

    static func parseHTTPBody(
        _ data: Data,
        route: RouteContext = RouteContext(),
        allowIdempotencyKey: Bool = true
    ) -> Result<ParsedCommandSubmission, ControlPlaneWireRejection> {
        let object: [String: Any]
        if data.isEmpty {
            object = [:]
        } else {
            guard let json = try? JSONSerialization.jsonObject(with: data, options: []),
                  let dict = json as? [String: Any] else {
                return .failure(.invalidArgument(message: "Request body must be a JSON object."))
            }
            object = dict
        }
        return parseDictionary(object, route: route, allowIdempotencyKey: allowIdempotencyKey)
    }

    static func parseDictionary(
        _ rawObject: [String: Any],
        route: RouteContext = RouteContext(),
        allowIdempotencyKey: Bool = true
    ) -> Result<ParsedCommandSubmission, ControlPlaneWireRejection> {
        var object = rawObject

        // Extract and validate idempotencyKey if present in JSON body
        let bodyIdempotencyKey: String?
        if let rawKey = object.removeValue(forKey: "idempotencyKey") {
            guard allowIdempotencyKey else {
                return .failure(.invalidArgument(message: "Unexpected field 'idempotencyKey'."))
            }
            if rawKey is NSNull {
                bodyIdempotencyKey = nil
            } else if let str = rawKey as? String, !str.isEmpty {
                bodyIdempotencyKey = str
            } else {
                return .failure(.invalidArgument(message: "Field 'idempotencyKey' must be a non-empty string."))
            }
        } else {
            bodyIdempotencyKey = nil
        }

        let headerKey = route.headerIdempotencyKey?.isEmpty == false ? route.headerIdempotencyKey : nil
        if let h = headerKey, let b = bodyIdempotencyKey, h != b {
            return .failure(.invalidArgument(message: "Conflicting Idempotency-Key header and JSON idempotencyKey."))
        }
        let resolvedIdempotencyKey = headerKey ?? bodyIdempotencyKey

        // Merge route-supplied action / workspace / destinationId with conflict detection
        if let routeAction = route.action {
            if let bodyAction = object["action"] {
                guard let bodyActionStr = bodyAction as? String, bodyActionStr == routeAction else {
                    return .failure(.invalidArgument(message: "Body 'action' conflicts with URL action '\(routeAction)'."))
                }
            }
            object["action"] = routeAction
        }
        if let routeWorkspace = route.workspace {
            if let bodyWs = object["workspace"] {
                guard let bodyWsStr = bodyWs as? String, bodyWsStr == routeWorkspace else {
                    return .failure(.invalidArgument(message: "Body 'workspace' conflicts with URL workspace '\(routeWorkspace)'."))
                }
            }
            object["workspace"] = routeWorkspace
        }
        if let routeDest = route.destinationId {
            if let bodyDest = object["destinationId"] {
                guard let bodyDestStr = bodyDest as? String,
                      bodyDestStr.caseInsensitiveCompare(routeDest) == .orderedSame else {
                    return .failure(.invalidArgument(message: "Body 'destinationId' conflicts with URL destinationId '\(routeDest)'."))
                }
            }
            object["destinationId"] = routeDest
        }

        guard let action = object["action"] as? String, !action.isEmpty else {
            return .failure(.invalidArgument(message: "Missing required string field 'action'."))
        }

        func rejectExtraKeys(allowed: Set<String>) -> ControlPlaneWireRejection? {
            let extras = object.keys.filter { !allowed.contains($0) }.sorted()
            if !extras.isEmpty {
                return .invalidArgument(message: "Unknown field(s): \(extras.joined(separator: ", ")).")
            }
            return nil
        }

        func parseWorkspace(_ key: String = "workspace") -> Result<WorkspaceTargetWire, ControlPlaneWireRejection> {
            guard let raw = object[key] as? String else {
                return .failure(.invalidArgument(message: "Missing required string field '\(key)'."))
            }
            guard let target = WorkspaceTargetWire(rawString: raw) else {
                return .failure(.invalidArgument(message: "Invalid workspace target '\(raw)' for field '\(key)'."))
            }
            return .success(target)
        }

        func parseUUID(_ key: String) -> Result<UUID, ControlPlaneWireRejection> {
            guard let raw = object[key] as? String, let id = UUID(uuidString: raw) else {
                return .failure(.invalidArgument(message: "Field '\(key)' must be a valid UUID string."))
            }
            return .success(id)
        }

        func parseOptionalUUID(_ key: String) -> Result<UUID?, ControlPlaneWireRejection> {
            guard let raw = object[key], !(raw is NSNull) else { return .success(nil) }
            guard let str = raw as? String, let id = UUID(uuidString: str) else {
                return .failure(.invalidArgument(message: "Field '\(key)' must be a valid UUID string or null."))
            }
            return .success(id)
        }

        func isJSONBool(_ value: Any) -> Bool {
            guard let num = value as? NSNumber else { return false }
            return CFGetTypeID(num) == CFBooleanGetTypeID()
        }

        func parseBool(_ key: String) -> Result<Bool, ControlPlaneWireRejection> {
            guard let raw = object[key], isJSONBool(raw), let boolVal = raw as? Bool else {
                return .failure(.invalidArgument(message: "Field '\(key)' must be a boolean."))
            }
            return .success(boolVal)
        }

        func parseInt(_ key: String) -> Result<Int, ControlPlaneWireRejection> {
            guard let raw = object[key], !isJSONBool(raw), let num = raw as? NSNumber else {
                return .failure(.invalidArgument(message: "Field '\(key)' must be an integer."))
            }
            let d = num.doubleValue
            guard d.isFinite, floor(d) == d, d >= Double(Int.min), d <= Double(Int.max) else {
                return .failure(.invalidArgument(message: "Field '\(key)' must be an integer."))
            }
            return .success(Int(d))
        }

        func parseDouble(_ key: String) -> Result<Double, ControlPlaneWireRejection> {
            guard let raw = object[key], !isJSONBool(raw), let num = raw as? NSNumber else {
                return .failure(.invalidArgument(message: "Field '\(key)' must be a finite number."))
            }
            let d = num.doubleValue
            guard d.isFinite else {
                return .failure(.invalidArgument(message: "Field '\(key)' must be a finite number."))
            }
            return .success(d)
        }

        func finish(_ req: ControlPlaneCommandRequest) -> Result<ParsedCommandSubmission, ControlPlaneWireRejection> {
            .success(ParsedCommandSubmission(request: req, idempotencyKey: resolvedIdempotencyKey))
        }

        switch action {
        // Workspace-only zero-arg canonical actions
        case "show":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.show(workspace: $0)) }
        case "stop":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.stop(workspace: $0)) }
        case "hide":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.hide(workspace: $0)) }
        case "clear":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.clear(workspace: $0)) }
        case "toggleSlides":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.toggleSlides(workspace: $0)) }
        case "nextSlide":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.nextSlide(workspace: $0)) }
        case "previousSlide":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.previousSlide(workspace: $0)) }
        case "loadPreview":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.loadPreview(workspace: $0)) }
        case "toggleVideoPlayback":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.toggleVideoPlayback(workspace: $0)) }
        case "playVideo":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.playVideo(workspace: $0)) }
        case "pauseVideo":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.pauseVideo(workspace: $0)) }
        case "toggleBackgroundVisual":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.toggleBackgroundVisual(workspace: $0)) }
        case "clearBackgroundVisual":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.clearBackgroundVisual(workspace: $0)) }
        case "toggleBackgroundAudio":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.toggleBackgroundAudio(workspace: $0)) }
        case "playBackgroundAudio":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.playBackgroundAudio(workspace: $0)) }
        case "pauseBackgroundAudio":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.pauseBackgroundAudio(workspace: $0)) }
        case "stopBackgroundAudio":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.stopBackgroundAudio(workspace: $0)) }
        case "clearBackgroundAudio":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.clearBackgroundAudio(workspace: $0)) }
        case "clearAllLayers":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.clearAllLayers(workspace: $0)) }
        case "dismissIssue":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.dismissIssue(workspace: $0)) }

        // Workspace + payload canonical actions
        case "selectSlide":
            if let err = rejectExtraKeys(allowed: ["action", "workspace", "index"]) { return .failure(err) }
            return parseWorkspace().flatMap { ws in parseInt("index").flatMap { finish(.selectSlide(workspace: ws, index: $0)) } }
        case "previewPlaylistEntry":
            if let err = rejectExtraKeys(allowed: ["action", "workspace", "entryId"]) { return .failure(err) }
            return parseWorkspace().flatMap { ws in parseUUID("entryId").flatMap { finish(.previewPlaylistEntry(workspace: ws, entryId: $0)) } }
        case "selectPreviewSlide":
            if let err = rejectExtraKeys(allowed: ["action", "workspace", "index"]) { return .failure(err) }
            return parseWorkspace().flatMap { ws in parseInt("index").flatMap { finish(.selectPreviewSlide(workspace: ws, index: $0)) } }
        case "seekVideo":
            if let err = rejectExtraKeys(allowed: ["action", "workspace", "seconds"]) { return .failure(err) }
            return parseWorkspace().flatMap { ws in parseDouble("seconds").flatMap { finish(.seekVideo(workspace: ws, seconds: $0)) } }
        case "setVideoMuted":
            if let err = rejectExtraKeys(allowed: ["action", "workspace", "muted"]) { return .failure(err) }
            return parseWorkspace().flatMap { ws in parseBool("muted").flatMap { finish(.setVideoMuted(workspace: ws, muted: $0)) } }
        case "setVideoLooping":
            if let err = rejectExtraKeys(allowed: ["action", "workspace", "looping"]) { return .failure(err) }
            return parseWorkspace().flatMap { ws in parseBool("looping").flatMap { finish(.setVideoLooping(workspace: ws, looping: $0)) } }
        case "setVideoFillMode":
            if let err = rejectExtraKeys(allowed: ["action", "workspace", "fill"]) { return .failure(err) }
            return parseWorkspace().flatMap { ws in parseBool("fill").flatMap { finish(.setVideoFillMode(workspace: ws, fill: $0)) } }
        case "setBackgroundVisualVisible":
            if let err = rejectExtraKeys(allowed: ["action", "workspace", "visible"]) { return .failure(err) }
            return parseWorkspace().flatMap { ws in parseBool("visible").flatMap { finish(.setBackgroundVisualVisible(workspace: ws, visible: $0)) } }
        case "setBackgroundAudioLooping":
            if let err = rejectExtraKeys(allowed: ["action", "workspace", "looping"]) { return .failure(err) }
            return parseWorkspace().flatMap { ws in parseBool("looping").flatMap { finish(.setBackgroundAudioLooping(workspace: ws, looping: $0)) } }
        case "seekBackgroundAudio":
            if let err = rejectExtraKeys(allowed: ["action", "workspace", "seconds"]) { return .failure(err) }
            return parseWorkspace().flatMap { ws in parseDouble("seconds").flatMap { finish(.seekBackgroundAudio(workspace: ws, seconds: $0)) } }
        case "setBackgroundAudioVolume":
            if let err = rejectExtraKeys(allowed: ["action", "workspace", "volume"]) { return .failure(err) }
            return parseWorkspace().flatMap { ws in parseDouble("volume").flatMap { finish(.setBackgroundAudioVolume(workspace: ws, volume: $0)) } }
        case "setMonitorAudioLocally":
            if let err = rejectExtraKeys(allowed: ["action", "workspace", "enabled"]) { return .failure(err) }
            return parseWorkspace().flatMap { ws in parseBool("enabled").flatMap { finish(.setMonitorAudioLocally(workspace: ws, enabled: $0)) } }

        // Global & destination canonical actions
        case "stopAllOutputs":
            if let err = rejectExtraKeys(allowed: ["action"]) { return .failure(err) }
            return finish(.stopAllOutputs)
        case "setGlobalBackgroundAudioDestination":
            if let err = rejectExtraKeys(allowed: ["action", "destinationId"]) { return .failure(err) }
            return parseOptionalUUID("destinationId").flatMap { finish(.setGlobalBackgroundAudioDestination(destinationId: $0)) }
        case "startNetworkOutput":
            if let err = rejectExtraKeys(allowed: ["action", "destinationId"]) { return .failure(err) }
            return parseUUID("destinationId").flatMap { finish(.startNetworkOutput(destinationId: $0)) }
        case "openNativeOutput":
            if let err = rejectExtraKeys(allowed: ["action", "destinationId"]) { return .failure(err) }
            return parseUUID("destinationId").flatMap { finish(.openNativeOutput(destinationId: $0)) }
        case "openConfidence":
            if let err = rejectExtraKeys(allowed: ["action", "destinationId"]) { return .failure(err) }
            return parseUUID("destinationId").flatMap { finish(.openConfidence(destinationId: $0)) }
        case "closeOutput":
            if let err = rejectExtraKeys(allowed: ["action", "destinationId"]) { return .failure(err) }
            return parseUUID("destinationId").flatMap { finish(.closeOutput(destinationId: $0)) }
        case "moveOutput":
            if let err = rejectExtraKeys(allowed: ["action", "destinationId", "toWorkspace"]) { return .failure(err) }
            return parseUUID("destinationId").flatMap { dest in
                parseWorkspace("toWorkspace").flatMap { finish(.moveOutput(destinationId: dest, toWorkspace: $0)) }
            }

        // 10 Sugar actions
        case "adjustBackgroundAudioVolume":
            if let err = rejectExtraKeys(allowed: ["action", "workspace", "delta"]) { return .failure(err) }
            return parseWorkspace().flatMap { ws in
                parseDouble("delta").flatMap { finish(.sugar(.adjustBackgroundAudioVolume(workspace: ws, delta: $0))) }
            }
        case "stepVideoSeek":
            if let err = rejectExtraKeys(allowed: ["action", "workspace", "deltaSeconds"]) { return .failure(err) }
            return parseWorkspace().flatMap { ws in
                parseDouble("deltaSeconds").flatMap { finish(.sugar(.stepVideoSeek(workspace: ws, deltaSeconds: $0))) }
            }
        case "stepBackgroundAudioSeek":
            if let err = rejectExtraKeys(allowed: ["action", "workspace", "deltaSeconds"]) { return .failure(err) }
            return parseWorkspace().flatMap { ws in
                parseDouble("deltaSeconds").flatMap { finish(.sugar(.stepBackgroundAudioSeek(workspace: ws, deltaSeconds: $0))) }
            }
        case "stepPreviewSlide":
            if let err = rejectExtraKeys(allowed: ["action", "workspace", "delta"]) { return .failure(err) }
            return parseWorkspace().flatMap { ws in
                parseInt("delta").flatMap { finish(.sugar(.stepPreviewSlide(workspace: ws, delta: $0))) }
            }
        case "stepPlaylistEntry":
            if let err = rejectExtraKeys(allowed: ["action", "workspace", "delta"]) { return .failure(err) }
            return parseWorkspace().flatMap { ws in
                parseInt("delta").flatMap { finish(.sugar(.stepPlaylistEntry(workspace: ws, delta: $0))) }
            }
        case "toggleVideoMute":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.sugar(.toggleVideoMute(workspace: $0))) }
        case "toggleVideoLoop":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.sugar(.toggleVideoLoop(workspace: $0))) }
        case "toggleVideoFill":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.sugar(.toggleVideoFill(workspace: $0))) }
        case "toggleBackgroundAudioLoop":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.sugar(.toggleBackgroundAudioLoop(workspace: $0))) }
        case "toggleMonitorAudioLocally":
            if let err = rejectExtraKeys(allowed: ["action", "workspace"]) { return .failure(err) }
            return parseWorkspace().flatMap { finish(.sugar(.toggleMonitorAudioLocally(workspace: $0))) }

        default:
            return .failure(.unknownCommand(action: action))
        }
    }
}

// MARK: - HTTP Response Envelopes

nonisolated struct TransportErrorBody: Codable, Equatable, Sendable {
    let code: String
    let message: String
}

nonisolated struct TransportErrorEnvelope: Codable, Equatable, Sendable {
    let ok: Bool
    let error: TransportErrorBody

    init(code: String, message: String) {
        self.ok = false
        self.error = TransportErrorBody(code: code, message: message)
    }
}

nonisolated struct RejectionEnvelope: Codable, Equatable, Sendable {
    let ok: Bool
    let rejection: ControlPlaneWireRejection

    init(_ rejection: ControlPlaneWireRejection) {
        self.ok = false
        self.rejection = rejection
    }
}

nonisolated struct PreflightSuccessEnvelope: Codable, Equatable, Sendable {
    let ok: Bool
    let resolvedCommand: ControlPlaneCanonicalCommand

    init(resolvedCommand: ControlPlaneCanonicalCommand) {
        self.ok = true
        self.resolvedCommand = resolvedCommand
    }
}

nonisolated struct CommandSuccessEnvelope: Codable, Equatable, Sendable {
    let ok: Bool
    let revision: UInt64
    let resolvedCommand: ControlPlaneCanonicalCommand
    let snapshot: ControlPlaneWireSnapshot

    init(revision: UInt64, resolvedCommand: ControlPlaneCanonicalCommand, snapshot: ControlPlaneWireSnapshot) {
        self.ok = true
        self.revision = revision
        self.resolvedCommand = resolvedCommand
        self.snapshot = snapshot
    }
}

// MARK: - WebSocket Frames

nonisolated enum ControlWSClientFrame: Equatable, Sendable {
    case auth(token: String)
    case command(requestId: String, idempotencyKey: String?, command: ControlPlaneCommandRequest)
    case preflight(requestId: String, command: ControlPlaneCommandRequest)
    case subscribeProgress(workspaces: [WorkspaceTargetWire]?)
    case unsubscribeProgress

    enum ParseError: Error, Sendable {
        case invalidFrame(String)
        case commandRejection(requestId: String, isPreflight: Bool, rejection: ControlPlaneWireRejection)
    }

    static func parse(jsonData: Data) -> Result<ControlWSClientFrame, ParseError> {
        guard let obj = try? JSONSerialization.jsonObject(with: jsonData, options: []),
              let dict = obj as? [String: Any] else {
            return .failure(.invalidFrame("WebSocket frame must be a JSON object."))
        }
        guard let type = dict["type"] as? String else {
            return .failure(.invalidFrame("WebSocket frame missing string 'type'."))
        }

        func checkKeys(_ allowed: Set<String>) -> String? {
            let extras = dict.keys.filter { !allowed.contains($0) }.sorted()
            return extras.isEmpty ? nil : "Unexpected field(s): \(extras.joined(separator: ", "))."
        }

        switch type {
        case "auth":
            if let err = checkKeys(["type", "token"]) { return .failure(.invalidFrame(err)) }
            guard let token = dict["token"] as? String, !token.isEmpty else {
                return .failure(.invalidFrame("Auth frame requires non-empty string 'token'."))
            }
            return .success(.auth(token: token))

        case "command":
            if let err = checkKeys(["type", "requestId", "idempotencyKey", "command"]) { return .failure(.invalidFrame(err)) }
            guard let requestId = dict["requestId"] as? String, !requestId.isEmpty else {
                return .failure(.invalidFrame("Command frame requires non-empty string 'requestId'."))
            }
            let frameKey: String?
            if let rawKey = dict["idempotencyKey"] {
                if rawKey is NSNull { frameKey = nil }
                else if let str = rawKey as? String, !str.isEmpty { frameKey = str }
                else { return .failure(.invalidFrame("Field 'idempotencyKey' must be a non-empty string.")) }
            } else {
                frameKey = nil
            }
            guard let cmdDict = dict["command"] as? [String: Any] else {
                return .failure(.invalidFrame("Command frame requires JSON object 'command'."))
            }
            switch ControlPlaneCommandParser.parseDictionary(
                cmdDict,
                route: .init(headerIdempotencyKey: frameKey),
                allowIdempotencyKey: true
            ) {
            case .success(let parsed):
                return .success(.command(requestId: requestId, idempotencyKey: parsed.idempotencyKey, command: parsed.request))
            case .failure(let rejection):
                return .failure(.commandRejection(requestId: requestId, isPreflight: false, rejection: rejection))
            }

        case "preflight":
            if let err = checkKeys(["type", "requestId", "command"]) { return .failure(.invalidFrame(err)) }
            guard let requestId = dict["requestId"] as? String, !requestId.isEmpty else {
                return .failure(.invalidFrame("Preflight frame requires non-empty string 'requestId'."))
            }
            guard let cmdDict = dict["command"] as? [String: Any] else {
                return .failure(.invalidFrame("Preflight frame requires JSON object 'command'."))
            }
            switch ControlPlaneCommandParser.parseDictionary(cmdDict, allowIdempotencyKey: false) {
            case .success(let parsed):
                return .success(.preflight(requestId: requestId, command: parsed.request))
            case .failure(let rejection):
                return .failure(.commandRejection(requestId: requestId, isPreflight: true, rejection: rejection))
            }

        case "subscribeProgress":
            if let err = checkKeys(["type", "workspaces"]) { return .failure(.invalidFrame(err)) }
            if let rawWorkspaces = dict["workspaces"], !(rawWorkspaces is NSNull) {
                guard let arr = rawWorkspaces as? [Any] else {
                    return .failure(.invalidFrame("Field 'workspaces' must be an array of workspace target strings."))
                }
                var targets: [WorkspaceTargetWire] = []
                for item in arr {
                    guard let str = item as? String, let target = WorkspaceTargetWire(rawString: str) else {
                        return .failure(.invalidFrame("Invalid workspace target in 'workspaces' array."))
                    }
                    targets.append(target)
                }
                return .success(.subscribeProgress(workspaces: targets.isEmpty ? nil : targets))
            }
            return .success(.subscribeProgress(workspaces: nil))

        case "unsubscribeProgress":
            if let err = checkKeys(["type"]) { return .failure(.invalidFrame(err)) }
            return .success(.unsubscribeProgress)

        default:
            return .failure(.invalidFrame("Unknown WebSocket frame type '\(type)'."))
        }
    }
}

nonisolated enum ControlWSServerErrorCode: String, Codable, Equatable, Sendable {
    case unauthorized
    case invalidFrame = "invalid_frame"
    case backpressureExceeded = "backpressure_exceeded"
}

nonisolated enum ControlWSServerFrame: Encodable, Equatable, Sendable {
    case hello(apiVersion: Int, appVersion: String, serverInstanceId: UUID, authenticated: Bool)
    case snapshot(ControlPlaneWireSnapshot)
    case progress(WorkspacePlaybackProgressWire)
    case commandSuccess(requestId: String, revision: UInt64, resolvedCommand: ControlPlaneCanonicalCommand, snapshot: ControlPlaneWireSnapshot)
    case commandRejection(requestId: String, rejection: ControlPlaneWireRejection)
    case preflightSuccess(requestId: String, resolvedCommand: ControlPlaneCanonicalCommand)
    case preflightRejection(requestId: String, rejection: ControlPlaneWireRejection)
    case error(code: ControlWSServerErrorCode, message: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case apiVersion
        case appVersion
        case serverInstanceId
        case authenticated
        case snapshot
        case progress
        case requestId
        case ok
        case revision
        case resolvedCommand
        case rejection
        case code
        case message
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .hello(let apiVersion, let appVersion, let serverInstanceId, let authenticated):
            try c.encode("hello", forKey: .type)
            try c.encode(apiVersion, forKey: .apiVersion)
            try c.encode(appVersion, forKey: .appVersion)
            try c.encode(serverInstanceId, forKey: .serverInstanceId)
            try c.encode(authenticated, forKey: .authenticated)
        case .snapshot(let snap):
            try c.encode("snapshot", forKey: .type)
            try c.encode(snap, forKey: .snapshot)
        case .progress(let prog):
            try c.encode("progress", forKey: .type)
            try c.encode(prog, forKey: .progress)
        case .commandSuccess(let requestId, let revision, let resolvedCommand, let snap):
            try c.encode("commandResult", forKey: .type)
            try c.encode(requestId, forKey: .requestId)
            try c.encode(true, forKey: .ok)
            try c.encode(revision, forKey: .revision)
            try c.encode(resolvedCommand, forKey: .resolvedCommand)
            try c.encode(snap, forKey: .snapshot)
        case .commandRejection(let requestId, let rejection):
            try c.encode("commandResult", forKey: .type)
            try c.encode(requestId, forKey: .requestId)
            try c.encode(false, forKey: .ok)
            try c.encode(rejection, forKey: .rejection)
        case .preflightSuccess(let requestId, let resolvedCommand):
            try c.encode("preflightResult", forKey: .type)
            try c.encode(requestId, forKey: .requestId)
            try c.encode(true, forKey: .ok)
            try c.encode(resolvedCommand, forKey: .resolvedCommand)
        case .preflightRejection(let requestId, let rejection):
            try c.encode("preflightResult", forKey: .type)
            try c.encode(requestId, forKey: .requestId)
            try c.encode(false, forKey: .ok)
            try c.encode(rejection, forKey: .rejection)
        case .error(let code, let message):
            try c.encode("error", forKey: .type)
            try c.encode(code, forKey: .code)
            try c.encode(message, forKey: .message)
        }
    }
}
