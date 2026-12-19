import SwiftUI
import UIKit
import UserNotifications

struct SettingsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(SettingsKey.appearance) private var appearance: AppearanceMode = .system
    @AppStorage(SettingsKey.haptics) private var hapticsEnabled = true
    @AppStorage(SettingsKey.errorNotifications) private var errorNotificationsEnabled = true
    @State private var notificationAuthStatus: UNAuthorizationStatus = .notDetermined
    @State private var barkDraft = ""
    @State private var savingBark = false
    @State private var localUrlDraft = ""
    @State private var localTokenDraft = ""
    @State private var revealLocalToken = false
    @State private var refreshingLocalNode = false
    @State private var confirmRemoveLocal = false
    @State private var confirmSignOut = false
    @State private var showConnectServer = false
    @State private var showQuota = false
    @State private var cacheStats: RelayCacheStats? = nil
    @State private var clearingCache = false
    @State private var confirmClearCache = false

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if store.isPaired {
                        HStack(spacing: 14) {
                            RelayMark(size: 40)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(store.serverHost)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(Palette.textPrimary)
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(primaryStatusColor)
                                        .frame(width: 6, height: 6)
                                    Text(primaryStatusText)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(store.socketState == .authFailed ? Palette.danger : Palette.textSecondary)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                        LabeledContent("Agents", value: "\(store.primaryAgents.count)")
                        LabeledContent("会话", value: "\(store.primarySessions.count)")

                        let authFailed = store.socketState == .authFailed
                        Button {
                            Haptics.tap()
                            showConnectServer = true
                        } label: {
                            HStack(spacing: 10) {
                                Label(
                                    "更新令牌 / 切换服务端",
                                    systemImage: authFailed ? "exclamationmark.triangle.fill" : "key.horizontal"
                                )
                                .foregroundStyle(authFailed ? Palette.danger : Palette.textPrimary)
                                .fontWeight(authFailed ? .semibold : .regular)
                                Spacer()
                                if authFailed {
                                    Text("鉴权失效")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(Palette.danger)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Capsule().fill(Palette.danger.opacity(0.14)))
                                }
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(authFailed ? Palette.danger : Palette.textTertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(authFailed ? Palette.danger.opacity(0.10) : nil)

                        Button {
                            Haptics.tap()
                            showQuota = true
                        } label: {
                            HStack(spacing: 12) {
                                Label("限额与积分用量", systemImage: "gauge.with.dots.needle.bottom.50percent")
                                    .foregroundStyle(Palette.textPrimary)
                                Spacer()
                                if let usage = store.quotas?.codebuddy, usage.available {
                                    Text("今日 \(RelayFormat.credits(usage.todayCredits))")
                                        .font(.system(size: 13))
                                        .monospacedDigit()
                                        .foregroundStyle(Palette.textSecondary)
                                }
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Palette.textTertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else {
                        HStack(spacing: 14) {
                            RelayMark(size: 40)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("未连接主服务端")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(Palette.textPrimary)
                                Text("本地游戏与搜索模块可直接离线使用")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(Palette.textSecondary)
                            }
                        }
                        .padding(.vertical, 4)

                        Button {
                            Haptics.tap()
                            showConnectServer = true
                        } label: {
                            Label("连接主服务端", systemImage: "link.badge.plus")
                        }
                    }
                } header: {
                    Text("主服务端连接")
                }

                Section {
                    if store.isLocalNodeConfigured {
                        HStack(spacing: 12) {
                            Image(systemName: "desktopcomputer")
                                .font(.system(size: 20, weight: .medium))
                                .foregroundStyle(store.localSocketState == .connected ? Palette.success : Palette.textSecondary)
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(store.localServerHost)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(Palette.textPrimary)
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(localNodeStatusColor)
                                        .frame(width: 6, height: 6)
                                    Text(localNodeStatusText)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(store.localSocketState == .authFailed ? Palette.danger : Palette.textSecondary)
                                }
                            }
                            Spacer()
                            if !store.localAgents.isEmpty {
                                Text("\(store.localAgents.count) Agent")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(Palette.textTertiary)
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    TextField("http://192.168.x.x:18661", text: $localUrlDraft)
                        .font(RelayFont.mono(14))
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    HStack {
                        Group {
                            if revealLocalToken {
                                TextField("访问令牌（若服务端开启鉴权则必填）", text: $localTokenDraft)
                            } else {
                                SecureField("访问令牌（若服务端开启鉴权则必填）", text: $localTokenDraft)
                            }
                        }
                        .font(RelayFont.mono(14))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                        Button {
                            revealLocalToken.toggle()
                            Haptics.selection()
                        } label: {
                            Image(systemName: revealLocalToken ? "eye.slash" : "eye")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(Palette.textTertiary)
                        }
                        .buttonStyle(.plain)
                    }

                    if let localErr = store.localNodeError, !localErr.isEmpty {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.circle.fill")
                            Text(localErr)
                        }
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Palette.danger)
                    }

                    Button {
                        connectLocal()
                    } label: {
                        HStack(spacing: 8) {
                            if store.isConnectingLocalNode {
                                ProgressView().controlSize(.small)
                                Text("正在连接电脑节点…")
                            } else {
                                Label("保存并连接", systemImage: "laptopcomputer.and.iphone")
                            }
                        }
                    }
                    .disabled(store.isConnectingLocalNode || localUrlDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if store.isLocalNodeConfigured {
                        Button {
                            guard !refreshingLocalNode && !store.isConnectingLocalNode else { return }
                            Haptics.tap()
                            refreshingLocalNode = true
                            Task {
                                await store.refreshLocalNode(silent: false)
                                refreshingLocalNode = false
                            }
                        } label: {
                            HStack(spacing: 8) {
                                if refreshingLocalNode {
                                    ProgressView().controlSize(.small)
                                    Text("正在探测电脑节点…")
                                } else {
                                    Label("重新探测电脑节点", systemImage: "arrow.clockwise")
                                }
                            }
                        }
                        .disabled(refreshingLocalNode || store.isConnectingLocalNode)

                        Button(role: .destructive) {
                            confirmRemoveLocal = true
                        } label: {
                            Label("移除电脑节点", systemImage: "trash")
                        }
                    }
                } header: {
                    Text("局域网电脑节点")
                } footer: {
                    Text("在同一 Wi-Fi / 局域网下直连电脑上的本地 Relay 节点；离开局域网时自动静默离线，且与主服务端会话和缓存严格隔离。")
                }

                Section {
                    Picker("主题", selection: $appearance) {
                        ForEach(AppearanceMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    .onChange(of: appearance) { _, mode in
                        Haptics.select()
                        mode.applyToWindows()
                    }

                    Toggle(isOn: $hapticsEnabled) {
                        Label("触感反馈", systemImage: "hand.tap")
                    }
                    .onChange(of: hapticsEnabled) { _, enabled in
                        if enabled { Haptics.success() }
                    }
                } header: {
                    Text("外观与触感")
                }

                Section {
                    Toggle(isOn: $errorNotificationsEnabled) {
                        Label("本机系统报错通知", systemImage: "bell.badge.fill")
                    }
                    .onChange(of: errorNotificationsEnabled) { _, enabled in
                        Haptics.selection()
                        if enabled {
                            Task {
                                _ = await NotificationManager.shared.requestAuthorization()
                                notificationAuthStatus = await NotificationManager.shared.authorizationStatus()
                            }
                        }
                    }

                    if notificationAuthStatus == .denied {
                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(Palette.warning)
                            Text("系统通知权限已关闭，切到后台后将无法弹窗")
                                .font(.system(size: 12.5))
                                .foregroundStyle(Palette.textSecondary)
                            Spacer()
                            Button("去设置") {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    openURL(url)
                                }
                            }
                            .font(.system(size: 12.5, weight: .semibold))
                        }
                    }

                    Button {
                        Haptics.tap()
                        Task {
                            if notificationAuthStatus == .notDetermined {
                                _ = await NotificationManager.shared.requestAuthorization()
                                notificationAuthStatus = await NotificationManager.shared.authorizationStatus()
                            }
                            store.showBanner("测试报错提醒：上游接口限流 (429)", isError: true)
                            NotificationManager.shared.notifyError(
                                title: "Relay 测试报错提醒",
                                body: "上游接口限流 (429)：当后台生成失败或被审核拦截时，会推送此系统提醒。",
                                identifier: "relay-test-error-\(Int(Date().timeIntervalSince1970))",
                                forceInForeground: true
                            )
                        }
                    } label: {
                        Label("发送测试报错提醒", systemImage: "exclamationmark.bubble")
                    }
                } header: {
                    Text("报错提醒")
                } footer: {
                    Text("酒馆或 Agent 遇到 429 限流、安全审核拦截等错误时，前台展示横幅与聊天报错卡；退到后台短时间内由本机推送提醒（长期锁屏可配合下方 Bark）。")
                }

                if store.isPaired {
                    Section {
                        TextField("https://api.day.app/你的Key", text: $barkDraft)
                            .font(RelayFont.mono(14))
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button {
                            saveBark(test: false)
                        } label: {
                            Label("保存", systemImage: "tray.and.arrow.down")
                        }
                        .disabled(savingBark || barkDraft == store.barkUrl)
                        Button {
                            saveBark(test: true)
                        } label: {
                            Label("保存并发送测试推送", systemImage: "bell.badge")
                        }
                        .disabled(savingBark || barkDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                    } header: {
                        HStack {
                            Text("Bark 推送")
                            if savingBark {
                                ProgressView().controlSize(.mini)
                            }
                        }
                    } footer: {
                        Text("任务完成或出错时，服务端会通过 Bark 推送到你的 iPhone。留空并保存即可关闭。")
                    }
                }

                Section {
                    LabeledContent(
                        "对话历史缓存",
                        value: RelayFormat.bytes((cacheStats?.historyBytes ?? 0) + (cacheStats?.agentBytes ?? 0))
                    )
                    LabeledContent(
                        "图片与脚本缓存",
                        value: RelayFormat.bytes(cacheStats?.assetsBytes ?? 0)
                    )
                    if (cacheStats?.externalBytes ?? 0) > 0 {
                        LabeledContent(
                            "扩展模块缓存",
                            value: RelayFormat.bytes(cacheStats?.externalBytes ?? 0)
                        )
                    }
                    LabeledContent(
                        "总占用",
                        value: RelayFormat.bytes(cacheStats?.totalBytes ?? 0)
                    )
                    Button(role: .destructive) {
                        Haptics.tap()
                        confirmClearCache = true
                    } label: {
                        Label(clearingCache ? "正在清理…" : "清空全部本地缓存", systemImage: "trash")
                    }
                    .disabled(clearingCache)
                } header: {
                    HStack {
                        Text("存储与缓存")
                        if clearingCache {
                            ProgressView().controlSize(.mini)
                        }
                    }
                } footer: {
                    Text("统计并清理全部历史服务器及扩展模块（酒馆/TG/游戏/搜索）的本机缓存，自动按 LRU 控制占用上限。")
                }

                Section {
                    LabeledContent("版本", value: version)
                    LabeledContent("部署方式", value: "个人自托管")
                    LabeledContent("最低系统", value: "iOS 26.0")
                } header: {
                    Text("关于")
                }

                if store.isPaired {
                    Section {
                        Button(role: .destructive) {
                            confirmSignOut = true
                        } label: {
                            Label("断开主服务端连接", systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(AmbientBackground(tint: nil))
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .confirmationDialog("断开与主服务端的连接？", isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("断开连接", role: .destructive) {
                    dismiss()
                    store.signOut()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("主服务端地址与令牌将从钥匙串中移除，会话数据仍保留在服务端，本地游戏与搜索功能不受影响。")
            }
            .confirmationDialog("清空全部本地缓存？", isPresented: $confirmClearCache, titleVisibility: .visible) {
                Button("清空全部本地缓存", role: .destructive) {
                    clearCache()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将清除本机缓存的全部历史服务器对话、图片、脚本及各扩展模块图片缓存，不会影响服务端数据，也不会退出登录。")
            }
            .confirmationDialog("移除局域网电脑节点？", isPresented: $confirmRemoveLocal, titleVisibility: .visible) {
                Button("移除节点", role: .destructive) {
                    Haptics.tap(.medium)
                    store.disconnectLocalNode()
                    localUrlDraft = ""
                    localTokenDraft = ""
                    Task {
                        try? await Task.sleep(for: .milliseconds(250))
                        cacheStats = await store.computeTotalCacheStats()
                        Haptics.success()
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将从本机移除局域网电脑节点配置与隔离缓存，电脑端的会话记录不受影响。")
            }
            .onAppear {
                barkDraft = store.barkUrl
                localUrlDraft = store.localServerURLString
                localTokenDraft = store.localToken
            }
            .onChange(of: store.barkUrl) { oldValue, newValue in
                if barkDraft == oldValue || barkDraft.isEmpty {
                    barkDraft = newValue
                }
            }
            .onChange(of: store.localServerURLString) { oldValue, newValue in
                if localUrlDraft == oldValue || localUrlDraft.isEmpty || newValue.isEmpty {
                    localUrlDraft = newValue
                    localTokenDraft = store.localToken
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task {
                        notificationAuthStatus = await NotificationManager.shared.authorizationStatus()
                    }
                }
            }
            .task {
                cacheStats = await store.computeTotalCacheStats()
                notificationAuthStatus = await NotificationManager.shared.authorizationStatus()
            }
            .sheet(isPresented: $showQuota) {
                QuotaSheet()
            }
            .sheet(isPresented: $showConnectServer) {
                ConnectServerSheet()
            }
        }
        .relayBannerOverlay()
        .presentationDragIndicator(.visible)
    }

    private func saveBark(test: Bool) {
        savingBark = true
        Task {
            await store.saveSettings(barkUrl: barkDraft, test: test)
            barkDraft = store.barkUrl
            savingBark = false
        }
    }

    private var primaryStatusColor: Color {
        switch store.socketState {
        case .connected: return Palette.success
        case .connecting: return Palette.warning
        case .disconnected, .idle, .authFailed: return Palette.danger
        }
    }

    private var primaryStatusText: String {
        switch store.socketState {
        case .connected: return "实时通道已连接"
        case .connecting: return "实时通道连接中…"
        case .disconnected: return "实时通道重连中"
        case .authFailed: return "鉴权失效，请重新连接"
        case .idle: return "未连接"
        }
    }

    private var localNodeStatusColor: Color {
        switch store.localSocketState {
        case .connected: return Palette.success
        case .connecting: return Palette.warning
        case .authFailed: return Palette.danger
        case .disconnected, .idle: return Palette.textTertiary
        }
    }

    private var localNodeStatusText: String {
        switch store.localSocketState {
        case .connected: return "电脑在线"
        case .connecting: return "连接电脑中…"
        case .authFailed: return "鉴权失效，请更新令牌"
        case .disconnected, .idle: return "局域网未连接"
        }
    }

    private func connectLocal() {
        let targetUrl = localUrlDraft
        let targetToken = localTokenDraft
        Task {
            let ok = await store.connectLocalNode(serverURL: targetUrl, token: targetToken)
            if ok {
                localUrlDraft = store.localServerURLString
                store.showBanner("已连接电脑节点 \(store.localServerHost)", isError: false)
            }
        }
    }

    private func clearCache() {
        clearingCache = true
        Task {
            await store.clearLocalCache()
            cacheStats = await store.computeTotalCacheStats()
            clearingCache = false
        }
    }
}
