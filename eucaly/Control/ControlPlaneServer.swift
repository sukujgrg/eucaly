import Foundation
import Network
import os

nonisolated struct ControlServerCallbacks: Sendable {
    let onPhaseChanged: @Sendable (RemoteControlPhase) -> Void
    let onClientsChanged: @Sendable ([ConnectedRemoteClientInfo]) -> Void
    let onEvent: @Sendable (RecentControlEvent) -> Void
}

/// Single-port HTTP/1.1 + WebSocket server running off-MainActor on `serverQueue`.
nonisolated final class ControlPlaneServer: ControlClientConnectionDelegate, @unchecked Sendable {
    static let maxConnections = 32
    static let bonjourServiceType = "_eucaly-control._tcp"
    private static let logger = Logger(subsystem: "com.suku.eucaly", category: "RemoteControl")

    private let queue = DispatchQueue(label: "com.suku.eucaly.control-server")
    private let adapter: ControlPlaneWireAdapter
    private let serverInstanceId: UUID
    private let appVersion: String
    private let callbacks: ControlServerCallbacks

    private var bindMode: RemoteControlBindMode
    private var requestedPort: UInt16
    private var authRequired: Bool
    private var tokenDigest: Data?

    private var listeners: [NWListener] = []
    private var connections: [UUID: ControlClientConnection] = [:]
    private var progressTimer: DispatchSourceTimer?
    private var snapshotStreamTask: Task<Void, Never>?
    private var isRunning = false
    private var isStopping = false
    private var wasWaiting = false
    private var stopCompletions: [@Sendable () -> Void] = []
    private var startAttemptID = UUID()

    init(
        adapter: ControlPlaneWireAdapter,
        serverInstanceId: UUID,
        appVersion: String,
        bindMode: RemoteControlBindMode,
        port: UInt16,
        authRequired: Bool,
        tokenDigest: Data?,
        callbacks: ControlServerCallbacks
    ) {
        self.adapter = adapter
        self.serverInstanceId = serverInstanceId
        self.appVersion = appVersion
        self.bindMode = bindMode
        self.requestedPort = port
        self.authRequired = authRequired
        self.tokenDigest = tokenDigest
        self.callbacks = callbacks
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.isRunning, !self.isStopping else { return }
            self.startAttemptID = UUID()
            self.callbacks.onPhaseChanged(.starting)
            switch self.bindMode {
            case .localhostOnly:
                self.startListener(attemptID: self.startAttemptID, bindMode: .localhostOnly)
            case .localNetwork:
                self.startListener(attemptID: self.startAttemptID, bindMode: .localNetwork)
            }
        }
    }

    func updateAuthConfig(
        authRequired: Bool,
        tokenDigest: Data?,
        evictWebSockets: Bool,
        evictionReason: String = "API token rotated",
        evictionMessage: String = "API token was rotated; reconnect with the new token."
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self.authRequired = authRequired
            self.tokenDigest = tokenDigest
            if evictWebSockets {
                for conn in self.connections.values where conn.lifecycle == .webSocketReady || conn.lifecycle == .webSocketAuthenticating {
                    conn.closeGracefully(
                        wsCode: .unauthorized,
                        reason: evictionReason,
                        errorFrame: .error(code: .unauthorized, message: evictionMessage)
                    )
                }
            }
        }
    }

    func sendWakePings() {
        queue.async { [weak self] in
            guard let self else { return }
            for conn in self.connections.values {
                conn.sendWakePing()
            }
        }
    }

    func stop(completion: (@Sendable () -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { completion?(); return }
            if let completion {
                self.stopCompletions.append(completion)
            }
            if self.isStopping {
                return
            }
            self.isStopping = true
            self.isRunning = false
            self.startAttemptID = UUID()
            self.callbacks.onPhaseChanged(.stopping)

            self.snapshotStreamTask?.cancel()
            self.snapshotStreamTask = nil
            self.progressTimer?.cancel()
            self.progressTimer = nil

            let group = DispatchGroup()

            let currentListeners = self.listeners
            self.listeners.removeAll()
            for listener in currentListeners {
                group.enter()
                nonisolated(unsafe) var left = false
                let leaveOnce: @Sendable () -> Void = {
                    guard !left else { return }
                    left = true
                    group.leave()
                }
                listener.newConnectionHandler = nil
                listener.stateUpdateHandler = { state in
                    if case .cancelled = state {
                        listener.stateUpdateHandler = nil
                        leaveOnce()
                    }
                }
                listener.cancel()
                self.queue.asyncAfter(deadline: .now() + 0.5) {
                    listener.stateUpdateHandler = nil
                    leaveOnce()
                }
            }

            let active = Array(self.connections.values)
            for conn in active {
                conn.closeGracefully(wsCode: .goingAway, reason: "Server shutting down")
            }

            if !active.isEmpty {
                group.enter()
                self.queue.asyncAfter(deadline: .now() + 0.15) {
                    group.leave()
                }
            }

            group.notify(queue: self.queue) { [weak self] in
                self?.finishStop()
            }
        }
    }

    private func finishStop() {
        let lingering = Array(connections.values)
        connections.removeAll()
        for conn in lingering {
            conn.forceClose()
        }
        callbacks.onClientsChanged([])
        isStopping = false
        callbacks.onPhaseChanged(.disabled)
        let completions = stopCompletions
        stopCompletions.removeAll()
        for done in completions {
            done()
        }
    }

    // MARK: - Listener Setup

    private func makeTCPParameters(bindMode: RemoteControlBindMode) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = false
        if bindMode == .localhostOnly {
            params.requiredInterfaceType = .loopback
        }
        return params
    }

    private func startListener(attemptID: UUID, bindMode: RemoteControlBindMode) {
        let params = makeTCPParameters(bindMode: bindMode)
        let listener: NWListener
        do {
            if requestedPort == 0 {
                listener = try NWListener(using: params)
            } else if let nwPort = NWEndpoint.Port(rawValue: requestedPort) {
                listener = try NWListener(using: params, on: nwPort)
            } else {
                failStart(attemptID: attemptID, failure: .transport("Invalid port \(requestedPort)."))
                return
            }
        } catch {
            failStart(attemptID: attemptID, failure: Self.mapError(error, port: requestedPort))
            return
        }

        if bindMode == .localNetwork {
            listener.service = NWListener.Service(type: Self.bonjourServiceType)
        }
        listeners = [listener]

        listener.newConnectionHandler = { [weak self] nwConn in
            self?.acceptConnection(nwConn)
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            self.handleListenerStateChange(
                state,
                attemptID: attemptID,
                port: listener.port?.rawValue,
                bindMode: bindMode
            )
        }
        listener.start(queue: queue)
    }

    nonisolated static func isFatalListenerWaitingError(_ error: NWError) -> Bool {
        if case .posix(let code) = error, code == .EADDRINUSE {
            return true
        }
        return false
    }

    private func handleListenerStateChange(
        _ state: NWListener.State,
        attemptID: UUID,
        port: UInt16?,
        bindMode: RemoteControlBindMode
    ) {
        guard startAttemptID == attemptID else { return }
        switch state {
        case .ready:
            let actualPort = port ?? requestedPort
            markListening(port: actualPort, bindMode: bindMode)
        case .waiting(let nwError):
            if Self.isFatalListenerWaitingError(nwError) {
                failStart(attemptID: attemptID, failure: Self.mapNWError(nwError, port: requestedPort))
            } else {
                wasWaiting = true
                let reason = nwError.localizedDescription
                Self.logger.warning("Remote control listener waiting: \(reason, privacy: .public)")
                callbacks.onPhaseChanged(.waiting(reason))
                callbacks.onEvent(RecentControlEvent(summary: "Listener waiting: \(reason)"))
            }
        case .failed(let nwError):
            failStart(attemptID: attemptID, failure: Self.mapNWError(nwError, port: requestedPort))
        default:
            break
        }
    }

    #if DEBUG
    func simulateListenerStateForTesting(_ state: NWListener.State) {
        queue.async { [weak self] in
            guard let self else { return }
            let actualPort = self.listeners.first?.port?.rawValue ?? self.requestedPort
            self.handleListenerStateChange(
                state,
                attemptID: self.startAttemptID,
                port: actualPort,
                bindMode: self.bindMode
            )
        }
    }
    #endif

    private func markListening(port: UInt16, bindMode: RemoteControlBindMode) {
        if isRunning {
            if wasWaiting {
                wasWaiting = false
                Self.logger.info("Remote control listener recovered on port \(port) (\(bindMode.rawValue, privacy: .public))")
                callbacks.onPhaseChanged(.listening(port: port, bindMode: bindMode))
                callbacks.onEvent(RecentControlEvent(summary: "Listener recovered on port \(port) (\(bindMode.displayName))"))
            }
            return
        }
        wasWaiting = false
        isRunning = true
        Self.logger.info("Remote control server listening on port \(port) (\(bindMode.rawValue, privacy: .public))")
        callbacks.onPhaseChanged(.listening(port: port, bindMode: bindMode))
        callbacks.onEvent(RecentControlEvent(summary: "Listening on port \(port) (\(bindMode.displayName))"))
        startSnapshotBroadcasting()
    }

    private func failStart(attemptID: UUID, failure: RemoteControlFailure) {
        guard startAttemptID == attemptID else { return }
        startAttemptID = UUID()
        isRunning = false
        wasWaiting = false
        cancelListeners()
        snapshotStreamTask?.cancel()
        snapshotStreamTask = nil
        progressTimer?.cancel()
        progressTimer = nil
        let active = Array(connections.values)
        connections.removeAll()
        for conn in active {
            conn.closeGracefully(wsCode: .goingAway, reason: "Server listener failed")
        }
        callbacks.onClientsChanged([])
        Self.logger.error("Remote control server failed: \(failure.userMessage, privacy: .public)")
        callbacks.onPhaseChanged(.failed(failure))
        callbacks.onEvent(RecentControlEvent(summary: failure.userMessage, isError: true))
    }

    private func cancelListeners() {
        for listener in listeners {
            listener.stateUpdateHandler = nil
            listener.newConnectionHandler = nil
            listener.cancel()
        }
        listeners.removeAll()
    }

    private static func mapNWError(_ error: NWError, port: UInt16) -> RemoteControlFailure {
        if case .posix(let code) = error, code == .EADDRINUSE {
            return .portInUse(port)
        }
        return .transport(error.localizedDescription)
    }

    private static func mapError(_ error: Error, port: UInt16) -> RemoteControlFailure {
        if let nwError = error as? NWError {
            return mapNWError(nwError, port: port)
        }
        return .transport(error.localizedDescription)
    }

    // MARK: - Connection Management

    private func acceptConnection(_ nwConn: NWConnection) {
        guard isRunning, !isStopping else {
            nwConn.cancel()
            return
        }
        let client = ControlClientConnection(connection: nwConn, queue: queue, delegate: self)
        if connections.count >= Self.maxConnections {
            client.rejectOverCapacity()
            return
        }
        connections[client.id] = client
        client.start()
        publishClientList()
    }

    func connectionDidClose(_ connection: ControlClientConnection) {
        connections.removeValue(forKey: connection.id)
        reconcileProgressTimer()
        publishClientList()
    }

    func connectionDidUpdateState(_ connection: ControlClientConnection) {
        reconcileProgressTimer()
        publishClientList()
    }

    private func publishClientList() {
        let list = connections.values
            .map(\.clientInfo)
            .sorted { $0.connectedAt < $1.connectedAt }
        callbacks.onClientsChanged(list)
    }

    // MARK: - Snapshot & Progress Broadcasts

    private func startSnapshotBroadcasting() {
        snapshotStreamTask?.cancel()
        let adapter = self.adapter
        snapshotStreamTask = Task { @MainActor [weak self] in
            for await snapshot in adapter.wireSnapshotStream() {
                guard let self, !Task.isCancelled else { break }
                let encoded = ControlWebSocketEncoder.encodeJSON(ControlWSServerFrame.snapshot(snapshot))
                self.queue.async { [weak self] in
                    guard let self else { return }
                    for conn in self.connections.values where conn.lifecycle == .webSocketReady {
                        conn.sendCoalescedSnapshot(encoded)
                    }
                }
            }
        }
    }

    private func reconcileProgressTimer() {
        let hasSubscriber = connections.values.contains { $0.lifecycle == .webSocketReady && $0.progressSubscribed }
        if hasSubscriber && progressTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 1.0)
            timer.setEventHandler { [weak self] in
                self?.pollAndBroadcastProgress()
            }
            progressTimer = timer
            timer.resume()
        } else if !hasSubscriber, let timer = progressTimer {
            timer.cancel()
            progressTimer = nil
        }
    }

    private func pollAndBroadcastProgress() {
        let subscribers = connections.values.filter { $0.lifecycle == .webSocketReady && $0.progressSubscribed }
        guard !subscribers.isEmpty else {
            reconcileProgressTimer()
            return
        }
        let filters: [(UUID, [WorkspaceTargetWire]?)] = subscribers.map { ($0.id, $0.progressWorkspaceFilter) }
        let adapter = self.adapter
        DispatchQueue.main.async { [weak self] in
            var perClient: [UUID: [WorkspacePlaybackProgressWire]] = [:]
            for (clientID, filter) in filters {
                let ids = adapter.resolveWorkspaceIDs(for: filter)
                perClient[clientID] = adapter.playbackProgressSnapshot(for: ids)
            }
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self else { return }
                for (clientID, progresses) in perClient {
                    guard let conn = self.connections[clientID] else { continue }
                    for progress in progresses {
                        conn.sendCoalescedProgress(progress)
                    }
                }
            }
        }
    }

    // MARK: - Auth Helpers

    private func verifyBearer(_ token: String?) -> IdempotencyAuthScope? {
        guard authRequired else { return .unauthenticatedLocalhost }
        guard let token, let expected = tokenDigest else { return nil }
        guard RemoteControlTokenVerifier.matches(candidate: token, expectedDigest: expected) else { return nil }
        return .bearerTokenHash(expected)
    }

    // MARK: - WebSocket Delegate

    func connection(
        _ connection: ControlClientConnection,
        evaluateWebSocketUpgrade request: HTTP1Request
    ) -> ControlWebSocketUpgradeDecision {
        if let guardFailure = ControlHTTP1Codec.validateSecurityGuards(request: request, bindMode: bindMode) {
            return .reject(guardFailure)
        }
        guard request.header("sec-websocket-version") == "13",
              let wsKey = request.header("sec-websocket-key"), !wsKey.isEmpty else {
            return .reject(.transportError(
                statusCode: 400,
                code: "invalid_websocket_upgrade",
                message: "WebSocket upgrade requires Sec-WebSocket-Version: 13 and Sec-WebSocket-Key.",
                closeConnection: true
            ))
        }

        let acceptKey = ControlHTTP1Codec.webSocketAcceptKey(for: wsKey)
        if !authRequired {
            return .acceptReady(acceptKey: acceptKey, authScope: .unauthenticatedLocalhost)
        }
        if request.hasAuthorizationHeader {
            if let scope = verifyBearer(request.bearerToken) {
                return .acceptReady(acceptKey: acceptKey, authScope: scope)
            }
            return .reject(.transportError(
                statusCode: 401,
                code: "unauthorized",
                message: "Invalid Authorization Bearer token.",
                closeConnection: true
            ))
        }
        return .acceptAuthenticating(acceptKey: acceptKey)
    }

    func connection(
        _ connection: ControlClientConnection,
        authenticateWebSocketToken token: String
    ) -> IdempotencyAuthScope? {
        verifyBearer(token)
    }

    func connectionServerHelloInfo(_ connection: ControlClientConnection) -> (apiVersion: Int, appVersion: String, serverInstanceId: UUID) {
        (ControlPlaneWireAdapter.apiVersion, appVersion, serverInstanceId)
    }

    func connectionCurrentSnapshotForWebSocket(
        _ connection: ControlClientConnection,
        completion: @escaping @Sendable (ControlPlaneWireSnapshot) -> Void
    ) {
        let adapter = self.adapter
        DispatchQueue.main.async {
            completion(adapter.currentSnapshot())
        }
    }

    func connection(
        _ connection: ControlClientConnection,
        handleWebSocketFrame frame: ControlWSClientFrame,
        authScope: IdempotencyAuthScope
    ) {
        switch frame {
        case .auth:
            break
        case .subscribeProgress(let workspaces):
            connection.setProgressSubscription(subscribed: true, filter: workspaces)
            reconcileProgressTimer()
            pollAndBroadcastProgress()
        case .unsubscribeProgress:
            connection.setProgressSubscription(subscribed: false, filter: nil)
            reconcileProgressTimer()
        case .preflight(let requestId, let command):
            let adapter = self.adapter
            DispatchQueue.main.async { [weak self, weak connection] in
                let result = adapter.preflight(command)
                guard let self, let connection else { return }
                self.queue.async {
                    switch result {
                    case .success(let resolved):
                        connection.sendHighPriorityWSFrame(.preflightSuccess(requestId: requestId, resolvedCommand: resolved))
                    case .failure(let rejection):
                        connection.sendHighPriorityWSFrame(.preflightRejection(requestId: requestId, rejection: rejection))
                    }
                }
            }
        case .command(let requestId, let idempotencyKey, let command):
            let adapter = self.adapter
            let onEvent = callbacks.onEvent
            DispatchQueue.main.async { [weak self, weak connection] in
                let result = adapter.execute(command, idempotencyScope: authScope, idempotencyKey: idempotencyKey)
                guard let self, let connection else { return }
                self.queue.async {
                    switch result {
                    case .success(let output):
                        onEvent(RecentControlEvent(summary: "WS \(command.actionName) executed (rev \(output.revision))"))
                        connection.sendHighPriorityWSFrame(.commandSuccess(
                            requestId: requestId,
                            revision: output.revision,
                            resolvedCommand: output.resolvedCommand,
                            snapshot: output.snapshot
                        ))
                    case .failure(let rejection):
                        onEvent(RecentControlEvent(summary: "WS \(command.actionName) rejected: \(rejection.diagnosticSummary)", isError: true))
                        connection.sendHighPriorityWSFrame(.commandRejection(requestId: requestId, rejection: rejection))
                    }
                }
            }
        }
    }

    // MARK: - HTTP Routing

    func connection(
        _ connection: ControlClientConnection,
        handleHTTPRequest request: HTTP1Request,
        completion: @escaping @Sendable (HTTP1Response) -> Void
    ) {
        if let guardFailure = ControlHTTP1Codec.validateSecurityGuards(request: request, bindMode: bindMode) {
            completion(guardFailure)
            return
        }

        // Public health endpoint
        if request.path == "/api/v1/health" {
            guard request.method == "GET" else {
                completion(.transportError(statusCode: 405, code: "method_not_allowed", message: "Use GET for /api/v1/health."))
                return
            }
            let payload = HealthWire(
                apiVersion: ControlPlaneWireAdapter.apiVersion,
                appVersion: appVersion,
                serverInstanceId: serverInstanceId,
                authRequired: authRequired
            )
            completion(.json(statusCode: 200, payload: payload))
            return
        }

        // All other endpoints require Bearer*
        guard let authScope = verifyBearer(request.bearerToken) else {
            completion(.transportError(
                statusCode: 401,
                code: "unauthorized",
                message: "Missing or invalid Authorization: Bearer token."
            ))
            return
        }
        connection.markHTTPAuthenticated(scope: authScope)

        if let contentTypeError = ControlHTTP1Codec.validateJSONContentType(request: request) {
            completion(contentTypeError)
            return
        }

        let segments = request.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard segments.count >= 3, segments[0] == "api", segments[1] == "v1" else {
            completion(.transportError(statusCode: 404, code: "not_found", message: "Unknown endpoint '\(request.path)'."))
            return
        }

        let adapter = self.adapter
        let onEvent = callbacks.onEvent
        let headerIdempotencyKey = request.header("idempotency-key")

        switch (request.method, segments.dropFirst(2).map { $0 }) {
        case ("GET", ["snapshot"]):
            DispatchQueue.main.async {
                let snap = adapter.currentSnapshot()
                completion(.json(statusCode: 200, payload: snap))
            }

        case ("GET", let rest) where rest.count == 2 && rest[0] == "workspaces":
            let rawTarget = rest[1].removingPercentEncoding ?? rest[1]
            guard let target = WorkspaceTargetWire(rawString: rawTarget) else {
                let rej = ControlPlaneWireRejection.unknownWorkspace(workspaceTarget: rawTarget)
                completion(.json(statusCode: ControlHTTP1Codec.httpStatus(for: rej), payload: RejectionEnvelope(rej)))
                return
            }
            DispatchQueue.main.async {
                switch adapter.workspaceSnapshot(target: target) {
                case .success(let ws):
                    completion(.json(statusCode: 200, payload: ws))
                case .failure(let rej):
                    completion(.json(statusCode: ControlHTTP1Codec.httpStatus(for: rej), payload: RejectionEnvelope(rej)))
                }
            }

        case ("GET", let rest) where rest.count == 3 && rest[0] == "workspaces" && rest[2] == "slides":
            let rawTarget = rest[1].removingPercentEncoding ?? rest[1]
            guard let target = WorkspaceTargetWire(rawString: rawTarget) else {
                let rej = ControlPlaneWireRejection.unknownWorkspace(workspaceTarget: rawTarget)
                completion(.json(statusCode: ControlHTTP1Codec.httpStatus(for: rej), payload: RejectionEnvelope(rej)))
                return
            }
            DispatchQueue.main.async {
                switch adapter.workspaceSlides(target: target) {
                case .success(let slides):
                    completion(.json(statusCode: 200, payload: slides))
                case .failure(let rej):
                    completion(.json(statusCode: ControlHTTP1Codec.httpStatus(for: rej), payload: RejectionEnvelope(rej)))
                }
            }

        case ("GET", let rest) where rest.count == 3 && rest[0] == "workspaces" && rest[2] == "progress":
            let rawTarget = rest[1].removingPercentEncoding ?? rest[1]
            guard let target = WorkspaceTargetWire(rawString: rawTarget) else {
                let rej = ControlPlaneWireRejection.unknownWorkspace(workspaceTarget: rawTarget)
                completion(.json(statusCode: ControlHTTP1Codec.httpStatus(for: rej), payload: RejectionEnvelope(rej)))
                return
            }
            DispatchQueue.main.async {
                switch adapter.workspaceProgress(target: target) {
                case .success(let prog):
                    completion(.json(statusCode: 200, payload: prog))
                case .failure(let rej):
                    completion(.json(statusCode: ControlHTTP1Codec.httpStatus(for: rej), payload: RejectionEnvelope(rej)))
                }
            }

        case ("POST", ["preflight"]):
            let parsed = ControlPlaneCommandParser.parseHTTPBody(request.body, allowIdempotencyKey: false)
            switch parsed {
            case .failure(let rej):
                completion(.json(statusCode: ControlHTTP1Codec.httpStatus(for: rej), payload: RejectionEnvelope(rej)))
            case .success(let submission):
                DispatchQueue.main.async {
                    switch adapter.preflight(submission.request) {
                    case .success(let resolved):
                        completion(.json(statusCode: 200, payload: PreflightSuccessEnvelope(resolvedCommand: resolved)))
                    case .failure(let rej):
                        completion(.json(statusCode: ControlHTTP1Codec.httpStatus(for: rej), payload: RejectionEnvelope(rej)))
                    }
                }
            }

        case ("POST", ["commands"]):
            executeParsedHTTPCommand(
                body: request.body,
                route: .init(headerIdempotencyKey: headerIdempotencyKey),
                authScope: authScope,
                onEvent: onEvent,
                completion: completion
            )

        case ("POST", let rest) where rest.count == 4 && rest[0] == "workspaces" && rest[2] == "actions":
            let rawTarget = rest[1].removingPercentEncoding ?? rest[1]
            let action = rest[3].removingPercentEncoding ?? rest[3]
            executeParsedHTTPCommand(
                body: request.body,
                route: .init(action: action, workspace: rawTarget, headerIdempotencyKey: headerIdempotencyKey),
                authScope: authScope,
                onEvent: onEvent,
                completion: completion
            )

        case ("POST", let rest) where rest.count == 4 && rest[0] == "destinations" && rest[2] == "actions":
            let rawDest = rest[1].removingPercentEncoding ?? rest[1]
            let action = rest[3].removingPercentEncoding ?? rest[3]
            executeParsedHTTPCommand(
                body: request.body,
                route: .init(action: action, destinationId: rawDest, headerIdempotencyKey: headerIdempotencyKey),
                authScope: authScope,
                onEvent: onEvent,
                completion: completion
            )

        case ("POST", let rest) where rest.count == 2 && rest[0] == "actions":
            let action = rest[1].removingPercentEncoding ?? rest[1]
            executeParsedHTTPCommand(
                body: request.body,
                route: .init(action: action, headerIdempotencyKey: headerIdempotencyKey),
                authScope: authScope,
                onEvent: onEvent,
                completion: completion
            )

        default:
            completion(.transportError(statusCode: 404, code: "not_found", message: "Unknown endpoint '\(request.method) \(request.path)'."))
        }
    }

    private func executeParsedHTTPCommand(
        body: Data,
        route: ControlPlaneCommandParser.RouteContext,
        authScope: IdempotencyAuthScope,
        onEvent: @escaping @Sendable (RecentControlEvent) -> Void,
        completion: @escaping @Sendable (HTTP1Response) -> Void
    ) {
        switch ControlPlaneCommandParser.parseHTTPBody(body, route: route, allowIdempotencyKey: true) {
        case .failure(let rej):
            completion(.json(statusCode: ControlHTTP1Codec.httpStatus(for: rej), payload: RejectionEnvelope(rej)))
        case .success(let submission):
            let adapter = self.adapter
            DispatchQueue.main.async {
                switch adapter.execute(submission.request, idempotencyScope: authScope, idempotencyKey: submission.idempotencyKey) {
                case .success(let output):
                    onEvent(RecentControlEvent(summary: "HTTP \(submission.request.actionName) executed (rev \(output.revision))"))
                    completion(.json(statusCode: 200, payload: CommandSuccessEnvelope(
                        revision: output.revision,
                        resolvedCommand: output.resolvedCommand,
                        snapshot: output.snapshot
                    )))
                case .failure(let rej):
                    onEvent(RecentControlEvent(summary: "HTTP \(submission.request.actionName) rejected: \(rej.diagnosticSummary)", isError: true))
                    completion(.json(statusCode: ControlHTTP1Codec.httpStatus(for: rej), payload: RejectionEnvelope(rej)))
                }
            }
        }
    }
}
