import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

struct TgRootView: View {
    @Environment(TgStore.self) private var tg
    @Binding var showSettings: Bool

    @State private var path = NavigationPath()
    @State private var searchText = ""
    @State private var globalResults: [TgDialogSummary] = []
    @State private var showAccountSheet = false

    var body: some View {
        @Bindable var bindableTg = tg

        NavigationStack(path: $path) {
            Group {
                if let status = tg.status, status.isReady {
                    dialogsContent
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
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .automatic),
                prompt: "搜索频道、群组、消息"
            )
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
                    ToolbarItem(placement: .topBarTrailing) {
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
                    }

                    ToolbarItem(placement: .topBarTrailing) {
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
        .task(id: searchText) {
            let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2 else {
                globalResults = []
                return
            }
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled else { return }
            let results = await tg.searchGlobalDialogs(query: trimmed)
            guard !Task.isCancelled else { return }
            globalResults = results
        }
        .sheet(isPresented: $showAccountSheet) {
            TgEngineSheet()
        }
        .fullScreenCover(item: $bindableTg.activeVideo) { target in
            TgVideoPlayerView(target: target)
        }
    }

    // MARK: - Dialog List & Folder Bar

    private var dialogsContent: some View {
        let items = tg.filteredDialogs(searchText: searchText)
        let archivedCount = tg.dialogs.filter(\.isArchived).count

        return List {
            if !tg.showArchived && !tg.folders.isEmpty && searchText.isEmpty {
                folderTabsBar
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 8, trailing: 0))
            }

            if !tg.showArchived && tg.selectedFolderId == nil && archivedCount > 0 && searchText.isEmpty {
                Button {
                    Haptics.selection()
                    withAnimation { tg.showArchived = true }
                } label: {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(Palette.fieldFill)
                                .frame(width: 46, height: 46)
                            Image(systemName: "archivebox.fill")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(Palette.textSecondary)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("已归档会话")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(Palette.textPrimary)
                            Text("\(archivedCount) 个折叠的频道或群组")
                                .font(.system(size: 13))
                                .foregroundStyle(Palette.textSecondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Palette.textTertiary)
                    }
                    .padding(.vertical, 4)
                }
                .listRowBackground(Color.clear)
            }

            if items.isEmpty && globalResults.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.system(size: 32))
                        .foregroundStyle(Palette.textTertiary)
                    Text(searchText.isEmpty ? "该分组暂无会话" : "未找到匹配的会话")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Palette.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 48)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else {
                ForEach(items) { dialog in
                    Button {
                        openDialog(dialog)
                    } label: {
                        TgDialogRowView(dialog: dialog, api: tg.api)
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 7, leading: 16, bottom: 7, trailing: 16))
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

                let localIds = Set(items.map(\.chatId))
                let extras = globalResults.filter { !localIds.contains($0.chatId) }
                if !extras.isEmpty {
                    Section("全局搜索结果") {
                        ForEach(extras) { dialog in
                            Button {
                                openDialog(dialog)
                            } label: {
                                TgDialogRowView(dialog: dialog, api: tg.api)
                            }
                            .listRowBackground(Color.clear)
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .refreshable {
            await tg.loadDialogs(refresh: true)
        }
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
                if unread > 0 {
                    Text("\(unread)")
                        .font(.system(size: 11, weight: .bold))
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

    var body: some View {
        HStack(spacing: 13) {
            TgPeerAvatarView(
                peerId: dialog.chatId,
                title: dialog.title,
                avatarPath: dialog.avatarUrl,
                isSelf: dialog.isSelf,
                size: 54,
                api: api
            )

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    if dialog.isChannel {
                        Image(systemName: "megaphone.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.textTertiary)
                    } else if dialog.isGroupLike {
                        Image(systemName: dialog.isForum ? "bubble.left.and.text.bubble.right.fill" : "person.2.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.textTertiary)
                    } else if dialog.isBot {
                        Image(systemName: "cpu")
                            .font(.system(size: 11))
                            .foregroundStyle(TgTheme.tint)
                    }

                    Text(dialog.title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)

                    if dialog.isVerified {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(TgTheme.tint)
                    }

                    if dialog.isMuted {
                        Image(systemName: "speaker.slash.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.textTertiary)
                    }

                    Spacer(minLength: 4)

                    if let last = dialog.lastMessage {
                        HStack(spacing: 3) {
                            if last.isOutgoing {
                                Image(systemName: last.id <= dialog.lastReadOutgoingId ? "checkmark.circle.fill" : "checkmark")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(TgTheme.tint)
                            }
                            Text(TgFormatters.formatDialogTime(last.sentDate))
                                .font(.system(size: 12.5))
                                .foregroundStyle(dialog.unreadCount > 0 && !dialog.isMuted ? TgTheme.tint : Palette.textTertiary)
                        }
                    }
                }

                HStack(alignment: .top, spacing: 8) {
                    if let draft = dialog.draftText, !draft.isEmpty {
                        (Text("草稿: ").foregroundStyle(Palette.danger).fontWeight(.medium)
                         + Text(draft).foregroundStyle(Palette.textSecondary))
                            .font(.system(size: 14))
                            .lineLimit(2)
                    } else if let last = dialog.lastMessage {
                        messagePreviewText(last)
                            .font(.system(size: 14))
                            .lineLimit(2)
                    } else {
                        Text(dialog.peerSubtitle)
                            .font(.system(size: 14))
                            .foregroundStyle(Palette.textTertiary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    HStack(spacing: 5) {
                        if dialog.unreadMentionsCount > 0 {
                            Text("@")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 21, height: 21)
                                .background(Circle().fill(TgTheme.tint))
                        }

                        if dialog.unreadCount > 0 {
                            Text(dialog.unreadCount > 999 ? "999+" : "\(dialog.unreadCount)")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(
                                    Capsule()
                                        .fill(dialog.isMuted ? Palette.textTertiary.opacity(0.65) : TgTheme.tint)
                                )
                        } else if dialog.isPinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(Palette.textTertiary)
                                .rotationEffect(.degrees(45))
                        }
                    }
                }
            }
        }
        .contentShape(Rectangle())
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
        if !senderPrefix.isEmpty {
            return Text(senderPrefix)
                .foregroundStyle(Palette.textPrimary.opacity(0.88))
                .fontWeight(.medium)
            + Text(last.previewLine)
                .foregroundStyle(mediaHighlight ? TgTheme.tint : Palette.textSecondary)
        } else {
            return Text(last.previewLine)
                .foregroundStyle(mediaHighlight ? TgTheme.tint : Palette.textSecondary)
        }
    }
}

// MARK: - Dual Login View (QR Code + Phone OTP + 2FA + Optional Custom API Keys)

struct TgLoginView: View {
    @Environment(TgStore.self) private var tg
    @Environment(\.openURL) private var openURL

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
                    Text("Session 加密托管在你的 Relay 服务器，享受 24 小时免同步秒开 + 8 路并发 2GB+ 原画视频加速。")
                        .font(.system(size: 13.5))
                        .foregroundStyle(Palette.textSecondary)
                        .multilineTextAlignment(.center)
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
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .cardSurface(radius: 14)
                }
            }
            .padding(20)
        }
    }

    private var phoneCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            if tg.status?.state == "code_sent" {
                HStack {
                    Label("验证码已发往你的 Telegram 客户端 (\(tg.status?.phoneHint ?? phone))", systemImage: "checkmark.bubble.fill")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(TgTheme.tint)
                    Spacer()
                    Button("重填号码") {
                        Task { await tg.logout() }
                    }
                    .font(.system(size: 12.5))
                }

                TextField("输入 5 位 Telegram 验证码", text: $code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .padding(13)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Palette.fieldFill))

                Button {
                    Task { await tg.submitPhoneCode(code: code) }
                } label: {
                    HStack {
                        if tg.isAuthenticating { ProgressView().tint(.white) }
                        Text("验证并登录")
                            .font(.system(size: 16, weight: .semibold))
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
                    HStack {
                        if tg.isAuthenticating { ProgressView().tint(.white) }
                        Text("发送登录验证码到 TG 应用")
                            .font(.system(size: 16, weight: .semibold))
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

                if let deepURL = URL(string: qrUrl) {
                    Button {
                        openURL(deepURL)
                    } label: {
                        Label("直接唤起本机 Telegram 确认登录", systemImage: "arrow.up.forward.app.fill")
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(TgTheme.tint)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity)
                            .background(RoundedRectangle(cornerRadius: 12).fill(TgTheme.wash))
                    }
                }
            } else {
                Button {
                    Task { await tg.startQrLogin() }
                } label: {
                    HStack {
                        if tg.isAuthenticating { ProgressView().tint(.white) }
                        Label("生成登录二维码", systemImage: "qrcode")
                            .font(.system(size: 16, weight: .semibold))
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
            }

            SecureField("输入 Telegram 两步验证云密码", text: $password)
                .padding(13)
                .background(RoundedRectangle(cornerRadius: 12).fill(Palette.fieldFill))

            Button {
                Task { await tg.submitPassword(password: password) }
            } label: {
                HStack {
                    if tg.isAuthenticating { ProgressView().tint(.white) }
                    Text("确认解锁")
                        .font(.system(size: 16, weight: .semibold))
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
                    .padding(.top, 6)

                TextField("api_id（数字）", text: $customApiId)
                    .keyboardType(.numberPad)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Palette.fieldFill))

                SecureField("api_hash（32位十六进制）", text: $customApiHash)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Palette.fieldFill))

                Button("保存 API 凭证") {
                    Task {
                        await tg.saveCustomCredentials(
                            apiId: Int(customApiId.trimmingCharacters(in: .whitespaces)),
                            apiHash: customApiHash.trimmingCharacters(in: .whitespaces)
                        )
                    }
                }
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(TgTheme.tint)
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
                    Section("当前账号") {
                        HStack(spacing: 13) {
                            TgPeerAvatarView(
                                peerId: user.id,
                                title: user.displayName,
                                avatarPath: user.avatarUrl,
                                size: 52,
                                api: tg.api
                            )
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(user.displayName)
                                        .font(.system(size: 17, weight: .semibold))
                                    if user.isPremium {
                                        Text("PREMIUM")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Capsule().fill(TgTheme.tint))
                                    }
                                }
                                Text([user.username.map { "@\($0)" }, user.phone.map { "+\($0)" }].compactMap { $0 }.joined(separator: " · "))
                                    .font(.system(size: 13))
                                    .foregroundStyle(Palette.textSecondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                if let st = tg.status {
                    Section("Relay 视频并发加速引擎") {
                        LabeledContent("每 DC 并发下载通道", value: "\(st.downloadPoolSize) 路常驻连接")
                        LabeledContent("当前活跃推流", value: "\(st.activeStreams) 路")
                        LabeledContent("MKV/非标零转码重封装", value: st.ffmpegAvailable ? "FFmpeg 已就绪" : "未检测到 FFmpeg")
                        LabeledContent(
                            "稀疏缓存占用 (LRU 自动淘汰)",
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
}
