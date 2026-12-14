import XCTest
@testable import Relay

final class TgTests: XCTestCase {
    func testHomeSectionHasFiveTabsIncludingTgMergedGamesAndSearch() {
        XCTAssertEqual(HomeSection.allCases, [.agent, .tavern, .tg, .games, .search])
        XCTAssertEqual(HomeSection.tg.title, "TG")
        XCTAssertEqual(HomeSection.games.title, "游戏")
        XCTAssertEqual(HomeSection.search.title, "搜索")
        XCTAssertEqual(GameModule.allCases, [.wuwa, .zzz])
    }

    func testTgTimelineGrouperMergesAlbumsAndInsertsDateHeaders() {
        let baseMs = 1_765_700_000_000.0
        let photoMedia = TgMediaInfo(
            kind: "photo",
            isPlayableVideo: false,
            needsRemux: false,
            ishevc: false,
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
            ishevc: true,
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

        func makeMsg(id: Int, groupedId: String?, media: TgMediaInfo?, isService: Bool = false) -> TgMessageSummary {
            TgMessageSummary(
                id: id,
                chatId: -1001,
                topicId: nil,
                groupedId: groupedId,
                isOutgoing: false,
                isChannelPost: true,
                isService: isService,
                serviceText: isService ? "置顶了一条消息" : nil,
                isPinned: false,
                isEdited: false,
                isContentProtected: true,
                date: baseMs + Double(id * 1000),
                views: 12500,
                forwards: 30,
                senderId: -1001,
                senderName: "测试频道",
                senderRank: nil,
                senderAvatarUrl: nil,
                forwardFromName: nil,
                text: id == 1 ? "合集标题" : "",
                entities: [],
                replyTo: nil,
                media: media,
                inlineButtons: [],
                reactions: [TgReactionCount(emoji: "🔥", count: 8, chosen: true)],
                commentsCount: 12,
                canGetComments: true
            )
        }

        let rows = TgChatTimelineGrouper.buildRows(from: [
            makeMsg(id: 3, groupedId: nil, media: nil, isService: true),
            makeMsg(id: 1, groupedId: "99001", media: photoMedia),
            makeMsg(id: 2, groupedId: "99001", media: videoMedia),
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

    func testTgStorePlaybackResumePersistenceAndAutoClearNearEnd() async {
        await MainActor.run {
            let store = TgStore()
            store.savePlaybackPosition(chatId: -10088, messageId: 501, seconds: 1420, duration: 3600)
            XCTAssertEqual(store.savedPosition(chatId: -10088, messageId: 501), 1420, accuracy: 0.01)

            // Watching to within last 4s clears resume marker cleanly
            store.savePlaybackPosition(chatId: -10088, messageId: 501, seconds: 3598, duration: 3600)
            XCTAssertEqual(store.savedPosition(chatId: -10088, messageId: 501), 0)
        }
    }
}
