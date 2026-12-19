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
                    .fixedSize()

                    VStack(alignment: .leading, spacing: 3) {
                        Text("按全部消息流查看")
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(Palette.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text("聚合展示所有子话题内的最新发言与视频")
                            .font(.system(size: 12.5))
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Spacer(minLength: 8)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.textTertiary)
                        .fixedSize()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .fill(Palette.surface.opacity(0.85))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .stroke(Palette.hairline, lineWidth: 0.6)
                )
            }
            .buttonStyle(.plain)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))

            HStack(spacing: 8) {
                Text("话题列表")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Palette.textSecondary)
                if !topics.isEmpty {
                    Text("\(topics.count)")
                        .font(.system(size: 11, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Palette.textTertiary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Palette.fieldFill))
                        .fixedSize()
                }
                Spacer(minLength: 0)
            }
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 4, trailing: 16))

            if topics.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "bubble.left.and.text.bubble.right")
                        .font(.system(size: 28))
                        .foregroundStyle(Palette.textTertiary)
                    Text("暂无子话题")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(Palette.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 44)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else {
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
                            .fixedSize()

                            VStack(alignment: .leading, spacing: 4) {
                                HStack(alignment: .center, spacing: 6) {
                                    Text(topic.title)
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(Palette.textPrimary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    if topic.isClosed {
                                        Image(systemName: "lock.fill")
                                            .font(.system(size: 11))
                                            .foregroundStyle(Palette.textTertiary)
                                            .fixedSize()
                                    }
                                    Spacer(minLength: 8)
                                    if let last = topic.lastMessage {
                                        Text(TgFormatters.formatDialogTime(last.sentDate))
                                            .font(.system(size: 12))
                                            .monospacedDigit()
                                            .foregroundStyle(Palette.textTertiary)
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                            .layoutPriority(1)
                                    }
                                }
                                HStack(alignment: .center, spacing: 8) {
                                    Text(topic.lastMessage?.previewLine ?? "暂无消息")
                                        .font(.system(size: 13.5))
                                        .foregroundStyle(Palette.textSecondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    if topic.unreadCount > 0 {
                                        Text(topic.unreadCount > 999 ? "999+" : "\(topic.unreadCount)")
                                            .font(.system(size: 11.5, weight: .bold))
                                            .monospacedDigit()
                                            .lineLimit(1)
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(Capsule().fill(TgTheme.tint))
                                            .fixedSize()
                                            .layoutPriority(1)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 7, leading: 16, bottom: 7, trailing: 16))
                    .alignmentGuide(.listRowSeparatorLeading) { _ in 68 }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .safeAreaPadding(.bottom, 20)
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

    @State private var replyingTo: TgMessageSummary? = nil
    @State private var editingTarget: TgMessageSummary? = nil
    @State private var highlightedMsgId: Int? = nil
    @State private var pendingJumpMessageId: Int? = nil

    // In-chat search bar state
    @State private var showInChatSearch = false
    @State private var inChatSearchQuery = ""
    @State private var inChatSearchMatches: [TgMessageSummary] = []
    @State private var inChatSearchIndex = 0
    @State private var isSearchingInChat = false
    @State private var hasExecutedInChatSearch = false
    @State private var inChatSearchGeneration = 0
    @FocusState private var isInChatSearchFocused: Bool

    private struct ProfileMediaSheetConfig: Identifiable {
        let id = UUID()
        let tab: TgProfileMediaSheet.MediaTab
        let query: String
    }

    @State private var profileMediaSheetConfig: ProfileMediaSheetConfig? = nil
    @State private var discussionTarget: TgMessageSummary? = nil
    @State private var forwardTargetIds: [Int]? = nil
    @State private var photoPreviewMsg: TgMessageSummary? = nil
    @State private var webSheetURL: TgIdentifiableURL? = nil
    @State private var visibleVideoPrewarmTask: Task<Void, Never>? = nil
    @State private var lastScheduledPrewarmKey: String? = nil

    private var threadKey: String { TgStore.threadKey(chatId: chatId, topicId: topicId) }
    private var dialog: TgDialogSummary? { tg.dialog(for: chatId) }
    private var messages: [TgMessageSummary] { tg.messagesByThread[threadKey] ?? [] }
    private var rows: [TgChatRowItem] { TgChatTimelineGrouper.buildRows(from: messages) }
    private var isLoading: Bool { tg.loadingThreads.contains(threadKey) }
    private var isLoadingOlder: Bool { tg.loadingOlderThreads.contains(threadKey) }
    private var hasMore: Bool { tg.hasMoreByThread[threadKey] ?? false }

    private var currentInChatMatch: TgMessageSummary? {
        guard inChatSearchMatches.indices.contains(inChatSearchIndex) else { return nil }
        return inChatSearchMatches[inChatSearchIndex]
    }

    private var currentMatchIsInLoadedRows: Bool {
        guard let match = currentInChatMatch else { return false }
        return rows.contains(where: { $0.contains(messageId: match.id) })
    }

    var body: some View {
        VStack(spacing: 0) {
            if showInChatSearch {
                inChatSearchBar
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            messageScrollList
            TgChatComposerBar(
                chatId: chatId,
                topicId: topicId,
                threadKey: threadKey,
                isChannel: dialog?.isChannel == true,
                replyingTo: $replyingTo,
                editingTarget: $editingTarget
            )
        }
        .background(AmbientBackground(tint: TgTheme.glow))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button {
                    Haptics.tap()
                    openProfileMedia(tab: .videos, query: "")
                } label: {
                    HStack(spacing: 8) {
                        TgPeerAvatarView(
                            peerId: chatId,
                            title: dialog?.title ?? "TG",
                            avatarPath: dialog?.avatarUrl,
                            isSelf: dialog?.isSelf ?? false,
                            size: 30,
                            api: tg.api
                        )
                        .fixedSize()

                        VStack(alignment: .leading, spacing: 1) {
                            Text(topicTitle.map { "# \($0)" } ?? (dialog?.title ?? "会话"))
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(Palette.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Text(dialog?.peerSubtitle ?? "点击查看共享媒体与文件")
                                .font(.system(size: 11))
                                .foregroundStyle(Palette.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .frame(minWidth: 0, maxWidth: 190, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    Haptics.selection()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        if showInChatSearch {
                            closeInChatSearch()
                        } else {
                            showInChatSearch = true
                            isInChatSearchFocused = true
                        }
                    }
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(showInChatSearch ? TgTheme.tint : Palette.textPrimary)
                }
                .accessibilityLabel("搜索本会话消息")

                Button {
                    Haptics.tap()
                    openProfileMedia(tab: .videos, query: "")
                } label: {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 15, weight: .medium))
                }
                .accessibilityLabel("共享媒体与资料")
            }
        }
        .onAppear {
            tg.setActiveThread(chatId: chatId, topicId: topicId)
        }
        .onDisappear {
            visibleVideoPrewarmTask?.cancel()
            visibleVideoPrewarmTask = nil
            lastScheduledPrewarmKey = nil
            if tg.activeChatId == chatId && tg.activeTopicId == topicId {
                tg.setActiveThread(chatId: nil, topicId: nil)
            }
        }
        .task(id: threadKey) {
            tg.setActiveThread(chatId: chatId, topicId: topicId)
            await tg.loadMessages(chatId: chatId, topicId: topicId)
        }
        .sheet(item: $profileMediaSheetConfig) { config in
            TgProfileMediaSheet(
                chatId: chatId,
                dialog: dialog,
                initialTab: config.tab,
                initialQuery: config.query,
                onJumpToMessage: { msgId in
                    profileMediaSheetConfig = nil
                    Task {
                        try? await Task.sleep(for: .milliseconds(250))
                        pendingJumpMessageId = msgId
                    }
                },
                onSelectVideo: { playTarget in
                    visibleVideoPrewarmTask?.cancel()
                    visibleVideoPrewarmTask = nil
                    tg.prewarmVideo(chatId: playTarget.chatId, messageId: playTarget.messageId)
                    profileMediaSheetConfig = nil
                    Task {
                        try? await Task.sleep(for: .milliseconds(250))
                        tg.activeVideo = playTarget
                    }
                }
            )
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
            if TgURLRouter.isHTTPURL(item.url) {
                TgSafariSheet(url: item.url)
            }
        }
    }

    // MARK: - In-Chat Search Bar (Vertically Layered, Zero Crowding)

    private var inChatSearchBar: some View {
        let trimmed = inChatSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(spacing: 8) {
            // Layer 1: Dedicated search input + Cancel/Close
            HStack(spacing: 10) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Palette.textTertiary)
                        .fixedSize()

                    TextField("搜索本会话消息…", text: $inChatSearchQuery)
                        .font(.system(size: 14.5))
                        .submitLabel(.search)
                        .focused($isInChatSearchFocused)
                        .frame(maxWidth: .infinity)
                        .onSubmit {
                            Task { await executeInChatSearch() }
                        }

                    if !inChatSearchQuery.isEmpty {
                        Button {
                            inChatSearchGeneration += 1
                            inChatSearchQuery = ""
                            inChatSearchMatches = []
                            inChatSearchIndex = 0
                            isSearchingInChat = false
                            hasExecutedInChatSearch = false
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(Palette.textTertiary)
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                    }

                    if !trimmed.isEmpty {
                        Button {
                            Task { await executeInChatSearch() }
                        } label: {
                            Group {
                                if isSearchingInChat {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .tint(.white)
                                } else {
                                    Text("搜索")
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .lineLimit(1)
                                }
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(TgTheme.tint))
                            .fixedSize(horizontal: true, vertical: false)
                        }
                        .buttonStyle(.plain)
                        .disabled(isSearchingInChat)
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.fieldFill))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Palette.hairline, lineWidth: 0.6)
                )

                Button("关闭") {
                    Haptics.selection()
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                        closeInChatSearch()
                    }
                }
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(TgTheme.tint)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            }

            // Layer 2: Match counter + prev/next navigation + full list entry
            if isSearchingInChat || hasExecutedInChatSearch {
                HStack(spacing: 8) {
                    if isSearchingInChat {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.mini)
                                .fixedSize()
                            Text("正在搜索消息…")
                                .font(.system(size: 12.5))
                                .foregroundStyle(Palette.textSecondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else if !inChatSearchMatches.isEmpty {
                        HStack(spacing: 6) {
                            Text("\(inChatSearchIndex + 1) / \(inChatSearchMatches.count)")
                                .font(.system(size: 12.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(TgTheme.tint)
                                .lineLimit(1)
                                .fixedSize()
                            Text(currentMatchIsInLoadedRows ? "已定位到消息" : "较早历史消息")
                                .font(.system(size: 12))
                                .foregroundStyle(Palette.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        HStack(spacing: 6) {
                            Button {
                                openProfileMedia(tab: .search, query: trimmed)
                            } label: {
                                Text("全部列表")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(TgTheme.tint)
                                    .lineLimit(1)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Capsule().fill(TgTheme.wash))
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .buttonStyle(.plain)

                            Button {
                                stepInChatMatch(delta: 1)
                            } label: {
                                Image(systemName: "chevron.up")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(inChatSearchMatches.count > 1 ? Palette.textPrimary : Palette.textTertiary)
                                    .frame(width: 30, height: 30)
                                    .background(Circle().fill(Palette.fieldFill))
                            }
                            .buttonStyle(.plain)
                            .disabled(inChatSearchMatches.count <= 1)
                            .fixedSize()
                            .accessibilityLabel("上一条较早匹配")

                            Button {
                                stepInChatMatch(delta: -1)
                            } label: {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(inChatSearchMatches.count > 1 ? Palette.textPrimary : Palette.textTertiary)
                                    .frame(width: 30, height: 30)
                                    .background(Circle().fill(Palette.fieldFill))
                            }
                            .buttonStyle(.plain)
                            .disabled(inChatSearchMatches.count <= 1)
                            .fixedSize()
                            .accessibilityLabel("下一条较新匹配")
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                    } else {
                        Text("未找到与「\(trimmed)」匹配的消息")
                            .font(.system(size: 12.5))
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }

            // Layer 3: Compact preview strip when the matched message is older than loaded window
            if let match = currentInChatMatch, !currentMatchIsInLoadedRows, !isSearchingInChat {
                Button {
                    if let media = match.media, media.isPlayableVideo {
                        openVideoPlayer(match)
                    } else if match.media?.kind == "photo" {
                        photoPreviewMsg = match
                    } else {
                        openProfileMedia(tab: .search, query: trimmed)
                    }
                } label: {
                    HStack(spacing: 10) {
                        Rectangle()
                            .fill(TgTheme.tint)
                            .frame(width: 3)
                            .clipShape(Capsule())
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text(match.senderName)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(TgTheme.tint)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(TgFormatters.formatDialogTime(match.sentDate))
                                    .font(.system(size: 11))
                                    .monospacedDigit()
                                    .foregroundStyle(Palette.textTertiary)
                                    .lineLimit(1)
                                    .fixedSize()
                                    .layoutPriority(1)
                            }
                            Text(match.previewLine)
                                .font(.system(size: 12.5))
                                .foregroundStyle(Palette.textSecondary)
                                .lineLimit(2)
                                .truncationMode(.tail)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Image(systemName: match.media?.isPlayableVideo == true ? "play.circle.fill" : "chevron.right")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(TgTheme.tint)
                            .fixedSize()
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(TgTheme.wash.opacity(0.65)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Palette.surface)
        .overlay(alignment: .bottom) {
            Divider().overlay(Palette.hairline)
        }
    }

    private func openProfileMedia(tab: TgProfileMediaSheet.MediaTab, query: String) {
        profileMediaSheetConfig = ProfileMediaSheetConfig(tab: tab, query: query)
    }

    private func closeInChatSearch() {
        isInChatSearchFocused = false
        showInChatSearch = false
        inChatSearchGeneration += 1
        inChatSearchQuery = ""
        inChatSearchMatches = []
        inChatSearchIndex = 0
        isSearchingInChat = false
        hasExecutedInChatSearch = false
    }

    private func executeInChatSearch() async {
        let trimmed = inChatSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        inChatSearchGeneration += 1
        let gen = inChatSearchGeneration
        isSearchingInChat = true
        isInChatSearchFocused = false

        let qLower = trimmed.lowercased()
        let localHits = messages.filter {
            $0.text.lowercased().contains(qLower)
                || ($0.media?.fileName?.lowercased().contains(qLower) ?? false)
        }

        var combinedById: [Int: TgMessageSummary] = [:]
        for m in localHits { combinedById[m.id] = m }

        do {
            let res = try await tg.fetchFilteredMessages(
                chatId: chatId,
                filter: nil,
                query: trimmed,
                offsetId: nil,
                limit: 40
            )
            guard !Task.isCancelled, gen == inChatSearchGeneration else { return }
            for m in res.messages { combinedById[m.id] = m }
        } catch {
            guard !Task.isCancelled, gen == inChatSearchGeneration else { return }
        }

        let sorted = combinedById.values.sorted { $0.id > $1.id }
        inChatSearchMatches = sorted
        inChatSearchIndex = 0
        hasExecutedInChatSearch = true
        isSearchingInChat = false

        if let first = sorted.first, rows.contains(where: { $0.contains(messageId: first.id) }) {
            pendingJumpMessageId = first.id
        }
    }

    private func stepInChatMatch(delta: Int) {
        guard !inChatSearchMatches.isEmpty else { return }
        Haptics.selection()
        let count = inChatSearchMatches.count
        inChatSearchIndex = (inChatSearchIndex + delta + count) % count
        let target = inChatSearchMatches[inChatSearchIndex]
        if rows.contains(where: { $0.contains(messageId: target.id) }) {
            pendingJumpMessageId = target.id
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
                                Button {
                                    Task { await tg.loadOlderMessages(chatId: chatId, topicId: topicId) }
                                } label: {
                                    Text("加载更早消息")
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(TgTheme.tint)
                                        .lineLimit(1)
                                        .fixedSize()
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 6)
                                        .background(Capsule().fill(TgTheme.wash))
                                }
                                .buttonStyle(.plain)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 10)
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
                .padding(.vertical, 12)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: pendingJumpMessageId) { _, targetId in
                guard let targetId else { return }
                pendingJumpMessageId = nil
                jumpToMessage(targetId, proxy: proxy, notifyIfMissing: !showInChatSearch)
            }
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
                .lineLimit(1)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Capsule().fill(Palette.surface.opacity(0.88)))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)

        case .service(let msg):
            Text(msg.serviceText ?? "系统消息")
                .font(.system(size: 12))
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 5)
                .background(Capsule().fill(Palette.fieldFill))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 3)

        case .single(let msg):
            TgMessageBubbleRow(
                primary: msg,
                albumItems: nil,
                dialog: dialog,
                isHighlighted: highlightedMsgId == msg.id,
                onJumpToMessage: { targetId in jumpToMessage(targetId, proxy: scrollProxy, notifyIfMissing: true) },
                onReply: { replyingTo = $0; editingTarget = nil },
                onEdit: { editingTarget = $0; replyingTo = nil },
                onForward: { forwardTargetIds = $0 },
                onOpenComments: { discussionTarget = $0 },
                onPreviewPhoto: { photoPreviewMsg = $0 },
                onPlayVideo: { openVideoPlayer($0) },
                onVideoAppear: { scheduleVisibleVideoPrewarm($0) },
                onOpenURL: { handleOpenURLRoute($0) }
            )

        case .album(_, let items):
            if let lead = items.first {
                let captionCarrier = items.first(where: { !$0.text.isEmpty }) ?? lead
                TgMessageBubbleRow(
                    primary: captionCarrier,
                    albumItems: items,
                    dialog: dialog,
                    isHighlighted: items.contains(where: { $0.id == highlightedMsgId }),
                    onJumpToMessage: { targetId in jumpToMessage(targetId, proxy: scrollProxy, notifyIfMissing: true) },
                    onReply: { replyingTo = $0; editingTarget = nil },
                    onEdit: { editingTarget = $0; replyingTo = nil },
                    onForward: { forwardTargetIds = $0 },
                    onOpenComments: { discussionTarget = $0 },
                    onPreviewPhoto: { photoPreviewMsg = $0 },
                    onPlayVideo: { openVideoPlayer($0) },
                    onVideoAppear: { scheduleVisibleVideoPrewarm($0) },
                    onOpenURL: { handleOpenURLRoute($0) }
                )
            }
        }
    }

    private func jumpToMessage(_ msgId: Int, proxy: ScrollViewProxy, notifyIfMissing: Bool = false) {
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
        } else if notifyIfMissing {
            tg.onBanner("该消息位于较早历史中，向上滚动加载更早消息后可定位", false)
        }
    }

    private func scheduleVisibleVideoPrewarm(_ msg: TgMessageSummary) {
        guard let media = msg.media, media.isPlayableVideo, tg.activeVideo == nil else { return }
        let key = "\(msg.chatId):\(msg.id)"
        if lastScheduledPrewarmKey == key, visibleVideoPrewarmTask != nil {
            return
        }
        lastScheduledPrewarmKey = key
        visibleVideoPrewarmTask?.cancel()
        let videoChatId = msg.chatId
        let videoMsgId = msg.id
        visibleVideoPrewarmTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(350))
            } catch {
                return
            }
            guard !Task.isCancelled, tg.activeVideo == nil else { return }
            visibleVideoPrewarmTask = nil
            tg.prewarmVideo(chatId: videoChatId, messageId: videoMsgId)
        }
    }

    private func openVideoPlayer(_ msg: TgMessageSummary) {
        guard let media = msg.media, media.isPlayableVideo else { return }
        Haptics.tap()
        visibleVideoPrewarmTask?.cancel()
        visibleVideoPrewarmTask = nil
        tg.prewarmVideo(chatId: msg.chatId, messageId: msg.id)
        tg.activeVideo = TgPlayingVideoTarget(
            chatId: msg.chatId,
            messageId: msg.id,
            title: msg.text.isEmpty ? (media.fileName ?? dialog?.title ?? "Telegram 视频") : String(msg.text.prefix(48)),
            senderName: msg.senderName,
            media: media
        )
    }

    private func handleOpenURLRoute(_ route: TgURLRoute) {
        let store = tg
        TgURLRouter.open(
            route,
            presentSafari: { safeURL in
                webSheetURL = TgIdentifiableURL(url: safeURL)
            },
            showBanner: { message, isError in
                store.onBanner(message, isError)
            }
        )
    }
}

// MARK: - Isolated Native Composer Bar (Prevents Full Timeline Re-Sort on Every Keystroke)

private struct TgChatComposerBar: View {
    let chatId: Int
    let topicId: Int?
    let threadKey: String
    let isChannel: Bool
    @Binding var replyingTo: TgMessageSummary?
    @Binding var editingTarget: TgMessageSummary?

    @Environment(TgStore.self) private var tg

    @State private var composerText = ""
    @State private var isSending = false
    @State private var selectedPhotoItem: PhotosPickerItem? = nil
    @State private var showFileImporter = false
    @FocusState private var isComposerFocused: Bool

    private var canSend: Bool {
        !composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider().overlay(Palette.hairline)

            if let rep = replyingTo {
                HStack(alignment: .center, spacing: 10) {
                    Rectangle()
                        .fill(TgTheme.tint)
                        .frame(width: 3, height: 32)
                        .clipShape(Capsule())
                        .fixedSize()
                    VStack(alignment: .leading, spacing: 2) {
                        Text("回复 \(rep.senderName)")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(TgTheme.tint)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(rep.previewLine)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Spacer(minLength: 8)
                    Button {
                        replyingTo = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 17))
                            .foregroundStyle(Palette.textTertiary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Palette.surface)
            } else if let edit = editingTarget {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "pencil")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(TgTheme.tint)
                        .fixedSize()
                    VStack(alignment: .leading, spacing: 2) {
                        Text("编辑消息")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(TgTheme.tint)
                            .lineLimit(1)
                        Text(edit.previewLine)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Spacer(minLength: 8)
                    Button {
                        editingTarget = nil
                        composerText = tg.draftsByThread[threadKey] ?? ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 17))
                            .foregroundStyle(Palette.textTertiary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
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
                        .contentShape(Circle())
                }
                .fixedSize()
                .disabled(isSending)

                TextField(isChannel ? "在频道发言（需管理员权限）…" : "发送消息…", text: $composerText, axis: .vertical)
                    .lineLimit(1...5)
                    .font(.system(size: 15.5))
                    .focused($isComposerFocused)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 8.5)
                    .background(RoundedRectangle(cornerRadius: 19, style: .continuous).fill(Palette.fieldFill))
                    .overlay(
                        RoundedRectangle(cornerRadius: 19, style: .continuous)
                            .stroke(Palette.hairline, lineWidth: 0.6)
                    )

                Button {
                    Task { await submitComposer() }
                } label: {
                    ZStack {
                        Circle()
                            .fill(canSend ? TgTheme.tint : Palette.fieldFill)
                            .frame(width: 36, height: 36)
                        if isSending {
                            ProgressView().controlSize(.mini).tint(.white)
                        } else {
                            Image(systemName: editingTarget != nil ? "checkmark" : "arrow.up")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(canSend ? .white : Palette.textTertiary)
                        }
                    }
                    .fixedSize()
                }
                .buttonStyle(.plain)
                .disabled(!canSend || isSending)
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 10)
            .background(Palette.surface)
        }
        .task(id: threadKey) {
            composerText = editingTarget?.text ?? (tg.draftsByThread[threadKey] ?? "")
        }
        .onChange(of: composerText) { _, val in
            if editingTarget == nil {
                tg.draftsByThread[threadKey] = val
            }
        }
        .onChange(of: editingTarget?.id) { _, _ in
            if let edit = editingTarget {
                composerText = edit.text
                isComposerFocused = true
            }
        }
        .onChange(of: replyingTo?.id) { _, _ in
            if replyingTo != nil {
                isComposerFocused = true
            }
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
                composerText = tg.draftsByThread[threadKey] ?? ""
            } else {
                _ = try await tg.sendText(
                    chatId: chatId,
                    text: text,
                    replyToMsgId: replyingTo?.id,
                    topicId: topicId
                )
                replyingTo = nil
                composerText = ""
                tg.draftsByThread[threadKey] = ""
            }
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
            tg.draftsByThread[threadKey] = ""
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
            tg.draftsByThread[threadKey] = ""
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
    var onVideoAppear: ((TgMessageSummary) -> Void)? = nil
    var onOpenURL: (TgURLRoute) -> Void

    @Environment(TgStore.self) private var tg

    private var showGroupAvatar: Bool {
        !primary.isOutgoing && !primary.isChannelPost && (dialog?.isGroupLike == true)
    }

    private var isStickerOnly: Bool {
        albumItems == nil && primary.media?.kind == "sticker" && primary.text.isEmpty
    }

    private var isCompactSingleLineBubble: Bool {
        !showGroupAvatar
            && primary.forwardFromName == nil
            && primary.replyTo == nil
            && albumItems == nil
            && primary.media == nil
            && primary.reactions.isEmpty
            && !primary.canGetComments
            && primary.views == nil
            && !primary.isEdited
            && !primary.text.isEmpty
            && primary.text.count <= 20
            && !primary.text.contains("\n")
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if primary.isOutgoing && !primary.isChannelPost {
                Spacer(minLength: 42)
            } else if showGroupAvatar {
                TgPeerAvatarView(
                    peerId: primary.senderId ?? primary.chatId,
                    title: primary.senderName,
                    avatarPath: primary.senderAvatarUrl,
                    size: 33,
                    api: tg.api
                )
                .fixedSize()
            }

            VStack(alignment: primary.isOutgoing && !primary.isChannelPost ? .trailing : .leading, spacing: 5) {
                bubbleBody
                if !primary.inlineButtons.isEmpty {
                    inlineKeyboardGrid
                }
            }
            .frame(maxWidth: primary.isChannelPost ? 520 : 304, alignment: primary.isOutgoing && !primary.isChannelPost ? .trailing : .leading)
            .layoutPriority(1)

            if !primary.isOutgoing || primary.isChannelPost {
                Spacer(minLength: primary.isChannelPost ? 8 : 36)
            }
        }
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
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
        } else if isCompactSingleLineBubble {
            HStack(alignment: .lastTextBaseline, spacing: 10) {
                Text(primary.text)
                    .font(.system(size: 15.5))
                    .foregroundStyle(Palette.textPrimary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                metadataTokens
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(primary.isOutgoing && !primary.isChannelPost ? TgTheme.outgoingBubble : Palette.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Palette.hairline, lineWidth: 0.6)
            )
        } else {
            VStack(alignment: .leading, spacing: 7) {
                // Sender header for groups / forwards
                if showGroupAvatar {
                    HStack(alignment: .center, spacing: 6) {
                        Text(primary.senderName)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(TgFormatters.peerColor(for: primary.senderId ?? primary.chatId))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if let rank = primary.senderRank, !rank.isEmpty {
                            Spacer(minLength: 4)
                            Text(rank)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Palette.textTertiary)
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(Palette.fieldFill))
                                .fixedSize()
                        }
                    }
                }

                if let fwd = primary.forwardFromName {
                    HStack(spacing: 4) {
                        Image(systemName: "arrowshape.turn.up.right.fill")
                            .font(.system(size: 10))
                            .fixedSize()
                        Text("转发自 \(fwd)")
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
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
                                        .truncationMode(.tail)
                                }
                                Text(rep.quoteText ?? rep.previewText ?? "原消息")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Palette.textSecondary)
                                    .lineLimit(2)
                                    .truncationMode(.tail)
                                    .multilineTextAlignment(.leading)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 6)
                        .padding(.horizontal, 9)
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(TgTheme.wash))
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
                        .multilineTextAlignment(.leading)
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

                // Metadata Footer (Views, Edited, Time, Read Check)
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    metadataTokens
                }
                .padding(.top, 1)

                // Channel Comments Entry Bar
                if primary.canGetComments {
                    Divider().overlay(Palette.hairline)
                    Button {
                        Haptics.tap()
                        onOpenComments(primary)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "text.bubble")
                                .font(.system(size: 13, weight: .semibold))
                                .fixedSize()
                            Text((primary.commentsCount ?? 0) > 0 ? "\(primary.commentsCount!) 条评论" : "发表评论")
                                .font(.system(size: 13.5, weight: .semibold))
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .fixedSize()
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

    private var metadataTokens: some View {
        HStack(spacing: 5) {
            if let views = primary.views {
                HStack(spacing: 2) {
                    Image(systemName: "eye")
                        .font(.system(size: 10))
                    Text(TgDialogSummary.formatCount(views))
                        .monospacedDigit()
                }
                .lineLimit(1)
                .fixedSize()
            }
            if primary.isEdited {
                Text("已编辑")
                    .lineLimit(1)
                    .fixedSize()
            }
            Text(TgFormatters.formatMessageTime(primary.sentDate))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
            if primary.isOutgoing && !primary.isChannelPost, let d = dialog {
                Image(systemName: primary.id <= d.lastReadOutgoingId ? "checkmark.circle.fill" : "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(TgTheme.tint)
                    .fixedSize()
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(Palette.textTertiary)
        .fixedSize(horizontal: true, vertical: false)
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
                Color.clear
                    .aspectRatio(media.aspectRatio, contentMode: .fit)
                    .frame(maxHeight: 300)
                    .overlay {
                        TgRemoteImageView(relativePath: media.mediaUrl ?? media.thumbUrl, api: tg.api, contentMode: .fill)
                    }
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
        } else if media.kind == "document" || media.kind == "audio" || media.kind == "voice" {
            let metaLine = [media.formattedFileSize, media.formattedDuration, media.mimeType]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")

            HStack(spacing: 11) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(TgTheme.wash)
                        .frame(width: 42, height: 42)
                    Image(systemName: media.kind == "voice" ? "waveform" : media.kind == "audio" ? "music.note" : "doc.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(TgTheme.tint)
                }
                .fixedSize()

                VStack(alignment: .leading, spacing: 3) {
                    Text(media.fileName ?? (media.kind == "voice" ? "语音消息" : "附件文件"))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !metaLine.isEmpty {
                        Text(metaLine)
                            .font(.system(size: 11.5))
                            .monospacedDigit()
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.fieldFill))
        } else if media.kind == "webpage", let wp = media.webpage {
            Button {
                onOpenURL(TgURLRouter.route(wp.url))
            } label: {
                HStack(spacing: 9) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(TgTheme.tint)
                        .frame(width: 3)
                    VStack(alignment: .leading, spacing: 4) {
                        if let site = wp.siteName, !site.isEmpty {
                            Text(site)
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundStyle(TgTheme.tint)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        if let title = wp.title, !title.isEmpty {
                            Text(title)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(Palette.textPrimary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                        if let desc = wp.description, !desc.isEmpty {
                            Text(desc)
                                .font(.system(size: 12.5))
                                .foregroundStyle(Palette.textSecondary)
                                .lineLimit(3)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.fieldFill))
            }
            .buttonStyle(.plain)
        } else if media.kind == "poll", let poll = media.poll {
            VStack(alignment: .leading, spacing: 7) {
                Text("📊 \(poll.question)")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(Palette.textPrimary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(poll.options) { opt in
                    let pct = poll.totalVoters > 0 ? Int((Double(opt.voters) / Double(poll.totalVoters)) * 100) : 0
                    HStack(alignment: .center, spacing: 8) {
                        Text(opt.text)
                            .font(.system(size: 13))
                            .foregroundStyle(Palette.textPrimary)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("\(pct)%")
                            .font(.system(size: 12, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(1)
                            .fixedSize()
                            .layoutPriority(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.fieldFill))
                }
                Text("\(poll.totalVoters) 人参与投票")
                    .font(.system(size: 11))
                    .monospacedDigit()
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
        let badgeLabel = compact ? (media.formattedDuration ?? "视频") : media.videoBadgeText

        return Button {
            onPlayVideo(msg)
        } label: {
            Color.clear
                .aspectRatio(compact ? 1.0 : media.aspectRatio, contentMode: .fit)
                .frame(maxHeight: compact ? 145 : 260)
                .overlay {
                    if let thumb = media.thumbUrl {
                        TgRemoteImageView(relativePath: thumb, api: tg.api, contentMode: .fill)
                    } else {
                        LinearGradient(
                            colors: [Color(hex: 0x182533), Color(hex: 0x0E1621)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    }
                }
                .clipped()
                .overlay {
                    ZStack {
                        Color.black.opacity(0.22)

                        // Play button
                        ZStack {
                            Circle()
                                .fill(.black.opacity(0.56))
                                .frame(width: compact ? 38 : 52, height: compact ? 38 : 52)
                            Image(systemName: "play.fill")
                                .font(.system(size: compact ? 15 : 21, weight: .bold))
                                .foregroundStyle(.white)
                                .offset(x: 1.5)
                        }

                        // Top-left badge & optional bottom filename + resume bar
                        VStack(spacing: 0) {
                            HStack(spacing: 6) {
                                Text(badgeLabel)
                                    .font(.system(size: compact ? 10 : 11, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(.black.opacity(0.64)))
                                Spacer(minLength: 4)
                                if msg.isContentProtected {
                                    Image(systemName: "lock.open.fill")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.white)
                                        .padding(5)
                                        .background(Circle().fill(.black.opacity(0.55)))
                                        .fixedSize()
                                }
                            }
                            .padding(7)

                            Spacer(minLength: 0)

                            if !compact, media.kind == "document", let fn = media.fileName {
                                Text(fn)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.94))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 9)
                                    .padding(.top, 14)
                                    .padding(.bottom, resumeRatio > 0 ? 7 : 6)
                                    .background(
                                        LinearGradient(
                                            colors: [.clear, .black.opacity(0.72)],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        )
                                    )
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
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .onAppear {
            onVideoAppear?(msg)
        }
    }

    private func albumMosaicView(_ items: [TgMessageSummary]) -> some View {
        let colCount = items.count == 2 || items.count == 4 ? 2 : min(3, items.count)
        let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: colCount)
        let tileHeight: CGFloat = colCount == 2 ? 136 : 104

        return LazyVGrid(columns: columns, spacing: 4) {
            ForEach(items) { item in
                if let media = item.media {
                    if media.isPlayableVideo {
                        videoCardView(msg: item, media: media, compact: true)
                    } else {
                        Button {
                            onPreviewPhoto(item)
                        } label: {
                            Color.clear
                                .frame(height: tileHeight)
                                .overlay {
                                    TgRemoteImageView(
                                        relativePath: media.thumbUrl ?? media.mediaUrl,
                                        api: tg.api,
                                        contentMode: .fill
                                    )
                                }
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
                                    ProgressView()
                                        .controlSize(.mini)
                                        .fixedSize()
                                }
                                Text(btn.text)
                                    .font(.system(size: 13, weight: .semibold))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .minimumScaleFactor(0.85)
                                if btn.kind == "url" || btn.kind == "webview" {
                                    Image(systemName: "arrow.up.right")
                                        .font(.system(size: 10, weight: .bold))
                                        .fixedSize()
                                }
                            }
                            .foregroundStyle(Palette.textPrimary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .padding(.horizontal, 8)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.surface.opacity(0.92)))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Palette.hairlineStrong, lineWidth: 0.6))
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
                                .monospacedDigit()
                                .foregroundStyle(rc.chosen ? TgTheme.tint : Palette.textSecondary)
                        }
                        .lineLimit(1)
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
                        .fixedSize(horizontal: true, vertical: false)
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
