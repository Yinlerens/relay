import PhotosUI
import SwiftUI
import UIKit

struct ParkRankingsAndReverseView: View {
    var onSelectWork: (ParkWorkItem) -> Void

    @Environment(ParkStore.self) private var parkStore
    @State private var mode: Int = 0 // 0 = 榜单, 1 = 番号磁链资料, 2 = 以图反搜

    // Rankings state
    @State private var rankingSites: [ParkIndexEntry] = []
    @State private var selectedRankingSiteKey: String = ""
    @State private var boards: [ParkRankingSpec] = []
    @State private var selectedBoardKey: String = ""
    @State private var rankingItems: [ParkRankingItem] = []
    @State private var isLoadingRanking = false
    @State private var rankingError: String?

    // Metadata & Magnets state (JavBus / JavDB / DLsite / FANZA)
    @State private var metaQuery: String = ""
    @State private var metaCandidates: [ParkMetadataCandidate] = []
    @State private var isSearchingMeta = false
    @State private var selectedMetaCandidate: ParkMetadataCandidate?
    @State private var metaDetail: ParkMetadataDetail?
    @State private var metaMagnets: [ParkMagnetItem] = []
    @State private var isLoadingMetaDetail = false

    // Reverse Image Search state
    @State private var pickerItem: PhotosPickerItem?
    @State private var selectedImage: UIImage?
    @State private var selectedReverseKeys: Set<String> = ["trace_moe", "anime_trace", "iqdb", "ehentai_reverse", "avscan", "yandex"]
    @State private var reverseMatches: [ParkReverseMatch] = []
    @State private var reverseErrors: [ParkPluginError] = []
    @State private var isRunningReverse = false
    @State private var webSheetReq: ParkWebSheetRequest?

    var body: some View {
        VStack(spacing: 0) {
            Picker("工具模式", selection: $mode) {
                Text("热门榜单").tag(0)
                Text("番号·磁链").tag(1)
                Text("以图反搜").tag(2)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            switch mode {
            case 0:
                rankingsSection
            case 1:
                metadataMagnetsSection
            default:
                reverseImageSection
            }
        }
        .sheet(item: $selectedMetaCandidate) { cand in
            metadataDetailSheet(candidate: cand)
        }
        .sheet(item: $webSheetReq) { req in
            ParkSiteWebSheet(request: req) {}
        }
        .task {
            await prepareRankingSites()
        }
    }

    // MARK: - 1. Rankings Section

    private var rankingsSection: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(rankingSites) { site in
                            let active = selectedRankingSiteKey == site.key
                            Button {
                                selectRankingSite(site)
                            } label: {
                                Text(site.name)
                                    .font(.system(size: 13, weight: active ? .semibold : .medium))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundStyle(active ? .white : Palette.textPrimary)
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 7.5)
                                    .background(active ? ParkTheme.tint : Palette.surface, in: Capsule())
                                    .overlay(Capsule().stroke(active ? Color.clear : Palette.hairline, lineWidth: 0.7))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                }

                if boards.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(boards) { board in
                                let active = selectedBoardKey == board.key
                                Button {
                                    selectedBoardKey = board.key
                                    Task { await loadCurrentBoard() }
                                } label: {
                                    Text(board.label)
                                        .font(.system(size: 12.5, weight: active ? .semibold : .medium))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundStyle(active ? ParkTheme.tint : Palette.textSecondary)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6.5)
                                        .background(active ? ParkTheme.wash : Palette.fieldFill, in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }

                if isLoadingRanking {
                    ProgressView("正在拉取榜单…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 52)
                } else if let rankingError {
                    VStack(spacing: 12) {
                        Text(rankingError)
                            .font(.system(size: 13.5))
                            .foregroundStyle(Palette.textSecondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 24)
                        Button {
                            Task { await loadCurrentBoard() }
                        } label: {
                            Text("重试")
                                .font(.system(size: 13, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(ParkTheme.tint)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .background(ParkTheme.wash, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
                } else if rankingItems.isEmpty {
                    ContentUnavailableView(
                        "暂无榜单数据",
                        systemImage: "trophy",
                        description: Text("请切换其他站点或子榜单，或稍后重试")
                    )
                    .padding(.top, 36)
                } else {
                    LazyVStack(spacing: 12) {
                        ForEach(rankingItems) { rItem in
                            Button {
                                Haptics.selection()
                                parkStore.searchScope = .global
                                parkStore.executeSearch(keywordOverride: rItem.keyword)
                            } label: {
                                HStack(spacing: 12) {
                                    Text("\(rItem.rank)")
                                        .font(RelayFont.rounded(15, weight: .bold))
                                        .monospacedDigit()
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundStyle(rItem.rank <= 3 ? .white : Palette.textSecondary)
                                        .frame(minWidth: 30, minHeight: 28)
                                        .padding(.horizontal, 4)
                                        .background(
                                            rItem.rank <= 3 ? ParkTheme.tint : Palette.fieldFill,
                                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        )
                                        .layoutPriority(1)

                                    if !rItem.cover.isEmpty {
                                        ParkBoundedCoverView(
                                            urlString: rItem.cover,
                                            sourceKey: selectedRankingSiteKey,
                                            headers: parkStore.imageHeaders(for: selectedRankingSiteKey),
                                            blurred: parkStore.coverBlurEnabled,
                                            cornerRadius: 10
                                        )
                                        .frame(width: 58, height: 78)
                                    }

                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(rItem.title)
                                            .font(.system(size: 14.5, weight: .semibold))
                                            .foregroundStyle(Palette.textPrimary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        if !rItem.subtitle.isEmpty {
                                            Text(rItem.subtitle)
                                                .font(.system(size: 12))
                                                .foregroundStyle(Palette.textSecondary)
                                                .lineLimit(1)
                                        }
                                        Text("聚合检索资源 →")
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(ParkTheme.tint)
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(Palette.textTertiary)
                                        .fixedSize()
                                }
                                .padding(12)
                                .cardSurface(radius: 16)
                            }
                            .buttonStyle(.pressable)
                            .padding(.horizontal, 16)
                        }
                    }
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 100)
        }
    }

    private func prepareRankingSites() async {
        let candidates = parkStore.enabledSources.filter {
            $0.key.hasPrefix("catalog-") || ["jm", "nhentai", "hanime1", "missav", "kungal"].contains($0.key)
        }
        rankingSites = candidates
        if selectedRankingSiteKey.isEmpty, let first = candidates.first {
            selectRankingSite(first)
        }
    }

    private func selectRankingSite(_ site: ParkIndexEntry) {
        selectedRankingSiteKey = site.key
        boards = []
        rankingItems = []
        rankingError = nil
        isLoadingRanking = true
        Task {
            do {
                let mf = try await ParkJSRuntime.shared.manifest(for: site)
                boards = mf.rankings
                selectedBoardKey = mf.rankings.first?.key ?? ""
                await loadCurrentBoard()
            } catch {
                rankingError = error.localizedDescription
                isLoadingRanking = false
            }
        }
    }

    private func loadCurrentBoard() async {
        guard let site = parkStore.entry(for: selectedRankingSiteKey),
              let board = boards.first(where: { $0.key == selectedBoardKey }) else {
            isLoadingRanking = false
            return
        }
        isLoadingRanking = true
        rankingError = nil
        do {
            let res = try await parkStore.loadRankingBoard(entry: site, board: board, page: 1)
            rankingItems = res.items
        } catch {
            rankingError = error.localizedDescription
        }
        isLoadingRanking = false
    }

    // MARK: - 2. JAV / DLsite Metadata & Magnets Section

    private var metadataMagnetsSection: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                TextField("输入番号或作品名（JavBus / JavDB）", text: $metaQuery)
                    .textInputAutocapitalization(.characters)
                    .disableAutocorrection(true)
                    .font(.system(size: 14.5))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .background(Palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Palette.hairlineStrong, lineWidth: 0.7))
                    .onSubmit { runMetadataSearch() }

                Button {
                    runMetadataSearch()
                } label: {
                    Text("查磁链")
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .background(ParkTheme.tint, in: Capsule())
                }
                .buttonStyle(.pressable)
                .layoutPriority(1)
            }
            .padding(.horizontal, 16)

            if isSearchingMeta {
                Spacer()
                ProgressView("正在检索 JavBus / JavDB / 资料库…")
                Spacer()
            } else if metaCandidates.isEmpty {
                Spacer()
                ContentUnavailableView(
                    "作品资料与磁力链接",
                    systemImage: "link.icloud",
                    description: Text("输入番号即可检索演员、发行信息与高清磁力链接，并支持一键跳往在线视频源播放")
                )
                .padding(.bottom, 60)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(metaCandidates) { cand in
                            Button {
                                openMetadataCandidate(cand)
                            } label: {
                                HStack(spacing: 12) {
                                    if !cand.cover.isEmpty {
                                        ParkBoundedCoverView(
                                            urlString: cand.cover,
                                            sourceKey: cand.sourceKey,
                                            headers: parkStore.imageHeaders(for: cand.sourceKey),
                                            blurred: parkStore.coverBlurEnabled,
                                            cornerRadius: 10
                                        )
                                        .frame(width: 64, height: 86)
                                    }
                                    VStack(alignment: .leading, spacing: 6) {
                                        ParkFlowLayout(horizontalSpacing: 6, verticalSpacing: 5) {
                                            Text(cand.sourceName)
                                                .font(.system(size: 10.5, weight: .bold))
                                                .lineLimit(1)
                                                .fixedSize(horizontal: true, vertical: false)
                                                .foregroundStyle(ParkTheme.tint)
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 2.5)
                                                .background(ParkTheme.wash, in: Capsule())
                                            if !cand.code.isEmpty {
                                                Text(cand.code)
                                                    .font(RelayFont.mono(12, weight: .semibold))
                                                    .foregroundStyle(Palette.textPrimary)
                                                    .lineLimit(1)
                                                    .fixedSize(horizontal: true, vertical: false)
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)

                                        Text(cand.title)
                                            .font(.system(size: 14, weight: .medium))
                                            .foregroundStyle(Palette.textPrimary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(Palette.textTertiary)
                                        .fixedSize()
                                }
                                .padding(12)
                                .cardSurface(radius: 16)
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 16)
                        }
                    }
                    .padding(.bottom, 100)
                }
            }
        }
    }

    private func runMetadataSearch() {
        let q = metaQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        isSearchingMeta = true
        Task {
            metaCandidates = await parkStore.searchMetadata(keyword: q)
            isSearchingMeta = false
        }
    }

    private func openMetadataCandidate(_ cand: ParkMetadataCandidate) {
        selectedMetaCandidate = cand
        metaDetail = nil
        metaMagnets = []
        isLoadingMetaDetail = true
        Task {
            if let (detail, magnets) = try? await parkStore.loadMetadataDetailAndMagnets(candidate: cand) {
                metaDetail = detail
                metaMagnets = magnets
            }
            isLoadingMetaDetail = false
        }
    }

    private func metadataDetailSheet(candidate: ParkMetadataCandidate) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if isLoadingMetaDetail {
                        ProgressView("正在读取详情与磁链…")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 60)
                    } else if let detail = metaDetail {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack(alignment: .top, spacing: 14) {
                                if !detail.cover.isEmpty {
                                    ParkBoundedCoverView(
                                        urlString: detail.cover,
                                        sourceKey: candidate.sourceKey,
                                        headers: parkStore.imageHeaders(for: candidate.sourceKey),
                                        blurred: parkStore.coverBlurEnabled,
                                        cornerRadius: 12
                                    )
                                    .frame(width: 106, height: 146)
                                }
                                VStack(alignment: .leading, spacing: 7) {
                                    if !detail.code.isEmpty {
                                        Text(detail.code)
                                            .font(RelayFont.mono(15, weight: .bold))
                                            .foregroundStyle(ParkTheme.tint)
                                            .lineLimit(1)
                                    }
                                    Text(detail.title)
                                        .font(.system(size: 15.5, weight: .semibold))
                                        .foregroundStyle(Palette.textPrimary)
                                        .fixedSize(horizontal: false, vertical: true)
                                    if !detail.releaseDate.isEmpty {
                                        Text("发行：\(detail.releaseDate)")
                                            .font(.system(size: 12.5))
                                            .foregroundStyle(Palette.textSecondary)
                                    }
                                    if !detail.duration.isEmpty {
                                        Text("时长：\(detail.duration)")
                                            .font(.system(size: 12.5))
                                            .foregroundStyle(Palette.textSecondary)
                                    }
                                    if !detail.actors.isEmpty {
                                        Text("演员：\(detail.actors.joined(separator: "、"))")
                                            .font(.system(size: 12.5))
                                            .foregroundStyle(Palette.textSecondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }

                            Button {
                                let codeToSearch = detail.code.isEmpty ? candidate.title : detail.code
                                selectedMetaCandidate = nil
                                parkStore.selectedCategory = .video
                                parkStore.videoSubfilter = .jav
                                parkStore.searchScope = .category
                                parkStore.executeSearch(keywordOverride: codeToSearch)
                            } label: {
                                Label("聚合在线播放此番号", systemImage: "play.fill")
                                    .font(.system(size: 14, weight: .semibold))
                                    .lineLimit(1)
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .padding(.horizontal, 14)
                                    .background(ParkTheme.tint, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                            }
                            .buttonStyle(.pressable)
                        }
                        .padding(14)
                        .cardSurface(radius: 18)

                        if !metaMagnets.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("磁力链接 (\(metaMagnets.count))")
                                    .font(.system(size: 15, weight: .bold))
                                ForEach(metaMagnets) { mag in
                                    HStack(alignment: .center, spacing: 12) {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text(mag.name)
                                                .font(.system(size: 13.5, weight: .medium))
                                                .foregroundStyle(Palette.textPrimary)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)

                                            ParkFlowLayout(horizontalSpacing: 6, verticalSpacing: 5) {
                                                if !mag.size.isEmpty {
                                                    Text(mag.size)
                                                        .font(RelayFont.mono(11.5, weight: .medium))
                                                        .lineLimit(1)
                                                        .fixedSize(horizontal: true, vertical: false)
                                                        .foregroundStyle(ParkTheme.tint)
                                                        .padding(.horizontal, 7)
                                                        .padding(.vertical, 2)
                                                        .background(ParkTheme.wash, in: Capsule())
                                                }
                                                if !mag.date.isEmpty {
                                                    Text(mag.date)
                                                        .font(.system(size: 11.5))
                                                        .lineLimit(1)
                                                        .fixedSize(horizontal: true, vertical: false)
                                                        .foregroundStyle(Palette.textTertiary)
                                                }
                                                ForEach(Array(mag.tags.enumerated()), id: \.offset) { _, t in
                                                    Text(t)
                                                        .font(.system(size: 10.5, weight: .semibold))
                                                        .lineLimit(1)
                                                        .fixedSize(horizontal: true, vertical: false)
                                                        .foregroundStyle(ParkTheme.accentGold)
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 2)
                                                        .background(ParkTheme.accentGold.opacity(0.12), in: Capsule())
                                                }
                                            }
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)

                                        Button {
                                            UIPasteboard.general.string = mag.url
                                            Haptics.success()
                                            parkStore.onBanner?("已复制磁力链接", false)
                                        } label: {
                                            Text("复制")
                                                .font(.system(size: 12.5, weight: .semibold))
                                                .lineLimit(1)
                                                .fixedSize(horizontal: true, vertical: false)
                                                .foregroundStyle(ParkTheme.tint)
                                                .padding(.horizontal, 13)
                                                .padding(.vertical, 7)
                                                .background(ParkTheme.wash, in: Capsule())
                                        }
                                        .buttonStyle(.plain)
                                        .layoutPriority(1)
                                    }
                                    .padding(12)
                                    .cardSurface(radius: 14)
                                }
                            }
                        } else {
                            Text("暂未收录磁力链接，可点击上方按钮聚合搜索在线片源。")
                                .font(.system(size: 13))
                                .foregroundStyle(Palette.textSecondary)
                        }
                    }
                }
                .padding(16)
            }
            .navigationTitle(candidate.code.isEmpty ? candidate.sourceName : candidate.code)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { selectedMetaCandidate = nil }
                }
            }
        }
    }

    // MARK: - 3. Reverse Image Search Section

    private var reverseImageSection: some View {
        let reverseSources = parkStore.enabledSources.filter { $0.isReverseSearchOnly }
        let hasSelectedImage = selectedImage != nil

        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    PhotosPicker(selection: $pickerItem, matching: .images) {
                        HStack(spacing: 7) {
                            Image(systemName: "photo.badge.magnifyingglass")
                                .font(.system(size: 14, weight: .semibold))
                            Text(hasSelectedImage ? "更换截图" : "从相册选择截图识图")
                                .font(.system(size: 14, weight: .semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .padding(.horizontal, 14)
                        .background(ParkTheme.tint, in: Capsule())
                    }

                    if let img = selectedImage {
                        Button {
                            runReverseSearch(img)
                        } label: {
                            HStack(spacing: 6) {
                                if isRunningReverse {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "sparkle.magnifyingglass")
                                        .font(.system(size: 14, weight: .semibold))
                                }
                                Text(isRunningReverse ? "识图中…" : "开始反搜")
                                    .font(.system(size: 14, weight: .semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                            }
                            .foregroundStyle(ParkTheme.tint)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .padding(.horizontal, 14)
                            .background(ParkTheme.wash, in: Capsule())
                        }
                        .buttonStyle(.pressable)
                        .disabled(isRunningReverse || selectedReverseKeys.isEmpty)
                    }
                }
                .padding(.horizontal, 16)
                .onChange(of: pickerItem) { _, newItem in
                    guard let newItem else { return }
                    Task {
                        if let data = try? await newItem.loadTransferable(type: Data.self),
                           let uiImg = UIImage(data: data) {
                            selectedImage = uiImg
                            runReverseSearch(uiImg)
                        }
                    }
                }

                if let selectedImage {
                    Image(uiImage: selectedImage)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: 190)
                        .background(Palette.fieldFill)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .padding(.horizontal, 16)
                }

                // Multi-select reverse engines
                VStack(alignment: .leading, spacing: 8) {
                    Text("识图引擎（可多选：里番 trace.moe / 本子 IQDB·EH / JAV AVScan）")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(reverseSources) { svc in
                                let checked = selectedReverseKeys.contains(svc.key)
                                Button {
                                    if checked { selectedReverseKeys.remove(svc.key) }
                                    else { selectedReverseKeys.insert(svc.key) }
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 12))
                                        Text(svc.name)
                                            .font(.system(size: 12.5, weight: .medium))
                                            .lineLimit(1)
                                    }
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundStyle(checked ? ParkTheme.tint : Palette.textSecondary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(checked ? ParkTheme.wash : Palette.fieldFill, in: Capsule())
                                    .overlay(
                                        Capsule().stroke(checked ? ParkTheme.tint.opacity(0.35) : Color.clear, lineWidth: 0.7)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }

                if !reverseErrors.isEmpty && reverseMatches.isEmpty && !isRunningReverse {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("部分识图引擎返回异常", systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(ParkTheme.accentGold)
                        Text(reverseErrors.map(\.message).joined(separator: "；"))
                            .font(.system(size: 12.5))
                            .foregroundStyle(Palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .cardSurface(radius: 16)
                    .padding(.horizontal, 16)
                }

                ForEach(reverseMatches) { match in
                    HStack(alignment: .top, spacing: 12) {
                        if let imgURL = match.imageURL, !imgURL.isEmpty {
                            ParkBoundedCoverView(
                                urlString: imgURL,
                                sourceKey: match.sourceKey,
                                blurred: parkStore.coverBlurEnabled,
                                cornerRadius: 10
                            )
                            .frame(width: 72, height: 72)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            ParkFlowLayout(horizontalSpacing: 6, verticalSpacing: 5) {
                                Text(match.sourceName)
                                    .font(.system(size: 10.5, weight: .bold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundStyle(ParkTheme.tint)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(ParkTheme.wash, in: Capsule())
                                if let sim = match.similarity {
                                    Text(String(format: "%.1f%%", sim))
                                        .font(RelayFont.mono(11.5, weight: .semibold))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundStyle(sim >= 85 ? Palette.success : Palette.textSecondary)
                                }
                                if let ep = match.episode, !ep.isEmpty {
                                    Text("EP \(ep)")
                                        .font(.system(size: 11, weight: .medium))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundStyle(Palette.textSecondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            Text(match.title)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Palette.textPrimary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)

                            if !match.description.isEmpty {
                                Text(match.description)
                                    .font(.system(size: 12))
                                    .foregroundStyle(Palette.textSecondary)
                                    .lineLimit(2)
                            }

                            ParkFlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                                if let kw = match.keyword, !kw.isEmpty {
                                    Button {
                                        parkStore.searchScope = .global
                                        parkStore.executeSearch(keywordOverride: kw)
                                    } label: {
                                        Text("聚合搜此作品")
                                            .font(.system(size: 12, weight: .semibold))
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                            .foregroundStyle(ParkTheme.tint)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(ParkTheme.wash, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                                if let u = match.url, !u.isEmpty {
                                    Button {
                                        webSheetReq = ParkWebSheetRequest(
                                            title: match.sourceName,
                                            urlString: u,
                                            sourceKey: match.sourceKey,
                                            domains: []
                                        )
                                    } label: {
                                        Text("查看出处网页")
                                            .font(.system(size: 12, weight: .medium))
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                            .foregroundStyle(Palette.textSecondary)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(Palette.fieldFill, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(12)
                    .cardSurface(radius: 16)
                    .padding(.horizontal, 16)
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 100)
        }
    }

    private func runReverseSearch(_ image: UIImage) {
        isRunningReverse = true
        reverseMatches = []
        reverseErrors = []
        Task {
            let (m, errs) = await parkStore.performReverseImageSearch(image: image, selectedKeys: selectedReverseKeys)
            reverseMatches = m
            reverseErrors = errs
            isRunningReverse = false
        }
    }
}
