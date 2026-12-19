import Foundation
import LocalAuthentication
import Observation
import SwiftUI
import UIKit

struct ParkEncodedImagePayload: Sendable {
    var data: Data
    var mimeType: String
}

private actor ParkLibraryFileWriter {
    func write(_ records: [ParkSavedRecord], to url: URL) {
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? ParkStorageProtection.writeProtected(data, to: url)
    }
}

enum ParkSearchScopeMode: String, CaseIterable, Identifiable, Sendable {
    case category = "本栏聚合"
    case currentSite = "当前站点"
    case global = "全站聚合"

    var id: String { rawValue }
}

@MainActor
@Observable
final class ParkStore {
    // MARK: - Privacy & Reader Preferences
    var faceIdLockEnabled: Bool {
        didSet {
            UserDefaults.standard.set(faceIdLockEnabled, forKey: "park.faceIdLockEnabled")
            if !faceIdLockEnabled {
                isUnlocked = true
                biometricUnlockError = nil
                biometricUnavailable = false
            }
        }
    }
    var backgroundBlurEnabled: Bool {
        didSet { UserDefaults.standard.set(backgroundBlurEnabled, forKey: "park.backgroundBlurEnabled") }
    }
    var coverBlurEnabled: Bool {
        didSet { UserDefaults.standard.set(coverBlurEnabled, forKey: "park.coverBlurEnabled") }
    }
    var incognitoMode: Bool {
        didSet { UserDefaults.standard.set(incognitoMode, forKey: "park.incognitoMode") }
    }
    var isUnlocked: Bool = true
    var biometricUnlockError: String? = nil
    var biometricUnavailable: Bool = false

    // Novel reader typography settings
    var novelTheme: ParkNovelPaperTheme {
        didSet { UserDefaults.standard.set(novelTheme.rawValue, forKey: "park.novelTheme") }
    }
    var novelFontSize: Double {
        didSet { UserDefaults.standard.set(novelFontSize, forKey: "park.novelFontSize") }
    }
    var novelLineSpacing: Double {
        didSet { UserDefaults.standard.set(novelLineSpacing, forKey: "park.novelLineSpacing") }
    }
    var novelUseSerif: Bool {
        didSet { UserDefaults.standard.set(novelUseSerif, forKey: "park.novelUseSerif") }
    }

    // MARK: - Catalog & Active Category (Default MUST be `.novel` 小说!)
    var allSources: [ParkIndexEntry] = []
    var disabledSourceKeys: Set<String> = [] {
        didSet {
            UserDefaults.standard.set(Array(disabledSourceKeys), forKey: "park.disabledSources")
        }
    }
    var selectedCategory: ParkDomainCategory = ParkDomainCategory.defaultCategory
    var videoSubfilter: ParkVideoSubfilter = .all
    var comicSubfilter: ParkComicSubfilter = .all

    // MARK: - Active Site Feed State
    var selectedSourceKey: String = ""
    var activeManifest: ParkSourceManifest?
    var selectedFeedKey: String = ""
    var feedOptions: [String: String] = [:]
    var dynamicOptionChoices: [String: [ParkOptionChoice]] = [:]
    var feedItems: [ParkWorkItem] = []
    var feedSections: [ParkWorkSection] = []
    var feedPage: Int = 1
    var feedCursor: String?
    var feedHasNext: Bool = false
    var isLoadingFeed: Bool = false
    var isLoadingMoreFeed: Bool = false
    var feedError: ParkPluginError?

    // MARK: - Aggregate / Site Search State
    var searchText: String = ""
    var searchScope: ParkSearchScopeMode = .category
    var isSearching: Bool = false
    var hasActiveSearch: Bool = false
    var searchResults: [ParkWorkItem] = []
    var searchSiteErrors: [ParkPluginError] = []
    var searchProgressText: String = ""
    var searchGeneration: Int = 0

    // MARK: - Library (Favorites & History)
    var favorites: [ParkSavedRecord] = []
    var history: [ParkSavedRecord] = []

    // MARK: - Hot Update & Tag Translator
    var isUpdatingPlugins: Bool = false
    var tagTranslator = ParkTagTranslator()
    var hasBootstrapped: Bool = false
    var onBanner: ((String, Bool) -> Void)?

    @ObservationIgnored private let storageRoot: URL
    @ObservationIgnored private let libraryWriter = ParkLibraryFileWriter()
    @ObservationIgnored private var feedTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var pendingHistorySaveTask: Task<Void, Never>?
    @ObservationIgnored private var pendingFavoritesSaveTask: Task<Void, Never>?

    init() {
        let defaults = UserDefaults.standard
        let lockOn = defaults.bool(forKey: "park.faceIdLockEnabled")
        self.faceIdLockEnabled = lockOn
        self.isUnlocked = !lockOn
        self.backgroundBlurEnabled = defaults.object(forKey: "park.backgroundBlurEnabled") as? Bool ?? true
        self.coverBlurEnabled = defaults.bool(forKey: "park.coverBlurEnabled")
        self.incognitoMode = defaults.bool(forKey: "park.incognitoMode")

        let rawTheme = defaults.string(forKey: "park.novelTheme") ?? ParkNovelPaperTheme.parchment.rawValue
        self.novelTheme = ParkNovelPaperTheme(rawValue: rawTheme) ?? .parchment
        let savedSize = defaults.double(forKey: "park.novelFontSize")
        self.novelFontSize = savedSize > 10 ? savedSize : 18.5
        let savedSpacing = defaults.double(forKey: "park.novelLineSpacing")
        self.novelLineSpacing = savedSpacing > 1 ? savedSpacing : 8.5
        self.novelUseSerif = defaults.object(forKey: "park.novelUseSerif") as? Bool ?? true

        let disabledArr = defaults.stringArray(forKey: "park.disabledSources") ?? []
        self.disabledSourceKeys = Set(disabledArr)

        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.storageRoot = base.appendingPathComponent("RelayPark", isDirectory: true)
        ParkStorageProtection.ensureProtectedDirectory(storageRoot)
        ParkImageLoader.registerWithCacheCoordinator()
        ParkHLSCacheProxy.registerWithCacheCoordinator()

        self.allSources = ParkJSRuntime.shared.loadCatalogIndex()
        self.favorites = Self.loadRecords(from: storageRoot.appendingPathComponent("favorites.json"))
        self.history = Self.loadRecords(from: storageRoot.appendingPathComponent("history.json"))
    }

    // MARK: - Lifecycle & Biometric Lock

    func bootstrapIfNeeded() async {
        if allSources.isEmpty {
            allSources = ParkJSRuntime.shared.loadCatalogIndex()
        }
        guard !hasBootstrapped else { return }
        hasBootstrapped = true

        // Load 89k Chinese tag translations off the main thread
        let loadedTranslator = await Task.detached(priority: .utility) {
            ParkTagTranslator.loadFromBundle()
        }.value
        self.tagTranslator = loadedTranslator

        selectCategory(selectedCategory, forceReload: true)
    }

    func handleScenePhase(_ phase: ScenePhase) {
        if phase == .background {
            flushPendingLibrarySaves()
            if faceIdLockEnabled {
                isUnlocked = false
                biometricUnlockError = nil
                biometricUnavailable = false
            }
        }
    }

    func shouldShowBackgroundShield(scenePhase: ScenePhase, activeHomeSection: HomeSection) -> Bool {
        guard scenePhase != .active else { return false }
        if faceIdLockEnabled { return true }
        return backgroundBlurEnabled && activeHomeSection == .search
    }

    func unlockWithBiometrics() async {
        let context = LAContext()
        var authError: NSError?
        let policy: LAPolicy = .deviceOwnerAuthentication
        guard context.canEvaluatePolicy(policy, error: &authError) else {
            // Never silently bypass the lock on devices without passcode / biometrics configured.
            biometricUnavailable = true
            biometricUnlockError = authError?.localizedDescription ?? "当前设备未启用面容 ID 或系统锁屏密码，请先在系统设置中设置密码，或显式关闭面容 ID 锁。"
            Haptics.error()
            return
        }
        biometricUnavailable = false
        biometricUnlockError = nil
        do {
            let ok = try await context.evaluatePolicy(policy, localizedReason: "验证身份以解锁 Relay 搜索与隐私书架")
            if ok {
                Haptics.success()
                biometricUnlockError = nil
                isUnlocked = true
            }
        } catch {
            biometricUnlockError = "身份验证未完成，请重试"
            Haptics.error()
        }
    }

    func disableFaceIdLockAfterWarning() {
        faceIdLockEnabled = false
        isUnlocked = true
        biometricUnlockError = nil
        biometricUnavailable = false
    }

    // MARK: - Source Filtering

    var enabledSources: [ParkIndexEntry] {
        allSources.filter { !$0.isTavern && !disabledSourceKeys.contains($0.key) }
    }

    func sources(for category: ParkDomainCategory) -> [ParkIndexEntry] {
        let base = enabledSources.filter { category.matches(entry: $0) }
        switch category {
        case .video:
            return base.filter { videoSubfilter.matches(category: $0.category) }
        case .comic:
            return base.filter { comicSubfilter.matches(category: $0.category) }
        default:
            return base
        }
    }

    var currentCategorySources: [ParkIndexEntry] {
        sources(for: selectedCategory)
    }

    func entry(for key: String) -> ParkIndexEntry? {
        allSources.first { $0.key == key }
    }

    func imageHeaders(for sourceKey: String) -> [String: String] {
        ParkJSRuntime.shared.cachedManifest(for: sourceKey)?.imageHeaders ?? [:]
    }

    func imageDecrypt(for sourceKey: String) -> ParkImageDecryptSpec? {
        ParkJSRuntime.shared.cachedManifest(for: sourceKey)?.imageDecrypt
    }

    // MARK: - Category & Site Selection

    func selectCategory(_ category: ParkDomainCategory, forceReload: Bool = false) {
        let changed = (selectedCategory != category)
        selectedCategory = category
        guard category != .rankings && category != .library else { return }

        let available = currentCategorySources
        if changed || forceReload || !available.contains(where: { $0.key == selectedSourceKey }) {
            if let first = available.first {
                selectSource(first.key)
            } else {
                selectedSourceKey = ""
                activeManifest = nil
                feedItems = []
                feedSections = []
                feedError = nil
            }
        }
    }

    func selectSource(_ sourceKey: String) {
        guard let entry = entry(for: sourceKey) else { return }
        selectedSourceKey = sourceKey
        activeManifest = ParkJSRuntime.shared.cachedManifest(for: sourceKey)
        selectedFeedKey = ""
        feedOptions = [:]
        dynamicOptionChoices = [:]
        feedItems = []
        feedSections = []
        feedError = nil
        feedPage = 1
        feedCursor = nil
        feedHasNext = false

        feedTask?.cancel()
        feedTask = Task {
            await loadInitialSourceAndFeed(entry: entry)
        }
    }

    func selectFeed(_ feedKey: String) {
        guard let entry = entry(for: selectedSourceKey) else { return }
        selectedFeedKey = feedKey
        feedOptions = defaultOptions(for: activeManifest?.feeds.first(where: { $0.key == feedKey }))
        feedPage = 1
        feedCursor = nil
        feedTask?.cancel()
        feedTask = Task {
            await loadFeed(entry: entry, reset: true)
            await loadDynamicFilterChoicesIfNeeded(entry: entry)
        }
    }

    func updateFeedOption(key: String, value: String) {
        guard let entry = entry(for: selectedSourceKey) else { return }
        feedOptions[key] = value
        feedTask?.cancel()
        feedTask = Task {
            await loadFeed(entry: entry, reset: true)
        }
    }

    func reloadCurrentFeed() {
        guard let entry = entry(for: selectedSourceKey) else { return }
        feedTask?.cancel()
        feedTask = Task {
            await loadInitialSourceAndFeed(entry: entry)
        }
    }

    func loadNextFeedPageIfNeeded(currentItem: ParkWorkItem) {
        guard feedHasNext, !isLoadingFeed, !isLoadingMoreFeed else { return }
        guard let idx = feedItems.firstIndex(where: { $0.id == currentItem.id }),
              idx >= max(0, feedItems.count - 5),
              let entry = entry(for: selectedSourceKey) else { return }
        Task {
            await loadFeed(entry: entry, reset: false)
        }
    }

    private func defaultOptions(for feed: ParkFeedSpec?) -> [String: String] {
        guard let feed else { return [:] }
        var map: [String: String] = [:]
        for opt in feed.options where !opt.defaultString.isEmpty {
            map[opt.key] = opt.defaultString
        }
        return map
    }

    private func loadInitialSourceAndFeed(entry: ParkIndexEntry) async {
        isLoadingFeed = true
        feedError = nil
        do {
            let mf = try await ParkJSRuntime.shared.manifest(for: entry)
            guard !Task.isCancelled, selectedSourceKey == entry.key else { return }
            activeManifest = mf
            if selectedFeedKey.isEmpty || !mf.feeds.contains(where: { $0.key == selectedFeedKey }) {
                selectedFeedKey = mf.resolvedEntryFeedKey ?? ""
                feedOptions = defaultOptions(for: mf.feeds.first(where: { $0.key == selectedFeedKey }))
            }
            if !selectedFeedKey.isEmpty && mf.capabilities.feed {
                await loadFeed(entry: entry, reset: true)
                await loadDynamicFilterChoicesIfNeeded(entry: entry)
            } else {
                isLoadingFeed = false
            }
        } catch let pErr as ParkPluginError {
            guard !Task.isCancelled else { return }
            feedError = pErr
            isLoadingFeed = false
        } catch {
            guard !Task.isCancelled else { return }
            feedError = ParkPluginError(code: "NETWORK", message: error.localizedDescription, sourceKey: entry.key)
            isLoadingFeed = false
        }
    }

    private func loadDynamicFilterChoicesIfNeeded(entry: ParkIndexEntry) async {
        guard let mf = activeManifest,
              mf.capabilities.filterOptions,
              let feedSpec = mf.feeds.first(where: { $0.key == selectedFeedKey }) else { return }
        for opt in feedSpec.options where opt.dynamic && dynamicOptionChoices[opt.key] == nil {
            let req: [String: Any] = [
                "scope": "feed",
                "feed": selectedFeedKey,
                "filter": opt.key,
                "values": feedOptions,
            ]
            if let raw = try? await ParkJSRuntime.shared.invoke(entry: entry, method: "filterOptions", args: [req]),
               let arr = raw as? [[String: Any]] {
                let choices = arr.compactMap { ParkOptionChoice(dict: $0) }
                if !choices.isEmpty {
                    dynamicOptionChoices[opt.key] = choices
                }
            }
        }
    }

    private func loadFeed(entry: ParkIndexEntry, reset: Bool) async {
        guard !selectedFeedKey.isEmpty else {
            isLoadingFeed = false
            return
        }
        if reset {
            isLoadingFeed = true
            feedError = nil
            feedPage = 1
            feedCursor = nil
        } else {
            isLoadingMoreFeed = true
        }

        let nextPage = reset ? 1 : (feedPage + 1)
        var reqDict: [String: Any] = [
            "page": nextPage,
            "options": feedOptions,
        ]
        if !reset, let cur = feedCursor, !cur.isEmpty {
            reqDict["cursor"] = cur
        }

        do {
            let mf = try await ParkJSRuntime.shared.manifest(for: entry)
            let raw = try await ParkJSRuntime.shared.invoke(entry: entry, method: "feed", args: [selectedFeedKey, reqDict])
            guard !Task.isCancelled, selectedSourceKey == entry.key else { return }
            guard let dict = raw as? [String: Any] else {
                throw ParkPluginError(code: "PARSE", message: "列表格式无效", sourceKey: entry.key)
            }
            let pageObj = ParkWorkPage(
                sourceKey: entry.key,
                sourceName: mf.name,
                sourceColor: mf.color,
                defaultMediaKind: mf.type,
                dict: dict
            )
            if reset {
                feedItems = pageObj.items
                feedSections = pageObj.sections
            } else {
                let existingIds = Set(feedItems.map(\.id))
                let fresh = pageObj.items.filter { !existingIds.contains($0.id) }
                feedItems.append(contentsOf: fresh)
            }
            feedPage = nextPage
            feedCursor = pageObj.cursor
            feedHasNext = pageObj.hasNext
            feedError = nil
        } catch let pErr as ParkPluginError {
            guard !Task.isCancelled else { return }
            if reset { feedError = pErr } else { onBanner?(pErr.message, true) }
        } catch {
            guard !Task.isCancelled else { return }
            if reset {
                feedError = ParkPluginError(code: "NETWORK", message: error.localizedDescription, sourceKey: entry.key)
            }
        }
        isLoadingFeed = false
        isLoadingMoreFeed = false
    }

    // MARK: - Unified Cross-Site Search & Link/ID Direct Jump

    func clearSearch() {
        searchTask?.cancel()
        isSearching = false
        hasActiveSearch = false
        searchResults = []
        searchSiteErrors = []
        searchProgressText = ""
    }

    func executeSearch(keywordOverride: String? = nil, filtersOverride: [String: String]? = nil, forceSiteKey: String? = nil) {
        let query = (keywordOverride ?? searchText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            clearSearch()
            return
        }
        if let keywordOverride {
            searchText = keywordOverride
        }

        searchTask?.cancel()
        searchGeneration &+= 1
        hasActiveSearch = true
        isSearching = true
        searchResults = []
        searchSiteErrors = []

        let targets: [ParkIndexEntry]
        if let forceSiteKey, let single = entry(for: forceSiteKey) {
            targets = [single]
        } else {
            switch searchScope {
            case .currentSite:
                if let single = entry(for: selectedSourceKey) {
                    targets = [single]
                } else {
                    targets = Array(currentCategorySources.prefix(8))
                }
            case .category:
                let pool = currentCategorySources.filter { !$0.isReverseSearchOnly && $0.metadataOnly != true }
                targets = pool.isEmpty ? Array(enabledSources.filter { !$0.isReverseSearchOnly && $0.metadataOnly != true }.prefix(12)) : pool
            case .global:
                targets = enabledSources.filter { !$0.isReverseSearchOnly && $0.metadataOnly != true }
            }
        }

        searchTask = Task {
            let totalTargets = targets.count
            var finished = 0
            searchProgressText = "正在检索 0/\(totalTargets) 个站点…"

            // Process in batches of 5 concurrent sites so UI streams results progressively without socket exhaustion
            let chunkSize = 5
            var start = 0
            while start < targets.count {
                if Task.isCancelled { break }
                let end = min(start + chunkSize, targets.count)
                let slice = Array(targets[start..<end])

                await withTaskGroup(of: Result<[ParkWorkItem], ParkPluginError>.self) { group in
                    for site in slice {
                        group.addTask {
                            await ParkStore.searchSite(site, query: query, filtersOverride: filtersOverride)
                        }
                    }

                    for await outcome in group {
                        guard !Task.isCancelled else { break }
                        finished += 1
                        searchProgressText = "已检索 \(finished)/\(totalTargets) 个站点"
                        switch outcome {
                        case .success(let items):
                            if !items.isEmpty {
                                let existing = Set(searchResults.map(\.id))
                                searchResults.append(contentsOf: items.filter { !existing.contains($0.id) })
                            }
                        case .failure(let err):
                            searchSiteErrors.append(err)
                        }
                    }
                }
                start = end
            }

            if !Task.isCancelled {
                isSearching = false
                searchProgressText = "共检索 \(totalTargets) 个站点，找到 \(searchResults.count) 条结果"
            }
        }
    }

    private static func searchSite(
        _ site: ParkIndexEntry,
        query: String,
        filtersOverride: [String: String]?
    ) async -> Result<[ParkWorkItem], ParkPluginError> {
        do {
            let mf = try await ParkJSRuntime.shared.manifest(for: site)
            // 1. Direct URL or ID pattern match (e.g. JM350234 or pasted thread link)
            if let directId = Self.matchDirectWorkId(input: query, manifest: mf), mf.capabilities.detail {
                if let rawDetail = try? await ParkJSRuntime.shared.invoke(entry: site, method: "detail", args: [directId]),
                   let dDict = rawDetail as? [String: Any] {
                    let directItem = ParkWorkItem(
                        sourceKey: site.key,
                        sourceName: mf.name,
                        sourceColor: mf.color,
                        defaultMediaKind: mf.type,
                        dict: dDict
                    )
                    return .success([directItem])
                }
            }
            guard mf.capabilities.search else {
                return .success([])
            }
            var req: [String: Any] = ["keyword": query, "page": 1]
            if let filtersOverride, !filtersOverride.isEmpty {
                req["filters"] = filtersOverride
            }
            let raw = try await ParkJSRuntime.shared.invoke(entry: site, method: "search", args: [req])
            guard let dict = raw as? [String: Any] else {
                return .success([])
            }
            let page = ParkWorkPage(
                sourceKey: site.key,
                sourceName: mf.name,
                sourceColor: mf.color,
                defaultMediaKind: mf.type,
                dict: dict
            )
            return .success(page.items)
        } catch let pErr as ParkPluginError {
            return .failure(pErr)
        } catch {
            return .failure(ParkPluginError(code: "NETWORK", message: error.localizedDescription, sourceKey: site.key))
        }
    }

    nonisolated private static func matchDirectWorkId(input: String, manifest: ParkSourceManifest) -> String? {
        for pat in manifest.linkPatterns {
            if let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]) {
                let range = NSRange(input.startIndex..<input.endIndex, in: input)
                if let match = regex.firstMatch(in: input, range: range),
                   match.numberOfRanges >= 2,
                   let r1 = Range(match.range(at: 1), in: input) {
                    return String(input[r1])
                }
            }
        }
        if let idPat = manifest.idPattern,
           let regex = try? NSRegularExpression(pattern: idPat, options: [.caseInsensitive]) {
            let range = NSRange(input.startIndex..<input.endIndex, in: input)
            if let match = regex.firstMatch(in: input, range: range) {
                let groupIdx = match.numberOfRanges >= 2 ? 1 : 0
                if let r = Range(match.range(at: groupIdx), in: input) {
                    return String(input[r])
                }
            }
        }
        return nil
    }

    // MARK: - Detail, Chapters, Media & Plugins API

    func loadDetail(for item: ParkWorkItem) async throws -> ParkWorkDetail {
        guard let entry = entry(for: item.sourceKey) else {
            throw ParkPluginError(code: "NOT_FOUND", message: "未找到站点插件: \(item.sourceKey)")
        }
        let mf = try await ParkJSRuntime.shared.manifest(for: entry)
        var targetId = item.workId
        if mf.capabilities.resolveLink,
           let resolved = try? await ParkJSRuntime.shared.invoke(entry: entry, method: "resolveLink", args: [targetId]),
           let resolvedStr = ParkJSON.string(resolved), !resolvedStr.isEmpty {
            targetId = resolvedStr
        }
        let previewDict: [String: Any] = [
            "source": item.sourceKey,
            "id": targetId,
            "title": item.title,
            "cover": item.cover,
        ]
        let raw = try await ParkJSRuntime.shared.invoke(entry: entry, method: "detail", args: [targetId, previewDict])
        guard let dict = raw as? [String: Any] else {
            throw ParkPluginError(code: "PARSE", message: "详情解析失败", sourceKey: entry.key)
        }
        return ParkWorkDetail(
            sourceKey: entry.key,
            sourceName: mf.name,
            sourceColor: mf.color,
            defaultMediaKind: mf.type,
            dict: dict,
            translator: tagTranslator
        )
    }

    func loadNovelChapter(sourceKey: String, workId: String, chapterId: String) async throws -> ParkNovelChapterContent {
        guard let entry = entry(for: sourceKey) else {
            throw ParkPluginError(code: "NOT_FOUND", message: "找不到小说站点插件")
        }
        let raw = try await ParkJSRuntime.shared.invoke(entry: entry, method: "textChapter", args: [workId, chapterId])
        guard let dict = raw as? [String: Any] else {
            throw ParkPluginError(code: "PARSE", message: "小说正文结构无效", sourceKey: sourceKey)
        }
        let content = ParkNovelChapterContent(dict: dict)
        guard !content.paragraphs.isEmpty else {
            throw ParkPluginError(code: "PARSE", message: "章节正文为空", sourceKey: sourceKey)
        }
        return content
    }

    func loadComicPages(sourceKey: String, workId: String, chapterId: String) async throws -> [ParkComicPage] {
        guard let entry = entry(for: sourceKey) else {
            throw ParkPluginError(code: "NOT_FOUND", message: "找不到漫画站点插件")
        }
        let raw = try await ParkJSRuntime.shared.invoke(entry: entry, method: "chapter", args: [workId, chapterId])
        guard let dict = raw as? [String: Any],
              let pagesArr = dict["pages"] as? [Any] else {
            throw ParkPluginError(code: "PARSE", message: "章节图片列表解析失败", sourceKey: sourceKey)
        }
        return pagesArr.enumerated().map { idx, elem in ParkComicPage(index: idx, raw: elem) }
    }

    func resolveDeferredComicImage(
        sourceKey: String,
        workId: String,
        chapterId: String,
        pageIndex: Int,
        token: String,
        retry: Int = 0
    ) async throws -> (url: String, headers: [String: String]) {
        guard let entry = entry(for: sourceKey) else {
            throw ParkPluginError(code: "NOT_FOUND", message: "找不到站点插件")
        }
        let req: [String: Any] = [
            "id": workId,
            "chapterId": chapterId,
            "index": pageIndex,
            "token": token,
            "retry": retry,
        ]
        let raw = try await ParkJSRuntime.shared.invoke(entry: entry, method: "resolveImage", args: [req])
        guard let dict = raw as? [String: Any],
              let url = ParkJSON.string(dict["url"]), !url.isEmpty else {
            throw ParkPluginError(code: "PARSE", message: "图片延迟地址解析失败", sourceKey: sourceKey)
        }
        return (url, ParkJSON.stringDict(dict["headers"]))
    }

    func loadVideoStreams(sourceKey: String, workId: String, episodeId: String = "_") async throws -> ([ParkVideoStream], ParkWebVideoTarget?) {
        guard let entry = entry(for: sourceKey) else {
            throw ParkPluginError(code: "NOT_FOUND", message: "找不到视频站点插件")
        }
        let mf = try await ParkJSRuntime.shared.manifest(for: entry)
        if mf.capabilities.videos {
            do {
                let raw = try await ParkJSRuntime.shared.invoke(entry: entry, method: "videos", args: [workId, episodeId])
                if let arr = raw as? [[String: Any]] {
                    let streams = arr.enumerated().compactMap { idx, d in ParkVideoStream(index: idx, dict: d) }
                    if !streams.isEmpty {
                        return (streams, nil)
                    }
                }
            } catch let pErr as ParkPluginError where pErr.code == "UNSUPPORTED" && mf.capabilities.webVideo {
                // Fall through to webVideo per SOURCE_API.md line 503
            }
        }
        if mf.capabilities.webVideo {
            let raw = try await ParkJSRuntime.shared.invoke(entry: entry, method: "webVideo", args: [workId, episodeId])
            if let dict = raw as? [String: Any], let target = ParkWebVideoTarget(dict: dict) {
                return ([], target)
            }
        }
        throw ParkPluginError(code: "UNSUPPORTED", message: "该作品需要在原站网页打开播放", url: mf.homepage, sourceKey: sourceKey)
    }

    func loadVoiceDirectory(sourceKey: String, workId: String, directoryId: String, page: Int = 1) async throws -> (items: [ParkVoiceNode], hasNext: Bool) {
        guard let entry = entry(for: sourceKey) else {
            throw ParkPluginError(code: "NOT_FOUND", message: "找不到音声站点插件")
        }
        let raw = try await ParkJSRuntime.shared.invoke(
            entry: entry,
            method: "voiceDirectory",
            args: [workId, directoryId, ["page": page]]
        )
        guard let dict = raw as? [String: Any] else {
            throw ParkPluginError(code: "PARSE", message: "音声目录解析失败", sourceKey: sourceKey)
        }
        let nodes = ((dict["items"] as? [[String: Any]]) ?? []).compactMap { ParkVoiceNode(dict: $0) }
        let hasNext = (dict["hasNext"] as? Bool) ?? false
        return (nodes, hasNext)
    }

    func loadVoiceResourceURL(sourceKey: String, workId: String, nodeId: String) async throws -> String {
        guard let entry = entry(for: sourceKey) else {
            throw ParkPluginError(code: "NOT_FOUND", message: "找不到音声站点插件")
        }
        let raw = try await ParkJSRuntime.shared.invoke(entry: entry, method: "voiceResource", args: [workId, nodeId])
        guard let dict = raw as? [String: Any],
              let url = ParkJSON.string(dict["url"]), !url.isEmpty else {
            throw ParkPluginError(code: "PARSE", message: "音声附件地址无效", sourceKey: sourceKey)
        }
        return url
    }

    func loadGameResources(sourceKey: String, workId: String) async throws -> [ParkGameResource] {
        guard let entry = entry(for: sourceKey) else {
            throw ParkPluginError(code: "NOT_FOUND", message: "找不到游戏站点插件")
        }
        let raw = try await ParkJSRuntime.shared.invoke(entry: entry, method: "gameResources", args: [workId])
        guard let arr = raw as? [[String: Any]] else {
            throw ParkPluginError(code: "PARSE", message: "游戏资源列表解析失败", sourceKey: sourceKey)
        }
        return arr.compactMap { ParkGameResource(dict: $0) }
    }

    func resolveGameChannel(sourceKey: String, workId: String, resourceId: String, channelId: String) async throws -> ParkResolvedGameLink {
        guard let entry = entry(for: sourceKey) else {
            throw ParkPluginError(code: "NOT_FOUND", message: "找不到游戏站点插件")
        }
        let raw = try await ParkJSRuntime.shared.invoke(
            entry: entry,
            method: "resolveGameResource",
            args: [workId, resourceId, channelId]
        )
        guard let dict = raw as? [String: Any], let resolved = ParkResolvedGameLink(dict: dict) else {
            throw ParkPluginError(code: "PARSE", message: "未获取到有效下载链接", sourceKey: sourceKey)
        }
        return resolved
    }

    func loadOnlineGame(sourceKey: String, workId: String) async throws -> ParkOnlineGameTarget {
        guard let entry = entry(for: sourceKey) else {
            throw ParkPluginError(code: "NOT_FOUND", message: "找不到在线游戏插件")
        }
        let raw = try await ParkJSRuntime.shared.invoke(entry: entry, method: "onlineGame", args: [workId])
        guard let dict = raw as? [String: Any], let target = ParkOnlineGameTarget(dict: dict) else {
            throw ParkPluginError(code: "PARSE", message: "在线游戏入口无效", sourceKey: sourceKey)
        }
        return target
    }

    func loadComments(sourceKey: String, workId: String, page: Int = 1) async throws -> (items: [ParkCommentItem], hasNext: Bool) {
        guard let entry = entry(for: sourceKey) else {
            throw ParkPluginError(code: "NOT_FOUND", message: "找不到站点插件")
        }
        let raw = try await ParkJSRuntime.shared.invoke(entry: entry, method: "comments", args: [workId, ["page": page]])
        guard let dict = raw as? [String: Any] else {
            throw ParkPluginError(code: "PARSE", message: "评论解析失败", sourceKey: sourceKey)
        }
        let items = ((dict["items"] as? [[String: Any]]) ?? []).compactMap { ParkCommentItem(dict: $0) }
        return (items, (dict["hasNext"] as? Bool) ?? false)
    }

    // MARK: - Rankings, Metadata/Magnets & Reverse Image Search

    func loadRankingBoard(entry: ParkIndexEntry, board: ParkRankingSpec, page: Int = 1, options: [String: String] = [:]) async throws -> (items: [ParkRankingItem], hasNext: Bool) {
        let mf = try await ParkJSRuntime.shared.manifest(for: entry)
        if let feedKey = board.feed, !mf.capabilities.rankings || board.feed != nil {
            // If `ranking()` isn't custom or delegates to `feed`
            if let raw = try? await ParkJSRuntime.shared.invoke(entry: entry, method: "ranking", args: [board.key, ["page": page, "options": options]]),
               let dict = raw as? [String: Any],
               let arr = dict["items"] as? [[String: Any]] {
                let items = arr.enumerated().map { idx, d in ParkRankingItem(index: (page - 1) * 20 + idx, dict: d) }
                return (items, (dict["hasNext"] as? Bool) ?? false)
            }
            let rawFeed = try await ParkJSRuntime.shared.invoke(entry: entry, method: "feed", args: [feedKey, ["page": page, "options": options]])
            guard let dict = rawFeed as? [String: Any], let arr = dict["items"] as? [[String: Any]] else {
                return ([], false)
            }
            let items = arr.enumerated().map { idx, d in ParkRankingItem(index: (page - 1) * 20 + idx, dict: d) }
            return (items, (dict["hasNext"] as? Bool) ?? false)
        }

        let raw = try await ParkJSRuntime.shared.invoke(
            entry: entry,
            method: "ranking",
            args: [board.key, ["page": page, "offset": (page - 1) * 20, "options": options]]
        )
        guard let dict = raw as? [String: Any], let arr = dict["items"] as? [[String: Any]] else {
            throw ParkPluginError(code: "PARSE", message: "排行榜数据解析失败", sourceKey: entry.key)
        }
        let items = arr.enumerated().map { idx, d in ParkRankingItem(index: (page - 1) * 20 + idx, dict: d) }
        return (items, (dict["hasNext"] as? Bool) ?? false)
    }

    func searchMetadata(keyword: String) async -> [ParkMetadataCandidate] {
        let metaSites = enabledSources.filter { $0.metadataOnly == true }
        var out: [ParkMetadataCandidate] = []
        for site in metaSites {
            guard let mf = try? await ParkJSRuntime.shared.manifest(for: site),
                  mf.capabilities.metadataSearch,
                  let raw = try? await ParkJSRuntime.shared.invoke(entry: site, method: "metadataSearch", args: [keyword]),
                  let arr = raw as? [[String: Any]] else { continue }
            out.append(contentsOf: arr.compactMap { ParkMetadataCandidate(sourceKey: site.key, sourceName: mf.name, dict: $0) })
        }
        return out
    }

    func loadMetadataDetailAndMagnets(candidate: ParkMetadataCandidate) async throws -> (ParkMetadataDetail, [ParkMagnetItem]) {
        guard let entry = entry(for: candidate.sourceKey) else {
            throw ParkPluginError(code: "NOT_FOUND", message: "资料源不存在")
        }
        let mf = try await ParkJSRuntime.shared.manifest(for: entry)
        let rawDetail = try await ParkJSRuntime.shared.invoke(entry: entry, method: "metadataDetail", args: [candidate.itemId])
        guard let detailDict = rawDetail as? [String: Any] else {
            throw ParkPluginError(code: "PARSE", message: "作品资料解析失败")
        }
        let detail = ParkMetadataDetail(dict: detailDict)
        var magnets: [ParkMagnetItem] = []
        if mf.capabilities.metadataMagnets,
           let rawMag = try? await ParkJSRuntime.shared.invoke(entry: entry, method: "metadataMagnets", args: [candidate.itemId]),
           let magArr = rawMag as? [[String: Any]] {
            magnets = magArr.compactMap { ParkMagnetItem(dict: $0) }
        }
        return (detail, magnets)
    }

    func performReverseImageSearch(image: UIImage, selectedKeys: Set<String>) async -> ([ParkReverseMatch], [ParkPluginError]) {
        let encodedPayload: (base64: String, mimeType: String)? = await Task.detached(priority: .userInitiated) {
            guard let encoded = Self.encodeImageUnderLimit(image: image, maxBytes: 1_750_000) else {
                return nil
            }
            return (encoded.data.base64EncodedString(), encoded.mimeType)
        }.value

        guard let encodedPayload else {
            return ([], [ParkPluginError(code: "PARSE", message: "图片压缩编码失败")])
        }
        let b64 = encodedPayload.base64
        let mimeType = encodedPayload.mimeType

        let services = enabledSources.filter { selectedKeys.contains($0.key) }
        var matches: [ParkReverseMatch] = []
        var errors: [ParkPluginError] = []

        await withTaskGroup(of: Result<[ParkReverseMatch], ParkPluginError>.self) { group in
            for svc in services {
                group.addTask {
                    await ParkStore.reverseSearchService(svc, base64: b64, mimeType: mimeType)
                }
            }

            for await res in group {
                switch res {
                case .success(let list): matches.append(contentsOf: list)
                case .failure(let err): errors.append(err)
                }
            }
        }
        return (matches, errors)
    }

    private static func reverseSearchService(
        _ svc: ParkIndexEntry,
        base64: String,
        mimeType: String
    ) async -> Result<[ParkReverseMatch], ParkPluginError> {
        do {
            let mf = try await ParkJSRuntime.shared.manifest(for: svc)
            guard mf.capabilities.reverseSearch else { return .success([]) }
            let payload: [String: Any] = ["base64": base64, "mimeType": mimeType]
            let raw = try await ParkJSRuntime.shared.invoke(entry: svc, method: "reverseSearch", args: [payload])
            let rawList: [[String: Any]]
            if let arr = raw as? [[String: Any]] {
                rawList = arr
            } else if let obj = raw as? [String: Any], let m = obj["matches"] as? [[String: Any]] {
                rawList = m
            } else if let obj = raw as? [String: Any], obj["browser"] != nil {
                throw ParkPluginError(
                    code: "UNSUPPORTED",
                    message: "\(mf.name) 需在内置浏览器网页直接上传识图",
                    url: mf.homepage,
                    sourceKey: svc.key
                )
            } else {
                rawList = []
            }
            let parsed = rawList.enumerated().compactMap { idx, d in
                ParkReverseMatch(index: idx, sourceKey: svc.key, sourceName: mf.name, dict: d)
            }
            return .success(parsed)
        } catch let pErr as ParkPluginError {
            return .failure(pErr)
        } catch {
            return .failure(ParkPluginError(code: "NETWORK", message: error.localizedDescription, sourceKey: svc.key))
        }
    }

    nonisolated static func encodeImageUnderLimit(image: UIImage, maxBytes: Int) -> ParkEncodedImagePayload? {
        guard maxBytes > 0 else { return nil }
        var maxDim: CGFloat = 1280
        var lastResized = image
        while maxDim >= 360 {
            let size = image.size
            let maxSide = max(1, max(size.width, size.height))
            let ratio = min(1.0, maxDim / maxSide)
            let targetSize = CGSize(width: max(1, floor(size.width * ratio)), height: max(1, floor(size.height * ratio)))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1.0
            let resized = UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: targetSize))
            }
            lastResized = resized
            if let png = resized.pngData(), png.count <= maxBytes {
                return ParkEncodedImagePayload(data: png, mimeType: "image/png")
            }
            maxDim *= 0.72
        }
        for quality in [CGFloat(0.72), 0.55, 0.40] {
            if let jpeg = lastResized.jpegData(compressionQuality: quality), jpeg.count <= maxBytes {
                return ParkEncodedImagePayload(data: jpeg, mimeType: "image/jpeg")
            }
        }
        if let fallbackJpeg = lastResized.jpegData(compressionQuality: 0.35) ?? image.jpegData(compressionQuality: 0.5) {
            return ParkEncodedImagePayload(data: fallbackJpeg, mimeType: "image/jpeg")
        }
        return nil
    }

    // MARK: - Favorites & History Persistence

    func isFavorite(_ item: ParkWorkItem) -> Bool {
        favorites.contains { $0.id == item.id }
    }

    func toggleFavorite(_ item: ParkWorkItem) {
        Haptics.selection()
        if let idx = favorites.firstIndex(where: { $0.id == item.id }) {
            favorites.remove(at: idx)
            onBanner?("已从书架移除", false)
        } else {
            let existingHist = history.first { $0.id == item.id }
            let rec = ParkSavedRecord(
                item: item,
                savedAt: Date(),
                lastChapterId: existingHist?.lastChapterId,
                lastChapterTitle: existingHist?.lastChapterTitle,
                progressValue: existingHist?.progressValue ?? 0,
                progressLabel: existingHist?.progressLabel
            )
            favorites.insert(rec, at: 0)
            onBanner?("已加入书架收藏", false)
        }
        persistFavoritesImmediately()
    }

    func recordProgress(
        item: ParkWorkItem,
        chapterId: String?,
        chapterTitle: String?,
        progressValue: Double,
        progressLabel: String?
    ) {
        guard !incognitoMode else { return }
        let rec = ParkSavedRecord(
            item: item,
            savedAt: Date(),
            lastChapterId: chapterId,
            lastChapterTitle: chapterTitle,
            progressValue: progressValue,
            progressLabel: progressLabel
        )
        history.removeAll { $0.id == item.id }
        history.insert(rec, at: 0)
        if history.count > 300 {
            history = Array(history.prefix(300))
        }
        scheduleHistorySave()

        if let favIdx = favorites.firstIndex(where: { $0.id == item.id }) {
            favorites[favIdx].lastChapterId = chapterId
            favorites[favIdx].lastChapterTitle = chapterTitle
            favorites[favIdx].progressValue = progressValue
            favorites[favIdx].progressLabel = progressLabel
            scheduleFavoritesSave()
        }
    }

    func savedRecord(for item: ParkWorkItem) -> ParkSavedRecord? {
        history.first { $0.id == item.id } ?? favorites.first { $0.id == item.id }
    }

    func clearHistory() {
        history.removeAll()
        persistHistoryImmediately()
    }

    /// Cancels any pending debounce timers and persists latest `history` / `favorites` snapshots off the main thread.
    func flushPendingLibrarySaves() {
        if pendingHistorySaveTask != nil {
            persistHistoryImmediately()
        }
        if pendingFavoritesSaveTask != nil {
            persistFavoritesImmediately()
        }
    }

    func hotUpdatePlugins(userConfirmed: Bool = false) async {
        guard !isUpdatingPlugins else { return }
        isUpdatingPlugins = true
        defer { isUpdatingPlugins = false }
        do {
            let count = try await ParkJSRuntime.shared.hotUpdateSourcesFromGitHub(userConfirmed: userConfirmed)
            allSources = ParkJSRuntime.shared.loadCatalogIndex()
            onBanner?(count > 0 ? "已热更新 \(count) 个站点插件（酒馆源已自动剔除）" : "全部站点插件已是最新版本", false)
            if count > 0 { reloadCurrentFeed() }
        } catch {
            onBanner?("插件热更新失败：\(error.localizedDescription)", true)
        }
    }

    func resetToBundledPlugins() {
        ParkJSRuntime.shared.resetHotUpdatedSources()
        allSources = ParkJSRuntime.shared.loadCatalogIndex()
        onBanner?("已还原并锁定内置安全插件源", false)
        reloadCurrentFeed()
    }

    private func scheduleHistorySave() {
        pendingHistorySaveTask?.cancel()
        let snapshot = history
        let targetURL = storageRoot.appendingPathComponent("history.json")
        let writer = libraryWriter
        pendingHistorySaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            self?.pendingHistorySaveTask = nil
            await writer.write(snapshot, to: targetURL)
        }
    }

    private func scheduleFavoritesSave() {
        pendingFavoritesSaveTask?.cancel()
        let snapshot = favorites
        let targetURL = storageRoot.appendingPathComponent("favorites.json")
        let writer = libraryWriter
        pendingFavoritesSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            self?.pendingFavoritesSaveTask = nil
            await writer.write(snapshot, to: targetURL)
        }
    }

    private func persistHistoryImmediately() {
        pendingHistorySaveTask?.cancel()
        pendingHistorySaveTask = nil
        let snapshot = history
        let targetURL = storageRoot.appendingPathComponent("history.json")
        let writer = libraryWriter
        Task.detached(priority: .utility) {
            await writer.write(snapshot, to: targetURL)
        }
    }

    private func persistFavoritesImmediately() {
        pendingFavoritesSaveTask?.cancel()
        pendingFavoritesSaveTask = nil
        let snapshot = favorites
        let targetURL = storageRoot.appendingPathComponent("favorites.json")
        let writer = libraryWriter
        Task.detached(priority: .utility) {
            await writer.write(snapshot, to: targetURL)
        }
    }

    private static func loadRecords(from url: URL) -> [ParkSavedRecord] {
        guard let data = try? Data(contentsOf: url),
              let arr = try? JSONDecoder().decode([ParkSavedRecord].self, from: data) else {
            return []
        }
        return arr
    }
}
