import Foundation
import Observation
import SwiftUI

@MainActor
@Observable
final class TgStore {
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

    /// Saved video resume timestamps keyed by `"\(chatId):\(msgId)"`
    var playbackPositions: [String: Double] = [:]

    private static let resumeDefaultsKey = "relay.tg.playbackPositions.v1"

    init() {
        if let saved = UserDefaults.standard.dictionary(forKey: Self.resumeDefaultsKey) as? [String: Double] {
            playbackPositions = saved
        }
    }

    var api: RelayAPI? { relayAPIProvider() }

    static func threadKey(chatId: Int, topicId: Int? = nil) -> String {
        "\(chatId):\(topicId ?? 0)"
    }

    // MARK: - Playback Resume Tracking

    func savedPosition(chatId: Int, messageId: Int) -> Double {
        playbackPositions["\(chatId):\(messageId)"] ?? 0
    }

    func savePlaybackPosition(chatId: Int, messageId: Int, seconds: Double, duration: Double?) {
        let key = "\(chatId):\(messageId)"
        if let dur = duration, dur > 10, seconds >= dur - 4 {
            playbackPositions.removeValue(forKey: key)
        } else if seconds < 3 {
            playbackPositions.removeValue(forKey: key)
        } else {
            playbackPositions[key] = seconds
        }
        // Keep last 200 entries bounded
        if playbackPositions.count > 240, let dropKey = playbackPositions.keys.first {
            playbackPositions.removeValue(forKey: dropKey)
        }
        UserDefaults.standard.set(playbackPositions, forKey: Self.resumeDefaultsKey)
    }

    // MARK: - HTTP Request Helper (Query-Safe)

    private func request<T: Decodable & Sendable>(
        _ pathWithQuery: String,
        method: String = "GET",
        body: [String: Any]? = nil,
        timeout: TimeInterval = 45,
        as type: T.Type
    ) async throws -> T {
        guard let api else { throw RelayAPIError.invalidURL }
        guard let targetURL = TgImageCache.resolveURL(baseURL: api.baseURL, relativePath: pathWithQuery) else {
            throw RelayAPIError.invalidURL
        }
        var req = URLRequest(url: targetURL)
        req.httpMethod = method
        req.timeoutInterval = timeout
        if !api.token.isEmpty {
            req.setValue("Bearer \(api.token)", forHTTPHeaderField: "Authorization")
        }
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response) = try await URLSession.shared.data(for: req)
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

    // MARK: - Stream & Media URL Builders

    func directStreamURL(chatId: Int, messageId: Int) -> URL? {
        guard let api else { return nil }
        return TgImageCache.resolveURL(
            baseURL: api.baseURL,
            relativePath: "/api/tg/stream/\(chatId)/\(messageId)",
            queryToken: api.token
        )
    }

    func remuxStreamURL(chatId: Int, messageId: Int, startSeconds: Double = 0) -> URL? {
        guard let api else { return nil }
        let startParam = startSeconds > 0.05 ? String(format: "?start=%.2f", startSeconds) : ""
        return TgImageCache.resolveURL(
            baseURL: api.baseURL,
            relativePath: "/api/tg/remux/\(chatId)/\(messageId)\(startParam)",
            queryToken: api.token
        )
    }

    func mediaDownloadURL(chatId: Int, messageId: Int, thumb: Bool = false) -> URL? {
        guard let api else { return nil }
        let q = thumb ? "?thumb=1" : ""
        return TgImageCache.resolveURL(
            baseURL: api.baseURL,
            relativePath: "/api/tg/media/\(chatId)/\(messageId)\(q)",
            queryToken: api.token
        )
    }

    func prewarmVideo(chatId: Int, messageId: Int) {
        Task {
            _ = try? await request(
                "/api/tg/prewarm/\(chatId)/\(messageId)",
                method: "POST",
                timeout: 15,
                as: TgOkResponse.self
            )
        }
    }

    // MARK: - Bootstrap & Dialogs

    func bootstrapIfNeeded() async {
        guard !hasBootstrapped else { return }
        await loadDialogs(refresh: false)
        hasBootstrapped = true
    }

    func loadStatus() async {
        do {
            let env = try await request("/api/tg/status", as: TgStatusEnvelope.self)
            status = env.status
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func loadDialogs(refresh: Bool = false) async {
        guard api != nil else { return }
        isLoadingDialogs = true
        defer { isLoadingDialogs = false }
        do {
            let arch = showArchived ? "1" : "0"
            let ref = refresh ? "1" : "0"
            let res = try await request(
                "/api/tg/dialogs?archived=\(arch)&refresh=\(ref)",
                as: TgDialogsResponse.self
            )
            status = res.status
            folders = res.folders
            dialogs = res.dialogs
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
            await loadStatus()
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
        let encoded = clean.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? clean
        do {
            let res = try await request("/api/tg/dialogs/search?q=\(encoded)", as: TgDialogSearchResponse.self)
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
            topicsByChat = [:]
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

    func loadMessages(chatId: Int, topicId: Int? = nil, force: Bool = false) async {
        let key = Self.threadKey(chatId: chatId, topicId: topicId)
        if !force, let existing = messagesByThread[key], !existing.isEmpty {
            // Refresh silently in background
        }
        loadingThreads.insert(key)
        defer { loadingThreads.remove(key) }

        var qs = "?limit=45"
        if let topicId, topicId > 0 {
            qs += "&topicId=\(topicId)"
        }
        do {
            let res = try await request("/api/tg/chats/\(chatId)/messages\(qs)", as: TgHistoryResponse.self)
            messagesByThread[key] = res.messages
            hasMoreByThread[key] = res.hasMore
            if let d = res.dialog {
                upsertDialog(d)
            }
            if let lastId = res.messages.last?.id {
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

        var qs = "?limit=45&offsetId=\(oldestId)"
        if let topicId, topicId > 0 {
            qs += "&topicId=\(topicId)"
        }
        do {
            let res = try await request("/api/tg/chats/\(chatId)/messages\(qs)", as: TgHistoryResponse.self)
            var current = messagesByThread[key] ?? []
            let existingIds = Set(current.map(\.id))
            for m in res.messages where !existingIds.contains(m.id) {
                current.append(m)
            }
            current.sort { $0.id < $1.id }
            messagesByThread[key] = current
            hasMoreByThread[key] = res.hasMore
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
        var parts = ["limit=\(limit)"]
        if let filter, !filter.isEmpty { parts.append("filter=\(filter)") }
        if let offsetId, offsetId > 0 { parts.append("offsetId=\(offsetId)") }
        let cleanQ = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanQ.isEmpty {
            let enc = cleanQ.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? cleanQ
            parts.append("q=\(enc)")
        }
        let qs = "?" + parts.joined(separator: "&")
        return try await request("/api/tg/chats/\(chatId)/messages\(qs)", as: TgHistoryResponse.self)
    }

    func fetchDiscussion(chatId: Int, messageId: Int, offsetId: Int? = nil) async throws -> TgDiscussionResponse {
        let qs = offsetId.map { "?offsetId=\($0)&limit=50" } ?? "?limit=50"
        return try await request(
            "/api/tg/chats/\(chatId)/messages/\(messageId)/discussion\(qs)",
            as: TgDiscussionResponse.self
        )
    }

    // MARK: - Interactive Chat Mutations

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
        guard let api else { throw RelayAPIError.invalidURL }
        var qParts: [String] = []
        if !caption.isEmpty {
            let enc = caption.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            qParts.append("caption=\(enc)")
        }
        if let replyToMsgId { qParts.append("replyToMsgId=\(replyToMsgId)") }
        if let topicId { qParts.append("topicId=\(topicId)") }
        if asDocument { qParts.append("asDocument=1") }
        let qs = qParts.isEmpty ? "" : "?" + qParts.joined(separator: "&")

        guard let url = TgImageCache.resolveURL(baseURL: api.baseURL, relativePath: "/api/tg/chats/\(chatId)/upload\(qs)") else {
            throw RelayAPIError.invalidURL
        }

        let boundary = "RelayTgBoundary-\(UUID().uuidString)"
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        if !api.token.isEmpty {
            req.setValue("Bearer \(api.token)", forHTTPHeaderField: "Authorization")
        }
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        let safeName = fileName.replacingOccurrences(of: "\"", with: "_")
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(safeName)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(mimeType)\r\n\r\n".data(using: .utf8)!)
        body.append(fileData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw RelayAPIError.transport("上传媒体失败")
        }
        let env = try JSONDecoder().decode(TgMessageEnvelope.self, from: data)
        guard let msg = env.message else {
            throw RelayAPIError.transport("上传媒体未返回消息")
        }
        upsertIncomingMessage(msg)
        return msg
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
        }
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
        insertOrReplace(msg, inThreadKey: baseKey)

        if let topicId = msg.topicId, topicId > 0 {
            let topicKey = Self.threadKey(chatId: msg.chatId, topicId: topicId)
            insertOrReplace(msg, inThreadKey: topicKey)
        }

        if let idx = dialogs.firstIndex(where: { $0.chatId == msg.chatId }) {
            var d = dialogs[idx]
            d.lastMessage = msg
            d.updatedAt = msg.date
            if !msg.isOutgoing {
                d.unreadCount += 1
            }
            dialogs.remove(at: idx)
            let insertAt = d.isPinned ? 0 : (dialogs.firstIndex(where: { !$0.isPinned }) ?? dialogs.endIndex)
            dialogs.insert(d, at: min(insertAt, dialogs.count))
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
