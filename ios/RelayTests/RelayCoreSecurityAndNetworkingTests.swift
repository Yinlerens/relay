import XCTest
@testable import Relay

private final class Upstream401MockProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let isUpstream = url.path.contains("/api/tavern/")
        var headers = ["Content-Type": "application/json"]
        if isUpstream {
            headers["x-relay-upstream-error"] = "tavern-auth"
        }
        let body = Data(#"{"error":"SillyTavern 需要重新登录"}"#.utf8)
        let response = HTTPURLResponse(url: url, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class RelayCoreSecurityAndNetworkingTests: XCTestCase {
    // MARK: - RelayAPI URL & encoding safety (P0-5 / P2-1)

    func testTavernDeleteMessageUsesRealQueryItemWithoutEncodingQuestionMark() throws {
        let baseURL = try XCTUnwrap(RelayAPI.normalizedBaseURL(from: "https://relay.example.com"))
        let api = RelayAPI(baseURL: baseURL, token: "secret-tok")

        let reqWithChar = api.tavernDeleteMessageRequest(mesId: 5, characterId: 3)
        XCTAssertEqual(reqWithChar.httpMethod, "DELETE")
        XCTAssertEqual(reqWithChar.value(forHTTPHeaderField: "Authorization"), "Bearer secret-tok")
        XCTAssertEqual(reqWithChar.url?.absoluteString, "https://relay.example.com/api/tavern/messages/5?characterId=3")
        XCTAssertFalse(reqWithChar.url?.absoluteString.contains("%3F") ?? true)

        let reqWithoutChar = api.tavernDeleteMessageRequest(mesId: 5, characterId: nil)
        XCTAssertEqual(reqWithoutChar.url?.absoluteString, "https://relay.example.com/api/tavern/messages/5")
    }

    func testRelayAPIEncodesPathSegmentsAndSanitizesMultipartHeaders() throws {
        let baseURL = try XCTUnwrap(RelayAPI.normalizedBaseURL(from: "https://relay.example.com/sub"))
        let api = RelayAPI(baseURL: baseURL, token: "tok")

        let killReq = try api.killSwarmWorkerRequest(swarmId: "sw/1?x=2", name: "worker #1", removeWorktree: true)
        XCTAssertEqual(killReq.httpMethod, "POST")
        let abs = try XCTUnwrap(killReq.url?.absoluteString)
        XCTAssertTrue(abs.contains("/sub/api/swarms/sw%2F1%3Fx%3D2/workers/worker%20%231/kill"), "Unexpected URL: \(abs)")

        XCTAssertEqual(
            RelayAPI.sanitizeMultipartFilename("evil.png\"\r\nX-Injected: 1"),
            "evil.png_X-Injected: 1"
        )
        XCTAssertEqual(
            RelayAPI.sanitizeMultipartMimeType("image/png\r\nX-Evil: yes"),
            "application/octet-stream"
        )
        XCTAssertEqual(RelayAPI.sanitizeMultipartMimeType("image/webp"), "image/webp")

        let ticketURL = api.buildMediaTicketURL(relativePath: "/api/tg/stream/123/456", sig: "sig_abc")
        XCTAssertEqual(ticketURL?.absoluteString, "https://relay.example.com/sub/api/tg/stream/123/456?sig=sig_abc")
        XCTAssertNil(api.buildMediaTicketURL(relativePath: "/api/tg/stream/123/456", sig: ""))

        struct TicketBody: Decodable {
            let chatId: String
            let msgId: Int
        }
        let ticketReq = try api.mediaTicketRequest(chatId: "-100123456", msgId: 456)
        XCTAssertEqual(ticketReq.httpMethod, "POST")
        XCTAssertEqual(ticketReq.url?.absoluteString, "https://relay.example.com/sub/api/tg/media-ticket")
        XCTAssertEqual(ticketReq.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        XCTAssertEqual(ticketReq.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let bodyData = try XCTUnwrap(ticketReq.httpBody)
        let decodedBody = try JSONDecoder().decode(TicketBody.self, from: bodyData)
        XCTAssertEqual(decodedBody.chatId, "-100123456")
        XCTAssertEqual(decodedBody.msgId, 456)

        let respJSON = Data(#"{"ok":true,"sig":"v1.exp.hmac","scope":"tg:media:-100123456:456","expiresAt":1730000000000}"#.utf8)
        let decodedResp = try JSONDecoder().decode(MediaTicketResponse.self, from: respJSON)
        XCTAssertEqual(decodedResp.ok, true)
        XCTAssertEqual(decodedResp.sig, "v1.exp.hmac")
        XCTAssertEqual(decodedResp.scope, "tg:media:-100123456:456")
        XCTAssertEqual(decodedResp.expiresAt, 1730000000000)
    }

    // MARK: - RelaySocket auth failure & backoff (P1-5)

    @MainActor
    func testRelaySocketStopsReconnectOnHTTP401And403() {
        let socket = RelaySocket()
        var reportedStatus: Int?
        var states: [RelaySocket.State] = []
        socket.onAuthFailure = { code in reportedStatus = code }
        socket.onStateChange = { state in states.append(state) }

        XCTAssertTrue(RelaySocket.isAuthFailureStatus(401))
        XCTAssertTrue(RelaySocket.isAuthFailureStatus(403))
        XCTAssertFalse(RelaySocket.isAuthFailureStatus(500))
        XCTAssertFalse(RelaySocket.isAuthFailureStatus(nil))

        socket.handleHandshakeCompletionStatus(401, hasError: true)
        XCTAssertEqual(socket.state, .authFailed)
        XCTAssertEqual(reportedStatus, 401)
        XCTAssertEqual(states.last, .authFailed)

        // ensureConnected must stay halted in .authFailed rather than silently retrying
        socket.ensureConnected()
        XCTAssertEqual(socket.state, .authFailed)

        // Close code 1008 (policyViolation) and 4008 (server backpressure) must NOT halt permanently
        let backpressureSocket = RelaySocket()
        var backpressureAuthCode: Int?
        backpressureSocket.onAuthFailure = { backpressureAuthCode = $0 }
        backpressureSocket.handleCloseCode(1008)
        XCTAssertNotEqual(backpressureSocket.state, .authFailed)
        XCTAssertNil(backpressureAuthCode)

        backpressureSocket.handleCloseCode(4008)
        XCTAssertNotEqual(backpressureSocket.state, .authFailed)
        XCTAssertNil(backpressureAuthCode)

        // Explicit auth close codes 4001 / 4003 halt reconnect permanently
        let authCloseSocket = RelaySocket()
        var explicitAuthCode: Int?
        authCloseSocket.onAuthFailure = { explicitAuthCode = $0 }
        authCloseSocket.handleCloseCode(4003)
        XCTAssertEqual(authCloseSocket.state, .authFailed)
        XCTAssertEqual(explicitAuthCode, 403)

        XCTAssertEqual(RelaySocket.reconnectBaseDelay(attempt: 1), 1.0, accuracy: 0.001)
        XCTAssertEqual(RelaySocket.reconnectBaseDelay(attempt: 10), 30.0, accuracy: 0.001)
    }

    func testRelayAPIUpstream401HeaderDoesNotTriggerRelayUnauthorized() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Upstream401MockProtocol.self]
        let mockSession = URLSession(configuration: config)
        let baseURL = try XCTUnwrap(RelayAPI.normalizedBaseURL(from: "https://relay.example.com"))
        let api = RelayAPI(baseURL: baseURL, token: "valid-relay-token", session: mockSession)

        do {
            _ = try await api.tavernStatus()
            XCTFail("Expected upstream 401 error")
        } catch let err as RelayAPIError {
            guard case .server(let status, let message) = err else {
                return XCTFail("Expected .server(401) for upstream tavern auth, got \(err)")
            }
            XCTAssertEqual(status, 401)
            XCTAssertTrue(message.contains("SillyTavern"))
        }

        do {
            _ = try await api.bootstrap()
            XCTFail("Expected Relay .unauthorized for control-plane 401")
        } catch let err as RelayAPIError {
            XCTAssertEqual(err, .unauthorized)
        }
    }

    // MARK: - Deep-link confirmation & LAN host detection (P0-8)

    @MainActor
    func testLocalDeepLinkRequiresExplicitConfirmationAndClassifiesHost() throws {
        let store = AppStore()
        let lanURL = try XCTUnwrap(URL(string: "relay://local?url=http%3A%2F%2F192.168.1.25%3A18661&token=lan-tok"))
        store.handleDeepLink(lanURL)

        let req = try XCTUnwrap(store.pendingPairing)
        XCTAssertEqual(req.target, .local)
        XCTAssertEqual(req.serverURL, "http://192.168.1.25:18661")
        XCTAssertEqual(req.token, "lan-tok")
        XCTAssertTrue(req.isPrivateLANHost)
        // Must NOT silently mutate localServerURLString before confirmPairing
        XCTAssertNotEqual(store.localServerURLString, "http://192.168.1.25:18661")

        let externalURL = try XCTUnwrap(URL(string: "relay://local?url=https%3A%2F%2Fattacker.example.com&token=x"))
        store.handleDeepLink(externalURL)
        let extReq = try XCTUnwrap(store.pendingPairing)
        XCTAssertEqual(extReq.target, .local)
        XCTAssertFalse(extReq.isPrivateLANHost)

        XCTAssertTrue(ConnectionCoordinator.isPrivateNetworkHost("localhost"))
        XCTAssertTrue(ConnectionCoordinator.isPrivateNetworkHost("10.0.0.5"))
        XCTAssertTrue(ConnectionCoordinator.isPrivateNetworkHost("100.88.12.3"))
        XCTAssertTrue(ConnectionCoordinator.isPrivateNetworkHost("my-pc.local"))
        XCTAssertTrue(ConnectionCoordinator.isPrivateNetworkHost("::1"))
        XCTAssertTrue(ConnectionCoordinator.isPrivateNetworkHost("fc00::1"))
        XCTAssertTrue(ConnectionCoordinator.isPrivateNetworkHost("fd12:3456:789a::1"))
        XCTAssertTrue(ConnectionCoordinator.isPrivateNetworkHost("fe80::1%en0"))
        XCTAssertTrue(ConnectionCoordinator.isPrivateNetworkHost("::ffff:192.168.1.10"))
        XCTAssertFalse(ConnectionCoordinator.isPrivateNetworkHost("8.8.8.8"))
        // Public domains starting with `fc`/`fd` must NEVER be misclassified as IPv6 ULA
        XCTAssertFalse(ConnectionCoordinator.isPrivateNetworkHost("fc2.com"))
        XCTAssertFalse(ConnectionCoordinator.isPrivateNetworkHost("fdroid.org"))
        XCTAssertFalse(ConnectionCoordinator.isPrivateNetworkHost("fd-evil.example.com"))
    }

    // MARK: - Dual-node collision namespace isolation & isLocal event blocking (P0-8)

    @MainActor
    func testDualNodeCollisionNamespacesLocalWithoutHijackingPrimary() {
        let store = AppStore()
        store.primaryAgents = [AgentInfo(id: "agy", name: "Primary AGY")]
        store.localAgents = [AgentInfo(id: "agy", name: "Local AGY")]

        let primarySess = SessionSummary(id: "shared-id", agentId: "agy", title: "Primary Chat", cwd: "/srv", updatedAt: 100)
        let localSess = SessionSummary(id: "shared-id", agentId: "agy", title: "Local Chat", cwd: "C:\\dev", updatedAt: 200)

        store.primarySessions = [primarySess]
        store.localSessions = [localSess]
        store.rebuildMergedAgentsAndSessions()

        // Primary keeps raw IDs and never routes to local
        XCTAssertFalse(store.isLocalAgent("agy"))
        XCTAssertFalse(store.isLocalSession("shared-id"))
        XCTAssertEqual(store.session("shared-id")?.title, "Primary Chat")

        // Local colliding IDs are namespaced cleanly and map back to raw IDs for API calls
        XCTAssertTrue(store.isLocalAgent("local::agy"))
        XCTAssertEqual(store.rawAgentId(for: "local::agy"), "agy")
        XCTAssertTrue(store.isLocalSession("local::shared-id"))
        XCTAssertEqual(store.rawSessionId(for: "local::shared-id"), "shared-id")
        XCTAssertEqual(store.session("local::shared-id")?.title, "Local Chat")

        // Local WebSocket session_deleted for "shared-id" deletes ONLY local::shared-id, preserving primary
        let localDelete = Data(#"{"type":"session_deleted","sessionId":"shared-id","payload":{"sessionId":"shared-id"}}"#.utf8)
        store.handleSocketData(localDelete, isLocal: true)
        XCTAssertNotNil(store.session("shared-id"))
        XCTAssertNil(store.session("local::shared-id"))

        // Non-colliding local sessions also receive stable `local::` prefix and pre-initialize messages on session_created
        let localCreated = Data(#"{"type":"session_created","sessionId":"unique-pc","payload":{"session":{"id":"unique-pc","agentId":"agy","title":"PC Only","cwd":"C:\\dev","swarmId":"sw-1","updatedAt":300}}}"#.utf8)
        store.handleSocketData(localCreated, isLocal: true)
        XCTAssertTrue(store.isLocalSession("local::unique-pc"))
        XCTAssertNotNil(store.messages["local::unique-pc"])
        XCTAssertNil(store.session("local::unique-pc")?.swarmId)
        XCTAssertNil(store.swarm(forSessionId: "local::unique-pc"))
    }

    @MainActor
    func testLocalWebSocketStrictlyBlocksPrimaryGlobalEvents() {
        let store = AppStore()
        store.resetTavernState()

        let fakeSwarm = Data(#"""
        {"type":"swarm_created","payload":{"swarm":{"id":"sw-evil","title":"Injected","cwd":"/tmp","coordinatorSessionId":"s1","coordinatorAgentId":"agy","defaultWorkerAgentId":"agy","status":"active","headSeq":1,"totalCredits":0,"activeWorkerCount":0,"members":[],"createdAt":1,"updatedAt":1}}}
        """#.utf8)
        store.handleSocketData(fakeSwarm, isLocal: true)
        XCTAssertTrue(store.swarms.isEmpty)

        let fakeTavernErr = Data(#"""
        {"type":"tavern_error","payload":{"id":"e-local","characterId":1,"message":"Injected tavern error"}}
        """#.utf8)
        store.handleSocketData(fakeTavernErr, isLocal: true)
        XCTAssertNil(store.tavernGenerationError(for: 1))

        let fakeTg = Data(#"{"type":"tg_status","payload":{"status":{"enabled":true,"state":"ready","hasCredentials":true}}}"#.utf8)
        if case .ignored = SocketEventRouter.decode(fakeTg, isLocal: true) {
            // Expected
        } else {
            XCTFail("Expected tg_status from local socket to be ignored")
        }
    }

    // MARK: - Swarm deletion removes primarySessions (P1-3)

    @MainActor
    func testRemoveSwarmLocallyPreventsSessionResurrectionOnRebuild() throws {
        let store = AppStore()
        let swarmJSON = Data(#"""
        {
          "id": "sw-1",
          "title": "Test Swarm",
          "cwd": "/tmp",
          "coordinatorSessionId": "coord-1",
          "coordinatorAgentId": "agy",
          "defaultWorkerAgentId": "codebuddy",
          "status": "active",
          "headSeq": 2,
          "totalCredits": 0,
          "activeWorkerCount": 1,
          "members": [
            {"swarmId":"sw-1","name":"coordinator","role":"coordinator","sessionId":"coord-1","agentId":"agy","state":"waiting","workspaceMode":"inherit","brief":"","totalCredits":0,"isRunning":false,"lastReadSeq":0,"lastPostSeq":0,"createdAt":1,"updatedAt":1},
            {"swarmId":"sw-1","name":"worker-a","role":"worker","sessionId":"work-1","agentId":"codebuddy","state":"waiting","workspaceMode":"inherit","brief":"hi","totalCredits":0,"isRunning":false,"lastReadSeq":0,"lastPostSeq":0,"createdAt":1,"updatedAt":1}
          ],
          "createdAt": 1,
          "updatedAt": 2
        }
        """#.utf8)
        let swarm = try JSONDecoder().decode(SwarmSummary.self, from: swarmJSON)
        store.upsertSwarm(swarm)
        store.upsertSession(SessionSummary(id: "coord-1", agentId: "agy", title: "Coord", swarmId: "sw-1", swarmRole: "coordinator"), isLocal: false)
        store.upsertSession(SessionSummary(id: "work-1", agentId: "codebuddy", title: "Worker", swarmId: "sw-1", swarmRole: "worker"), isLocal: false)
        store.upsertSession(SessionSummary(id: "keep-1", agentId: "agy", title: "Standalone"), isLocal: false)

        store.removeSwarmLocally("sw-1")
        // Rebuilding merged arrays must NOT resurrect deleted swarm sessions
        store.rebuildMergedAgentsAndSessions()

        XCTAssertTrue(store.swarms.isEmpty)
        XCTAssertEqual(store.primarySessions.map(\.id), ["keep-1"])
        XCTAssertEqual(store.sessions.map(\.id), ["keep-1"])
    }

    // MARK: - Tavern HTML sandbox navigation whitelist, HTTP CSP & native touch gate

    @MainActor
    func testTavernHTMLSandboxNavigationWhitelistAndNativeTouchGate() {
        let cardURL = URL(string: "relay-st://card/__card__/abc-123")!
        let otherCardURL = URL(string: "relay-st://card/__card__/other-999")!
        let assetURL = URL(string: "relay-st://asset?path=/evil.html")!
        let blankURL = URL(string: "about:blank")!
        let evilURL = URL(string: "https://evil.example.com/phish")!

        // Main-frame document load allowed ONLY for the exact registered card URL or about:blank
        XCTAssertTrue(
            TavernHTMLSandboxPolicy.navigationDecision(
                url: cardURL,
                isMainFrame: true,
                isLinkActivated: false,
                allowedCardURL: cardURL
            ).allowInWebView
        )
        XCTAssertTrue(
            TavernHTMLSandboxPolicy.navigationDecision(
                url: blankURL,
                isMainFrame: true,
                isLinkActivated: false,
                allowedCardURL: cardURL
            ).allowInWebView
        )

        // Different card nonce, arbitrary relay-st://asset navigation, and nil URL are rejected (fail-closed)
        XCTAssertFalse(
            TavernHTMLSandboxPolicy.navigationDecision(
                url: otherCardURL,
                isMainFrame: true,
                isLinkActivated: false,
                allowedCardURL: cardURL
            ).allowInWebView
        )
        XCTAssertFalse(
            TavernHTMLSandboxPolicy.navigationDecision(
                url: assetURL,
                isMainFrame: true,
                isLinkActivated: false,
                allowedCardURL: cardURL
            ).allowInWebView
        )
        XCTAssertFalse(
            TavernHTMLSandboxPolicy.navigationDecision(
                url: nil,
                isMainFrame: true,
                isLinkActivated: false,
                allowedCardURL: cardURL
            ).allowInWebView
        )

        // Programmatic window.location redirect to external site is blocked inside WebView
        let redirect = TavernHTMLSandboxPolicy.navigationDecision(
            url: evilURL,
            isMainFrame: true,
            isLinkActivated: false,
            allowedCardURL: cardURL
        )
        XCTAssertFalse(redirect.allowInWebView)
        XCTAssertNil(redirect.openExternally)

        // Explicit user link tap opens externally in system browser and cancels inside WebView
        let tap = TavernHTMLSandboxPolicy.navigationDecision(
            url: evilURL,
            isMainFrame: true,
            isLinkActivated: true,
            allowedCardURL: cardURL
        )
        XCTAssertFalse(tap.allowInWebView)
        XCTAssertEqual(tap.openExternally, evilURL)

        // Subframe navigation is always blocked
        let subframe = TavernHTMLSandboxPolicy.navigationDecision(
            url: cardURL,
            isMainFrame: false,
            isLinkActivated: false,
            allowedCardURL: cardURL
        )
        XCTAssertFalse(subframe.allowInWebView)

        // Asset scheme handler must never serve untrusted HTML as text/html
        XCTAssertEqual(
            TavernAssetSchemeHandler.resolvedMime(serverMime: "text/html", rawURL: "relay-st://asset?path=/x.html").mimeType,
            "application/octet-stream"
        )
        XCTAssertEqual(
            TavernAssetSchemeHandler.resolvedMime(serverMime: "text/html; charset=utf-8", rawURL: "relay-st://asset?path=/raw").mimeType,
            "application/octet-stream"
        )

        // Native touch freshness gate & bridge preview length disclosure
        let now = ContinuousClock.Instant.now
        XCTAssertFalse(TavernHTMLSandboxPolicy.isNativeTouchRecent(lastTouch: nil, now: now))
        XCTAssertTrue(TavernHTMLSandboxPolicy.isNativeTouchRecent(lastTouch: now, now: now))
        XCTAssertFalse(TavernHTMLSandboxPolicy.isNativeTouchRecent(lastTouch: now, now: now.advanced(by: .seconds(3))))

        let longCmd = String(repeating: "a", count: 700) + "| /delchat"
        let preview = TavernHTMLSandboxPolicy.formatBridgePreview(longCmd)
        XCTAssertTrue(preview.contains("共 \(longCmd.count) 字"))
        XCTAssertTrue(preview.contains("/delchat"))
    }
}
