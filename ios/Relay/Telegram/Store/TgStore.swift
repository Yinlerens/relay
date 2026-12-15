import Foundation
import Observation
import SwiftUI

@MainActor
@Observable
final class TgStore {
    static let maxUploadBytes: Int64 = 250 * 1024 * 1024

    var relayAPIProvider: () -> RelayAPI? = { nil }
    var onBanner: (String, Bool) -> Void = { _, _ in }

    var status: TgStatus? = nil
    var folders: [TgFolder] = []
    var dialogs: [TgDialogSummary] = []
    var selectedFolderId: Int? = nil // nil == "全部"
    var showArchived = false

    var hasBootstrapped = false
    var isLoadingDialogs = false
    var isAuthenticating = false
    var errorMessage: String? = nil

    /// Currently opened chat/topic so incoming WS events do not increment unread count for the active conversation.
    var activeChatId: Int? = nil
    var activeTopicId: Int? = nil

    /// Keyed by `"\(chatId):\(topicId ?? 0)"`
    var messagesByThread: [String: [TgMessageSummary]] = [:]
    var hasMoreByThread: [String: Bool] = [:]
    var loadingThreads: Set<String> = []
    var loadingOlderThreads: Set<String> = []

    var topicsByChat: [Int: [TgForumTopic]] = [:]
    var draftsByThread: [String: String] = [:]
    var pendingCallbackButtons: Set<String> = []

    /// Active video player target (presented via fullScreenCover)
    var activeVideo: TgPlayingVideoTarget? = nil

    /// Saved video resume entries keyed by `"\(chatId):\(msgId)"`, evicted LRU by `updatedAt`.
    var playbackEntries: [String: TgPlaybackPositionEntry] = [:]

    /// Read-only view of resume timestamps keyed by `"\(chatId):\(msgId)"`.
    var playbackPositions: [String: Double] {
        playbackEntries.mapValues(\.seconds)
    }

    private struct CachedMediaTicket {
        let sig: String
        let expiresAtMs: Double
        let serverScope: String
    }

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let maxPlaybackEntries: Int
    @ObservationIgnored private var bootstrappedServerScope: String? = nil
    @ObservationIgnored private var mediaTicketCache: [String: CachedMediaTicket] = [:]
    @ObservationIgnored private var seenMessageIdsByChat: [Int: Set<Int>] = [:]
    @ObservationIgnored private var prewarmLastTriggeredAt: [String: Date] = [:]
    @ObservationIgnored private var inFlightPrewarmKeys: Set<String> = []

    private static let resumeDefaultsKeyV1 = "relay.tg.playbackPositions.v1"
    private static let resumeDefaultsKeyV2 = "relay.tg.playbackPositions.v2"
    private static let ticketRefreshMarginMs: Double = 30_000
    private static let prewarmCooldownSeconds: TimeInterval = 30
    private static let maxConcurrentPrewarms: Int = 3

    init(
        userDefaults: UserDefaults = .standard,
        maxPlaybackEntries: Int = 240,
        registerCacheCoordinator: Bool = true
    ) {
        self.userDefaults = userDefaults
        self.maxPlaybackEntries = max(1, maxPlaybackEntries)

        if let rawData = userDefaults.data(forKey: Self.resumeDefaultsKeyV2),
           let decoded = try? JSONDecoder().decode([String: TgPlaybackPositionEntry].self, from: rawData) {
            playbackEntries = decoded
        } else if let legacy = userDefaults.dictionary(forKey: Self.resumeDefaultsKeyV1) as? [String: Double],
                  !legacy.isEmpty {
            let nowTs = Date().timeIntervalSince1970
            playbackEntries = legacy.mapValues { TgPlaybackPositionEntry(seconds: $0, updatedAt: nowTs) }
            persistPlaybackEntries()
        }

        if registerCacheCoordinator {
            // Re-register on the next MainActor turn so total usage includes both TgMediaThumbs and TgMediaFiles.
            Task { @MainActor in
                TgImageCache.registerWithSharedCoordinator()
            }
        }
    }

    var api: RelayAPI? { relayAPIProvider() }

    static func threadKey(chatId: Int, topicId: Int? = nil) -> String {
        "\(chatId):\(topicId ?? 0)"
    }

    func setActiveThread(chatId: Int?, topicId: Int? = nil) {
        activeChatId = chatId
        activeTopicId = topicId
    }

    // MARK: - Playback Resume Tracking (LRU by updatedAt)

    func savedPosition(chatId: Int, messageId: Int) -> Double {
        playbackEntries["\(chatId):\(messageId)"]?.seconds ?? 0
    }

    func savePlaybackPosition(
        chatId: Int,
        messageId: Int,
        seconds: Double,
        duration: Double?,
        now: Date = Date()
    ) {
        let key = "\(chatId):\(messageId)"
        if let dur = duration, dur > 10, seconds >= dur - 4 {
            playbackEntries.removeValue(forKey: key)
        } else if seconds < 3 {
            playbackEntries.removeValue(forKey: key)
        } else {
            playbackEntries[key] = TgPlaybackPositionEntry(
                seconds: seconds,
                updatedAt: now.timeIntervalSince1970
            )
        }

        while playbackEntries.count > maxPlaybackEntries {
            guard let oldest = playbackEntries.min(by: { lhs, rhs in
                if lhs.value.updatedAt != rhs.value.updatedAt {
                    return lhs.value.updatedAt < rhs.value.updatedAt
                }
                return lhs.key < rhs.key
            }) else {
                break
            }
            playbackEntries.removeValue(forKey: oldest.key)
        }
        persistPlaybackEntries()
    }

    private func persistPlaybackEntries() {
        if let encoded = try? JSONEncoder().encode(playbackEntries) {
            userDefaults.set(encoded, forKey: Self.resumeDefaultsKeyV2)
        }
    }

    // MARK: - HTTP Request Helper (URLComponents + URLQueryItem, Bearer-Header-Only)

    nonisolated static func buildRequest(
        api: RelayAPI,
        path: String,
        queryItems: [URLQueryItem]? = nil,
        method: String = "GET",
        timeout: TimeInterval = 45,
        accept: String = "application/json"
    ) -> URLRequest? {
        guard let targetURL = TgImageCache.resolveURL(
            baseURL: api.baseURL,
            relativePath: path,
            queryItems: queryItems
        ) else {
            return nil
        }
        var req = URLRequest(url: targetURL)
        req.httpMethod = method
        req.timeoutInterval = timeout
        if !api.token.isEmpty {
            req.setValue("Bearer \(api.token)", forHTTPHeaderField: "Authorization")
        }
        req.setValue(accept, forHTTPHeaderField: "Accept")
        return req
    }

    private func request<T: Decodable & Sendable>(
        _ path: String,
        queryItems: [URLQueryItem]? = nil,
        method: String = "GET",
        body: [String: Any]? = nil,
        timeout: TimeInterval = 45,
        as type: T.Type
    ) async throws -> T {
        guard let api else { throw RelayAPIError.invalidURL }
        guard var req = Self.buildRequest(
            api: api,
            path: path,
            queryItems: queryItems,
            method: method,
            timeout: timeout
        ) else {
            throw RelayAPIError.invalidURL
        }
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response) = try await api.session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw RelayAPIError.transport("无效的服务端响应")
        }
        if http.statusCode == 401 {
            let errBody = try? JSONDecoder().decode(TgErrorBody.self, from: data)
            throw RelayAPIError.server(status: 401, message: errBody?.message ?? errBody?.error ?? "Telegram 未登录")
        }
        guard (200..<300).contains(http.statusCode) else {
            let errBody = try? JSONDecoder().decode(TgErrorBody.self, from: data)
            let msg = errBody?.message ?? errBody?.error ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw RelayAPIError.server(status: http.statusCode, message: msg)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private struct TgErrorBody: Decodable {
        var error: String?
        var message: String?
    }

    private struct TgOkResponse: Decodable, Sendable {
        var ok: Bool?
    }

    // MARK: - Query-Safe URL Builders (URLComponents + URLQueryItem)

    nonisolated static func buildSearchDialogsURL(baseURL: URL, query: String) -> URL? {
        TgImageCache.resolveURL(
            baseURL: baseURL,
            relativePath: "/api/tg/dialogs/search",
            queryItems: [URLQueryItem(name: "q", value: query)]
        )
    }

    nonisolated static func buildFilteredMessagesURL(
        baseURL: URL,
        chatId: Int,
        filter: String?,
        query: String = "",
        offsetId: Int? = nil,
        limit: Int = 45
    ) -> URL? {
        var items: [URLQueryItem] = [URLQueryItem(name: "limit", value: String(limit))]
        if let filter, !filter.isEmpty {
            items.append(URLQueryItem(name: "filter", value: filter))
        }
        if let offsetId, offsetId > 0 {
            items.append(URLQueryItem(name: "offsetId", value: String(offsetId)))
        }
        let cleanQ = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanQ.isEmpty {
            items.append(URLQueryItem(name: "q", value: cleanQ))
        }
        return TgImageCache.resolveURL(
            baseURL: baseURL,
            relativePath: "/api/tg/chats/\(chatId)/messages",
            queryItems: items
        )
    }

    nonisolated static func buildUploadURL(
        baseURL: URL,
        chatId: Int,
        caption: String = "",
        replyToMsgId: Int? = nil,
        topicId: Int? = nil,
        asDocument: Bool = false
    ) -> URL? {
        var items: [URLQueryItem] = []
        if !caption.isEmpty {
            items.append(URLQueryItem(name: "caption", value: caption))
        }
        if let replyToMsgId {
            items.append(URLQueryItem(name: "replyToMsgId", value: String(replyToMsgId)))
        }
        if let topicId {
            items.append(URLQueryItem(name: "topicId", value: String(topicId)))
        }
        if asDocument {
            items.append(URLQueryItem(name: "asDocument", value: "1"))
        }
        return TgImageCache.resolveURL(
            baseURL: baseURL,
            relativePath: "/api/tg/chats/\(chatId)/upload",
            queryItems: items.isEmpty ? nil : items
        )
    }

    // MARK: - Short-Lived Scoped Media Tickets & Authorized Media Requests

    /// Builds a stream or remux URL using only an optional short-lived `?sig=` ticket (never main `?token=`).
    nonisolated static func buildPlaybackURL(
        baseURL: URL,
        chatId: Int,
        messageId: Int,
        forceRemux: Bool,
        startSeconds: Double = 0,
        sig: String?
    ) -> URL? {
        let path = forceRemux
            ? "/api/tg/remux/\(chatId)/\(messageId)"
            : "/api/tg/stream/\(chatId)/\(messageId)"
        var items: [URLQueryItem] = []
        if forceRemux && startSeconds > 0.05 {
            items.append(URLQueryItem(name: "start", value: String(format: "%.2f", startSeconds)))
        }
        if let sig, !sig.isEmpty {
            items.append(URLQueryItem(name: "sig", value: sig))
        }
        return TgImageCache.resolveURL(
            baseURL: baseURL,
            relativePath: path,
            queryItems: items.isEmpty ? nil : items
        )
    }

    /// Requests (or reuses a valid cached) short-lived HMAC `sig` ticket via `POST /api/tg/media-ticket`.
    func fetchMediaTicket(
        chatId: Int,
        messageId: Int,
        forceRefresh: Bool = false,
        now: Date = Date()
    ) async throws -> String {
        guard let api else { throw RelayAPIError.invalidURL }
        let key = "\(chatId):\(messageId)"
        let nowMs = now.timeIntervalSince1970 * 1000.0

        if !forceRefresh,
           let cached = mediaTicketCache[key],
           cached.serverScope == api.cacheScopeKey,
           cached.expiresAtMs - nowMs > Self.ticketRefreshMarginMs {
            return cached.sig
        }

        let response = try await request(
            "/api/tg/media-ticket",
            method: "POST",
            body: [
                "chatId": String(chatId),
                "msgId": messageId,
            ],
            timeout: 15,
            as: TgMediaTicketResponse.self
        )
        guard response.ok, !response.sig.isEmpty else {
            throw RelayAPIError.transport("服务端未返回有效流媒体票据")
        }

        let expiresAtMs = response.expiresAtMilliseconds > nowMs
            ? response.expiresAtMilliseconds
            : (nowMs + 120_000)

        mediaTicketCache[key] = CachedMediaTicket(
            sig: response.sig,
            expiresAtMs: expiresAtMs,
            serverScope: api.cacheScopeKey
        )
        if mediaTicketCache.count > 200 {
            mediaTicketCache = mediaTicketCache.filter {
                $0.value.serverScope == api.cacheScopeKey && $0.value.expiresAtMs > nowMs
            }
        }
        return response.sig
    }

    /// Resolves a playable `AVPlayer` URL authenticated with a short-lived `?sig=` ticket (never `?token=`).
    /// Falls back cleanly to a plain URL when `api.token` is empty (unauthenticated loopback server).
    func resolvedStreamURL(
        chatId: Int,
        messageId: Int,
        forceRemux: Bool = false,
        startSeconds: Double = 0,
        forceRefreshTicket: Bool = false,
        now: Date = Date()
    ) async throws -> URL {
        guard let api else { throw RelayAPIError.invalidURL }
        let sig: String?
        if api.token.isEmpty {
            sig = nil
        } else {
            sig = try await fetchMediaTicket(
                chatId: chatId,
                messageId: messageId,
                forceRefresh: forceRefreshTicket,
                now: now
            )
        }
        guard let url = Self.buildPlaybackURL(
            baseURL: api.baseURL,
            chatId: chatId,
            messageId: messageId,
            forceRemux: forceRemux,
            startSeconds: startSeconds,
            sig: sig
        ) else {
            throw RelayAPIError.invalidURL
        }
        return url
    }

    /// Builds a `URLRequest` with `Authorization: Bearer` Header (no `?token=`) for background video/document downloads.
    func authorizedMediaDownloadRequest(
        chatId: Int,
        messageId: Int,
        forceRemux: Bool = false,
        startSeconds: Double = 0
    ) -> URLRequest? {
        guard let api,
              let url = Self.buildPlaybackURL(
                baseURL: api.baseURL,
                chatId: chatId,
                messageId: messageId,
                forceRemux: forceRemux,
                startSeconds: startSeconds,
                sig: nil
              ) else {
            return nil
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 300
        if !api.token.isEmpty {
            req.setValue("Bearer \(api.token)", forHTTPHeaderField: "Authorization")
        }
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        return req
    }

    /// Builds a `URLRequest` with `Authorization: Bearer` Header (no `?token=`) for small media / thumbnail fetches.
    func authorizedSmallMediaRequest(
        chatId: Int,
        messageId: Int,
        thumb: Bool = false
    ) -> URLRequest? {
        guard let api else { return nil }
        let items = thumb ? [URLQueryItem(name: "thumb", value: "1")] : nil
        return Self.buildRequest(
            api: api,
            path: "/api/tg/media/\(chatId)/\(messageId)",
            queryItems: items,
            timeout: 60,
            accept: "*/*"
        )
    }

    func prewarmVideo(chatId: Int, messageId: Int) {
        _ = triggerPrewarmVideo(chatId: chatId, messageId: messageId)
    }

    /// Triggers `/api/tg/prewarm` with per-video `30s` cooldown deduplication and concurrency window protection.
    @discardableResult
    func triggerPrewarmVideo(chatId: Int, messageId: Int, now: Date = Date()) -> Bool {
        guard let api else { return false }
        let key = "\(api.cacheScopeKey)|\(chatId):\(messageId)"

        if inFlightPrewarmKeys.contains(key) {
            return false
        }
        if let lastTriggered = prewarmLastTriggeredAt[key],
           now.timeIntervalSince(lastTriggered) < Self.prewarmCooldownSeconds {
            return false
        }
        guard inFlightPrewarmKeys.count < Self.maxConcurrentPrewarms else {
            return false
        }

        prewarmLastTriggeredAt[key] = now
        if prewarmLastTriggeredAt.count > 128 {
            prewarmLastTriggeredAt = prewarmLastTriggeredAt.filter {
                now.timeIntervalSince($0.value) < Self.prewarmCooldownSeconds
            }
        }
        inFlightPrewarmKeys.insert(key)

        Task { @MainActor [weak self] in
            defer { self?.inFlightPrewarmKeys.remove(key) }
            guard let self else { return }
            _ = try? await self.request(
                "/api/tg/prewarm/\(chatId)/\(messageId)",
                method: "POST",
                timeout: 15,
                as: TgOkResponse.self
            )
        }
        return true
    }

    // MARK: - Bootstrap & Dialogs

    func bootstrapIfNeeded() async {
        TgImageCache.registerWithSharedCoordinator()
        guard let api else { return }
        if hasBootstrapped && bootstrappedServerScope == api.cacheScopeKey {
            return
        }
        let reachedServer = await loadDialogs(refresh: false)
        if reachedServer {
            hasBootstrapped = true
            bootstrappedServerScope = api.cacheScopeKey
        }
    }

    @discardableResult
    func loadStatus() async -> Bool {
        guard api != nil else { return false }
        do {
            let env = try await request("/api/tg/status", as: TgStatusEnvelope.self)
            status = env.status
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func loadDialogs(refresh: Bool = false) async -> Bool {
        guard api != nil else { return false }
        isLoadingDialogs = true
        defer { isLoadingDialogs = false }
        do {
            let queryItems = [
                URLQueryItem(name: "archived", value: showArchived ? "1" : "0"),
                URLQueryItem(name: "refresh", value: refresh ? "1" : "0"),
            ]
            let res = try await request(
                "/api/tg/dialogs",
                queryItems: queryItems,
                as: TgDialogsResponse.self
            )
            status = res.status
            folders = res.folders
            dialogs = res.dialogs
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return await loadStatus()
        }
    }

    func filteredDialogs(searchText: String) -> [TgDialogSummary] {
        let base: [TgDialogSummary]
        if showArchived {
            base = dialogs.filter(\.isArchived)
        } else if let fid = selectedFolderId {
            base = dialogs.filter { $0.folderIds.contains(fid) }
        } else {
            base = dialogs.filter { !$0.isArchived }
        }

        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter { d in
            d.title.lowercased().contains(q)
                || (d.username?.lowercased().contains(q) ?? false)
                || (d.lastMessage?.text.lowercased().contains(q) ?? false)
        }
    }

    func searchGlobalDialogs(query: String) async -> [TgDialogSummary] {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return [] }
        do {
            let res = try await request(
                "/api/tg/dialogs/search",
                queryItems: [URLQueryItem(name: "q", value: clean)],
                as: TgDialogSearchResponse.self
            )
            return res.dialogs
        } catch {
            return []
        }
    }

    func dialog(for chatId: Int) -> TgDialogSummary? {
        dialogs.first(where: { $0.chatId == chatId })
    }

    // MARK: - Auth Flows (QR + Phone + 2FA + Cache Clear)

    func saveCustomCredentials(apiId: Int?, apiHash: String?) async {
        isAuthenticating = true
        defer { isAuthenticating = false }
        do {
            var body: [String: Any] = [:]
            if let apiId, apiId > 0 { body["apiId"] = apiId }
            if let apiHash, !apiHash.isEmpty { body["apiHash"] = apiHash }
            let env = try await request("/api/tg/auth/credentials", method: "POST", body: body, as: TgStatusEnvelope.self)
            status = env.status
            onBanner("API 凭证已更新", false)
        } catch {
            onBanner(error.localizedDescription, true)
        }
    }

    func startQrLogin() async {
        isAuthenticating = true
        defer { isAuthenticating = false }
        do {
            let env = try await request("/api/tg/auth/qr", method: "POST", as: TgStatusEnvelope.self)
            status = env.status
            if env.status.isReady {
                await loadDialogs(refresh: true)
            }
        } catch {
            onBanner(error.localizedDescription, true)
        }
    }

    func sendPhoneCode(phone: String) async {
        isAuthenticating = true
        defer { isAuthenticating = false }
        do {
            let env = try await request(
                "/api/tg/auth/phone",
                method: "POST",
                body: ["phone": phone],
                as: TgStatusEnvelope.self
            )
            status = env.status
            if env.status.isReady {
                await loadDialogs(refresh: true)
            }
        } catch {
            onBanner(error.localizedDescription, true)
        }
    }

    func submitPhoneCode(code: String) async {
        isAuthenticating = true
        defer { isAuthenticating = false }
        do {
            let env = try await request(
                "/api/tg/auth/code",
                method: "POST",
                body: ["code": code],
                as: TgStatusEnvelope.self
            )
            status = env.status
            if env.status.isReady {
                Haptics.success()
                await loadDialogs(refresh: true)
            }
        } catch {
            Haptics.error()
            onBanner(error.localizedDescription, true)
        }
    }

    func submitPassword(password: String) async {
        isAuthenticating = true
        defer { isAuthenticating = false }
        do {
            let env = try await request(
                "/api/tg/auth/password",
                method: "POST",
                body: ["password": password],
                as: TgStatusEnvelope.self
            )
            status = env.status
            if env.status.isReady {
                Haptics.success()
                await loadDialogs(refresh: true)
            }
        } catch {
            Haptics.error()
            onBanner(error.localizedDescription, true)
        }
    }

    func logout() async {
        do {
            let env = try await request("/api/tg/auth/logout", method: "POST", as: TgStatusEnvelope.self)
            status = env.status
            dialogs = []
            folders = []
            messagesByThread = [:]
            hasMoreByThread = [:]
            topicsByChat = [:]
            activeChatId = nil
            activeTopicId = nil
            mediaTicketCache.removeAll()
            seenMessageIdsByChat.removeAll()
            await TgImageCache.shared.clear()
            onBanner("已退出 Telegram 登录", false)
        } catch {
            onBanner(error.localizedDescription, true)
        }
    }

    func clearServerCache() async {
        do {
            let res = try await request("/api/tg/cache/clear", method: "POST", as: TgCacheClearResponse.self)
            status = res.status
            mediaTicketCache.removeAll()
            await TgImageCache.shared.clear()
            onBanner("已释放 \(TgFormatters.formatBytes(res.clearedBytes)) 视频缓存", false)
        } catch {
            onBanner(error.localizedDescription, true)
        }
    }

    // MARK: - Topics, Messages, Shared Media & Discussion Comments

    func loadTopics(chatId: Int) async {
        do {
            let res = try await request("/api/tg/chats/\(chatId)/topics", as: TgTopicsResponse.self)
            topicsByChat[chatId] = res.topics
        } catch {
            onBanner(error.localizedDescription, true)
        }
    }

    /// Incrementally merges a refreshed latest page into existing thread history so scrolled-up older messages are preserved.
    nonisolated static func mergeRefreshedMessages(
        existing: [TgMessageSummary],
        incoming: [TgMessageSummary],
        replaceAll: Bool = false
    ) -> (messages: [TgMessageSummary], preservedOlderHistory: Bool) {
        var incomingById: [Int: TgMessageSummary] = [:]
        incomingById.reserveCapacity(incoming.count)
        for msg in incoming {
            incomingById[msg.id] = msg
        }
        let sortedIncoming = incomingById.values.sorted { $0.id < $1.id }

        if replaceAll || existing.isEmpty {
            return (sortedIncoming, false)
        }
        guard let minIncomingId = sortedIncoming.first?.id,
              let maxIncomingId = sortedIncoming.last?.id else {
            return (existing, true)
        }

        let maxExistingId = existing.map(\.id).max() ?? Int.min
        // If there is an unfetchable gap between cached history and the latest page, replace cleanly.
        guard maxExistingId >= minIncomingId - 1 else {
            return (sortedIncoming, false)
        }

        let older = existing.filter { $0.id < minIncomingId }
        let concurrentNewer = existing.filter { $0.id > maxIncomingId }

        var mergedById: [Int: TgMessageSummary] = [:]
        mergedById.reserveCapacity(older.count + sortedIncoming.count + concurrentNewer.count)
        for msg in older { mergedById[msg.id] = msg }
        for msg in sortedIncoming { mergedById[msg.id] = msg }
        for msg in concurrentNewer { mergedById[msg.id] = msg }

        return (mergedById.values.sorted { $0.id < $1.id }, !older.isEmpty)
    }

    func loadMessages(chatId: Int, topicId: Int? = nil, force: Bool = false) async {
        let key = Self.threadKey(chatId: chatId, topicId: topicId)
        loadingThreads.insert(key)
        defer { loadingThreads.remove(key) }

        var queryItems = [URLQueryItem(name: "limit", value: "45")]
        if let topicId, topicId > 0 {
            queryItems.append(URLQueryItem(name: "topicId", value: String(topicId)))
        }
        do {
            let res = try await request(
                "/api/tg/chats/\(chatId)/messages",
                queryItems: queryItems,
                as: TgHistoryResponse.self
            )
            let existing = messagesByThread[key] ?? []
            let merged = Self.mergeRefreshedMessages(
                existing: existing,
                incoming: res.messages,
                replaceAll: force
            )
            messagesByThread[key] = merged.messages
            if merged.preservedOlderHistory {
                hasMoreByThread[key] = hasMoreByThread[key] ?? res.hasMore
            } else {
                hasMoreByThread[key] = res.hasMore
            }
            recordSeenMessages(res.messages, chatId: chatId)
            if let d = res.dialog {
                upsertDialog(d)
            }
            if let lastId = merged.messages.last?.id {
                markReadSilently(chatId: chatId, maxId: lastId)
            }
        } catch {
            onBanner(error.localizedDescription, true)
        }
    }

    func loadOlderMessages(chatId: Int, topicId: Int? = nil) async {
        let key = Self.threadKey(chatId: chatId, topicId: topicId)
        guard hasMoreByThread[key] == true,
              !loadingOlderThreads.contains(key),
              let oldestId = messagesByThread[key]?.first?.id else { return }

        loadingOlderThreads.insert(key)
        defer { loadingOlderThreads.remove(key) }

        var queryItems = [
            URLQueryItem(name: "limit", value: "45"),
            URLQueryItem(name: "offsetId", value: String(oldestId)),
        ]
        if let topicId, topicId > 0 {
            queryItems.append(URLQueryItem(name: "topicId", value: String(topicId)))
        }
        do {
            let res = try await request(
                "/api/tg/chats/\(chatId)/messages",
                queryItems: queryItems,
                as: TgHistoryResponse.self
            )
            var current = messagesByThread[key] ?? []
            var existingIds = Set(current.map(\.id))
            for m in res.messages where existingIds.insert(m.id).inserted {
                current.append(m)
            }
            current.sort { $0.id < $1.id }
            messagesByThread[key] = current
            hasMoreByThread[key] = res.hasMore
            recordSeenMessages(res.messages, chatId: chatId)
        } catch {
            // ignore transient pagination error
        }
    }

    func fetchFilteredMessages(
        chatId: Int,
        filter: String?,
        query: String = "",
        offsetId: Int? = nil,
        limit: Int = 45
    ) async throws -> TgHistoryResponse {
        var items = [URLQueryItem(name: "limit", value: String(limit))]
        if let filter, !filter.isEmpty {
            items.append(URLQueryItem(name: "filter", value: filter))
        }
        if let offsetId, offsetId > 0 {
            items.append(URLQueryItem(name: "offsetId", value: String(offsetId)))
        }
        let cleanQ = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanQ.isEmpty {
            items.append(URLQueryItem(name: "q", value: cleanQ))
        }
        return try await request(
            "/api/tg/chats/\(chatId)/messages",
            queryItems: items,
            as: TgHistoryResponse.self
        )
    }

    func fetchDiscussion(chatId: Int, messageId: Int, offsetId: Int? = nil) async throws -> TgDiscussionResponse {
        var items = [URLQueryItem(name: "limit", value: "50")]
        if let offsetId, offsetId > 0 {
            items.append(URLQueryItem(name: "offsetId", value: String(offsetId)))
        }
        return try await request(
            "/api/tg/chats/\(chatId)/messages/\(messageId)/discussion",
            queryItems: items,
            as: TgDiscussionResponse.self
        )
    }

    // MARK: - Interactive Chat Mutations & Streaming File Upload

    func sendText(
        chatId: Int,
        text: String,
        replyToMsgId: Int? = nil,
        topicId: Int? = nil
    ) async throws -> TgMessageSummary {
        var body: [String: Any] = ["text": text]
        if let replyToMsgId { body["replyToMsgId"] = replyToMsgId }
        if let topicId { body["topicId"] = topicId }
        let env = try await request(
            "/api/tg/chats/\(chatId)/messages",
            method: "POST",
            body: body,
            as: TgMessageEnvelope.self
        )
        guard let msg = env.message else {
            throw RelayAPIError.transport("发送消息未返回结果")
        }
        upsertIncomingMessage(msg)
        return msg
    }

    /// Streams `sourceFileURL` into a temporary multipart file in 512 KB chunks off the MainActor to prevent OOM.
    nonisolated static func assembleMultipartTempFile(
        sourceFileURL: URL,
        boundary: String,
        fileName: String,
        mimeType: String
    ) async throws -> (tempURL: URL, contentLength: Int64) {
        try await Task.detached(priority: .userInitiated) {
            let safeName = RelayAPI.sanitizeMultipartFilename(fileName)
            let safeMime = RelayAPI.sanitizeMultipartMimeType(mimeType)
            let header = Data(
                "--\(boundary)\r\n"
                    .appending("Content-Disposition: form-data; name=\"file\"; filename=\"\(safeName)\"\r\n")
                    .appending("Content-Type: \(safeMime)\r\n\r\n")
                    .utf8
            )
            let footer = Data("\r\n--\(boundary)--\r\n".utf8)

            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("relay_tg_upload_\(UUID().uuidString).multipart")
            let fm = FileManager.default
            if fm.fileExists(atPath: tempURL.path) {
                try? fm.removeItem(at: tempURL)
            }
            guard fm.createFile(atPath: tempURL.path, contents: nil) else {
                throw RelayAPIError.transport("无法创建临时上传文件")
            }

            var succeeded = false
            defer {
                if !succeeded {
                    try? fm.removeItem(at: tempURL)
                }
            }

            let reader = try FileHandle(forReadingFrom: sourceFileURL)
            defer { try? reader.close() }
            let writer = try FileHandle(forWritingTo: tempURL)
            defer { try? writer.close() }

            try writer.write(contentsOf: header)
            var totalBytes = Int64(header.count)
            let chunkSize = 512 * 1024

            while true {
                try Task.checkCancellation()
                guard let chunk = try reader.read(upToCount: chunkSize), !chunk.isEmpty else {
                    break
                }
                try writer.write(contentsOf: chunk)
                totalBytes += Int64(chunk.count)
            }

            try writer.write(contentsOf: footer)
            totalBytes += Int64(footer.count)
            succeeded = true
            return (tempURL, totalBytes)
        }.value
    }

    /// Streams a local file to `/api/tg/chats/:chatId/upload` via `URLSession.upload(for:fromFile:)` without loading it into RAM.
    func uploadMediaFile(
        chatId: Int,
        fileURL: URL,
        fileName: String,
        mimeType: String,
        caption: String = "",
        replyToMsgId: Int? = nil,
        topicId: Int? = nil,
        asDocument: Bool = false
    ) async throws -> TgMessageSummary {
        guard let api else { throw RelayAPIError.invalidURL }

        if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
           let size = values.fileSize,
           Int64(size) > Self.maxUploadBytes {
            throw RelayAPIError.transport("文件体积超过 \(Self.maxUploadBytes / (1024 * 1024)) MB 上限")
        }

        guard let url = Self.buildUploadURL(
            baseURL: api.baseURL,
            chatId: chatId,
            caption: caption,
            replyToMsgId: replyToMsgId,
            topicId: topicId,
            asDocument: asDocument
        ) else {
            throw RelayAPIError.invalidURL
        }

        let boundary = "RelayTgBoundary-\(UUID().uuidString)"
        let assembled = try await Self.assembleMultipartTempFile(
            sourceFileURL: fileURL,
            boundary: boundary,
            fileName: fileName,
            mimeType: mimeType
        )
        defer { try? FileManager.default.removeItem(at: assembled.tempURL) }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        if !api.token.isEmpty {
            req.setValue("Bearer \(api.token)", forHTTPHeaderField: "Authorization")
        }
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue(String(assembled.contentLength), forHTTPHeaderField: "Content-Length")

        let (data, resp) = try await api.session.upload(for: req, fromFile: assembled.tempURL)
        guard let http = resp as? HTTPURLResponse else {
            throw RelayAPIError.transport("无效的上传响应")
        }
        if http.statusCode == 401 {
            let errBody = try? JSONDecoder().decode(TgErrorBody.self, from: data)
            throw RelayAPIError.server(status: 401, message: errBody?.message ?? errBody?.error ?? "Telegram 未登录")
        }
        if http.statusCode == 413 {
            throw RelayAPIError.server(status: 413, message: "文件过大，超出服务端上传限制")
        }
        guard (200..<300).contains(http.statusCode) else {
            let errBody = try? JSONDecoder().decode(TgErrorBody.self, from: data)
            let msg = errBody?.message ?? errBody?.error ?? "上传媒体失败（HTTP \(http.statusCode)）"
            throw RelayAPIError.server(status: http.statusCode, message: msg)
        }

        let env = try JSONDecoder().decode(TgMessageEnvelope.self, from: data)
        guard let msg = env.message else {
            throw RelayAPIError.transport("上传媒体未返回消息")
        }
        upsertIncomingMessage(msg)
        return msg
    }

    /// Convenience wrapper for small in-memory payloads; streams via temporary file to share the exact upload pipeline.
    func uploadMedia(
        chatId: Int,
        fileData: Data,
        fileName: String,
        mimeType: String,
        caption: String = "",
        replyToMsgId: Int? = nil,
        topicId: Int? = nil,
        asDocument: Bool = false
    ) async throws -> TgMessageSummary {
        guard Int64(fileData.count) <= Self.maxUploadBytes else {
            throw RelayAPIError.transport("文件体积超过 \(Self.maxUploadBytes / (1024 * 1024)) MB 上限")
        }
        let tempSource = FileManager.default.temporaryDirectory
            .appendingPathComponent("relay_tg_src_\(UUID().uuidString).bin")
        try await Task.detached(priority: .userInitiated) {
            try fileData.write(to: tempSource, options: [.atomic])
        }.value
        defer { try? FileManager.default.removeItem(at: tempSource) }

        return try await uploadMediaFile(
            chatId: chatId,
            fileURL: tempSource,
            fileName: fileName,
            mimeType: mimeType,
            caption: caption,
            replyToMsgId: replyToMsgId,
            topicId: topicId,
            asDocument: asDocument
        )
    }

    func editMessage(chatId: Int, messageId: Int, text: String) async throws {
        let env = try await request(
            "/api/tg/chats/\(chatId)/messages/\(messageId)",
            method: "PATCH",
            body: ["text": text],
            as: TgMessageEnvelope.self
        )
        if let msg = env.message {
            replaceMessageInPlace(msg)
        }
    }

    func deleteMessages(chatId: Int, messageIds: [Int]) async {
        do {
            _ = try await request(
                "/api/tg/chats/\(chatId)/messages/delete",
                method: "POST",
                body: ["messageIds": messageIds, "revoke": true],
                as: TgOkResponse.self
            )
            removeMessagesLocally(chatId: chatId, messageIds: messageIds)
        } catch {
            onBanner(error.localizedDescription, true)
        }
    }

    func forwardMessages(fromChatId: Int, toChatId: Int, messageIds: [Int]) async {
        do {
            let res = try await request(
                "/api/tg/chats/\(fromChatId)/messages/forward",
                method: "POST",
                body: ["toChatId": toChatId, "messageIds": messageIds],
                as: TgForwardResponse.self
            )
            for m in res.messages {
                upsertIncomingMessage(m)
            }
            Haptics.success()
            let targetName = dialog(for: toChatId)?.title ?? "目标会话"
            onBanner("已转发至「\(targetName)」", false)
        } catch {
            onBanner(error.localizedDescription, true)
        }
    }

    func clickInlineButton(chatId: Int, messageId: Int, button: TgInlineButton) async -> URL? {
        if let urlStr = button.url, let url = URL(string: urlStr) {
            return url
        }
        guard let cb = button.callbackDataBase64 else { return nil }
        let lockKey = "\(chatId):\(messageId):\(button.id)"
        guard !pendingCallbackButtons.contains(lockKey) else { return nil }
        pendingCallbackButtons.insert(lockKey)
        defer { pendingCallbackButtons.remove(lockKey) }

        do {
            let ans = try await request(
                "/api/tg/chats/\(chatId)/messages/\(messageId)/callback",
                method: "POST",
                body: ["callbackDataBase64": cb],
                as: TgCallbackAnswerResponse.self
            )
            Haptics.selection()
            if let msg = ans.message, !msg.isEmpty {
                onBanner(msg, false)
            }
            if let urlStr = ans.url, let url = URL(string: urlStr) {
                return url
            }
        } catch {
            onBanner(error.localizedDescription, true)
        }
        return nil
    }

    func toggleReaction(chatId: Int, messageId: Int, emoji: String, currentlyChosen: Bool) async {
        Haptics.selection()
        do {
            let env = try await request(
                "/api/tg/chats/\(chatId)/messages/\(messageId)/reaction",
                method: "POST",
                body: ["emoji": emoji, "chosen": currentlyChosen],
                as: TgMessageEnvelope.self
            )
            if let updated = env.message {
                replaceMessageInPlace(updated)
            }
        } catch {
            onBanner(error.localizedDescription, true)
        }
    }

    func markReadSilently(chatId: Int, maxId: Int) {
        if let idx = dialogs.firstIndex(where: { $0.chatId == chatId }) {
            dialogs[idx].unreadCount = 0
            dialogs[idx].unreadMentionsCount = 0
            if maxId > dialogs[idx].lastReadIngoingId {
                dialogs[idx].lastReadIngoingId = maxId
            }
        }
        guard api != nil else { return }
        Task {
            _ = try? await request(
                "/api/tg/chats/\(chatId)/read",
                method: "POST",
                body: ["maxId": maxId],
                timeout: 15,
                as: TgOkResponse.self
            )
        }
    }

    // MARK: - Live WebSocket Event Handlers

    func applyLiveStatus(_ incoming: TgStatus) {
        let becameReady = status?.isReady != true && incoming.isReady
        status = incoming
        if becameReady {
            Task { await loadDialogs(refresh: true) }
        }
    }

    func upsertIncomingMessage(_ msg: TgMessageSummary) {
        let baseKey = Self.threadKey(chatId: msg.chatId, topicId: nil)
        let existedInBase = messagesByThread[baseKey]?.contains(where: { $0.id == msg.id }) ?? false
        insertOrReplace(msg, inThreadKey: baseKey)

        var existedInTopic = false
        if let topicId = msg.topicId, topicId > 0 {
            let topicKey = Self.threadKey(chatId: msg.chatId, topicId: topicId)
            existedInTopic = messagesByThread[topicKey]?.contains(where: { $0.id == msg.id }) ?? false
            insertOrReplace(msg, inThreadKey: topicKey)
        }

        let dialogIndex = dialogs.firstIndex(where: { $0.chatId == msg.chatId })
        let existedInDialogLast = dialogIndex.map { dialogs[$0].lastMessage?.id == msg.id } ?? false
        let existedInSeen = seenMessageIdsByChat[msg.chatId]?.contains(msg.id) ?? false
        let alreadyKnown = existedInBase || existedInTopic || existedInDialogLast || existedInSeen

        recordSeenMessages([msg], chatId: msg.chatId)

        if let idx = dialogIndex {
            var d = dialogs[idx]
            let isNewerOrEqual = (d.lastMessage == nil || msg.id >= d.lastMessage!.id)
            if isNewerOrEqual {
                d.lastMessage = msg
                d.updatedAt = max(d.updatedAt, msg.date)
            }

            let isViewingThisChat = (activeChatId == msg.chatId)
                && (activeTopicId == nil || msg.topicId == nil || activeTopicId == msg.topicId)

            if isViewingThisChat {
                d.unreadCount = 0
                d.unreadMentionsCount = 0
                if msg.id > d.lastReadIngoingId {
                    d.lastReadIngoingId = msg.id
                }
            } else if !alreadyKnown && !msg.isOutgoing && msg.id > d.lastReadIngoingId {
                d.unreadCount += 1
            }

            if !alreadyKnown && isNewerOrEqual {
                dialogs.remove(at: idx)
                let insertAt = d.isPinned ? 0 : (dialogs.firstIndex(where: { !$0.isPinned }) ?? dialogs.endIndex)
                dialogs.insert(d, at: min(insertAt, dialogs.count))
            } else {
                dialogs[idx] = d
            }

            if isViewingThisChat && !alreadyKnown && !msg.isOutgoing {
                markReadSilently(chatId: msg.chatId, maxId: msg.id)
            }
        }
    }

    func replaceMessageInPlace(_ msg: TgMessageSummary) {
        for key in messagesByThread.keys where key.hasPrefix("\(msg.chatId):") {
            guard var list = messagesByThread[key] else { continue }
            if let idx = list.firstIndex(where: { $0.id == msg.id }) {
                list[idx] = msg
                messagesByThread[key] = list
            }
        }
        if let dIdx = dialogs.firstIndex(where: { $0.chatId == msg.chatId }),
           dialogs[dIdx].lastMessage?.id == msg.id {
            dialogs[dIdx].lastMessage = msg
        }
    }

    func removeMessagesLocally(chatId: Int?, messageIds: [Int]) {
        let idSet = Set(messageIds)
        for key in messagesByThread.keys {
            if let chatId, !key.hasPrefix("\(chatId):") { continue }
            guard var list = messagesByThread[key] else { continue }
            let before = list.count
            list.removeAll { idSet.contains($0.id) }
            if list.count != before {
                messagesByThread[key] = list
            }
        }
        if let chatId {
            seenMessageIdsByChat[chatId]?.subtract(idSet)
        } else {
            for cid in seenMessageIdsByChat.keys {
                seenMessageIdsByChat[cid]?.subtract(idSet)
            }
        }
    }

    private func recordSeenMessages(_ messages: [TgMessageSummary], chatId: Int) {
        guard !messages.isEmpty else { return }
        var set = seenMessageIdsByChat[chatId] ?? []
        for m in messages {
            set.insert(m.id)
        }
        if set.count > 800 {
            let kept = set.sorted(by: >).prefix(400)
            set = Set(kept)
        }
        seenMessageIdsByChat[chatId] = set
    }

    private func insertOrReplace(_ msg: TgMessageSummary, inThreadKey key: String) {
        guard var list = messagesByThread[key] else { return }
        if let idx = list.firstIndex(where: { $0.id == msg.id }) {
            list[idx] = msg
        } else {
            list.append(msg)
            list.sort { $0.id < $1.id }
        }
        messagesByThread[key] = list
    }

    private func upsertDialog(_ d: TgDialogSummary) {
        if let idx = dialogs.firstIndex(where: { $0.chatId == d.chatId }) {
            dialogs[idx] = d
        } else {
            dialogs.append(d)
        }
    }
}
