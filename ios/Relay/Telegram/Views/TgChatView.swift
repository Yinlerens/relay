import CoreTransferable
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Forum Topics View (Supergroups with Topics Enabled)

struct TgForumTopicsView: View {
    let chatId: Int
    var onSelectTopic: (Int?, String?) -> Void

    @Environment(TgStore.self) private var tg

    private var dialog: TgDialogSummary? { tg.dialog(for: chatId) }
    private var topics: [TgForumTopic] { tg.topicsByChat[chatId] ?? [] }

    var body: some View {
        List {
            Button {
                Haptics.tap()
                onSelectTopic(nil, nil)
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(TgTheme.wash)
                            .frame(width: 40, height: 40)
                        Image(systemName: "rectangle.stack.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(TgTheme.tint)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("按全部消息流查看")
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(Palette.textPrimary)
                        Text("聚合展示所有子话题内的最新发言与视频")
                            .font(.system(size: 12.5))
                            .foregroundStyle(Palette.textSecondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.textTertiary)
                }
                .padding(.vertical, 4)
            }
            .listRowBackground(Color.clear)

            Section("话题列表") {
                ForEach(topics) { topic in
                    Button {
                        Haptics.tap()
                        onSelectTopic(topic.id, topic.title)
                    } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                Circle()
                                    .fill(Color(hex: UInt32(max(0, topic.iconColor)) & 0xFFFFFF).opacity(0.22))
                                    .frame(width: 40, height: 40)
                                Text("#")
                                    .font(.system(size: 17, weight: .bold, design: .rounded))
                                    .foregroundStyle(TgTheme.tint)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(topic.title)
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(Palette.textPrimary)
                                        .lineLimit(1)
                                    if topic.isClosed {
                                        Image(systemName: "lock.fill")
                                            .font(.system(size: 11))
                                            .foregroundStyle(Palette.textTertiary)
                                    }
                                    Spacer()
                                    if let last = topic.lastMessage {
                                        Text(TgFormatters.formatDialogTime(last.sentDate))
                                            .font(.system(size: 12))
                                            .foregroundStyle(Palette.textTertiary)
                                    }
                                }
                                HStack {
                                    Text(topic.lastMessage?.previewLine ?? "暂无消息")
                                        .font(.system(size: 13.5))
                                        .foregroundStyle(Palette.textSecondary)
                                        .lineLimit(1)
                                    Spacer()
                                    if topic.unreadCount > 0 {
                                        Text("\(topic.unreadCount)")
                                            .font(.system(size: 11.5, weight: .bold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(Capsule().fill(TgTheme.tint))
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 3)
                    }
                    .listRowBackground(Color.clear)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(AmbientBackground(tint: TgTheme.glow))
        .navigationTitle(dialog?.title ?? "话题群组")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await tg.loadTopics(chatId: chatId)
        }
        .refreshable {
            await tg.loadTopics(chatId: chatId)
        }
    }
}

// MARK: - 1:1 Authentic Telegram Conversation View

struct TgChatView: View {
    let chatId: Int
    let topicId: Int?
    let topicTitle: String?

    @Environment(TgStore.self) private var tg

    @State private var composerText = ""
    @State private var replyingTo: TgMessageSummary? = nil
    @State private var editingTarget: TgMessageSummary? = nil
    @State private var isSending = false
    @State private var highlightedMsgId: Int? = nil

    @State private var showProfileMedia = false
    @State private var discussionTarget: TgMessageSummary? = nil
    @State private var forwardTargetIds: [Int]? = nil
    @State private var photoPreviewMsg: TgMessageSummary? = nil
    @State private var webSheetURL: TgIdentifiableURL? = nil

    @State private var selectedPhotoItem: PhotosPickerItem? = nil
    @State private var showFileImporter = false

    private var threadKey: String { TgStore.threadKey(chatId: chatId, topicId: topicId) }
    private var dialog: TgDialogSummary? { tg.dialog(for: chatId) }
    private var messages: [TgMessageSummary] { tg.messagesByThread[threadKey] ?? [] }
    private var rows: [TgChatRowItem] { TgChatTimelineGrouper.buildRows(from: messages) }
    private var isLoading: Bool { tg.loadingThreads.contains(threadKey) }
    private var isLoadingOlder: Bool { tg.loadingOlderThreads.contains(threadKey) }
    private var hasMore: Bool { tg.hasMoreByThread[threadKey] ?? false }

    var body: some View {
        VStack(spacing: 0) {
            messageScrollList
            composerArea
        }
        .background(AmbientBackground(tint: TgTheme.glow))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button {
                    Haptics.tap()
                    showProfileMedia = true
                } label: {
                    HStack(spacing: 9) {
                        TgPeerAvatarView(
                            peerId: chatId,
                            title: dialog?.title ?? "TG",
                            avatarPath: dialog?.avatarUrl,
                            isSelf: dialog?.isSelf ?? false,
                            size: 32,
                            api: tg.api
                        )
                        VStack(alignment: .leading, spacing: 1) {
                            Text(topicTitle.map { "# \($0)" } ?? (dialog?.title ?? "会话"))
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Palette.textPrimary)
                                .lineLimit(1)
                            Text(dialog?.peerSubtitle ?? "点击查看共享媒体与文件")
                                .font(.system(size: 11))
                                .foregroundStyle(Palette.textSecondary)
                                .lineLimit(1)
                        }
                    }
                }
                .buttonStyle(.plain)
            }

            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Haptics.tap()
                    showProfileMedia = true
                } label: {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 15, weight: .medium))
                }
                .accessibilityLabel("共享媒体与搜索")
            }
        }
        .onAppear {
            tg.setActiveThread(chatId: chatId, topicId: topicId)
        }
        .onDisappear {
            if tg.activeChatId == chatId && tg.activeTopicId == topicId {
                tg.setActiveThread(chatId: nil, topicId: nil)
            }
        }
        .task(id: threadKey) {
            tg.setActiveThread(chatId: chatId, topicId: topicId)
            composerText = tg.draftsByThread[threadKey] ?? ""
            await tg.loadMessages(chatId: chatId, topicId: topicId)
        }
        .onChange(of: composerText) { _, val in
            tg.draftsByThread[threadKey] = val
        }
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let newItem else { return }
            selectedPhotoItem = nil
            Task { await handlePickedPhotoOrVideo(newItem) }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let first = urls.first {
                Task { await handleImportedFile(first) }
            }
        }
        .sheet(isPresented: $showProfileMedia) {
            TgProfileMediaSheet(chatId: chatId, dialog: dialog) { playTarget in
                showProfileMedia = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    tg.activeVideo = playTarget
                }
            }
        }
        .sheet(item: $discussionTarget) { post in
            TgDiscussionSheet(channelId: chatId, post: post)
        }
        .sheet(isPresented: Binding(
            get: { forwardTargetIds != nil },
            set: { if !$0 { forwardTargetIds = nil } }
        )) {
            if let ids = forwardTargetIds {
                TgForwardPickerSheet(fromChatId: chatId, messageIds: ids)
            }
        }
        .sheet(item: $photoPreviewMsg) { msg in
            TgPhotoPreviewSheet(message: msg)
        }
        .sheet(item: $webSheetURL) { item in
            TgSafariSheet(url: item.url)
        }
    }

    // MARK: - Message Stream

    private var messageScrollList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 8) {
                    if hasMore {
                        HStack {
                            Spacer()
                            if isLoadingOlder {
                                ProgressView().controlSize(.small)
                            } else {
                                Button("加载更早消息") {
                                    Task { await tg.loadOlderMessages(chatId: chatId, topicId: topicId) }
                                }
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(TgTheme.tint)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 8)
                        .onAppear {
                            Task { await tg.loadOlderMessages(chatId: chatId, topicId: topicId) }
                        }
                    }

                    ForEach(rows) { row in
                        rowView(for: row, scrollProxy: proxy)
                            .id(row.id)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .overlay {
                if isLoading && messages.isEmpty {
                    ProgressView("正在同步聊天消息…")
                        .font(.system(size: 13.5))
                        .foregroundStyle(Palette.textSecondary)
                }
            }
        }
    }

    @ViewBuilder
    private func rowView(for row: TgChatRowItem, scrollProxy: ScrollViewProxy) -> some View {
        switch row {
        case .dateHeader(_, let label):
            Text(label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Palette.textSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(Capsule().fill(Palette.surface.opacity(0.85)))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)

        case .service(let msg):
            Text(msg.serviceText ?? "系统消息")
                .font(.system(size: 12))
                .foregroundStyle(Palette.textSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(Capsule().fill(Palette.fieldFill))
                .frame(maxWidth: .infinity)

        case .single(let msg):
            TgMessageBubbleRow(
                primary: msg,
                albumItems: nil,
                dialog: dialog,
                isHighlighted: highlightedMsgId == msg.id,
                onJumpToMessage: { targetId in jumpToMessage(targetId, proxy: scrollProxy) },
                onReply: { replyingTo = $0; editingTarget = nil },
                onEdit: { editingTarget = $0; replyingTo = nil; composerText = $0.text },
                onForward: { forwardTargetIds = $0 },
                onOpenComments: { discussionTarget = $0 },
                onPreviewPhoto: { photoPreviewMsg = $0 },
                onPlayVideo: { openVideoPlayer($0) },
                onOpenURL: { webSheetURL = TgIdentifiableURL(url: $0) }
            )

        case .album(_, let items):
            if let lead = items.first {
                let captionCarrier = items.first(where: { !$0.text.isEmpty }) ?? lead
                TgMessageBubbleRow(
                    primary: captionCarrier,
                    albumItems: items,
                    dialog: dialog,
                    isHighlighted: items.contains(where: { $0.id == highlightedMsgId }),
                    onJumpToMessage: { targetId in jumpToMessage(targetId, proxy: scrollProxy) },
                    onReply: { replyingTo = $0; editingTarget = nil },
                    onEdit: { editingTarget = $0; replyingTo = nil; composerText = $0.text },
                    onForward: { forwardTargetIds = $0 },
                    onOpenComments: { discussionTarget = $0 },
                    onPreviewPhoto: { photoPreviewMsg = $0 },
                    onPlayVideo: { openVideoPlayer($0) },
                    onOpenURL: { webSheetURL = TgIdentifiableURL(url: $0) }
                )
            }
        }
    }

    private func jumpToMessage(_ msgId: Int, proxy: ScrollViewProxy) {
        if let targetRow = rows.first(where: { $0.contains(messageId: msgId) }) {
            Haptics.selection()
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                proxy.scrollTo(targetRow.id, anchor: .center)
                highlightedMsgId = msgId
            }
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                if highlightedMsgId == msgId {
                    withAnimation { highlightedMsgId = nil }
                }
            }
        }
    }

    private func openVideoPlayer(_ msg: TgMessageSummary) {
        guard let media = msg.media, media.isPlayableVideo else { return }
        Haptics.tap()
        tg.activeVideo = TgPlayingVideoTarget(
            chatId: msg.chatId,
            messageId: msg.id,
            title: msg.text.isEmpty ? (media.fileName ?? dialog?.title ?? "Telegram 视频") : String(msg.text.prefix(48)),
            senderName: msg.senderName,
            media: media
        )
    }

    // MARK: - Native Composer Bar

    private var composerArea: some View {
        VStack(spacing: 0) {
            Divider().overlay(Palette.hairline)

            if let rep = replyingTo {
                HStack(spacing: 10) {
                    Rectangle()
                        .fill(TgTheme.tint)
                        .frame(width: 3, height: 30)
                        .clipShape(Capsule())
                    VStack(alignment: .leading, spacing: 2) {
                        Text("回复 \(rep.senderName)")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(TgTheme.tint)
                        Text(rep.previewLine)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        replyingTo = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(Palette.textTertiary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Palette.surface)
            } else if let edit = editingTarget {
                HStack(spacing: 10) {
                    Image(systemName: "pencil")
                        .foregroundStyle(TgTheme.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("编辑消息")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(TgTheme.tint)
                        Text(edit.previewLine)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        editingTarget = nil
                        composerText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(Palette.textTertiary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Palette.surface)
            }

            HStack(alignment: .bottom, spacing: 10) {
                Menu {
                    PhotosPicker(
                        selection: $selectedPhotoItem,
                        matching: .any(of: [.images, .videos])
                    ) {
                        Label("相册图片或视频", systemImage: "photo.on.rectangle")
                    }

                    Button {
                        showFileImporter = true
                    } label: {
                        Label("发送原画文件", systemImage: "doc.fill")
                    }
                } label: {
                    Image(systemName: "paperclip")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(Palette.textSecondary)
                        .frame(width: 36, height: 36)
                }
                .disabled(isSending)

                TextField(dialog?.isChannel == true ? "在频道发言（需管理员权限）…" : "发送消息…", text: $composerText, axis: .vertical)
                    .lineLimit(1...5)
                    .font(.system(size: 15.5))
                    .padding(.horizontal, 13)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Palette.fieldFill))

                Button {
                    Task { await submitComposer() }
                } label: {
                    ZStack {
                        Circle()
                            .fill(canSend ? TgTheme.tint : Palette.fieldFill)
                            .frame(width: 35, height: 35)
                        if isSending {
                            ProgressView().controlSize(.mini).tint(.white)
                        } else {
                            Image(systemName: editingTarget != nil ? "checkmark" : "arrow.up")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(canSend ? .white : Palette.textTertiary)
                        }
                    }
                }
                .disabled(!canSend || isSending)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Palette.surface)
        }
    }

    private var canSend: Bool {
        !composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submitComposer() async {
        let text = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        isSending = true
        defer { isSending = false }

        do {
            if let edit = editingTarget {
                try await tg.editMessage(chatId: chatId, messageId: edit.id, text: text)
                editingTarget = nil
            } else {
                _ = try await tg.sendText(
                    chatId: chatId,
                    text: text,
                    replyToMsgId: replyingTo?.id,
                    topicId: topicId
                )
                replyingTo = nil
            }
            composerText = ""
            tg.draftsByThread[threadKey] = ""
            Haptics.selection()
        } catch {
            tg.onBanner(error.localizedDescription, true)
        }
    }

    private func handlePickedPhotoOrVideo(_ item: PhotosPickerItem) async {
        isSending = true
        defer { isSending = false }
        do {
            guard let picked = try await item.loadTransferable(type: TgPickedMediaFile.self) else { return }
            defer { try? FileManager.default.removeItem(at: picked.url) }

            let isMovie = picked.contentType.conforms(to: .movie)
                || item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) })
            let ext = picked.url.pathExtension.isEmpty ? (isMovie ? "mp4" : "jpg") : picked.url.pathExtension
            let utType = UTType(filenameExtension: ext) ?? picked.contentType
            let mime = utType.preferredMIMEType ?? (isMovie ? "video/mp4" : "image/jpeg")
            let caption = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try await tg.uploadMediaFile(
                chatId: chatId,
                fileURL: picked.url,
                fileName: "upload_\(Int(Date().timeIntervalSince1970)).\(ext)",
                mimeType: mime,
                caption: caption,
                replyToMsgId: replyingTo?.id,
                topicId: topicId
            )
            composerText = ""
            replyingTo = nil
            Haptics.success()
        } catch {
            tg.onBanner("发送媒体失败：\(error.localizedDescription)", true)
        }
    }

    private func handleImportedFile(_ url: URL) async {
        isSending = true
        defer { isSending = false }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let caption = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
            let utType = UTType(filenameExtension: url.pathExtension)
            let mime = utType?.preferredMIMEType ?? "application/octet-stream"
            _ = try await tg.uploadMediaFile(
                chatId: chatId,
                fileURL: url,
                fileName: url.lastPathComponent,
                mimeType: mime,
                caption: caption,
                replyToMsgId: replyingTo?.id,
                topicId: topicId,
                asDocument: true
            )
            composerText = ""
            replyingTo = nil
            Haptics.success()
        } catch {
            tg.onBanner("发送文件失败：\(error.localizedDescription)", true)
        }
    }
}

/// File-backed `Transferable` staging wrapper so large picked videos stream directly from disk without OOM.
private struct TgPickedMediaFile: Transferable, Sendable {
    let url: URL
    let contentType: UTType

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            try Self.stageFile(received.file, defaultExt: "mp4", contentType: .movie)
        }
        FileRepresentation(importedContentType: .image) { received in
            try Self.stageFile(received.file, defaultExt: "jpg", contentType: .image)
        }
        FileRepresentation(importedContentType: .data) { received in
            try Self.stageFile(received.file, defaultExt: "bin", contentType: .data)
        }
    }

    private static func stageFile(_ source: URL, defaultExt: String, contentType: UTType) throws -> TgPickedMediaFile {
        let ext = source.pathExtension.isEmpty ? defaultExt : source.pathExtension
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("relay_tg_pick_\(UUID().uuidString).\(ext)")
        let fm = FileManager.default
        if fm.fileExists(atPath: dest.path) {
            try? fm.removeItem(at: dest)
        }
        try fm.copyItem(at: source, to: dest)
        return TgPickedMediaFile(url: dest, contentType: contentType)
    }
}

// MARK: - Authentic Telegram Bubble + Album Mosaic + Inline Buttons + Reactions

struct TgMessageBubbleRow: View {
    let primary: TgMessageSummary
    let albumItems: [TgMessageSummary]?
    let dialog: TgDialogSummary?
    let isHighlighted: Bool
    var onJumpToMessage: (Int) -> Void
    var onReply: (TgMessageSummary) -> Void
    var onEdit: (TgMessageSummary) -> Void
    var onForward: ([Int]) -> Void
    var onOpenComments: (TgMessageSummary) -> Void
    var onPreviewPhoto: (TgMessageSummary) -> Void
    var onPlayVideo: (TgMessageSummary) -> Void
    var onOpenURL: (URL) -> Void

    @Environment(TgStore.self) private var tg

    private var showGroupAvatar: Bool {
        !primary.isOutgoing && !primary.isChannelPost && (dialog?.isGroupLike == true)
    }

    private var isStickerOnly: Bool {
        albumItems == nil && primary.media?.kind == "sticker" && primary.text.isEmpty
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if primary.isOutgoing && !primary.isChannelPost {
                Spacer(minLength: 38)
            } else if showGroupAvatar {
                TgPeerAvatarView(
                    peerId: primary.senderId ?? primary.chatId,
                    title: primary.senderName,
                    avatarPath: primary.senderAvatarUrl,
                    size: 33,
                    api: tg.api
                )
            }

            VStack(alignment: primary.isOutgoing && !primary.isChannelPost ? .trailing : .leading, spacing: 4) {
                bubbleBody
                if !primary.inlineButtons.isEmpty {
                    inlineKeyboardGrid
                }
            }
            .frame(maxWidth: primary.isChannelPost ? 520 : 320, alignment: primary.isOutgoing && !primary.isChannelPost ? .trailing : .leading)

            if !primary.isOutgoing || primary.isChannelPost {
                Spacer(minLength: primary.isChannelPost ? 8 : 34)
            }
        }
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(isHighlighted ? TgTheme.wash : Color.clear)
                .padding(.horizontal, -6)
        )
        .contextMenu {
            Button {
                onReply(primary)
            } label: {
                Label("回复", systemImage: "arrowshape.turn.up.left")
            }

            Menu("回应表情") {
                ForEach(["👍", "❤️", "🔥", "😂", "🎉", "😢"], id: \.self) { emoji in
                    Button(emoji) {
                        let chosen = primary.reactions.first(where: { $0.emoji == emoji })?.chosen ?? false
                        Task { await tg.toggleReaction(chatId: primary.chatId, messageId: primary.id, emoji: emoji, currentlyChosen: chosen) }
                    }
                }
            }

            if !primary.text.isEmpty {
                Button {
                    UIPasteboard.general.string = primary.text
                    Haptics.selection()
                } label: {
                    Label("复制文本", systemImage: "doc.on.doc")
                }
            }

            if let media = primary.media, media.isPlayableVideo {
                Button {
                    onPlayVideo(primary)
                } label: {
                    Label("多线程加速播放", systemImage: "play.fill")
                }
            }

            Button {
                let ids = albumItems?.map(\.id) ?? [primary.id]
                onForward(ids)
            } label: {
                Label("转发…", systemImage: "arrowshape.turn.up.right")
            }

            if let selfDialog = tg.dialogs.first(where: \.isSelf) {
                Button {
                    let ids = albumItems?.map(\.id) ?? [primary.id]
                    Task { await tg.forwardMessages(fromChatId: primary.chatId, toChatId: selfDialog.chatId, messageIds: ids) }
                } label: {
                    Label("一键存入收藏夹", systemImage: "bookmark")
                }
            }

            if primary.isOutgoing && !primary.text.isEmpty {
                Button {
                    onEdit(primary)
                } label: {
                    Label("编辑", systemImage: "pencil")
                }
            }

            Divider()

            Button(role: .destructive) {
                let ids = albumItems?.map(\.id) ?? [primary.id]
                Task { await tg.deleteMessages(chatId: primary.chatId, messageIds: ids) }
            } label: {
                Label("删除消息", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private var bubbleBody: some View {
        if isStickerOnly, let media = primary.media {
            TgRemoteImageView(relativePath: media.mediaUrl ?? media.thumbUrl, api: tg.api, contentMode: .fit)
                .frame(width: 156, height: 156)
        } else {
            VStack(alignment: .leading, spacing: 7) {
                // Sender header for groups / forwards
                if showGroupAvatar {
                    HStack(spacing: 6) {
                        Text(primary.senderName)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(TgFormatters.peerColor(for: primary.senderId ?? primary.chatId))
                            .lineLimit(1)
                        if let rank = primary.senderRank, !rank.isEmpty {
                            Text(rank)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Palette.textTertiary)
                        }
                    }
                }

                if let fwd = primary.forwardFromName {
                    HStack(spacing: 4) {
                        Image(systemName: "arrowshape.turn.up.right.fill")
                            .font(.system(size: 10))
                        Text("转发自 \(fwd)")
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(TgTheme.tint)
                }

                // Reply quote bar
                if let rep = primary.replyTo {
                    Button {
                        onJumpToMessage(rep.replyToMsgId)
                    } label: {
                        HStack(spacing: 8) {
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(TgTheme.tint)
                                .frame(width: 3)
                            VStack(alignment: .leading, spacing: 2) {
                                if let sName = rep.senderName, !sName.isEmpty {
                                    Text(sName)
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(TgTheme.tint)
                                        .lineLimit(1)
                                }
                                Text(rep.quoteText ?? rep.previewText ?? "原消息")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Palette.textSecondary)
                                    .lineLimit(2)
                            }
                            Spacer(minLength: 0)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 5)
                        .padding(.horizontal, 8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(TgTheme.wash))
                    }
                    .buttonStyle(.plain)
                }

                // Album Mosaic OR Single Media
                if let albumItems, albumItems.count > 1 {
                    albumMosaicView(albumItems)
                } else if let media = primary.media {
                    singleMediaView(msg: primary, media: media)
                }

                // Message Text / Caption
                if !primary.text.isEmpty {
                    Text(primary.text)
                        .font(.system(size: 15.5))
                        .foregroundStyle(Palette.textPrimary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // Reactions Row
                if !primary.reactions.isEmpty {
                    FlowReactionsRow(reactions: primary.reactions) { rc in
                        Task {
                            await tg.toggleReaction(
                                chatId: primary.chatId,
                                messageId: primary.id,
                                emoji: rc.emoji,
                                currentlyChosen: rc.chosen
                            )
                        }
                    }
                }

                // Metadata Footer (Views, Edited, Time)
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    if let views = primary.views {
                        HStack(spacing: 2) {
                            Image(systemName: "eye")
                                .font(.system(size: 10))
                            Text(TgDialogSummary.formatCount(views))
                        }
                    }
                    if primary.isEdited {
                        Text("已编辑")
                    }
                    Text(TgFormatters.formatMessageTime(primary.sentDate))
                }
                .font(.system(size: 11))
                .foregroundStyle(Palette.textTertiary)

                // Channel Comments Entry Bar
                if primary.canGetComments {
                    Divider().overlay(Palette.hairline)
                    Button {
                        Haptics.tap()
                        onOpenComments(primary)
                    } label: {
                        HStack {
                            Image(systemName: "text.bubble")
                                .font(.system(size: 13, weight: .semibold))
                            Text((primary.commentsCount ?? 0) > 0 ? "\(primary.commentsCount!) 条评论" : "发表评论")
                                .font(.system(size: 13.5, weight: .semibold))
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(TgTheme.tint)
                        .padding(.top, 2)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(primary.isOutgoing && !primary.isChannelPost ? TgTheme.outgoingBubble : Palette.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Palette.hairline, lineWidth: 0.6)
            )
        }
    }

    // MARK: - Media Renderers

    @ViewBuilder
    private func singleMediaView(msg: TgMessageSummary, media: TgMediaInfo) -> some View {
        if media.isPlayableVideo {
            videoCardView(msg: msg, media: media, compact: false)
        } else if media.kind == "photo" {
            Button {
                onPreviewPhoto(msg)
            } label: {
                TgRemoteImageView(relativePath: media.mediaUrl ?? media.thumbUrl, api: tg.api)
                    .aspectRatio(media.aspectRatio, contentMode: .fill)
                    .frame(maxWidth: .infinity, maxHeight: 300)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
        } else if media.kind == "document" || media.kind == "audio" || media.kind == "voice" {
            HStack(spacing: 11) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(TgTheme.wash)
                        .frame(width: 42, height: 42)
                    Image(systemName: media.kind == "voice" ? "waveform" : media.kind == "audio" ? "music.note" : "doc.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(TgTheme.tint)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(media.fileName ?? (media.kind == "voice" ? "语音消息" : "附件文件"))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                    Text([media.formattedFileSize, media.formattedDuration, media.mimeType].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 11.5))
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(9)
            .background(RoundedRectangle(cornerRadius: 12).fill(Palette.fieldFill))
        } else if media.kind == "webpage", let wp = media.webpage {
            Button {
                if let u = URL(string: wp.url) { onOpenURL(u) }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    if let site = wp.siteName {
                        Text(site)
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundStyle(TgTheme.tint)
                    }
                    if let title = wp.title {
                        Text(title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(Palette.textPrimary)
                            .lineLimit(2)
                    }
                    if let desc = wp.description {
                        Text(desc)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(3)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Palette.fieldFill))
            }
            .buttonStyle(.plain)
        } else if media.kind == "poll", let poll = media.poll {
            VStack(alignment: .leading, spacing: 7) {
                Text("📊 \(poll.question)")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(Palette.textPrimary)
                ForEach(poll.options) { opt in
                    let pct = poll.totalVoters > 0 ? Int((Double(opt.voters) / Double(poll.totalVoters)) * 100) : 0
                    HStack {
                        Text(opt.text)
                            .font(.system(size: 13))
                        Spacer()
                        Text("\(pct)%")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Palette.textSecondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Palette.fieldFill))
                }
                Text("\(poll.totalVoters) 人参与投票")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.textTertiary)
            }
        }
    }

    private func videoCardView(msg: TgMessageSummary, media: TgMediaInfo, compact: Bool) -> some View {
        let resumeSec = tg.savedPosition(chatId: msg.chatId, messageId: msg.id)
        let resumeRatio: Double = {
            guard resumeSec > 0, let dur = media.duration, dur > 0 else { return 0 }
            return min(1.0, max(0, resumeSec / dur))
        }()

        return Button {
            onPlayVideo(msg)
        } label: {
            ZStack {
                if let thumb = media.thumbUrl {
                    TgRemoteImageView(relativePath: thumb, api: tg.api)
                } else {
                    LinearGradient(
                        colors: [Color(hex: 0x182533), Color(hex: 0x0E1621)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }

                Color.black.opacity(0.22)

                // Play button
                ZStack {
                    Circle()
                        .fill(.black.opacity(0.56))
                        .frame(width: compact ? 40 : 52, height: compact ? 40 : 52)
                    Image(systemName: "play.fill")
                        .font(.system(size: compact ? 16 : 21, weight: .bold))
                        .foregroundStyle(.white)
                        .offset(x: 1.5)
                }

                // Top-left badge (Duration + FileSize + HEVC/MKV)
                VStack {
                    HStack {
                        Text(media.videoBadgeText)
                            .font(.system(size: compact ? 10 : 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(.black.opacity(0.62)))
                        Spacer()
                        if msg.isContentProtected {
                            Image(systemName: "lock.open.fill")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(5)
                                .background(Circle().fill(.black.opacity(0.55)))
                        }
                    }
                    .padding(7)

                    Spacer()

                    if !compact, media.kind == "document", let fn = media.fileName {
                        Text(fn)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 9)
                            .padding(.bottom, resumeRatio > 0 ? 8 : 6)
                    }

                    if resumeRatio > 0 {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Rectangle().fill(.white.opacity(0.25))
                                Rectangle()
                                    .fill(TgTheme.tint)
                                    .frame(width: geo.size.width * resumeRatio)
                            }
                        }
                        .frame(height: 3.5)
                    }
                }
            }
            .aspectRatio(compact ? 1.0 : media.aspectRatio, contentMode: .fill)
            .frame(maxWidth: .infinity, maxHeight: compact ? 145 : 260)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func albumMosaicView(_ items: [TgMessageSummary]) -> some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: items.count == 2 || items.count == 4 ? 2 : min(3, items.count))
        return LazyVGrid(columns: columns, spacing: 4) {
            ForEach(items) { item in
                if let media = item.media {
                    if media.isPlayableVideo {
                        videoCardView(msg: item, media: media, compact: true)
                    } else {
                        Button {
                            onPreviewPhoto(item)
                        } label: {
                            TgRemoteImageView(relativePath: media.thumbUrl ?? media.mediaUrl, api: tg.api)
                                .frame(height: 126)
                                .clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: - Bot Inline Keyboard Grid

    private var inlineKeyboardGrid: some View {
        VStack(spacing: 5) {
            ForEach(Array(primary.inlineButtons.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 5) {
                    ForEach(row) { btn in
                        let lockKey = "\(primary.chatId):\(primary.id):\(btn.id)"
                        let busy = tg.pendingCallbackButtons.contains(lockKey)
                        Button {
                            Task {
                                if let openTarget = await tg.clickInlineButton(chatId: primary.chatId, messageId: primary.id, button: btn) {
                                    onOpenURL(openTarget)
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                if busy {
                                    ProgressView().controlSize(.mini)
                                }
                                Text(btn.text)
                                    .font(.system(size: 13, weight: .semibold))
                                    .lineLimit(1)
                                if btn.kind == "url" || btn.kind == "webview" {
                                    Image(systemName: "arrow.up.right")
                                        .font(.system(size: 10, weight: .bold))
                                }
                            }
                            .foregroundStyle(Palette.textPrimary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .padding(.horizontal, 8)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Palette.surface.opacity(0.92)))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Palette.hairlineStrong, lineWidth: 0.6))
                        }
                        .buttonStyle(.plain)
                        .disabled(busy)
                    }
                }
            }
        }
    }
}

private struct FlowReactionsRow: View {
    let reactions: [TgReactionCount]
    var onTap: (TgReactionCount) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(reactions) { rc in
                    Button {
                        onTap(rc)
                    } label: {
                        HStack(spacing: 4) {
                            Text(rc.emoji)
                                .font(.system(size: 13))
                            Text("\(rc.count)")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(rc.chosen ? TgTheme.tint : Palette.textSecondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(rc.chosen ? TgTheme.wash : Palette.fieldFill)
                        )
                        .overlay(
                            Capsule()
                                .stroke(rc.chosen ? TgTheme.tint.opacity(0.45) : Color.clear, lineWidth: 0.8)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

struct TgIdentifiableURL: Identifiable {
    let id = UUID()
    let url: URL
}
