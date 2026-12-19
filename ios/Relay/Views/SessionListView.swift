import SwiftUI
import UIKit

struct SessionGroup: Identifiable {
    let id: String
    let title: String
    let sessions: [SessionSummary]
}

enum AgentFilter: Hashable {
    case all
    case agent(String)
    case swarm
}

struct SessionListView: View {
    @Environment(AppStore.self) private var store
    @Environment(WuwaStore.self) private var wuwaStore
    @Environment(ZzzStore.self) private var zzzStore
    @Environment(SilverStore.self) private var silverStore
    @Environment(TgStore.self) private var tgStore
    @Environment(ParkStore.self) private var parkStore
    @AppStorage(SettingsKey.selectedGame) private var selectedGame: GameModule = .wuwa
    @State private var agentPath: [String] = []
    @State private var tavernPath: [TavernRoute] = []
    @State private var agentSearch = ""
    @State private var agentFilter: AgentFilter = .all
    @State private var tavernSearch = ""
    @State private var showSettings = false
    @State private var showConnectServer = false
    @State private var showNewSession = false
    @State private var showNewSwarm = false
    @State private var showQuota = false
    @State private var renameTarget: SessionSummary?
    @State private var renameText = ""
    @State private var showRename = false
    @State private var pendingDeleteSwarm: SessionSummary? = nil

    private var hasAnyAgentNode: Bool {
        store.isPaired || store.isLocalNodeConfigured
    }

    private var filtered: [SessionSummary] {
        let byFilter = store.topLevelSessions.filter { s in
            switch agentFilter {
            case .all:
                return true
            case .swarm:
                return s.isSwarmCoordinator
            case .agent(let agentId):
                return !s.isSwarmCoordinator && s.agentId == agentId
            }
        }
        let query = agentSearch.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return byFilter }
        return byFilter.filter { s in
            if s.title.lowercased().contains(query) { return true }
            if store.agent(for: s.agentId)?.name.lowercased().contains(query) ?? false { return true }
            if s.currentModelName?.lowercased().contains(query) ?? false { return true }
            if let sw = store.swarm(forSessionId: s.id) {
                if sw.title.lowercased().contains(query) { return true }
                if sw.members.contains(where: { $0.name.lowercased().contains(query) }) { return true }
                if "蜂群".contains(query) || "swarm".contains(query) { return true }
            }
            return false
        }
    }

    private var groups: [SessionGroup] {
        let calendar = Calendar.current
        var pinned: [SessionSummary] = []
        var today: [SessionSummary] = []
        var yesterday: [SessionSummary] = []
        var earlier: [SessionSummary] = []
        for s in filtered {
            if s.pinned {
                pinned.append(s)
                continue
            }
            let date = s.updatedDate
            if calendar.isDateInToday(date) {
                today.append(s)
            } else if calendar.isDateInYesterday(date) {
                yesterday.append(s)
            } else {
                earlier.append(s)
            }
        }
        return [
            SessionGroup(id: "pinned", title: "置顶", sessions: pinned),
            SessionGroup(id: "today", title: "今天", sessions: today),
            SessionGroup(id: "yesterday", title: "昨天", sessions: yesterday),
            SessionGroup(id: "earlier", title: "更早", sessions: earlier),
        ].filter { !$0.sessions.isEmpty }
    }

    private var tabTintColor: Color? {
        switch store.homeSection {
        case .tavern: return TavernTheme.tint
        case .tg: return TgTheme.tint
        case .games:
            switch selectedGame {
            case .wuwa: return nil
            case .zzz: return ZzzStyle.accent
            case .silver: return SilverStyle.accent
            }
        case .search: return ParkTheme.tint
        case .agent: return nil
        }
    }

    var body: some View {
        @Bindable var bindableStore = store

        TabView(selection: $bindableStore.homeSection) {
            Tab("Agent", systemImage: "sparkles", value: HomeSection.agent) {
                agentTab
            }

            Tab("酒馆", systemImage: "book.pages.fill", value: HomeSection.tavern) {
                tavernTab
            }

            Tab("TG", systemImage: "paperplane.fill", value: HomeSection.tg) {
                tgTab
            }

            Tab("游戏", systemImage: "gamecontroller.fill", value: HomeSection.games) {
                GamesRootView(showSettings: $showSettings)
            }

            Tab("搜索", systemImage: "magnifyingglass", value: HomeSection.search, role: .search) {
                ParkRootView(showSettings: $showSettings)
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .tint(tabTintColor)
        .onChange(of: store.homeSection) { _, newSection in
            Haptics.selection()
            if newSection == .tavern && store.isPaired && store.tavernStatus == nil {
                Task { await store.loadTavernOverview() }
            } else if newSection == .tg && store.isPaired {
                Task { await tgStore.bootstrapIfNeeded() }
            } else if newSection == .games {
                Task {
                    switch selectedGame {
                    case .wuwa:
                        await wuwaStore.bootstrapIfNeeded()
                    case .zzz:
                        await zzzStore.bootstrapIfNeeded()
                    case .silver:
                        await silverStore.bootstrapIfNeeded()
                    }
                }
            } else if newSection == .search {
                Task { await parkStore.bootstrapIfNeeded() }
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
        .sheet(isPresented: $showConnectServer) {
            ConnectServerSheet()
        }
        .sheet(isPresented: $showNewSession) {
            NewSessionSheet { created in
                openSession(created.id)
            }
        }
        .sheet(isPresented: $showNewSwarm) {
            NewSwarmSheet { created in
                openSession(created.session.id)
            }
        }
        .sheet(isPresented: $showQuota) {
            QuotaSheet()
        }
        .onChange(of: store.pendingOpenSessionId) { _, targetId in
            guard let targetId else { return }
            store.pendingOpenSessionId = nil
            store.homeSection = .agent
            openSession(targetId)
        }
        .onChange(of: store.pendingOpenTavernCharacterId) { _, targetCharId in
            guard let targetCharId else { return }
            store.pendingOpenTavernCharacterId = nil
            store.homeSection = .tavern
            guard store.isPaired else { return }
            openTavern(characterId: targetCharId)
        }
        .onChange(of: store.isPaired) { _, paired in
            if !paired {
                tavernPath.removeAll()
                agentPath.removeAll { !store.isLocalSession($0) }
            }
        }
        .task(id: store.hasBootstrapped) {
            if store.isPaired && store.hasBootstrapped && store.quotas == nil {
                await store.loadQuotas()
            }
        }
        .alert("重命名会话", isPresented: $showRename) {
            TextField("会话标题", text: $renameText)
            Button("取消", role: .cancel) {}
            Button("保存") {
                if let target = renameTarget {
                    let title = renameText
                    Task { await store.rename(target.id, to: title) }
                }
            }
        }
        .confirmationDialog(
            pendingDeleteSwarmTitle,
            isPresented: Binding(
                get: { pendingDeleteSwarm != nil },
                set: { if !$0 { pendingDeleteSwarm = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("删除蜂群", role: .destructive) {
                if let target = pendingDeleteSwarm {
                    pendingDeleteSwarm = nil
                    deleteSessionOrSwarm(target)
                }
            }
            Button("取消", role: .cancel) {
                pendingDeleteSwarm = nil
            }
        } message: {
            Text("将终止该蜂群的所有总控与工人会话、清空留言板并移除临时 Git Worktree，此操作无法撤销。")
        }
    }

    // MARK: Tabs

    private var agentTab: some View {
        NavigationStack(path: $agentPath) {
            Group {
                if hasAnyAgentNode {
                    agentList
                        .searchable(
                            text: $agentSearch,
                            placement: .navigationBarDrawer(displayMode: .automatic),
                            prompt: "搜索会话"
                        )
                } else {
                    ConnectView(embedded: true)
                }
            }
            .background(AmbientBackground(tint: nil))
            .navigationTitle("Relay")
            .navigationBarTitleDisplayMode(hasAnyAgentNode ? .large : .inline)
            .toolbar {
                settingsToolbarItem
                if store.isPaired {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            showQuota = true
                            Haptics.tap()
                        } label: {
                            Image(systemName: "gauge.with.dots.needle.bottom.50percent")
                        }
                        .accessibilityLabel("限额与积分")
                    }
                }
                if hasAnyAgentNode {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Section("快速新建") {
                                ForEach(store.agents) { agent in
                                    Button {
                                        quickCreate(agent.id)
                                    } label: {
                                        Label(
                                            store.isLocalAgent(agent.id) ? "\(agent.name)（电脑）" : agent.name,
                                            systemImage: store.style(for: agent.id).symbol
                                        )
                                    }
                                }
                            }
                            if store.isPaired {
                                Button {
                                    showNewSwarm = true
                                } label: {
                                    Label("新建蜂群协作…", systemImage: SwarmTheme.style.symbol)
                                }
                            }
                            Button {
                                showNewSession = true
                            } label: {
                                Label("选择工作区…", systemImage: "folder")
                            }
                        } label: {
                            Image(systemName: "square.and.pencil")
                        }
                        .accessibilityLabel("新建会话")
                    }
                }
            }
            .navigationDestination(for: String.self) { sessionId in
                ChatView(sessionId: sessionId)
                    .toolbar(.hidden, for: .tabBar)
            }
        }
    }

    private var tavernTab: some View {
        NavigationStack(path: $tavernPath) {
            Group {
                if store.isPaired {
                    TavernCharacterListView(search: tavernSearch, header: { statusHeader }) { characterId in
                        openTavern(characterId: characterId)
                    }
                    .searchable(
                        text: $tavernSearch,
                        placement: .navigationBarDrawer(displayMode: .automatic),
                        prompt: "搜索角色"
                    )
                } else {
                    ServerPairingRequiredView(
                        title: "连接主服务端以使用酒馆",
                        subtitle: "酒馆桥接运行在你的自托管 Relay 服务端上；游戏与搜索模块无需配对即可直接使用。",
                        symbol: "book.pages.fill",
                        tint: TavernTheme.tint
                    ) {
                        showConnectServer = true
                    }
                }
            }
            .background(AmbientBackground(tint: TavernTheme.glow))
            .navigationTitle("酒馆")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                settingsToolbarItem
                if store.isPaired {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button {
                                Task { await store.reloadTavern() }
                            } label: {
                                Label("同步原版配置", systemImage: "arrow.triangle.2.circlepath")
                            }
                            .disabled(store.isReloadingTavern)

                            if let publicURL = store.tavernStatus?.publicURL,
                               let scheme = publicURL.scheme?.lowercased(),
                               (scheme == "http" || scheme == "https"),
                               let host = publicURL.host, !host.isEmpty {
                                Link(destination: publicURL) {
                                    Label("在浏览器打开原版网页", systemImage: "safari")
                                }
                            }

                            Divider()

                            Button {
                                Task { await store.loadTavernOverview() }
                            } label: {
                                Label("刷新角色列表", systemImage: "arrow.clockwise")
                            }
                        } label: {
                            if store.isReloadingTavern {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "ellipsis.circle")
                            }
                        }
                        .accessibilityLabel("酒馆菜单")
                    }
                }
            }
            .navigationDestination(for: TavernRoute.self) { route in
                TavernChatView(characterId: route.characterId)
                    .toolbar(.hidden, for: .tabBar)
            }
        }
    }

    @ViewBuilder
    private var tgTab: some View {
        if store.isPaired {
            TgRootView(showSettings: $showSettings)
        } else {
            NavigationStack {
                ServerPairingRequiredView(
                    title: "连接主服务端以使用 Telegram",
                    subtitle: "Telegram 客户端通过自托管 Relay 服务端转发 MTProto 与稀疏流媒体加速。",
                    symbol: "paperplane.fill",
                    tint: TgTheme.tint
                ) {
                    showConnectServer = true
                }
                .background(AmbientBackground(tint: TgTheme.glow))
                .navigationTitle("Telegram")
                .navigationBarTitleDisplayMode(.large)
                .toolbar {
                    settingsToolbarItem
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var settingsToolbarItem: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                showSettings = true
                Haptics.tap()
            } label: {
                Image(systemName: "gearshape")
            }
            .accessibilityLabel("设置")
        }
    }

    private var agentList: some View {
        List {
            statusHeader
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 8, trailing: 20))

            if !store.topLevelSessions.isEmpty {
                agentFilterBar
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 6, trailing: 20))
            }

            if store.topLevelSessions.isEmpty && (store.hasBootstrapped || !store.isPaired) {
                emptyState
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else if store.isPaired && !store.hasBootstrapped && store.topLevelSessions.isEmpty {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .padding(.vertical, 40)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            ForEach(groups) { group in
                Section {
                    ForEach(group.sessions) { session in
                        row(for: session)
                    }
                } header: {
                    Eyebrow(text: group.title)
                        .padding(.leading, 4)
                        .padding(.top, 10)
                }
                .listSectionSeparator(.hidden)
            }

            if !agentSearch.isEmpty && filtered.isEmpty {
                Text("没有找到「\(agentSearch)」相关的会话")
                    .font(.system(size: 14))
                    .foregroundStyle(Palette.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 30)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else if agentFilter != .all && filtered.isEmpty && !store.topLevelSessions.isEmpty {
                Text("该分类下暂无会话")
                    .font(.system(size: 14))
                    .foregroundStyle(Palette.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 30)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.soft, for: .all)
        .refreshable {
            await store.refresh()
        }
    }

    private var agentFilterBar: some View {
        let hasSwarms = store.topLevelSessions.contains(where: \.isSwarmCoordinator)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterChip("全部", filter: .all, tint: Palette.textPrimary)
                ForEach(store.agents) { agent in
                    let style = store.style(for: agent.id)
                    let label = store.isLocalAgent(agent.id) ? "\(agent.name)·电脑" : agent.name
                    filterChip(label, systemImage: style.symbol, filter: .agent(agent.id), tint: style.tint)
                }
                if hasSwarms {
                    filterChip("蜂群", systemImage: SwarmTheme.style.symbol, filter: .swarm, tint: SwarmTheme.style.tint)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func filterChip(_ title: String, systemImage: String? = nil, filter: AgentFilter, tint: Color) -> some View {
        let selected = agentFilter == filter
        return Button {
            Haptics.selection()
            withAnimation(.snappy(duration: 0.22)) {
                agentFilter = filter
            }
        } label: {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 10.5, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
            }
            .foregroundStyle(selected ? .white : Palette.textSecondary)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(Capsule().fill(selected ? tint : Palette.fieldFill))
            .overlay(Capsule().stroke(selected ? Color.clear : Palette.hairline, lineWidth: 0.6))
        }
        .buttonStyle(.pressable)
    }

    // MARK: Rows

    @ViewBuilder
    private func row(for session: SessionSummary) -> some View {
        Button {
            Haptics.tap(.soft)
            openSession(session.id)
        } label: {
            SessionRow(session: session)
        }
        .buttonStyle(.pressable)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 6, trailing: 20))
        .listRowSeparatorTint(Palette.hairline)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 58 }
        .swipeActions(edge: .trailing, allowsFullSwipe: !session.isSwarmCoordinator) {
            Button(role: .destructive) {
                requestDelete(session)
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            Button {
                Task { await store.setPinned(session.id, pinned: !session.pinned) }
            } label: {
                Label(session.pinned ? "取消置顶" : "置顶", systemImage: session.pinned ? "pin.slash" : "pin")
            }
            .tint(Palette.warning)

            if !session.isSwarmCoordinator {
                Button {
                    beginRename(session)
                } label: {
                    Label("重命名", systemImage: "pencil")
                }
                .tint(store.style(for: session.agentId).glow)
            }
        }
        .contextMenu {
            Button {
                Task { await store.setPinned(session.id, pinned: !session.pinned) }
            } label: {
                Label(session.pinned ? "取消置顶" : "置顶会话", systemImage: session.pinned ? "pin.slash" : "pin")
            }
            if !session.isSwarmCoordinator {
                Button {
                    beginRename(session)
                } label: {
                    Label("重命名", systemImage: "pencil")
                }
            }
            Button {
                UIPasteboard.general.string = session.cwd
                Haptics.success()
            } label: {
                Label("拷贝工作区路径", systemImage: "doc.on.doc")
            }
            Divider()
            Button(role: .destructive) {
                requestDelete(session)
            } label: {
                Label(session.isSwarmCoordinator ? "删除蜂群" : "删除会话", systemImage: "trash")
            }
        }
    }

    private var statusHeader: some View {
        HStack(spacing: 8) {
            if store.isPaired {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                    .shadow(color: statusColor.opacity(0.7), radius: 3)
                Text(statusText)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(store.socketState == .authFailed ? Palette.danger : Palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .contentTransition(.opacity)
            } else {
                Button {
                    Haptics.tap(.soft)
                    showConnectServer = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "link.badge.plus")
                            .font(.system(size: 11, weight: .semibold))
                        Text("连接主服务端")
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(hex: 0x6E73F0))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color(hex: 0x6E73F0).opacity(0.12)))
                }
                .buttonStyle(.pressable)
            }
            Spacer()
            if store.homeSection == .agent {
                if store.isLocalNodeConfigured {
                    let online = store.localSocketState == .connected
                    let localAuthFailed = store.localSocketState == .authFailed
                    Button {
                        Haptics.tap(.soft)
                        if online || localAuthFailed {
                            showSettings = true
                        } else {
                            Task { await store.refreshLocalNode(silent: false) }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "desktopcomputer")
                                .font(.system(size: 10.5, weight: .semibold))
                            Circle()
                                .fill(online ? Palette.success : (localAuthFailed ? Palette.danger : Palette.textTertiary))
                                .frame(width: 5.5, height: 5.5)
                            Text(online ? "电脑在线" : (localAuthFailed ? "鉴权失效" : "电脑离线"))
                        }
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(localAuthFailed ? Palette.danger : (online ? Palette.textPrimary : Palette.textTertiary))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(localAuthFailed ? Palette.danger.opacity(0.12) : Palette.fieldFill))
                        .overlay(Capsule().stroke(localAuthFailed ? Palette.danger.opacity(0.35) : Palette.hairline, lineWidth: 0.5))
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel("局域网电脑节点状态")
                }
                let running = store.sessions.filter(\.isRunning).count
                if running > 0 {
                    Text("\(running) 个任务运行中")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.textSecondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Palette.fieldFill))
                }
                if store.isPaired {
                    Button {
                        showQuota = true
                        Haptics.tap(.soft)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "gauge.with.dots.needle.bottom.50percent")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text(quotaChipText)
                                .monospacedDigit()
                                .contentTransition(.numericText())
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(Palette.textTertiary)
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.textSecondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Palette.fieldFill))
                        .overlay(Capsule().stroke(Palette.hairline, lineWidth: 0.5))
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel("限额与积分")
                }
            } else if store.isTavernGenerating {
                HStack(spacing: 4) {
                    PulseDot(color: TavernTheme.tint, size: 5)
                    Text(store.tavernGeneratingCharIds.count > 1 ? "酒馆 \(store.tavernGeneratingCharIds.count) 个生成中" : "酒馆生成中")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(TavernTheme.tint)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(TavernTheme.wash))
            } else if let handle = store.tavernStatus?.handle, !handle.isEmpty, store.tavernStatus?.ready == true {
                Text(handle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Palette.textSecondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Palette.fieldFill))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: store.socketState)
    }

    private var quotaChipText: String {
        if let usage = store.quotas?.codebuddy, usage.available {
            return "今日 \(RelayFormat.credits(usage.todayCredits)) 积分"
        }
        return "限额"
    }

    private var statusColor: Color {
        switch store.socketState {
        case .connected: return Palette.success
        case .connecting: return Palette.warning
        case .disconnected, .idle, .authFailed: return Palette.danger
        }
    }

    private var statusText: String {
        switch store.socketState {
        case .connected: return "已连接 · \(store.serverHost)"
        case .connecting: return "正在连接 · \(store.serverHost)"
        case .disconnected: return "连接中断，正在重试…"
        case .authFailed: return "鉴权失效，请重新连接"
        case .idle: return "未连接"
        }
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(Palette.fieldFill)
                    .frame(width: 96, height: 96)
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(Palette.textSecondary)
            }
            Text("还没有会话")
                .font(RelayFont.display(22))
                .foregroundStyle(Palette.textPrimary)
            Text("点右上角新建按钮，选择一个 Agent 开始对话。")
                .font(.system(size: 14.5))
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }

    // MARK: Actions

    private func beginRename(_ session: SessionSummary) {
        renameTarget = session
        renameText = session.title
        showRename = true
    }

    private func quickCreate(_ agentId: String) {
        guard !store.creatingAgentIds.contains(agentId) else { return }
        Haptics.tap(.medium)
        Task {
            if let created = await store.createSession(agentId: agentId) {
                openSession(created.id)
            }
        }
    }

    private var pendingDeleteSwarmTitle: String {
        guard let target = pendingDeleteSwarm else { return "删除蜂群？" }
        let swarmTitle = store.swarm(forSessionId: target.id)?.title
        let display = (swarmTitle?.isEmpty == false ? swarmTitle! : target.title)
        return "删除蜂群「\(display)」？"
    }

    private func requestDelete(_ session: SessionSummary) {
        if session.isSwarmCoordinator {
            Haptics.tap(.medium)
            pendingDeleteSwarm = session
        } else {
            deleteSessionOrSwarm(session)
        }
    }

    private func deleteSessionOrSwarm(_ session: SessionSummary) {
        if session.isSwarmCoordinator, let sw = store.swarm(forSessionId: session.id) {
            Task { await store.deleteSwarm(sw.id) }
        } else {
            Task { await store.delete(session.id) }
        }
    }

    /// Strongly-typed navigation stack update: deduplicates and swaps sibling swarm workers cleanly.
    private func openSession(_ targetId: String) {
        if agentPath.last == targetId { return }
        if let existingIndex = agentPath.firstIndex(of: targetId) {
            let drop = agentPath.count - 1 - existingIndex
            if drop > 0 {
                agentPath.removeLast(drop)
            }
            return
        }
        if agentPath.count >= 2,
           let topId = agentPath.last,
           let topSwarm = store.swarm(forSessionId: topId),
           let targetSwarm = store.swarm(forSessionId: targetId),
           topSwarm.id == targetSwarm.id,
           topId != topSwarm.coordinatorSessionId {
            agentPath[agentPath.count - 1] = targetId
            return
        }
        agentPath.append(targetId)
    }

    private func openTavern(characterId: Int) {
        let route = TavernRoute(characterId: characterId)
        if tavernPath.last == route { return }
        if tavernPath.isEmpty {
            tavernPath.append(route)
        } else {
            tavernPath = [route]
        }
    }
}

// MARK: - Session row

struct SessionRow: View {
    @Environment(AppStore.self) private var store
    var session: SessionSummary

    var body: some View {
        let style = store.style(for: session.agentId)
        let agentName = store.agent(for: session.agentId)?.name ?? store.rawAgentId(for: session.agentId)
        let swarm = session.isSwarmCoordinator ? store.swarm(forSessionId: session.id) : nil
        let isRunning = session.isRunning || (swarm?.isAnyRunning ?? false)

        HStack(spacing: 14) {
            ZStack(alignment: .bottomTrailing) {
                AgentGlyph(style: style, size: 44, isRunning: isRunning)
                if swarm != nil {
                    Image(systemName: SwarmTheme.style.symbol)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 19, height: 19)
                        .background(Circle().fill(SwarmTheme.style.gradient))
                        .overlay(Circle().stroke(Palette.canvas, lineWidth: 1.8))
                        .offset(x: 4, y: 4)
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if session.pinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(style.tint)
                    }
                    Text(swarm?.title.isEmpty == false ? (swarm?.title ?? session.title) : session.title)
                        .font(.system(size: 16.5, weight: .semibold))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                    if store.hasAgentDraft(for: session.id) {
                        Text("草稿")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Palette.warning)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Palette.warning.opacity(0.14)))
                    }
                    Spacer(minLength: 8)
                    Text(RelayFormat.relative(session.updatedDate))
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(Palette.textTertiary)
                }

                if let swarm {
                    HStack(spacing: 6) {
                        HStack(spacing: 4) {
                            Image(systemName: SwarmTheme.style.symbol)
                                .font(.system(size: 9.5, weight: .bold))
                            Text("蜂群 · \(swarm.liveMemberCount) 成员")
                        }
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(SwarmTheme.style.tint)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill(SwarmTheme.style.wash))
                        .overlay(Capsule().stroke(SwarmTheme.style.tint.opacity(0.25), lineWidth: 0.5))

                        if swarm.totalCredits > 0 {
                            Text("\(RelayFormat.credits(swarm.totalCredits)) 积分")
                                .font(.system(size: 12, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(Palette.textSecondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        if isRunning {
                            HStack(spacing: 2) {
                                PulseDot(color: SwarmTheme.style.tint, size: 6)
                                Text("\(max(1, swarm.runningCount)) 运行中")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(SwarmTheme.style.tint)
                            }
                            .transition(.scale.combined(with: .opacity))
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        Text(agentName)
                            .foregroundStyle(style.tint)
                            .fontWeight(.semibold)
                        if store.isLocalSession(session.id) {
                            Text("电脑")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(style.tint)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(style.wash))
                        }
                        if let model = session.currentModelName {
                            Text("·").foregroundStyle(Palette.textTertiary)
                            Text(model)
                                .foregroundStyle(Palette.textSecondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        if session.isRunning {
                            HStack(spacing: 2) {
                                PulseDot(color: style.tint, size: 6)
                                Text("运行中")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(style.tint)
                            }
                            .transition(.scale.combined(with: .opacity))
                        }
                    }
                    .font(.system(size: 13))
                }
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: isRunning)
    }
}
