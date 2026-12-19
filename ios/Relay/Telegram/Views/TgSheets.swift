import Photos
import SafariServices
import SwiftUI
import UIKit

// MARK: - Shared Media Descending Pagination Helper

enum TgSharedMediaPagination {
    /// Descending shared-media lists are newest-first, so the next older page starts at `last?.id`.
    static func nextPageOffsetId(for descendingItems: [TgMessageSummary], reset: Bool) -> Int? {
        reset ? nil : descendingItems.last?.id
    }

    /// Merges a newly fetched page into an existing descending list while deduplicating by message ID.
    static func mergePage(
        existing: [TgMessageSummary],
        incoming: [TgMessageSummary],
        reset: Bool
    ) -> (items: [TgMessageSummary], appendedCount: Int) {
        let desc = incoming.sorted { $0.id > $1.id }
        if reset {
            var seen = Set<Int>()
            let unique = desc.filter { seen.insert($0.id).inserted }
            return (unique, unique.count)
        }
        var seen = Set(existing.map(\.id))
        var merged = existing
        var appended = 0
        for msg in desc where seen.insert(msg.id).inserted {
            merged.append(msg)
            appended += 1
        }
        merged.sort { $0.id > $1.id }
        return (merged, appended)
    }
}

// MARK: - Chat Profile & Shared Media / In-Chat Search Sheet

struct TgProfileMediaSheet: View {
    let chatId: Int
    let dialog: TgDialogSummary?
    var onJumpToMessage: ((Int) -> Void)?
    var onSelectVideo: (TgPlayingVideoTarget) -> Void

    @Environment(TgStore.self) private var tg
    @Environment(\.dismiss) private var dismiss

    enum MediaTab: String, CaseIterable, Identifiable, Hashable, Sendable {
        case videos = "videos"
        case photos = "photos"
        case files = "files"
        case urls = "urls"
        case music = "music"
        case voice = "voice"
        case search = "search"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .videos: return "视频"
            case .photos: return "图片"
            case .files: return "文件"
            case .urls: return "链接"
            case .music: return "音频"
            case .voice: return "语音"
            case .search: return "搜消息"
            }
        }

        var symbol: String {
            switch self {
            case .videos: return "film"
            case .photos: return "photo"
            case .files: return "doc"
            case .urls: return "link"
            case .music: return "music.note"
            case .voice: return "waveform"
            case .search: return "magnifyingglass"
            }
        }

        var isGridTab: Bool {
            self == .videos || self == .photos
        }
    }

    enum SearchSubFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
        case all = "all"
        case videos = "videos"
        case photos = "photos"
        case files = "files"
        case urls = "urls"
        case music = "music"
        case voice = "voice"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: return "全部"
            case .videos: return "视频"
            case .photos: return "图片"
            case .files: return "文件"
            case .urls: return "链接"
            case .music: return "音频"
            case .voice: return "语音"
            }
        }

        var apiFilter: String? {
            self == .all ? nil : rawValue
        }
    }

    @State private var tab: MediaTab
    @State private var searchFilter: SearchSubFilter = .all
    @State private var query: String
    @State private var items: [TgMessageSummary] = []
    @State private var hasMore = false
    @State private var isLoading = false
    @State private var reloadGeneration = 0
    @State private var hasExecutedSearch = false
    @State private var photoPreview: TgMessageSummary? = nil
    @State private var webSheetURL: TgIdentifiableURL? = nil

    private let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 3), count: 3)

    init(
        chatId: Int,
        dialog: TgDialogSummary?,
        initialTab: MediaTab = .videos,
        initialQuery: String = "",
        onJumpToMessage: ((Int) -> Void)? = nil,
        onSelectVideo: @escaping (TgPlayingVideoTarget) -> Void
    ) {
        self.chatId = chatId
        self.dialog = dialog
        self.onJumpToMessage = onJumpToMessage
        self.onSelectVideo = onSelectVideo
        _tab = State(initialValue: initialTab)
        _query = State(initialValue: initialQuery)
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var deduplicatedSubtitle: String {
        var parts: [String] = []
        if let sub = dialog?.peerSubtitle, !sub.isEmpty {
            parts.append(sub)
        }
        if let u = dialog?.username, !u.isEmpty {
            let handle = "@\(u)"
            if !parts.contains(handle) {
                parts.append(handle)
            }
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                headerInfo

                mediaTabRibbon
                    .padding(.bottom, 10)

                if tab == .search {
                    searchControlsArea
                        .padding(.bottom, 10)
                }

                Divider().overlay(Palette.hairline)

                contentArea
            }
            .background(Palette.canvas)
            .navigationTitle(tab == .search ? "会话内搜索" : "会话资料与媒体库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .task(id: "\(tab.rawValue)|\(searchFilter.rawValue)") {
                await reloadItems(reset: true)
            }
            .sheet(item: $photoPreview) { msg in
                TgPhotoPreviewSheet(message: msg)
            }
            .sheet(item: $webSheetURL) { item in
                if TgURLRouter.isHTTPURL(item.url) {
                    TgSafariSheet(url: item.url)
                }
            }
        }
    }

    @ViewBuilder
    private var headerInfo: some View {
        if tab == .search {
            HStack(spacing: 10) {
                TgPeerAvatarView(
                    peerId: chatId,
                    title: dialog?.title ?? "会话",
                    avatarPath: dialog?.avatarUrl,
                    isSelf: dialog?.isSelf ?? false,
                    size: 32,
                    api: tg.api
                )
                .fixedSize()

                Text(dialog?.title ?? "会话 #\(chatId)")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if dialog?.isVerified == true {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(TgTheme.tint)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        } else {
            HStack(spacing: 13) {
                TgPeerAvatarView(
                    peerId: chatId,
                    title: dialog?.title ?? "会话",
                    avatarPath: dialog?.avatarUrl,
                    isSelf: dialog?.isSelf ?? false,
                    size: 54,
                    api: tg.api
                )
                .fixedSize()

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(dialog?.title ?? "会话 #\(chatId)")
                            .font(.system(size: 17.5, weight: .bold))
                            .foregroundStyle(Palette.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if dialog?.isVerified == true {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(TgTheme.tint)
                                .fixedSize()
                        }
                        Spacer(minLength: 0)
                    }
                    if !deduplicatedSubtitle.isEmpty {
                        Text(deduplicatedSubtitle)
                            .font(.system(size: 13))
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    private var mediaTabRibbon: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(MediaTab.allCases) { item in
                    let active = tab == item
                    Button {
                        Haptics.selection()
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                            tab = item
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: item.symbol)
                                .font(.system(size: 12, weight: .semibold))
                                .fixedSize()
                            Text(item.title)
                                .font(.system(size: 13.5, weight: active ? .semibold : .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(active ? .white : Palette.textSecondary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 7.5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(active ? TgTheme.tint : Palette.fieldFill)
                        )
                        .overlay(
                            Capsule(style: .continuous)
                                .stroke(active ? Color.clear : Palette.hairline, lineWidth: 0.6)
                        )
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var searchControlsArea: some View {
        VStack(spacing: 10) {
            // Row 1: Dedicated search input + explicit Search action (never collides with filter chips)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Palette.textTertiary)
                    .fixedSize()

                TextField("搜索消息正文、文件名或关键词…", text: $query)
                    .font(.system(size: 15))
                    .submitLabel(.search)
                    .frame(maxWidth: .infinity)
                    .onSubmit {
                        Task { await reloadItems(reset: true) }
                    }

                if !query.isEmpty {
                    Button {
                        query = ""
                        items = []
                        hasMore = false
                        hasExecutedSearch = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(Palette.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }

                Button {
                    Task { await reloadItems(reset: true) }
                } label: {
                    Group {
                        if isLoading && items.isEmpty {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                        } else {
                            Text("搜索")
                                .font(.system(size: 13, weight: .semibold))
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(trimmedQuery.isEmpty ? Palette.textTertiary.opacity(0.45) : TgTheme.tint))
                    .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.plain)
                .disabled(trimmedQuery.isEmpty || isLoading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Palette.fieldFill))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(Palette.hairline, lineWidth: 0.6)
            )
            .padding(.horizontal, 16)

            // Row 2: Horizontally scrollable sub-type filter pills
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(SearchSubFilter.allCases) { sub in
                        let active = searchFilter == sub
                        Button {
                            Haptics.selection()
                            searchFilter = sub
                        } label: {
                            Text(sub.title)
                                .font(.system(size: 12.5, weight: active ? .semibold : .medium))
                                .lineLimit(1)
                                .foregroundStyle(active ? TgTheme.tint : Palette.textSecondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(active ? TgTheme.wash : Palette.fieldFill)
                                )
                                .overlay(
                                    Capsule(style: .continuous)
                                        .stroke(active ? TgTheme.tint.opacity(0.35) : Palette.hairline, lineWidth: 0.6)
                                )
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    @ViewBuilder
    private var contentArea: some View {
        if isLoading && items.isEmpty {
            VStack(spacing: 12) {
                Spacer()
                ProgressView()
                Text(tab == .search ? "正在检索会话消息…" : "正在加载\(tab.title)…")
                    .font(.system(size: 13.5))
                    .foregroundStyle(Palette.textSecondary)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, 24)
        } else if items.isEmpty {
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: tab == .search ? "magnifyingglass" : tab.symbol)
                    .font(.system(size: 32, weight: .medium))
                    .foregroundStyle(Palette.textTertiary)
                Text(emptyTitle)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Palette.textSecondary)
                Text(emptySubtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.textTertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, 28)
        } else if tab.isGridTab {
            ScrollView {
                LazyVGrid(columns: gridColumns, spacing: 3) {
                    ForEach(items) { msg in
                        if let media = msg.media {
                            Button {
                                handleTap(message: msg)
                            } label: {
                                Color.clear
                                    .aspectRatio(1, contentMode: .fit)
                                    .overlay {
                                        TgRemoteImageView(
                                            relativePath: media.thumbUrl ?? media.mediaUrl,
                                            api: tg.api,
                                            contentMode: .fill
                                        )
                                    }
                                    .clipped()
                                    .overlay(alignment: .bottomLeading) {
                                        if media.isPlayableVideo {
                                            ZStack(alignment: .bottomLeading) {
                                                LinearGradient(
                                                    colors: [.clear, .black.opacity(0.72)],
                                                    startPoint: .center,
                                                    endPoint: .bottom
                                                )
                                                HStack(spacing: 3) {
                                                    Image(systemName: "play.fill")
                                                        .font(.system(size: 8.5, weight: .bold))
                                                        .fixedSize()
                                                    Text(media.formattedDuration ?? media.formattedFileSize ?? "视频")
                                                        .font(.system(size: 10.5, weight: .semibold))
                                                        .monospacedDigit()
                                                        .lineLimit(1)
                                                        .truncationMode(.tail)
                                                }
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 4)
                                            }
                                        }
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 3)
                .padding(.top, 3)

                loadMoreFooter
            }
            .scrollDismissesKeyboard(.interactively)
        } else {
            ScrollView {
                LazyVStack(spacing: 10) {
                    if tab == .search {
                        HStack {
                            Text("共 \(items.count)\(hasMore ? "+" : "") 条匹配")
                                .font(.system(size: 12, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(Palette.textSecondary)
                            Spacer()
                            if searchFilter != .all {
                                Text("筛选：\(searchFilter.title)")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(TgTheme.tint)
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                        }
                        .padding(.horizontal, 2)
                        .padding(.bottom, 2)
                    }

                    ForEach(items) { msg in
                        Button {
                            handleTap(message: msg)
                        } label: {
                            sharedMessageCard(for: msg)
                        }
                        .buttonStyle(.plain)
                    }

                    loadMoreFooter
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private var emptyTitle: String {
        if tab == .search {
            if trimmedQuery.isEmpty || !hasExecutedSearch {
                return "输入关键词搜索会话消息"
            }
            return searchFilter == .all ? "未找到匹配消息" : "「\(searchFilter.title)」中无匹配结果"
        }
        return "暂无\(tab.title)内容"
    }

    private var emptySubtitle: String {
        if tab == .search {
            if trimmedQuery.isEmpty || !hasExecutedSearch {
                return "支持搜索聊天正文、视频标题、文件名或链接，也可按上方类型缩小范围"
            }
            return "尝试换一个更短的关键词，或切换筛选类型"
        }
        return "该会话目前还没有可展示的\(tab.title)"
    }

    @ViewBuilder
    private var loadMoreFooter: some View {
        if hasMore {
            HStack {
                Spacer()
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.vertical, 12)
                } else {
                    Button {
                        Task { await reloadItems(reset: false) }
                    } label: {
                        Text("加载更多")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(TgTheme.tint)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 20)
                            .padding(.vertical, 9)
                            .background(Capsule().fill(TgTheme.wash))
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            .padding(.top, 12)
            .padding(.bottom, 24)
        } else {
            Color.clear.frame(height: 16)
        }
    }

    private func sharedMessageCard(for msg: TgMessageSummary) -> some View {
        let media = msg.media
        let hasFileName = !(media?.fileName?.isEmpty ?? true)
        let primaryTitle: String = {
            if let fn = media?.fileName, !fn.isEmpty { return fn }
            if let wpTitle = media?.webpage?.title, !wpTitle.isEmpty { return wpTitle }
            if !msg.senderName.isEmpty { return msg.senderName }
            return "消息 #\(msg.id)"
        }()
        let subtitleLine: String? = {
            if !msg.text.isEmpty { return msg.text }
            if let wp = media?.webpage { return wp.displayUrl ?? wp.url }
            return nil
        }()

        return HStack(alignment: .top, spacing: 12) {
            cardLeadingVisual(for: msg)
                .fixedSize()

            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .center, spacing: 8) {
                    Text(primaryTitle)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(hasFileName ? .middle : .tail)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Text(TgFormatters.formatDialogTime(msg.sentDate))
                        .font(.system(size: 11.5))
                        .monospacedDigit()
                        .foregroundStyle(Palette.textTertiary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }

                if let subtitleLine {
                    Text(subtitleLine)
                        .font(.system(size: 13.5))
                        .foregroundStyle(media?.kind == "webpage" && msg.text.isEmpty ? TgTheme.tint : Palette.textSecondary)
                        .lineLimit(3)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                cardMetaRow(for: msg, titleIsSender: !hasFileName && media?.webpage?.title == nil)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .cardSurface(radius: 15)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func cardLeadingVisual(for msg: TgMessageSummary) -> some View {
        if let media = msg.media, (media.thumbUrl != nil || media.kind == "photo") {
            Color.clear
                .frame(width: 48, height: 48)
                .overlay {
                    TgRemoteImageView(relativePath: media.thumbUrl ?? media.mediaUrl, api: tg.api, contentMode: .fill)
                }
                .clipped()
                .overlay {
                    if media.isPlayableVideo {
                        ZStack {
                            Color.black.opacity(0.28)
                            Image(systemName: "play.fill")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else if let media = msg.media {
            let symbol: String = {
                switch media.kind {
                case "voice": return "waveform"
                case "audio": return "music.note"
                case "webpage": return "link"
                case "poll": return "chart.bar.fill"
                default: return media.isPlayableVideo ? "film.fill" : "doc.fill"
                }
            }()
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(TgTheme.wash)
                    .frame(width: 44, height: 44)
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(TgTheme.tint)
            }
        } else {
            TgPeerAvatarView(
                peerId: msg.senderId ?? msg.chatId,
                title: msg.senderName,
                avatarPath: msg.senderAvatarUrl,
                size: 42,
                api: tg.api
            )
        }
    }

    @ViewBuilder
    private func cardMetaRow(for msg: TgMessageSummary, titleIsSender: Bool) -> some View {
        let media = msg.media
        let showSender = !titleIsSender && !msg.senderName.isEmpty
        let hasMediaMeta = media != nil && (media?.isPlayableVideo == true || media?.formattedFileSize != nil || media?.formattedDuration != nil)

        if showSender || hasMediaMeta || onJumpToMessage != nil {
            HStack(alignment: .center, spacing: 8) {
                if let media, media.isPlayableVideo {
                    HStack(spacing: 3) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 8.5, weight: .bold))
                        Text(media.formattedDuration ?? "加速播放")
                            .font(.system(size: 11, weight: .semibold))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .foregroundStyle(TgTheme.tint)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(TgTheme.wash))
                    .fixedSize()
                }

                if let sz = media?.formattedFileSize {
                    Text(sz)
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(Palette.textTertiary)
                        .lineLimit(1)
                        .fixedSize()
                } else if let dur = media?.formattedDuration, media?.isPlayableVideo != true {
                    Text(dur)
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(Palette.textTertiary)
                        .lineLimit(1)
                        .fixedSize()
                }

                if showSender {
                    Text(msg.senderName)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Palette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 4)

                Image(systemName: actionIconName(for: msg))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.textTertiary)
                    .fixedSize()
            }
            .padding(.top, 1)
        }
    }

    private func actionIconName(for msg: TgMessageSummary) -> String {
        if msg.media?.isPlayableVideo == true { return "play.circle.fill" }
        if msg.media?.kind == "photo" { return "photo" }
        if msg.media?.kind == "webpage" { return "arrow.up.right" }
        return "chevron.right"
    }

    private func handleTap(message msg: TgMessageSummary) {
        Haptics.tap()
        if let media = msg.media, media.isPlayableVideo {
            onSelectVideo(TgPlayingVideoTarget(
                chatId: msg.chatId,
                messageId: msg.id,
                title: msg.text.isEmpty ? (media.fileName ?? "视频") : String(msg.text.prefix(48)),
                senderName: msg.senderName,
                media: media
            ))
        } else if msg.media?.kind == "photo" {
            photoPreview = msg
        } else if let urlStr = msg.media?.webpage?.url,
                  !urlStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let store = tg
            TgURLRouter.open(
                TgURLRouter.route(urlStr),
                presentSafari: { safeURL in
                    webSheetURL = TgIdentifiableURL(url: safeURL)
                },
                showBanner: { message, isError in
                    store.onBanner(message, isError)
                }
            )
        } else if let onJumpToMessage {
            dismiss()
            onJumpToMessage(msg.id)
        }
    }

    private func reloadItems(reset: Bool) async {
        if tab == .search && trimmedQuery.isEmpty {
            reloadGeneration += 1
            items = []
            hasMore = false
            isLoading = false
            hasExecutedSearch = false
            return
        }
        guard reset || !isLoading else { return }
        if reset {
            reloadGeneration += 1
            items = []
            hasMore = false
        }
        let gen = reloadGeneration
        isLoading = true
        defer {
            if gen == reloadGeneration {
                isLoading = false
            }
        }
        let offset = TgSharedMediaPagination.nextPageOffsetId(for: items, reset: reset)
        let filterParam: String? = (tab == .search) ? searchFilter.apiFilter : tab.rawValue
        do {
            let res = try await tg.fetchFilteredMessages(
                chatId: chatId,
                filter: filterParam,
                query: tab == .search ? trimmedQuery : "",
                offsetId: offset,
                limit: 42
            )
            guard !Task.isCancelled, gen == reloadGeneration else { return }
            if tab == .search {
                hasExecutedSearch = true
            }
            // Show newest first inside shared media grid & search results
            let merged = TgSharedMediaPagination.mergePage(
                existing: items,
                incoming: res.messages,
                reset: reset
            )
            items = merged.items
            hasMore = reset ? res.hasMore : (res.hasMore && merged.appendedCount > 0)
        } catch {
            if reset && !Task.isCancelled && gen == reloadGeneration {
                items = []
                if tab == .search {
                    hasExecutedSearch = true
                }
            }
        }
    }
}

// MARK: - Channel Post Discussion / Comments Sheet

struct TgDiscussionSheet: View {
    let channelId: Int
    let post: TgMessageSummary

    @Environment(TgStore.self) private var tg
    @Environment(\.dismiss) private var dismiss

    @State private var discussionChatId: Int? = nil
    @State private var rootMessageId: Int? = nil
    @State private var comments: [TgMessageSummary] = []
    @State private var isLoading = true
    @State private var commentText = ""
    @State private var isSending = false
    @State private var errorMsg: String? = nil

    private var canSendComment: Bool {
        !commentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSending
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if isLoading {
                    Spacer()
                    ProgressView("正在加载评论区…")
                    Spacer()
                } else if let err = errorMsg {
                    Spacer()
                    Text(err)
                        .font(.system(size: 14))
                        .foregroundStyle(Palette.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(24)
                    Spacer()
                } else {
                    List {
                        Section("原帖摘要") {
                            Text(post.previewLine)
                                .font(.system(size: 13.5))
                                .foregroundStyle(Palette.textSecondary)
                                .lineLimit(3)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 2)
                        }

                        Section("群友评论 (\(comments.count))") {
                            if comments.isEmpty {
                                Text("还没有评论，来发表第一条评论吧")
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(Palette.textTertiary)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.vertical, 16)
                            } else {
                                ForEach(comments) { c in
                                    VStack(alignment: .leading, spacing: 6) {
                                        HStack(alignment: .center, spacing: 8) {
                                            Text(c.senderName)
                                                .font(.system(size: 13.5, weight: .semibold))
                                                .foregroundStyle(TgFormatters.peerColor(for: c.senderId ?? c.chatId))
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                                .frame(maxWidth: .infinity, alignment: .leading)

                                            Text(TgFormatters.formatDialogTime(c.sentDate))
                                                .font(.system(size: 11.5))
                                                .monospacedDigit()
                                                .foregroundStyle(Palette.textTertiary)
                                                .lineLimit(1)
                                                .fixedSize(horizontal: true, vertical: false)
                                                .layoutPriority(1)
                                        }

                                        if let media = c.media, media.isPlayableVideo {
                                            Button {
                                                let store = tg
                                                let target = TgPlayingVideoTarget(
                                                    chatId: c.chatId,
                                                    messageId: c.id,
                                                    title: c.text.isEmpty ? (media.fileName ?? "评论视频") : c.text,
                                                    senderName: c.senderName,
                                                    media: media
                                                )
                                                dismiss()
                                                Task {
                                                    try? await Task.sleep(for: .milliseconds(250))
                                                    store.activeVideo = target
                                                }
                                            } label: {
                                                HStack(spacing: 6) {
                                                    Image(systemName: "play.circle.fill")
                                                        .font(.system(size: 15, weight: .semibold))
                                                        .fixedSize()
                                                    Text("播放评论视频 (\(media.videoBadgeText))")
                                                        .font(.system(size: 13, weight: .semibold))
                                                        .lineLimit(1)
                                                        .truncationMode(.tail)
                                                }
                                                .foregroundStyle(TgTheme.tint)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 7)
                                                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(TgTheme.wash))
                                            }
                                            .buttonStyle(.plain)
                                        }

                                        if !c.text.isEmpty {
                                            Text(c.text)
                                                .font(.system(size: 14.5))
                                                .foregroundStyle(Palette.textPrimary)
                                                .multilineTextAlignment(.leading)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                    .padding(.vertical, 4)
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollDismissesKeyboard(.interactively)

                    if let discChat = discussionChatId, let rootId = rootMessageId {
                        Divider().overlay(Palette.hairline)
                        HStack(alignment: .bottom, spacing: 10) {
                            TextField("发表评论…", text: $commentText, axis: .vertical)
                                .lineLimit(1...4)
                                .font(.system(size: 15))
                                .padding(.horizontal, 13)
                                .padding(.vertical, 9)
                                .frame(maxWidth: .infinity)
                                .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Palette.fieldFill))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        .stroke(Palette.hairline, lineWidth: 0.6)
                                )

                            Button {
                                Task { await sendComment(discChat: discChat, rootId: rootId) }
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(canSendComment ? TgTheme.tint : Palette.fieldFill)
                                        .frame(width: 34, height: 34)
                                    if isSending {
                                        ProgressView().controlSize(.mini).tint(.white)
                                    } else {
                                        Image(systemName: "arrow.up")
                                            .font(.system(size: 14, weight: .bold))
                                            .foregroundStyle(canSendComment ? .white : Palette.textTertiary)
                                    }
                                }
                                .fixedSize()
                            }
                            .buttonStyle(.plain)
                            .disabled(!canSendComment)
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 9)
                        .padding(.bottom, 12)
                        .background(Palette.surface)
                    }
                }
            }
            .navigationTitle("评论区")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .task {
                do {
                    let res = try await tg.fetchDiscussion(chatId: channelId, messageId: post.id)
                    discussionChatId = res.discussionChatId
                    rootMessageId = res.rootMessageId
                    comments = res.comments
                } catch {
                    errorMsg = error.localizedDescription
                }
                isLoading = false
            }
        }
    }

    private func sendComment(discChat: Int, rootId: Int) async {
        let text = commentText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        isSending = true
        defer { isSending = false }
        do {
            let sent = try await tg.sendText(chatId: discChat, text: text, replyToMsgId: rootId)
            comments.append(sent)
            commentText = ""
            Haptics.selection()
        } catch {
            tg.onBanner(error.localizedDescription, true)
        }
    }
}

// MARK: - Forward Dialog Picker

struct TgForwardPickerSheet: View {
    let fromChatId: Int
    let messageIds: [Int]

    @Environment(TgStore.self) private var tg
    @Environment(\.dismiss) private var dismiss
    @State private var filter = ""

    private var targets: [TgDialogSummary] {
        let q = filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let sorted = tg.dialogs.sorted { lhs, rhs in
            if lhs.isSelf != rhs.isSelf { return lhs.isSelf }
            return lhs.updatedAt > rhs.updatedAt
        }
        guard !q.isEmpty else { return sorted }
        return sorted.filter {
            $0.title.lowercased().contains(q)
                || ($0.username?.lowercased().contains(q) ?? false)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if targets.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 28))
                            .foregroundStyle(Palette.textTertiary)
                        Text("未找到匹配的转发目标")
                            .font(.system(size: 14.5, weight: .medium))
                            .foregroundStyle(Palette.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } else {
                    ForEach(targets) { d in
                        Button {
                            Task {
                                await tg.forwardMessages(fromChatId: fromChatId, toChatId: d.chatId, messageIds: messageIds)
                                dismiss()
                            }
                        } label: {
                            HStack(spacing: 12) {
                                TgPeerAvatarView(
                                    peerId: d.chatId,
                                    title: d.title,
                                    avatarPath: d.avatarUrl,
                                    isSelf: d.isSelf,
                                    size: 42,
                                    api: tg.api
                                )
                                .fixedSize()

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 5) {
                                        Text(d.title)
                                            .font(.system(size: 15.5, weight: .semibold))
                                            .foregroundStyle(Palette.textPrimary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        if d.isVerified {
                                            Image(systemName: "checkmark.seal.fill")
                                                .font(.system(size: 12.5))
                                                .foregroundStyle(TgTheme.tint)
                                                .fixedSize()
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    Text(d.peerSubtitle)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(Palette.textSecondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                Image(systemName: "arrowshape.turn.up.right")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Palette.textTertiary)
                                    .fixedSize()
                            }
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 7, leading: 16, bottom: 7, trailing: 16))
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .background(Palette.canvas)
            .searchable(text: $filter, prompt: "搜索转发目标或 @用户名")
            .navigationTitle("转发 \(messageIds.count) 条消息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Full Photo Lightbox + Save to Photos

struct TgPhotoPreviewSheet: View {
    let message: TgMessageSummary

    @Environment(TgStore.self) private var tg
    @Environment(\.dismiss) private var dismiss
    @State private var fullImage: UIImage? = nil
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let fullImage {
                    Image(uiImage: fullImage)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(scale)
                        .gesture(
                            MagnifyGesture()
                                .onChanged { value in
                                    scale = max(1.0, min(4.0, lastScale * value.magnification))
                                }
                                .onEnded { _ in
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                        if scale < 1.1 {
                                            scale = 1.0
                                            lastScale = 1.0
                                        } else {
                                            lastScale = scale
                                        }
                                    }
                                }
                        )
                        .onTapGesture(count: 2) {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                if scale > 1.05 {
                                    scale = 1.0
                                    lastScale = 1.0
                                } else {
                                    scale = 2.2
                                    lastScale = 2.2
                                }
                            }
                        }
                } else {
                    ProgressView().tint(.white)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if !message.text.isEmpty {
                    Text(message.text)
                        .font(.system(size: 13.5))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(4)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(.black.opacity(0.68))
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                        .foregroundStyle(.white)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if let fullImage {
                        Button {
                            Task { await saveImage(fullImage) }
                        } label: {
                            Label("存相册", systemImage: "square.and.arrow.down")
                        }
                        .foregroundStyle(.white)
                    }
                }
            }
            .toolbarBackground(.black.opacity(0.6), for: .navigationBar)
            .task {
                if let path = message.media?.mediaUrl ?? message.media?.thumbUrl {
                    fullImage = await TgImageCache.shared.image(relativePath: path, api: tg.api)
                }
            }
        }
    }

    private func saveImage(_ img: UIImage) async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            tg.onBanner("请允许相册写入权限", true)
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: img)
            }
            Haptics.success()
            tg.onBanner("图片已保存到相册", false)
        } catch {
            tg.onBanner(error.localizedDescription, true)
        }
    }
}

// MARK: - Safari / Bot WebView Sheet (Strict HTTP/HTTPS Guard)

struct TgSafariSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if TgURLRouter.isHTTPURL(url) {
            TgSafariControllerRepresentable(url: url)
                .ignoresSafeArea()
        } else {
            NavigationStack {
                VStack(spacing: 14) {
                    Image(systemName: "link.badge.plus")
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(Palette.textTertiary)
                    Text("无法在内置浏览器中打开该链接")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Palette.textPrimary)
                    Text(url.absoluteString)
                        .font(.system(size: 13))
                        .foregroundStyle(Palette.textSecondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(.horizontal, 24)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.canvas)
                .navigationTitle("不支持的链接")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("关闭") { dismiss() }
                    }
                }
            }
        }
    }
}

private struct TgSafariControllerRepresentable: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}
