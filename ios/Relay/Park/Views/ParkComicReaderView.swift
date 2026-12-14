import Photos
import SwiftUI
import UIKit

enum ParkComicReadingMode: String, CaseIterable, Identifiable {
    case webtoon = "条漫竖滑"
    case paged = "翻页模式"

    var id: String { rawValue }
}

struct ParkComicReaderView: View {
    let workItem: ParkWorkItem
    let initialChapter: ParkChapter
    let allChapters: [ParkChapter]

    @Environment(\.dismiss) private var dismiss
    @Environment(ParkStore.self) private var parkStore

    @State private var currentChapter: ParkChapter
    @State private var pages: [ParkComicPage] = []
    @State private var currentPageIndex: Int = 0
    @State private var readingMode: ParkComicReadingMode = .webtoon
    @State private var isLoading = true
    @State private var errorText: String?
    @State private var showHUD = true

    init(workItem: ParkWorkItem, initialChapter: ParkChapter, allChapters: [ParkChapter]) {
        self.workItem = workItem
        self.initialChapter = initialChapter
        self.allChapters = allChapters
        _currentChapter = State(initialValue: initialChapter)
    }

    private var currentChapterIndex: Int? {
        allChapters.firstIndex(where: { $0.id == currentChapter.id })
    }

    private var prevChapter: ParkChapter? {
        guard let idx = currentChapterIndex, idx > 0 else { return nil }
        return allChapters[idx - 1]
    }

    private var nextChapter: ParkChapter? {
        guard let idx = currentChapterIndex, idx + 1 < allChapters.count else { return nil }
        return allChapters[idx + 1]
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if isLoading {
                VStack(spacing: 12) {
                    ProgressView().tint(.white)
                    Text("正在读取章节页码…")
                        .font(.system(size: 13.5))
                        .foregroundStyle(.white.opacity(0.75))
                }
            } else if let errorText {
                VStack(spacing: 14) {
                    Text(errorText)
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    Button("重试") {
                        Task { await loadPages() }
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .background(ParkTheme.tint, in: Capsule())
                }
            } else if !pages.isEmpty {
                switch readingMode {
                case .webtoon:
                    webtoonReader
                case .paged:
                    pagedReader
                }
            }

            if showHUD {
                VStack {
                    topBar
                    Spacer()
                    bottomBar
                }
                .transition(.opacity)
            }
        }
        .statusBarHidden(!showHUD)
        .task(id: currentChapter.id) {
            await loadPages()
        }
        .onDisappear {
            parkStore.flushPendingLibrarySaves()
        }
    }

    // MARK: - Vertical Webtoon Continuous Scroll

    private var webtoonReader: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(pages) { page in
                        ParkComicSinglePageCell(
                            workItem: workItem,
                            chapterId: currentChapter.id,
                            page: page,
                            currentPageIndex: currentPageIndex,
                            fitScreen: false
                        )
                        .id(page.index)
                        .onAppear {
                            currentPageIndex = page.index
                            recordReadingProgress(pageIndex: page.index)
                        }
                    }

                    if let next = nextChapter {
                        Button {
                            currentChapter = next
                            proxy.scrollTo(0, anchor: .top)
                        } label: {
                            Text("继续下一话：\(next.title)")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 24)
                                .padding(.vertical, 13)
                                .background(ParkTheme.tint, in: Capsule())
                        }
                        .padding(.vertical, 36)
                    }
                }
            }
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showHUD.toggle()
                }
            }
        }
    }

    // MARK: - Horizontal Paged Zoomable Reader

    private var pagedReader: some View {
        TabView(selection: $currentPageIndex) {
            ForEach(pages) { page in
                ParkComicSinglePageCell(
                    workItem: workItem,
                    chapterId: currentChapter.id,
                    page: page,
                    currentPageIndex: currentPageIndex,
                    fitScreen: true
                )
                .tag(page.index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .onChange(of: currentPageIndex) { _, newIdx in
            recordReadingProgress(pageIndex: newIdx)
        }
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.2)) {
                showHUD.toggle()
            }
        }
    }

    // MARK: - HUD Bars

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.white.opacity(0.16), in: Circle())
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(workItem.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text("\(currentChapter.title) · \(min(currentPageIndex + 1, max(pages.count, 1)))/\(pages.count)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.72))
            }

            Spacer()

            Picker("模式", selection: $readingMode) {
                ForEach(ParkComicReadingMode.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 148)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.black.opacity(0.78))
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            if pages.count > 1 && readingMode == .paged {
                Slider(
                    value: Binding(
                        get: { Double(currentPageIndex) },
                        set: { currentPageIndex = Int($0.rounded()) }
                    ),
                    in: 0...Double(max(1, pages.count - 1)),
                    step: 1
                )
                .tint(ParkTheme.tint)
            }

            HStack {
                Button {
                    if let prev = prevChapter { currentChapter = prev }
                } label: {
                    Label("上一话", systemImage: "chevron.backward.2")
                        .font(.system(size: 13, weight: .medium))
                }
                .disabled(prevChapter == nil)
                .opacity(prevChapter == nil ? 0.35 : 1)

                Spacer()

                Text("\(min(currentPageIndex + 1, max(pages.count, 1))) / \(pages.count) 页")
                    .font(RelayFont.mono(12.5, weight: .semibold))

                Spacer()

                Button {
                    if let next = nextChapter { currentChapter = next }
                } label: {
                    Label("下一话", systemImage: "chevron.forward.2")
                        .font(.system(size: 13, weight: .medium))
                }
                .disabled(nextChapter == nil)
                .opacity(nextChapter == nil ? 0.35 : 1)
            }
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.black.opacity(0.82))
    }

    private func loadPages() async {
        isLoading = true
        errorText = nil
        currentPageIndex = 0
        do {
            pages = try await parkStore.loadComicPages(
                sourceKey: workItem.sourceKey,
                workId: workItem.workId,
                chapterId: currentChapter.id
            )
            recordReadingProgress(pageIndex: 0)
        } catch {
            errorText = error.localizedDescription
        }
        isLoading = false
    }

    private func recordReadingProgress(pageIndex: Int) {
        guard !pages.isEmpty else { return }
        parkStore.recordProgress(
            item: workItem,
            chapterId: currentChapter.id,
            chapterTitle: currentChapter.title,
            progressValue: Double(pageIndex),
            progressLabel: "\(currentChapter.title) · 第 \(pageIndex + 1)/\(pages.count) 页"
        )
    }
}

// MARK: - Individual Comic Page Cell (Supports `resolveImage` Token, `imageDecrypt`, JM Strip Descrambling & Pinch Zoom)

private struct ParkComicSinglePageCell: View {
    let workItem: ParkWorkItem
    let chapterId: String
    let page: ParkComicPage
    let currentPageIndex: Int
    let fitScreen: Bool

    @Environment(ParkStore.self) private var parkStore
    @State private var uiImage: UIImage?
    @State private var rememberedAspectRatio: CGFloat?
    @State private var failed = false
    @State private var retryCount = 0
    @State private var zoomScale: CGFloat = 1.0

    /// Keep only a narrow window of pages decoded in view state so long chapters never OOM;
    /// evicted pages reload instantly from bounded `SharedImageDiskCache` when scrolled back into view.
    private var isWithinRenderWindow: Bool {
        abs(page.index - currentPageIndex) <= 3
    }

    private var effectiveAspectRatio: CGFloat? {
        if let rememberedAspectRatio, rememberedAspectRatio > 0.05 {
            return rememberedAspectRatio
        }
        if let w = page.width, let h = page.height, w > 0, h > 0 {
            return CGFloat(w) / CGFloat(h)
        }
        return nil
    }

    var body: some View {
        ZStack {
            if let uiImage {
                Image(uiImage: uiImage)
                    .resizable()
                    .aspectRatio(contentMode: fitScreen ? .fit : .fill)
                    .scaleEffect(zoomScale)
                    .gesture(
                        MagnifyGesture()
                            .onChanged { val in
                                zoomScale = min(max(1.0, val.magnification), 4.0)
                            }
                            .onEnded { _ in
                                if zoomScale < 1.15 {
                                    withAnimation(.spring(response: 0.25)) { zoomScale = 1.0 }
                                }
                            }
                    )
                    .contextMenu {
                        Button {
                            let imgToSave = uiImage
                            Task { await savePageToPhotoLibrary(imgToSave) }
                        } label: {
                            Label("保存原图到相册", systemImage: "square.and.arrow.down")
                        }
                    }
            } else if failed {
                VStack(spacing: 10) {
                    Text("第 \(page.index + 1) 页加载失败")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.7))
                    Button("换线路重试") {
                        retryCount += 1
                    }
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(ParkTheme.tint, in: Capsule())
                }
                .frame(maxWidth: .infinity)
                .frame(height: 320)
            } else {
                placeholderView
            }
        }
        .task(id: "\(page.index)-\(retryCount)-\(isWithinRenderWindow)") {
            guard isWithinRenderWindow else {
                uiImage = nil
                zoomScale = 1.0
                return
            }
            await fetchAndDecodePage()
        }
        .onChange(of: isWithinRenderWindow) { _, inWindow in
            if !inWindow {
                uiImage = nil
                zoomScale = 1.0
            }
        }
        .onDisappear {
            uiImage = nil
            zoomScale = 1.0
        }
    }

    @ViewBuilder
    private var placeholderView: some View {
        let spinner = VStack(spacing: 8) {
            ProgressView().tint(.white)
            Text("\(page.index + 1)")
                .font(RelayFont.mono(12))
                .foregroundStyle(.white.opacity(0.45))
        }
        if !fitScreen, let ratio = effectiveAspectRatio {
            Color.black
                .aspectRatio(ratio, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .overlay(spinner)
        } else {
            spinner
                .frame(maxWidth: .infinity)
                .frame(height: 340)
        }
    }

    private func fetchAndDecodePage() async {
        failed = false
        let decryptSpec = parkStore.imageDecrypt(for: workItem.sourceKey)

        // Fast synchronous L1 cache hit for direct URL pages to avoid spinner flash on scroll-back.
        if retryCount == 0,
           let directURL = page.url, !directURL.isEmpty,
           let cached = ParkImageLoader.shared.cachedImage(
               urlString: directURL,
               sourceKey: workItem.sourceKey,
               decrypt: decryptSpec,
               unscrambleSegments: page.unscrambleSegments
           ) {
            if cached.size.height > 0 {
                rememberedAspectRatio = cached.size.width / cached.size.height
            }
            uiImage = cached
            return
        }

        do {
            var targetURL = page.url ?? ""
            var mergedHeaders = parkStore.imageHeaders(for: workItem.sourceKey)
            for (k, v) in page.headers { mergedHeaders[k] = v }

            if (targetURL.isEmpty || retryCount > 0), let tok = page.token, !tok.isEmpty {
                let resolved = try await parkStore.resolveDeferredComicImage(
                    sourceKey: workItem.sourceKey,
                    workId: workItem.workId,
                    chapterId: chapterId,
                    pageIndex: page.index,
                    token: tok,
                    retry: retryCount
                )
                targetURL = resolved.url
                for (k, v) in resolved.headers { mergedHeaders[k] = v }
            }

            guard !targetURL.isEmpty else {
                failed = true
                return
            }

            let loaded = try await ParkImageLoader.shared.loadImage(
                urlString: targetURL,
                fallbacks: page.fallbacks,
                sourceKey: workItem.sourceKey,
                headers: mergedHeaders,
                decrypt: decryptSpec,
                unscrambleSegments: page.unscrambleSegments
            )
            if !Task.isCancelled && isWithinRenderWindow {
                if loaded.size.height > 0 {
                    rememberedAspectRatio = loaded.size.width / loaded.size.height
                }
                uiImage = loaded
            }
        } catch {
            if !Task.isCancelled {
                failed = true
            }
        }
    }

    private func savePageToPhotoLibrary(_ image: UIImage) async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            Haptics.notify(.error)
            parkStore.onBanner?("未获得相册写入权限，请在系统设置中允许 Relay 添加照片", true)
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }
            Haptics.notify(.success)
            parkStore.onBanner?("已保存第 \(page.index + 1) 页到系统相册", false)
        } catch {
            Haptics.notify(.error)
            parkStore.onBanner?("保存第 \(page.index + 1) 页失败：\(error.localizedDescription)", true)
        }
    }
}
