import SwiftUI
import UIKit

struct ParkChapterLaunchContext: Identifiable, Hashable, Sendable {
    var id: String { "\(chapter.id)" }
    var chapter: ParkChapter
    var allChapters: [ParkChapter]
}

struct ParkVideoLaunchContext: Identifiable, Hashable, Sendable {
    var id: String { "\(episodeId)" }
    var episodeId: String
    var title: String
}

struct ParkWorkDetailView: View {
    let initialItem: ParkWorkItem

    @Environment(\.dismiss) private var dismiss
    @Environment(ParkStore.self) private var parkStore
    @State private var detail: ParkWorkDetail?
    @State private var isLoading = true
    @State private var loadError: ParkPluginError?
    @State private var unblurCoverOverride = false
    @State private var chaptersReversed = false
    @State private var expandedTagGroupIds: Set<String> = []

    // Media consumer fullScreenCovers / sheets
    @State private var novelLaunch: ParkChapterLaunchContext?
    @State private var comicLaunch: ParkChapterLaunchContext?
    @State private var videoLaunch: ParkVideoLaunchContext?
    @State private var showVoiceBrowser = false
    @State private var webSheetRequest: ParkWebSheetRequest?
    @State private var showCommentsSheet = false
    @State private var preResolvedVideo: ParkPreResolvedVideoStreams?
    @State private var prewarmTask: Task<Void, Never>?

    // Game resources state
    @State private var gameResources: [ParkGameResource] = []
    @State private var isLoadingGameResources = false
    @State private var resolvedGameLinks: [String: ParkResolvedGameLink] = [:]
    @State private var resolvingChannelId: String?

    var body: some View {
        let currentItem = detail?.item ?? initialItem
        let isFav = parkStore.isFavorite(currentItem)

        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerCard(item: currentItem, isFavorite: isFav)

                if isLoading {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在解析作品详情与目录…")
                            .font(.system(size: 13.5))
                            .foregroundStyle(Palette.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                } else if let err = loadError {
                    errorRecoverySection(error: err)
                } else if let detail {
                    primaryActionBar(detail: detail, isFavorite: isFav)

                    if !detail.description.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("简介")
                                .font(.system(size: 14.5, weight: .bold))
                                .foregroundStyle(Palette.textPrimary)
                            Text(detail.description)
                                .font(.system(size: 14))
                                .lineSpacing(4)
                                .foregroundStyle(Palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .cardSurface(radius: 16)
                    }

                    // Rich Article Blocks (`51吃瓜` / `黑料网` / `每日大赛`)
                    if !detail.blocks.isEmpty {
                        articleBlocksSection(detail: detail)
                    }

                    // Game Download Resources (`鲲 Galgame` / `GalgameX` / `睡时` / `次元茶馆`)
                    if currentItem.mediaKind == "game" {
                        gameResourcesSection(detail: detail)
                    }

                    // Translated Tag Groups
                    if !detail.tagGroups.isEmpty {
                        tagGroupsSection(detail: detail)
                    }

                    // Chapters / Episodes List
                    if currentItem.mediaKind != "game" && currentItem.mediaKind != "article" && detail.voiceRoot == nil {
                        chaptersSection(detail: detail)
                    }

                    // Related works
                    if !detail.related.isEmpty {
                        relatedWorksSection(items: detail.related, title: "相关推荐")
                    }
                    ForEach(detail.relatedSections) { sec in
                        if !sec.items.isEmpty {
                            relatedWorksSection(items: sec.items, title: sec.title)
                        }
                    }
                }
            }
            .padding(16)
            .padding(.bottom, 56)
        }
        .background(Palette.canvas.ignoresSafeArea())
        .navigationTitle(currentItem.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if let detail, detail.commentsCount != nil || ParkJSRuntime.shared.cachedManifest(for: currentItem.sourceKey)?.capabilities.comments == true {
                    Button {
                        showCommentsSheet = true
                    } label: {
                        Image(systemName: "bubble.left.and.bubble.right")
                    }
                }

                Button {
                    parkStore.toggleFavorite(currentItem)
                } label: {
                    Image(systemName: isFav ? "bookmark.fill" : "bookmark")
                        .foregroundStyle(isFav ? ParkTheme.tint : Palette.textPrimary)
                }
            }
        }
        .fullScreenCover(item: $novelLaunch) { ctx in
            ParkNovelReaderView(
                workItem: detail?.item ?? initialItem,
                initialChapter: ctx.chapter,
                allChapters: ctx.allChapters
            )
        }
        .fullScreenCover(item: $comicLaunch) { ctx in
            ParkComicReaderView(
                workItem: detail?.item ?? initialItem,
                initialChapter: ctx.chapter,
                allChapters: ctx.allChapters
            )
        }
        .fullScreenCover(item: $videoLaunch) { ctx in
            ParkVideoPlayerView(
                workItem: detail?.item ?? initialItem,
                episodeId: ctx.episodeId,
                episodeTitle: ctx.title,
                preResolvedStreams: cachedPreResolvedStreams(for: ctx.episodeId)
            )
        }
        .sheet(isPresented: $showVoiceBrowser) {
            if let detail {
                ParkVoicePlayerView(workDetail: detail)
            }
        }
        .sheet(item: $webSheetRequest) { req in
            ParkSiteWebSheet(request: req) {
                Task { await fetchDetail() }
            }
        }
        .sheet(isPresented: $showCommentsSheet) {
            ParkCommentsSheet(sourceKey: currentItem.sourceKey, workId: currentItem.workId)
        }
        .task(id: initialItem.id) {
            await fetchDetail()
        }
        .onDisappear {
            handleOnDisappear()
        }
    }

    // MARK: - Header Card

    private func headerCard(item: ParkWorkItem, isFavorite: Bool) -> some View {
        let shouldBlur = (parkStore.coverBlurEnabled || item.coverBlurred) && !unblurCoverOverride

        return HStack(alignment: .top, spacing: 14) {
            ParkBoundedCoverView(
                urlString: item.effectiveCover,
                fallbacks: Array(item.coverImages.dropFirst()),
                sourceKey: item.sourceKey,
                headers: parkStore.imageHeaders(for: item.sourceKey),
                decrypt: parkStore.imageDecrypt(for: item.sourceKey),
                blurred: shouldBlur,
                fallbackSymbol: item.mediaKind == "novel" ? "book.closed.fill" : "headphones",
                fallbackCaption: item.sourceName,
                cornerRadius: 14
            )
            .frame(width: 104, height: 146)
            .onTapGesture {
                if parkStore.coverBlurEnabled || item.coverBlurred {
                    Haptics.selection()
                    unblurCoverOverride.toggle()
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                // Source badge & copyable work code flow-wrapped so narrow screens never crush them
                ParkFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                    Text(item.sourceName)
                        .font(.system(size: 11, weight: .bold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(ParkTheme.color(fromHex: item.sourceColor), in: Capsule())

                    if let code = item.workCode, !code.isEmpty {
                        Button {
                            UIPasteboard.general.string = code
                            Haptics.success()
                            parkStore.onBanner?("已复制编号 \(code)", false)
                        } label: {
                            HStack(spacing: 4) {
                                Text(code)
                                    .font(RelayFont.mono(11.5, weight: .semibold))
                                    .lineLimit(1)
                                Image(systemName: "doc.on.doc")
                                    .font(.system(size: 10))
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(Palette.textPrimary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Palette.fieldFill, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(item.title)
                    .font(RelayFont.display(17.5, weight: .bold))
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)

                if !item.authors.isEmpty {
                    Text("作者：" + item.authors.joined(separator: "、"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // Meta chips flow-wrapped so pages / duration / size / date never stack vertically
                let hasMeta = (item.pages ?? 0) > 0
                    || !(item.duration ?? "").isEmpty
                    || !(item.uploaded ?? "").isEmpty
                    || !(detail?.size ?? "").isEmpty
                if hasMeta {
                    ParkFlowLayout(horizontalSpacing: 8, verticalSpacing: 5) {
                        if let pages = item.pages, pages > 0 {
                            Label("\(pages) 页", systemImage: "doc.richtext")
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        if let dur = item.duration, !dur.isEmpty {
                            Label(dur, systemImage: "clock")
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        if let size = detail?.size, !size.isEmpty {
                            Label(size, systemImage: "internaldrive")
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        if let date = item.uploaded, !date.isEmpty {
                            Text(date)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Palette.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(radius: 20)
    }

    // MARK: - Primary Action Bar

    private func primaryActionBar(detail: ParkWorkDetail, isFavorite: Bool) -> some View {
        let saved = parkStore.savedRecord(for: detail.item)
        let chapters = detail.effectiveChapters
        let resumeChapter: ParkChapter = {
            if let lastId = saved?.lastChapterId, let hit = chapters.first(where: { $0.id == lastId }) {
                return hit
            }
            return chapters.first ?? ParkChapter(id: detail.singleChapterId, title: "正篇")
        }()
        let supportsComments = detail.commentsCount != nil
            || ParkJSRuntime.shared.cachedManifest(for: detail.item.sourceKey)?.capabilities.comments == true

        return VStack(spacing: 10) {
            Button {
                launchPrimaryConsumer(detail: detail, targetChapter: resumeChapter)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: primaryButtonIcon(for: detail))
                        .font(.system(size: 15, weight: .semibold))
                        .fixedSize()
                    Text(primaryButtonTitle(for: detail, saved: saved))
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 48)
                .padding(.horizontal, 16)
                .background(ParkTheme.tint, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.pressable)

            HStack(spacing: 10) {
                Button {
                    Haptics.selection()
                    parkStore.toggleFavorite(detail.item)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isFavorite ? "bookmark.fill" : "bookmark")
                            .font(.system(size: 13.5, weight: .semibold))
                        Text(isFavorite ? "已收藏" : "加入书架")
                            .font(.system(size: 13.5, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .foregroundStyle(isFavorite ? ParkTheme.tint : Palette.textPrimary)
                    .frame(maxWidth: .infinity, minHeight: 42)
                    .padding(.horizontal, 10)
                    .background(isFavorite ? ParkTheme.wash : Palette.surface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .stroke(isFavorite ? ParkTheme.tint.opacity(0.35) : Palette.hairlineStrong, lineWidth: 0.7)
                    )
                }
                .buttonStyle(.pressable)

                if supportsComments {
                    Button {
                        showCommentsSheet = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "bubble.left.and.bubble.right")
                                .font(.system(size: 13.5, weight: .semibold))
                            Text(detail.commentsCount.map { "评论 (\($0))" } ?? "评论")
                                .font(.system(size: 13.5, weight: .semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .foregroundStyle(Palette.textPrimary)
                        .frame(maxWidth: .infinity, minHeight: 42)
                        .padding(.horizontal, 10)
                        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .stroke(Palette.hairlineStrong, lineWidth: 0.7)
                        )
                    }
                    .buttonStyle(.pressable)
                }

                if let webURL = detail.url, !webURL.isEmpty {
                    Button {
                        let mf = ParkJSRuntime.shared.cachedManifest(for: detail.item.sourceKey)
                        webSheetRequest = ParkWebSheetRequest(
                            title: detail.item.sourceName,
                            urlString: webURL,
                            sourceKey: detail.item.sourceKey,
                            domains: mf?.domains ?? []
                        )
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "globe")
                                .font(.system(size: 13.5, weight: .semibold))
                            Text("原站")
                                .font(.system(size: 13.5, weight: .semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .foregroundStyle(Palette.textPrimary)
                        .frame(maxWidth: .infinity, minHeight: 42)
                        .padding(.horizontal, 10)
                        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .stroke(Palette.hairlineStrong, lineWidth: 0.7)
                        )
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel("原站内置网页")
                }
            }
        }
    }

    private func primaryButtonIcon(for detail: ParkWorkDetail) -> String {
        if detail.voiceRoot != nil || detail.item.mediaKind == "voice" { return "headphones" }
        switch detail.item.mediaKind {
        case "novel": return "book.fill"
        case "video": return "play.fill"
        case "game": return "arrow.down.circle.fill"
        case "article": return "text.below.photo.fill"
        default: return "book.pages.fill"
        }
    }

    private func primaryButtonTitle(for detail: ParkWorkDetail, saved: ParkSavedRecord?) -> String {
        if detail.voiceRoot != nil || detail.item.mediaKind == "voice" {
            return "打开音声目录与字幕播放器"
        }
        switch detail.item.mediaKind {
        case "novel":
            if let last = saved?.lastChapterTitle, !last.isEmpty { return "继续阅读 · \(last)" }
            return "开始阅读小说"
        case "video":
            if let last = saved?.lastChapterTitle, !last.isEmpty { return "继续播放 · \(last)" }
            return "立即播放视频"
        case "game":
            let mf = ParkJSRuntime.shared.cachedManifest(for: detail.item.sourceKey)
            return mf?.capabilities.onlineGame == true ? "在内置浏览器开始游戏" : "查看网盘与下载资源"
        case "article":
            return "向下浏览图文与视频"
        default:
            if let last = saved?.lastChapterTitle, !last.isEmpty { return "继续阅读 · \(last)" }
            return "开始阅读漫画/图集"
        }
    }

    private func launchPrimaryConsumer(detail: ParkWorkDetail, targetChapter: ParkChapter) {
        Haptics.selection()
        if detail.voiceRoot != nil || detail.item.mediaKind == "voice" {
            let mf = ParkJSRuntime.shared.cachedManifest(for: detail.item.sourceKey)
            if mf?.capabilities.voiceDirectory == true {
                showVoiceBrowser = true
            } else {
                launchVideo(episodeId: targetChapter.id, title: detail.item.title, sourceKey: detail.item.sourceKey)
            }
            return
        }

        switch detail.item.mediaKind {
        case "novel":
            novelLaunch = ParkChapterLaunchContext(chapter: targetChapter, allChapters: detail.effectiveChapters)
        case "video":
            launchVideo(episodeId: targetChapter.id, title: targetChapter.title, sourceKey: detail.item.sourceKey)
        case "game":
            let mf = ParkJSRuntime.shared.cachedManifest(for: detail.item.sourceKey)
            if mf?.capabilities.onlineGame == true {
                Task {
                    if let target = try? await parkStore.loadOnlineGame(sourceKey: detail.item.sourceKey, workId: detail.item.workId) {
                        webSheetRequest = ParkWebSheetRequest(
                            title: detail.item.title,
                            urlString: target.url,
                            sourceKey: detail.item.sourceKey,
                            domains: target.navigationDomains
                        )
                    }
                }
            } else if gameResources.isEmpty {
                Task { await fetchGameResources(for: detail) }
            }
        case "article":
            if let firstVid = detail.blocks.first(where: { $0.type == "video" && $0.videoId != nil }),
               let vid = firstVid.videoId {
                launchVideo(episodeId: vid, title: detail.item.title, sourceKey: detail.item.sourceKey)
            }
        default:
            comicLaunch = ParkChapterLaunchContext(chapter: targetChapter, allChapters: detail.effectiveChapters)
        }
    }

    // MARK: - Article Mixed Content (`51吃瓜` / `黑料网` / `每日大赛`)

    private func articleBlocksSection(detail: ParkWorkDetail) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("图文正文")
                .font(.system(size: 15, weight: .bold))

            ForEach(detail.blocks) { block in
                switch block.type {
                case "text":
                    if let text = block.text, !text.isEmpty {
                        Text(text)
                            .font(.system(size: 15))
                            .lineSpacing(5)
                            .foregroundStyle(Palette.textPrimary)
                            .textSelection(.enabled)
                    }
                case "image":
                    if let url = block.url, !url.isEmpty {
                        ParkRemoteImageView(
                            urlString: url,
                            sourceKey: detail.item.sourceKey,
                            headers: parkStore.imageHeaders(for: detail.item.sourceKey),
                            decrypt: parkStore.imageDecrypt(for: detail.item.sourceKey),
                            contentMode: .fit,
                            blurred: parkStore.coverBlurEnabled
                        )
                        .frame(maxWidth: .infinity, minHeight: 180)
                        .background(Palette.fieldFill)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                case "video":
                    if let vid = block.videoId {
                        Button {
                            launchVideo(episodeId: vid, title: detail.item.title, sourceKey: detail.item.sourceKey)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "play.circle.fill")
                                    .font(.system(size: 32))
                                    .foregroundStyle(ParkTheme.tint)
                                    .fixedSize()
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("点击播放内嵌视频")
                                        .font(.system(size: 14.5, weight: .semibold))
                                        .foregroundStyle(Palette.textPrimary)
                                        .lineLimit(1)
                                    Text("支持全屏横屏与进度条拖动")
                                        .font(.system(size: 12))
                                        .foregroundStyle(Palette.textSecondary)
                                        .lineLimit(2)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(14)
                            .cardSurface(radius: 16)
                        }
                        .buttonStyle(.pressable)
                    }
                default:
                    EmptyView()
                }
            }
        }
    }

    // MARK: - Game Download Resources (`鲲 Galgame` / `GalgameX` / `睡时` / `次元茶馆`)

    private func gameResourcesSection(detail: ParkWorkDetail) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("下载渠道与网盘提取码")
                    .font(.system(size: 15, weight: .bold))
                Spacer()
                if isLoadingGameResources {
                    ProgressView().controlSize(.small)
                }
            }

            if gameResources.isEmpty && !isLoadingGameResources {
                Text("当前站点未返回独立网盘列表，可点击右上角地球按钮打开原站网页查看。")
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.textSecondary)
            }

            ForEach(gameResources) { res in
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(res.title.isEmpty ? "资源包" : res.title)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(Palette.textPrimary)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if !(res.version ?? "").isEmpty || !(res.size ?? "").isEmpty {
                            ParkFlowLayout(horizontalSpacing: 8, verticalSpacing: 6) {
                                if let ver = res.version, !ver.isEmpty {
                                    Text("v\(ver)")
                                        .font(RelayFont.mono(11.5, weight: .medium))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundStyle(ParkTheme.tint)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2.5)
                                        .background(ParkTheme.wash, in: Capsule())
                                }
                                if let size = res.size, !size.isEmpty {
                                    Text(size)
                                        .font(RelayFont.mono(11.5))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundStyle(Palette.textSecondary)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2.5)
                                        .background(Palette.fieldFill, in: Capsule())
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    ForEach(res.channels) { ch in
                        let mapKey = "\(res.id)::\(ch.id)"
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                Label(ch.label, systemImage: ch.kind == "direct" ? "arrow.down.doc.fill" : "externaldrive.fill.badge.icloud")
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(Palette.textPrimary)
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                Button {
                                    resolveGameChannel(detail: detail, resource: res, channel: ch)
                                } label: {
                                    if resolvingChannelId == mapKey {
                                        ProgressView().controlSize(.small)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 6)
                                    } else {
                                        Text(ch.requiresReply ? "回复提取" : "获取链接")
                                            .font(.system(size: 12.5, weight: .semibold))
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 7)
                                            .background(ParkTheme.tint, in: Capsule())
                                    }
                                }
                                .buttonStyle(.plain)
                                .layoutPriority(1)
                            }

                            if let resolved = resolvedGameLinks[mapKey] {
                                VStack(alignment: .leading, spacing: 8) {
                                    ForEach(Array(resolved.urls.enumerated()), id: \.offset) { _, linkURL in
                                        HStack(spacing: 8) {
                                            Text(linkURL)
                                                .font(RelayFont.mono(11.5))
                                                .foregroundStyle(ParkTheme.tint)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                                .frame(maxWidth: .infinity, alignment: .leading)

                                            Button {
                                                UIPasteboard.general.string = linkURL
                                                Haptics.success()
                                                parkStore.onBanner?("已复制下载链接", false)
                                            } label: {
                                                Text("复制")
                                                    .font(.system(size: 11.5, weight: .semibold))
                                                    .lineLimit(1)
                                                    .fixedSize(horizontal: true, vertical: false)
                                                    .foregroundStyle(ParkTheme.tint)
                                                    .padding(.horizontal, 9)
                                                    .padding(.vertical, 4.5)
                                                    .background(ParkTheme.wash, in: Capsule())
                                            }
                                            .buttonStyle(.plain)
                                            .layoutPriority(1)

                                            if let openURL = URL(string: linkURL) {
                                                Link(destination: openURL) {
                                                    Text("打开")
                                                        .font(.system(size: 11.5, weight: .semibold))
                                                        .lineLimit(1)
                                                        .fixedSize(horizontal: true, vertical: false)
                                                        .foregroundStyle(Palette.textPrimary)
                                                        .padding(.horizontal, 9)
                                                        .padding(.vertical, 4.5)
                                                        .background(Palette.surface, in: Capsule())
                                                }
                                                .layoutPriority(1)
                                            }
                                        }
                                    }

                                    if !resolved.extractionCode.isEmpty || !resolved.archivePassword.isEmpty {
                                        ParkFlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                                            if !resolved.extractionCode.isEmpty {
                                                Button {
                                                    UIPasteboard.general.string = resolved.extractionCode
                                                    Haptics.success()
                                                    parkStore.onBanner?("已复制提取码: \(resolved.extractionCode)", false)
                                                } label: {
                                                    Label("提取码：\(resolved.extractionCode)", systemImage: "doc.on.doc")
                                                        .font(.system(size: 12, weight: .semibold))
                                                        .lineLimit(1)
                                                        .foregroundStyle(ParkTheme.accentGold)
                                                        .padding(.horizontal, 10)
                                                        .padding(.vertical, 5.5)
                                                        .background(ParkTheme.accentGold.opacity(0.12), in: Capsule())
                                                }
                                                .buttonStyle(.plain)
                                            }
                                            if !resolved.archivePassword.isEmpty {
                                                Button {
                                                    UIPasteboard.general.string = resolved.archivePassword
                                                    Haptics.success()
                                                    parkStore.onBanner?("已复制解压密码: \(resolved.archivePassword)", false)
                                                } label: {
                                                    Label("解压密码：\(resolved.archivePassword)", systemImage: "key.fill")
                                                        .font(.system(size: 12, weight: .semibold))
                                                        .lineLimit(1)
                                                        .foregroundStyle(Palette.success)
                                                        .padding(.horizontal, 10)
                                                        .padding(.vertical, 5.5)
                                                        .background(Palette.success.opacity(0.12), in: Capsule())
                                                }
                                                .buttonStyle(.plain)
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                                .padding(10)
                                .background(Palette.fieldFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                        }
                        .padding(11)
                        .background(Palette.canvas, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
                .padding(14)
                .cardSurface(radius: 16)
            }
        }
    }

    // MARK: - Translated Tag Groups (Adaptive Wrapping Flow Layout)

    private func tagGroupsSection(detail: ParkWorkDetail) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(detail.tagGroups) { group in
                let isExpanded = expandedTagGroupIds.contains(group.id)
                let collapseLimit = 20
                let visibleTags = isExpanded ? group.tags : Array(group.tags.prefix(collapseLimit))

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(group.label)
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundStyle(Palette.textSecondary)
                        Spacer()
                        if group.tags.count > collapseLimit {
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    if isExpanded {
                                        expandedTagGroupIds.remove(group.id)
                                    } else {
                                        expandedTagGroupIds.insert(group.id)
                                    }
                                }
                            } label: {
                                Text(isExpanded ? "收起" : "展开全部 (\(group.tags.count))")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundStyle(ParkTheme.tint)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    ParkFlowLayout(horizontalSpacing: 7, verticalSpacing: 8) {
                        ForEach(visibleTags) { tag in
                            Button {
                                Haptics.selection()
                                parkStore.selectedSourceKey = detail.item.sourceKey
                                parkStore.searchScope = .currentSite
                                parkStore.executeSearch(
                                    keywordOverride: tag.keyword,
                                    filtersOverride: tag.filters,
                                    forceSiteKey: detail.item.sourceKey
                                )
                                dismiss()
                            } label: {
                                HStack(spacing: 4) {
                                    Text(tag.displayName)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    if let cnt = tag.count, cnt > 0 {
                                        Text("\(cnt)")
                                            .font(.system(size: 10.5))
                                            .monospacedDigit()
                                            .foregroundStyle(Palette.textTertiary)
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                }
                                .foregroundStyle(Palette.textPrimary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Palette.canvas, in: Capsule())
                                .overlay(Capsule().stroke(Palette.hairlineStrong, lineWidth: 0.6))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(radius: 16)
    }

    // MARK: - Chapters / Episodes Section

    private func chaptersSection(detail: ParkWorkDetail) -> some View {
        let all = detail.effectiveChapters
        let displayed = chaptersReversed ? Array(all.reversed()) : all
        let savedChapterId = parkStore.savedRecord(for: detail.item)?.lastChapterId

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(detail.item.mediaKind == "video" ? "选集 (\(all.count))" : "章节目录 (\(all.count))")
                    .font(.system(size: 15.5, weight: .bold))
                    .foregroundStyle(Palette.textPrimary)
                Spacer()
                if all.count > 1 {
                    Button {
                        chaptersReversed.toggle()
                    } label: {
                        Label(chaptersReversed ? "倒序" : "正序", systemImage: "arrow.up.arrow.down")
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(ParkTheme.tint)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(ParkTheme.wash, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            LazyVStack(spacing: 9) {
                ForEach(displayed) { ch in
                    let isLastRead = (savedChapterId == ch.id)
                    Button {
                        launchPrimaryConsumer(detail: detail, targetChapter: ch)
                    } label: {
                        HStack(spacing: 10) {
                            Text(ch.title)
                                .font(.system(size: 14, weight: isLastRead ? .semibold : .regular))
                                .foregroundStyle(isLastRead ? ParkTheme.tint : Palette.textPrimary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            if isLastRead {
                                Text("上次读到")
                                    .font(.system(size: 11, weight: .semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundStyle(ParkTheme.tint)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(ParkTheme.wash, in: Capsule())
                                    .layoutPriority(1)
                            }
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Palette.textTertiary)
                                .fixedSize()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12.5)
                        .cardSurface(radius: 14)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Related Works

    private func relatedWorksSection(items: [ParkWorkItem], title: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 15.5, weight: .bold))
                .foregroundStyle(Palette.textPrimary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(items.prefix(16)) { rel in
                        NavigationLink {
                            ParkWorkDetailView(initialItem: rel)
                        } label: {
                            VStack(alignment: .leading, spacing: 7) {
                                ParkBoundedCoverView(
                                    urlString: rel.effectiveCover,
                                    fallbacks: Array(rel.coverImages.dropFirst()),
                                    sourceKey: rel.sourceKey,
                                    headers: parkStore.imageHeaders(for: rel.sourceKey),
                                    decrypt: parkStore.imageDecrypt(for: rel.sourceKey),
                                    blurred: parkStore.coverBlurEnabled || rel.coverBlurred,
                                    cornerRadius: 12
                                )
                                .frame(width: 118, height: 158)

                                Text(rel.title)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(Palette.textPrimary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                    .frame(width: 118, alignment: .topLeading)
                                    .frame(minHeight: 34, alignment: .topLeading)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func errorRecoverySection(error: ParkPluginError) -> some View {
        let mf = ParkJSRuntime.shared.cachedManifest(for: initialItem.sourceKey)
        let url = error.url ?? mf?.account?.loginUrl ?? mf?.homepage ?? ""

        return VStack(alignment: .leading, spacing: 14) {
            Text(error.message)
                .font(.system(size: 14))
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            ParkFlowLayout(horizontalSpacing: 10, verticalSpacing: 8) {
                if !url.isEmpty {
                    Button {
                        webSheetRequest = ParkWebSheetRequest(
                            title: initialItem.sourceName,
                            urlString: url,
                            sourceKey: initialItem.sourceKey,
                            domains: mf?.domains ?? []
                        )
                    } label: {
                        Text("打开内置网页验证/登录")
                            .font(.system(size: 13.5, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(ParkTheme.tint, in: Capsule())
                    }
                    .buttonStyle(.pressable)
                }
                Button {
                    Task { await fetchDetail() }
                } label: {
                    Text("重试")
                        .font(.system(size: 13.5, weight: .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(Palette.textPrimary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(Palette.fieldFill, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(radius: 16)
    }

    private func cachedPreResolvedStreams(for episodeId: String) -> ParkPreResolvedVideoStreams? {
        guard let pre = preResolvedVideo, pre.episodeId == episodeId, pre.isFresh() else {
            return nil
        }
        return pre
    }

    private func handleOnDisappear() {
        if videoLaunch == nil {
            prewarmTask?.cancel()
            prewarmTask = nil
        }
    }

    private func launchVideo(episodeId: String, title: String, sourceKey: String) {
        if let pre = preResolvedVideo, pre.episodeId == episodeId, pre.isFresh() {
            // Keep any in-flight direct-stream head prewarm alive for AetherEngine to adopt,
            // or trigger a lightweight non-blocking prewarm right as the player opens.
            if prewarmTask == nil,
               let preferred = pre.streams.first(where: { $0.preferred }) ?? pre.streams.first {
                prewarmTask = Task { @MainActor in
                    await ParkVideoStreamHeaders.prewarmDirectStreamIfEligible(preferred, sourceKey: sourceKey)
                }
            }
        } else {
            prewarmTask?.cancel()
            prewarmTask = nil
        }
        videoLaunch = ParkVideoLaunchContext(episodeId: episodeId, title: title)
    }

    private func scheduleVideoPrewarmIfEligible(for detail: ParkWorkDetail, manifest: ParkSourceManifest?) {
        guard detail.item.mediaKind == "video",
              detail.voiceRoot == nil,
              manifest?.capabilities.videos == true,
              videoLaunch == nil else {
            return
        }

        let saved = parkStore.savedRecord(for: detail.item)
        let chapters = detail.effectiveChapters
        let targetChapter: ParkChapter = {
            if let lastId = saved?.lastChapterId, let hit = chapters.first(where: { $0.id == lastId }) {
                return hit
            }
            return chapters.first ?? ParkChapter(id: detail.singleChapterId, title: "正篇")
        }()

        let sourceKey = detail.item.sourceKey
        let workId = detail.item.workId
        let episodeId = targetChapter.id

        prewarmTask?.cancel()
        prewarmTask = Task(priority: .utility) { @MainActor in
            guard !Task.isCancelled, videoLaunch == nil else { return }
            guard let (streams, webTarget) = try? await parkStore.loadVideoStreams(
                sourceKey: sourceKey,
                workId: workId,
                episodeId: episodeId
            ) else {
                return
            }
            guard !Task.isCancelled else { return }
            preResolvedVideo = ParkPreResolvedVideoStreams(
                episodeId: episodeId,
                streams: streams,
                webTarget: webTarget,
                resolvedAt: Date()
            )
            guard let preferred = streams.first(where: { $0.preferred }) ?? streams.first else {
                return
            }
            await ParkVideoStreamHeaders.prewarmDirectStreamIfEligible(
                preferred,
                sourceKey: sourceKey
            )
        }
    }

    // MARK: - Async Loaders

    private func fetchDetail() async {
        isLoading = true
        loadError = nil
        prewarmTask?.cancel()
        prewarmTask = nil
        preResolvedVideo = nil
        do {
            // Shortvideo sites (`tikporn`, `redgifs`, etc.) sometimes don't implement `detail`
            let entry = parkStore.entry(for: initialItem.sourceKey)
            let mf = entry != nil ? (try? await ParkJSRuntime.shared.manifest(for: entry!)) : nil
            if mf?.capabilities.detail == false && initialItem.mediaKind == "video" {
                let synthetic = ParkWorkDetail(
                    sourceKey: initialItem.sourceKey,
                    sourceName: initialItem.sourceName,
                    sourceColor: initialItem.sourceColor,
                    defaultMediaKind: "video",
                    dict: ["id": initialItem.workId, "title": initialItem.title, "cover": initialItem.cover],
                    translator: parkStore.tagTranslator
                )
                detail = synthetic
                isLoading = false
                scheduleVideoPrewarmIfEligible(for: synthetic, manifest: mf)
                return
            }

            let loaded = try await parkStore.loadDetail(for: initialItem)
            detail = loaded
            isLoading = false
            if loaded.item.mediaKind == "game" && mf?.capabilities.gameResources == true {
                await fetchGameResources(for: loaded)
            } else {
                scheduleVideoPrewarmIfEligible(for: loaded, manifest: mf)
            }
        } catch let pErr as ParkPluginError {
            loadError = pErr
            isLoading = false
        } catch {
            loadError = ParkPluginError(code: "NETWORK", message: error.localizedDescription, sourceKey: initialItem.sourceKey)
            isLoading = false
        }
    }

    private func fetchGameResources(for detail: ParkWorkDetail) async {
        isLoadingGameResources = true
        if let list = try? await parkStore.loadGameResources(sourceKey: detail.item.sourceKey, workId: detail.item.workId) {
            gameResources = list
        }
        isLoadingGameResources = false
    }

    private func resolveGameChannel(detail: ParkWorkDetail, resource: ParkGameResource, channel: ParkGameChannel) {
        let mapKey = "\(resource.id)::\(channel.id)"
        resolvingChannelId = mapKey
        Task {
            do {
                let link = try await parkStore.resolveGameChannel(
                    sourceKey: detail.item.sourceKey,
                    workId: detail.item.workId,
                    resourceId: resource.id,
                    channelId: channel.id
                )
                resolvedGameLinks[mapKey] = link
            } catch let pErr as ParkPluginError {
                parkStore.onBanner?(pErr.message, true)
                if pErr.needsWebVerification || pErr.needsLogin, let u = pErr.url ?? detail.url {
                    let mf = ParkJSRuntime.shared.cachedManifest(for: detail.item.sourceKey)
                    webSheetRequest = ParkWebSheetRequest(
                        title: detail.item.sourceName,
                        urlString: u,
                        sourceKey: detail.item.sourceKey,
                        domains: mf?.domains ?? []
                    )
                }
            } catch {
                parkStore.onBanner?(error.localizedDescription, true)
            }
            resolvingChannelId = nil
        }
    }
}

// MARK: - Comments Drawer Sheet

struct ParkCommentsSheet: View {
    let sourceKey: String
    let workId: String

    @Environment(\.dismiss) private var dismiss
    @Environment(ParkStore.self) private var parkStore
    @State private var comments: [ParkCommentItem] = []
    @State private var page = 1
    @State private var hasNext = false
    @State private var isLoading = true
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            Group {
                if isLoading && comments.isEmpty {
                    ProgressView("正在加载评论…")
                } else if let errorText, comments.isEmpty {
                    ContentUnavailableView("无法读取评论", systemImage: "exclamationmark.bubble", description: Text(errorText))
                } else if comments.isEmpty {
                    ContentUnavailableView("暂无评论", systemImage: "bubble.left")
                } else {
                    List {
                        ForEach(comments) { c in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 8) {
                                    Text(c.authorName)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(Palette.textPrimary)
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity, alignment: .leading)

                                    if c.likes > 0 {
                                        Label("\(c.likes)", systemImage: "hand.thumbsup")
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(Palette.textTertiary)
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                    if !c.date.isEmpty {
                                        Text(c.date)
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(Palette.textTertiary)
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                }
                                Text(c.text)
                                    .font(.system(size: 14))
                                    .lineSpacing(3)
                                    .foregroundStyle(Palette.textPrimary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)

                                if !c.replies.isEmpty {
                                    VStack(alignment: .leading, spacing: 6) {
                                        ForEach(c.replies) { r in
                                            Text("\(r.authorName)：\(r.text)")
                                                .font(.system(size: 12.5))
                                                .lineSpacing(2.5)
                                                .foregroundStyle(Palette.textSecondary)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                    .padding(10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Palette.fieldFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                            }
                            .padding(.vertical, 6)
                        }

                        if hasNext {
                            Button("加载更多评论") {
                                page += 1
                                Task { await loadPage(reset: false) }
                            }
                        }
                    }
                }
            }
            .navigationTitle("原站评论")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .task {
                await loadPage(reset: true)
            }
        }
    }

    private func loadPage(reset: Bool) async {
        if reset { isLoading = true; page = 1 }
        do {
            let res = try await parkStore.loadComments(sourceKey: sourceKey, workId: workId, page: page)
            if reset { comments = res.items } else { comments.append(contentsOf: res.items) }
            hasNext = res.hasNext
        } catch {
            errorText = error.localizedDescription
        }
        isLoading = false
    }
}
