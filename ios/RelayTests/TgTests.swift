import Foundation
import os
import UIKit
import XCTest
@testable import Relay

// MARK: - Swift 6 Sendable URLProtocol Test Double

private final class TgMockURLProtocol: URLProtocol {
    struct ChunkedResponse: Sendable {
        let response: HTTPURLResponse
        let chunks: [(data: Data, delaySeconds: TimeInterval)]
    }

    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    typealias ChunkedHandler = @Sendable (URLRequest) throws -> ChunkedResponse

    private static let handlerLock = OSAllocatedUnfairLock<Handler?>(initialState: nil)
    private static let chunkedHandlerLock = OSAllocatedUnfairLock<ChunkedHandler?>(initialState: nil)
    private let stoppedLock = OSAllocatedUnfairLock(initialState: false)

    static func setHandler(_ handler: Handler?) {
        handlerLock.withLock { $0 = handler }
    }

    static func setChunkedHandler(_ handler: ChunkedHandler?) {
        chunkedHandlerLock.withLock { $0 = handler }
    }

    static func waitForGate(_ semaphore: DispatchSemaphore, timeout: Double) {
        _ = semaphore.wait(timeout: .now() + timeout)
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TgMockURLProtocol.self]
        return URLSession(configuration: config)
    }

    static func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let chunkedHandler = Self.chunkedHandlerLock.withLock({ $0 }) {
            do {
                let result = try chunkedHandler(request)
                guard !stoppedLock.withLock({ $0 }) else { return }
                client?.urlProtocol(self, didReceive: result.response, cacheStoragePolicy: .notAllowed)
                for chunk in result.chunks {
                    if chunk.delaySeconds > 0 {
                        Thread.sleep(forTimeInterval: chunk.delaySeconds)
                    }
                    guard !stoppedLock.withLock({ $0 }) else { return }
                    client?.urlProtocol(self, didLoad: chunk.data)
                }
                guard !stoppedLock.withLock({ $0 }) else { return }
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                guard !stoppedLock.withLock({ $0 }) else { return }
                client?.urlProtocol(self, didFailWithError: error)
            }
            return
        }

        guard let handler = Self.handlerLock.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            guard !stoppedLock.withLock({ $0 }) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            guard !stoppedLock.withLock({ $0 }) else { return }
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        stoppedLock.withLock { $0 = true }
    }
}

private final class TgAsyncSignal: Sendable {
    private struct State: Sendable {
        var signaled = false
        var continuation: CheckedContinuation<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func signal() {
        let cont = state.withLock { st -> CheckedContinuation<Void, Never>? in
            st.signaled = true
            let current = st.continuation
            st.continuation = nil
            return current
        }
        cont?.resume()
    }

    func wait() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let immediate = state.withLock { st -> Bool in
                if st.signaled { return true }
                st.continuation = cont
                return false
            }
            if immediate {
                cont.resume()
            }
        }
    }
}

// MARK: - Telegram Module Unit Tests

final class TgTests: XCTestCase {
    override func tearDown() {
        TgMockURLProtocol.setHandler(nil)
        TgMockURLProtocol.setChunkedHandler(nil)
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "com.makima.relay.tg.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private func makeMessage(
        id: Int,
        chatId: Int = -1001,
        topicId: Int? = nil,
        groupedId: String? = nil,
        isOutgoing: Bool = false,
        isService: Bool = false,
        text: String = "msg",
        dateMs: Double = 1_765_700_000_000.0,
        media: TgMediaInfo? = nil
    ) -> TgMessageSummary {
        TgMessageSummary(
            id: id,
            chatId: chatId,
            topicId: topicId,
            groupedId: groupedId,
            isOutgoing: isOutgoing,
            isChannelPost: false,
            isService: isService,
            serviceText: isService ? "置顶了一条消息" : nil,
            isPinned: false,
            isEdited: false,
            isContentProtected: false,
            date: dateMs + Double(id * 1000),
            views: nil,
            forwards: nil,
            senderId: isOutgoing ? 1 : 2,
            senderName: isOutgoing ? "我" : "群友",
            senderRank: nil,
            senderAvatarUrl: nil,
            forwardFromName: nil,
            text: text,
            entities: [],
            replyTo: nil,
            media: media,
            inlineButtons: [],
            reactions: [],
            commentsCount: nil,
            canGetComments: false
        )
    }

    private func makeDialog(
        chatId: Int,
        peerType: String = "supergroup",
        title: String = "测试群",
        isPinned: Bool = false,
        unreadCount: Int = 0,
        lastReadIngoingId: Int = 0,
        lastMessage: TgMessageSummary? = nil
    ) -> TgDialogSummary {
        TgDialogSummary(
            chatId: chatId,
            peerType: peerType,
            title: title,
            username: nil,
            avatarUrl: nil,
            isSelf: false,
            isPinned: isPinned,
            isMuted: false,
            isArchived: false,
            isForum: false,
            isVerified: false,
            memberCount: 100,
            unreadCount: unreadCount,
            unreadMentionsCount: 0,
            lastReadIngoingId: lastReadIngoingId,
            lastReadOutgoingId: 0,
            draftText: nil,
            folderIds: [],
            lastMessage: lastMessage,
            updatedAt: lastMessage?.date ?? 1_765_700_000_000.0
        )
    }

    private func makeTestPNGData() throws -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 12))
        let img = renderer.image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 12, height: 12))
        }
        return try XCTUnwrap(img.pngData())
    }

    // MARK: - Home Tabs & Timeline Grouping

    func testHomeSectionHasFiveTabsIncludingTgMergedGamesAndSearch() {
        XCTAssertEqual(HomeSection.allCases, [.agent, .tavern, .tg, .games, .search])
        XCTAssertEqual(HomeSection.tg.title, "TG")
        XCTAssertEqual(HomeSection.games.title, "游戏")
        XCTAssertEqual(HomeSection.search.title, "搜索")
        XCTAssertEqual(GameModule.allCases, [.wuwa, .zzz, .silver])
    }

    func testTgTimelineGrouperMergesAlbumsAndInsertsDateHeaders() {
        let photoMedia = TgMediaInfo(
            kind: "photo",
            isPlayableVideo: false,
            needsRemux: false,
            isHevc: false,
            isRoundVideo: false,
            hasSpoiler: false,
            fileName: nil,
            mimeType: "image/jpeg",
            fileSize: 204800,
            width: 1280,
            height: 720,
            duration: nil,
            dcId: 5,
            stickerEmoji: nil,
            isAnimatedSticker: false,
            thumbUrl: "/api/tg/media/-1001/1?thumb=1",
            mediaUrl: "/api/tg/media/-1001/1",
            streamUrl: nil,
            remuxUrl: nil,
            webpage: nil,
            poll: nil
        )
        let videoMedia = TgMediaInfo(
            kind: "document",
            isPlayableVideo: true,
            needsRemux: true,
            isHevc: true,
            isRoundVideo: false,
            hasSpoiler: false,
            fileName: "episode_01_4k_hevc.mkv",
            mimeType: "video/x-matroska",
            fileSize: 1_760_936_591,
            width: 3840,
            height: 2160,
            duration: 2538,
            dcId: 5,
            stickerEmoji: nil,
            isAnimatedSticker: false,
            thumbUrl: "/api/tg/media/-1001/2?thumb=1",
            mediaUrl: nil,
            streamUrl: "/api/tg/stream/-1001/2",
            remuxUrl: "/api/tg/remux/-1001/2",
            webpage: nil,
            poll: nil
        )

        XCTAssertEqual(videoMedia.videoBadgeText, "42:18 · 1.64 GB · MKV")

        let rows = TgChatTimelineGrouper.buildRows(from: [
            makeMessage(id: 3, groupedId: nil, isService: true, text: "", media: nil),
            makeMessage(id: 1, groupedId: "99001", text: "合集标题", media: photoMedia),
            makeMessage(id: 2, groupedId: "99001", text: "", media: videoMedia),
        ])

        XCTAssertEqual(rows.count, 3)
        if case .dateHeader = rows[0] {} else { XCTFail("Expected leading dateHeader") }
        if case .album(_, let items) = rows[1] {
            XCTAssertEqual(items.map(\.id), [1, 2])
        } else {
            XCTFail("Expected grouped album row")
        }
        if case .service = rows[2] {} else { XCTFail("Expected trailing service pill") }
    }

    // MARK: - isHevc / Legacy ishevc Dual Compatibility

    func testTgMediaInfoDecodesCanonicalIsHevcAndLegacyIshevc() throws {
        let canonicalJSON = Data(#"{"kind":"video","isPlayableVideo":true,"needsRemux":false,"isHevc":true,"duration":125}"#.utf8)
        let canonical = try JSONDecoder().decode(TgMediaInfo.self, from: canonicalJSON)
        XCTAssertTrue(canonical.isHevc)
        XCTAssertTrue(canonical.ishevc)
        XCTAssertEqual(canonical.videoBadgeText, "02:05 · HEVC")

        let legacyJSON = Data(#"{"kind":"video","isPlayableVideo":true,"needsRemux":false,"ishevc":true}"#.utf8)
        let legacy = try JSONDecoder().decode(TgMediaInfo.self, from: legacyJSON)
        XCTAssertTrue(legacy.isHevc)
        XCTAssertTrue(legacy.ishevc)

        let reencoded = try JSONEncoder().encode(legacy)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        XCTAssertEqual(obj["isHevc"] as? Bool, true)
    }

    // MARK: - URLComponents + URLQueryItem Encoding (&, =, + injection prevention)

    func testQueryItemEncodingEscapesAmpersandEqualsAndPlus() throws {
        let baseURL = try XCTUnwrap(URL(string: "https://relay.example.com/sub"))

        let searchURL = try XCTUnwrap(TgStore.buildSearchDialogsURL(baseURL: baseURL, query: "C++ & a=b&evil=1"))
        let searchComps = try XCTUnwrap(URLComponents(url: searchURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(searchComps.path, "/sub/api/tg/dialogs/search")
        XCTAssertEqual(searchComps.queryItems?.count, 1)
        XCTAssertEqual(searchComps.queryItems?.first(where: { $0.name == "q" })?.value, "C++ & a=b&evil=1")
        let encodedSearchQuery = try XCTUnwrap(searchComps.percentEncodedQuery)
        XCTAssertTrue(encodedSearchQuery.contains("%2B%2B"), "Expected `+` to be encoded as %2B: \(encodedSearchQuery)")
        XCTAssertTrue(encodedSearchQuery.contains("%26"), "Expected `&` to be encoded as %26: \(encodedSearchQuery)")
        XCTAssertTrue(encodedSearchQuery.contains("%3D"), "Expected `=` to be encoded as %3D: \(encodedSearchQuery)")
        XCTAssertFalse(encodedSearchQuery.contains("+"), "Raw `+` must not leak unencoded into query: \(encodedSearchQuery)")

        let filteredURL = try XCTUnwrap(TgStore.buildFilteredMessagesURL(
            baseURL: baseURL,
            chatId: -1001,
            filter: "videos",
            query: "foo=bar&baz+1",
            offsetId: 55,
            limit: 42
        ))
        let filterComps = try XCTUnwrap(URLComponents(url: filteredURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(filterComps.queryItems?.first(where: { $0.name == "q" })?.value, "foo=bar&baz+1")
        XCTAssertEqual(filterComps.queryItems?.first(where: { $0.name == "filter" })?.value, "videos")
        XCTAssertEqual(filterComps.queryItems?.first(where: { $0.name == "offsetId" })?.value, "55")
        XCTAssertEqual(filterComps.queryItems?.first(where: { $0.name == "limit" })?.value, "42")

        let uploadURL = try XCTUnwrap(TgStore.buildUploadURL(
            baseURL: baseURL,
            chatId: -1001,
            caption: "1+1=2 & replyToMsgId=999&asDocument=0",
            replyToMsgId: 12,
            topicId: 7,
            asDocument: true
        ))
        let uploadComps = try XCTUnwrap(URLComponents(url: uploadURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(uploadComps.queryItems?.first(where: { $0.name == "caption" })?.value, "1+1=2 & replyToMsgId=999&asDocument=0")
        XCTAssertEqual(uploadComps.queryItems?.first(where: { $0.name == "replyToMsgId" })?.value, "12")
        XCTAssertEqual(uploadComps.queryItems?.first(where: { $0.name == "topicId" })?.value, "7")
        XCTAssertEqual(uploadComps.queryItems?.first(where: { $0.name == "asDocument" })?.value, "1")
        XCTAssertFalse(uploadURL.absoluteString.contains("token="))
    }

    // MARK: - Descending Shared Media Pagination (offsetId = last?.id)

    func testSharedMediaPaginationUsesLastItemIdForOlderPage() {
        let page1 = [
            makeMessage(id: 300),
            makeMessage(id: 200),
            makeMessage(id: 100),
        ]

        XCTAssertNil(TgSharedMediaPagination.nextPageOffsetId(for: page1, reset: true))
        XCTAssertEqual(TgSharedMediaPagination.nextPageOffsetId(for: page1, reset: false), 100)

        let page2Incoming = [
            makeMessage(id: 100), // duplicate boundary item
            makeMessage(id: 95),
            makeMessage(id: 50),
        ]
        let merged = TgSharedMediaPagination.mergePage(existing: page1, incoming: page2Incoming, reset: false)
        XCTAssertEqual(merged.items.map(\.id), [300, 200, 100, 95, 50])
        XCTAssertEqual(merged.appendedCount, 2)
        XCTAssertEqual(TgSharedMediaPagination.nextPageOffsetId(for: merged.items, reset: false), 50)
    }

    // MARK: - hasBootstrapped Guard & Automatic Bootstrap After Pairing

    @MainActor
    func testBootstrapIfNeededDoesNotLatchWhenAPIIsNilAndBootstrapsOncePaired() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = TgStore(userDefaults: defaults, registerCacheCoordinator: false)
        store.relayAPIProvider = { nil }

        await store.bootstrapIfNeeded()
        XCTAssertFalse(store.hasBootstrapped, "hasBootstrapped must stay false when api is nil")

        let callCount = OSAllocatedUnfairLock(initialState: 0)
        let capturedAuth = OSAllocatedUnfairLock<String?>(initialState: nil)
        let capturedURL = OSAllocatedUnfairLock<String?>(initialState: nil)

        TgMockURLProtocol.setHandler { req in
            callCount.withLock { $0 += 1 }
            capturedAuth.withLock { $0 = req.value(forHTTPHeaderField: "Authorization") }
            capturedURL.withLock { $0 = req.url?.absoluteString }
            let json = Data(#"""
            {"status":{"enabled":true,"state":"ready","hasCredentials":true},"folders":[],"dialogs":[]}
            """#.utf8)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, json)
        }

        let api = RelayAPI(
            baseURL: try XCTUnwrap(URL(string: "https://relay.example.com")),
            token: "primary-bearer-secret",
            session: TgMockURLProtocol.makeSession()
        )
        store.relayAPIProvider = { api }

        await store.bootstrapIfNeeded()
        XCTAssertTrue(store.hasBootstrapped)
        XCTAssertEqual(store.status?.state, "ready")
        XCTAssertEqual(capturedAuth.withLock { $0 }, "Bearer primary-bearer-secret")
        XCTAssertFalse(capturedURL.withLock { $0 }?.contains("token=") ?? true)
        XCTAssertEqual(callCount.withLock { $0 }, 1)

        // Second bootstrap call for same server should be a no-op
        await store.bootstrapIfNeeded()
        XCTAssertEqual(callCount.withLock { $0 }, 1)
    }

    // MARK: - loadMessages Incremental Merge

    func testMergeRefreshedMessagesPreservesScrolledUpOlderHistory() {
        let existing = [
            makeMessage(id: 10, text: "oldest"),
            makeMessage(id: 20, text: "older"),
            makeMessage(id: 30, text: "before-edit"),
            makeMessage(id: 40, text: "latest-old"),
        ]
        let incoming = [
            makeMessage(id: 30, text: "after-edit"),
            makeMessage(id: 40, text: "latest-old"),
            makeMessage(id: 50, text: "brand-new"),
        ]

        let merged = TgStore.mergeRefreshedMessages(existing: existing, incoming: incoming, replaceAll: false)
        XCTAssertTrue(merged.preservedOlderHistory)
        XCTAssertEqual(merged.messages.map(\.id), [10, 20, 30, 40, 50])
        XCTAssertEqual(merged.messages.first(where: { $0.id == 30 })?.text, "after-edit")

        // Unfetchable gap replaces cleanly instead of leaving silent holes
        let gapped = TgStore.mergeRefreshedMessages(
            existing: [makeMessage(id: 10), makeMessage(id: 20)],
            incoming: [makeMessage(id: 100), makeMessage(id: 101)],
            replaceAll: false
        )
        XCTAssertFalse(gapped.preservedOlderHistory)
        XCTAssertEqual(gapped.messages.map(\.id), [100, 101])
    }

    // MARK: - upsertIncomingMessage Deduplication & Active Chat Unread Guard

    @MainActor
    func testUpsertIncomingMessageDeduplicatesAndSkipsUnreadForActiveChat() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = TgStore(userDefaults: defaults, registerCacheCoordinator: false)
        let chatA = -10010
        let chatB = -10020
        store.dialogs = [
            makeDialog(chatId: chatA, title: "Chat A", unreadCount: 0),
            makeDialog(chatId: chatB, title: "Chat B", unreadCount: 0),
        ]
        store.messagesByThread[TgStore.threadKey(chatId: chatA)] = []

        // First incoming message in inactive chat A -> unread becomes 1
        let m101 = makeMessage(id: 101, chatId: chatA, isOutgoing: false, text: "hello")
        store.upsertIncomingMessage(m101)
        XCTAssertEqual(store.dialog(for: chatA)?.unreadCount, 1)
        XCTAssertEqual(store.messagesByThread[TgStore.threadKey(chatId: chatA)]?.map(\.id), [101])

        // Duplicate delivery of the exact same message ID -> unread stays 1, no duplicate row
        store.upsertIncomingMessage(m101)
        XCTAssertEqual(store.dialog(for: chatA)?.unreadCount, 1)
        XCTAssertEqual(store.messagesByThread[TgStore.threadKey(chatId: chatA)]?.map(\.id), [101])

        // Outgoing message does not increment unread
        let m102 = makeMessage(id: 102, chatId: chatA, isOutgoing: true, text: "reply")
        store.upsertIncomingMessage(m102)
        XCTAssertEqual(store.dialog(for: chatA)?.unreadCount, 1)

        // Open chat A as the active thread: new incoming message must NOT increment unread
        store.setActiveThread(chatId: chatA, topicId: nil)
        let m103 = makeMessage(id: 103, chatId: chatA, isOutgoing: false, text: "while reading")
        store.upsertIncomingMessage(m103)
        XCTAssertEqual(store.dialog(for: chatA)?.unreadCount, 0)
        XCTAssertEqual(store.dialog(for: chatA)?.lastMessage?.id, 103)

        // Incoming message for inactive chat B still increments unread once (and dedupes on repeat)
        let b201 = makeMessage(id: 201, chatId: chatB, isOutgoing: false, text: "ping B")
        store.upsertIncomingMessage(b201)
        store.upsertIncomingMessage(b201)
        XCTAssertEqual(store.dialog(for: chatB)?.unreadCount, 1)
    }

    // MARK: - Short-Lived Scoped Media Ticket (?sig=) Without Main Token Leakage

    @MainActor
    func testResolvedStreamURLUsesScopedSigTicketCachesRefreshesAndNeverLeaksMainToken() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = TgStore(userDefaults: defaults, registerCacheCoordinator: false)
        let mainToken = "super-secret-relay-token"
        let t0 = Date(timeIntervalSince1970: 1_770_000_000)
        let expiresAtMs = (t0.timeIntervalSince1970 + 180) * 1000.0

        let ticketCalls = OSAllocatedUnfairLock(initialState: 0)
        let capturedBodies = OSAllocatedUnfairLock<[Data]>(initialState: [])
        let capturedAuthHeaders = OSAllocatedUnfairLock<[String?]>(initialState: [])

        TgMockURLProtocol.setHandler { req in
            let idx = ticketCalls.withLock { count -> Int in
                count += 1
                return count
            }
            capturedBodies.withLock { $0.append(TgMockURLProtocol.readBody(from: req)) }
            capturedAuthHeaders.withLock { $0.append(req.value(forHTTPHeaderField: "Authorization")) }

            let sig = "scoped_hmac_sig_v\(idx)"
            let exp = idx == 1 ? expiresAtMs : ((t0.timeIntervalSince1970 + 360) * 1000.0)
            let payload = Data(#"{"ok":true,"sig":"\#(sig)","scope":"tg:media:-10099:777","expiresAt":\#(exp)}"#.utf8)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, payload)
        }

        let api = RelayAPI(
            baseURL: try XCTUnwrap(URL(string: "https://relay.example.com")),
            token: mainToken,
            session: TgMockURLProtocol.makeSession()
        )
        store.relayAPIProvider = { api }

        // 1. Direct stream fetches ticket & uses ?sig= without ?token=
        let streamURL = try await store.resolvedStreamURL(chatId: -10099, messageId: 777, forceRemux: false, now: t0)
        XCTAssertEqual(streamURL.path, "/api/tg/stream/-10099/777")
        let streamComps = try XCTUnwrap(URLComponents(url: streamURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(streamComps.queryItems?.first(where: { $0.name == "sig" })?.value, "scoped_hmac_sig_v1")
        XCTAssertNil(streamComps.queryItems?.first(where: { $0.name == "token" }))
        XCTAssertFalse(streamURL.absoluteString.contains(mainToken))
        XCTAssertEqual(capturedAuthHeaders.withLock { $0.first ?? nil }, "Bearer \(mainToken)")

        // Verify exact POST /api/tg/media-ticket JSON body contract: {"chatId": "<string>", "msgId": <int>}
        let bodyData = try XCTUnwrap(capturedBodies.withLock { $0.first })
        let bodyObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        XCTAssertEqual(bodyObj["chatId"] as? String, "-10099")
        XCTAssertEqual(bodyObj["msgId"] as? Int, 777)

        // 2. Remux seek within valid ticket window reuses cached sig (no extra POST)
        let remuxURL = try await store.resolvedStreamURL(
            chatId: -10099,
            messageId: 777,
            forceRemux: true,
            startSeconds: 42.5,
            now: t0.addingTimeInterval(20)
        )
        XCTAssertEqual(ticketCalls.withLock { $0 }, 1)
        let remuxComps = try XCTUnwrap(URLComponents(url: remuxURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(remuxComps.path, "/api/tg/remux/-10099/777")
        XCTAssertEqual(remuxComps.queryItems?.first(where: { $0.name == "start" })?.value, "42.50")
        XCTAssertEqual(remuxComps.queryItems?.first(where: { $0.name == "sig" })?.value, "scoped_hmac_sig_v1")
        XCTAssertFalse(remuxURL.absoluteString.contains(mainToken))

        // 3. Approaching expiresAt (within 30s refresh window) automatically mints fresh ticket
        let refreshedURL = try await store.resolvedStreamURL(
            chatId: -10099,
            messageId: 777,
            forceRemux: false,
            now: t0.addingTimeInterval(165)
        )
        XCTAssertEqual(ticketCalls.withLock { $0 }, 2)
        let refreshedComps = try XCTUnwrap(URLComponents(url: refreshedURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(refreshedComps.queryItems?.first(where: { $0.name == "sig" })?.value, "scoped_hmac_sig_v2")

        // 4. Download / small-media URLRequests carry Bearer header and never ?token=
        let dlReq = try XCTUnwrap(store.authorizedMediaDownloadRequest(chatId: -10099, messageId: 777, forceRemux: false))
        XCTAssertEqual(dlReq.value(forHTTPHeaderField: "Authorization"), "Bearer \(mainToken)")
        XCTAssertFalse(dlReq.url?.absoluteString.contains("token=") ?? true)

        let smallReq = try XCTUnwrap(store.authorizedSmallMediaRequest(chatId: -10099, messageId: 777, thumb: true))
        XCTAssertEqual(smallReq.value(forHTTPHeaderField: "Authorization"), "Bearer \(mainToken)")
        XCTAssertEqual(smallReq.url?.absoluteString, "https://relay.example.com/api/tg/media/-10099/777?thumb=1")

        // 5. Loopback empty-token fallback works cleanly without ?token= or ?sig=
        let loopbackAPI = RelayAPI(
            baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:18661")),
            token: "",
            session: TgMockURLProtocol.makeSession()
        )
        store.relayAPIProvider = { loopbackAPI }
        let plainURL = try await store.resolvedStreamURL(chatId: -10099, messageId: 777, forceRemux: false, now: t0)
        XCTAssertEqual(plainURL.absoluteString, "http://127.0.0.1:18661/api/tg/stream/-10099/777")
    }

    // MARK: - Playback Resume Persistence & True LRU Eviction by updatedAt

    @MainActor
    func testTgStorePlaybackResumePersistenceAndAutoClearNearEnd() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = TgStore(userDefaults: defaults, registerCacheCoordinator: false)
        store.savePlaybackPosition(chatId: -10088, messageId: 501, seconds: 1420, duration: 3600)
        XCTAssertEqual(store.savedPosition(chatId: -10088, messageId: 501), 1420, accuracy: 0.01)

        // Watching to within last 4s clears resume marker cleanly
        store.savePlaybackPosition(chatId: -10088, messageId: 501, seconds: 3598, duration: 3600)
        XCTAssertEqual(store.savedPosition(chatId: -10088, messageId: 501), 0)
    }

    @MainActor
    func testPlaybackPositionEvictsLeastRecentlyUpdatedEntry() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = TgStore(userDefaults: defaults, maxPlaybackEntries: 3, registerCacheCoordinator: false)
        let base = Date(timeIntervalSince1970: 1_770_000_000)

        store.savePlaybackPosition(chatId: 1, messageId: 1, seconds: 10, duration: 300, now: base.addingTimeInterval(100))
        store.savePlaybackPosition(chatId: 1, messageId: 2, seconds: 20, duration: 300, now: base.addingTimeInterval(200))
        store.savePlaybackPosition(chatId: 1, messageId: 3, seconds: 30, duration: 300, now: base.addingTimeInterval(300))

        // Refresh entry (1,1) so entry (1,2) becomes the oldest by updatedAt
        store.savePlaybackPosition(chatId: 1, messageId: 1, seconds: 45, duration: 300, now: base.addingTimeInterval(400))

        // Adding a 4th entry must evict (1,2) deterministically
        store.savePlaybackPosition(chatId: 1, messageId: 4, seconds: 50, duration: 300, now: base.addingTimeInterval(500))

        XCTAssertEqual(store.playbackPositions.count, 3)
        XCTAssertEqual(store.savedPosition(chatId: 1, messageId: 2), 0, "Oldest entry by updatedAt should be evicted")
        XCTAssertEqual(store.savedPosition(chatId: 1, messageId: 1), 45, accuracy: 0.01)
        XCTAssertEqual(store.savedPosition(chatId: 1, messageId: 3), 30, accuracy: 0.01)
        XCTAssertEqual(store.savedPosition(chatId: 1, messageId: 4), 50, accuracy: 0.01)
    }

    // MARK: - TgImageCache Bearer Auth & clear() Generation Write-Back Guard

    func testTgImageCacheUsesBearerHeaderAndClearPreventsStaleWriteBack() async throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("TgImageCacheTests-\(UUID().uuidString)", isDirectory: true)
        let imgDir = tmpRoot.appendingPathComponent("images", isDirectory: true)
        let fileDir = tmpRoot.appendingPathComponent("files", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let diskCache = SharedImageDiskCache(
            directoryName: "unused",
            customDirectory: imgDir,
            memoryCountLimit: 32,
            memoryCostLimit: 16 * 1024 * 1024,
            diskByteLimit: 1024 * 1024
        )
        let fileCache = TgMediaFileCache(customDirectory: fileDir, diskByteLimit: 1024 * 1024)
        let imageCache = TgImageCache(diskCache: diskCache, fileCache: fileCache)

        let pngData = try makeTestPNGData()
        let started = TgAsyncSignal()
        let releaseGate = DispatchSemaphore(value: 0)
        let capturedHeader = OSAllocatedUnfairLock<String?>(initialState: nil)
        let capturedURL = OSAllocatedUnfairLock<String?>(initialState: nil)

        TgMockURLProtocol.setHandler { req in
            capturedHeader.withLock { $0 = req.value(forHTTPHeaderField: "Authorization") }
            capturedURL.withLock { $0 = req.url?.absoluteString }
            started.signal()
            TgMockURLProtocol.waitForGate(releaseGate, timeout: 5)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!
            return (resp, pngData)
        }

        let api = RelayAPI(
            baseURL: try XCTUnwrap(URL(string: "https://relay.example.com")),
            token: "img-secret-tok",
            session: TgMockURLProtocol.makeSession()
        )

        let fetchTask = Task {
            await imageCache.image(relativePath: "/api/tg/media/-1001/9?thumb=1", api: api)
        }

        await started.wait()
        // Trigger logout / clear while the fetch is still in flight
        await imageCache.clear()
        releaseGate.signal()
        _ = await fetchTask.value

        XCTAssertEqual(capturedHeader.withLock { $0 }, "Bearer img-secret-tok")
        XCTAssertFalse(capturedURL.withLock { $0 }?.contains("token=") ?? true)
        XCTAssertNil(imageCache.cachedImage(relativePath: "/api/tg/media/-1001/9?thumb=1", api: api))
        let diskBytes = await imageCache.diskUsageBytes()
        XCTAssertEqual(diskBytes, 0, "Stale in-flight image must not be written back after clear()")
    }

    // MARK: - TgMediaFileCache Disk Quota LRU Eviction

    func testTgMediaFileCacheEnforcesDiskQuotaLRU() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TgMediaFileCacheTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fileCache = TgMediaFileCache(
            customDirectory: tmpDir,
            diskByteLimit: 2048,
            pruneTargetRatio: 0.50
        )

        let payload = Data(repeating: 0xAB, count: 1000)
        let f1 = try await fileCache.storeFile(data: payload, forKey: "old-video", fileExtension: "mp4")
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -300)],
            ofItemAtPath: f1.path
        )
        let f2 = try await fileCache.storeFile(data: payload, forKey: "mid-video", fileExtension: "mp4")
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -100)],
            ofItemAtPath: f2.path
        )
        let f3 = try await fileCache.storeFile(data: payload, forKey: "new-video", fileExtension: "mp4")

        let usage = await fileCache.diskUsageBytes()
        XCTAssertLessThanOrEqual(usage, 2048)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f1.path), "Oldest file should be evicted by LRU quota")
        XCTAssertTrue(FileManager.default.fileExists(atPath: f3.path), "Newest file should remain cached")
    }

    func testTgMediaFileCacheClearCancelsInFlightDownloadAndLeavesEmptyDisk() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TgMediaFileCancelTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fileCache = TgMediaFileCache(customDirectory: tmpDir, diskByteLimit: 1024 * 1024)
        let started = TgAsyncSignal()
        let releaseGate = DispatchSemaphore(value: 0)
        let payload = Data(repeating: 0x33, count: 4096)

        TgMockURLProtocol.setHandler { req in
            started.signal()
            TgMockURLProtocol.waitForGate(releaseGate, timeout: 5)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "video/mp4"])!
            return (resp, payload)
        }

        let session = TgMockURLProtocol.makeSession()
        var req = URLRequest(url: try XCTUnwrap(URL(string: "https://relay.example.com/api/tg/stream/-1001/88")))
        req.setValue("Bearer dl-secret", forHTTPHeaderField: "Authorization")
        let downloadRequest = req

        let dlTask = Task<URL, Error> {
            try await fileCache.downloadTemporaryMedia(
                request: downloadRequest,
                session: session,
                expectedBytes: Double(payload.count),
                fileExtension: "mp4"
            )
        }

        await started.wait()
        await fileCache.clear()
        releaseGate.signal()

        do {
            let unexpectedURL = try await dlTask.value
            try? FileManager.default.removeItem(at: unexpectedURL)
            XCTFail("Expected in-flight download to be cancelled on clear()")
        } catch {
            // Expected cancellation (CancellationError or URLError.cancelled)
        }

        let activeCount = await fileCache.activeDownloadCount()
        let usage = await fileCache.diskUsageBytes()
        XCTAssertEqual(activeCount, 0)
        XCTAssertEqual(usage, 0)
    }

    // MARK: - Streaming Multipart Upload File Assembly (Anti-OOM + Header Sanitization)

    func testAssembleMultipartTempFileStreamsPayloadAndSanitizesHeaders() async throws {
        let sourceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("tg_src_\(UUID().uuidString).mp4")
        let payload = Data(repeating: 0x5A, count: 600 * 1024) // > 1 chunk (512 KB) to exercise multi-chunk streaming
        try payload.write(to: sourceURL)
        defer { try? FileManager.default.removeItem(at: sourceURL) }

        let boundary = "RelayTgTestBoundary"
        let assembled = try await TgStore.assembleMultipartTempFile(
            sourceFileURL: sourceURL,
            boundary: boundary,
            fileName: "clip\"\r\nX-Injected: yes.mp4",
            mimeType: "video/mp4\r\nX-Evil: 1"
        )
        defer { try? FileManager.default.removeItem(at: assembled.tempURL) }

        let data = try Data(contentsOf: assembled.tempURL)
        XCTAssertEqual(Int64(data.count), assembled.contentLength)
        let prefixText = String(decoding: data.prefix(256), as: UTF8.self)
        XCTAssertTrue(prefixText.contains("--\(boundary)\r\n"))
        XCTAssertTrue(prefixText.contains("filename=\"clip_X-Injected: yes.mp4\""))
        XCTAssertTrue(prefixText.contains("Content-Type: application/octet-stream\r\n\r\n"))
        XCTAssertFalse(prefixText.contains("X-Evil"))

        let suffixText = String(decoding: data.suffix(64), as: UTF8.self)
        XCTAssertTrue(suffixText.hasSuffix("\r\n--\(boundary)--\r\n"))
        XCTAssertTrue(data.range(of: payload) != nil)
    }

    // MARK: - Video Player Speed Formatter, Throughput EMA & Gesture State Machine

    func testRelayNetworkSpeedFormatterFormatsBytesKilobytesMegabytesAndInvalidInputs() {
        XCTAssertEqual(RelayNetworkSpeedFormatter.format(bytesPerSecond: 0), "0 B/s")
        XCTAssertEqual(RelayNetworkSpeedFormatter.format(bytesPerSecond: -512), "0 B/s")
        XCTAssertEqual(RelayNetworkSpeedFormatter.format(bytesPerSecond: .nan), "0 B/s")
        XCTAssertEqual(RelayNetworkSpeedFormatter.format(bytesPerSecond: .infinity), "0 B/s")
        XCTAssertNil(RelayNetworkSpeedFormatter.formatOptional(bytesPerSecond: nil))
        XCTAssertNil(RelayNetworkSpeedFormatter.formatOptional(bytesPerSecond: 0.4))

        XCTAssertEqual(RelayNetworkSpeedFormatter.format(bytesPerSecond: 512), "512 B/s")
        XCTAssertEqual(RelayNetworkSpeedFormatter.format(bytesPerSecond: 1023.8), "1.0 KB/s")
        XCTAssertEqual(RelayNetworkSpeedFormatter.format(bytesPerSecond: 5.5 * 1024), "5.5 KB/s")
        XCTAssertEqual(RelayNetworkSpeedFormatter.format(bytesPerSecond: 420 * 1024), "420 KB/s")
        XCTAssertEqual(RelayNetworkSpeedFormatter.format(bytesPerSecond: 1023.8 * 1024), "1.0 MB/s")
        XCTAssertEqual(RelayNetworkSpeedFormatter.format(bytesPerSecond: 3.6 * 1024 * 1024), "3.6 MB/s")
        XCTAssertEqual(RelayNetworkSpeedFormatter.format(bytesPerSecond: 1.25 * 1024 * 1024 * 1024), "1.25 GB/s")
        XCTAssertEqual(RelayNetworkSpeedFormatter.formatOptional(bytesPerSecond: 680 * 1024), "680 KB/s")
    }

    func testRelayAccessLogSnapshotAggregatesMultipleEventsAndIgnoresNegativeValues() {
        let snapshot = RelayAccessLogSnapshot.aggregate(events: [
            (bytesTransferred: -1, observedBitrate: -1),
            (bytesTransferred: 250_000, observedBitrate: 4_000_000),
            (bytesTransferred: 750_000, observedBitrate: .nan),
            (bytesTransferred: 500_000, observedBitrate: 12_000_000),
        ])
        XCTAssertEqual(snapshot.totalBytesTransferred, 1_500_000)
        XCTAssertEqual(snapshot.latestObservedBitrate, 12_000_000)

        let empty = RelayAccessLogSnapshot.aggregate(events: [])
        XCTAssertEqual(empty.totalBytesTransferred, 0)
        XCTAssertNil(empty.latestObservedBitrate)
    }

    func testRelayThroughputEstimatorComputesSmoothedDeltaSpeedFallbackAndStallZeroing() {
        var estimator = RelayThroughputEstimator(
            smoothingAlpha: 0.4,
            minSampleInterval: 0.2,
            stallTimeout: 2.0
        )

        // 1. First sample without transfer falls back gently to observedBitrate / 8 (8 Mbps -> 1 MB/s)
        let s0 = estimator.record(totalBytes: 0, at: 10.0, observedBitrateFallback: 8_000_000)
        XCTAssertEqual(s0, 1_000_000, accuracy: 0.5)

        // 2. Sub-threshold dt (< 0.2s) ignores noisy spike and holds previous value
        let tooSoon = estimator.record(totalBytes: 100_000, at: 10.05)
        XCTAssertEqual(tooSoon, 1_000_000, accuracy: 0.5)

        // 3. First real transfer delta (500 KB over 0.5s -> 1,000,000 B/s)
        let s1 = estimator.record(totalBytes: 500_000, at: 10.5)
        XCTAssertEqual(s1, 1_000_000, accuracy: 0.5)

        // 4. Next delta (+1,000,000 B over 0.5s -> instant 2,000,000 B/s; EMA = 0.4 * 2M + 0.6 * 1M = 1.4M)
        let s2 = estimator.record(totalBytes: 1_500_000, at: 11.0)
        XCTAssertEqual(s2, 1_400_000, accuracy: 1.0)

        // 5. Short gap with 0 delta decays gently instead of freezing stale speed
        let decayed = estimator.record(totalBytes: 1_500_000, at: 11.5, observedBitrateFallback: 16_000_000)
        XCTAssertEqual(decayed, 1_400_000 * 0.55, accuracy: 1.0)

        // 6. Stall exceeding stallTimeout (2.0s since last transfer at t=11.0) zeros cleanly
        let stalled = estimator.record(totalBytes: 1_500_000, at: 13.1, observedBitrateFallback: 16_000_000)
        XCTAssertEqual(stalled, 0, accuracy: 0.01)

        // 7. Stream switch / counter drop resets baseline cleanly without negative underflow
        let afterSwitch = estimator.record(totalBytes: 20_000, at: 13.6)
        XCTAssertEqual(afterSwitch, 0, accuracy: 0.01)
        let afterSwitchDelta = estimator.record(totalBytes: 220_000, at: 14.1)
        XCTAssertEqual(afterSwitchDelta, 400_000, accuracy: 1.0)
    }

    func testRelayVideoGestureStateMachineSeparatesShortTapFromTrueLongPressAndRestoresRate() {
        var machine = RelayVideoGestureStateMachine(isControlsVisible: true)
        let origin = CGPoint(x: 180, y: 240)

        // 1. Touch down at 0ms MUST NOT trigger 2x speed
        let down = machine.beginPress(at: origin, timestamp: 1.00)
        XCTAssertEqual(down, .none)
        XCTAssertFalse(machine.isLongPressSpeeding)

        // 2. Short tap (< 0.35s) toggles HUD controls and NEVER enters 2x
        let mid = machine.updatePress(at: CGPoint(x: 183, y: 242), timestamp: 1.18, isPlaying: true, selectedRate: 1.0)
        XCTAssertEqual(mid, .none)
        XCTAssertFalse(machine.isLongPressSpeeding)

        let upShort = machine.endPress(at: CGPoint(x: 183, y: 242), timestamp: 1.22)
        XCTAssertEqual(upShort, .toggleControls(visible: false))
        XCTAssertFalse(machine.isLongPressSpeeding)
        XCTAssertFalse(machine.isControlsVisible)

        // Second short tap wakes HUD back up
        machine.beginPress(at: origin, timestamp: 2.00)
        let upWake = machine.endPress(at: origin, timestamp: 2.12)
        XCTAssertEqual(upWake, .toggleControls(visible: true))
        XCTAssertTrue(machine.isControlsVisible)

        // 3. True long press (>= 0.35s, movement < 14pt) enters 2.0x and restores custom selectedRate on release
        machine.beginPress(at: origin, timestamp: 3.00)
        XCTAssertEqual(
            machine.updatePress(at: CGPoint(x: 186, y: 244), timestamp: 3.30, isPlaying: true, selectedRate: 1.25),
            .none
        )
        let boosted = machine.updatePress(at: CGPoint(x: 186, y: 244), timestamp: 3.35, isPlaying: true, selectedRate: 1.25)
        XCTAssertEqual(boosted, .startLongPressBoost(rate: 2.0))
        XCTAssertTrue(machine.isLongPressSpeeding)
        XCTAssertEqual(machine.activeBoostRate, 2.0)

        let released = machine.endPress(at: CGPoint(x: 186, y: 244), timestamp: 4.10)
        XCTAssertEqual(released, .endLongPressBoost(restoreRate: 1.25, shouldResumePlaying: true))
        XCTAssertFalse(machine.isLongPressSpeeding)
        XCTAssertTrue(machine.isControlsVisible, "Releasing long press must not toggle HUD visibility")

        // 4. Base rate >= 2.0x escalates to 3.0x on long press and restores 2.0x on cancel/release
        machine.beginPress(at: origin, timestamp: 5.00)
        let boosted3x = machine.updatePress(at: origin, timestamp: 5.40, isPlaying: true, selectedRate: 2.0)
        XCTAssertEqual(boosted3x, .startLongPressBoost(rate: 3.0))
        let cancelled = machine.cancelPress()
        XCTAssertEqual(cancelled, .endLongPressBoost(restoreRate: 2.0, shouldResumePlaying: true))
        XCTAssertFalse(machine.isLongPressSpeeding)

        // 5. Finger drag >= 14pt disqualifies long press even after 0.35s
        machine.beginPress(at: origin, timestamp: 6.00)
        XCTAssertEqual(
            machine.updatePress(at: CGPoint(x: 200, y: 240), timestamp: 6.15, isPlaying: true, selectedRate: 1.0),
            .none
        )
        XCTAssertEqual(
            machine.updatePress(at: CGPoint(x: 202, y: 240), timestamp: 6.60, isPlaying: true, selectedRate: 1.0),
            .none
        )
        XCTAssertFalse(machine.isLongPressSpeeding)
        XCTAssertEqual(machine.endPress(at: CGPoint(x: 202, y: 240), timestamp: 6.70), .none)

        // 6. Paused video must NOT accidentally start playing on long press
        machine.beginPress(at: origin, timestamp: 7.00)
        let pausedHold = machine.updatePress(at: origin, timestamp: 7.50, isPlaying: false, selectedRate: 1.0)
        XCTAssertEqual(pausedHold, .none)
        XCTAssertFalse(machine.isLongPressSpeeding)
        XCTAssertEqual(machine.endPress(at: origin, timestamp: 7.60), .none)
    }

    func testTgMediaFileCacheDownloadTemporaryMediaReportsProgressAndRealtimeSpeed() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TgMediaDownloadSpeedTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fileCache = TgMediaFileCache(customDirectory: tmpDir, diskByteLimit: 4 * 1024 * 1024)
        let chunkA = Data(repeating: 0x11, count: 64 * 1024)
        let chunkB = Data(repeating: 0x22, count: 64 * 1024)
        let totalLength = chunkA.count + chunkB.count

        TgMockURLProtocol.setChunkedHandler { req in
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: [
                    "Content-Type": "video/mp4",
                    "Content-Length": "\(totalLength)",
                ]
            )!
            return TgMockURLProtocol.ChunkedResponse(
                response: resp,
                chunks: [
                    (data: chunkA, delaySeconds: 0.16),
                    (data: chunkB, delaySeconds: 0.16),
                ]
            )
        }

        let session = TgMockURLProtocol.makeSession()
        let request = URLRequest(url: try XCTUnwrap(URL(string: "https://relay.example.com/api/tg/stream/-1001/99")))
        let legacyFractions = OSAllocatedUnfairLock<[Double]>(initialState: [])
        let progressSnapshots = OSAllocatedUnfairLock<[TgMediaDownloadProgress]>(initialState: [])

        let localURL = try await fileCache.downloadTemporaryMedia(
            request: request,
            session: session,
            expectedBytes: Double(totalLength),
            fileExtension: "mp4",
            onProgress: { fraction in
                legacyFractions.withLock { $0.append(fraction) }
            },
            onProgressUpdate: { update in
                progressSnapshots.withLock { $0.append(update) }
            }
        )
        defer { try? FileManager.default.removeItem(at: localURL) }

        let savedData = try Data(contentsOf: localURL)
        XCTAssertEqual(savedData.count, totalLength)

        let fractions = legacyFractions.withLock { $0 }
        let snapshots = progressSnapshots.withLock { $0 }
        XCTAssertFalse(fractions.isEmpty, "Legacy onProgress callback should remain supported")
        XCTAssertFalse(snapshots.isEmpty, "Structured onProgressUpdate callback should emit progress updates")
        XCTAssertTrue(
            snapshots.contains(where: { $0.bytesPerSecond > 0 && $0.bytesWritten > 0 }),
            "Expected at least one progress update with positive real-time download speed: \(snapshots)"
        )
        await fileCache.releaseLease(for: localURL)
    }

    // MARK: - Unified Safe URL Router (Prevents SFSafariViewController Non-HTTP(S) Crashes)

    func testTgURLRouterClassifiesHTTPTelegramWhitelistAndRejectsUnsafeSchemes() throws {
        let httpURL = try XCTUnwrap(URL(string: "http://example.com/path?a=1"))
        let httpsURL = try XCTUnwrap(URL(string: "https://t.me/relay_official"))
        XCTAssertEqual(TgURLRouter.route("http://example.com/path?a=1"), .safari(httpURL))
        XCTAssertEqual(TgURLRouter.route("https://t.me/relay_official"), .safari(httpsURL))
        XCTAssertTrue(TgURLRouter.isHTTPURL(httpURL))
        XCTAssertTrue(TgURLRouter.isHTTPURL(httpsURL))

        // HTTP(S) without host must be rejected
        if case .unsupported = TgURLRouter.route("https://") {} else {
            XCTFail("Expected https:// without host to be unsupported")
        }

        // Whitelisted tg:// deep links route to externalApp
        let resolveURL = try XCTUnwrap(URL(string: "tg://resolve?domain=telegram"))
        XCTAssertEqual(TgURLRouter.route("tg://resolve?domain=telegram"), .externalApp(resolveURL))
        XCTAssertFalse(TgURLRouter.isHTTPURL(resolveURL))

        let joinURL = try XCTUnwrap(URL(string: "tg://join?invite=abc123"))
        XCTAssertEqual(TgURLRouter.route("tg://join?invite=abc123"), .externalApp(joinURL))

        // tg://login requires a non-empty token query parameter
        let validQR = try XCTUnwrap(URL(string: "tg://login?token=AQIDBAUG"))
        XCTAssertEqual(TgURLRouter.route("tg://login?token=AQIDBAUG"), .externalApp(validQR))
        XCTAssertEqual(TgURLRouter.validatedQRLoginURL(from: "tg://login?token=AQIDBAUG"), validQR)
        XCTAssertNil(TgURLRouter.validatedQRLoginURL(from: "tg://login"))
        XCTAssertNil(TgURLRouter.validatedQRLoginURL(from: "tg://login?token="))
        XCTAssertNil(TgURLRouter.validatedQRLoginURL(from: "https://example.com/?token=abc"))
        if case .unsupported = TgURLRouter.route("tg://login") {} else {
            XCTFail("Expected tg://login without token to be unsupported")
        }

        // Unsafe / unknown schemes & non-whitelisted tg:// actions must be rejected
        for unsafe in [
            "javascript:alert(1)",
            "file:///etc/passwd",
            "data:text/html,<h1>x</h1>",
            "tg://",
            "tg://unknown_action?foo=bar",
            "   ",
        ] {
            if case .unsupported = TgURLRouter.route(unsafe) {
                // expected
            } else {
                XCTFail("Expected \(unsafe) to be routed as .unsupported")
            }
        }
    }

    // MARK: - TgStore.resetState() & Server Scope Isolation

    @MainActor
    func testTgStoreResetStateClearsSessionStateStopsPiPAndBumpsGeneration() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = TgStore(userDefaults: defaults, registerCacheCoordinator: false)
        let videoMedia = TgMediaInfo(kind: "video", isPlayableVideo: true, duration: 120)
        let videoTarget = TgPlayingVideoTarget(
            chatId: -1001,
            messageId: 42,
            title: "clip",
            senderName: "Tester",
            media: videoMedia
        )
        let pipCoord = RelayAetherPlaybackCoordinator()
        store.hostPiPPlayer(pipCoord, target: videoTarget)

        store.status = TgStatus(state: "ready", hasCredentials: true)
        store.folders = [TgFolder(id: 1, title: "Work", emoticon: nil, unreadCount: 3)]
        store.dialogs = [makeDialog(chatId: -1001, title: "Channel", unreadCount: 2)]
        store.messagesByThread["-1001:0"] = [makeMessage(id: 42, chatId: -1001)]
        store.hasMoreByThread["-1001:0"] = true
        store.loadingThreads = ["-1001:0"]
        store.loadingOlderThreads = ["-1001:0"]
        store.topicsByChat[-1001] = [
            TgForumTopic(
                id: 1,
                chatId: -1001,
                title: "General",
                iconColor: 0,
                iconEmoji: nil,
                unreadCount: 0,
                isPinned: false,
                isClosed: false,
                isGeneral: true,
                lastMessage: nil
            )
        ]
        store.draftsByThread["-1001:0"] = "unsent draft"
        store.pendingCallbackButtons = ["-1001:42:btn"]
        store.activeVideo = videoTarget
        store.hasBootstrapped = true
        store.errorMessage = "stale error"
        store.activeChatId = -1001
        store.activeTopicId = 1

        let genBefore = store.sessionGeneration
        store.resetState()

        XCTAssertGreaterThan(store.sessionGeneration, genBefore)
        XCTAssertNil(store.status)
        XCTAssertTrue(store.folders.isEmpty)
        XCTAssertTrue(store.dialogs.isEmpty)
        XCTAssertTrue(store.messagesByThread.isEmpty)
        XCTAssertTrue(store.hasMoreByThread.isEmpty)
        XCTAssertTrue(store.loadingThreads.isEmpty)
        XCTAssertTrue(store.loadingOlderThreads.isEmpty)
        XCTAssertTrue(store.topicsByChat.isEmpty)
        XCTAssertTrue(store.draftsByThread.isEmpty)
        XCTAssertTrue(store.pendingCallbackButtons.isEmpty)
        XCTAssertNil(store.activeVideo)
        XCTAssertNil(store.activePiPCoordinator)
        XCTAssertNil(store.activePiPTarget)
        XCTAssertFalse(store.hasBootstrapped)
        XCTAssertNil(store.errorMessage)
        XCTAssertNil(store.activeChatId)
        XCTAssertNil(store.activeTopicId)
    }

    // MARK: - POSIX Locale Formatting for Remux startSeconds

    func testBuildPlaybackURLFormatsStartSecondsInPOSIXLocaleWithoutComma() throws {
        let baseURL = try XCTUnwrap(URL(string: "https://relay.example.com"))
        let url = try XCTUnwrap(TgStore.buildPlaybackURL(
            baseURL: baseURL,
            chatId: -100123,
            messageId: 77,
            forceRemux: true,
            startSeconds: 1234.56,
            sig: "ticket_sig"
        ))

        let comps = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let startValue = try XCTUnwrap(comps.queryItems?.first(where: { $0.name == "start" })?.value)
        XCTAssertEqual(startValue, "1234.56")
        XCTAssertFalse(startValue.contains(","), "start query parameter must never contain locale comma separator")
        XCTAssertFalse(url.absoluteString.contains(","), "Playback URL must never contain raw comma separator")
        XCTAssertFalse(url.absoluteString.contains("%2C"), "Playback URL must never contain encoded comma separator")
    }

    // MARK: - removeMessagesLocally Channel Scope Guard & lastMessage Fallback

    @MainActor
    func testRemoveMessagesLocallySkipsChannelsWhenUnscopedAndUpdatesLastMessage() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = TgStore(userDefaults: defaults, registerCacheCoordinator: false)

        let dm10 = makeMessage(id: 10, chatId: 1001, text: "dm older")
        let dm20 = makeMessage(id: 20, chatId: 1001, text: "dm latest")
        let ch10 = makeMessage(id: 10, chatId: -1001, text: "channel older")
        let ch20 = makeMessage(id: 20, chatId: -1001, text: "channel latest")
        let sg10 = makeMessage(id: 10, chatId: -1002, text: "supergroup older")
        let sg20 = makeMessage(id: 20, chatId: -1002, text: "supergroup latest")

        store.dialogs = [
            makeDialog(chatId: 1001, peerType: "user", title: "Alice", lastMessage: dm20),
            makeDialog(chatId: -1001, peerType: "channel", title: "News Channel", lastMessage: ch20),
            makeDialog(chatId: -1002, peerType: "supergroup", title: "Dev Group", lastMessage: sg20),
        ]
        store.messagesByThread[TgStore.threadKey(chatId: 1001)] = [dm10, dm20]
        store.messagesByThread[TgStore.threadKey(chatId: -1001)] = [ch10, ch20]
        store.messagesByThread[TgStore.threadKey(chatId: -1002)] = [sg10, sg20]

        // 1. Unscoped delete (chatId == nil) removes msg 20 from DM and updates DM lastMessage,
        //    while skipping channel and supergroup namespaces completely.
        store.removeMessagesLocally(chatId: nil, messageIds: [20])
        XCTAssertEqual(store.messagesByThread[TgStore.threadKey(chatId: 1001)]?.map(\.id), [10])
        XCTAssertEqual(store.dialog(for: 1001)?.lastMessage?.id, 10)
        XCTAssertEqual(store.messagesByThread[TgStore.threadKey(chatId: -1001)]?.map(\.id), [10, 20])
        XCTAssertEqual(store.dialog(for: -1001)?.lastMessage?.id, 20)
        XCTAssertEqual(store.messagesByThread[TgStore.threadKey(chatId: -1002)]?.map(\.id), [10, 20])
        XCTAssertEqual(store.dialog(for: -1002)?.lastMessage?.id, 20)

        // 2. Scoped channel delete (chatId == -1001) deletes msg 20 and falls back lastMessage to msg 10.
        store.removeMessagesLocally(chatId: -1001, messageIds: [20])
        XCTAssertEqual(store.messagesByThread[TgStore.threadKey(chatId: -1001)]?.map(\.id), [10])
        XCTAssertEqual(store.dialog(for: -1001)?.lastMessage?.id, 10)

        // 3. Deleting the last remaining message clears lastMessage to nil.
        store.removeMessagesLocally(chatId: 1001, messageIds: [10])
        XCTAssertEqual(store.messagesByThread[TgStore.threadKey(chatId: 1001)]?.map(\.id), [])
        XCTAssertNil(store.dialog(for: 1001)?.lastMessage)
    }

    // MARK: - TgMediaFileCache Over-Quota Download Lease Protection

    func testTgMediaFileCacheLeaseProtectsOverQuotaDownloadFromSelfDeletion() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TgMediaLeaseTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fileCache = TgMediaFileCache(
            customDirectory: tmpDir,
            diskByteLimit: 2048,
            pruneTargetRatio: 0.50
        )

        // Seed an older unleased file
        let oldURL = try await fileCache.storeFile(
            data: Data(repeating: 0xAA, count: 1200),
            forKey: "stale-clip",
            fileExtension: "mp4"
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -300)],
            ofItemAtPath: oldURL.path
        )

        // Download a 4096-byte payload (> 2048-byte diskByteLimit)
        let bigPayload = Data(repeating: 0x55, count: 4096)
        TgMockURLProtocol.setHandler { req in
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: [
                    "Content-Type": "video/mp4",
                    "Content-Length": "\(bigPayload.count)",
                ]
            )!
            return (resp, bigPayload)
        }

        let session = TgMockURLProtocol.makeSession()
        let request = URLRequest(url: try XCTUnwrap(URL(string: "https://relay.example.com/api/tg/stream/-1001/999")))
        let leasedURL = try await fileCache.downloadTemporaryMedia(
            request: request,
            session: session,
            expectedBytes: Double(bigPayload.count),
            fileExtension: "mp4"
        )

        // Trigger pruning while leased: old unleased file is evicted, leased over-quota file stays intact
        await fileCache.pruneIfNeeded()
        let leasedActive = await fileCache.isLeased(leasedURL)
        XCTAssertTrue(leasedActive)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: leasedURL.path),
            "Leased over-quota downloaded file must not be self-deleted before Photo Library export finishes"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: oldURL.path),
            "Unleased stale files should still be evicted to reclaim space"
        )
        XCTAssertEqual(try Data(contentsOf: leasedURL).count, bigPayload.count)

        // Once caller releases lease, subsequent pruning reclaims the over-quota file cleanly
        await fileCache.releaseLease(for: leasedURL)
        await fileCache.pruneIfNeeded()
        let leasedAfterRelease = await fileCache.isLeased(leasedURL)
        XCTAssertFalse(leasedAfterRelease)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: leasedURL.path),
            "Released over-quota file should be pruned cleanly"
        )
    }

    // MARK: - Protocol & Migration Regression Guards (markReadSilently, v1/v2 logout, cancellation)

    @MainActor
    func testTgStoreMarkReadSilentlyOmitsZeroMaxIdAndSendsPositiveMaxId() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let firstDone = TgAsyncSignal()
        let secondDone = TgAsyncSignal()
        let capturedBodies = OSAllocatedUnfairLock<[Data]>(initialState: [])

        TgMockURLProtocol.setHandler { req in
            let body = TgMockURLProtocol.readBody(from: req)
            let count = capturedBodies.withLock { list -> Int in
                list.append(body)
                return list.count
            }
            if count == 1 { firstDone.signal() }
            if count == 2 { secondDone.signal() }
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data("{\"ok\":true}".utf8))
        }

        let api = RelayAPI(
            baseURL: try XCTUnwrap(URL(string: "https://relay.example.com")),
            token: "tok",
            session: TgMockURLProtocol.makeSession()
        )
        let store = TgStore(userDefaults: defaults, registerCacheCoordinator: false)
        store.relayAPIProvider = { api }

        store.markReadSilently(chatId: -1001, maxId: 0)
        await firstDone.wait()

        store.markReadSilently(chatId: -1001, maxId: 88)
        await secondDone.wait()

        let bodies = capturedBodies.withLock { $0 }
        XCTAssertEqual(bodies.count, 2)
        let firstObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: bodies[0]) as? [String: Any])
        XCTAssertNil(firstObj["maxId"], "markReadSilently must omit maxId when <= 0 to avoid server 400")
        let secondObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: bodies[1]) as? [String: Any])
        XCTAssertEqual(secondObj["maxId"] as? Int, 88)
    }

    @MainActor
    func testTgStoreInitMigratesAndDeletesV1AndLogoutClearsDraftsAndResumeDefaults() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(["-1001:55": 120.5], forKey: "relay.tg.playbackPositions.v1")

        let store = TgStore(userDefaults: defaults, registerCacheCoordinator: false)
        XCTAssertEqual(store.savedPosition(chatId: -1001, messageId: 55), 120.5, accuracy: 0.01)
        XCTAssertNil(defaults.object(forKey: "relay.tg.playbackPositions.v1"), "v1 key should be deleted immediately after v1->v2 migration")
        XCTAssertNotNil(defaults.data(forKey: "relay.tg.playbackPositions.v2"))

        store.draftsByThread["-1001:0"] = "private draft"

        TgMockURLProtocol.setHandler { req in
            let json = Data(#"{"status":{"enabled":true,"state":"unconfigured","hasCredentials":true}}"#.utf8)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, json)
        }
        let api = RelayAPI(
            baseURL: try XCTUnwrap(URL(string: "https://relay.example.com")),
            token: "tok",
            session: TgMockURLProtocol.makeSession()
        )
        store.relayAPIProvider = { api }

        await store.logout()

        XCTAssertTrue(store.draftsByThread.isEmpty)
        XCTAssertTrue(store.playbackEntries.isEmpty)
        XCTAssertNil(defaults.object(forKey: "relay.tg.playbackPositions.v1"))
        XCTAssertNil(defaults.object(forKey: "relay.tg.playbackPositions.v2"))
    }

    @MainActor
    func testTgStoreLoadDialogsCancellationDoesNotSetErrorOrFallbackToLoadStatus() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let requestPaths = OSAllocatedUnfairLock<[String]>(initialState: [])
        TgMockURLProtocol.setHandler { req in
            requestPaths.withLock { $0.append(req.url?.path ?? "") }
            throw URLError(.cancelled)
        }

        let api = RelayAPI(
            baseURL: try XCTUnwrap(URL(string: "https://relay.example.com")),
            token: "tok",
            session: TgMockURLProtocol.makeSession()
        )
        let store = TgStore(userDefaults: defaults, registerCacheCoordinator: false)
        store.relayAPIProvider = { api }

        let ok = await store.loadDialogs(refresh: false)
        XCTAssertFalse(ok)
        XCTAssertNil(store.errorMessage, "Cancelled loadDialogs must not populate errorMessage")
        XCTAssertEqual(requestPaths.withLock { $0 }, ["/api/tg/dialogs"], "Cancelled loadDialogs must not trigger redundant loadStatus()")
    }

    func testTgImageCacheStreamingRejectsOversizedPayload() async throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("TgImageStreamLimitTests-\(UUID().uuidString)", isDirectory: true)
        let imgDir = tmpRoot.appendingPathComponent("images", isDirectory: true)
        let fileDir = tmpRoot.appendingPathComponent("files", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let diskCache = SharedImageDiskCache(
            directoryName: "unused",
            customDirectory: imgDir,
            memoryCountLimit: 8,
            memoryCostLimit: 4 * 1024 * 1024,
            diskByteLimit: 2 * 1024 * 1024,
            maxDownloadBytes: 1024 * 1024
        )
        let fileCache = TgMediaFileCache(customDirectory: fileDir, diskByteLimit: 1024 * 1024)
        let imageCache = TgImageCache(diskCache: diskCache, fileCache: fileCache, maxImageBytes: 1024 * 1024)

        let oversizedChunk = Data(repeating: 0xFF, count: 600 * 1024)
        TgMockURLProtocol.setChunkedHandler { req in
            // Omit Content-Length so streaming byte counter must enforce the limit chunk-by-chunk
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/jpeg"])!
            return TgMockURLProtocol.ChunkedResponse(
                response: resp,
                chunks: [
                    (data: oversizedChunk, delaySeconds: 0),
                    (data: oversizedChunk, delaySeconds: 0),
                ]
            )
        }

        let api = RelayAPI(
            baseURL: try XCTUnwrap(URL(string: "https://relay.example.com")),
            token: "tok",
            session: TgMockURLProtocol.makeSession()
        )
        let result = await imageCache.image(relativePath: "/api/tg/media/-1001/99", api: api)
        XCTAssertNil(result, "Streaming image fetch exceeding maxImageBytes must be rejected")
        let usage = await imageCache.diskUsageBytes()
        XCTAssertEqual(usage, 0)
    }

    // MARK: - Storyboard Sprite Sheets & Fast Frame Preview (Model, URL Builders, 200/202 & Cache Reuse)

    func testTgMediaInfoDecodesStoryboardUrlWhenPresentAndOmitted() throws {
        let withStoryboardJSON = """
        {
          "kind": "video",
          "mimeType": "video/mp4",
          "duration": 125.5,
          "isPlayableVideo": true,
          "streamUrl": "/api/tg/stream/-1001/42",
          "storyboardUrl": "/api/tg/storyboard/-1001/42"
        }
        """
        let decodedWith = try JSONDecoder().decode(TgMediaInfo.self, from: Data(withStoryboardJSON.utf8))
        XCTAssertEqual(decodedWith.kind, "video")
        XCTAssertTrue(decodedWith.isPlayableVideo)
        XCTAssertEqual(decodedWith.storyboardUrl, "/api/tg/storyboard/-1001/42")

        let roundTripped = try JSONDecoder().decode(TgMediaInfo.self, from: try JSONEncoder().encode(decodedWith))
        XCTAssertEqual(roundTripped.storyboardUrl, "/api/tg/storyboard/-1001/42")

        let legacyServerJSON = """
        {
          "kind": "video",
          "mimeType": "video/mp4",
          "duration": 60,
          "isPlayableVideo": true,
          "streamUrl": "/api/tg/stream/-1001/43"
        }
        """
        let decodedLegacy = try JSONDecoder().decode(TgMediaInfo.self, from: Data(legacyServerJSON.utf8))
        XCTAssertEqual(decodedLegacy.kind, "video")
        XCTAssertNil(decodedLegacy.storyboardUrl)
    }

    func testTgStoreStoryboardAndFrameURLBuildersUseSigPOSIXAndRejectUnsafePaths() throws {
        let baseURL = try XCTUnwrap(URL(string: "https://relay.example.com"))

        // 1. canonicalStoryboardSheetPath strips query params and rejects external/traversal/non-storyboard paths
        XCTAssertEqual(
            TgStore.canonicalStoryboardSheetPath(
                chatId: -100123,
                messageId: 77,
                sheetPath: "/api/tg/storyboard/-100123/77/sheet.jpg?v=2"
            ),
            "/api/tg/storyboard/-100123/77/sheet.jpg"
        )
        XCTAssertEqual(
            TgStore.canonicalStoryboardSheetPath(
                chatId: -100123,
                messageId: 77,
                sheetPath: "https://evil.example.com/sheet.jpg"
            ),
            "/api/tg/storyboard/-100123/77/sheet.jpg"
        )
        XCTAssertEqual(
            TgStore.canonicalStoryboardSheetPath(
                chatId: -100123,
                messageId: 77,
                sheetPath: "/api/tg/storyboard/../../etc/passwd"
            ),
            "/api/tg/storyboard/-100123/77/sheet.jpg"
        )
        XCTAssertEqual(
            TgStore.canonicalStoryboardSheetPath(
                chatId: -100123,
                messageId: 77,
                sheetPath: "/api/tg/media/-100123/77"
            ),
            "/api/tg/storyboard/-100123/77/sheet.jpg"
        )

        // 2. Manifest & sheet URLs carry ?sig= and never ?token=
        let manifestURL = try XCTUnwrap(TgStore.buildStoryboardManifestURL(
            baseURL: baseURL,
            chatId: -100123,
            messageId: 77,
            sig: "sb_sig_1"
        ))
        let manifestComps = try XCTUnwrap(URLComponents(url: manifestURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(manifestComps.path, "/api/tg/storyboard/-100123/77")
        XCTAssertEqual(manifestComps.queryItems?.first(where: { $0.name == "sig" })?.value, "sb_sig_1")
        XCTAssertFalse(manifestURL.absoluteString.contains("token="))

        let sheetURL = try XCTUnwrap(TgStore.buildStoryboardSheetURL(
            baseURL: baseURL,
            chatId: -100123,
            messageId: 77,
            sheetPath: "/api/tg/storyboard/-100123/77/sheet.jpg",
            sig: "sb_sig_1"
        ))
        let sheetComps = try XCTUnwrap(URLComponents(url: sheetURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(sheetComps.path, "/api/tg/storyboard/-100123/77/sheet.jpg")
        XCTAssertEqual(sheetComps.queryItems?.first(where: { $0.name == "sig" })?.value, "sb_sig_1")
        XCTAssertFalse(sheetURL.absoluteString.contains("token="))

        // 3. Fast single-frame URL formats `t` in POSIX locale (no comma) and clamps negative/NaN to 0.00
        let frameURL = try XCTUnwrap(TgStore.buildVideoFrameURL(
            baseURL: baseURL,
            chatId: -100123,
            messageId: 77,
            seconds: 1234.56,
            sig: "frame_sig_1"
        ))
        let frameComps = try XCTUnwrap(URLComponents(url: frameURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(frameComps.path, "/api/tg/frame/-100123/77")
        XCTAssertEqual(frameComps.queryItems?.first(where: { $0.name == "t" })?.value, "1234.56")
        XCTAssertEqual(frameComps.queryItems?.first(where: { $0.name == "sig" })?.value, "frame_sig_1")
        XCTAssertFalse(frameURL.absoluteString.contains(","))
        XCTAssertFalse(frameURL.absoluteString.contains("%2C"))
        XCTAssertFalse(frameURL.absoluteString.contains("token="))

        let clampedFrameURL = try XCTUnwrap(TgStore.buildVideoFrameURL(
            baseURL: baseURL,
            chatId: -100123,
            messageId: 77,
            seconds: -42.0,
            sig: nil
        ))
        let clampedComps = try XCTUnwrap(URLComponents(url: clampedFrameURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(clampedComps.queryItems?.first(where: { $0.name == "t" })?.value, "0.00")
        XCTAssertNil(clampedComps.queryItems?.first(where: { $0.name == "sig" }))
    }

    @MainActor
    func testTgStoreFetchStoryboardManifest202And200SheetCacheReuseAndPreviewFrame() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let sampleJPEG = try XCTUnwrap(
            UIGraphicsImageRenderer(size: CGSize(width: 160, height: 90)).image { ctx in
                UIColor.systemIndigo.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
            }.jpegData(compressionQuality: 0.8)
        )

        let manifestAttempt = OSAllocatedUnfairLock(initialState: 0)
        let sheetFetchCount = OSAllocatedUnfairLock(initialState: 0)
        let frameFetchCount = OSAllocatedUnfairLock(initialState: 0)
        let capturedRequests = OSAllocatedUnfairLock<[(path: String, query: String, auth: String?)]>(initialState: [])

        TgMockURLProtocol.setHandler { req in
            let url = req.url!
            let path = url.path
            let query = url.query ?? ""
            let auth = req.value(forHTTPHeaderField: "Authorization")
            capturedRequests.withLock { $0.append((path: path, query: query, auth: auth)) }

            if path == "/api/tg/media-ticket" {
                let json = Data(#"{"ok":true,"sig":"sb_ticket_xyz","expiresAt":4102444800000}"#.utf8)
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, json)
            }

            if path == "/api/tg/storyboard/-1001/77" {
                let attempt = manifestAttempt.withLock { n -> Int in
                    n += 1
                    return n
                }
                if attempt == 1 {
                    let json = Data(#"{"status":"generating","cacheKey":"doc_77","duration":60,"thumbWidth":160,"thumbHeight":90,"cols":0,"rows":0,"count":0,"intervalSeconds":0,"sheetUrl":null,"frames":[]}"#.utf8)
                    let resp = HTTPURLResponse(url: url, statusCode: 202, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                    return (resp, json)
                } else {
                    let json = Data(#"{"status":"ready","cacheKey":"doc_77","duration":60,"thumbWidth":160,"thumbHeight":90,"cols":2,"rows":1,"count":2,"intervalSeconds":30,"sheetUrl":"/api/tg/storyboard/-1001/77/sheet.jpg","frames":[{"time":0,"x":0,"y":0,"w":160,"h":90},{"time":30,"x":160,"y":0,"w":160,"h":90}]}"#.utf8)
                    let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                    return (resp, json)
                }
            }

            if path == "/api/tg/storyboard/-1001/77/sheet.jpg" {
                sheetFetchCount.withLock { $0 += 1 }
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: [
                        "Content-Type": "image/jpeg",
                        "Content-Length": "\(sampleJPEG.count)",
                    ]
                )!
                return (resp, sampleJPEG)
            }

            if path == "/api/tg/frame/-1001/77" {
                frameFetchCount.withLock { $0 += 1 }
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: [
                        "Content-Type": "image/jpeg",
                        "Content-Length": "\(sampleJPEG.count)",
                    ]
                )!
                return (resp, sampleJPEG)
            }

            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (resp, Data())
        }

        let api = RelayAPI(
            baseURL: try XCTUnwrap(URL(string: "https://relay.example.com")),
            token: "tok",
            session: TgMockURLProtocol.makeSession()
        )
        let store = TgStore(userDefaults: defaults, registerCacheCoordinator: false)
        store.relayAPIProvider = { api }

        // 1. 202 Accepted ("generating") decodes cleanly
        let rawFirstManifest = await store.fetchStoryboardManifest(chatId: -1001, messageId: 77)
        let firstManifest = try XCTUnwrap(rawFirstManifest)
        XCTAssertTrue(firstManifest.isGenerating)
        XCTAssertFalse(firstManifest.isReady)

        // 2. 200 OK ("ready") decodes frames + sheetUrl
        let rawReadyManifest = await store.fetchStoryboardManifest(chatId: -1001, messageId: 77)
        let readyManifest = try XCTUnwrap(rawReadyManifest)
        XCTAssertTrue(readyManifest.isReady)
        XCTAssertEqual(readyManifest.frames.count, 2)
        XCTAssertEqual(readyManifest.sheetUrl, "/api/tg/storyboard/-1001/77/sheet.jpg")

        // 3. Sheet image downloads once with ?sig= + Bearer auth and hits cache on subsequent fetches
        let rawSheetImage1 = await store.fetchStoryboardSheetImage(
            chatId: -1001,
            messageId: 77,
            sheetPath: readyManifest.sheetUrl
        )
        let sheetImage1 = try XCTUnwrap(rawSheetImage1)
        XCTAssertGreaterThan(sheetImage1.size.width, 0)
        let rawSheetImage2 = await store.fetchStoryboardSheetImage(
            chatId: -1001,
            messageId: 77,
            sheetPath: readyManifest.sheetUrl
        )
        let sheetImage2 = try XCTUnwrap(rawSheetImage2)
        XCTAssertGreaterThan(sheetImage2.size.width, 0)
        XCTAssertEqual(sheetFetchCount.withLock { $0 }, 1, "Second storyboard sheet fetch must hit in-memory/disk cache")

        // 4. Single-frame fallback fetches /api/tg/frame with POSIX `t` and `?sig=`
        let rawPreviewFrame = await store.fetchVideoPreviewFrame(chatId: -1001, messageId: 77, seconds: 12.5)
        let previewFrame = try XCTUnwrap(rawPreviewFrame)
        XCTAssertGreaterThan(previewFrame.size.width, 0)
        XCTAssertEqual(frameFetchCount.withLock { $0 }, 1)

        // 5. Verify wire requests carried `?sig=sb_ticket_xyz` and `Authorization: Bearer tok`
        let reqs = capturedRequests.withLock { $0 }
        let sbReq = try XCTUnwrap(reqs.first { $0.path == "/api/tg/storyboard/-1001/77" })
        XCTAssertTrue(sbReq.query.contains("sig=sb_ticket_xyz"))
        XCTAssertEqual(sbReq.auth, "Bearer tok")

        let sheetReq = try XCTUnwrap(reqs.first { $0.path == "/api/tg/storyboard/-1001/77/sheet.jpg" })
        XCTAssertTrue(sheetReq.query.contains("sig=sb_ticket_xyz"))
        XCTAssertEqual(sheetReq.auth, "Bearer tok")

        let frameReq = try XCTUnwrap(reqs.first { $0.path == "/api/tg/frame/-1001/77" })
        XCTAssertTrue(frameReq.query.contains("t=12.50"))
        XCTAssertTrue(frameReq.query.contains("sig=sb_ticket_xyz"))
        XCTAssertEqual(frameReq.auth, "Bearer tok")
    }
}
