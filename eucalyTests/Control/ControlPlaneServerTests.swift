import CryptoKit
import Foundation
import Network
import XCTest
@testable import eucaly

@MainActor
final class ControlPlaneServerTests: XCTestCase {
    private final class MockActivityAssertion: RemoteControlActivityAssertion, @unchecked Sendable {
        let onEnd: @Sendable () -> Void
        private let lock = NSLock()
        private var ended = false
        init(onEnd: @escaping @Sendable () -> Void) { self.onEnd = onEnd }
        func end() {
            lock.lock()
            let shouldFire = !ended
            ended = true
            lock.unlock()
            if shouldFire { onEnd() }
        }
    }

    private final class MockActivityProvider: RemoteControlActivityProvider, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var activeCount = 0
        func beginListeningActivity() -> any RemoteControlActivityAssertion {
            lock.lock(); activeCount += 1; lock.unlock()
            return MockActivityAssertion { [weak self] in
                guard let self else { return }
                self.lock.lock(); self.activeCount -= 1; self.lock.unlock()
            }
        }
    }

    // MARK: - HTTP/1.1 & WebSocket Codec Unit Tests

    func testHTTP1CodecRejectsMalformedRequestsAndSecurityViolations() {
        // Missing Host in HTTP/1.1 -> 400
        let noHost = Data("GET /api/v1/health HTTP/1.1\r\n\r\n".utf8)
        if case .error(let status, _, _) = ControlHTTP1Codec.parseRequest(from: noHost) {
            XCTAssertEqual(status, 400)
        } else {
            XCTFail("Expected 400 for missing Host")
        }

        // Transfer-Encoding: chunked -> 400
        let chunked = Data("POST /api/v1/commands HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n".utf8)
        if case .error(let status, _, _) = ControlHTTP1Codec.parseRequest(from: chunked) {
            XCTAssertEqual(status, 400)
        } else {
            XCTFail("Expected 400 for chunked Transfer-Encoding")
        }

        // Origin header -> 403
        let withOrigin = Data("GET /api/v1/health HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: https://evil.example\r\n\r\n".utf8)
        if case .request(let req, _) = ControlHTTP1Codec.parseRequest(from: withOrigin) {
            let guardResp = ControlHTTP1Codec.validateSecurityGuards(request: req, bindMode: .localhostOnly)
            XCTAssertEqual(guardResp?.statusCode, 403)
        } else {
            XCTFail("Expected parsed request")
        }

        // DNS rebinding Host in localhostOnly -> 403
        let badHost = Data("GET /api/v1/health HTTP/1.1\r\nHost: attacker.example:49417\r\n\r\n".utf8)
        if case .request(let req, _) = ControlHTTP1Codec.parseRequest(from: badHost) {
            let guardResp = ControlHTTP1Codec.validateSecurityGuards(request: req, bindMode: .localhostOnly)
            XCTAssertEqual(guardResp?.statusCode, 403)
        } else {
            XCTFail("Expected parsed request")
        }

        // Non-JSON Content-Type on non-empty POST -> 415
        let textPost = Data("POST /api/v1/commands HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\n{}".utf8)
        if case .request(let req, _) = ControlHTTP1Codec.parseRequest(from: textPost) {
            let ctResp = ControlHTTP1Codec.validateJSONContentType(request: req)
            XCTAssertEqual(ctResp?.statusCode, 415)
        } else {
            XCTFail("Expected parsed request")
        }
    }

    func testWebSocketDecoderValidationAndFragmentation() throws {
        // Unmasked client frame -> 1002
        let unmasked = ControlWebSocketDecoder()
        unmasked.append(Data([0x81, 0x02, 0x68, 0x69]))
        XCTAssertThrowsError(try unmasked.nextEvent()) { err in
            XCTAssertEqual((err as? WebSocketDecodeFailure)?.closeCode, .protocolError)
        }

        // Binary frame -> 1003
        let binary = ControlWebSocketDecoder()
        binary.append(Self.makeMaskedClientFrame(opcode: 0x2, fin: true, payload: Data([1, 2, 3])))
        XCTAssertThrowsError(try binary.nextEvent()) { err in
            XCTAssertEqual((err as? WebSocketDecodeFailure)?.closeCode, .unsupportedData)
        }

        // Fragmented text frame reassembly
        let frag = ControlWebSocketDecoder()
        frag.append(Self.makeMaskedClientFrame(opcode: 0x1, fin: false, payload: Data("hel".utf8)))
        frag.append(Self.makeMaskedClientFrame(opcode: 0x0, fin: true, payload: Data("lo".utf8)))
        XCTAssertEqual(try frag.nextEvent(), .text("hello"))
    }

    // MARK: - Live Ephemeral-Port Integration Tests

    func testLiveHTTPAuthCommandsIdempotencyAndWebSocketLifecycle() async throws {
        let store = OutputProfileStore(defaults: nil)
        let outputs = OutputCoordinator(
            profiles: store,
            displays: ProjectionDisplayManager(displays: { [] }),
            retainsPreparedSessions: true,
            driverFactory: { FakeOutputDriver() }
        )
        defer { outputs.stop() }

        let tokenStore = InMemoryRemoteControlTokenStore(initialToken: "test-secret-token-12345")
        let activityProvider = MockActivityProvider()
        let coordinator = RemoteControlCoordinator(
            controlPlane: outputs.makeControlPlane(),
            defaults: nil,
            tokenStore: tokenStore,
            activityProvider: activityProvider,
            appVersion: "9.9.9"
        )

        var prefs = RemoteControlPreferences()
        prefs.enabled = true
        prefs.bindMode = .localhostOnly
        prefs.port = 0
        prefs.requireAuthOnLocalhost = true
        coordinator.applyPreferences(prefs, allowKeychainInteraction: false)

        let port = try await waitForListeningPort(coordinator: coordinator)
        XCTAssertGreaterThan(port, 0)
        XCTAssertEqual(activityProvider.activeCount, 1)

        // 1. Public GET /api/v1/health
        let (healthData, healthResp) = try await httpGet(port: port, path: "/api/v1/health", token: nil)
        XCTAssertEqual(healthResp.statusCode, 200)
        let health = try JSONDecoder().decode(HealthWire.self, from: healthData)
        XCTAssertEqual(health.apiVersion, 1)
        XCTAssertEqual(health.appVersion, "9.9.9")
        XCTAssertTrue(health.authRequired)

        // 2. GET /api/v1/snapshot without token -> 401
        let (_, unauthResp) = try await httpGet(port: port, path: "/api/v1/snapshot", token: nil)
        XCTAssertEqual(unauthResp.statusCode, 401)

        // 3. GET /api/v1/snapshot with token -> 200
        let (snapData, snapResp) = try await httpGet(port: port, path: "/api/v1/snapshot", token: "test-secret-token-12345")
        XCTAssertEqual(snapResp.statusCode, 200)
        let snap = try JSONDecoder().decode(ControlPlaneWireSnapshot.self, from: snapData)
        XCTAssertEqual(snap.workspaces.count, 1)
        XCTAssertTrue(snap.workspaces[0].monitorAudioLocally)

        // 4. Empty-body POST action route
        let (actData, actResp) = try await httpPost(
            port: port,
            path: "/api/v1/workspaces/primary/actions/toggleMonitorAudioLocally",
            token: "test-secret-token-12345",
            body: nil,
            idempotencyKey: "k-toggle-1"
        )
        XCTAssertEqual(actResp.statusCode, 200)
        let actJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: actData) as? [String: Any])
        XCTAssertEqual(actJSON["ok"] as? Bool, true)
        XCTAssertFalse(store.document.workspaces[0].monitorAudioLocally)

        // 5. WebSocket Upgrade with wrong Bearer header -> 401 (no upgrade)
        let badUpgradeResp = try await rawTCPExchange(
            port: port,
            send: Data("GET /api/v1/ws HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nAuthorization: Bearer wrong-token\r\n\r\n".utf8)
        )
        let badUpgradeStr = String(data: badUpgradeResp, encoding: .utf8) ?? ""
        XCTAssertTrue(badUpgradeStr.hasPrefix("HTTP/1.1 401 Unauthorized"))

        // 6. Clean shutdown releases App Nap activity assertion
        await coordinator.shutdownForTermination()
        XCTAssertEqual(coordinator.phase, RemoteControlPhase.disabled)
        XCTAssertEqual(activityProvider.activeCount, 0)
    }

    func testRapidPortChangesCloseOldPortAndListenOnlyOnLatestPort() async throws {
        let store = OutputProfileStore(defaults: nil)
        let outputs = OutputCoordinator(
            profiles: store,
            displays: ProjectionDisplayManager(displays: { [] }),
            retainsPreparedSessions: true,
            driverFactory: { FakeOutputDriver() }
        )
        defer { outputs.stop() }

        let tokenStore = InMemoryRemoteControlTokenStore(initialToken: "port-switch-token")
        let coordinator = RemoteControlCoordinator(
            controlPlane: outputs.makeControlPlane(),
            defaults: nil,
            tokenStore: tokenStore,
            appVersion: "1.0.0"
        )

        var prefs = RemoteControlPreferences()
        prefs.enabled = true
        prefs.bindMode = .localhostOnly
        prefs.port = 0
        coordinator.applyPreferences(prefs, allowKeychainInteraction: false)
        let port1 = try await waitForListeningPort(coordinator: coordinator)

        // Hold an active HTTP keep-alive connection on port1 so stop() hits the async grace window
        let (_, resp1) = try await httpGet(port: port1, path: "/api/v1/health", token: nil)
        XCTAssertEqual(resp1.statusCode, 200)

        // Pick two free ports via ephemeral listeners, then release them before switching
        let port2 = try reserveAndReleaseEphemeralPort()
        let port3 = try reserveAndReleaseEphemeralPort()
        XCTAssertNotEqual(port1, port2)
        XCTAssertNotEqual(port2, port3)
        XCTAssertNotEqual(port1, port3)

        // Rapidly switch port1 -> port2 -> port3 without awaiting in between
        coordinator.setPort(port2)
        coordinator.setPort(port3)

        // Wait until coordinator settles on port3
        var settledPort: UInt16?
        for _ in 0..<150 {
            if coordinator.phase.listeningPort == port3 {
                settledPort = port3
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(settledPort, port3, "Coordinator must settle on latest port \(port3), got \(coordinator.phase)")

        // port3 must serve requests
        let (_, resp3) = try await httpGet(port: port3, path: "/api/v1/health", token: nil)
        XCTAssertEqual(resp3.statusCode, 200)

        // Old port1 must refuse connections (no orphaned listener)
        do {
            _ = try await httpGet(port: port1, path: "/api/v1/health", token: nil)
            XCTFail("Old port \(port1) should no longer be listening after port change")
        } catch {
            // Expected connection refused
        }

        // Intermediate port2 must also not be listening
        do {
            _ = try await httpGet(port: port2, path: "/api/v1/health", token: nil)
            XCTFail("Intermediate port \(port2) should not be listening after rapid port change")
        } catch {
            // Expected connection refused
        }

        await coordinator.shutdownForTermination()
    }

    func testEnablingAuthEvictsLiveUnauthenticatedWebSocket() async throws {
        let store = OutputProfileStore(defaults: nil)
        let outputs = OutputCoordinator(
            profiles: store,
            displays: ProjectionDisplayManager(displays: { [] }),
            retainsPreparedSessions: true,
            driverFactory: { FakeOutputDriver() }
        )
        defer { outputs.stop() }

        let tokenStore = InMemoryRemoteControlTokenStore(initialToken: "evict-token-123")
        let coordinator = RemoteControlCoordinator(
            controlPlane: outputs.makeControlPlane(),
            defaults: nil,
            tokenStore: tokenStore,
            appVersion: "1.0.0"
        )
        defer { Task { @MainActor in await coordinator.shutdownForTermination() } }

        var prefs = RemoteControlPreferences()
        prefs.enabled = true
        prefs.bindMode = .localhostOnly
        prefs.port = 0
        prefs.requireAuthOnLocalhost = false
        coordinator.applyPreferences(prefs, allowKeychainInteraction: false)
        let port = try await waitForListeningPort(coordinator: coordinator)

        let wsTask = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)/api/v1/ws")!)
        wsTask.resume()
        defer { wsTask.cancel(with: .normalClosure, reason: nil) }

        // Receive initial hello frame
        let helloMsg = try await wsTask.receive()
        if case .string(let text) = helloMsg {
            XCTAssertTrue(text.contains("\"type\":\"hello\""))
        } else {
            XCTFail("Expected text hello frame")
        }

        try await waitUntil { coordinator.connectedClients.count == 1 }
        XCTAssertTrue(coordinator.connectedClients[0].isWebSocket)

        // Enabling auth must evict the existing unauthenticated WebSocket
        coordinator.setRequireAuthOnLocalhost(true)

        // Drain frames until WebSocket closes
        var closed = false
        for _ in 0..<5 {
            do {
                _ = try await wsTask.receive()
            } catch {
                closed = true
                break
            }
        }
        XCTAssertTrue(closed, "Existing unauthenticated WebSocket must be disconnected when auth is enabled")
        try await waitUntil { coordinator.connectedClients.isEmpty }

        await coordinator.shutdownForTermination()
    }

    func testKeychainFailureDuringAuthEnableStopsRunningServer() async throws {
        let store = OutputProfileStore(defaults: nil)
        let outputs = OutputCoordinator(
            profiles: store,
            displays: ProjectionDisplayManager(displays: { [] }),
            retainsPreparedSessions: true,
            driverFactory: { FakeOutputDriver() }
        )
        defer { outputs.stop() }

        let tokenStore = InMemoryRemoteControlTokenStore(initialToken: nil)
        let activityProvider = MockActivityProvider()
        let coordinator = RemoteControlCoordinator(
            controlPlane: outputs.makeControlPlane(),
            defaults: nil,
            tokenStore: tokenStore,
            activityProvider: activityProvider,
            appVersion: "1.0.0"
        )

        var prefs = RemoteControlPreferences()
        prefs.enabled = true
        prefs.bindMode = .localhostOnly
        prefs.port = 0
        prefs.requireAuthOnLocalhost = false
        coordinator.applyPreferences(prefs, allowKeychainInteraction: false)
        let port = try await waitForListeningPort(coordinator: coordinator)
        XCTAssertEqual(activityProvider.activeCount, 1)

        // Simulate locked/unavailable keychain when turning auth ON
        tokenStore.setSimulatedError(errSecInteractionNotAllowed)
        coordinator.setRequireAuthOnLocalhost(true)

        XCTAssertEqual(coordinator.phase, .failed(.keychainUnavailable(errSecInteractionNotAllowed)))
        XCTAssertEqual(activityProvider.activeCount, 0)

        // Old server must actually stop listening (fail closed)
        try await waitUntil {
            do {
                _ = try await self.httpGet(port: port, path: "/api/v1/health", token: nil)
                return false
            } catch {
                return true
            }
        }

        // Unlock keychain and retry -> server comes back with auth required
        tokenStore.setSimulatedError(nil)
        coordinator.retryStart()
        let newPort = try await waitForListeningPort(coordinator: coordinator)
        let (_, unauthResp) = try await httpGet(port: newPort, path: "/api/v1/snapshot", token: nil)
        XCTAssertEqual(unauthResp.statusCode, 401)

        await coordinator.shutdownForTermination()
    }

    func testListenerWaitingTransientRecoversAndPostListenFailureTearsDownClients() async throws {
        XCTAssertTrue(ControlPlaneServer.isFatalListenerWaitingError(.posix(.EADDRINUSE)))
        XCTAssertFalse(ControlPlaneServer.isFatalListenerWaitingError(.posix(.EHOSTUNREACH)))

        let store = OutputProfileStore(defaults: nil)
        let outputs = OutputCoordinator(
            profiles: store,
            displays: ProjectionDisplayManager(displays: { [] }),
            retainsPreparedSessions: true,
            driverFactory: { FakeOutputDriver() }
        )
        defer { outputs.stop() }

        let coordinator = RemoteControlCoordinator(
            controlPlane: outputs.makeControlPlane(),
            defaults: nil,
            tokenStore: InMemoryRemoteControlTokenStore(initialToken: "t"),
            appVersion: "1.0.0"
        )

        var prefs = RemoteControlPreferences()
        prefs.enabled = true
        prefs.bindMode = .localhostOnly
        prefs.port = 0
        prefs.requireAuthOnLocalhost = false
        coordinator.applyPreferences(prefs, allowKeychainInteraction: false)
        let port = try await waitForListeningPort(coordinator: coordinator)

        let wsTask = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)/api/v1/ws")!)
        wsTask.resume()
        defer { wsTask.cancel(with: .normalClosure, reason: nil) }
        _ = try await wsTask.receive()
        try await waitUntil { coordinator.connectedClients.count == 1 }

        // Transient .waiting must surface .waiting phase without killing the listener or clients
        coordinator.simulateListenerStateForTesting(.waiting(.posix(.EHOSTUNREACH)))
        try await waitUntil {
            if case .waiting = coordinator.phase { return true }
            return false
        }
        XCTAssertEqual(coordinator.connectedClients.count, 1)
        let (_, healthResp) = try await httpGet(port: port, path: "/api/v1/health", token: nil)
        XCTAssertEqual(healthResp.statusCode, 200)

        // Recovering back to .ready restores .listening phase and logs recovery
        coordinator.simulateListenerStateForTesting(.ready)
        try await waitUntil {
            coordinator.phase == .listening(port: port, bindMode: .localhostOnly)
                && coordinator.recentEvents.contains { $0.summary.contains("Listener recovered") }
        }

        // Post-listen .failed must tear down active connections and clear clients
        coordinator.simulateListenerStateForTesting(.failed(.posix(.ENETDOWN)))
        try await waitUntil {
            if case .failed = coordinator.phase { return coordinator.connectedClients.isEmpty }
            return false
        }

        var wsClosed = false
        for _ in 0..<5 {
            do {
                _ = try await wsTask.receive()
            } catch {
                wsClosed = true
                break
            }
        }
        XCTAssertTrue(wsClosed, "Active WebSocket must be closed after post-listen failure")

        await coordinator.shutdownForTermination()
    }

    func testHTTPClientWithValidBearerTokenIsMarkedAuthenticated() async throws {
        let store = OutputProfileStore(defaults: nil)
        let outputs = OutputCoordinator(
            profiles: store,
            displays: ProjectionDisplayManager(displays: { [] }),
            retainsPreparedSessions: true,
            driverFactory: { FakeOutputDriver() }
        )
        defer { outputs.stop() }

        let token = "http-auth-label-token"
        let coordinator = RemoteControlCoordinator(
            controlPlane: outputs.makeControlPlane(),
            defaults: nil,
            tokenStore: InMemoryRemoteControlTokenStore(initialToken: token),
            appVersion: "1.0.0"
        )

        var prefs = RemoteControlPreferences()
        prefs.enabled = true
        prefs.bindMode = .localhostOnly
        prefs.port = 0
        prefs.requireAuthOnLocalhost = true
        coordinator.applyPreferences(prefs, allowKeychainInteraction: false)
        let port = try await waitForListeningPort(coordinator: coordinator)

        // Open a keep-alive TCP connection and send an authenticated HTTP request
        let conn = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let queue = DispatchQueue(label: "test.http.keepalive")
        defer { conn.cancel() }

        let request = Data(
            "GET /api/v1/snapshot HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\nConnection: keep-alive\r\n\r\n".utf8
        )
        let responseData: Data = try await withCheckedThrowingContinuation { continuation in
            nonisolated(unsafe) var resumed = false
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: request, completion: .contentProcessed { _ in
                        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, err in
                            guard !resumed else { return }
                            resumed = true
                            if let data { continuation.resume(returning: data) }
                            else { continuation.resume(throwing: err ?? URLError(.cannotLoadFromNetwork)) }
                        }
                    })
                case .failed(let err):
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(throwing: err)
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }
        let responseHead = String(data: responseData, encoding: .utf8) ?? ""
        XCTAssertTrue(responseHead.hasPrefix("HTTP/1.1 200 OK"))

        try await waitUntil {
            coordinator.connectedClients.contains { !$0.isWebSocket && $0.authenticated }
        }

        await coordinator.shutdownForTermination()
    }

    private func waitUntil(
        timeoutIterations: Int = 100,
        condition: @escaping () async -> Bool
    ) async throws {
        for _ in 0..<timeoutIterations {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for condition")
    }

    private func reserveAndReleaseEphemeralPort() throws -> UInt16 {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        let listener = try NWListener(using: params)
        let sem = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "test.ephemeral.port")
        nonisolated(unsafe) var port: UInt16 = 0
        listener.newConnectionHandler = { conn in conn.cancel() }
        listener.stateUpdateHandler = { state in
            if case .ready = state {
                port = listener.port?.rawValue ?? 0
                listener.cancel()
            } else if case .cancelled = state {
                sem.signal()
            }
        }
        listener.start(queue: queue)
        _ = sem.wait(timeout: .now() + 2)
        XCTAssertGreaterThan(port, 0)
        return port
    }

    // MARK: - Helpers

    private func waitForListeningPort(coordinator: RemoteControlCoordinator) async throws -> UInt16 {
        for _ in 0..<100 {
            if let port = coordinator.phase.listeningPort {
                return port
            }
            if case .failed(let failure) = coordinator.phase {
                XCTFail("Server failed to start: \(failure)")
                return 0
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for server to enter .listening")
        return 0
    }

    private func httpGet(port: UInt16, path: String, token: String?) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        req.httpMethod = "GET"
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, resp) = try await URLSession.shared.data(for: req)
        return (data, try XCTUnwrap(resp as? HTTPURLResponse))
    }

    private func httpPost(
        port: UInt16,
        path: String,
        token: String?,
        body: Data?,
        idempotencyKey: String? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        req.httpMethod = "POST"
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let idempotencyKey { req.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key") }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        return (data, try XCTUnwrap(resp as? HTTPURLResponse))
    }

    private func rawTCPExchange(port: UInt16, send: Data) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let conn = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            let queue = DispatchQueue(label: "test.raw.tcp")
            nonisolated(unsafe) var resumed = false
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: send, completion: .contentProcessed { _ in
                        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, err in
                            guard !resumed else { return }
                            resumed = true
                            conn.cancel()
                            if let data { continuation.resume(returning: data) }
                            else { continuation.resume(throwing: err ?? URLError(.cannotLoadFromNetwork)) }
                        }
                    })
                case .failed(let err):
                    guard !resumed else { return }
                    resumed = true
                    conn.cancel()
                    continuation.resume(throwing: err)
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }
    }

    private static func makeMaskedClientFrame(opcode: UInt8, fin: Bool, payload: Data) -> Data {
        var out = Data()
        out.append((fin ? 0x80 : 0x00) | (opcode & 0x0F))
        let mask: [UInt8] = [0x12, 0x34, 0x56, 0x78]
        out.append(0x80 | UInt8(payload.count))
        out.append(contentsOf: mask)
        for (idx, byte) in payload.enumerated() {
            out.append(byte ^ mask[idx & 3])
        }
        return out
    }
}
