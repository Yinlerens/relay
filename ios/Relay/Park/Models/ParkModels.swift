import Foundation
import SwiftUI

// MARK: - Top-Level Domain Categories (Tavern Explicitly Excluded, Novel Default!)

enum ParkDomainCategory: String, CaseIterable, Identifiable, Codable, Sendable {
    case novel
    case comic
    case video
    case asmr
    case game
    case community
    case rankings
    case library

    static let defaultCategory: ParkDomainCategory = .novel

    var id: String { rawValue }

    var title: String {
        switch self {
        case .novel: return "小说"
        case .comic: return "漫画·图集"
        case .video: return "视频·里番"
        case .asmr: return "音声 ASMR"
        case .game: return "游戏资源"
        case .community: return "社区·订阅"
        case .rankings: return "榜单·反搜"
        case .library: return "书架·历史"
        }
    }

    var symbol: String {
        switch self {
        case .novel: return "book.closed.fill"
        case .comic: return "photo.on.rectangle.angled"
        case .video: return "play.rectangle.fill"
        case .asmr: return "headphones"
        case .game: return "arcade.stick.console.fill"
        case .community: return "globe.asia.australia.fill"
        case .rankings: return "trophy.fill"
        case .library: return "bookmark.fill"
        }
    }

    func matches(entry: ParkIndexEntry) -> Bool {
        if entry.isTavern { return false }
        if entry.isReverseSearchOnly || entry.metadataOnly == true {
            return self == .rankings
        }
        let cat = entry.category
        switch self {
        case .novel:
            return cat == "novel" || entry.type == "novel"
        case .comic:
            return ["doujin", "gallery", "illustration"].contains(cat)
        case .video:
            return ["anime", "jav", "adult", "aiDrama", "shortvideo", "recording", "live", "feed"].contains(cat)
        case .asmr:
            return cat == "asmr" || entry.type == "voice"
        case .game:
            return ["game", "onlineGame"].contains(cat) || entry.type == "game"
        case .community:
            return cat == "other"
        case .rankings:
            return entry.metadataOnly == true || entry.isReverseSearchOnly
        case .library:
            return false
        }
    }
}

enum ParkVideoSubfilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全部"
    case anime = "里番"
    case jav = "JAV"
    case adult = "综合视频"
    case aiDrama = "AI短剧"
    case shortvideo = "短视频"
    case feed = "吃瓜图文"
    case liveRecording = "直播录播"

    var id: String { rawValue }

    func matches(category: String) -> Bool {
        switch self {
        case .all: return true
        case .anime: return category == "anime"
        case .jav: return category == "jav"
        case .adult: return category == "adult"
        case .aiDrama: return category == "aiDrama"
        case .shortvideo: return category == "shortvideo"
        case .feed: return category == "feed"
        case .liveRecording: return category == "live" || category == "recording"
        }
    }
}

enum ParkComicSubfilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全部"
    case doujin = "本子漫画"
    case gallery = "写真 Cos"
    case illustration = "二次元插画"

    var id: String { rawValue }

    func matches(category: String) -> Bool {
        switch self {
        case .all: return true
        case .doujin: return category == "doujin"
        case .gallery: return category == "gallery"
        case .illustration: return category == "illustration"
        }
    }
}

// MARK: - Theme

enum ParkTheme {
    static let tint = Color.adaptive(light: 0xC84B61, dark: 0xFF7A90)
    static let wash = Color.adaptive(light: 0xC84B61, dark: 0xFF7A90, lightAlpha: 0.11, darkAlpha: 0.17)
    static let accentGold = Color.adaptive(light: 0xB87A19, dark: 0xF5C26B)

    static func color(fromHex hexString: String?, fallback: Color = tint) -> Color {
        guard var raw = hexString?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return fallback
        }
        if raw.hasPrefix("#") { raw.removeFirst() }
        guard raw.count == 6, let val = UInt32(raw, radix: 16) else { return fallback }
        return Color(hex: val)
    }
}

// MARK: - Index & Source Manifests

struct ParkSourcesIndexFile: Codable, Sendable {
    var name: String
    var apiVersion: Int
    var sources: [ParkIndexEntry]
}

struct ParkIndexEntry: Codable, Identifiable, Hashable, Sendable {
    var key: String
    var name: String
    var version: String
    var minAppVersion: String?
    var type: String
    var category: String
    var file: String
    var description: String?
    var reverseSearchCategory: String?
    var metadataOnly: Bool?

    var id: String { key }

    var isTavern: Bool {
        type == "tavern" || category == "tavern"
    }

    var isReverseSearchOnly: Bool {
        reverseSearchCategory != nil && !reverseSearchCategory!.isEmpty
    }
}

struct ParkImageDecryptSpec: Codable, Hashable, Sendable {
    var type: String
    var key: String
    var iv: String
}

struct ParkOptionChoice: Identifiable, Hashable, Sendable {
    var value: String
    var label: String
    var color: String?

    var id: String { value }

    init(value: String, label: String, color: String? = nil) {
        self.value = value
        self.label = label
        self.color = color
    }

    init?(dict: [String: Any]) {
        guard let v = ParkJSON.string(dict["value"]) else { return nil }
        self.value = v
        self.label = ParkJSON.string(dict["label"]) ?? v
        self.color = ParkJSON.string(dict["color"])
    }
}

struct ParkOptionSpec: Identifiable, Hashable, Sendable {
    var key: String
    var label: String
    var type: String // select | multi | number | text | password | switch
    var defaultString: String
    var defaultMulti: [String]
    var defaultBool: Bool
    var values: [ParkOptionChoice]
    var dynamic: Bool
    var dependsOn: [String]
    var description: String?

    var id: String { key }

    init?(dict: [String: Any]) {
        guard let key = ParkJSON.string(dict["key"]), !key.isEmpty else { return nil }
        self.key = key
        self.label = ParkJSON.string(dict["label"]) ?? key
        self.type = ParkJSON.string(dict["type"]) ?? "select"
        self.defaultString = ParkJSON.string(dict["default"]) ?? ""
        self.defaultMulti = (dict["default"] as? [Any])?.compactMap { ParkJSON.string($0) } ?? []
        self.defaultBool = (dict["default"] as? Bool) ?? false
        let rawChoices = (dict["values"] as? [[String: Any]]) ?? (dict["options"] as? [[String: Any]]) ?? []
        self.values = rawChoices.compactMap { ParkOptionChoice(dict: $0) }
        self.dynamic = (dict["dynamic"] as? Bool) ?? false
        self.dependsOn = (dict["dependsOn"] as? [Any])?.compactMap { ParkJSON.string($0) } ?? []
        self.description = ParkJSON.string(dict["description"])
    }
}

struct ParkFeedSpec: Identifiable, Hashable, Sendable {
    var key: String
    var label: String
    var options: [ParkOptionSpec]

    var id: String { key }

    init?(dict: [String: Any]) {
        guard let key = ParkJSON.string(dict["key"]), !key.isEmpty else { return nil }
        self.key = key
        self.label = ParkJSON.string(dict["label"]) ?? key
        self.options = ((dict["options"] as? [[String: Any]]) ?? []).compactMap { ParkOptionSpec(dict: $0) }
    }
}

struct ParkRankingSpec: Identifiable, Hashable, Sendable {
    var key: String
    var label: String
    var category: String
    var section: String
    var metric: String
    var feed: String?
    var options: [ParkOptionSpec]

    var id: String { key }

    init?(dict: [String: Any]) {
        guard let key = ParkJSON.string(dict["key"]), !key.isEmpty else { return nil }
        self.key = key
        self.label = ParkJSON.string(dict["label"]) ?? key
        self.category = ParkJSON.string(dict["category"]) ?? "other"
        self.section = ParkJSON.string(dict["section"]) ?? "site"
        self.metric = ParkJSON.string(dict["metric"]) ?? ""
        self.feed = ParkJSON.string(dict["feed"])
        self.options = ((dict["options"] as? [[String: Any]]) ?? []).compactMap { ParkOptionSpec(dict: $0) }
    }
}

struct ParkAccountField: Identifiable, Hashable, Sendable {
    var key: String
    var label: String
    var secret: Bool
    var id: String { key }

    init?(dict: [String: Any]) {
        guard let key = ParkJSON.string(dict["key"]) else { return nil }
        self.key = key
        self.label = ParkJSON.string(dict["label"]) ?? key
        self.secret = (dict["secret"] as? Bool) ?? false
    }
}

struct ParkAccountSpec: Hashable, Sendable {
    var type: String // password | cookies | session
    var title: String
    var hint: String?
    var required: Bool
    var loginUrl: String?
    var loginDomains: [String]
    var cookieUrl: String?
    var requiredCookies: [String]
    var fields: [ParkAccountField]

    init?(dict: [String: Any]?) {
        guard let dict, let type = ParkJSON.string(dict["type"]) else { return nil }
        self.type = type
        self.title = ParkJSON.string(dict["title"]) ?? "站点账号"
        self.hint = ParkJSON.string(dict["hint"])
        self.required = (dict["required"] as? Bool) ?? false
        self.loginUrl = ParkJSON.string(dict["loginUrl"])
        self.loginDomains = ((dict["loginDomains"] as? [Any]) ?? []).compactMap { ParkJSON.string($0) }
        self.cookieUrl = ParkJSON.string(dict["cookieUrl"])
        self.requiredCookies = ((dict["requiredCookies"] as? [Any]) ?? []).compactMap { ParkJSON.string($0) }
        self.fields = ((dict["fields"] as? [[String: Any]]) ?? []).compactMap { ParkAccountField(dict: $0) }
    }
}

struct ParkCapabilities: Hashable, Sendable {
    var feed: Bool = false
    var search: Bool = false
    var detail: Bool = false
    var chapter: Bool = false
    var resolveImage: Bool = false
    var videos: Bool = false
    var webVideo: Bool = false
    var textChapter: Bool = false
    var voiceDirectory: Bool = false
    var voiceResource: Bool = false
    var gameResources: Bool = false
    var resolveGameResource: Bool = false
    var onlineGame: Bool = false
    var rankings: Bool = false
    var reverseSearch: Bool = false
    var metadataSearch: Bool = false
    var metadataDetail: Bool = false
    var metadataMagnets: Bool = false
    var comments: Bool = false
    var random: Bool = false
    var filterOptions: Bool = false
    var resolveLink: Bool = false

    init(dict: [String: Any]?) {
        guard let dict else { return }
        feed = (dict["feed"] as? Bool) ?? false
        search = (dict["search"] as? Bool) ?? false
        detail = (dict["detail"] as? Bool) ?? false
        chapter = (dict["chapter"] as? Bool) ?? false
        resolveImage = (dict["resolveImage"] as? Bool) ?? false
        videos = (dict["videos"] as? Bool) ?? false
        webVideo = (dict["webVideo"] as? Bool) ?? false
        textChapter = (dict["textChapter"] as? Bool) ?? false
        voiceDirectory = (dict["voiceDirectory"] as? Bool) ?? false
        voiceResource = (dict["voiceResource"] as? Bool) ?? false
        gameResources = (dict["gameResources"] as? Bool) ?? false
        resolveGameResource = (dict["resolveGameResource"] as? Bool) ?? false
        onlineGame = (dict["onlineGame"] as? Bool) ?? false
        rankings = (dict["rankings"] as? Bool) ?? false
        reverseSearch = (dict["reverseSearch"] as? Bool) ?? false
        metadataSearch = (dict["metadataSearch"] as? Bool) ?? false
        metadataDetail = (dict["metadataDetail"] as? Bool) ?? false
        metadataMagnets = (dict["metadataMagnets"] as? Bool) ?? false
        comments = (dict["comments"] as? Bool) ?? false
        random = (dict["random"] as? Bool) ?? false
        filterOptions = (dict["filterOptions"] as? Bool) ?? false
        resolveLink = (dict["resolveLink"] as? Bool) ?? false
    }
}

struct ParkSourceManifest: Identifiable, Sendable {
    var key: String
    var name: String
    var version: String
    var type: String
    var category: String
    var color: String?
    var description: String?
    var homepage: String?
    var domains: [String]
    var networkOrigin: String?
    var chatDomains: [String]
    var mediaReferrerDomains: [String]
    var linkPatterns: [String]
    var idPattern: String?
    var idExample: String?
    var defaultFeed: String?
    var anonymousDefaultFeed: String?
    var browseLayout: String?
    var feeds: [ParkFeedSpec]
    var searchFilters: [ParkOptionSpec]
    var searchHint: String?
    var settings: [ParkOptionSpec]
    var rankings: [ParkRankingSpec]
    var imageHeaders: [String: String]
    var imageDecrypt: ParkImageDecryptSpec?
    var account: ParkAccountSpec?
    var capabilities: ParkCapabilities
    var metadataOnly: Bool
    var reverseSearchCategory: String?

    var id: String { key }

    /// All host/domain patterns this plugin is authorized to send native HTTP requests to.
    var allowedRequestDomains: [String] {
        var result: [String] = []
        func appendNormalized(_ raw: String?) {
            guard let raw else { return }
            var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !cleaned.isEmpty else { return }
            if cleaned.hasPrefix("*.") {
                cleaned = String(cleaned.dropFirst(2))
            }
            if let colon = cleaned.firstIndex(of: ":"), !cleaned.contains("]") {
                cleaned = String(cleaned[..<colon])
            }
            cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard !cleaned.isEmpty, !result.contains(cleaned) else { return }
            result.append(cleaned)
        }
        func appendURLHost(_ rawURL: String?) {
            guard let rawURL, let url = URL(string: rawURL), let host = url.host else { return }
            appendNormalized(host)
        }

        for d in domains { appendNormalized(d) }
        appendURLHost(homepage)
        appendURLHost(networkOrigin)
        appendURLHost(account?.loginUrl)
        appendURLHost(account?.cookieUrl)
        for d in account?.loginDomains ?? [] { appendNormalized(d) }
        for d in chatDomains { appendNormalized(d) }
        for d in mediaReferrerDomains { appendNormalized(d) }
        return result
    }

    /// Strict host/domain list authorized to share or import site cookies.
    var allowedCookieDomains: [String] {
        var result: [String] = []
        func appendNormalized(_ raw: String?) {
            guard let raw else { return }
            let cleaned = raw
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .trimmingCharacters(in: CharacterSet(charactersIn: "*."))
            guard !cleaned.isEmpty, !result.contains(cleaned) else { return }
            result.append(cleaned)
        }
        func appendURLHost(_ rawURL: String?) {
            guard let rawURL, let url = URL(string: rawURL), let host = url.host else { return }
            appendNormalized(host)
        }

        for d in domains { appendNormalized(d) }
        appendURLHost(homepage)
        appendURLHost(networkOrigin)
        appendURLHost(account?.loginUrl)
        appendURLHost(account?.cookieUrl)
        for d in account?.loginDomains ?? [] { appendNormalized(d) }
        return result
    }

    var resolvedEntryFeedKey: String? {
        if let anon = anonymousDefaultFeed, feeds.contains(where: { $0.key == anon }) {
            return anon
        }
        if let def = defaultFeed, feeds.contains(where: { $0.key == def }) {
            return def
        }
        let preferred = ["promote", "recommend", "featured", "rank", "ranking", "toplist", "popular", "hot", "trending"]
        for cand in preferred {
            if let hit = feeds.first(where: { $0.key == cand }) {
                return hit.key
            }
        }
        return feeds.first?.key
    }

    init(dict: [String: Any]) {
        self.key = ParkJSON.string(dict["key"]) ?? ""
        self.name = ParkJSON.string(dict["name"]) ?? self.key
        self.version = ParkJSON.string(dict["version"]) ?? "0.0.1"
        self.type = ParkJSON.string(dict["type"]) ?? "comic"
        self.category = ParkJSON.string(dict["category"]) ?? "other"
        self.color = ParkJSON.string(dict["color"])
        self.description = ParkJSON.string(dict["description"])
        self.homepage = ParkJSON.string(dict["homepage"])
        self.domains = ((dict["domains"] as? [Any]) ?? []).compactMap { ParkJSON.string($0) }
        self.networkOrigin = ParkJSON.string((dict["network"] as? [String: Any])?["origin"])
        self.chatDomains = (((dict["chat"] as? [String: Any])?["domains"] as? [Any]) ?? []).compactMap { ParkJSON.string($0) }
        self.mediaReferrerDomains = (((dict["media"] as? [String: Any])?["referrerDomains"] as? [Any]) ?? []).compactMap { ParkJSON.string($0) }
        self.linkPatterns = ((dict["linkPatterns"] as? [Any]) ?? []).compactMap { ParkJSON.string($0) }
        self.idPattern = ParkJSON.string(dict["idPattern"])
        self.idExample = ParkJSON.string(dict["idExample"])
        self.defaultFeed = ParkJSON.string(dict["defaultFeed"])
        self.anonymousDefaultFeed = ParkJSON.string(dict["anonymousDefaultFeed"])
        self.browseLayout = ParkJSON.string(dict["browseLayout"])
        self.feeds = ((dict["feeds"] as? [[String: Any]]) ?? []).compactMap { ParkFeedSpec(dict: $0) }
        self.searchFilters = ((dict["searchFilters"] as? [[String: Any]]) ?? []).compactMap { ParkOptionSpec(dict: $0) }
        self.searchHint = ParkJSON.string(dict["searchHint"])
        self.settings = ((dict["settings"] as? [[String: Any]]) ?? []).compactMap { ParkOptionSpec(dict: $0) }
        self.rankings = ((dict["rankings"] as? [[String: Any]]) ?? []).compactMap { ParkRankingSpec(dict: $0) }
        self.imageHeaders = ParkJSON.stringDict(dict["imageHeaders"])
        if let dec = dict["imageDecrypt"] as? [String: Any],
           let dtype = ParkJSON.string(dec["type"]),
           let dkey = ParkJSON.string(dec["key"]),
           let div = ParkJSON.string(dec["iv"]) {
            self.imageDecrypt = ParkImageDecryptSpec(type: dtype, key: dkey, iv: div)
        } else {
            self.imageDecrypt = nil
        }
        self.account = ParkAccountSpec(dict: dict["account"] as? [String: Any])
        let capDict = dict["capabilities"] as? [String: Any]
        var parsedCapabilities = ParkCapabilities(dict: capDict)
        parsedCapabilities.feed = (capDict?["feed"] as? Bool) ?? !self.feeds.isEmpty
        self.capabilities = parsedCapabilities
        self.metadataOnly = (dict["metadataOnly"] as? Bool) ?? false
        self.reverseSearchCategory = ParkJSON.string(dict["reverseSearchCategory"])
    }
}

// MARK: - Work Items, Pages & Details

struct ParkWorkItem: Identifiable, Codable, Hashable, Sendable {
    var sourceKey: String
    var sourceName: String
    var sourceColor: String?
    var workId: String
    var title: String
    var subtitle: String
    var cover: String
    var coverImages: [String]
    var coverBlurred: Bool
    var coverAspect: Double?
    var pages: Int?
    var rating: Double?
    var likes: Int?
    var views: Int?
    var language: String?
    var category: String?
    var badge: String?
    var badgeColor: String?
    var duration: String?
    var uploaded: String?
    var tags: [String]
    var authors: [String]
    var uploader: String?
    var mediaKind: String // novel | comic | video | voice | game | article | mixed
    var workCode: String?
    var editions: [String]
    var commentsAvailable: Bool?
    var previewOnly: Bool

    var id: String { "\(sourceKey)::\(workId)" }

    var effectiveCover: String {
        if !cover.isEmpty { return cover }
        return coverImages.first ?? ""
    }

    init(
        sourceKey: String,
        sourceName: String,
        sourceColor: String?,
        defaultMediaKind: String,
        dict: [String: Any]
    ) {
        self.sourceKey = sourceKey
        self.sourceName = sourceName
        self.sourceColor = sourceColor
        self.workId = ParkJSON.string(dict["id"]) ?? UUID().uuidString
        self.title = ParkJSON.string(dict["title"]) ?? self.workId
        self.subtitle = ParkJSON.string(dict["subtitle"]) ?? ParkJSON.string(dict["text"]) ?? ""
        self.cover = ParkJSON.string(dict["cover"]) ?? ""
        self.coverImages = ((dict["coverImages"] as? [Any]) ?? []).compactMap { ParkJSON.string($0) }
        self.coverBlurred = (dict["coverBlurred"] as? Bool) ?? false
        self.coverAspect = ParkJSON.double(dict["coverAspect"])
        self.pages = ParkJSON.int(dict["pages"])
        self.rating = ParkJSON.double(dict["rating"])
        self.likes = ParkJSON.int(dict["likes"])
        self.views = ParkJSON.int(dict["views"])
        self.language = ParkJSON.string(dict["language"])
        self.category = ParkJSON.string(dict["category"])
        self.badge = ParkJSON.string(dict["badge"])
        self.badgeColor = ParkJSON.string(dict["badgeColor"])
        if let durNum = ParkJSON.int(dict["duration"]), durNum > 0 {
            self.duration = Self.formatDuration(durNum)
        } else {
            self.duration = ParkJSON.string(dict["duration"])
        }
        self.uploaded = ParkJSON.string(dict["uploaded"]) ?? ParkJSON.string(dict["date"])
        self.tags = ((dict["tags"] as? [Any]) ?? []).compactMap { item -> String? in
            if let s = ParkJSON.string(item) { return s }
            if let d = item as? [String: Any] { return ParkJSON.string(d["name"]) }
            return nil
        }
        self.authors = ((dict["authors"] as? [Any]) ?? []).compactMap { ParkJSON.string($0) }
        self.uploader = ParkJSON.string(dict["uploader"])
        self.mediaKind = ParkJSON.string(dict["mediaKind"]) ?? defaultMediaKind
        self.workCode = ParkJSON.string(dict["workCode"])
        self.editions = ((dict["editions"] as? [Any]) ?? []).compactMap { ParkJSON.string($0) }
        self.commentsAvailable = dict["commentsAvailable"] as? Bool
        self.previewOnly = (dict["previewOnly"] as? Bool) ?? false
    }

    static func formatDuration(_ seconds: Int) -> String {
        let hrs = seconds / 3600
        let mins = (seconds % 3600) / 60
        let secs = seconds % 60
        if hrs > 0 {
            return String(format: "%d:%02d:%02d", hrs, mins, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }
}

struct ParkWorkSection: Identifiable, Sendable {
    var id: String
    var title: String
    var items: [ParkWorkItem]
}

struct ParkWorkPage: Sendable {
    var items: [ParkWorkItem]
    var sections: [ParkWorkSection]
    var page: Int
    var totalPages: Int?
    var total: Int?
    var hasNext: Bool
    var cursor: String?

    init(
        sourceKey: String,
        sourceName: String,
        sourceColor: String?,
        defaultMediaKind: String,
        dict: [String: Any]
    ) {
        let rawItems = (dict["items"] as? [[String: Any]]) ?? []
        var parsedItems = rawItems.map {
            ParkWorkItem(
                sourceKey: sourceKey,
                sourceName: sourceName,
                sourceColor: sourceColor,
                defaultMediaKind: defaultMediaKind,
                dict: $0
            )
        }.filter { $0.mediaKind != "tavern" }

        let rawSections = (dict["sections"] as? [[String: Any]]) ?? []
        self.sections = rawSections.enumerated().map { idx, sec in
            let title = ParkJSON.string(sec["title"]) ?? "分区 \(idx + 1)"
            let sItems = ((sec["items"] as? [[String: Any]]) ?? []).map {
                ParkWorkItem(
                    sourceKey: sourceKey,
                    sourceName: sourceName,
                    sourceColor: sourceColor,
                    defaultMediaKind: defaultMediaKind,
                    dict: $0
                )
            }.filter { $0.mediaKind != "tavern" }
            if parsedItems.isEmpty {
                parsedItems.append(contentsOf: sItems)
            }
            return ParkWorkSection(id: "\(idx)-\(title)", title: title, items: sItems)
        }
        self.items = parsedItems
        self.page = ParkJSON.int(dict["page"]) ?? 1
        self.totalPages = ParkJSON.int(dict["totalPages"])
        self.total = ParkJSON.int(dict["total"])
        self.hasNext = (dict["hasNext"] as? Bool) ?? false
        self.cursor = ParkJSON.string(dict["cursor"])
    }
}

struct ParkTagItem: Identifiable, Hashable, Sendable {
    var name: String
    var displayName: String
    var keyword: String
    var filters: [String: String]
    var count: Int?

    var id: String { "\(name)::\(keyword)" }
}

struct ParkTagGroup: Identifiable, Hashable, Sendable {
    var namespace: String
    var label: String
    var tags: [ParkTagItem]

    var id: String { "\(namespace)::\(label)" }
}

struct ParkChapter: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var title: String
}

struct ParkArticleBlock: Identifiable, Hashable, Sendable {
    var id: String
    var type: String // text | image | video
    var text: String?
    var url: String?
    var videoId: String?
    var preview: String?

    init(index: Int, dict: [String: Any]) {
        self.id = "block-\(index)"
        self.type = ParkJSON.string(dict["type"]) ?? "text"
        self.text = ParkJSON.string(dict["text"])
        self.url = ParkJSON.string(dict["url"])
        self.videoId = ParkJSON.string(dict["id"])
        self.preview = ParkJSON.string(dict["preview"])
    }
}

struct ParkVoiceNode: Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var type: String // directory | audio | video | subtitle | image | script | other
    var subtitleLanguage: String?
    var subtitleIds: [String]
    var duration: String?
    var size: String?

    var isPlayable: Bool { type == "audio" || type == "video" }
    var isDirectory: Bool { type == "directory" }

    init?(dict: [String: Any]) {
        guard let id = ParkJSON.string(dict["id"]), !id.isEmpty else { return nil }
        self.id = id
        self.name = ParkJSON.string(dict["name"]) ?? ParkJSON.string(dict["title"]) ?? id
        self.type = ParkJSON.string(dict["type"]) ?? "other"
        self.subtitleLanguage = ParkJSON.string(dict["subtitleLanguage"])
        self.subtitleIds = ((dict["subtitleIds"] as? [Any]) ?? []).compactMap { ParkJSON.string($0) }
        if let sec = ParkJSON.int(dict["duration"]), sec > 0 {
            self.duration = ParkWorkItem.formatDuration(sec)
        } else {
            self.duration = ParkJSON.string(dict["duration"])
        }
        self.size = ParkJSON.string(dict["size"])
    }
}

struct ParkWorkDetail: Sendable {
    var item: ParkWorkItem
    var url: String?
    var description: String
    var size: String?
    var commentsCount: Int?
    var tagGroups: [ParkTagGroup]
    var chapters: [ParkChapter]
    var singleChapterId: String
    var blocks: [ParkArticleBlock]
    var voiceRoot: ParkVoiceNode?
    var voiceSubtitles: [String: [String]]
    var related: [ParkWorkItem]
    var relatedSections: [ParkWorkSection]

    var effectiveChapters: [ParkChapter] {
        if !chapters.isEmpty { return chapters }
        return [ParkChapter(id: singleChapterId, title: "正篇")]
    }

    init(
        sourceKey: String,
        sourceName: String,
        sourceColor: String?,
        defaultMediaKind: String,
        dict: [String: Any],
        translator: ParkTagTranslator
    ) {
        self.item = ParkWorkItem(
            sourceKey: sourceKey,
            sourceName: sourceName,
            sourceColor: sourceColor,
            defaultMediaKind: defaultMediaKind,
            dict: dict
        )
        self.url = ParkJSON.string(dict["url"])
        self.description = ParkJSON.string(dict["description"]) ?? ""
        self.size = ParkJSON.string(dict["size"])
        self.commentsCount = ParkJSON.int(dict["comments"])
        self.singleChapterId = ParkJSON.string(dict["singleChapterId"]) ?? "_"

        if let rawChaps = dict["chapters"] as? [[String: Any]] {
            self.chapters = rawChaps.compactMap { c in
                guard let cid = ParkJSON.string(c["id"]), !cid.isEmpty else { return nil }
                return ParkChapter(id: cid, title: ParkJSON.string(c["title"]) ?? cid)
            }
        } else {
            self.chapters = []
        }

        // Parse structured tag groups or flat tags array
        var groups: [ParkTagGroup] = []
        if let rawGroups = dict["tags"] as? [[String: Any]] {
            for g in rawGroups {
                let ns = ParkJSON.string(g["namespace"]) ?? ""
                let label = ParkJSON.string(g["label"]) ?? (ns.isEmpty ? "标签" : ns)
                let rawTags = (g["tags"] as? [[String: Any]]) ?? []
                let items: [ParkTagItem] = rawTags.compactMap { t in
                    guard let name = ParkJSON.string(t["name"]), !name.isEmpty else { return nil }
                    let keyword = ParkJSON.string(t["keyword"]) ?? name
                    let filters = ParkJSON.stringDict(t["filters"])
                    let count = ParkJSON.int(t["count"])
                    let zh = translator.translate(tag: name, namespace: ns, sourceKey: sourceKey)
                    return ParkTagItem(name: name, displayName: zh, keyword: keyword, filters: filters, count: count)
                }
                if !items.isEmpty {
                    groups.append(ParkTagGroup(namespace: ns, label: label, tags: items))
                }
            }
        } else if let flatTags = dict["tags"] as? [Any] {
            let items: [ParkTagItem] = flatTags.compactMap { raw in
                guard let name = ParkJSON.string(raw), !name.isEmpty else { return nil }
                let zh = translator.translate(tag: name, namespace: nil, sourceKey: sourceKey)
                return ParkTagItem(name: name, displayName: zh, keyword: name, filters: [:], count: nil)
            }
            if !items.isEmpty {
                groups.append(ParkTagGroup(namespace: "tag", label: "标签", tags: items))
            }
        }
        self.tagGroups = groups

        let rawBlocks = (dict["blocks"] as? [[String: Any]]) ?? []
        self.blocks = rawBlocks.enumerated().map { idx, b in ParkArticleBlock(index: idx, dict: b) }

        if let vr = dict["voiceRoot"] as? [String: Any] {
            self.voiceRoot = ParkVoiceNode(dict: vr)
        } else {
            self.voiceRoot = nil
        }

        var vSubs: [String: [String]] = [:]
        if let vs = dict["voiceSubtitles"] as? [String: Any] {
            for (k, v) in vs {
                if let arr = v as? [Any] {
                    vSubs[k] = arr.compactMap { ParkJSON.string($0) }
                }
            }
        }
        self.voiceSubtitles = vSubs

        self.related = ((dict["related"] as? [[String: Any]]) ?? []).map {
            ParkWorkItem(
                sourceKey: sourceKey,
                sourceName: sourceName,
                sourceColor: sourceColor,
                defaultMediaKind: defaultMediaKind,
                dict: $0
            )
        }
        self.relatedSections = ((dict["relatedSections"] as? [[String: Any]]) ?? []).enumerated().map { idx, sec in
            let title = ParkJSON.string(sec["title"]) ?? "关联推荐"
            let sItems = ((sec["items"] as? [[String: Any]]) ?? []).map {
                ParkWorkItem(
                    sourceKey: sourceKey,
                    sourceName: sourceName,
                    sourceColor: sourceColor,
                    defaultMediaKind: defaultMediaKind,
                    dict: $0
                )
            }
            return ParkWorkSection(id: "rel-\(idx)-\(title)", title: title, items: sItems)
        }
    }
}

// MARK: - Media Content Payloads (Novel, Comic, Video, Voice, Game, Rankings, Reverse Search)

struct ParkNovelChapterContent: Codable, Sendable {
    var title: String
    var paragraphs: [String]

    init(dict: [String: Any]) {
        self.title = ParkJSON.string(dict["title"]) ?? ""
        self.paragraphs = ((dict["paragraphs"] as? [Any]) ?? []).compactMap { ParkJSON.string($0) }
    }
}

struct ParkComicPage: Identifiable, Hashable, Sendable {
    var index: Int
    var url: String?
    var token: String?
    var headers: [String: String]
    var fallbacks: [String]
    var width: Int?
    var height: Int?
    var unscrambleSegments: Int

    var id: Int { index }

    init(index: Int, raw: Any) {
        self.index = index
        if let str = raw as? String {
            self.url = str
            self.token = nil
            self.headers = [:]
            self.fallbacks = []
            self.width = nil
            self.height = nil
            self.unscrambleSegments = 0
            return
        }
        let dict = (raw as? [String: Any]) ?? [:]
        self.url = ParkJSON.string(dict["url"])
        self.token = ParkJSON.string(dict["token"])
        self.headers = ParkJSON.stringDict(dict["headers"])
        self.fallbacks = ((dict["fallbacks"] as? [Any]) ?? []).compactMap { ParkJSON.string($0) }
        self.width = ParkJSON.int(dict["width"])
        self.height = ParkJSON.int(dict["height"])
        if let tf = dict["transform"] as? [String: Any],
           ParkJSON.string(tf["type"]) == "unscramble-strips",
           let seg = ParkJSON.int(tf["segments"]), seg > 1 {
            self.unscrambleSegments = seg
        } else {
            self.unscrambleSegments = 0
        }
    }
}

struct ParkVideoStream: Identifiable, Hashable, Sendable {
    var id: String
    var quality: Int
    var label: String
    var url: String
    var headers: [String: String]
    var format: String // mp4 | hls
    var preferred: Bool

    init?(index: Int, dict: [String: Any]) {
        guard let url = ParkJSON.string(dict["url"]), !url.isEmpty else { return nil }
        self.url = url
        self.quality = ParkJSON.int(dict["quality"]) ?? 0
        self.label = ParkJSON.string(dict["label"]) ?? (quality > 0 ? "\(quality)P" : "原画")
        self.headers = ParkJSON.stringDict(dict["headers"])
        self.format = ParkJSON.string(dict["format"]) ?? (url.lowercased().contains(".m3u8") ? "hls" : "mp4")
        self.preferred = (dict["preferred"] as? Bool) ?? false
        self.id = "\(index)-\(label)-\(url.hashValue)"
    }
}

struct ParkWebVideoTarget: Hashable, Sendable {
    var url: String
    var navigationDomains: [String]
    var frameDomains: [String]

    init?(dict: [String: Any]) {
        guard let url = ParkJSON.string(dict["url"]), !url.isEmpty else { return nil }
        self.url = url
        self.navigationDomains = ((dict["navigationDomains"] as? [Any]) ?? []).compactMap { ParkJSON.string($0) }
        self.frameDomains = ((dict["frameDomains"] as? [Any]) ?? []).compactMap { ParkJSON.string($0) }
    }
}

struct ParkGameChannel: Identifiable, Hashable, Sendable {
    var id: String
    var kind: String // direct | external
    var label: String
    var size: String?
    var requiresReply: Bool
    var replyText: String?

    init?(dict: [String: Any]) {
        guard let id = ParkJSON.string(dict["id"]), !id.isEmpty else { return nil }
        self.id = id
        self.kind = ParkJSON.string(dict["kind"]) ?? "external"
        self.label = ParkJSON.string(dict["label"]) ?? id
        self.size = ParkJSON.string(dict["size"])
        self.requiresReply = (dict["requiresReply"] as? Bool) ?? false
        self.replyText = ParkJSON.string(dict["replyText"])
    }
}

struct ParkGameResource: Identifiable, Hashable, Sendable {
    var id: String
    var title: String
    var version: String?
    var size: String?
    var status: String
    var testStatus: String
    var channels: [ParkGameChannel]

    init?(dict: [String: Any]) {
        guard let id = ParkJSON.string(dict["id"]), !id.isEmpty else { return nil }
        self.id = id
        self.title = ParkJSON.string(dict["title"]) ?? ""
        self.version = ParkJSON.string(dict["version"])
        self.size = ParkJSON.string(dict["size"])
        self.status = ParkJSON.string(dict["status"]) ?? "valid"
        self.testStatus = ParkJSON.string(dict["testStatus"]) ?? "unknown"
        self.channels = ((dict["channels"] as? [[String: Any]]) ?? []).compactMap { ParkGameChannel(dict: $0) }
    }
}

struct ParkResolvedGameLink: Hashable, Sendable {
    var kind: String
    var url: String
    var urls: [String]
    var filename: String?
    var extractionCode: String
    var extractionCodes: [String]
    var archivePassword: String

    init?(dict: [String: Any]) {
        let primary = ParkJSON.string(dict["url"]) ?? ""
        let list = ((dict["urls"] as? [Any]) ?? []).compactMap { ParkJSON.string($0) }
        let resolvedURL = !primary.isEmpty ? primary : (list.first ?? "")
        guard !resolvedURL.isEmpty else { return nil }
        self.kind = ParkJSON.string(dict["kind"]) ?? "external"
        self.url = resolvedURL
        self.urls = list.isEmpty ? [resolvedURL] : list
        self.filename = ParkJSON.string(dict["filename"])
        self.extractionCode = ParkJSON.string(dict["extractionCode"]) ?? ""
        self.extractionCodes = ((dict["extractionCodes"] as? [Any]) ?? []).compactMap { ParkJSON.string($0) }
        self.archivePassword = ParkJSON.string(dict["archivePassword"]) ?? ""
    }
}

struct ParkOnlineGameTarget: Hashable, Sendable {
    var kind: String // html | flash
    var url: String
    var player: String?
    var navigationDomains: [String]

    init?(dict: [String: Any]) {
        guard let url = ParkJSON.string(dict["url"]), !url.isEmpty else { return nil }
        self.kind = ParkJSON.string(dict["kind"]) ?? "html"
        self.url = url
        self.player = ParkJSON.string(dict["player"])
        self.navigationDomains = ((dict["navigationDomains"] as? [Any]) ?? []).compactMap { ParkJSON.string($0) }
    }
}

struct ParkRankingItem: Identifiable, Hashable, Sendable {
    var id: String
    var workId: String?
    var rank: Int
    var title: String
    var subtitle: String
    var cover: String
    var keyword: String
    var url: String?

    init(index: Int, dict: [String: Any]) {
        let rawId = ParkJSON.string(dict["id"]) ?? "\(index)"
        self.id = "\(index)-\(rawId)"
        self.workId = ParkJSON.string(dict["workId"]) ?? ParkJSON.string(dict["id"])
        self.rank = ParkJSON.int(dict["rank"]) ?? (index + 1)
        self.title = ParkJSON.string(dict["title"]) ?? rawId
        self.subtitle = ParkJSON.string(dict["subtitle"]) ?? ""
        self.cover = ParkJSON.string(dict["cover"]) ?? ""
        self.keyword = ParkJSON.string(dict["keyword"]) ?? self.title
        self.url = ParkJSON.string(dict["url"])
    }
}

struct ParkMetadataCandidate: Identifiable, Hashable, Sendable {
    var sourceKey: String
    var sourceName: String
    var itemId: String
    var code: String
    var title: String
    var url: String
    var cover: String

    var id: String { "\(sourceKey)::\(itemId)" }

    init?(sourceKey: String, sourceName: String, dict: [String: Any]) {
        guard let itemId = ParkJSON.string(dict["id"]), !itemId.isEmpty else { return nil }
        self.sourceKey = sourceKey
        self.sourceName = sourceName
        self.itemId = itemId
        self.code = ParkJSON.string(dict["code"]) ?? ""
        self.title = ParkJSON.string(dict["title"]) ?? itemId
        self.url = ParkJSON.string(dict["url"]) ?? ""
        self.cover = ParkJSON.string(dict["cover"]) ?? ""
    }
}

struct ParkMagnetItem: Identifiable, Hashable, Sendable {
    var url: String
    var name: String
    var size: String
    var date: String
    var tags: [String]

    var id: String { url }

    init?(dict: [String: Any]) {
        guard let url = ParkJSON.string(dict["url"]), url.lowercased().hasPrefix("magnet:") else { return nil }
        self.url = url
        self.name = ParkJSON.string(dict["name"]) ?? "磁力链接"
        self.size = ParkJSON.string(dict["size"]) ?? ""
        self.date = ParkJSON.string(dict["date"]) ?? ""
        self.tags = ((dict["tags"] as? [Any]) ?? []).compactMap { ParkJSON.string($0) }
    }
}

struct ParkMetadataDetail: Sendable {
    var code: String
    var title: String
    var url: String
    var cover: String
    var description: String
    var releaseDate: String
    var duration: String
    var director: String
    var studio: String
    var actors: [String]
    var tags: [String]
    var previewImages: [String]

    init(dict: [String: Any]) {
        self.code = ParkJSON.string(dict["code"]) ?? ""
        self.title = ParkJSON.string(dict["title"]) ?? self.code
        self.url = ParkJSON.string(dict["url"]) ?? ""
        self.cover = ParkJSON.string(dict["cover"]) ?? ""
        self.description = ParkJSON.string(dict["description"]) ?? ""
        self.releaseDate = ParkJSON.string(dict["releaseDate"]) ?? ""
        self.duration = ParkJSON.string(dict["duration"]) ?? ""
        self.director = ParkJSON.string(dict["director"]) ?? ""
        self.studio = ParkJSON.string(dict["studio"]) ?? ParkJSON.string(dict["publisher"]) ?? ""
        self.actors = ((dict["actors"] as? [Any]) ?? []).compactMap { ParkJSON.string($0) }
        self.tags = ((dict["tags"] as? [Any]) ?? []).compactMap { ParkJSON.string($0) }
        self.previewImages = ((dict["images"] as? [Any]) ?? []).compactMap { item -> String? in
            if let s = ParkJSON.string(item) { return s }
            if let d = item as? [String: Any] {
                return ParkJSON.string(d["url"]) ?? ParkJSON.string(d["thumbnail"])
            }
            return nil
        }
    }
}

struct ParkReverseMatch: Identifiable, Hashable, Sendable {
    var id: String
    var sourceKey: String
    var sourceName: String
    var title: String
    var keyword: String?
    var description: String
    var url: String?
    var similarity: Double?
    var uncertain: Bool
    var episode: String?
    var fromSeconds: Double?
    var imageURL: String?

    init?(index: Int, sourceKey: String, sourceName: String, dict: [String: Any]) {
        guard let title = ParkJSON.string(dict["title"]), !title.isEmpty else { return nil }
        self.id = "\(sourceKey)-\(index)-\(title)"
        self.sourceKey = sourceKey
        self.sourceName = sourceName
        self.title = title
        self.keyword = ParkJSON.string(dict["keyword"])
        self.description = ParkJSON.string(dict["description"]) ?? ""
        self.url = ParkJSON.string(dict["url"])
        self.similarity = ParkJSON.double(dict["similarity"])
        self.uncertain = (dict["uncertain"] as? Bool) ?? false
        self.episode = ParkJSON.string(dict["episode"])
        self.fromSeconds = ParkJSON.double(dict["from"])
        if let imgs = dict["images"] as? [[String: Any]], let first = imgs.first {
            self.imageURL = ParkJSON.string(first["url"])
        } else {
            self.imageURL = nil
        }
    }
}

struct ParkCommentItem: Identifiable, Hashable, Sendable {
    var id: String
    var authorName: String
    var avatarURL: String?
    var date: String
    var likes: Int
    var text: String
    var replies: [ParkCommentItem]

    init?(dict: [String: Any]) {
        guard let id = ParkJSON.string(dict["id"]), !id.isEmpty else { return nil }
        self.id = id
        let author = (dict["author"] as? [String: Any]) ?? [:]
        self.authorName = ParkJSON.string(author["name"]) ?? "匿名"
        self.avatarURL = ParkJSON.string(author["avatar"])
        self.date = ParkJSON.string(dict["date"]) ?? ""
        self.likes = ParkJSON.int(dict["likes"]) ?? 0
        let parts = (dict["body"] as? [[String: Any]]) ?? []
        self.text = parts.compactMap { part -> String? in
            if let t = ParkJSON.string(part["text"]), !t.isEmpty { return t }
            if let u = ParkJSON.string(part["url"]), !u.isEmpty { return u }
            return nil
        }.joined()
        self.replies = ((dict["replies"] as? [[String: Any]]) ?? []).compactMap { ParkCommentItem(dict: $0) }
    }
}

// MARK: - Persistence Models (Favorites & Reading/Playback History)

struct ParkSavedRecord: Identifiable, Codable, Hashable, Sendable {
    var item: ParkWorkItem
    var savedAt: Date
    var lastChapterId: String?
    var lastChapterTitle: String?
    var progressValue: Double // Novel scroll ratio 0..1, Comic page index, or Video seconds
    var progressLabel: String?

    var id: String { item.id }
}

// MARK: - Structured Plugin Error

struct ParkPluginError: LocalizedError, Equatable, Sendable {
    var code: String
    var message: String
    var url: String?
    var status: Int?
    var sourceKey: String?

    var errorDescription: String? { message }

    var needsWebVerification: Bool {
        code == "CLOUDFLARE" || code == "CONFIRM_REQUIRED"
    }

    var needsLogin: Bool {
        code == "LOGIN_REQUIRED" || code == "AUTH"
    }
}

// MARK: - Chinese Tag Translation Pack

struct ParkTagTranslator: Sendable {
    private let common: [String: String]
    private let bySource: [String: [String: String]]

    init(common: [String: String] = [:], bySource: [String: [String: String]] = [:]) {
        self.common = common
        self.bySource = bySource
    }

    static func loadFromBundle(bundle: Bundle = .main) -> ParkTagTranslator {
        let candidates: [URL?] = [
            bundle.url(forResource: "Park", withExtension: nil)?.appendingPathComponent("tags_zh.json"),
            bundle.url(forResource: "tags_zh", withExtension: "json"),
        ]
        guard let url = candidates.compactMap({ $0 }).first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let data = try? Data(contentsOf: url),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ParkTagTranslator()
        }
        let common = (raw["common"] as? [String: String]) ?? [:]
        let bySource = (raw["bySource"] as? [String: [String: String]]) ?? [:]
        return ParkTagTranslator(common: common, bySource: bySource)
    }

    func translate(tag: String, namespace: String?, sourceKey: String?) -> String {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return tag }

        var keysToTry: [String] = []
        if let ns = namespace, !ns.isEmpty {
            keysToTry.append("\(ns):\(trimmed)")
            keysToTry.append("\(ns.lowercased()):\(trimmed.lowercased())")
        }
        keysToTry.append(trimmed)
        keysToTry.append(trimmed.lowercased())
        if let colon = trimmed.firstIndex(of: ":") {
            let bare = String(trimmed[trimmed.index(after: colon)...])
            keysToTry.append(bare)
            keysToTry.append(bare.lowercased())
        }

        if let src = sourceKey, let srcMap = bySource[src] {
            for k in keysToTry {
                if let hit = srcMap[k], !hit.isEmpty { return hit }
            }
        }
        for k in keysToTry {
            if let hit = common[k], !hit.isEmpty { return hit }
        }
        if let colon = trimmed.firstIndex(of: ":") {
            return String(trimmed[trimmed.index(after: colon)...])
        }
        return trimmed
    }
}

// MARK: - ASMR Subtitle Parser (.lrc / .vtt / .srt)

struct ParkSubtitleCue: Identifiable, Equatable, Sendable {
    var id: Int
    var startTime: Double
    var endTime: Double
    var text: String
}

enum ParkSubtitleParser {
    static func parse(_ rawText: String) -> [ParkSubtitleCue] {
        let normalized = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if normalized.contains("-->") {
            return parseVttOrSrt(normalized)
        }
        return parseLrc(normalized)
    }

    private static func parseLrc(_ content: String) -> [ParkSubtitleCue] {
        // Matches [mm:ss.xx] or [hh:mm:ss.xxx]
        let pattern = #"\[(\d{1,2}):(\d{2})(?:[.:](\d{1,3}))?\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var entries: [(Double, String)] = []

        for line in content.split(separator: "\n", omittingEmptySubsequences: false) {
            let str = String(line)
            let nsRange = NSRange(str.startIndex..<str.endIndex, in: str)
            let matches = regex.matches(in: str, range: nsRange)
            guard !matches.isEmpty else { continue }
            let lastMatch = matches[matches.count - 1]
            let lyricStart = str.index(str.startIndex, offsetBy: lastMatch.range.location + lastMatch.range.length)
            let text = String(str[lyricStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }

            for m in matches {
                guard let r1 = Range(m.range(at: 1), in: str),
                      let r2 = Range(m.range(at: 2), in: str),
                      let mins = Double(str[r1]),
                      let secs = Double(str[r2]) else { continue }
                var frac = 0.0
                if m.range(at: 3).location != NSNotFound, let r3 = Range(m.range(at: 3), in: str) {
                    let rawFrac = String(str[r3])
                    let denom = pow(10.0, Double(rawFrac.count))
                    frac = (Double(rawFrac) ?? 0) / denom
                }
                entries.append((mins * 60 + secs + frac, text))
            }
        }

        entries.sort { $0.0 < $1.0 }
        return entries.enumerated().map { idx, pair in
            let nextStart = idx + 1 < entries.count ? entries[idx + 1].0 : (pair.0 + 8.0)
            return ParkSubtitleCue(id: idx, startTime: pair.0, endTime: max(pair.0 + 0.5, nextStart), text: pair.1)
        }
    }

    private static func parseVttOrSrt(_ content: String) -> [ParkSubtitleCue] {
        let blocks = content.components(separatedBy: "\n\n")
        var cues: [ParkSubtitleCue] = []
        var idx = 0
        for block in blocks {
            let lines = block.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) }
            guard let arrowIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[arrowIdx].components(separatedBy: "-->")
            guard parts.count >= 2,
                  let start = parseTimestamp(parts[0]),
                  let end = parseTimestamp(parts[1].split(separator: " ").first.map(String.init) ?? parts[1]) else {
                continue
            }
            let textLines = lines[(arrowIdx + 1)...].filter { !$0.isEmpty }
            let text = textLines.joined(separator: "\n")
                .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            guard !text.isEmpty else { continue }
            cues.append(ParkSubtitleCue(id: idx, startTime: start, endTime: max(start + 0.3, end), text: text))
            idx += 1
        }
        return cues.sorted { $0.startTime < $1.startTime }
    }

    private static func parseTimestamp(_ raw: String) -> Double? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        let segs = clean.split(separator: ":").compactMap { Double($0) }
        if segs.count == 3 {
            return segs[0] * 3600 + segs[1] * 60 + segs[2]
        } else if segs.count == 2 {
            return segs[0] * 60 + segs[1]
        }
        return nil
    }
}

// MARK: - Novel Reader Typography & Themes

enum ParkNovelPaperTheme: String, CaseIterable, Identifiable, Codable, Sendable {
    case parchment
    case sage
    case porcelain
    case obsidian

    var id: String { rawValue }

    var title: String {
        switch self {
        case .parchment: return "羊皮纸"
        case .sage: return "护眼绿"
        case .porcelain: return "素白"
        case .obsidian: return "纯黑夜间"
        }
    }

    var background: Color {
        switch self {
        case .parchment: return Color(hex: 0xF6EFE2)
        case .sage: return Color(hex: 0xE3EFE4)
        case .porcelain: return Color(hex: 0xFAF9F6)
        case .obsidian: return Color(hex: 0x0C0C0F)
        }
    }

    var foreground: Color {
        switch self {
        case .parchment: return Color(hex: 0x2B241D)
        case .sage: return Color(hex: 0x1E2E22)
        case .porcelain: return Color(hex: 0x1A1A1E)
        case .obsidian: return Color(hex: 0xC8C7C2)
        }
    }

    var secondaryForeground: Color {
        switch self {
        case .parchment: return Color(hex: 0x7A6D5D)
        case .sage: return Color(hex: 0x56705C)
        case .porcelain: return Color(hex: 0x72727A)
        case .obsidian: return Color(hex: 0x757580)
        }
    }
}

// MARK: - Resilient Dynamic JSON Coercion Helpers

enum ParkJSON {
    static func string(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let s = value as? String { return s }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    static func int(_ value: Any?) -> Int? {
        guard let value, !(value is NSNull) else { return nil }
        if let i = value as? Int { return i }
        if let d = value as? Double, d.isFinite { return Int(d) }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    static func double(_ value: Any?) -> Double? {
        guard let value, !(value is NSNull) else { return nil }
        if let d = value as? Double, d.isFinite { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    static func stringDict(_ value: Any?) -> [String: String] {
        guard let dict = value as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        for (k, v) in dict {
            if let s = string(v) { out[k] = s }
        }
        return out
    }
}
