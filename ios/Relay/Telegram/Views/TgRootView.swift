import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

struct TgRootView: View {
    @Environment(TgStore.self) private var tg
    @Binding var showSettings: Bool

    enum SearchScope: String, CaseIterable, Identifiable, Sendable {
        case all = "全部"
        case channels = "频道"
        case groups = "群组"
        case people = "私聊"
        case bots = "机器人"

        var id: String { rawValue }

        func matches(_ dialog: TgDialogSummary) -> Bool {
            switch self {
            case .all: return true
            case .channels: return dialog.isChannel
            case .groups: return dialog.isGroupLike
            case .people: return !dialog.isChannel && !dialog.isGroupLike && !dialog.isBot
            case .bots: return dialog.isBot
            }
        }
    }

    @State private var path = NavigationPath()
    @State private var searchText = ""
    @State private var searchScope: SearchScope = .all
    @State private var globalResults: [TgDialogSummary] = []
    @State private var isSearchingGlobal = false
    @State private var showAccountSheet = false

    private var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearchActive: Bool {
        !trimmedSearchText.isEmpty
    }

    var body: some View {
        @Bindable var bindableTg = tg

        NavigationStack(path: $path) {
            Group {
                if let status = tg.status, status.isReady {
                    dialogsContent
                        .searchable(
                            text: $searchText,
                            placement: .navigationBarDrawer(displayMode: .automatic),
                            prompt: "搜索频道、群组、用户名或消息"
                        )
                } else if tg.status != nil {
                    TgLoginView()
                } else if tg.isLoadingDialogs {
                    VStack(spacing: 14) {
                        ProgressView()
                        Text("正在连接 Relay Telegram 中枢…")
                            .font(.system(size: 14))
                            .foregroundStyle(Palette.textSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    TgLoginView()
                }
            }
            .background(AmbientBackground(tint: TgTheme.glow))
            .navigationTitle(tg.showArchived ? "归档会话" : "Telegram")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if tg.showArchived {
                        Button {
                            Haptics.selection()
                            withAnimation { tg.showArchived = false }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.left")
                                Text("返回")
                            }
                            .lineLimit(1)
                            .fixedSize()
                        }
                    } else {
                        Button {
                            showSettings = true
                            Haptics.tap()
                        } label: {
                            Image(systemName: "gearshape")
                        }
                        .accessibilityLabel("设置")
                    }
                }

                if tg.status?.isReady == true {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button {
                            Haptics.tap()
                            Task { await tg.loadDialogs(refresh: true) }
                        } label: {
                            if tg.isLoadingDialogs {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .disabled(tg.isLoadingDialogs)
                        .accessibilityLabel("刷新会话")

                        Button {
                            showAccountSheet = true
                            Haptics.tap()
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                        }
                        .accessibilityLabel("账号与加速缓存")
                    }
                }
            }
            .navigationDestination(for: TgRoute.self) { route in
                switch route {
                case .forumTopics(let chatId):
                    TgForumTopicsView(chatId: chatId) { topicId, topicTitle in
                        path.append(TgRoute.chat(chatId: chatId, topicId: topicId, topicTitle: topicTitle))
                    }
                    .toolbar(.hidden, for: .tabBar)
                case .chat(let chatId, let topicId, let topicTitle):
                    TgChatView(chatId: chatId, topicId: topicId, topicTitle: topicTitle)
                        .toolbar(.hidden, for: .tabBar)
                }
            }
        }
        .task(id: tg.api?.cacheScopeKey ?? "") {
            await tg.bootstrapIfNeeded()
        }
        .onChange(of: tg.showArchived) { _, _ in
            guard tg.status?.isReady == true else { return }
            Task { await tg.loadDialogs(refresh: false) }
        }
        .task(id: searchText) {
            let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                searchScope = .all
                globalResults = []
                isSearchingGlobal = false
                return
            }
            guard trimmed.count >= 2 else {
                globalResults = []
                isSearchingGlobal = false
                return
            }
            isSearchingGlobal = true
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled else { return }
            let results = await tg.searchGlobalDialogs(query: trimmed)
            guard !Task.isCancelled else { return }
            globalResults = results
            isSearchingGlobal = false
        }
        .sheet(isPresented: $showAccountSheet) {
            TgEngineSheet()
        }
        .fullScreenCover(item: $bindableTg.activeVideo) { target in
            TgVideoPlayerView(target: target)
        }
    }

    // MARK: - Dialog List, Folder Bar & Search

    private var allLocalSearchMatches: [TgDialogSummary] {
        let q = trimmedSearchText.lowercased()
        guard !q.isEmpty else { return [] }
        let pool = tg.showArchived
            ? tg.dialogs.filter(\.isArchived)
            : tg.dialogs.filter { !$0.isArchived }
        return pool.filter { d in
            d.title.lowercased().contains(q)
                || (d.username?.lowercased().contains(q) ?? false)
                || (d.lastMessage?.text.lowercased().contains(q) ?? false)
                || (d.lastMessage?.media?.fileName?.lowercased().contains(q) ?? false)
        }
    }

    private var dialogsContent: some View {
        let archivedCount = tg.dialogs.filter(\.isArchived).count

        return List {
            if isSearchActive {
                searchResultsListContent
            } else {
                browseDialogsListContent(archivedCount: archivedCount)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .safeAreaPadding(.bottom, 24)
        .refreshable {
            await tg.loadDialogs(refresh: true)
        }
    }

    @ViewBuilder
    private func browseDialogsListContent(archivedCount: Int) -> some View {
        let items = tg.filteredDialogs(searchText: "")

        if !tg.showArchived && !tg.folders.isEmpty {
            folderTabsBar
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 10, trailing: 0))
        }

        if !tg.showArchived && tg.selectedFolderId == nil && archivedCount > 0 {
            Button {
                Haptics.selection()
                withAnimation { tg.showArchived = true }
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(Palette.fieldFill)
                            .frame(width: 44, height: 44)
                        Image(systemName: "archivebox.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Palette.textSecondary)
                    }
                    .fixedSize()

                    VStack(alignment: .leading, spacing: 3) {
                        Text("已归档会话")
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(Palette.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text("\(archivedCount) 个折叠的频道或群组")
                            .font(.system(size: 13))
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
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Palette.surface.opacity(0.85))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Palette.hairline, lineWidth: 0.6)
                )
            }
            .buttonStyle(.plain)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 8, trailing: 16))
        }

        if items.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "bubble.left.and.bubble.right")
                    .font(.system(size: 32))
                    .foregroundStyle(Palette.textTertiary)
                Text("该分组暂无会话")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Palette.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 56)
            .padding(.horizontal, 24)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        } else {
            ForEach(items) { dialog in
                Button {
                    openDialog(dialog)
                } label: {
                    TgDialogRowView(dialog: dialog, api: tg.api)
                }
                .buttonStyle(.plain)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                .alignmentGuide(.listRowSeparatorLeading) { _ in 67 }
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    if dialog.unreadCount > 0 {
                        Button {
                            tg.markReadSilently(chatId: dialog.chatId, maxId: dialog.lastMessage?.id ?? 0)
                        } label: {
                            Label("标为已读", systemImage: "checkmark.message.fill")
                        }
                        .tint(TgTheme.tint)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var searchResultsListContent: some View {
        let allLocal = allLocalSearchMatches
        let allLocalIds = Set(allLocal.map(\.chatId))
        let allGlobalExtras = globalResults.filter { !allLocalIds.contains($0.chatId) }

        let localMatches = allLocal.filter { searchScope.matches($0) }
        let globalMatches = allGlobalExtras.filter { searchScope.matches($0) }
        let totalUnfilteredCount = allLocal.count + allGlobalExtras.count

        // Layer 1: Horizontally scrollable scope filter chips (never squeezed into search input row)
        searchScopeBar(allLocal: allLocal, allGlobal: allGlobalExtras)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 10, trailing: 0))

        if localMatches.isEmpty && globalMatches.isEmpty && !isSearchingGlobal {
            VStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(Palette.textTertiary)
                Text(searchScope == .all ? "未找到匹配的会话" : "「\(searchScope.rawValue)」中无匹配会话")
                    .font(.system(size: 15.5, weight: .semibold))
                    .foregroundStyle(Palette.textSecondary)
                Text(
                    trimmedSearchText.count < 2
                        ? "输入 2 个以上字符可同时检索 Telegram 全局公开频道与用户"
                        : "可尝试更换关键词、@用户名，或切换上方分类筛选"
                )
                .font(.system(size: 13))
                .foregroundStyle(Palette.textTertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)

                if searchScope != .all && totalUnfilteredCount > 0 {
                    Button {
                        Haptics.selection()
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            searchScope = .all
                        }
                    } label: {
                        Text("查看全部 \(totalUnfilteredCount) 条匹配")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(TgTheme.tint)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(TgTheme.wash))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 48)
            .padding(.horizontal, 20)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        } else {
            if !localMatches.isEmpty {
                searchSectionHeader(title: "已加入会话", count: localMatches.count)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))

                ForEach(localMatches) { dialog in
                    Button {
                        openDialog(dialog)
                    } label: {
                        TgDialogRowView(dialog: dialog, api: tg.api, showUsernameInSubtitle: true)
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    .alignmentGuide(.listRowSeparatorLeading) { _ in 67 }
                }
            }

            if isSearchingGlobal || !globalMatches.isEmpty || trimmedSearchText.count == 1 {
                searchSectionHeader(
                    title: "Telegram 全局搜索",
                    count: globalMatches.isEmpty ? nil : globalMatches.count,
                    isLoading: isSearchingGlobal
                )
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: localMatches.isEmpty ? 4 : 16, leading: 16, bottom: 4, trailing: 16))

                if isSearchingGlobal && globalMatches.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                            .fixedSize()
                        Text("正在检索公开频道、群组与用户…")
                            .font(.system(size: 13.5))
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Palette.surface.opacity(0.75))
                    )
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 12, trailing: 16))
                } else if trimmedSearchText.count == 1 && globalMatches.isEmpty {
                    Text("继续输入 1 个字符即可检索 Telegram 全局公开频道与用户")
                        .font(.system(size: 13))
                        .foregroundStyle(Palette.textTertiary)
                        .padding(.vertical, 6)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 12, trailing: 16))
                } else {
                    ForEach(globalMatches) { dialog in
                        Button {
                            openDialog(dialog)
                        } label: {
                            TgDialogRowView(
                                dialog: dialog,
                                api: tg.api,
                                showUsernameInSubtitle: true,
                                showTypeBadge: true
                            )
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 67 }
                    }
                }
            }
        }
    }

    private func searchScopeBar(allLocal: [TgDialogSummary], allGlobal: [TgDialogSummary]) -> some View {
        let combined = allLocal + allGlobal
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(SearchScope.allCases) { scope in
                    let active = searchScope == scope
                    let count = scope == .all ? combined.count : combined.filter { scope.matches($0) }.count
                    Button {
                        Haptics.selection()
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                            searchScope = scope
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(scope.rawValue)
                                .font(.system(size: 13, weight: active ? .semibold : .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            if count > 0 {
                                Text("\(count)")
                                    .font(.system(size: 11, weight: .bold))
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .fixedSize()
                                    .foregroundStyle(active ? .white : TgTheme.tint)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(
                                        Capsule()
                                            .fill(active ? TgTheme.tint : TgTheme.wash)
                                    )
                            }
                        }
                        .foregroundStyle(active ? TgTheme.tint : Palette.textSecondary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 7)
                        .background(
                            Capsule(style: .continuous)
                                .fill(active ? TgTheme.wash : Palette.fieldFill)
                        )
                        .overlay(
                            Capsule(style: .continuous)
                                .stroke(active ? TgTheme.tint.opacity(0.35) : Palette.hairline, lineWidth: 0.7)
                        )
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func searchSectionHeader(title: String, count: Int?, isLoading: Bool = false) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            if let count {
                Text("\(count)")
                    .font(.system(size: 11, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Palette.textTertiary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Palette.fieldFill))
                    .fixedSize()
            }

            Spacer(minLength: 8)

            if isLoading {
                ProgressView()
                    .controlSize(.mini)
                    .fixedSize()
            }
        }
        .padding(.vertical, 2)
    }

    private var folderTabsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                folderChip(id: nil, title: "全部", unread: tg.dialogs.filter { !$0.isArchived && !$0.isMuted && $0.unreadCount > 0 }.count)
                ForEach(tg.folders) { folder in
                    let label = [folder.emoticon ?? "", folder.title]
                        .joined(separator: " ")
                        .trimmingCharacters(in: .whitespaces)
                    folderChip(id: folder.id, title: label, unread: folder.unreadCount)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func folderChip(id: Int?, title: String, unread: Int) -> some View {
        let active = tg.selectedFolderId == id
        return Button {
            Haptics.selection()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                tg.selectedFolderId = id
            }
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 13.5, weight: active ? .semibold : .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if unread > 0 {
                    Text("\(unread)")
                        .font(.system(size: 11, weight: .bold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundStyle(active ? .white : TgTheme.tint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule()
                                .fill(active ? TgTheme.tint : TgTheme.wash)
                        )
                }
            }
            .foregroundStyle(active ? TgTheme.tint : Palette.textSecondary)
            .padding(.horizontal, 13)
            .padding(.vertical, 7)
            .background(
                Capsule(style: .continuous)
                    .fill(active ? TgTheme.wash : Palette.fieldFill)
            )
            .overlay(
                Capsule(style: .continuous)
                    .stroke(active ? TgTheme.tint.opacity(0.35) : Palette.hairline, lineWidth: 0.7)
            )
            .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(.plain)
    }

    private func openDialog(_ dialog: TgDialogSummary) {
        Haptics.tap()
        if dialog.isForum {
            path.append(TgRoute.forumTopics(chatId: dialog.chatId))
        } else {
            path.append(TgRoute.chat(chatId: dialog.chatId, topicId: nil, topicTitle: nil))
        }
    }
}

// MARK: - Single Dialog Row (1:1 Original Telegram Layout)

struct TgDialogRowView: View {
    let dialog: TgDialogSummary
    let api: RelayAPI?
    var showUsernameInSubtitle: Bool = false
    var showTypeBadge: Bool = false

    private var peerTypeTag: String {
        if dialog.isChannel { return "频道" }
        if dialog.isForum { return "话题群" }
        if dialog.isGroupLike { return "群组" }
        if dialog.isBot { return "机器人" }
        return "用户"
    }

    private var secondaryMetaLine: String {
        var parts: [String] = []
        if showUsernameInSubtitle, let u = dialog.username, !u.isEmpty {
            parts.append("@\(u)")
        }
        let sub = dialog.peerSubtitle
        if !sub.isEmpty && !parts.contains(sub) {
            parts.append(sub)
        }
        return parts.isEmpty ? "Telegram" : parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(alignment: .center, spacing: 13) {
            TgPeerAvatarView(
                peerId: dialog.chatId,
                title: dialog.title,
                avatarPath: dialog.avatarUrl,
                isSelf: dialog.isSelf,
                size: 54,
                api: api
            )
            .fixedSize()

            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .center, spacing: 6) {
                    if dialog.isChannel {
                        Image(systemName: "megaphone.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.textTertiary)
                            .fixedSize()
                    } else if dialog.isGroupLike {
                        Image(systemName: dialog.isForum ? "bubble.left.and.text.bubble.right.fill" : "person.2.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.textTertiary)
                            .fixedSize()
                    } else if dialog.isBot {
                        Image(systemName: "cpu")
                            .font(.system(size: 11))
                            .foregroundStyle(TgTheme.tint)
                            .fixedSize()
                    }

                    Text(dialog.title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if dialog.isVerified {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(TgTheme.tint)
                            .fixedSize()
                    }

                    if dialog.isMuted {
                        Image(systemName: "speaker.slash.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.textTertiary)
                            .fixedSize()
                    }

                    Spacer(minLength: 8)

                    if let last = dialog.lastMessage {
                        HStack(spacing: 3) {
                            if last.isOutgoing {
                                Image(systemName: last.id <= dialog.lastReadOutgoingId ? "checkmark.circle.fill" : "checkmark")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(TgTheme.tint)
                                    .fixedSize()
                            }
                            Text(TgFormatters.formatDialogTime(last.sentDate))
                                .font(.system(size: 12.5))
                                .monospacedDigit()
                                .foregroundStyle(dialog.unreadCount > 0 && !dialog.isMuted ? TgTheme.tint : Palette.textTertiary)
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                    } else if showTypeBadge {
                        Text(peerTypeTag)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(TgTheme.tint)
                            .lineLimit(1)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(Capsule().fill(TgTheme.wash))
                            .fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(1)
                    }
                }

                HStack(alignment: .top, spacing: 10) {
                    if let draft = dialog.draftText, !draft.isEmpty {
                        draftPreviewText(draft)
                            .font(.system(size: 14))
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else if let last = dialog.lastMessage {
                        messagePreviewText(last)
                            .font(.system(size: 14))
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text(secondaryMetaLine)
                            .font(.system(size: 13.5))
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if dialog.unreadMentionsCount > 0 || dialog.unreadCount > 0 || dialog.isPinned {
                        HStack(spacing: 6) {
                            if dialog.unreadMentionsCount > 0 {
                                Text("@")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 21, height: 21)
                                    .background(Circle().fill(TgTheme.tint))
                                    .fixedSize()
                            }

                            if dialog.unreadCount > 0 {
                                Text(dialog.unreadCount > 999 ? "999+" : "\(dialog.unreadCount)")
                                    .font(.system(size: 12, weight: .bold))
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .foregroundStyle(.white)
                                    .frame(minWidth: 16)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(
                                        Capsule()
                                            .fill(dialog.isMuted ? Palette.textTertiary.opacity(0.65) : TgTheme.tint)
                                    )
                                    .fixedSize()
                            } else if dialog.isPinned {
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Palette.textTertiary)
                                    .rotationEffect(.degrees(45))
                                    .fixedSize()
                            }
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    private func draftPreviewText(_ draft: String) -> Text {
        let prefix: Text = Text("草稿: ")
            .foregroundStyle(Palette.danger)
            .fontWeight(.medium)
        let body: Text = Text(draft)
            .foregroundStyle(Palette.textSecondary)
        return Text("\(prefix)\(body)")
    }

    private func messagePreviewText(_ last: TgMessageSummary) -> Text {
        let senderPrefix: String
        if dialog.isGroupLike && !last.isService {
            senderPrefix = last.isOutgoing ? "你: " : "\(last.senderName): "
        } else if last.isOutgoing && !dialog.isChannel && !dialog.isSelf {
            senderPrefix = "你: "
        } else {
            senderPrefix = ""
        }

        let mediaHighlight = last.media?.isPlayableVideo == true
        let bodyText: Text = Text(last.previewLine)
            .foregroundStyle(mediaHighlight ? TgTheme.tint : Palette.textSecondary)
        if !senderPrefix.isEmpty {
            let prefixText: Text = Text(senderPrefix)
                .foregroundStyle(Palette.textPrimary.opacity(0.88))
                .fontWeight(.medium)
            return Text("\(prefixText)\(bodyText)")
        } else {
            return bodyText
        }
    }
}

// MARK: - Dual Login View (QR Code + Phone OTP + 2FA + Optional Custom API Keys)

struct TgLoginView: View {
    @Environment(TgStore.self) private var tg

    enum LoginTab: String, CaseIterable {
        case qr = "扫码登录"
        case phone = "手机号验证码"
    }

    @State private var mode: LoginTab = .phone
    @State private var phone = ""
    @State private var code = ""
    @State private var password = ""
    @State private var customApiId = ""
    @State private var customApiHash = ""
    @State private var showApiDisclosure = false

    private let qrContext = CIContext()

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                VStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(TgTheme.wash)
                            .frame(width: 72, height: 72)
                        Image(systemName: "paperplane.fill")
                            .font(.system(size: 32, weight: .semibold))
                            .foregroundStyle(TgTheme.tint)
                    }
                    Text("连接 Telegram 云端中枢")
                        .font(RelayFont.display(23, weight: .bold))
                        .foregroundStyle(Palette.textPrimary)
                        .multilineTextAlignment(.center)
                    Text("Session 加密托管在你的 Relay 服务器，享受 24 小时免同步秒开 + 8 路并发 2GB+ 原画视频加速。")
                        .font(.system(size: 13.5))
                        .foregroundStyle(Palette.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 12)
                }
                .padding(.top, 16)

                if tg.status?.state == "password_required" {
                    passwordCard
                } else {
                    Picker("登录方式", selection: $mode) {
                        ForEach(LoginTab.allCases, id: \.self) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)

                    if mode == .phone {
                        phoneCard
                    } else {
                        qrCard
                    }
                }

                apiCredentialsCard

                if let err = tg.status?.lastError ?? tg.errorMessage, !err.isEmpty {
                    Text(err)
                        .font(.system(size: 13))
                        .foregroundStyle(Palette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .cardSurface(radius: 14)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 32)
        }
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: tg.status?.state) { _, newState in
            if newState == "ready" || newState == "unconfigured" {
                clearSensitiveInputs()
            }
        }
        .onDisappear {
            clearSensitiveInputs()
        }
    }

    private func clearSensitiveInputs() {
        code = ""
        password = ""
        customApiHash = ""
    }

    private var phoneCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            if tg.status?.state == "code_sent" {
                HStack(alignment: .top, spacing: 10) {
                    Label("验证码已发往你的 Telegram 客户端 (\(tg.status?.phoneHint ?? phone))", systemImage: "checkmark.bubble.fill")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(TgTheme.tint)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("重填号码") {
                        code = ""
                        password = ""
                        Task { await tg.logout() }
                    }
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Palette.fieldFill))
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                }

                TextField("输入 5 位 Telegram 验证码", text: $code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .padding(13)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Palette.fieldFill))

                Button {
                    let submittedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
                    code = ""
                    Task { await tg.submitPhoneCode(code: submittedCode) }
                } label: {
                    HStack(spacing: 8) {
                        if tg.isAuthenticating { ProgressView().tint(.white) }
                        Text("验证并登录")
                            .font(.system(size: 16, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(RoundedRectangle(cornerRadius: 14).fill(TgTheme.tint))
                }
                .disabled(code.trimmingCharacters(in: .whitespaces).count < 4 || tg.isAuthenticating)
            } else {
                Text("带国际区号手机号")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Palette.textSecondary)

                TextField("+86 138... 或 +1 ...", text: $phone)
                    .keyboardType(.phonePad)
                    .padding(13)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Palette.fieldFill))

                Button {
                    Task { await tg.sendPhoneCode(phone: phone) }
                } label: {
                    HStack(spacing: 8) {
                        if tg.isAuthenticating { ProgressView().tint(.white) }
                        Text("发送登录验证码到 TG 应用")
                            .font(.system(size: 16, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(RoundedRectangle(cornerRadius: 14).fill(TgTheme.tint))
                }
                .disabled(phone.trimmingCharacters(in: .whitespaces).count < 5 || tg.isAuthenticating)
            }
        }
        .padding(18)
        .cardSurface(radius: 20)
    }

    private var qrCard: some View {
        VStack(spacing: 14) {
            if let qrUrl = tg.status?.qrUrl, let qrImage = generateQRCode(from: qrUrl) {
                Image(uiImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 200, height: 200)
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 18).fill(.white))

                Text(tg.status?.state == "qr_scanned" ? "已扫码，请在客户端点确认…" : "用电脑/另一台手机 TG「设置 → 设备 → 扫码」")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(Palette.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                if let deepURL = TgURLRouter.validatedQRLoginURL(from: qrUrl) {
                    Button {
                        let store = tg
                        if UIApplication.shared.canOpenURL(deepURL) {
                            Task { @MainActor in
                                let opened = await UIApplication.shared.open(deepURL)
                                if !opened {
                                    store.onBanner("无法唤起本机 Telegram，请改用其他设备的 Telegram 扫码登录", true)
                                }
                            }
                        } else {
                            store.onBanner("本机未安装 Telegram 客户端，请改用电脑或另一台设备的 Telegram 扫码登录", true)
                        }
                    } label: {
                        Label("直接唤起本机 Telegram 确认登录", systemImage: "arrow.up.forward.app.fill")
                            .font(.system(size: 14.5, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.88)
                            .foregroundStyle(TgTheme.tint)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 11)
                            .frame(maxWidth: .infinity)
                            .background(RoundedRectangle(cornerRadius: 12).fill(TgTheme.wash))
                    }
                }
            } else {
                Button {
                    Task { await tg.startQrLogin() }
                } label: {
                    HStack(spacing: 8) {
                        if tg.isAuthenticating { ProgressView().tint(.white) }
                        Label("生成登录二维码", systemImage: "qrcode")
                            .font(.system(size: 16, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(RoundedRectangle(cornerRadius: 14).fill(TgTheme.tint))
                }
                .disabled(tg.isAuthenticating)
            }
        }
        .padding(18)
        .cardSurface(radius: 20)
    }

    private var passwordCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("需要两步验证密码 (2FA)", systemImage: "lock.shield.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Palette.textPrimary)

            if let hint = tg.status?.passwordHint, !hint.isEmpty {
                Text("密码提示：\(hint)")
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            SecureField("输入 Telegram 两步验证云密码", text: $password)
                .padding(13)
                .background(RoundedRectangle(cornerRadius: 12).fill(Palette.fieldFill))

            Button {
                let submittedPassword = password
                password = ""
                Task { await tg.submitPassword(password: submittedPassword) }
            } label: {
                HStack(spacing: 8) {
                    if tg.isAuthenticating { ProgressView().tint(.white) }
                    Text("确认解锁")
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(RoundedRectangle(cornerRadius: 14).fill(TgTheme.tint))
            }
            .disabled(password.isEmpty || tg.isAuthenticating)
        }
        .padding(18)
        .cardSurface(radius: 20)
    }

    private var apiCredentialsCard: some View {
        DisclosureGroup("高级：自定义 my.telegram.org API 凭证（可选）", isExpanded: $showApiDisclosure) {
            VStack(alignment: .leading, spacing: 10) {
                Text("留空默认使用官方开源桌面版内置凭证；如你在 my.telegram.org 申请了个人专属 api_id / api_hash，填入后将仅加密保存在 Relay 服务端本地。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)

                TextField("api_id（数字）", text: $customApiId)
                    .keyboardType(.numberPad)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Palette.fieldFill))

                SecureField("api_hash（32位十六进制）", text: $customApiHash)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Palette.fieldFill))

                Button("保存 API 凭证") {
                    let parsedApiId = Int(customApiId.trimmingCharacters(in: .whitespacesAndNewlines))
                    let submittedHash = customApiHash.trimmingCharacters(in: .whitespacesAndNewlines)
                    customApiHash = ""
                    Task {
                        await tg.saveCustomCredentials(
                            apiId: parsedApiId,
                            apiHash: submittedHash.isEmpty ? nil : submittedHash
                        )
                    }
                }
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(TgTheme.tint)
                .padding(.top, 2)
            }
        }
        .font(.system(size: 13.5, weight: .medium))
        .foregroundStyle(Palette.textSecondary)
        .padding(16)
        .cardSurface(radius: 18)
    }

    private func generateQRCode(from string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgimg = qrContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgimg)
    }
}

// MARK: - Relay Stream Engine & Account Management Sheet

struct TgEngineSheet: View {
    @Environment(TgStore.self) private var tg
    @Environment(\.dismiss) private var dismiss
    @State private var confirmLogout = false

    var body: some View {
        NavigationStack {
            List {
                if let user = tg.status?.user {
                    let metaLine = [
                        user.username.flatMap { $0.isEmpty ? nil : "@\($0)" },
                        user.phone.flatMap { $0.isEmpty ? nil : "+\($0)" },
                    ].compactMap { $0 }.joined(separator: " · ")

                    Section("当前账号") {
                        HStack(spacing: 13) {
                            TgPeerAvatarView(
                                peerId: user.id,
                                title: user.displayName,
                                avatarPath: user.avatarUrl,
                                size: 52,
                                api: tg.api
                            )
                            .fixedSize()

                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(user.displayName)
                                        .font(.system(size: 17, weight: .semibold))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    if user.isPremium {
                                        Text("PREMIUM")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Capsule().fill(TgTheme.tint))
                                            .fixedSize()
                                    }
                                    Spacer(minLength: 0)
                                }
                                if !metaLine.isEmpty {
                                    Text(metaLine)
                                        .font(.system(size: 13))
                                        .foregroundStyle(Palette.textSecondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.vertical, 4)
                    }
                }

                if let st = tg.status {
                    Section("Relay 视频并发加速引擎") {
                        engineStatRow(title: "并发下载通道", value: "\(st.downloadPoolSize) 路常驻连接")
                        engineStatRow(title: "当前活跃推流", value: "\(st.activeStreams) 路")
                        engineStatRow(title: "零转码重封装", value: st.ffmpegAvailable ? "FFmpeg 已就绪" : "未检测到 FFmpeg")
                        engineStatRow(
                            title: "稀疏缓存占用 (LRU)",
                            value: "\(TgFormatters.formatBytes(st.cacheBytesUsed)) / \(TgFormatters.formatBytes(st.cacheQuotaBytes))"
                        )

                        Button {
                            Task { await tg.clearServerCache() }
                        } label: {
                            Label("立即清空已缓存视频与缩略图", systemImage: "trash")
                        }
                    }
                }

                Section {
                    Button(role: .destructive) {
                        confirmLogout = true
                    } label: {
                        Label("退出 Telegram 登录", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                }
            }
            .navigationTitle("Telegram 与加速状态")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                await tg.loadStatus()
            }
            .confirmationDialog("确定退出 Relay 服务端上的 Telegram 会话？", isPresented: $confirmLogout, titleVisibility: .visible) {
                Button("退出登录", role: .destructive) {
                    Task {
                        await tg.logout()
                        dismiss()
                    }
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private func engineStatRow(title: String, value: String) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title)
                .font(.system(size: 15))
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(value)
                .font(.system(size: 14))
                .monospacedDigit()
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
        }
    }
}
