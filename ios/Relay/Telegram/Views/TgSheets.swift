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

// MARK: - Chat Profile & 3-Column Shared Media Grid (Videos / Photos / Files / Search)

struct TgProfileMediaSheet: View {
    let chatId: Int
    let dialog: TgDialogSummary?
    var onSelectVideo: (TgPlayingVideoTarget) -> Void

    @Environment(TgStore.self) private var tg
    @Environment(\.dismiss) private var dismiss

    enum MediaTab: String, CaseIterable, Identifiable {
        case videos = "videos"
        case photos = "photos"
        case files = "files"
        case search = "search"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .videos: return "视频"
            case .photos: return "图片"
            case .files: return "文件"
            case .search: return "搜消息"
            }
        }
    }

    @State private var tab: MediaTab = .videos
    @State private var query = ""
    @State private var items: [TgMessageSummary] = []
    @State private var hasMore = false
    @State private var isLoading = false
    @State private var photoPreview: TgMessageSummary? = nil

    private let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 3), count: 3)

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                headerInfo
                Picker("共享媒体分类", selection: $tab) {
                    ForEach(MediaTab.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.bottom, 10)

                if tab == .search {
                    HStack {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(Palette.textTertiary)
                        TextField("搜索会话内消息或片名关键词…", text: $query)
                            .submitLabel(.search)
                            .onSubmit {
                                Task { await reloadItems(reset: true) }
                            }
                        if !query.isEmpty {
                            Button {
                                query = ""
                                Task { await reloadItems(reset: true) }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(Palette.textTertiary)
                            }
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Palette.fieldFill))
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                }

                Divider().overlay(Palette.hairline)

                contentArea
            }
            .background(Palette.canvas)
            .navigationTitle("会话资料与媒体库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .task(id: tab) {
                await reloadItems(reset: true)
            }
            .sheet(item: $photoPreview) { msg in
                TgPhotoPreviewSheet(message: msg)
            }
        }
    }

    private var headerInfo: some View {
        HStack(spacing: 13) {
            TgPeerAvatarView(
                peerId: chatId,
                title: dialog?.title ?? "会话",
                avatarPath: dialog?.avatarUrl,
                isSelf: dialog?.isSelf ?? false,
                size: 56,
                api: tg.api
            )
            VStack(alignment: .leading, spacing: 4) {
                Text(dialog?.title ?? "会话 #\(chatId)")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
                Text([dialog?.peerSubtitle, dialog?.username.map { "@\($0)" }].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(16)
    }

    @ViewBuilder
    private var contentArea: some View {
        if isLoading && items.isEmpty {
            VStack {
                Spacer()
                ProgressView()
                Spacer()
            }
        } else if items.isEmpty {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: tab == .videos ? "film.stack" : "tray")
                    .font(.system(size: 30))
                    .foregroundStyle(Palette.textTertiary)
                Text(tab == .search && query.isEmpty ? "输入关键词回车搜索" : "暂无\(tab.title)内容")
                    .font(.system(size: 14))
                    .foregroundStyle(Palette.textSecondary)
                Spacer()
            }
        } else if tab == .videos || tab == .photos {
            ScrollView {
                LazyVGrid(columns: gridColumns, spacing: 3) {
                    ForEach(items) { msg in
                        if let media = msg.media {
                            Button {
                                if media.isPlayableVideo {
                                    onSelectVideo(TgPlayingVideoTarget(
                                        chatId: msg.chatId,
                                        messageId: msg.id,
                                        title: msg.text.isEmpty ? (media.fileName ?? "视频") : String(msg.text.prefix(48)),
                                        senderName: msg.senderName,
                                        media: media
                                    ))
                                } else {
                                    photoPreview = msg
                                }
                            } label: {
                                ZStack(alignment: .bottomLeading) {
                                    TgRemoteImageView(relativePath: media.thumbUrl ?? media.mediaUrl, api: tg.api)
                                        .frame(minWidth: 0, maxWidth: .infinity)
                                        .aspectRatio(1, contentMode: .fill)
                                        .clipped()

                                    if media.isPlayableVideo {
                                        LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .center, endPoint: .bottom)
                                        HStack(spacing: 3) {
                                            Image(systemName: "play.fill")
                                                .font(.system(size: 9))
                                            Text(media.formattedDuration ?? media.formattedFileSize ?? "视频")
                                                .font(.system(size: 10.5, weight: .semibold))
                                                .lineLimit(1)
                                        }
                                        .foregroundStyle(.white)
                                        .padding(5)
                                    }
                                }
                                .aspectRatio(1, contentMode: .fit)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                if hasMore {
                    Button("加载更多") {
                        Task { await reloadItems(reset: false) }
                    }
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(TgTheme.tint)
                    .padding(.vertical, 16)
                }
            }
        } else {
            List {
                ForEach(items) { msg in
                    Button {
                        if let media = msg.media, media.isPlayableVideo {
                            onSelectVideo(TgPlayingVideoTarget(
                                chatId: msg.chatId,
                                messageId: msg.id,
                                title: msg.text.isEmpty ? (media.fileName ?? "视频文件") : String(msg.text.prefix(48)),
                                senderName: msg.senderName,
                                media: media
                            ))
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(msg.media?.fileName ?? msg.senderName)
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .foregroundStyle(Palette.textPrimary)
                                    .lineLimit(1)
                                Spacer()
                                Text(TgFormatters.formatDialogTime(msg.sentDate))
                                    .font(.system(size: 12))
                                    .foregroundStyle(Palette.textTertiary)
                            }
                            if !msg.text.isEmpty {
                                Text(msg.text)
                                    .font(.system(size: 13))
                                    .foregroundStyle(Palette.textSecondary)
                                    .lineLimit(2)
                            }
                            if let media = msg.media {
                                HStack(spacing: 6) {
                                    if media.isPlayableVideo {
                                        Label("可直连加速播放", systemImage: "play.circle.fill")
                                            .foregroundStyle(TgTheme.tint)
                                    }
                                    if let sz = media.formattedFileSize {
                                        Text(sz).foregroundStyle(Palette.textTertiary)
                                    }
                                }
                                .font(.system(size: 11.5, weight: .medium))
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }
                if hasMore {
                    Button("加载更多") {
                        Task { await reloadItems(reset: false) }
                    }
                    .foregroundStyle(TgTheme.tint)
                }
            }
            .listStyle(.plain)
        }
    }

    private func reloadItems(reset: Bool) async {
        if tab == .search && query.trimmingCharacters(in: .whitespaces).isEmpty {
            items = []
            hasMore = false
            return
        }
        guard reset || !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        let offset = TgSharedMediaPagination.nextPageOffsetId(for: items, reset: reset)
        let filterParam: String? = (tab == .search) ? nil : tab.rawValue
        do {
            let res = try await tg.fetchFilteredMessages(
                chatId: chatId,
                filter: filterParam,
                query: tab == .search ? query : "",
                offsetId: offset,
                limit: 42
            )
            guard !Task.isCancelled else { return }
            // Show newest first inside shared media grid
            let merged = TgSharedMediaPagination.mergePage(
                existing: items,
                incoming: res.messages,
                reset: reset
            )
            items = merged.items
            hasMore = reset ? res.hasMore : (res.hasMore && merged.appendedCount > 0)
        } catch {
            if reset && !Task.isCancelled { items = [] }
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
                        .padding()
                    Spacer()
                } else {
                    List {
                        Section("原帖摘要") {
                            Text(post.previewLine)
                                .font(.system(size: 13.5))
                                .foregroundStyle(Palette.textSecondary)
                                .lineLimit(3)
                        }

                        Section("群友评论 (\(comments.count))") {
                            ForEach(comments) { c in
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text(c.senderName)
                                            .font(.system(size: 13.5, weight: .semibold))
                                            .foregroundStyle(TgFormatters.peerColor(for: c.senderId ?? c.chatId))
                                        Spacer()
                                        Text(TgFormatters.formatDialogTime(c.sentDate))
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(Palette.textTertiary)
                                    }
                                    if let media = c.media, media.isPlayableVideo {
                                        Button {
                                            dismiss()
                                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                                tg.activeVideo = TgPlayingVideoTarget(
                                                    chatId: c.chatId,
                                                    messageId: c.id,
                                                    title: c.text.isEmpty ? (media.fileName ?? "评论视频") : c.text,
                                                    senderName: c.senderName,
                                                    media: media
                                                )
                                            }
                                        } label: {
                                            Label("播放评论视频 (\(media.videoBadgeText))", systemImage: "play.circle.fill")
                                                .font(.system(size: 13.5, weight: .semibold))
                                                .foregroundStyle(TgTheme.tint)
                                        }
                                    }
                                    if !c.text.isEmpty {
                                        Text(c.text)
                                            .font(.system(size: 14.5))
                                            .foregroundStyle(Palette.textPrimary)
                                    }
                                }
                                .padding(.vertical, 3)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)

                    if let discChat = discussionChatId, let rootId = rootMessageId {
                        Divider()
                        HStack(spacing: 10) {
                            TextField("发表评论…", text: $commentText)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(RoundedRectangle(cornerRadius: 16).fill(Palette.fieldFill))

                            Button {
                                Task { await sendComment(discChat: discChat, rootId: rootId) }
                            } label: {
                                Image(systemName: "arrow.up.circle.fill")
                                    .font(.system(size: 30))
                                    .foregroundStyle(commentText.trimmingCharacters(in: .whitespaces).isEmpty ? Palette.textTertiary : TgTheme.tint)
                            }
                            .disabled(commentText.trimmingCharacters(in: .whitespaces).isEmpty || isSending)
                        }
                        .padding(12)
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
        return sorted.filter { $0.title.lowercased().contains(q) }
    }

    var body: some View {
        NavigationStack {
            List(targets) { d in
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
                            size: 40,
                            api: tg.api
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(d.title)
                                .font(.system(size: 15.5, weight: .semibold))
                                .foregroundStyle(Palette.textPrimary)
                            Text(d.peerSubtitle)
                                .font(.system(size: 12))
                                .foregroundStyle(Palette.textSecondary)
                        }
                    }
                }
            }
            .searchable(text: $filter, prompt: "搜索转发目标")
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
                            MagnificationGesture()
                                .onChanged { scale = max(1.0, min(4.0, $0)) }
                                .onEnded { _ in withAnimation(.spring()) { scale = 1.0 } }
                        )
                } else {
                    ProgressView().tint(.white)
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

// MARK: - Safari / Bot WebView Sheet

struct TgSafariSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}
