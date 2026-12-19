import Foundation
import SwiftUI

// MARK: - Auth & Engine Status

struct TgUserSummary: Codable, Hashable, Sendable, Identifiable {
    var id: Int
    var firstName: String
    var lastName: String?
    var username: String?
    var phone: String?
    var isPremium: Bool
    var avatarUrl: String?

    var displayName: String {
        let joined = [firstName, lastName ?? ""].joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return joined.isEmpty ? (username ?? "Telegram User") : joined
    }
}

struct TgStatus: Codable, Hashable, Sendable {
    var enabled: Bool
    var state: String
    var hasCredentials: Bool
    var apiId: Int?
    var qrUrl: String?
    var qrExpiresAt: Double?
    var phoneHint: String?
    var passwordHint: String?
    var user: TgUserSummary?
    var downloadPoolSize: Int
    var cacheBytesUsed: Double
    var cacheQuotaBytes: Double
    var activeStreams: Int
    var ffmpegAvailable: Bool
    var lastError: String?

    var isReady: Bool { state == "ready" }

    enum CodingKeys: String, CodingKey {
        case enabled, state, hasCredentials, apiId, qrUrl, qrExpiresAt, phoneHint, passwordHint, user
        case downloadPoolSize, cacheBytesUsed, cacheQuotaBytes, activeStreams, ffmpegAvailable, lastError
    }

    init(
        enabled: Bool = true,
        state: String = "unconfigured",
        hasCredentials: Bool = false,
        apiId: Int? = nil,
        qrUrl: String? = nil,
        qrExpiresAt: Double? = nil,
        phoneHint: String? = nil,
        passwordHint: String? = nil,
        user: TgUserSummary? = nil,
        downloadPoolSize: Int = 8,
        cacheBytesUsed: Double = 0,
        cacheQuotaBytes: Double = 40 * 1024 * 1024 * 1024,
        activeStreams: Int = 0,
        ffmpegAvailable: Bool = false,
        lastError: String? = nil
    ) {
        self.enabled = enabled
        self.state = state
        self.hasCredentials = hasCredentials
        self.apiId = apiId
        self.qrUrl = qrUrl
        self.qrExpiresAt = qrExpiresAt
        self.phoneHint = phoneHint
        self.passwordHint = passwordHint
        self.user = user
        self.downloadPoolSize = downloadPoolSize
        self.cacheBytesUsed = cacheBytesUsed
        self.cacheQuotaBytes = cacheQuotaBytes
        self.activeStreams = activeStreams
        self.ffmpegAvailable = ffmpegAvailable
        self.lastError = lastError
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = c.flexBool(.enabled, default: true)
        state = c.flexString(.state, default: "unconfigured")
        hasCredentials = c.flexBool(.hasCredentials)
        apiId = c.flexOptionalInt(.apiId)
        qrUrl = c.flexOptionalString(.qrUrl)
        qrExpiresAt = c.flexOptionalDouble(.qrExpiresAt)
        phoneHint = c.flexOptionalString(.phoneHint)
        passwordHint = c.flexOptionalString(.passwordHint)
        user = try? c.decodeIfPresent(TgUserSummary.self, forKey: .user)
        downloadPoolSize = c.flexInt(.downloadPoolSize, default: 8)
        cacheBytesUsed = c.flexDouble(.cacheBytesUsed)
        cacheQuotaBytes = c.flexDouble(.cacheQuotaBytes, default: 40 * 1024 * 1024 * 1024)
        activeStreams = c.flexInt(.activeStreams)
        ffmpegAvailable = c.flexBool(.ffmpegAvailable)
        lastError = c.flexOptionalString(.lastError)
    }
}

// MARK: - Folders, Dialogs & Topics

struct TgFolder: Codable, Hashable, Sendable, Identifiable {
    var id: Int
    var title: String
    var emoticon: String?
    var unreadCount: Int
}

struct TgDialogSummary: Codable, Hashable, Sendable, Identifiable {
    var chatId: Int
    var peerType: String
    var title: String
    var username: String?
    var avatarUrl: String?
    var isSelf: Bool
    var isPinned: Bool
    var isMuted: Bool
    var isArchived: Bool
    var isForum: Bool
    var isVerified: Bool
    var memberCount: Int?
    var unreadCount: Int
    var unreadMentionsCount: Int
    var lastReadIngoingId: Int
    var lastReadOutgoingId: Int
    var draftText: String?
    var folderIds: [Int]
    var lastMessage: TgMessageSummary?
    var updatedAt: Double

    var id: Int { chatId }

    var isChannel: Bool { peerType == "channel" }
    var isGroupLike: Bool { peerType == "group" || peerType == "supergroup" }
    var isBot: Bool { peerType == "bot" }

    var peerSubtitle: String {
        if isSelf { return "云端个人收藏夹" }
        if let count = memberCount, count > 0 {
            return isChannel ? "\(Self.formatCount(count)) 订阅者" : "\(Self.formatCount(count)) 位成员"
        }
        switch peerType {
        case "channel": return "频道"
        case "supergroup", "group": return isForum ? "话题群组" : "群组"
        case "bot": return "机器人"
        default: return username.map { "@\($0)" } ?? "私聊"
        }
    }

    static func formatCount(_ count: Int) -> String {
        if count >= 10_000 {
            return String(format: "%.1f万", Double(count) / 10_000.0)
        }
        return "\(count)"
    }
}

struct TgForumTopic: Codable, Hashable, Sendable, Identifiable {
    var id: Int
    var chatId: Int
    var title: String
    var iconColor: Int
    var iconEmoji: String?
    var unreadCount: Int
    var isPinned: Bool
    var isClosed: Bool
    var isGeneral: Bool
    var lastMessage: TgMessageSummary?
}

// MARK: - Rich Messages & Media

struct TgWebPageInfo: Codable, Hashable, Sendable {
    var url: String
    var displayUrl: String?
    var siteName: String?
    var title: String?
    var description: String?
}

struct TgPollOptionInfo: Codable, Hashable, Sendable, Identifiable {
    var index: Int
    var text: String
    var voters: Int
    var chosen: Bool
    var id: Int { index }
}

struct TgPollInfo: Codable, Hashable, Sendable {
    var question: String
    var totalVoters: Int
    var isClosed: Bool
    var isQuiz: Bool
    var options: [TgPollOptionInfo]
}

struct TgMediaInfo: Codable, Hashable, Sendable {
    var kind: String
    var isPlayableVideo: Bool
    var needsRemux: Bool
    var isHevc: Bool
    var isRoundVideo: Bool
    var hasSpoiler: Bool
    var fileName: String?
    var mimeType: String?
    var fileSize: Double?
    var width: Int?
    var height: Int?
    var duration: Double?
    var dcId: Int?
    var stickerEmoji: String?
    var isAnimatedSticker: Bool
    var thumbUrl: String?
    var mediaUrl: String?
    var streamUrl: String?
    var remuxUrl: String?
    var storyboardUrl: String? = nil
    var webpage: TgWebPageInfo?
    var poll: TgPollInfo?

    /// Backwards-compatible alias for legacy `ishevc` property name.
    var ishevc: Bool {
        get { isHevc }
        set { isHevc = newValue }
    }

    enum CodingKeys: String, CodingKey {
        case kind, isPlayableVideo, needsRemux, isHevc, ishevc, isRoundVideo, hasSpoiler
        case fileName, mimeType, fileSize, width, height, duration, dcId
        case stickerEmoji, isAnimatedSticker, thumbUrl, mediaUrl, streamUrl, remuxUrl, storyboardUrl
        case webpage, poll
    }

    init(
        kind: String,
        isPlayableVideo: Bool = false,
        needsRemux: Bool = false,
        isHevc: Bool = false,
        isRoundVideo: Bool = false,
        hasSpoiler: Bool = false,
        fileName: String? = nil,
        mimeType: String? = nil,
        fileSize: Double? = nil,
        width: Int? = nil,
        height: Int? = nil,
        duration: Double? = nil,
        dcId: Int? = nil,
        stickerEmoji: String? = nil,
        isAnimatedSticker: Bool = false,
        thumbUrl: String? = nil,
        mediaUrl: String? = nil,
        streamUrl: String? = nil,
        remuxUrl: String? = nil,
        storyboardUrl: String? = nil,
        webpage: TgWebPageInfo? = nil,
        poll: TgPollInfo? = nil
    ) {
        self.kind = kind
        self.isPlayableVideo = isPlayableVideo
        self.needsRemux = needsRemux
        self.isHevc = isHevc
        self.isRoundVideo = isRoundVideo
        self.hasSpoiler = hasSpoiler
        self.fileName = fileName
        self.mimeType = mimeType
        self.fileSize = fileSize
        self.width = width
        self.height = height
        self.duration = duration
        self.dcId = dcId
        self.stickerEmoji = stickerEmoji
        self.isAnimatedSticker = isAnimatedSticker
        self.thumbUrl = thumbUrl
        self.mediaUrl = mediaUrl
        self.streamUrl = streamUrl
        self.remuxUrl = remuxUrl
        self.storyboardUrl = storyboardUrl
        self.webpage = webpage
        self.poll = poll
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = c.flexString(.kind, default: "document")
        isPlayableVideo = c.flexBool(.isPlayableVideo)
        needsRemux = c.flexBool(.needsRemux)
        // Prefer canonical `isHevc` while staying compatible with legacy `ishevc` cached/older payloads.
        if c.contains(.isHevc) {
            isHevc = c.flexBool(.isHevc)
        } else {
            isHevc = c.flexBool(.ishevc)
        }
        isRoundVideo = c.flexBool(.isRoundVideo)
        hasSpoiler = c.flexBool(.hasSpoiler)
        fileName = c.flexOptionalString(.fileName)
        mimeType = c.flexOptionalString(.mimeType)
        fileSize = c.flexOptionalDouble(.fileSize)
        width = c.flexOptionalInt(.width)
        height = c.flexOptionalInt(.height)
        duration = c.flexOptionalDouble(.duration)
        dcId = c.flexOptionalInt(.dcId)
        stickerEmoji = c.flexOptionalString(.stickerEmoji)
        isAnimatedSticker = c.flexBool(.isAnimatedSticker)
        thumbUrl = c.flexOptionalString(.thumbUrl)
        mediaUrl = c.flexOptionalString(.mediaUrl)
        streamUrl = c.flexOptionalString(.streamUrl)
        remuxUrl = c.flexOptionalString(.remuxUrl)
        storyboardUrl = c.flexOptionalString(.storyboardUrl)
        webpage = try? c.decodeIfPresent(TgWebPageInfo.self, forKey: .webpage)
        poll = try? c.decodeIfPresent(TgPollInfo.self, forKey: .poll)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(isPlayableVideo, forKey: .isPlayableVideo)
        try c.encode(needsRemux, forKey: .needsRemux)
        try c.encode(isHevc, forKey: .isHevc)
        try c.encode(isRoundVideo, forKey: .isRoundVideo)
        try c.encode(hasSpoiler, forKey: .hasSpoiler)
        try c.encodeIfPresent(fileName, forKey: .fileName)
        try c.encodeIfPresent(mimeType, forKey: .mimeType)
        try c.encodeIfPresent(fileSize, forKey: .fileSize)
        try c.encodeIfPresent(width, forKey: .width)
        try c.encodeIfPresent(height, forKey: .height)
        try c.encodeIfPresent(duration, forKey: .duration)
        try c.encodeIfPresent(dcId, forKey: .dcId)
        try c.encodeIfPresent(stickerEmoji, forKey: .stickerEmoji)
        try c.encode(isAnimatedSticker, forKey: .isAnimatedSticker)
        try c.encodeIfPresent(thumbUrl, forKey: .thumbUrl)
        try c.encodeIfPresent(mediaUrl, forKey: .mediaUrl)
        try c.encodeIfPresent(streamUrl, forKey: .streamUrl)
        try c.encodeIfPresent(remuxUrl, forKey: .remuxUrl)
        try c.encodeIfPresent(storyboardUrl, forKey: .storyboardUrl)
        try c.encodeIfPresent(webpage, forKey: .webpage)
        try c.encodeIfPresent(poll, forKey: .poll)
    }

    var aspectRatio: CGFloat {
        guard let w = width, let h = height, w > 0, h > 0 else {
            return 16.0 / 9.0
        }
        return min(2.2, max(0.56, CGFloat(w) / CGFloat(h)))
    }

    var formattedDuration: String? {
        guard let d = duration, d > 0 else { return nil }
        return TgFormatters.formatDuration(d)
    }

    var formattedFileSize: String? {
        guard let s = fileSize, s > 0 else { return nil }
        return TgFormatters.formatBytes(s)
    }

    var videoBadgeText: String {
        var parts: [String] = []
        if let dur = formattedDuration { parts.append(dur) }
        if let sz = formattedFileSize { parts.append(sz) }
        if needsRemux, let ext = fileName.flatMap({ URL(fileURLWithPath: $0).pathExtension.uppercased() }), !ext.isEmpty {
            parts.append(ext)
        } else if isHevc {
            parts.append("HEVC")
        }
        return parts.isEmpty ? "视频" : parts.joined(separator: " · ")
    }
}

struct TgTextEntity: Codable, Hashable, Sendable {
    var offset: Int
    var length: Int
    var kind: String
    var url: String?
    var language: String?
}

struct TgInlineButton: Codable, Hashable, Sendable, Identifiable {
    var text: String
    var kind: String
    var url: String?
    var callbackDataBase64: String?

    var id: String { "\(kind):\(text):\(url ?? ""):\(callbackDataBase64 ?? "")" }
}

struct TgReactionCount: Codable, Hashable, Sendable, Identifiable {
    var emoji: String
    var count: Int
    var chosen: Bool
    var id: String { emoji }
}

struct TgReplyHeader: Codable, Hashable, Sendable {
    var replyToMsgId: Int
    var replyToTopId: Int?
    var senderName: String?
    var previewText: String?
    var quoteText: String?
    var hasMedia: Bool
}

struct TgMessageSummary: Codable, Hashable, Sendable, Identifiable {
    var id: Int
    var chatId: Int
    var topicId: Int?
    var groupedId: String?
    var isOutgoing: Bool
    var isChannelPost: Bool
    var isService: Bool
    var serviceText: String?
    var isPinned: Bool
    var isEdited: Bool
    var isContentProtected: Bool
    var date: Double
    var views: Int?
    var forwards: Int?
    var senderId: Int?
    var senderName: String
    var senderRank: String?
    var senderAvatarUrl: String?
    var forwardFromName: String?
    var text: String
    var entities: [TgTextEntity]
    var replyTo: TgReplyHeader?
    var media: TgMediaInfo?
    var inlineButtons: [[TgInlineButton]]
    var reactions: [TgReactionCount]
    var commentsCount: Int?
    var canGetComments: Bool

    var sentDate: Date { Date(timeIntervalSince1970: date / 1000.0) }

    var previewLine: String {
        if isService { return serviceText ?? "系统消息" }
        var prefix = ""
        if let media {
            if media.isPlayableVideo {
                prefix = media.kind == "animation" ? "[GIF] " : "[视频] "
            } else {
                switch media.kind {
                case "photo": prefix = "[图片] "
                case "sticker": prefix = "\(media.stickerEmoji ?? "")[贴纸] "
                case "voice": prefix = "[语音] "
                case "audio": prefix = "[音乐] "
                case "document": prefix = "[文件] \(media.fileName ?? "") "
                case "poll": prefix = "[投票] "
                default: break
                }
            }
        }
        let body = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        let combined = (prefix + body).trimmingCharacters(in: .whitespaces)
        return combined.isEmpty ? "消息" : combined
    }
}

// MARK: - Envelopes & Navigation Routes

struct TgStatusEnvelope: Codable, Sendable {
    var status: TgStatus
}

struct TgCacheClearResponse: Codable, Sendable {
    var clearedBytes: Double
    var status: TgStatus
}

struct TgDialogsResponse: Codable, Sendable {
    var status: TgStatus
    var folders: [TgFolder]
    var dialogs: [TgDialogSummary]
}

struct TgDialogSearchResponse: Codable, Sendable {
    var dialogs: [TgDialogSummary]
}

struct TgTopicsResponse: Codable, Sendable {
    var topics: [TgForumTopic]
}

struct TgHistoryResponse: Codable, Sendable {
    var chatId: Int
    var dialog: TgDialogSummary?
    var messages: [TgMessageSummary]
    var hasMore: Bool
}

struct TgDiscussionResponse: Codable, Sendable {
    var discussionChatId: Int
    var rootMessageId: Int
    var rootMessage: TgMessageSummary?
    var comments: [TgMessageSummary]
    var hasMore: Bool
}

struct TgMessageEnvelope: Codable, Sendable {
    var message: TgMessageSummary?
}

struct TgForwardResponse: Codable, Sendable {
    var messages: [TgMessageSummary]
}

struct TgCallbackAnswerResponse: Codable, Sendable {
    var message: String?
    var isAlert: Bool
    var url: String?
}

/// Short-lived scoped HMAC media ticket returned by `POST /api/tg/media-ticket`.
struct TgMediaTicketResponse: Codable, Hashable, Sendable {
    var ok: Bool
    var sig: String
    var scope: String?
    /// Expiration timestamp in Unix epoch milliseconds.
    var expiresAt: Double

    enum CodingKeys: String, CodingKey {
        case ok, sig, scope, expiresAt
    }

    init(ok: Bool = true, sig: String, scope: String? = nil, expiresAt: Double) {
        self.ok = ok
        self.sig = sig
        self.scope = scope
        self.expiresAt = expiresAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.flexBool(.ok, default: true)
        sig = c.flexString(.sig)
        scope = c.flexOptionalString(.scope)
        expiresAt = c.flexDouble(.expiresAt)
    }

    /// Normalized expiration timestamp in milliseconds since 1970 (tolerates seconds if ever returned).
    var expiresAtMilliseconds: Double {
        if expiresAt > 0 && expiresAt < 10_000_000_000 {
            return expiresAt * 1000.0
        }
        return expiresAt
    }
}

/// Timestamped playback resume entry supporting true LRU eviction by `updatedAt`.
struct TgPlaybackPositionEntry: Codable, Hashable, Sendable {
    var seconds: Double
    var updatedAt: Double
}

struct WSTgStatusPayload: Codable, Sendable {
    var status: TgStatus
}

struct WSTgMessagePayload: Codable, Sendable {
    var chatId: Int
    var message: TgMessageSummary
}

struct WSTgDeletePayload: Codable, Sendable {
    var chatId: Int?
    var messageIds: [Int]
}

enum TgRoute: Hashable, Sendable {
    case chat(chatId: Int, topicId: Int?, topicTitle: String?)
    case forumTopics(chatId: Int)
}

struct TgPlayingVideoTarget: Identifiable, Hashable, Sendable {
    var chatId: Int
    var messageId: Int
    var title: String
    var senderName: String
    var media: TgMediaInfo

    var id: String { "\(chatId):\(messageId)" }
}

// MARK: - Chat Timeline Grouping (Date Separators + Album Mosaic)

enum TgChatRowItem: Identifiable, Hashable, Sendable {
    case dateHeader(id: String, label: String)
    case service(TgMessageSummary)
    case single(TgMessageSummary)
    case album(id: String, items: [TgMessageSummary])

    var id: String {
        switch self {
        case .dateHeader(let id, _): return "date-\(id)"
        case .service(let m): return "svc-\(m.id)"
        case .single(let m): return "msg-\(m.id)"
        case .album(let id, _): return "alb-\(id)"
        }
    }

    var primaryMessageId: Int? {
        switch self {
        case .dateHeader: return nil
        case .service(let m), .single(let m): return m.id
        case .album(_, let items): return items.first?.id
        }
    }

    func contains(messageId: Int) -> Bool {
        switch self {
        case .dateHeader: return false
        case .service(let m), .single(let m): return m.id == messageId
        case .album(_, let items): return items.contains(where: { $0.id == messageId })
        }
    }
}

enum TgChatTimelineGrouper {
    static func buildRows(from messages: [TgMessageSummary]) -> [TgChatRowItem] {
        guard !messages.isEmpty else { return [] }
        let sorted = messages.sorted { $0.id < $1.id }
        let calendar = Calendar.current
        var out: [TgChatRowItem] = []
        var lastDayComps: DateComponents? = nil

        var idx = 0
        while idx < sorted.count {
            let msg = sorted[idx]
            let dayComps = calendar.dateComponents([.year, .month, .day], from: msg.sentDate)
            if dayComps != lastDayComps {
                lastDayComps = dayComps
                let key = "\(dayComps.year ?? 0)-\(dayComps.month ?? 0)-\(dayComps.day ?? 0)"
                out.append(.dateHeader(id: key, label: TgFormatters.formatDayPill(msg.sentDate)))
            }

            if msg.isService {
                out.append(.service(msg))
                idx += 1
                continue
            }

            if let gid = msg.groupedId, !gid.isEmpty,
               let kind = msg.media?.kind, (kind == "photo" || kind == "video" || kind == "document") {
                var group: [TgMessageSummary] = [msg]
                var cursor = idx + 1
                while cursor < sorted.count && sorted[cursor].groupedId == gid && group.count < 10 {
                    group.append(sorted[cursor])
                    cursor += 1
                }
                if group.count > 1 {
                    out.append(.album(id: "\(msg.chatId)-\(gid)-\(msg.id)", items: group))
                    idx = cursor
                    continue
                }
            }

            out.append(.single(msg))
            idx += 1
        }
        return out
    }
}

// MARK: - Formatting Helpers

enum TgFormatters {
    static func formatBytes(_ bytes: Double) -> String {
        if bytes >= 1024 * 1024 * 1024 {
            return String(format: "%.2f GB", bytes / (1024 * 1024 * 1024))
        } else if bytes >= 1024 * 1024 {
            return String(format: "%.1f MB", bytes / (1024 * 1024))
        } else if bytes >= 1024 {
            return String(format: "%.0f KB", bytes / 1024)
        }
        return "\(Int(bytes)) B"
    }

    static func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    static func formatDialogTime(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            return SharedDateFormatters.formatDate(date, format: "HH:mm", timeZone: .current, localeIdentifier: "en_US_POSIX")
        } else if cal.isDateInYesterday(date) {
            return "昨天"
        } else if cal.component(.year, from: date) == cal.component(.year, from: Date()) {
            return SharedDateFormatters.formatDate(date, format: "M/d", timeZone: .current, localeIdentifier: "zh_Hans_CN")
        } else {
            return SharedDateFormatters.formatDate(date, format: "yy/M/d", timeZone: .current, localeIdentifier: "zh_Hans_CN")
        }
    }

    static func formatMessageTime(_ date: Date) -> String {
        SharedDateFormatters.formatDate(date, format: "HH:mm", timeZone: .current, localeIdentifier: "en_US_POSIX")
    }

    static func formatDayPill(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "今天" }
        if cal.isDateInYesterday(date) { return "昨天" }
        if cal.component(.year, from: date) == cal.component(.year, from: Date()) {
            return SharedDateFormatters.formatDate(date, format: "M月d日", timeZone: .current, localeIdentifier: "zh_Hans_CN")
        } else {
            return SharedDateFormatters.formatDate(date, format: "yyyy年M月d日", timeZone: .current, localeIdentifier: "zh_Hans_CN")
        }
    }

    /// Classic 7-color Telegram peer palette based on peerId.
    static func peerColor(for peerId: Int) -> Color {
        let palette: [UInt32] = [
            0xE17076, // Coral Red
            0xFAA774, // Orange
            0xA695E7, // Violet
            0x7BC862, // Green
            0x6EC9CB, // Cyan
            0x65AADD, // Sky Blue
            0xEE7AAE, // Pink
        ]
        let idx = abs(peerId) % palette.count
        return Color(hex: palette[idx])
    }

    static func initials(for title: String) -> String {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return "TG" }
        let words = clean.split(separator: " ").filter { !$0.isEmpty }
        if words.count >= 2,
           let first = words[0].first,
           let second = words[1].first,
           first.isASCII && second.isASCII {
            return "\(first)\(second)".uppercased()
        }
        return String(clean.prefix(1)).uppercased()
    }
}
