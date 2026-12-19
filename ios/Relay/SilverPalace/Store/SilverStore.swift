import Foundation
import Observation

@MainActor
@Observable
final class SilverStore {
    // MARK: - Navigation & Wiring
    var section: SilverSection = .characters
    var hasBootstrapped = false

    @ObservationIgnored var onBanner: ((String, Bool) -> Void)? = nil
    @ObservationIgnored var relayAPIProvider: (@MainActor () -> RelayAPI?)? = nil
    @ObservationIgnored var localAPIProvider: (@MainActor () -> RelayAPI?)? = nil
    @ObservationIgnored private let storage: SilverStorage
    @ObservationIgnored private var ownershipSaveTask: Task<Void, Never>? = nil

    // MARK: - Codex (Characters, Skills, Motives, Equipments)
    var codex: SilverCodexSnapshot = .empty {
        didSet { rebuildCodexIndices() }
    }
    var detailsByCharacterId: [String: SilverCharacterDetail] = [:]
    var loadingDetailIds: Set<String> = []
    var detailErrors: [String: String] = [:]
    var isLoadingCodex = false
    var codexError: String? = nil

    // MARK: - Gacha & Ownership
    var pulls: [SilverPullRecord] = [] {
        didSet { rebuildPullCountIndex() }
    }
    var poolSummaries: [SilverPoolSummary] = []
    var selectedPoolId: Int = 2001
    var ownership: SilverOwnershipState = .empty

    // Precomputed O(1) lookup indices kept in sync via `codex` / `pulls` property observers.
    private var pullCountsByItemName: [String: Int] = [:]
    private var charactersByMatchKey: [String: SilverCharacterSummary] = [:]
    private var motivesByName: [String: SilverMotive] = [:]

    // MARK: - Sync & Local Scan State
    var isImportingGacha = false
    var isSyncingCloud = false
    var isScanningLocal = false
    var lastCloudSyncText: String? = nil
    var localNodeStatus: SilverLocalStatusResponse? = nil
    var localNodeError: String? = nil
    var localScanFeedback: String? = nil
    var localScanFeedbackIsError: Bool = false
    var lastLocalScanResults: [SilverLocalPoolScanResult] = []

    init(storage: SilverStorage = .shared) {
        self.storage = storage
    }

    // MARK: - Bootstrap

    func bootstrapIfNeeded() async {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true

        var storageErrors: [String] = []
        do {
            if let loadedCodex = try await storage.loadCodex() {
                codex = loadedCodex
            }
        } catch {
            storageErrors.append(error.localizedDescription)
        }
        detailsByCharacterId = await storage.loadAllCharacterDetails()
        do {
            pulls = try await storage.loadPulls()
        } catch {
            pulls = []
            storageErrors.append(error.localizedDescription)
        }
        do {
            ownership = try await storage.loadOwnership()
        } catch {
            ownership = .empty
            storageErrors.append(error.localizedDescription)
        }
        rebuildGachaDerivedState()
        if let firstErr = storageErrors.first {
            onBanner?(firstErr, true)
        }

        if codex.characters.isEmpty {
            await refreshCodex(force: true, silent: true)
        } else {
            await refreshCodexIfOutdated()
        }

        if relayAPIProvider?() != nil {
            await syncFromRelayServer(showToast: false)
        }
        if localAPIProvider?() != nil {
            await refreshLocalNodeStatus()
        }
    }

    // MARK: - Codex Refresh & Character Details

    func refreshCodexIfOutdated() async {
        guard !isLoadingCodex else { return }
        guard let remoteVersion = try? await SilverCodexAPI.fetchGameVersion(),
              !remoteVersion.isEmpty else { return }
        if remoteVersion != codex.gameVersion {
            await refreshCodex(force: true, knownVersion: remoteVersion, silent: true)
        }
    }

    func refreshCodex(force: Bool = false, knownVersion: String? = nil, silent: Bool = false) async {
        guard !isLoadingCodex else { return }
        if !force, !codex.characters.isEmpty {
            await refreshCodexIfOutdated()
            return
        }

        isLoadingCodex = true
        codexError = nil
        defer { isLoadingCodex = false }

        do {
            let snapshot = try await SilverCodexAPI.fetchCatalog(knownVersion: knownVersion)
            if snapshot.characters.isEmpty && !codex.characters.isEmpty {
                let msg = "白银之城资料库返回空角色列表，已保留本地离线图鉴缓存。"
                codexError = msg
                if !silent {
                    onBanner?(msg, true)
                }
                return
            }
            codex = snapshot
            try await storage.saveCodex(snapshot)
            if !silent {
                let verTag = snapshot.gameVersion.isEmpty ? "" : "（v\(snapshot.gameVersion)）"
                onBanner?("白银之城图鉴已更新\(verTag)：\(snapshot.characters.count) 名角色、\(snapshot.motives.count) 件动机", false)
            }
        } catch {
            codexError = error.localizedDescription
            if !silent || error is SilverStorageError {
                onBanner?(error.localizedDescription, true)
            }
        }
    }

    func ensureCharacterDetail(id: String, force: Bool = false) async {
        if !force,
           let existing = detailsByCharacterId[id],
           codex.gameVersion.isEmpty || existing.gameVersion == codex.gameVersion {
            return
        }
        guard !loadingDetailIds.contains(id) else { return }
        loadingDetailIds.insert(id)
        detailErrors[id] = nil
        defer { loadingDetailIds.remove(id) }

        do {
            let detail = try await SilverCodexAPI.fetchCharacterDetail(
                id: id,
                gameVersion: codex.gameVersion
            )
            detailsByCharacterId[id] = detail
            try await storage.saveCharacterDetail(detail)
        } catch {
            detailErrors[id] = error.localizedDescription
            if (force && detailsByCharacterId[id] != nil) || error is SilverStorageError {
                onBanner?(error.localizedDescription, true)
            }
        }
    }

    // MARK: - Ownership & O(1) Name Matching

    func pullCount(forCharacter character: SilverCharacterSummary) -> Int {
        let keys = character.matchKeys
        guard !keys.isEmpty else { return 0 }
        var total = 0
        for key in keys {
            total += pullCountsByItemName[key] ?? 0
        }
        return total
    }

    func isOwned(character: SilverCharacterSummary) -> Bool {
        ownership.manualCharacterIds.contains(character.id) || pullCount(forCharacter: character) > 0
    }

    func toggleManualOwned(characterId: String) {
        if ownership.manualCharacterIds.contains(characterId) {
            ownership.manualCharacterIds.remove(characterId)
        } else {
            ownership.manualCharacterIds.insert(characterId)
        }
        persistOwnershipSerially()
    }

    func pullCount(forMotive motive: SilverMotive) -> Int {
        guard !motive.name.isEmpty else { return 0 }
        return pullCountsByItemName[motive.name] ?? 0
    }

    func isOwned(motive: SilverMotive) -> Bool {
        ownership.manualMotiveIds.contains(motive.id) || pullCount(forMotive: motive) > 0
    }

    func toggleManualOwned(motiveId: String) {
        if ownership.manualMotiveIds.contains(motiveId) {
            ownership.manualMotiveIds.remove(motiveId)
        } else {
            ownership.manualMotiveIds.insert(motiveId)
        }
        persistOwnershipSerially()
    }

    private func persistOwnershipSerially() {
        let previous = ownershipSaveTask
        let snapshot = ownership
        let storeRef = storage
        ownershipSaveTask = Task { [weak self] in
            _ = await previous?.value
            do {
                try await storeRef.saveOwnership(snapshot)
            } catch {
                await MainActor.run {
                    self?.onBanner?(error.localizedDescription, true)
                }
            }
        }
    }

    func character(matchingName rawName: String) -> SilverCharacterSummary? {
        let clean = SilverStyle.cleanRichText(rawName)
        guard !clean.isEmpty else { return nil }
        return charactersByMatchKey[clean]
    }

    func motive(matchingName rawName: String) -> SilverMotive? {
        let clean = SilverStyle.cleanRichText(rawName)
        guard !clean.isEmpty else { return nil }
        return motivesByName[clean]
    }

    func iconURL(forItemName name: String, typeName: String = "") -> String {
        if let ch = character(matchingName: name) {
            return !ch.teamHeadIconUrl.isEmpty ? ch.teamHeadIconUrl : ch.portraitUrl
        }
        if let mv = motive(matchingName: name) {
            return !mv.iconUrl.isEmpty ? mv.iconUrl : mv.preferredArtworkUrl
        }
        return ""
    }

    // MARK: - Gacha Import (Direct URL / Log Paste, Local PC Node, Relay Cloud Sync, JSON Backup)

    @discardableResult
    func importRedirectURLs(_ rawText: String) async -> Bool {
        guard !isImportingGacha else { return false }
        let targets = SilverGachaAPI.extractRedirectTargets(from: rawText)
        guard !targets.isEmpty else {
            onBanner?("未识别到有效的官方 /gacha/redirect 破幕链接，请检查粘贴内容。", true)
            return false
        }

        isImportingGacha = true
        defer { isImportingGacha = false }

        var fetchedAll: [SilverPullRecord] = []
        var succeededPools: [String] = []
        var failedMessages: [String] = []

        for target in targets {
            let poolName = SilverPoolRule.rule(for: target.poolId).title
            do {
                let rows = try await SilverGachaAPI.fetchPoolPulls(for: target)
                fetchedAll.append(contentsOf: rows)
                succeededPools.append("\(poolName)(\(rows.count))")
            } catch {
                failedMessages.append("\(poolName)：\(error.localizedDescription)")
            }
        }

        if fetchedAll.isEmpty {
            onBanner?(failedMessages.first ?? "未获取到任何破幕记录。", true)
            return false
        }

        do {
            let merged = try await storage.mergePulls(fetchedAll)
            pulls = merged.all
            rebuildGachaDerivedState()

            if relayAPIProvider?() != nil {
                await pushPullsToRelayServer(fetchedAll)
            }

            if failedMessages.isEmpty {
                onBanner?("已导入 \(succeededPools.joined(separator: "、"))，新增 \(merged.added) 条，共 \(merged.all.count) 条", false)
            } else {
                onBanner?("已导入新增 \(merged.added) 条；部分失败：\(failedMessages.first ?? "")", false)
            }
            return true
        } catch {
            onBanner?(error.localizedDescription, true)
            return false
        }
    }

    func refreshLocalNodeStatus() async {
        guard let localAPI = localAPIProvider?() else {
            localNodeStatus = nil
            localNodeError = nil
            return
        }
        do {
            localNodeStatus = try await localAPI.fetchSilverLocalStatus()
            localNodeError = nil
        } catch {
            localNodeStatus = nil
            localNodeError = "无法连接电脑节点：\(error.localizedDescription)"
        }
    }

    /// Triggers read-only `cef3*.log` scan on the connected Windows LAN PC node, merges pulls locally,
    /// and backs them up to the primary Relay server if paired.
    @discardableResult
    func scanFromLocalNode() async -> Bool {
        guard let localAPI = localAPIProvider?() else {
            let msg = "请先在设置中配对 Windows 局域网电脑节点。"
            localScanFeedback = msg
            localScanFeedbackIsError = true
            onBanner?(msg, true)
            return false
        }
        guard !isScanningLocal else { return false }
        isScanningLocal = true
        localScanFeedback = nil
        localScanFeedbackIsError = false
        defer { isScanningLocal = false }

        do {
            let resp = try await localAPI.scanSilverPalaceLocal()
            lastLocalScanResults = resp.poolResults
            localNodeError = nil

            var mergedAdded = 0
            if !resp.pulls.isEmpty {
                let existingIds = Set(pulls.map(\.id))
                let deltaForCloud = resp.pulls.filter { !existingIds.contains($0.id) }
                let merged = try await storage.mergePulls(resp.pulls)
                mergedAdded = merged.added
                pulls = merged.all
                rebuildGachaDerivedState()

                if relayAPIProvider?() != nil, !deltaForCloud.isEmpty {
                    await pushPullsToRelayServer(deltaForCloud)
                }
            }

            await refreshLocalNodeStatus()

            if resp.discoveredCount == 0 {
                if !resp.pulls.isEmpty {
                    let msg = "已从电脑节点同步存档的 \(resp.pulls.count) 条记录（新增 \(mergedAdded) 条）"
                    localScanFeedback = msg
                    localScanFeedbackIsError = false
                    onBanner?(msg, false)
                    return true
                }
                let msg = resp.message ?? "电脑日志中未找到破幕链接，请先在电脑运行 silver-capture.ps1 抓取。"
                localScanFeedback = msg
                localScanFeedbackIsError = true
                onBanner?(msg, true)
                return false
            }

            let okPools = resp.poolResults.filter { $0.status == "ok" }
            let errPools = resp.poolResults.filter { $0.status != "ok" }
            if okPools.isEmpty {
                if !resp.pulls.isEmpty {
                    let msg = "已同步电脑节点存档的 \(resp.pulls.count) 条记录（新增 \(mergedAdded) 条），但本次 \(errPools.count) 个卡池票据均已失效，请先在电脑运行 silver-capture.ps1"
                    localScanFeedback = msg
                    localScanFeedbackIsError = true
                    onBanner?(msg, true)
                    // Return false so `SilverGachaImportSheet` stays open to display per-pool error details.
                    return false
                }
                let firstErr = errPools.first
                let msg = resp.message ?? "电脑节点抓取失败（\(firstErr?.poolName ?? "破幕")）：\(firstErr?.error ?? "官方票据为一次性用完即焚，请先在电脑运行 silver-capture.ps1 抓取")"
                localScanFeedback = msg
                localScanFeedbackIsError = true
                onBanner?(msg, true)
                return false
            }

            let summary = okPools.map { "\($0.poolName)(\($0.fetched))" }.joined(separator: "、")
            let suffix = errPools.isEmpty ? "" : "；\(errPools.count) 个池需重新点开"
            let msg = "电脑节点同步完成：\(summary)，新增 \(mergedAdded) 条\(suffix)"
            localScanFeedback = msg
            localScanFeedbackIsError = false
            onBanner?(msg, false)
            return true
        } catch {
            let msg = "电脑节点扫描失败：\(error.localizedDescription)"
            localNodeError = msg
            localScanFeedback = msg
            localScanFeedbackIsError = true
            onBanner?(msg, true)
            return false
        }
    }

    func syncFromRelayServer(showToast: Bool = false) async {
        guard let api = relayAPIProvider?() else { return }
        guard !isSyncingCloud else { return }
        isSyncingCloud = true
        defer { isSyncingCloud = false }

        do {
            let remote = try await api.fetchSilverSync()
            let merged = try await storage.mergePulls(remote.pulls)
            pulls = merged.all
            rebuildGachaDerivedState()

            let remoteIds = Set(remote.pulls.map(\.id))
            let missingPulls = merged.all.filter { !remoteIds.contains($0.id) }
            var pushError: String? = nil
            if !missingPulls.isEmpty {
                do {
                    _ = try await api.pushSilverSync(pulls: missingPulls)
                } catch {
                    pushError = error.localizedDescription
                }
            }

            lastCloudSyncText = SharedDateFormatters.formatDate(Date(), format: "MM-dd HH:mm")
            if let pushError {
                onBanner?("云端拉取完成（新增 \(merged.added) 条），但本地记录回推失败：\(pushError)", true)
            } else if showToast {
                onBanner?("云端同步完成：新增 \(merged.added) 条，共 \(merged.all.count) 条破幕记录", false)
            }
        } catch {
            if showToast || error is SilverStorageError {
                onBanner?("云端同步失败：\(error.localizedDescription)", true)
            }
        }
    }

    private func pushPullsToRelayServer(_ records: [SilverPullRecord]) async {
        guard let api = relayAPIProvider?(), !records.isEmpty else { return }
        do {
            _ = try await api.pushSilverSync(pulls: records)
            lastCloudSyncText = SharedDateFormatters.formatDate(Date(), format: "MM-dd HH:mm")
        } catch {
            onBanner?("破幕记录回推至 Relay 失败：\(error.localizedDescription)", true)
        }
    }

    func exportBackupData() async throws -> Data {
        try await storage.exportBackupData()
    }

    @discardableResult
    func importBackupJSON(_ data: Data) async -> Bool {
        guard !isImportingGacha else { return false }
        isImportingGacha = true
        defer { isImportingGacha = false }
        do {
            let existingIds = Set(pulls.map(\.id))
            let res = try await storage.importBackupData(data)
            pulls = res.all
            ownership = res.ownership
            rebuildGachaDerivedState()
            let delta = res.all.filter { !existingIds.contains($0.id) }
            if relayAPIProvider?() != nil, !delta.isEmpty {
                await pushPullsToRelayServer(delta)
            }
            onBanner?("备份导入完成：新增 \(res.added) 条，共 \(res.all.count) 条破幕记录", false)
            return true
        } catch {
            onBanner?(error.localizedDescription, true)
            return false
        }
    }

    // MARK: - Helpers

    private func rebuildCodexIndices() {
        var charMap: [String: SilverCharacterSummary] = [:]
        charMap.reserveCapacity(codex.characters.count * 2)
        for ch in codex.characters {
            for key in ch.matchKeys where charMap[key] == nil {
                charMap[key] = ch
            }
        }
        charactersByMatchKey = charMap

        var motiveMap: [String: SilverMotive] = [:]
        motiveMap.reserveCapacity(codex.motives.count)
        for mv in codex.motives where !mv.name.isEmpty && motiveMap[mv.name] == nil {
            motiveMap[mv.name] = mv
        }
        motivesByName = motiveMap
    }

    private func rebuildPullCountIndex() {
        var counts: [String: Int] = [:]
        for pull in pulls where !pull.itemName.isEmpty {
            counts[pull.itemName, default: 0] += 1
        }
        pullCountsByItemName = counts
    }

    private func rebuildGachaDerivedState() {
        let summaries = SilverGachaAnalyzer.summarizePools(from: pulls)
        poolSummaries = summaries
        if !summaries.contains(where: { $0.poolId == selectedPoolId }),
           let first = summaries.first {
            selectedPoolId = first.poolId
        }
    }
}
