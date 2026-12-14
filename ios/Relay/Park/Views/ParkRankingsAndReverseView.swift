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
                                    .foregroundStyle(active ? .white : Palette.textPrimary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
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
                                        .font(.system(size: 12.5, weight: active ? .semibold : .regular))
                                        .foregroundStyle(active ? ParkTheme.tint : Palette.textSecondary)
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 5.5)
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
                        .padding(.vertical, 48)
                } else if let rankingError {
                    VStack(spacing: 10) {
                        Text(rankingError)
                            .font(.system(size: 13.5))
                            .foregroundStyle(Palette.textSecondary)
                        Button("重试") {
                            Task { await loadCurrentBoard() }
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(ParkTheme.tint)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(rankingItems) { rItem in
                            Button {
                                Haptics.selection()
                                parkStore.searchScope = .global
                                parkStore.executeSearch(keywordOverride: rItem.keyword)
                            } label: {
                                HStack(spacing: 12) {
                                    Text("\(rItem.rank)")
                                        .font(RelayFont.display(18, weight: .bold))
                                        .foregroundStyle(rItem.rank <= 3 ? ParkTheme.tint : Palette.textSecondary)
                                        .frame(width: 28)

                                    if !rItem.cover.isEmpty {
                                        ParkRemoteImageView(
                                            urlString: rItem.cover,
                                            sourceKey: selectedRankingSiteKey,
                                            headers: parkStore.imageHeaders(for: selectedRankingSiteKey),
                                            blurred: parkStore.coverBlurEnabled
                                        )
                                        .frame(width: 58, height: 76)
                                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    }

                                    VStack(alignment: .leading, spacing: 4) {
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
                                        Text("点击聚合检索资源 →")
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(ParkTheme.tint)
                                    }
                                    Spacer()
                                }
                                .padding(11)
                                .cardSurface(radius: 16)
                            }
                            .buttonStyle(.pressable)
                            .padding(.horizontal, 16)
                        }
                    }
                }
            }
            .padding(.bottom, 30)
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
                TextField("输入番号或作品名（如 JavBus / JavDB 查磁链）", text: $metaQuery)
                    .textInputAutocapitalization(.characters)
                    .disableAutocorrection(true)
                    .font(.system(size: 14.5))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Palette.hairlineStrong, lineWidth: 0.7))
                    .onSubmit { runMetadataSearch() }

                Button {
                    runMetadataSearch()
                } label: {
                    Text("查磁链")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(ParkTheme.tint, in: Capsule())
                }
                .buttonStyle(.pressable)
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
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(metaCandidates) { cand in
                            Button {
                                openMetadataCandidate(cand)
                            } label: {
                                HStack(spacing: 12) {
                                    if !cand.cover.isEmpty {
                                        ParkRemoteImageView(
                                            urlString: cand.cover,
                                            sourceKey: cand.sourceKey,
                                            headers: parkStore.imageHeaders(for: cand.sourceKey),
                                            blurred: parkStore.coverBlurEnabled
                                        )
                                        .frame(width: 64, height: 84)
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    }
                                    VStack(alignment: .leading, spacing: 5) {
                                        HStack(spacing: 6) {
                                            Text(cand.sourceName)
                                                .font(.system(size: 10.5, weight: .bold))
                                                .foregroundStyle(ParkTheme.tint)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(ParkTheme.wash, in: Capsule())
                                            if !cand.code.isEmpty {
                                                Text(cand.code)
                                                    .font(RelayFont.mono(12, weight: .semibold))
                                                    .foregroundStyle(Palette.textPrimary)
                                            }
                                        }
                                        Text(cand.title)
                                            .font(.system(size: 14, weight: .medium))
                                            .foregroundStyle(Palette.textPrimary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 12))
                                        .foregroundStyle(Palette.textTertiary)
                                }
                                .padding(12)
                                .cardSurface(radius: 16)
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 16)
                        }
                    }
                    .padding(.bottom, 24)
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
                        HStack(alignment: .top, spacing: 14) {
                            if !detail.cover.isEmpty {
                                ParkRemoteImageView(
                                    urlString: detail.cover,
                                    sourceKey: candidate.sourceKey,
                                    headers: parkStore.imageHeaders(for: candidate.sourceKey),
                                    blurred: parkStore.coverBlurEnabled
                                )
                                .frame(width: 110, height: 150)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            VStack(alignment: .leading, spacing: 6) {
                                if !detail.code.isEmpty {
                                    Text(detail.code)
                                        .font(RelayFont.mono(15, weight: .bold))
                                        .foregroundStyle(ParkTheme.tint)
                                }
                                Text(detail.title)
                                    .font(.system(size: 15.5, weight: .semibold))
                                    .foregroundStyle(Palette.textPrimary)
                                if !detail.releaseDate.isEmpty {
                                    Text("发行：\(detail.releaseDate)")
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(Palette.textSecondary)
                                }
                                if !detail.actors.isEmpty {
                                    Text("演员：\(detail.actors.joined(separator: "、"))")
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(Palette.textSecondary)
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
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(ParkTheme.tint, in: Capsule())
                                }
                                .padding(.top, 4)
                            }
                        }

                        if !metaMagnets.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("磁力链接 (\(metaMagnets.count))")
                                    .font(.system(size: 15, weight: .bold))
                                ForEach(metaMagnets) { mag in
                                    HStack {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(mag.name)
                                                .font(.system(size: 13.5, weight: .medium))
                                                .foregroundStyle(Palette.textPrimary)
                                                .lineLimit(2)
                                            HStack(spacing: 8) {
                                                if !mag.size.isEmpty {
                                                    Text(mag.size)
                                                        .font(RelayFont.mono(11.5))
                                                        .foregroundStyle(ParkTheme.tint)
                                                }
                                                if !mag.date.isEmpty {
                                                    Text(mag.date)
                                                        .font(.system(size: 11.5))
                                                        .foregroundStyle(Palette.textTertiary)
                                                }
                                                ForEach(mag.tags, id: \.self) { t in
                                                    Text(t)
                                                        .font(.system(size: 10.5, weight: .semibold))
                                                        .foregroundStyle(ParkTheme.accentGold)
                                                }
                                            }
                                        }
                                        Spacer()
                                        Button {
                                            UIPasteboard.general.string = mag.url
                                            Haptics.success()
                                            parkStore.onBanner?("已复制磁力链接", false)
                                        } label: {
                                            Text("复制")
                                                .font(.system(size: 12.5, weight: .semibold))
                                                .foregroundStyle(ParkTheme.tint)
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 6)
                                                .background(ParkTheme.wash, in: Capsule())
                                        }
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
                HStack(spacing: 12) {
                    PhotosPicker(selection: $pickerItem, matching: .images) {
                        HStack(spacing: 8) {
                            Image(systemName: "photo.badge.magnifyingglass")
                            Text(hasSelectedImage ? "更换截图" : "从相册选择截图识图")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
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
                                }
                                Text("开始反搜")
                                    .font(.system(size: 14, weight: .semibold))
                            }
                            .foregroundStyle(ParkTheme.tint)
                            .padding(.horizontal, 15)
                            .padding(.vertical, 11)
                            .background(ParkTheme.wash, in: Capsule())
                        }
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
                        .frame(maxHeight: 180)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .padding(.horizontal, 16)
                }

                // Multi-select reverse engines
                VStack(alignment: .leading, spacing: 8) {
                    Text("识图引擎（可多选：里番 trace.moe / 本子 IQDB·EH / JAV AVScan）")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Palette.textSecondary)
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
                                    }
                                    .foregroundStyle(checked ? ParkTheme.tint : Palette.textSecondary)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .background(checked ? ParkTheme.wash : Palette.fieldFill, in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }

                ForEach(reverseMatches) { match in
                    HStack(spacing: 12) {
                        if let imgURL = match.imageURL, !imgURL.isEmpty {
                            ParkRemoteImageView(
                                urlString: imgURL,
                                sourceKey: match.sourceKey,
                                blurred: parkStore.coverBlurEnabled
                            )
                            .frame(width: 68, height: 68)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }

                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 6) {
                                Text(match.sourceName)
                                    .font(.system(size: 10.5, weight: .bold))
                                    .foregroundStyle(ParkTheme.tint)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(ParkTheme.wash, in: Capsule())
                                if let sim = match.similarity {
                                    Text(String(format: "%.1f%%", sim))
                                        .font(RelayFont.mono(11.5, weight: .semibold))
                                        .foregroundStyle(sim >= 85 ? Palette.success : Palette.textSecondary)
                                }
                                if let ep = match.episode {
                                    Text("EP \(ep)")
                                        .font(.system(size: 11))
                                        .foregroundStyle(Palette.textSecondary)
                                }
                            }

                            Text(match.title)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Palette.textPrimary)
                                .lineLimit(2)

                            if !match.description.isEmpty {
                                Text(match.description)
                                    .font(.system(size: 12))
                                    .foregroundStyle(Palette.textSecondary)
                                    .lineLimit(2)
                            }

                            HStack(spacing: 12) {
                                if let kw = match.keyword, !kw.isEmpty {
                                    Button("聚合搜此作品") {
                                        parkStore.searchScope = .global
                                        parkStore.executeSearch(keywordOverride: kw)
                                    }
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(ParkTheme.tint)
                                }
                                if let u = match.url, !u.isEmpty {
                                    Button("查看出处网页") {
                                        webSheetReq = ParkWebSheetRequest(
                                            title: match.sourceName,
                                            urlString: u,
                                            sourceKey: match.sourceKey,
                                            domains: []
                                        )
                                    }
                                    .font(.system(size: 12))
                                    .foregroundStyle(Palette.textSecondary)
                                }
                            }
                        }
                        Spacer()
                    }
                    .padding(12)
                    .cardSurface(radius: 16)
                    .padding(.horizontal, 16)
                }
            }
            .padding(.bottom, 28)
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
