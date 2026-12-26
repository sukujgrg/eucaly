import Foundation
import Network
import os

nonisolated enum ControlClientLifecycle: Equatable, Sendable {
    case http
    case webSocketAuthenticating
    case webSocketReady
    case closing
    case closed
}

nonisolated protocol ControlClientConnectionDelegate: AnyObject, Sendable {
    func connectionDidClose(_ connection: ControlClientConnection)
    func connectionDidUpdateState(_ connection: ControlClientConnection)
    func connection(
        _ connection: ControlClientConnection,
        handleHTTPRequest request: HTTP1Request,
        completion: @escaping @Sendable (HTTP1Response) -> Void
    )
    func connection(
        _ connection: ControlClientConnection,
        evaluateWebSocketUpgrade request: HTTP1Request
    ) -> ControlWebSocketUpgradeDecision
    func connection(
        _ connection: ControlClientConnection,
        authenticateWebSocketToken token: String
    ) -> IdempotencyAuthScope?
    func connection(
        _ connection: ControlClientConnection,
        handleWebSocketFrame frame: ControlWSClientFrame,
        authScope: IdempotencyAuthScope
    )
    func connectionCurrentSnapshotForWebSocket(
        _ connection: ControlClientConnection,
        completion: @escaping @Sendable (ControlPlaneWireSnapshot) -> Void
    )
    func connectionServerHelloInfo(_ connection: ControlClientConnection) -> (apiVersion: Int, appVersion: String, serverInstanceId: UUID)
}

nonisolated enum ControlWebSocketUpgradeDecision: Sendable {
    case reject(HTTP1Response)
    case acceptReady(acceptKey: String, authScope: IdempotencyAuthScope)
    case acceptAuthenticating(acceptKey: String)
}

/// Manages a single TCP connection on `serverQueue` (HTTP/1.1 keep-alive → optional RFC 6455 WebSocket).
nonisolated final class ControlClientConnection: @unchecked Sendable {
    static let maxHighPriorityFrames = 32
    static let maxHighPriorityBytes = 262_144
    static let authTimeoutSeconds: TimeInterval = 3.0
    static let pingIntervalSeconds: TimeInterval = 15.0
    static let pongTimeoutSeconds: TimeInterval = 30.0

    let id = UUID()
    let connectedAt = Date()
    let remoteAddress: String

    private let connection: NWConnection
    private let queue: DispatchQueue
    private weak var delegate: (any ControlClientConnectionDelegate)?

    private(set) var lifecycle: ControlClientLifecycle = .http
    private(set) var authScope: IdempotencyAuthScope = .unauthenticatedLocalhost
    private(set) var progressSubscribed = false
    private(set) var progressWorkspaceFilter: [WorkspaceTargetWire]?
    private var lastSentProgress: [UUID: WorkspacePlaybackProgressWire] = [:]

    private var httpBuffer = Data()
    private var isProcessingHTTPRequest = false
    private let wsDecoder = ControlWebSocketDecoder()

    // Outbound write pump (serverQueue only)
    private var highPriorityQueue: [Data] = []
    private var highPriorityBytes = 0
    private var latestSnapshotFrame: Data?
    private var latestProgressFrames: [UUID: Data] = [:]
    private var isWriting = false
    private var closeAfterDrain = false

    // Timers (serverQueue only)
    private var authTimer: DispatchWorkItem?
    private var heartbeatTimer: DispatchSourceTimer?
    private var lastPongUptime: TimeInterval = ProcessInfo.processInfo.systemUptime

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        delegate: any ControlClientConnectionDelegate
    ) {
        self.connection = connection
        self.queue = queue
        self.delegate = delegate
        self.remoteAddress = Self.describeEndpoint(connection.endpoint)
    }

    var clientInfo: ConnectedRemoteClientInfo {
        ConnectedRemoteClientInfo(
            id: id,
            remoteAddress: remoteAddress,
            authenticated: lifecycle == .webSocketReady || (lifecycle == .http && authScope != .unauthenticatedLocalhost),
            connectedAt: connectedAt,
            isWebSocket: lifecycle == .webSocketAuthenticating || lifecycle == .webSocketReady
        )
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled:
                self.finishClosed()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveNextChunk()
    }

    func rejectOverCapacity() {
        let response = HTTP1Response.transportError(
            statusCode: 503,
            code: "service_unavailable",
            message: "Maximum remote control connections reached.",
            closeConnection: true
        )
        lifecycle = .closing
        connection.start(queue: queue)
        connection.send(content: response.serialize(), completion: .contentProcessed { [weak self] _ in
            self?.finishClosed()
        })
    }

    func sendHighPriorityWSFrame(_ frame: ControlWSServerFrame) {
        guard lifecycle == .webSocketAuthenticating || lifecycle == .webSocketReady else { return }
        let encoded = ControlWebSocketEncoder.encodeJSON(frame)
        enqueueHighPriority(encoded)
    }

    func sendCoalescedSnapshot(_ encodedFrame: Data) {
        guard lifecycle == .webSocketReady else { return }
        latestSnapshotFrame = encodedFrame
        drainWriteQueue()
    }

    func sendCoalescedProgress(_ progress: WorkspacePlaybackProgressWire) {
        guard lifecycle == .webSocketReady, progressSubscribed else { return }
        if lastSentProgress[progress.workspaceId] == progress { return }
        lastSentProgress[progress.workspaceId] = progress
        let encoded = ControlWebSocketEncoder.encodeJSON(ControlWSServerFrame.progress(progress))
        latestProgressFrames[progress.workspaceId] = encoded
        drainWriteQueue()
    }

    func setProgressSubscription(subscribed: Bool, filter: [WorkspaceTargetWire]?) {
        progressSubscribed = subscribed
        progressWorkspaceFilter = filter
        lastSentProgress.removeAll()
        if !subscribed {
            latestProgressFrames.removeAll()
        }
    }

    func sendWakePing() {
        guard lifecycle == .webSocketReady else { return }
        enqueueHighPriority(ControlWebSocketEncoder.encodePing())
    }

    func markHTTPAuthenticated(scope: IdempotencyAuthScope) {
        guard lifecycle == .http else { return }
        if authScope != scope {
            authScope = scope
            delegate?.connectionDidUpdateState(self)
        }
    }

    func forceClose() {
        finishClosed()
    }

    func closeGracefully(
        wsCode: WebSocketCloseCode = .goingAway,
        reason: String = "",
        errorFrame: ControlWSServerFrame? = nil
    ) {
        guard lifecycle != .closed, lifecycle != .closing else { return }
        let wasWS = (lifecycle == .webSocketAuthenticating || lifecycle == .webSocketReady)
        cancelTimers()
        lifecycle = .closing
        latestSnapshotFrame = nil
        latestProgressFrames.removeAll()
        if wasWS {
            if let errorFrame {
                enqueueHighPriorityIgnoringLimit(ControlWebSocketEncoder.encodeJSON(errorFrame))
            }
            enqueueHighPriorityIgnoringLimit(ControlWebSocketEncoder.encodeClose(code: wsCode, reason: reason))
            closeAfterDrain = true
            drainWriteQueue()
        } else {
            finishClosed()
        }
    }

    // MARK: - Receive Loop

    private func receiveNextChunk() {
        guard lifecycle != .closed && lifecycle != .closing else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.handleReceivedData(data)
            }
            if error != nil || isComplete {
                self.finishClosed()
                return
            }
            if self.lifecycle != .closed && self.lifecycle != .closing {
                self.receiveNextChunk()
            }
        }
    }

    private func handleReceivedData(_ data: Data) {
        switch lifecycle {
        case .http:
            httpBuffer.append(data)
            processHTTPBuffer()
        case .webSocketAuthenticating, .webSocketReady:
            wsDecoder.append(data)
            processWebSocketFrames()
        case .closing, .closed:
            break
        }
    }

    // MARK: - HTTP/1.1 Handling

    private func processHTTPBuffer() {
        guard lifecycle == .http, !isProcessingHTTPRequest else { return }
        switch ControlHTTP1Codec.parseRequest(from: httpBuffer) {
        case .incomplete:
            return
        case .error(let statusCode, let code, let message):
            let response = HTTP1Response.transportError(
                statusCode: statusCode,
                code: code,
                message: message,
                closeConnection: true
            )
            lifecycle = .closing
            sendRawAndClose(response.serialize())
        case .request(let request, let consumedBytes):
            httpBuffer.removeFirst(consumedBytes)
            if request.path == "/api/v1/ws" && request.isWebSocketUpgrade {
                handleWebSocketUpgrade(request)
                return
            }
            isProcessingHTTPRequest = true
            guard let delegate else {
                finishClosed()
                return
            }
            delegate.connection(self, handleHTTPRequest: request) { [weak self] response in
                guard let self else { return }
                self.queue.async { [weak self] in
                    guard let self, self.lifecycle == .http else { return }
                    let shouldClose = response.closeConnection || !request.wantsKeepAlive
                    let finalResponse = HTTP1Response(
                        statusCode: response.statusCode,
                        reasonPhrase: response.reasonPhrase,
                        headers: response.headers,
                        body: response.body,
                        closeConnection: shouldClose
                    )
                    if shouldClose {
                        self.lifecycle = .closing
                        self.sendRawAndClose(finalResponse.serialize())
                    } else {
                        self.connection.send(content: finalResponse.serialize(), completion: .contentProcessed { [weak self] sendError in
                            guard let self else { return }
                            if sendError != nil {
                                self.finishClosed()
                                return
                            }
                            self.isProcessingHTTPRequest = false
                            self.processHTTPBuffer()
                        })
                    }
                }
            }
        }
    }

    private func handleWebSocketUpgrade(_ request: HTTP1Request) {
        guard let delegate else { finishClosed(); return }
        let decision = delegate.connection(self, evaluateWebSocketUpgrade: request)
        switch decision {
        case .reject(let response):
            lifecycle = .closing
            sendRawAndClose(response.serialize())

        case .acceptReady(let acceptKey, let scope):
            authScope = scope
            lifecycle = .webSocketReady
            let upgradeData = HTTP1Response.webSocketUpgrade(acceptKey: acceptKey).serialize()
            let hello = delegate.connectionServerHelloInfo(self)
            let helloFrame = ControlWebSocketEncoder.encodeJSON(ControlWSServerFrame.hello(
                apiVersion: hello.apiVersion,
                appVersion: hello.appVersion,
                serverInstanceId: hello.serverInstanceId,
                authenticated: true
            ))
            enqueueHighPriority(upgradeData)
            enqueueHighPriority(helloFrame)
            startHeartbeat()
            delegate.connectionDidUpdateState(self)
            delegate.connectionCurrentSnapshotForWebSocket(self) { [weak self] snapshot in
                guard let self else { return }
                self.queue.async {
                    let frame = ControlWebSocketEncoder.encodeJSON(ControlWSServerFrame.snapshot(snapshot))
                    self.sendCoalescedSnapshot(frame)
                }
            }
            if !httpBuffer.isEmpty {
                wsDecoder.append(httpBuffer)
                httpBuffer.removeAll(keepingCapacity: false)
                processWebSocketFrames()
            }

        case .acceptAuthenticating(let acceptKey):
            lifecycle = .webSocketAuthenticating
            let upgradeData = HTTP1Response.webSocketUpgrade(acceptKey: acceptKey).serialize()
            let hello = delegate.connectionServerHelloInfo(self)
            let helloFrame = ControlWebSocketEncoder.encodeJSON(ControlWSServerFrame.hello(
                apiVersion: hello.apiVersion,
                appVersion: hello.appVersion,
                serverInstanceId: hello.serverInstanceId,
                authenticated: false
            ))
            enqueueHighPriority(upgradeData)
            enqueueHighPriority(helloFrame)
            startAuthDeadlineTimer()
            delegate.connectionDidUpdateState(self)
            if !httpBuffer.isEmpty {
                wsDecoder.append(httpBuffer)
                httpBuffer.removeAll(keepingCapacity: false)
                processWebSocketFrames()
            }
        }
    }

    // MARK: - WebSocket Frame Processing

    private func processWebSocketFrames() {
        while lifecycle == .webSocketAuthenticating || lifecycle == .webSocketReady {
            do {
                guard let event = try wsDecoder.nextEvent() else { return }
                switch event {
                case .ping(let payload):
                    enqueueHighPriority(ControlWebSocketEncoder.encodePong(payload))
                case .pong:
                    lastPongUptime = ProcessInfo.processInfo.systemUptime
                case .close:
                    closeGracefully(wsCode: .normalClosure, reason: "")
                    return
                case .text(let text):
                    handleWebSocketText(text)
                }
            } catch {
                closeGracefully(wsCode: error.closeCode, reason: "")
                return
            }
        }
    }

    private func handleWebSocketText(_ text: String) {
        guard let delegate else { finishClosed(); return }
        let data = Data(text.utf8)

        if lifecycle == .webSocketAuthenticating {
            switch ControlWSClientFrame.parse(jsonData: data) {
            case .success(.auth(let token)):
                if let scope = delegate.connection(self, authenticateWebSocketToken: token) {
                    authTimer?.cancel()
                    authTimer = nil
                    authScope = scope
                    lifecycle = .webSocketReady
                    let hello = delegate.connectionServerHelloInfo(self)
                    sendHighPriorityWSFrame(.hello(
                        apiVersion: hello.apiVersion,
                        appVersion: hello.appVersion,
                        serverInstanceId: hello.serverInstanceId,
                        authenticated: true
                    ))
                    startHeartbeat()
                    delegate.connectionDidUpdateState(self)
                    delegate.connectionCurrentSnapshotForWebSocket(self) { [weak self] snapshot in
                        guard let self else { return }
                        self.queue.async {
                            let frame = ControlWebSocketEncoder.encodeJSON(ControlWSServerFrame.snapshot(snapshot))
                            self.sendCoalescedSnapshot(frame)
                        }
                    }
                } else {
                    closeGracefully(
                        wsCode: .unauthorized,
                        reason: "Unauthorized",
                        errorFrame: .error(code: .unauthorized, message: "Invalid API token.")
                    )
                }
            default:
                closeGracefully(
                    wsCode: .unauthorized,
                    reason: "Authentication required",
                    errorFrame: .error(code: .unauthorized, message: "First frame must be a valid auth frame.")
                )
            }
            return
        }

        // lifecycle == .webSocketReady
        switch ControlWSClientFrame.parse(jsonData: data) {
        case .success(let frame):
            if case .auth = frame {
                sendHighPriorityWSFrame(.error(code: .invalidFrame, message: "Already authenticated."))
                return
            }
            delegate.connection(self, handleWebSocketFrame: frame, authScope: authScope)
        case .failure(.invalidFrame(let message)):
            sendHighPriorityWSFrame(.error(code: .invalidFrame, message: message))
        case .failure(.commandRejection(let requestId, let isPreflight, let rejection)):
            if isPreflight {
                sendHighPriorityWSFrame(.preflightRejection(requestId: requestId, rejection: rejection))
            } else {
                sendHighPriorityWSFrame(.commandRejection(requestId: requestId, rejection: rejection))
            }
        }
    }

    // MARK: - Write Pump & Backpressure

    private func enqueueHighPriority(_ frameData: Data) {
        guard lifecycle != .closed && lifecycle != .closing else { return }
        if highPriorityQueue.count >= Self.maxHighPriorityFrames
            || highPriorityBytes + frameData.count > Self.maxHighPriorityBytes {
            closeGracefully(
                wsCode: .policyViolation,
                reason: "Backpressure exceeded",
                errorFrame: .error(code: .backpressureExceeded, message: "Client outbound queue limit exceeded.")
            )
            return
        }
        highPriorityQueue.append(frameData)
        highPriorityBytes += frameData.count
        drainWriteQueue()
    }

    private func enqueueHighPriorityIgnoringLimit(_ frameData: Data) {
        highPriorityQueue.append(frameData)
        highPriorityBytes += frameData.count
    }

    private func drainWriteQueue() {
        guard !isWriting, lifecycle != .closed else { return }
        let nextPayload: Data?
        if !highPriorityQueue.isEmpty {
            let first = highPriorityQueue.removeFirst()
            highPriorityBytes = max(0, highPriorityBytes - first.count)
            nextPayload = first
        } else if let snap = latestSnapshotFrame {
            latestSnapshotFrame = nil
            nextPayload = snap
        } else if let firstKey = latestProgressFrames.keys.first, let prog = latestProgressFrames.removeValue(forKey: firstKey) {
            nextPayload = prog
        } else {
            nextPayload = nil
        }

        guard let payload = nextPayload else {
            if closeAfterDrain {
                finishClosed()
            }
            return
        }

        isWriting = true
        connection.send(content: payload, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.isWriting = false
            if error != nil {
                self.finishClosed()
                return
            }
            self.drainWriteQueue()
        })
    }

    private func sendRawAndClose(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            self?.finishClosed()
        })
    }

    // MARK: - Timers & Teardown

    private func startAuthDeadlineTimer() {
        authTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.lifecycle == .webSocketAuthenticating else { return }
            self.closeGracefully(
                wsCode: .unauthorized,
                reason: "Authentication timeout",
                errorFrame: .error(code: .unauthorized, message: "Authentication deadline exceeded.")
            )
        }
        authTimer = item
        queue.asyncAfter(deadline: .now() + Self.authTimeoutSeconds, execute: item)
    }

    private func startHeartbeat() {
        heartbeatTimer?.cancel()
        lastPongUptime = ProcessInfo.processInfo.systemUptime
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.pingIntervalSeconds, repeating: Self.pingIntervalSeconds)
        timer.setEventHandler { [weak self] in
            guard let self, self.lifecycle == .webSocketReady else { return }
            let elapsed = ProcessInfo.processInfo.systemUptime - self.lastPongUptime
            if elapsed > Self.pongTimeoutSeconds {
                self.closeGracefully(wsCode: .goingAway, reason: "Heartbeat timeout")
                return
            }
            self.enqueueHighPriority(ControlWebSocketEncoder.encodePing())
        }
        heartbeatTimer = timer
        timer.resume()
    }

    private func cancelTimers() {
        authTimer?.cancel()
        authTimer = nil
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
    }

    private func finishClosed() {
        guard lifecycle != .closed else { return }
        cancelTimers()
        lifecycle = .closed
        highPriorityQueue.removeAll()
        highPriorityBytes = 0
        latestSnapshotFrame = nil
        latestProgressFrames.removeAll()
        connection.stateUpdateHandler = nil
        connection.cancel()
        delegate?.connectionDidClose(self)
    }

    private static func describeEndpoint(_ endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .hostPort(let host, let port):
            return "\(host):\(port)"
        default:
            return endpoint.debugDescription
        }
    }
}
