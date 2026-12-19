import Foundation

enum RelayAPIError: LocalizedError, Equatable, Sendable {
    case invalidURL
    case unauthorized
    case server(status: Int, message: String)
    case decoding(String)
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "服务端地址无效"
        case .unauthorized:
            return "令牌无效或已过期（401）"
        case .server(let status, let message):
            return message.isEmpty ? "服务端错误（\(status)）" : message
        case .decoding(let detail):
            return "无法解析服务端响应：\(detail)"
        case .transport(let detail):
            return detail
        }
    }
}

/// Short-lived scoped HMAC media ticket returned by `POST /api/tg/media-ticket`
/// for streaming/download URLs without embedding long-lived tokens.
struct MediaTicketResponse: Decodable, Sendable, Equatable {
    var ok: Bool?
    var sig: String
    var scope: String?
    var expiresAt: Double?
}

/// Stateless REST client for the Relay control plane. Every `/api/*` call carries `Authorization: Bearer`.
struct RelayAPI: Sendable {
    static let defaultMaxAssetBytes: Int = 32 * 1024 * 1024

    /// Authenticated control-plane session with disk/memory `URLCache` and shared cookies disabled
    /// so private API responses and auth headers never leak into `URLCache.shared`.
    static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()

    /// Isolated ephemeral session for external non-Relay assets (no cookies, no `URLCache`, no Bearer auth).
    private static let externalAssetSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()

    let baseURL: URL
    let token: String
    let session: URLSession

    init(baseURL: URL, token: String, session: URLSession = RelayAPI.defaultSession) {
        self.baseURL = baseURL
        self.token = token
        self.session = session
    }

    /// Stable per-server cache namespace prefix derived from `baseURL`.
    var cacheScopeKey: String {
        String(SharedHistoryFingerprint.sha256Hex(baseURL.absoluteString.lowercased()).prefix(16))
    }

    static func normalizedBaseURL(from raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.lowercased().hasPrefix("http://") && !text.lowercased().hasPrefix("https://") {
            text = "https://" + text
        }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text), url.host != nil else { return nil }
        return url
    }

    /// Percent-encodes a single URL path segment using the RFC 3986 unreserved character set
    /// (`A-Za-z0-9-._~`) so `/`, `?`, `#`, `=`, `&`, `%`, and spaces cannot break routing.
    static func encodePathSegment(_ raw: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }

    /// Sanitizes a multipart filename against CRLF header injection and quotes.
    static func sanitizeMultipartFilename(_ raw: String) -> String {
        let stripped = raw
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? "file" : stripped
    }

    /// Sanitizes a multipart Content-Type value against CRLF injection and malformed tokens.
    static func sanitizeMultipartMimeType(_ raw: String) -> String {
        guard !raw.contains("\r"), !raw.contains("\n"), !raw.contains("\0") else {
            return "application/octet-stream"
        }
        let stripped = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/.+-_;= "))
        guard !stripped.isEmpty,
              stripped.contains("/"),
              stripped.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return "application/octet-stream"
        }
        return stripped
    }

    // MARK: Request plumbing

    private static var decoder: JSONDecoder { JSONDecoder() }

    /// Safely joins `path` and optional `queryItems` onto `baseURL` without percent-encoding `?` into `%3F`.
    func url(_ path: String, queryItems: [URLQueryItem]? = nil) -> URL {
        // Split any legacy inline query defensively if a caller still passes `path?k=v`.
        let pathPart: String
        let inlineQuery: String?
        if let qIdx = path.firstIndex(of: "?") {
            pathPart = String(path[..<qIdx])
            inlineQuery = String(path[path.index(after: qIdx)...])
        } else {
            pathPart = path
            inlineQuery = nil
        }

        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            let trimmed = pathPart.hasPrefix("/") ? String(pathPart.dropFirst()) : pathPart
            return baseURL.appendingPathComponent(trimmed)
        }

        let basePath = comps.percentEncodedPath.hasSuffix("/")
            ? String(comps.percentEncodedPath.dropLast())
            : comps.percentEncodedPath
        let relPath = pathPart.hasPrefix("/") ? pathPart : "/" + pathPart
        comps.percentEncodedPath = basePath + relPath

        var mergedItems: [URLQueryItem] = []
        if let inlineQuery, !inlineQuery.isEmpty {
            var qComps = URLComponents()
            qComps.percentEncodedQuery = inlineQuery
            if let existing = qComps.queryItems {
                mergedItems.append(contentsOf: existing)
            }
        }
        if let queryItems, !queryItems.isEmpty {
            mergedItems.append(contentsOf: queryItems)
        }
        if !mergedItems.isEmpty {
            comps.queryItems = mergedItems
        }

        return comps.url ?? baseURL
    }

    func authorizedRequest(
        _ path: String,
        method: String = "GET",
        queryItems: [URLQueryItem]? = nil
    ) -> URLRequest {
        var request = URLRequest(url: url(path, queryItems: queryItems))
        request.httpMethod = method
        request.timeoutInterval = 60
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    /// Streams response bytes incrementally while enforcing `maxBytes` before RAM spikes can trigger OOM.
    static func readBytesWithLimit(
        for request: URLRequest,
        using session: URLSession,
        maxBytes: Int
    ) async throws -> (data: Data, http: HTTPURLResponse) {
        let asyncBytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (asyncBytes, response) = try await session.bytes(for: request)
        } catch let error as URLError {
            throw RelayAPIError.transport(Self.describe(error))
        } catch {
            throw RelayAPIError.transport(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw RelayAPIError.transport("无效的响应")
        }

        let isSuccess = (200..<300).contains(http.statusCode)
        let effectiveLimit = isSuccess ? maxBytes : 256 * 1024
        if isSuccess, maxBytes > 0, http.expectedContentLength > Int64(maxBytes) {
            throw RelayAPIError.transport("响应数据超过大小限制（\(max(1, maxBytes / (1024 * 1024))) MB）")
        }

        var data = Data()
        if http.expectedContentLength > 0 {
            let cap = effectiveLimit > 0 ? Int64(effectiveLimit) : Int64(2 * 1024 * 1024)
            data.reserveCapacity(Int(min(http.expectedContentLength, min(cap, Int64(2 * 1024 * 1024)))))
        }

        var chunk: [UInt8] = []
        chunk.reserveCapacity(16_384)
        do {
            for try await byte in asyncBytes {
                chunk.append(byte)
                if chunk.count >= 16_384 {
                    if effectiveLimit > 0, data.count + chunk.count > effectiveLimit {
                        if isSuccess {
                            throw RelayAPIError.transport("响应数据超过大小限制（\(max(1, maxBytes / (1024 * 1024))) MB）")
                        }
                        break
                    }
                    data.append(contentsOf: chunk)
                    chunk.removeAll(keepingCapacity: true)
                }
            }
        } catch let apiError as RelayAPIError {
            throw apiError
        } catch let error as URLError {
            throw RelayAPIError.transport(Self.describe(error))
        } catch {
            throw RelayAPIError.transport(error.localizedDescription)
        }

        if !chunk.isEmpty {
            if effectiveLimit > 0, data.count + chunk.count > effectiveLimit {
                if isSuccess {
                    throw RelayAPIError.transport("响应数据超过大小限制（\(max(1, maxBytes / (1024 * 1024))) MB）")
                }
            } else {
                data.append(contentsOf: chunk)
            }
        }

        return (data, http)
    }

    private func sendRaw(
        _ request: URLRequest,
        using customSession: URLSession? = nil,
        maxBytes: Int = RelayAPI.defaultMaxAssetBytes,
        fallbackErrorMessage: String? = nil
    ) async throws -> (data: Data, http: HTTPURLResponse) {
        let (data, http) = try await Self.readBytesWithLimit(
            for: request,
            using: customSession ?? session,
            maxBytes: maxBytes
        )
        if http.statusCode == 401 {
            let upstreamMarker = http.value(forHTTPHeaderField: "x-relay-upstream-error")?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if upstreamMarker.isEmpty {
                throw RelayAPIError.unauthorized
            }
            let body = try? Self.decoder.decode(ServerErrorBody.self, from: data)
            let message = body?.message
                ?? body?.error
                ?? fallbackErrorMessage
                ?? "上游服务需要登录（401）"
            throw RelayAPIError.server(status: 401, message: message)
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = try? Self.decoder.decode(ServerErrorBody.self, from: data)
            let message = body?.message
                ?? body?.error
                ?? fallbackErrorMessage
                ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw RelayAPIError.server(status: http.statusCode, message: message)
        }
        return (data, http)
    }

    private func send<T: Decodable & Sendable>(_ request: URLRequest, as type: T.Type) async throws -> T {
        let (data, _) = try await sendRaw(request, maxBytes: Self.defaultMaxAssetBytes)
        do {
            return try Self.decoder.decode(T.self, from: data)
        } catch {
            throw RelayAPIError.decoding(String(describing: error).prefix(240).description)
        }
    }

    private func json<T: Decodable & Sendable>(
        _ path: String,
        method: String = "GET",
        queryItems: [URLQueryItem]? = nil,
        body: [String: Any]? = nil,
        as type: T.Type
    ) async throws -> T {
        var request = authorizedRequest(path, method: method, queryItems: queryItems)
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return try await send(request, as: type)
    }

    static func describe(_ error: URLError) -> String {
        switch error.code {
        case .notConnectedToInternet: return "网络不可用"
        case .timedOut: return "连接超时"
        case .cannotFindHost, .dnsLookupFailed: return "找不到服务器"
        case .cannotConnectToHost: return "无法连接到服务器"
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate:
            return "TLS 安全连接失败"
        case .cancelled: return "请求已取消"
        default: return error.localizedDescription
        }
    }

    // MARK: Endpoints

    func health() async throws -> HealthResponse {
        var request = URLRequest(url: url("/healthz"))
        request.timeoutInterval = 12
        return try await send(request, as: HealthResponse.self)
    }

    func bootstrap(timeout: TimeInterval? = nil) async throws -> BootstrapResponse {
        var request = authorizedRequest("/api/bootstrap")
        if let timeout { request.timeoutInterval = timeout }
        return try await send(request, as: BootstrapResponse.self)
    }

    func workspaces() async throws -> [String] {
        try await json("/api/workspaces", as: WorkspacesResponse.self).workspaces
    }

    func createSession(agentId: String, cwd: String? = nil, title: String? = nil) async throws -> SessionSummary {
        var body: [String: Any] = ["agentId": agentId]
        if let cwd, !cwd.isEmpty { body["cwd"] = cwd }
        if let title, !title.isEmpty { body["title"] = title }
        var request = authorizedRequest("/api/sessions", method: "POST")
        request.timeoutInterval = 120
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await send(request, as: SessionEnvelope.self).session
    }

    func session(id: String) async throws -> SessionDetailResponse {
        let encoded = Self.encodePathSegment(id)
        return try await json("/api/sessions/\(encoded)", as: SessionDetailResponse.self)
    }

    func renameSession(id: String, title: String) async throws -> SessionSummary {
        let encoded = Self.encodePathSegment(id)
        return try await json("/api/sessions/\(encoded)", method: "PATCH", body: ["title": title], as: SessionEnvelope.self).session
    }

    func setSessionPinned(id: String, pinned: Bool) async throws -> SessionSummary {
        let encoded = Self.encodePathSegment(id)
        return try await json("/api/sessions/\(encoded)", method: "PATCH", body: ["pinned": pinned], as: SessionEnvelope.self).session
    }

    func deleteSession(id: String) async throws {
        let encoded = Self.encodePathSegment(id)
        _ = try await json("/api/sessions/\(encoded)", method: "DELETE", as: OkResponse.self)
    }

    func setConfig(sessionId: String, kind: ConfigKind, configId: String?, value: ConfigValue) async throws -> SessionSummary {
        var body: [String: Any] = ["kind": kind.rawValue]
        if let configId { body["configId"] = configId }
        switch value {
        case .string(let s): body["value"] = s
        case .bool(let b): body["value"] = b
        }
        let encoded = Self.encodePathSegment(sessionId)
        var request = authorizedRequest("/api/sessions/\(encoded)/config", method: "POST")
        request.timeoutInterval = 90
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await send(request, as: SessionEnvelope.self).session
    }

    func prompt(sessionId: String, text: String, attachmentIds: [String]) async throws -> PromptResponse {
        var body: [String: Any] = ["text": text]
        if !attachmentIds.isEmpty { body["attachmentIds"] = attachmentIds }
        let encoded = Self.encodePathSegment(sessionId)
        return try await json("/api/sessions/\(encoded)/prompt", method: "POST", body: body, as: PromptResponse.self)
    }

    func cancel(sessionId: String) async throws -> Bool {
        let encoded = Self.encodePathSegment(sessionId)
        var request = authorizedRequest("/api/sessions/\(encoded)/cancel", method: "POST")
        request.httpBody = Data("{}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await send(request, as: CancelResponse.self).cancelled
    }

    func upload(data: Data, filename: String, mimeType: String) async throws -> Attachment {
        let boundary = "RelayBoundary-\(UUID().uuidString)"
        var request = authorizedRequest("/api/uploads", method: "POST")
        request.timeoutInterval = 180
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let safeName = Self.sanitizeMultipartFilename(filename)
        let safeMime = Self.sanitizeMultipartMimeType(mimeType)
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(safeName)\"\r\n".utf8))
        body.append(Data("Content-Type: \(safeMime)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        request.httpBody = body

        return try await send(request, as: Attachment.self)
    }

    func uploadData(id: String) async throws -> Data {
        let encoded = Self.encodePathSegment(id)
        var request = authorizedRequest("/api/uploads/\(encoded)")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        let (data, _) = try await sendRaw(
            request,
            maxBytes: Self.defaultMaxAssetBytes,
            fallbackErrorMessage: "附件加载失败"
        )
        return data
    }

    func settings() async throws -> ServerSettings {
        try await json("/api/settings", as: ServerSettings.self)
    }

    /// `GET /api/quotas[?refresh=1]` — Antigravity model limits + CodeBuddy credit consumption.
    func fetchQuotas(refresh: Bool = false) async throws -> QuotaOverview {
        let items = refresh ? [URLQueryItem(name: "refresh", value: "1")] : nil
        var request = authorizedRequest("/api/quotas", queryItems: items)
        request.timeoutInterval = 45
        return try await send(request, as: QuotaOverview.self)
    }

    func updateSettings(barkUrl: String, testBark: Bool) async throws -> ServerSettings {
        try await json(
            "/api/settings",
            method: "PUT",
            body: ["barkUrl": barkUrl, "testBark": testBark],
            as: ServerSettings.self
        )
    }

    // MARK: Short-lived media ticket support (aligned with POST /api/tg/media-ticket)

    /// Builds a `POST /api/tg/media-ticket` request for a specific `(chatId, msgId)` media resource.
    func mediaTicketRequest(
        chatId: String,
        msgId: Int,
        endpoint: String = "/api/tg/media-ticket"
    ) throws -> URLRequest {
        var request = authorizedRequest(endpoint, method: "POST")
        request.timeoutInterval = 15
        let body: [String: Any] = [
            "chatId": chatId,
            "msgId": msgId,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    /// Requests a short-lived signed media ticket (`?sig=`) so AVPlayer / download streams avoid embedding long-lived Bearer tokens in URLs.
    func requestMediaTicket(
        chatId: String,
        msgId: Int,
        endpoint: String = "/api/tg/media-ticket"
    ) async throws -> MediaTicketResponse {
        let request = try mediaTicketRequest(chatId: chatId, msgId: msgId, endpoint: endpoint)
        return try await send(request, as: MediaTicketResponse.self)
    }

    /// Builds a media URL authenticated with a short-lived `sig` query parameter.
    func buildMediaTicketURL(relativePath: String, sig: String) -> URL? {
        guard !relativePath.isEmpty, !sig.isEmpty else { return nil }
        return url(relativePath, queryItems: [URLQueryItem(name: "sig", value: sig)])
    }

    // MARK: Swarm endpoints

    func agentModels(agentId: String) async throws -> AgentModelsResponse {
        let encoded = Self.encodePathSegment(agentId)
        var request = authorizedRequest("/api/agents/\(encoded)/models")
        request.timeoutInterval = 45
        return try await send(request, as: AgentModelsResponse.self)
    }

    func swarms() async throws -> [SwarmSummary] {
        try await json("/api/swarms", as: SwarmListResponse.self).swarms
    }

    func createSwarm(
        title: String? = nil,
        cwd: String? = nil,
        coordinatorAgentId: String? = nil,
        coordinatorModelId: String? = nil,
        defaultWorkerAgentId: String? = nil,
        defaultWorkerModelId: String? = nil
    ) async throws -> CreateSwarmResponse {
        var body: [String: Any] = [:]
        if let title, !title.isEmpty { body["title"] = title }
        if let cwd, !cwd.isEmpty { body["cwd"] = cwd }
        if let coordinatorAgentId, !coordinatorAgentId.isEmpty { body["coordinatorAgentId"] = coordinatorAgentId }
        if let coordinatorModelId, !coordinatorModelId.isEmpty { body["coordinatorModelId"] = coordinatorModelId }
        if let defaultWorkerAgentId, !defaultWorkerAgentId.isEmpty { body["defaultWorkerAgentId"] = defaultWorkerAgentId }
        if let defaultWorkerModelId, !defaultWorkerModelId.isEmpty { body["defaultWorkerModelId"] = defaultWorkerModelId }
        var request = authorizedRequest("/api/swarms", method: "POST")
        request.timeoutInterval = 120
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await send(request, as: CreateSwarmResponse.self)
    }

    func swarmDetail(id: String) async throws -> SwarmDetailResponse {
        let encoded = Self.encodePathSegment(id)
        return try await json("/api/swarms/\(encoded)", as: SwarmDetailResponse.self)
    }

    func addSwarmWorker(
        swarmId: String,
        name: String,
        brief: String,
        agentId: String? = nil,
        modelId: String? = nil,
        workspace: String = "inherit"
    ) async throws -> SwarmWorkerCreatedResponse {
        var body: [String: Any] = [
            "name": name,
            "brief": brief,
            "workspace": workspace,
        ]
        if let agentId, !agentId.isEmpty { body["agentId"] = agentId }
        if let modelId, !modelId.isEmpty { body["modelId"] = modelId }
        let encodedSwarm = Self.encodePathSegment(swarmId)
        var request = authorizedRequest("/api/swarms/\(encodedSwarm)/workers", method: "POST")
        request.timeoutInterval = 120
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await send(request, as: SwarmWorkerCreatedResponse.self)
    }

    func postSwarmBoard(swarmId: String, text: String) async throws -> SwarmBoardPostResponse {
        let encodedSwarm = Self.encodePathSegment(swarmId)
        return try await json(
            "/api/swarms/\(encodedSwarm)/board",
            method: "POST",
            body: ["text": text],
            as: SwarmBoardPostResponse.self
        )
    }

    func killSwarmWorkerRequest(swarmId: String, name: String, removeWorktree: Bool = true) throws -> URLRequest {
        let encodedSwarm = Self.encodePathSegment(swarmId)
        let encodedName = Self.encodePathSegment(name)
        var request = authorizedRequest("/api/swarms/\(encodedSwarm)/workers/\(encodedName)/kill", method: "POST")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["removeWorktree": removeWorktree])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    func killSwarmWorker(swarmId: String, name: String, removeWorktree: Bool = true) async throws -> SwarmSummary {
        let request = try killSwarmWorkerRequest(swarmId: swarmId, name: name, removeWorktree: removeWorktree)
        return try await send(request, as: SwarmEnvelopeResponse.self).swarm
    }

    func deleteSwarm(id: String) async throws {
        let encoded = Self.encodePathSegment(id)
        _ = try await json("/api/swarms/\(encoded)", method: "DELETE", as: OkResponse.self)
    }

    // MARK: Tavern (SillyTavern Bridge) endpoints

    func tavernStatus() async throws -> TavernStatusResponse {
        var request = authorizedRequest("/api/tavern/status")
        request.timeoutInterval = 30
        return try await send(request, as: TavernStatusResponse.self)
    }

    func tavernLogin(handle: String, password: String) async throws -> TavernStatusResponse {
        var request = authorizedRequest("/api/tavern/login", method: "POST")
        request.timeoutInterval = 60
        request.httpBody = try JSONSerialization.data(withJSONObject: ["handle": handle, "password": password])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await send(request, as: TavernStatusResponse.self)
    }

    func tavernReload() async throws -> TavernReloadResponse {
        var request = authorizedRequest("/api/tavern/reload", method: "POST")
        request.timeoutInterval = 90
        request.httpBody = Data("{}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await send(request, as: TavernReloadResponse.self)
    }

    func tavernCharacters() async throws -> TavernCharactersResponse {
        var request = authorizedRequest("/api/tavern/characters")
        request.timeoutInterval = 60
        return try await send(request, as: TavernCharactersResponse.self)
    }

    func tavernCharacterChats(characterId: Int) async throws -> TavernChatsResponse {
        var request = authorizedRequest("/api/tavern/characters/\(characterId)/chats")
        request.timeoutInterval = 60
        return try await send(request, as: TavernChatsResponse.self)
    }

    func tavernSelect(
        characterId: Int,
        chatFile: String? = nil,
        createNew: Bool = false,
        knownChatFile: String? = nil,
        knownHashes: [String: String]? = nil
    ) async throws -> TavernStateResponse {
        var body: [String: Any] = ["characterId": characterId]
        if let chatFile, !chatFile.isEmpty { body["chatFile"] = chatFile }
        if createNew { body["createNew"] = true }
        if let knownChatFile, !knownChatFile.isEmpty { body["knownChatFile"] = knownChatFile }
        if let knownHashes, !knownHashes.isEmpty { body["knownHashes"] = knownHashes }
        var request = authorizedRequest("/api/tavern/select", method: "POST")
        request.timeoutInterval = 90
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await send(request, as: TavernStateResponse.self)
    }

    func tavernCurrent(characterId: Int? = nil, limit: Int? = nil, before: Int? = nil) async throws -> TavernStateResponse {
        var queryItems: [URLQueryItem] = []
        if let characterId { queryItems.append(URLQueryItem(name: "characterId", value: String(characterId))) }
        if let limit { queryItems.append(URLQueryItem(name: "limit", value: String(limit))) }
        if let before { queryItems.append(URLQueryItem(name: "before", value: String(before))) }
        let request = authorizedRequest("/api/tavern/current", queryItems: queryItems.isEmpty ? nil : queryItems)
        return try await send(request, as: TavernStateResponse.self)
    }

    func tavernSend(text: String, characterId: Int? = nil) async throws -> TavernActionStateResponse {
        var body: [String: Any] = ["text": text]
        if let characterId { body["characterId"] = characterId }
        var request = authorizedRequest("/api/tavern/send", method: "POST")
        request.timeoutInterval = 60
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await send(request, as: TavernActionStateResponse.self)
    }

    func tavernStop(characterId: Int? = nil) async throws -> TavernStopResponse {
        var body: [String: Any] = [:]
        if let characterId { body["characterId"] = characterId }
        var request = authorizedRequest("/api/tavern/stop", method: "POST")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await send(request, as: TavernStopResponse.self)
    }

    func tavernRegenerate(characterId: Int? = nil) async throws -> OkResponse {
        var body: [String: Any] = [:]
        if let characterId { body["characterId"] = characterId }
        var request = authorizedRequest("/api/tavern/regenerate", method: "POST")
        request.timeoutInterval = 60
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await send(request, as: OkResponse.self)
    }

    func tavernContinue(characterId: Int? = nil) async throws -> OkResponse {
        var body: [String: Any] = [:]
        if let characterId { body["characterId"] = characterId }
        var request = authorizedRequest("/api/tavern/continue", method: "POST")
        request.timeoutInterval = 60
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await send(request, as: OkResponse.self)
    }

    func tavernClearError(characterId: Int? = nil) async throws -> TavernStatusResponse {
        var body: [String: Any] = [:]
        if let characterId { body["characterId"] = characterId }
        var request = authorizedRequest("/api/tavern/clear-error", method: "POST")
        request.timeoutInterval = 30
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await send(request, as: TavernStatusResponse.self)
    }

    func tavernSwipe(mesId: Int, direction: TavernSwipeDirection, characterId: Int? = nil) async throws -> TavernMessageMutationResponse {
        var body: [String: Any] = [
            "mesId": mesId,
            "direction": direction.rawValue,
        ]
        if let characterId { body["characterId"] = characterId }
        var request = authorizedRequest("/api/tavern/swipe", method: "POST")
        request.timeoutInterval = 60
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await send(request, as: TavernMessageMutationResponse.self)
    }

    func tavernEditMessage(mesId: Int, text: String, characterId: Int? = nil) async throws -> TavernMessageMutationResponse {
        var body: [String: Any] = ["text": text]
        if let characterId { body["characterId"] = characterId }
        return try await json(
            "/api/tavern/messages/\(mesId)",
            method: "PATCH",
            body: body,
            as: TavernMessageMutationResponse.self
        )
    }

    func tavernDeleteMessageRequest(mesId: Int, characterId: Int? = nil) -> URLRequest {
        let items = characterId.map { [URLQueryItem(name: "characterId", value: String($0))] }
        return authorizedRequest("/api/tavern/messages/\(mesId)", method: "DELETE", queryItems: items)
    }

    func tavernDeleteMessage(mesId: Int, characterId: Int? = nil) async throws -> TavernActionStateResponse {
        let request = tavernDeleteMessageRequest(mesId: mesId, characterId: characterId)
        return try await send(request, as: TavernActionStateResponse.self)
    }

    func tavernSlash(command: String, characterId: Int? = nil) async throws -> TavernSlashResponse {
        var body: [String: Any] = ["command": command]
        if let characterId { body["characterId"] = characterId }
        var request = authorizedRequest("/api/tavern/slash", method: "POST")
        request.timeoutInterval = 60
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await send(request, as: TavernSlashResponse.self)
    }

    /// Fetches a SillyTavern asset via `/api/tavern/asset?path=...` (Bearer auth) or external HTTP(S) URL (no Bearer).
    /// Enforces a response byte cap (`maxBytes`) to protect against OOM from oversized external resources.
    func tavernAssetData(
        pathOrRelativeUrl raw: String,
        maxBytes: Int = RelayAPI.defaultMaxAssetBytes
    ) async throws -> (data: Data, mimeType: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RelayAPIError.invalidURL }

        if trimmed.lowercased().hasPrefix("data:") {
            guard trimmed.utf8.count <= maxBytes * 2 else {
                throw RelayAPIError.transport("内嵌资源超过大小限制")
            }
            guard let comma = trimmed.firstIndex(of: ",") else { throw RelayAPIError.invalidURL }
            let meta = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 5)..<comma])
            let payloadPart = String(trimmed[trimmed.index(after: comma)...])
            let mime = meta.split(separator: ";").first.map(String.init)
            let data: Data
            if meta.lowercased().contains(";base64") {
                guard let decoded = Data(base64Encoded: payloadPart, options: [.ignoreUnknownCharacters]) else {
                    throw RelayAPIError.invalidURL
                }
                data = decoded
            } else {
                data = Data((payloadPart.removingPercentEncoding ?? payloadPart).utf8)
            }
            guard data.count <= maxBytes else {
                throw RelayAPIError.transport("内嵌资源超过大小限制")
            }
            return (data, mime?.isEmpty == false ? mime : nil)
        }

        if trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") {
            guard let externalURL = URL(string: trimmed),
                  let host = externalURL.host,
                  !ConnectionCoordinator.isPrivateNetworkHost(host) else {
                throw RelayAPIError.invalidURL
            }
            var req = URLRequest(url: externalURL)
            req.timeoutInterval = 30
            req.cachePolicy = .reloadIgnoringLocalCacheData
            // Never attach Relay Bearer token or shared cookies/URLCache to external hosts.
            let (data, http) = try await sendRaw(
                req,
                using: Self.externalAssetSession,
                maxBytes: maxBytes,
                fallbackErrorMessage: "图片加载失败"
            )
            return (data, http.value(forHTTPHeaderField: "Content-Type"))
        }

        let extractedPath: String
        if trimmed.lowercased().hasPrefix("relay-st://") {
            guard let comps = URLComponents(string: trimmed) else {
                throw RelayAPIError.invalidURL
            }
            if let pathVal = comps.queryItems?.first(where: { $0.name == "path" })?.value, !pathVal.isEmpty {
                extractedPath = pathVal
            } else if !comps.path.isEmpty && comps.path != "/" {
                if let q = comps.percentEncodedQuery, !q.isEmpty {
                    extractedPath = "\(comps.path)?\(q)"
                } else {
                    extractedPath = comps.path
                }
            } else {
                throw RelayAPIError.invalidURL
            }
        } else if trimmed.hasPrefix("/api/tavern/asset") {
            guard let comps = URLComponents(string: trimmed),
                  let pathVal = comps.queryItems?.first(where: { $0.name == "path" })?.value,
                  !pathVal.isEmpty else {
                throw RelayAPIError.invalidURL
            }
            extractedPath = pathVal
        } else {
            extractedPath = trimmed.hasPrefix("/") ? trimmed : "/" + trimmed
        }

        var request = authorizedRequest(
            "/api/tavern/asset",
            queryItems: [URLQueryItem(name: "path", value: extractedPath)]
        )
        request.timeoutInterval = 30
        request.setValue("*/*", forHTTPHeaderField: "Accept")

        let (data, http) = try await sendRaw(
            request,
            maxBytes: maxBytes,
            fallbackErrorMessage: "酒馆资源加载失败"
        )
        return (data, http.value(forHTTPHeaderField: "Content-Type"))
    }

    /// `ws(s)://host/ws` request with Bearer auth header for `URLSessionWebSocketTask`.
    func webSocketRequest() -> URLRequest? {
        guard var components = URLComponents(url: url("/ws"), resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = (components.scheme?.lowercased() == "https") ? "wss" : "ws"
        guard let wsURL = components.url else { return nil }
        var request = URLRequest(url: wsURL)
        request.timeoutInterval = 30
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    // MARK: WaveShelf (鸣潮) History Sync endpoints

    func fetchWuwaSync(gameRoleId: String? = nil) async throws -> WuwaSyncPayload {
        let items = (gameRoleId?.isEmpty == false)
            ? [URLQueryItem(name: "gameRoleId", value: gameRoleId!)]
            : nil
        var request = authorizedRequest("/api/wuwa/sync", queryItems: items)
        request.timeoutInterval = 45
        return try await send(request, as: WuwaSyncPayload.self)
    }

    func pushWuwaSync(
        pulls: [WuwaPullRecord]? = nil,
        histories: [WuwaResonatorHistoryEntry]? = nil
    ) async throws -> WuwaSyncPushResponse {
        var request = authorizedRequest("/api/wuwa/sync", method: "POST")
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            WuwaSyncPushRequest(pulls: pulls, histories: histories)
        )
        return try await send(request, as: WuwaSyncPushResponse.self)
    }

    // MARK: Zenless Zone Zero (绝区零) History Sync endpoints

    func fetchZzzSync(gameRoleId: String? = nil) async throws -> ZzzSyncPayload {
        let items = (gameRoleId?.isEmpty == false)
            ? [URLQueryItem(name: "gameRoleId", value: gameRoleId!)]
            : nil
        var request = authorizedRequest("/api/zzz/sync", queryItems: items)
        request.timeoutInterval = 45
        return try await send(request, as: ZzzSyncPayload.self)
    }

    func pushZzzSync(histories: [ZzzAgentHistoryEntry]) async throws -> ZzzSyncPushResponse {
        var request = authorizedRequest("/api/zzz/sync", method: "POST")
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(ZzzSyncPushRequest(histories: histories))
        return try await send(request, as: ZzzSyncPushResponse.self)
    }

    // MARK: Silver Palace (白银之城) Sync & Local Log Scanner endpoints

    func fetchSilverSync(roleId: String? = nil) async throws -> SilverSyncPayload {
        let items = (roleId?.isEmpty == false)
            ? [URLQueryItem(name: "roleId", value: roleId!)]
            : nil
        var request = authorizedRequest("/api/silver/sync", queryItems: items)
        request.timeoutInterval = 45
        return try await send(request, as: SilverSyncPayload.self)
    }

    func pushSilverSync(pulls: [SilverPullRecord]) async throws -> SilverSyncPushResponse {
        var request = authorizedRequest("/api/silver/sync", method: "POST")
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(SilverSyncPushRequest(pulls: pulls))
        return try await send(request, as: SilverSyncPushResponse.self)
    }

    func fetchSilverLocalStatus() async throws -> SilverLocalStatusResponse {
        var request = authorizedRequest("/api/silver/local-status")
        request.timeoutInterval = 8
        return try await send(request, as: SilverLocalStatusResponse.self)
    }

    func scanSilverPalaceLocal() async throws -> SilverLocalScanResponse {
        var request = authorizedRequest("/api/silver/scan-local", method: "POST")
        request.timeoutInterval = 45
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("{}".utf8)
        return try await send(request, as: SilverLocalScanResponse.self)
    }
}
