import Foundation

nonisolated enum RemoteControlBindMode: String, Codable, Equatable, Sendable, CaseIterable {
    case localhostOnly
    case localNetwork

    var displayName: String {
        switch self {
        case .localhostOnly: "This Mac Only"
        case .localNetwork: "Local Network"
        }
    }
}

nonisolated struct RemoteControlPreferences: Codable, Equatable, Sendable {
    static let defaultPort: UInt16 = 49417

    static let enabledKey = "remoteControlEnabled"
    static let bindModeKey = "remoteControlBindMode"
    static let portKey = "remoteControlPort"
    static let requireAuthOnLocalhostKey = "remoteControlRequireAuthOnLocalhost"

    var enabled: Bool
    var bindMode: RemoteControlBindMode
    var port: UInt16
    var requireAuthOnLocalhost: Bool

    init(
        enabled: Bool = false,
        bindMode: RemoteControlBindMode = .localhostOnly,
        port: UInt16 = Self.defaultPort,
        requireAuthOnLocalhost: Bool = true
    ) {
        self.enabled = enabled
        self.bindMode = bindMode
        self.port = port
        self.requireAuthOnLocalhost = requireAuthOnLocalhost
    }

    var effectiveAuthRequired: Bool {
        bindMode == .localNetwork || requireAuthOnLocalhost
    }

    static func load(from defaults: UserDefaults) -> RemoteControlPreferences {
        let enabled = defaults.bool(forKey: enabledKey)
        let bindMode = defaults.string(forKey: bindModeKey).flatMap(RemoteControlBindMode.init(rawValue:)) ?? .localhostOnly
        let savedPort = defaults.object(forKey: portKey) as? Int
        let port: UInt16 = {
            if let savedPort, (1...65535).contains(savedPort) {
                return UInt16(savedPort)
            }
            return defaultPort
        }()
        let requireAuth: Bool
        if defaults.object(forKey: requireAuthOnLocalhostKey) != nil {
            requireAuth = defaults.bool(forKey: requireAuthOnLocalhostKey)
        } else {
            requireAuth = true
        }
        return RemoteControlPreferences(
            enabled: enabled,
            bindMode: bindMode,
            port: port,
            requireAuthOnLocalhost: requireAuth
        )
    }

    func save(to defaults: UserDefaults) {
        defaults.set(enabled, forKey: Self.enabledKey)
        defaults.set(bindMode.rawValue, forKey: Self.bindModeKey)
        defaults.set(Int(port), forKey: Self.portKey)
        defaults.set(requireAuthOnLocalhost, forKey: Self.requireAuthOnLocalhostKey)
    }
}

nonisolated enum RemoteControlFailure: Equatable, Error, Sendable {
    case portInUse(UInt16)
    case keychainUnavailable(OSStatus)
    case transport(String)

    var userMessage: String {
        switch self {
        case .portInUse(let port):
            return "Port \(port) is already in use by another app or service. Choose a different port."
        case .keychainUnavailable(let status):
            return "Keychain is unavailable (OSStatus \(status)). Unlock your login keychain and retry."
        case .transport(let message):
            return message
        }
    }
}

nonisolated enum RemoteControlPhase: Equatable, Sendable {
    case disabled
    case starting
    case waiting(String)
    case listening(port: UInt16, bindMode: RemoteControlBindMode)
    case stopping
    case failed(RemoteControlFailure)

    var isListening: Bool {
        if case .listening = self { return true }
        return false
    }

    var listeningPort: UInt16? {
        if case .listening(let port, _) = self { return port }
        return nil
    }
}

nonisolated struct ConnectedRemoteClientInfo: Identifiable, Equatable, Sendable {
    let id: UUID
    let remoteAddress: String
    let authenticated: Bool
    let connectedAt: Date
    let isWebSocket: Bool
}

nonisolated struct RecentControlEvent: Identifiable, Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    let summary: String
    let isError: Bool

    init(id: UUID = UUID(), timestamp: Date = Date(), summary: String, isError: Bool = false) {
        self.id = id
        self.timestamp = timestamp
        self.summary = summary
        self.isError = isError
    }
}

nonisolated protocol RemoteControlActivityAssertion: AnyObject, Sendable {
    func end()
}

nonisolated protocol RemoteControlActivityProvider: Sendable {
    func beginListeningActivity() -> any RemoteControlActivityAssertion
}

nonisolated final class ProcessInfoRemoteControlActivityAssertion: RemoteControlActivityAssertion, @unchecked Sendable {
    private let lock = NSLock()
    private var token: (any NSObjectProtocol)?

    init(reason: String) {
        self.token = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: reason
        )
    }

    func end() {
        lock.lock()
        let current = token
        token = nil
        lock.unlock()
        if let current {
            ProcessInfo.processInfo.endActivity(current)
        }
    }

    deinit {
        end()
    }
}

nonisolated struct SystemRemoteControlActivityProvider: RemoteControlActivityProvider {
    func beginListeningActivity() -> any RemoteControlActivityAssertion {
        ProcessInfoRemoteControlActivityAssertion(reason: "eucaly Remote Control Server")
    }
}
