import SwiftUI

struct ParkRootView: View {
    @Binding var showSettings: Bool
    @Environment(ParkStore.self) private var parkStore

    @State private var selectedWork: ParkWorkItem?
    @State private var showSiteManager = false
    @State private var webVerificationRequest: ParkWebSheetRequest?
    @State private var librarySegment: Int = 0 // 0 = 书架收藏, 1 = 阅读播放历史

    private let gridColumns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    var body: some View {
        @Bindable var bindablePark = parkStore

        NavigationStack {
            ZStack {
                Palette.canvas.ignoresSafeArea()

                if parkStore.faceIdLockEnabled && !parkStore.isUnlocked {
                    biometricLockGate
                } else {
                    mainUnlockedContent
                }
            }
            .navigationTitle(navigationHeaderTitle)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(
                text: $bindablePark.searchText,
                placement: .automatic,
                prompt: searchPlaceholder
            )
            .onSubmit(of: .search) {
                parkStore.executeSearch()
            }
            .onChange(of: parkStore.searchText) { _, newValue in
                if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && parkStore.hasActiveSearch {
                    parkStore.clearSearch()
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 16, weight: .medium))
                    }
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        Haptics.selection()
                        parkStore.coverBlurEnabled.toggle()
                    } label: {
                        Image(systemName: parkStore.coverBlurEnabled ? "eye.slash.fill" : "eye")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(parkStore.coverBlurEnabled ? ParkTheme.tint : Palette.textPrimary)
                    }
                    .accessibilityLabel("封面防窥模糊")

                    Button {
                        showSiteManager = true
                    } label: {
                        Image(systemName: parkStore.incognitoMode ? "theatermasks.fill" : "slider.horizontal.3")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(parkStore.incognitoMode ? ParkTheme.accentGold : Palette.textPrimary)
                    }
                    .accessibilityLabel("隐私与站点管理")
                }
            }
            .navigationDestination(item: $selectedWork) { work in
                ParkWorkDetailView(initialItem: work)
            }
            .onChange(of: parkStore.searchGeneration) { _, _ in
                selectedWork = nil
            }
            .sheet(isPresented: $showSiteManager) {
                ParkSiteManagerSheet()
            }
            .sheet(item: $webVerificationRequest) { req in
                ParkSiteWebSheet(request: req) {
                    if parkStore.hasActiveSearch {
                        parkStore.executeSearch()
                    } else {
                        parkStore.reloadCurrentFeed()
                    }
                }
            }
            .task {
                await parkStore.bootstrapIfNeeded()
            }
        }
    }

    private var navigationHeaderTitle: String {
        if parkStore.incognitoMode {
            return "\(parkStore.selectedCategory.title) · 无痕"
        }
        return parkStore.selectedCategory.title
    }

    private var searchPlaceholder: String {
        if let hint = parkStore.activeManifest?.searchHint, !hint.isEmpty, parkStore.searchScope == .currentSite {
            return hint
        }
        switch parkStore.selectedCategory {
        case .novel:
            return "搜小说书名、作者或链接（如禁忌书屋/色文网）…"
        case .comic:
            return "搜本子、作者、标签或车号（如 JM350234）…"
        case .video:
            return "搜番名、番号、演员或关键词…"
        case .asmr:
            return "搜 RJ 号、音声标题、社团或声优…"
        case .game:
            return "搜 Galgame、RPG 或独立游戏…"
        default:
            return "跨站点聚合搜索关键词、编号或链接…"
        }
    }

    // MARK: - Biometric Lock Gate

    private var biometricLockGate: some View {
        VStack(spacing: 20) {
            ZStack {
                Circle()
                    .fill(ParkTheme.wash)
                    .frame(width: 84, height: 84)
                Image(systemName: "faceid")
                    .font(.system(size: 38, weight: .medium))
                    .foregroundStyle(ParkTheme.tint)
            }

            VStack(spacing: 6) {
                Text("搜索与书架已锁定")
                    .font(RelayFont.display(22, weight: .bold))
                    .foregroundStyle(Palette.textPrimary)
                Text("已开启面容 ID 与后台防窥保护，解锁后继续浏览")
                    .font(.system(size: 14))
                    .foregroundStyle(Palette.textSecondary)
                    .multilineTextAlignment(.center)
            }

            Button {
                Task { await parkStore.unlockWithBiometrics() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "lock.open.fill")
                    Text("面容 ID / 密码解锁")
                        .font(.system(size: 15, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 26)
                .padding(.vertical, 13)
                .background(ParkTheme.tint, in: Capsule())
            }
            .buttonStyle(.pressable)
        }
        .padding(32)
        .cardSurface(radius: 26)
        .padding(.horizontal, 28)
        .task {
            await parkStore.unlockWithBiometrics()
        }
    }

    // MARK: - Main Unlocked View

    private var mainUnlockedContent: some View {
        VStack(spacing: 0) {
            categoryRibbon
                .padding(.top, 6)
                .padding(.bottom, 8)

            Divider().overlay(Palette.hairline)

            if parkStore.hasActiveSearch {
                aggregateSearchResultsBody
            } else {
                switch parkStore.selectedCategory {
                case .rankings:
                    ParkRankingsAndReverseView(onSelectWork: { selectedWork = $0 })
                case .library:
                    libraryShelfBody
                default:
                    browsableCategoryBody
                }
            }
        }
    }

    // MARK: - Top Domain Ribbon (`小说` First & Default!)

    private var categoryRibbon: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(ParkDomainCategory.allCases) { category in
                    let isSelected = parkStore.selectedCategory == category && !parkStore.hasActiveSearch
                    Button {
                        Haptics.selection()
                        if parkStore.hasActiveSearch {
                            parkStore.clearSearch()
                        }
                        parkStore.selectCategory(category)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: category.symbol)
                                .font(.system(size: 12.5, weight: .semibold))
                            Text(category.title)
                                .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                        }
                        .foregroundStyle(isSelected ? .white : Palette.textPrimary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 7.5)
                        .background {
                            if isSelected {
                                Capsule().fill(ParkTheme.tint)
                            } else {
                                Capsule().fill(Palette.fieldFill)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    // MARK: - Search Results View

    private var aggregateSearchResultsBody: some View {
        @Bindable var bindablePark = parkStore

        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Scope & Status Bar
                HStack(spacing: 8) {
                    ForEach(ParkSearchScopeMode.allCases) { mode in
                        let active = parkStore.searchScope == mode
                        Button {
                            parkStore.searchScope = mode
                            parkStore.executeSearch()
                        } label: {
                            Text(mode.rawValue)
                                .font(.system(size: 12.5, weight: active ? .semibold : .medium))
                                .foregroundStyle(active ? ParkTheme.tint : Palette.textSecondary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(active ? ParkTheme.wash : Palette.fieldFill, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer()

                    Button("退出搜索") {
                        parkStore.searchText = ""
                        parkStore.clearSearch()
                    }
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(ParkTheme.tint)
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)

                HStack(spacing: 8) {
                    if parkStore.isSearching {
                        ProgressView().controlSize(.small)
                    }
                    Text(parkStore.searchProgressText)
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.textSecondary)
                }
                .padding(.horizontal, 16)

                if !parkStore.searchSiteErrors.isEmpty {
                    let challengeErrs = parkStore.searchSiteErrors.filter { $0.needsWebVerification || $0.needsLogin }
                    if let firstChallenge = challengeErrs.first {
                        pluginChallengeCard(error: firstChallenge)
                            .padding(.horizontal, 16)
                    }
                }

                if parkStore.searchResults.isEmpty && !parkStore.isSearching {
                    ContentUnavailableView(
                        "未找到匹配内容",
                        systemImage: "magnifyingglass",
                        description: Text("可尝试切换为「全站聚合」，或检查相关站点是否需要网页验证")
                    )
                    .padding(.top, 40)
                } else {
                    let allNovels = !parkStore.searchResults.isEmpty && parkStore.searchResults.allSatisfy { $0.mediaKind == "novel" }
                    if allNovels {
                        LazyVStack(spacing: 10) {
                            ForEach(parkStore.searchResults) { item in
                                ParkNovelRowCard(item: item) {
                                    selectedWork = item
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                    } else {
                        LazyVGrid(columns: gridColumns, spacing: 14) {
                            ForEach(parkStore.searchResults) { item in
                                ParkMediaGridCard(item: item) {
                                    selectedWork = item
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
            }
            .padding(.bottom, 32)
        }
    }

    // MARK: - Browsable Category Feed View

    private var browsableCategoryBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // Subfilters for Video & Comic
                if parkStore.selectedCategory == .video {
                    videoSubfilterBar
                } else if parkStore.selectedCategory == .comic {
                    comicSubfilterBar
                }

                // Site Selector Pills
                siteSelectorBar

                // Active Site Feed Tabs & Dynamic Filter Pickers
                if let manifest = parkStore.activeManifest {
                    siteFeedsAndOptionsBar(manifest: manifest)
                }

                // Error or Items
                if let err = parkStore.feedError {
                    pluginChallengeCard(error: err)
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                } else if parkStore.isLoadingFeed && parkStore.feedItems.isEmpty {
                    VStack(spacing: 14) {
                        ProgressView()
                        Text("正在通过本地节点加载站点数据…")
                            .font(.system(size: 13))
                            .foregroundStyle(Palette.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 64)
                } else if parkStore.feedItems.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "tray")
                            .font(.system(size: 30))
                            .foregroundStyle(Palette.textTertiary)
                        Text("当前栏目暂无列表数据，可在上方搜索框直接检索")
                            .font(.system(size: 13.5))
                            .foregroundStyle(Palette.textSecondary)
                            .multilineTextAlignment(.center)
                        if let hp = parkStore.activeManifest?.homepage, let entry = parkStore.entry(for: parkStore.selectedSourceKey) {
                            Button("打开原站内置网页浏览") {
                                webVerificationRequest = ParkWebSheetRequest(
                                    title: entry.name,
                                    urlString: hp,
                                    sourceKey: entry.key,
                                    domains: parkStore.activeManifest?.domains ?? []
                                )
                            }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(ParkTheme.tint)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                    .padding(.horizontal, 24)
                } else {
                    let useNovelList = parkStore.selectedCategory == .novel
                        || parkStore.activeManifest?.type == "novel"
                        || parkStore.activeManifest?.browseLayout == "list"

                    if useNovelList {
                        LazyVStack(spacing: 10) {
                            ForEach(parkStore.feedItems) { item in
                                ParkNovelRowCard(item: item) {
                                    selectedWork = item
                                }
                                .onAppear {
                                    parkStore.loadNextFeedPageIfNeeded(currentItem: item)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                    } else {
                        LazyVGrid(columns: gridColumns, spacing: 14) {
                            ForEach(parkStore.feedItems) { item in
                                ParkMediaGridCard(item: item) {
                                    selectedWork = item
                                }
                                .onAppear {
                                    parkStore.loadNextFeedPageIfNeeded(currentItem: item)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                    }

                    if parkStore.isLoadingMoreFeed {
                        HStack {
                            Spacer()
                            ProgressView().padding(.vertical, 16)
                            Spacer()
                        }
                    }
                }
            }
            .padding(.top, 10)
            .padding(.bottom, 36)
        }
        .refreshable {
            parkStore.reloadCurrentFeed()
        }
    }

    private var videoSubfilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(ParkVideoSubfilter.allCases) { sub in
                    let active = parkStore.videoSubfilter == sub
                    Button {
                        parkStore.videoSubfilter = sub
                        parkStore.selectCategory(.video, forceReload: true)
                    } label: {
                        Text(sub.rawValue)
                            .font(.system(size: 12, weight: active ? .semibold : .regular))
                            .foregroundStyle(active ? ParkTheme.tint : Palette.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(active ? ParkTheme.wash : Color.clear, in: Capsule())
                            .overlay(Capsule().stroke(active ? ParkTheme.tint.opacity(0.35) : Palette.hairline, lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var comicSubfilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(ParkComicSubfilter.allCases) { sub in
                    let active = parkStore.comicSubfilter == sub
                    Button {
                        parkStore.comicSubfilter = sub
                        parkStore.selectCategory(.comic, forceReload: true)
                    } label: {
                        Text(sub.rawValue)
                            .font(.system(size: 12, weight: active ? .semibold : .regular))
                            .foregroundStyle(active ? ParkTheme.tint : Palette.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(active ? ParkTheme.wash : Color.clear, in: Capsule())
                            .overlay(Capsule().stroke(active ? ParkTheme.tint.opacity(0.35) : Palette.hairline, lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var siteSelectorBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(parkStore.currentCategorySources) { site in
                    let selected = parkStore.selectedSourceKey == site.key
                    Button {
                        Haptics.selection()
                        parkStore.selectSource(site.key)
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(selected ? Color.white : ParkTheme.tint.opacity(0.75))
                                .frame(width: 6, height: 6)
                            Text(site.name)
                                .font(.system(size: 13, weight: selected ? .semibold : .medium))
                        }
                        .foregroundStyle(selected ? .white : Palette.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background {
                            if selected {
                                Capsule().fill(ParkTheme.color(fromHex: parkStore.activeManifest?.color))
                            } else {
                                Capsule().fill(Palette.surface)
                            }
                        }
                        .overlay(
                            Capsule().stroke(selected ? Color.clear : Palette.hairline, lineWidth: 0.7)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func siteFeedsAndOptionsBar(manifest: ParkSourceManifest) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(manifest.feeds) { feed in
                            let isCurrent = parkStore.selectedFeedKey == feed.key
                            Button {
                                Haptics.selection()
                                parkStore.selectFeed(feed.key)
                            } label: {
                                Text(feed.label)
                                    .font(.system(size: 12.5, weight: isCurrent ? .semibold : .regular))
                                    .foregroundStyle(isCurrent ? ParkTheme.tint : Palette.textSecondary)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 5.5)
                                    .background(isCurrent ? ParkTheme.wash : Palette.fieldFill, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.leading, 16)
                }

                if let hp = manifest.homepage ?? manifest.account?.loginUrl {
                    Button {
                        webVerificationRequest = ParkWebSheetRequest(
                            title: "\(manifest.name) · 网页登录/过盾",
                            urlString: manifest.account?.loginUrl ?? hp,
                            sourceKey: manifest.key,
                            domains: manifest.domains
                        )
                    } label: {
                        Image(systemName: "safari")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Palette.textSecondary)
                            .padding(7)
                            .background(Palette.fieldFill, in: Circle())
                    }
                    .padding(.trailing, 16)
                    .accessibilityLabel("内置网页打开该站点")
                }
            }

            if let currentFeed = manifest.feeds.first(where: { $0.key == parkStore.selectedFeedKey }),
               !currentFeed.options.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(currentFeed.options) { opt in
                            let choices = opt.dynamic ? (parkStore.dynamicOptionChoices[opt.key] ?? opt.values) : opt.values
                            if !choices.isEmpty {
                                Menu {
                                    ForEach(choices) { choice in
                                        Button {
                                            parkStore.updateFeedOption(key: opt.key, value: choice.value)
                                        } label: {
                                            HStack {
                                                Text(choice.label)
                                                if (parkStore.feedOptions[opt.key] ?? opt.defaultString) == choice.value {
                                                    Image(systemName: "checkmark")
                                                }
                                            }
                                        }
                                    }
                                } label: {
                                    let currentVal = parkStore.feedOptions[opt.key] ?? opt.defaultString
                                    let currentLabel = choices.first(where: { $0.value == currentVal })?.label ?? opt.label
                                    HStack(spacing: 4) {
                                        Text("\(opt.label): \(currentLabel)")
                                            .font(.system(size: 12, weight: .medium))
                                        Image(systemName: "chevron.down")
                                            .font(.system(size: 10, weight: .semibold))
                                    }
                                    .foregroundStyle(Palette.textPrimary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5.5)
                                    .background(Palette.surface, in: Capsule())
                                    .overlay(Capsule().stroke(Palette.hairlineStrong, lineWidth: 0.6))
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
    }

    // MARK: - Inline Cloudflare / Login Challenge Card

    private func pluginChallengeCard(error: ParkPluginError) -> some View {
        let srcKey = error.sourceKey ?? parkStore.selectedSourceKey
        let entry = parkStore.entry(for: srcKey)
        let mf = ParkJSRuntime.shared.cachedManifest(for: srcKey)
        let targetURL = error.url ?? mf?.account?.loginUrl ?? mf?.homepage ?? ""

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: error.needsWebVerification ? "shield.lefthalf.filled.badge.checkmark" : "exclamationmark.triangle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(ParkTheme.tint)
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry?.name ?? "站点提示")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Palette.textPrimary)
                    Text(error.message)
                        .font(.system(size: 13))
                        .foregroundStyle(Palette.textSecondary)
                }
            }

            HStack(spacing: 10) {
                if !targetURL.isEmpty {
                    Button {
                        webVerificationRequest = ParkWebSheetRequest(
                            title: "\(entry?.name ?? srcKey) · 验证与登录",
                            urlString: targetURL,
                            sourceKey: srcKey,
                            domains: mf?.domains ?? []
                        )
                    } label: {
                        Label(error.needsLogin ? "去内置网页登录" : "打开内置网页过盾", systemImage: "globe.badge.chevron.backward")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(ParkTheme.tint, in: Capsule())
                    }
                    .buttonStyle(.pressable)
                }

                Button {
                    parkStore.reloadCurrentFeed()
                } label: {
                    Text("重试")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Palette.textPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Palette.fieldFill, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(radius: 18)
    }

    // MARK: - Library (书架收藏 & 阅读播放历史)

    private var libraryShelfBody: some View {
        VStack(spacing: 12) {
            Picker("书架与历史", selection: $librarySegment) {
                Text("书架收藏 (\(parkStore.favorites.count))").tag(0)
                Text("最近浏览 (\(parkStore.history.count))").tag(1)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.top, 12)

            let records = librarySegment == 0 ? parkStore.favorites : parkStore.history

            if records.isEmpty {
                Spacer()
                ContentUnavailableView(
                    librarySegment == 0 ? "书架暂无收藏" : "暂无浏览记录",
                    systemImage: librarySegment == 0 ? "bookmark" : "clock",
                    description: Text(librarySegment == 0 ? "在小说、漫画、视频或音声详情页点击收藏即可加入书架" : "阅读章节或播放进度会自动保存在本机")
                )
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        if librarySegment == 1 {
                            HStack {
                                Spacer()
                                Button(role: .destructive) {
                                    parkStore.clearHistory()
                                } label: {
                                    Label("清空历史记录", systemImage: "trash")
                                        .font(.system(size: 12.5, weight: .medium))
                                }
                            }
                            .padding(.horizontal, 16)
                        }

                        ForEach(records) { rec in
                            Button {
                                selectedWork = rec.item
                            } label: {
                                HStack(spacing: 12) {
                                    if !rec.item.effectiveCover.isEmpty {
                                        ParkRemoteImageView(
                                            urlString: rec.item.effectiveCover,
                                            sourceKey: rec.item.sourceKey,
                                            headers: parkStore.imageHeaders(for: rec.item.sourceKey),
                                            decrypt: parkStore.imageDecrypt(for: rec.item.sourceKey),
                                            blurred: parkStore.coverBlurEnabled || rec.item.coverBlurred
                                        )
                                        .frame(width: 56, height: 74)
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    } else {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .fill(ParkTheme.wash)
                                            Image(systemName: rec.item.mediaKind == "novel" ? "book.closed.fill" : "headphones")
                                                .font(.system(size: 20))
                                                .foregroundStyle(ParkTheme.tint)
                                        }
                                        .frame(width: 56, height: 74)
                                    }

                                    VStack(alignment: .leading, spacing: 5) {
                                        HStack(spacing: 6) {
                                            Text(rec.item.sourceName)
                                                .font(.system(size: 10.5, weight: .semibold))
                                                .foregroundStyle(ParkTheme.tint)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(ParkTheme.wash, in: Capsule())
                                            if let code = rec.item.workCode, !code.isEmpty {
                                                Text(code)
                                                    .font(RelayFont.mono(11))
                                                    .foregroundStyle(Palette.textSecondary)
                                            }
                                        }
                                        Text(rec.item.title)
                                            .font(.system(size: 15, weight: .semibold))
                                            .foregroundStyle(Palette.textPrimary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        if let progress = rec.progressLabel ?? rec.lastChapterTitle, !progress.isEmpty {
                                            Text("进度：\(progress)")
                                                .font(.system(size: 12))
                                                .foregroundStyle(Palette.textSecondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(Palette.textTertiary)
                                }
                                .padding(12)
                                .cardSurface(radius: 16)
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 16)
                        }
                    }
                    .padding(.bottom, 28)
                }
            }
        }
    }
}

// MARK: - Editorial Novel List Row Card (Default Category Optimized!)

struct ParkNovelRowCard: View {
    let item: ParkWorkItem
    let onTap: () -> Void
    @Environment(ParkStore.self) private var parkStore

    var body: some View {
        let saved = parkStore.savedRecord(for: item)

        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(item.sourceName)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(ParkTheme.color(fromHex: item.sourceColor))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(ParkTheme.color(fromHex: item.sourceColor).opacity(0.12), in: Capsule())

                    if let cat = item.category, !cat.isEmpty {
                        Text(cat)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Palette.textSecondary)
                    }

                    if !item.authors.isEmpty {
                        Text("· " + item.authors.joined(separator: " / "))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    if let date = item.uploaded, !date.isEmpty {
                        Text(date)
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.textTertiary)
                    }
                }

                Text(item.title)
                    .font(RelayFont.display(17, weight: .semibold))
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(.system(size: 13.5))
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                if !item.tags.isEmpty || saved?.progressLabel != nil {
                    HStack(spacing: 6) {
                        if let prog = saved?.progressLabel {
                            Label(prog, systemImage: "bookmark.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(ParkTheme.accentGold)
                        }
                        ForEach(item.tags.prefix(4), id: \.self) { tag in
                            Text(parkStore.tagTranslator.translate(tag: tag, namespace: nil, sourceKey: item.sourceKey))
                                .font(.system(size: 11))
                                .foregroundStyle(Palette.textSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Palette.fieldFill, in: Capsule())
                        }
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface(radius: 18)
        }
        .buttonStyle(.pressable)
    }
}

// MARK: - Rich Media Grid Card (Comic / Video / ASMR / Game)

struct ParkMediaGridCard: View {
    let item: ParkWorkItem
    let onTap: () -> Void
    @Environment(ParkStore.self) private var parkStore

    private var coverHeight: CGFloat {
        if item.mediaKind == "video" { return 112 }
        return 210
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .bottomTrailing) {
                    if !item.effectiveCover.isEmpty {
                        ParkRemoteImageView(
                            urlString: item.effectiveCover,
                            fallbacks: Array(item.coverImages.dropFirst()),
                            sourceKey: item.sourceKey,
                            headers: parkStore.imageHeaders(for: item.sourceKey),
                            decrypt: parkStore.imageDecrypt(for: item.sourceKey),
                            blurred: parkStore.coverBlurEnabled || item.coverBlurred
                        )
                        .frame(maxWidth: .infinity)
                        .frame(height: coverHeight)
                        .clipped()
                    } else {
                        ZStack {
                            Palette.fieldFill
                            Image(systemName: fallbackIcon)
                                .font(.system(size: 28, weight: .medium))
                                .foregroundStyle(ParkTheme.tint.opacity(0.8))
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: coverHeight)
                    }

                    // Bottom-right duration / page count badge
                    if let badgeText = overlayMetricBadge {
                        Text(badgeText)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 3)
                            .background(.black.opacity(0.68), in: Capsule())
                            .padding(7)
                    }
                }
                .overlay(alignment: .topLeading) {
                    Text(item.sourceName)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(ParkTheme.color(fromHex: item.sourceColor).opacity(0.88), in: Capsule())
                        .padding(7)
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 6) {
                        if !item.editions.isEmpty {
                            Text(item.editions.first ?? "")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(ParkTheme.tint)
                        } else if !item.authors.isEmpty {
                            Text(item.authors.first ?? "")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Palette.textSecondary)
                                .lineLimit(1)
                        } else if !item.subtitle.isEmpty {
                            Text(item.subtitle)
                                .font(.system(size: 11.5))
                                .foregroundStyle(Palette.textSecondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        if let rating = item.rating, rating > 0 {
                            HStack(spacing: 2) {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(ParkTheme.accentGold)
                                Text(String(format: "%.1f", rating))
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Palette.textSecondary)
                            }
                        }
                    }
                }
                .padding(.horizontal, 4)
                .padding(.bottom, 6)
            }
            .padding(6)
            .cardSurface(radius: 18)
        }
        .buttonStyle(.pressable)
    }

    private var overlayMetricBadge: String? {
        if let dur = item.duration, !dur.isEmpty { return dur }
        if let pages = item.pages, pages > 0 { return "\(pages)P" }
        if let badge = item.badge, !badge.isEmpty { return badge }
        return nil
    }

    private var fallbackIcon: String {
        switch item.mediaKind {
        case "novel": return "book.closed.fill"
        case "voice": return "headphones"
        case "video": return "play.tv.fill"
        case "game": return "gamecontroller.fill"
        case "article": return "newspaper.fill"
        default: return "photo.on.rectangle"
        }
    }
}
