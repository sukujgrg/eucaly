import AppKit
import Combine
import Foundation
#if DEBUG
import Network
#endif

@MainActor
final class RemoteControlCoordinator: ObservableObject {
    static let maxRecentEvents = 20

    @Published private(set) var preferences: RemoteControlPreferences
    @Published private(set) var phase: RemoteControlPhase = .disabled
    @Published private(set) var connectedClients: [ConnectedRemoteClientInfo] = []
    @Published private(set) var recentEvents: [RecentControlEvent] = []

    let controlPlane: WorkspaceControlPlane
    let adapter: ControlPlaneWireAdapter
    private let defaults: UserDefaults?
    private let tokenStore: any RemoteControlTokenStore
    private let activityProvider: any RemoteControlActivityProvider

    private var server: ControlPlaneServer?
    private var stoppingServer: ControlPlaneServer?
    private var lifecycleGeneration: UInt64 = 0
    private var activityAssertion: (any RemoteControlActivityAssertion)?
    private var wakeObserver: NSObjectProtocol?

    init(
        controlPlane: WorkspaceControlPlane,
        defaults: UserDefaults? = AppLaunchContext.isRunningTests ? nil : .standard,
        tokenStore: (any RemoteControlTokenStore)? = nil,
        activityProvider: any RemoteControlActivityProvider = SystemRemoteControlActivityProvider(),
        serverInstanceId: UUID = UUID(),
        appVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    ) {
        self.controlPlane = controlPlane
        self.defaults = defaults
        self.tokenStore = tokenStore ?? (AppLaunchContext.isRunningTests
            ? InMemoryRemoteControlTokenStore()
            : KeychainRemoteControlTokenStore())
        self.activityProvider = activityProvider
        self.preferences = defaults.map(RemoteControlPreferences.load(from:)) ?? RemoteControlPreferences()
        self.adapter = ControlPlaneWireAdapter(
            controlPlane: controlPlane,
            serverInstanceId: serverInstanceId,
            appVersion: appVersion
        )

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.server?.sendWakePings()
            }
        }
    }

    deinit {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        activityAssertion?.end()
    }

    func startIfEnabledOnLaunch() {
        guard !AppLaunchContext.isRunningTests else { return }
        guard preferences.enabled else { return }
        lifecycleGeneration &+= 1
        startServer(generation: lifecycleGeneration, allowKeychainInteraction: false)
    }

    func setEnabled(_ enabled: Bool) {
        var next = preferences
        next.enabled = enabled
        applyPreferences(next, allowKeychainInteraction: true)
    }

    func setBindMode(_ mode: RemoteControlBindMode) {
        var next = preferences
        next.bindMode = mode
        applyPreferences(next, allowKeychainInteraction: true)
    }

    func setPort(_ port: UInt16) {
        var next = preferences
        next.port = port
        applyPreferences(next, allowKeychainInteraction: true)
    }

    func setRequireAuthOnLocalhost(_ requireAuth: Bool) {
        var next = preferences
        next.requireAuthOnLocalhost = requireAuth
        applyPreferences(next, allowKeychainInteraction: true)
    }

    func applyPreferences(_ next: RemoteControlPreferences, allowKeychainInteraction: Bool = true) {
        let old = preferences
        preferences = next
        if let defaults {
            next.save(to: defaults)
        }

        if !next.enabled {
            stopServer()
            return
        }

        let needsRestart = server == nil
            || old.bindMode != next.bindMode
            || old.port != next.port
            || !phase.isListening

        if needsRestart {
            restartServer(allowKeychainInteraction: allowKeychainInteraction)
            return
        }

        // Only auth toggle changed while already listening
        if old.effectiveAuthRequired != next.effectiveAuthRequired {
            if next.effectiveAuthRequired {
                do {
                    let token = try tokenStore.ensureToken(allowInteraction: allowKeychainInteraction)
                    let digest = RemoteControlTokenVerifier.sha256(token)
                    server?.updateAuthConfig(
                        authRequired: true,
                        tokenDigest: digest,
                        evictWebSockets: true,
                        evictionReason: "API token authentication enabled",
                        evictionMessage: "API token authentication was enabled; reconnect with a valid token."
                    )
                } catch {
                    stopServerForFailure(Self.mapTokenError(error))
                }
            } else {
                server?.updateAuthConfig(authRequired: false, tokenDigest: nil, evictWebSockets: false)
            }
        }
    }

    func retryStart() {
        guard preferences.enabled else { return }
        restartServer(allowKeychainInteraction: true)
    }

    func currentToken(allowInteraction: Bool = true) -> Result<String?, RemoteControlFailure> {
        do {
            let token = try tokenStore.readToken(allowInteraction: allowInteraction)
            return .success(token)
        } catch {
            return .failure(Self.mapTokenError(error))
        }
    }

    func ensureToken(allowInteraction: Bool = true) -> Result<String, RemoteControlFailure> {
        do {
            let token = try tokenStore.ensureToken(allowInteraction: allowInteraction)
            return .success(token)
        } catch {
            return .failure(Self.mapTokenError(error))
        }
    }

    @discardableResult
    func rotateToken() -> Result<String, RemoteControlFailure> {
        do {
            let token = try tokenStore.rotateToken()
            let digest = RemoteControlTokenVerifier.sha256(token)
            server?.updateAuthConfig(
                authRequired: preferences.effectiveAuthRequired,
                tokenDigest: digest,
                evictWebSockets: true
            )
            recordEvent(RecentControlEvent(summary: "API token rotated; active WebSocket clients disconnected."))
            return .success(token)
        } catch {
            let failure = Self.mapTokenError(error)
            recordEvent(RecentControlEvent(summary: failure.userMessage, isError: true))
            return .failure(failure)
        }
    }

    func shutdownForTermination() async {
        lifecycleGeneration &+= 1
        let activeServer = server ?? stoppingServer
        server = nil
        stoppingServer = nil
        guard let activeServer else {
            releaseActivityAssertion()
            phase = .disabled
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            activeServer.stop {
                continuation.resume()
            }
        }
        releaseActivityAssertion()
        connectedClients = []
        phase = .disabled
    }

    // MARK: - Private Server Lifecycle

    private func restartServer(allowKeychainInteraction: Bool) {
        lifecycleGeneration &+= 1
        let targetGeneration = lifecycleGeneration

        let serverToStop = server ?? stoppingServer
        server = nil
        releaseActivityAssertion()

        if let existing = serverToStop {
            stoppingServer = existing
            phase = .stopping
            existing.stop { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.stoppingServer === existing {
                        self.stoppingServer = nil
                    }
                    guard self.lifecycleGeneration == targetGeneration, self.preferences.enabled else { return }
                    self.startServer(generation: targetGeneration, allowKeychainInteraction: allowKeychainInteraction)
                }
            }
        } else {
            startServer(generation: targetGeneration, allowKeychainInteraction: allowKeychainInteraction)
        }
    }

    private func startServer(generation: UInt64, allowKeychainInteraction: Bool) {
        guard lifecycleGeneration == generation, preferences.enabled else { return }
        let authRequired = preferences.effectiveAuthRequired
        let tokenDigest: Data?
        if authRequired {
            do {
                let token = try tokenStore.ensureToken(allowInteraction: allowKeychainInteraction)
                tokenDigest = RemoteControlTokenVerifier.sha256(token)
            } catch {
                handleTokenStoreError(error)
                return
            }
        } else {
            tokenDigest = nil
        }

        let callbacks = ControlServerCallbacks(
            onPhaseChanged: { [weak self] nextPhase in
                Task { @MainActor [weak self] in
                    guard let self, self.lifecycleGeneration == generation else { return }
                    self.applyServerPhase(nextPhase)
                }
            },
            onClientsChanged: { [weak self] clients in
                Task { @MainActor [weak self] in
                    guard let self, self.lifecycleGeneration == generation else { return }
                    self.connectedClients = clients
                }
            },
            onEvent: { [weak self] event in
                Task { @MainActor [weak self] in
                    guard let self, self.lifecycleGeneration == generation else { return }
                    self.recordEvent(event)
                }
            }
        )

        let newServer = ControlPlaneServer(
            adapter: adapter,
            serverInstanceId: adapter.serverInstanceId,
            appVersion: adapter.appVersion,
            bindMode: preferences.bindMode,
            port: preferences.port,
            authRequired: authRequired,
            tokenDigest: tokenDigest,
            callbacks: callbacks
        )
        server = newServer
        phase = .starting
        newServer.start()
    }

    private func stopServer() {
        lifecycleGeneration &+= 1
        let targetGeneration = lifecycleGeneration
        let active = server ?? stoppingServer
        server = nil
        releaseActivityAssertion()
        guard let active else {
            phase = .disabled
            connectedClients = []
            return
        }
        stoppingServer = active
        phase = .stopping
        active.stop { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.stoppingServer === active {
                    self.stoppingServer = nil
                }
                guard self.lifecycleGeneration == targetGeneration else { return }
                self.connectedClients = []
                self.phase = .disabled
            }
        }
    }

    private func applyServerPhase(_ nextPhase: RemoteControlPhase) {
        phase = nextPhase
        if nextPhase.isListening {
            if activityAssertion == nil {
                activityAssertion = activityProvider.beginListeningActivity()
            }
        } else {
            releaseActivityAssertion()
        }
    }

    private func releaseActivityAssertion() {
        activityAssertion?.end()
        activityAssertion = nil
    }

    private func handleTokenStoreError(_ error: RemoteControlTokenStoreError) {
        let failure = Self.mapTokenError(error)
        releaseActivityAssertion()
        phase = .failed(failure)
        recordEvent(RecentControlEvent(summary: failure.userMessage, isError: true))
    }

    private func stopServerForFailure(_ failure: RemoteControlFailure) {
        lifecycleGeneration &+= 1
        let targetGeneration = lifecycleGeneration
        let active = server ?? stoppingServer
        server = nil
        releaseActivityAssertion()
        connectedClients = []
        phase = .failed(failure)
        recordEvent(RecentControlEvent(summary: failure.userMessage, isError: true))
        guard let active else { return }
        stoppingServer = active
        active.stop { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.stoppingServer === active {
                    self.stoppingServer = nil
                }
                guard self.lifecycleGeneration == targetGeneration else { return }
                self.connectedClients = []
            }
        }
    }

    #if DEBUG
    func simulateListenerStateForTesting(_ state: NWListener.State) {
        server?.simulateListenerStateForTesting(state)
    }
    #endif

    private func recordEvent(_ event: RecentControlEvent) {
        recentEvents.append(event)
        if recentEvents.count > Self.maxRecentEvents {
            recentEvents.removeFirst(recentEvents.count - Self.maxRecentEvents)
        }
    }

    private static func mapTokenError(_ error: RemoteControlTokenStoreError) -> RemoteControlFailure {
        switch error {
        case .keychainUnavailable(let status): .keychainUnavailable(status)
        case .randomGenerationFailed(let status): .transport("Random token generation failed (OSStatus \(status)).")
        }
    }
}
