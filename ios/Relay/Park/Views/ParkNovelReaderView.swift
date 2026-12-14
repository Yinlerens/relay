import SwiftUI

struct ParkNovelReaderView: View {
    let workItem: ParkWorkItem
    let initialChapter: ParkChapter
    let allChapters: [ParkChapter]

    @Environment(\.dismiss) private var dismiss
    @Environment(ParkStore.self) private var parkStore

    @State private var currentChapter: ParkChapter
    @State private var chapterContent: ParkNovelChapterContent?
    @State private var isLoading = true
    @State private var loadError: ParkPluginError?
    @State private var showControls = true
    @State private var showTypographySheet = false
    @State private var showChapterDrawer = false
    @State private var webVerifyRequest: ParkWebSheetRequest?

    init(workItem: ParkWorkItem, initialChapter: ParkChapter, allChapters: [ParkChapter]) {
        self.workItem = workItem
        self.initialChapter = initialChapter
        self.allChapters = allChapters
        _currentChapter = State(initialValue: initialChapter)
    }

    private var currentIndex: Int? {
        allChapters.firstIndex(where: { $0.id == currentChapter.id })
    }

    private var previousChapter: ParkChapter? {
        guard let idx = currentIndex, idx > 0 else { return nil }
        return allChapters[idx - 1]
    }

    private var nextChapter: ParkChapter? {
        guard let idx = currentIndex, idx + 1 < allChapters.count else { return nil }
        return allChapters[idx + 1]
    }

    var body: some View {
        let theme = parkStore.novelTheme

        ZStack {
            theme.background.ignoresSafeArea()

            if isLoading {
                VStack(spacing: 12) {
                    ProgressView()
                        .tint(theme.foreground)
                    Text("正在排版「\(currentChapter.title)」…")
                        .font(.system(size: 13.5))
                        .foregroundStyle(theme.secondaryForeground)
                }
            } else if let err = loadError {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 32))
                        .foregroundStyle(ParkTheme.tint)
                    Text(err.message)
                        .font(.system(size: 14.5))
                        .foregroundStyle(theme.foreground)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)

                    HStack(spacing: 12) {
                        if let u = err.url ?? ParkJSRuntime.shared.cachedManifest(for: workItem.sourceKey)?.homepage {
                            Button("内置网页登录/验证") {
                                let mf = ParkJSRuntime.shared.cachedManifest(for: workItem.sourceKey)
                                webVerifyRequest = ParkWebSheetRequest(
                                    title: workItem.sourceName,
                                    urlString: u,
                                    sourceKey: workItem.sourceKey,
                                    domains: mf?.domains ?? []
                                )
                            }
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .background(ParkTheme.tint, in: Capsule())
                        }
                        Button("重试") {
                            Task { await loadCurrentChapter() }
                        }
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(theme.foreground)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(theme.foreground.opacity(0.1), in: Capsule())
                    }
                }
            } else if let content = chapterContent {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: CGFloat(parkStore.novelLineSpacing + 8)) {
                            Color.clear.frame(height: 16).id("chapter-top")

                            Text(content.title.isEmpty ? currentChapter.title : content.title)
                                .font(.system(
                                    size: CGFloat(parkStore.novelFontSize + 5),
                                    weight: .bold,
                                    design: parkStore.novelUseSerif ? .serif : .default
                                ))
                                .foregroundStyle(theme.foreground)
                                .padding(.bottom, 6)

                            ForEach(Array(content.paragraphs.enumerated()), id: \.offset) { idx, paragraph in
                                Text(Self.formatParagraph(paragraph))
                                    .font(.system(
                                        size: CGFloat(parkStore.novelFontSize),
                                        weight: .regular,
                                        design: parkStore.novelUseSerif ? .serif : .default
                                    ))
                                    .lineSpacing(CGFloat(parkStore.novelLineSpacing))
                                    .foregroundStyle(theme.foreground)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id("para-\(idx)")
                            }

                            // End-of-chapter navigation card
                            VStack(spacing: 12) {
                                Divider().overlay(theme.secondaryForeground.opacity(0.25))
                                HStack(spacing: 12) {
                                    if let prev = previousChapter {
                                        Button {
                                            switchChapter(to: prev, scrollProxy: proxy)
                                        } label: {
                                            Text("上一章")
                                                .font(.system(size: 14, weight: .medium))
                                                .foregroundStyle(theme.foreground)
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 12)
                                                .background(theme.foreground.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                                        }
                                    }

                                    if let next = nextChapter {
                                        Button {
                                            switchChapter(to: next, scrollProxy: proxy)
                                        } label: {
                                            Text("下一章 · \(next.title)")
                                                .font(.system(size: 14, weight: .semibold))
                                                .lineLimit(1)
                                                .foregroundStyle(.white)
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 12)
                                                .padding(.horizontal, 12)
                                                .background(ParkTheme.tint, in: RoundedRectangle(cornerRadius: 12))
                                        }
                                    } else {
                                        Text("已读完最后一章")
                                            .font(.system(size: 13))
                                            .foregroundStyle(theme.secondaryForeground)
                                            .padding(.vertical, 10)
                                    }
                                }
                            }
                            .padding(.top, 18)
                            .padding(.bottom, 84)
                        }
                        .padding(.horizontal, 22)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showControls.toggle()
                            }
                        }
                    }
                }
            }

            // Top & Bottom Floating HUD
            if showControls {
                VStack {
                    topHUD(theme: theme)
                    Spacer()
                    bottomHUD(theme: theme)
                }
                .transition(.opacity)
            }
        }
        .statusBarHidden(!showControls)
        .sheet(isPresented: $showTypographySheet) {
            novelTypographySheet
                .presentationDetents([.height(310)])
        }
        .sheet(isPresented: $showChapterDrawer) {
            chapterDrawerSheet
        }
        .sheet(item: $webVerifyRequest) { req in
            ParkSiteWebSheet(request: req) {
                Task { await loadCurrentChapter() }
            }
        }
        .task(id: currentChapter.id) {
            await loadCurrentChapter()
        }
        .onDisappear {
            parkStore.flushPendingLibrarySaves()
        }
    }

    private static func formatParagraph(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix("\u{3000}") { return trimmed }
        return "\u{3000}\u{3000}" + trimmed
    }

    private func switchChapter(to target: ParkChapter, scrollProxy: ScrollViewProxy) {
        Haptics.selection()
        currentChapter = target
        scrollProxy.scrollTo("chapter-top", anchor: .top)
    }

    private func topHUD(theme: ParkNovelPaperTheme) -> some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(theme.foreground)
                    .frame(width: 36, height: 36)
                    .background(theme.foreground.opacity(0.08), in: Circle())
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(workItem.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(theme.foreground)
                    .lineLimit(1)
                Text(currentChapter.title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.secondaryForeground)
                    .lineLimit(1)
            }

            Spacer()

            Button {
                parkStore.toggleFavorite(workItem)
            } label: {
                Image(systemName: parkStore.isFavorite(workItem) ? "bookmark.fill" : "bookmark")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(parkStore.isFavorite(workItem) ? ParkTheme.tint : theme.foreground)
                    .frame(width: 36, height: 36)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(theme.background.opacity(0.95))
        .overlay(alignment: .bottom) {
            Divider().overlay(theme.secondaryForeground.opacity(0.18))
        }
    }

    private func bottomHUD(theme: ParkNovelPaperTheme) -> some View {
        HStack {
            Button {
                if let prev = previousChapter { currentChapter = prev }
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: "backward.end.fill")
                    Text("上一章").font(.system(size: 11))
                }
            }
            .disabled(previousChapter == nil)
            .opacity(previousChapter == nil ? 0.35 : 1)

            Spacer()

            Button {
                showChapterDrawer = true
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: "list.bullet")
                    Text("目录 (\(allChapters.count))").font(.system(size: 11))
                }
            }

            Spacer()

            Button {
                let nextTheme: ParkNovelPaperTheme = (theme == .obsidian) ? .parchment : .obsidian
                parkStore.novelTheme = nextTheme
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: theme == .obsidian ? "sun.max.fill" : "moon.fill")
                    Text(theme == .obsidian ? "日间" : "夜间").font(.system(size: 11))
                }
            }

            Spacer()

            Button {
                showTypographySheet = true
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: "textformat.size")
                    Text("排版").font(.system(size: 11))
                }
            }

            Spacer()

            Button {
                if let next = nextChapter { currentChapter = next }
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: "forward.end.fill")
                    Text("下一章").font(.system(size: 11))
                }
            }
            .disabled(nextChapter == nil)
            .opacity(nextChapter == nil ? 0.35 : 1)
        }
        .font(.system(size: 16, weight: .medium))
        .foregroundStyle(theme.foreground)
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .background(theme.background.opacity(0.96))
        .overlay(alignment: .top) {
            Divider().overlay(theme.secondaryForeground.opacity(0.18))
        }
    }

    private var novelTypographySheet: some View {
        @Bindable var bindablePark = parkStore

        return NavigationStack {
            VStack(alignment: .leading, spacing: 18) {
                // Paper Theme Swatches
                VStack(alignment: .leading, spacing: 8) {
                    Text("护眼纸张背景")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Palette.textSecondary)
                    HStack(spacing: 10) {
                        ForEach(ParkNovelPaperTheme.allCases) { t in
                            let selected = parkStore.novelTheme == t
                            Button {
                                Haptics.selection()
                                parkStore.novelTheme = t
                            } label: {
                                Text(t.title)
                                    .font(.system(size: 13, weight: selected ? .bold : .medium))
                                    .foregroundStyle(t.foreground)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                                    .background(t.background, in: RoundedRectangle(cornerRadius: 12))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12)
                                            .stroke(selected ? ParkTheme.tint : Palette.hairlineStrong, lineWidth: selected ? 2 : 0.8)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // Font Size
                HStack(spacing: 12) {
                    Text("字号 \(Int(parkStore.novelFontSize))")
                        .font(.system(size: 13.5, weight: .medium))
                        .frame(width: 62, alignment: .leading)
                    Slider(value: $bindablePark.novelFontSize, in: 14...28, step: 0.5)
                        .tint(ParkTheme.tint)
                }

                // Line Spacing
                HStack(spacing: 12) {
                    Text("行距 \(Int(parkStore.novelLineSpacing))")
                        .font(.system(size: 13.5, weight: .medium))
                        .frame(width: 62, alignment: .leading)
                    Slider(value: $bindablePark.novelLineSpacing, in: 4...16, step: 0.5)
                        .tint(ParkTheme.tint)
                }

                // Serif / Sans toggle
                Toggle("衬线书宋字体排版", isOn: $bindablePark.novelUseSerif)
                    .font(.system(size: 14, weight: .medium))

                Spacer()
            }
            .padding(20)
            .navigationTitle("阅读排版")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var chapterDrawerSheet: some View {
        NavigationStack {
            List(allChapters) { ch in
                Button {
                    currentChapter = ch
                    showChapterDrawer = false
                } label: {
                    HStack {
                        Text(ch.title)
                            .font(.system(size: 14.5, weight: ch.id == currentChapter.id ? .bold : .regular))
                            .foregroundStyle(ch.id == currentChapter.id ? ParkTheme.tint : Palette.textPrimary)
                        Spacer()
                        if ch.id == currentChapter.id {
                            Image(systemName: "checkmark")
                                .foregroundStyle(ParkTheme.tint)
                        }
                    }
                }
            }
            .navigationTitle("章节目录 (\(allChapters.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { showChapterDrawer = false }
                }
            }
        }
    }

    private func loadCurrentChapter() async {
        isLoading = true
        loadError = nil
        do {
            let content = try await parkStore.loadNovelChapter(
                sourceKey: workItem.sourceKey,
                workId: workItem.workId,
                chapterId: currentChapter.id
            )
            chapterContent = content
            let idxText = currentIndex.map { "第 \($0 + 1)/\(allChapters.count) 章" } ?? currentChapter.title
            parkStore.recordProgress(
                item: workItem,
                chapterId: currentChapter.id,
                chapterTitle: currentChapter.title,
                progressValue: Double(currentIndex ?? 0),
                progressLabel: "\(currentChapter.title) (\(idxText))"
            )
        } catch let pErr as ParkPluginError {
            loadError = pErr
        } catch {
            loadError = ParkPluginError(code: "NETWORK", message: error.localizedDescription, sourceKey: workItem.sourceKey)
        }
        isLoading = false
    }
}
