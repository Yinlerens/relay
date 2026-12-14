import Foundation
import Observation

/// Abstraction over `WuwaJSEngine` Calc Lab operations so `WuwaStore` can run live JavaScriptCore
/// evaluations in production and deterministic cancellation/generation tests in `WuwaEngineTests`.
struct WuwaCalcLabEvaluator: Sendable {
    var evaluateTeam: @Sendable (
        String,
        [String: WuwaResonatorDetail],
        WuwaCalcOptions,
        [String: WuwaSlotSandboxOverride]
    ) async throws -> WuwaTeamEvalBundle
    var listCompatibleWeapons: @Sendable (Int) async throws -> [WuwaCompatibleWeapon]
    var evaluateMultiGold: @Sendable (
        String,
        [String: WuwaResonatorDetail],
        Int,
        WuwaCalcOptions,
        [String: WuwaSlotSandboxOverride]
    ) async throws -> WuwaMultiGoldBundle
    var evaluateSandboxLadders: @Sendable (
        String,
        [String: WuwaResonatorDetail],
        Int,
        WuwaCalcOptions,
        [String: WuwaSlotSandboxOverride]
    ) async throws -> WuwaSandboxLadders
    var evaluateSensitivity: @Sendable (
        String,
        [String: WuwaResonatorDetail],
        Int,
        WuwaCalcOptions,
        [String: WuwaSlotSandboxOverride]
    ) async throws -> WuwaSensitivityBundle
    var evaluateGraduation: @Sendable (
        String,
        [String: WuwaResonatorDetail],
        Int,
        WuwaCalcOptions,
        [String: WuwaSlotSandboxOverride]
    ) async throws -> WuwaGraduationReport?
    var evaluateErCheckup: @Sendable (
        String,
        [String: WuwaResonatorDetail],
        WuwaCalcOptions,
        [String: WuwaSlotSandboxOverride]
    ) async throws -> [WuwaMemberErCheckup]
    var evaluateTeamHistory: @Sendable (
        String,
        [String: WuwaResonatorDetail],
        [String: [WuwaResonatorHistoryEntry]],
        WuwaCalcOptions
    ) async throws -> WuwaTeamDamageHistorySummary?

    static let live = WuwaCalcLabEvaluator(
        evaluateTeam: {
            try await WuwaJSEngine.shared.evaluateTeam(
                presetId: $0,
                detailsByRoleId: $1,
                options: $2,
                overrides: $3
            )
        },
        listCompatibleWeapons: {
            try await WuwaJSEngine.shared.listCompatibleWeapons(weaponTypeId: $0)
        },
        evaluateMultiGold: {
            try await WuwaJSEngine.shared.evaluateMultiGold(
                presetId: $0,
                detailsByRoleId: $1,
                budgetGold: $2,
                options: $3,
                overrides: $4
            )
        },
        evaluateSandboxLadders: {
            try await WuwaJSEngine.shared.evaluateSandboxLadders(
                presetId: $0,
                detailsByRoleId: $1,
                slotIndex: $2,
                options: $3,
                overrides: $4
            )
        },
        evaluateSensitivity: {
            try await WuwaJSEngine.shared.evaluateSensitivity(
                presetId: $0,
                detailsByRoleId: $1,
                slotIndex: $2,
                options: $3,
                overrides: $4
            )
        },
        evaluateGraduation: {
            try await WuwaJSEngine.shared.evaluateGraduation(
                presetId: $0,
                detailsByRoleId: $1,
                slotIndex: $2,
                options: $3,
                overrides: $4
            )
        },
        evaluateErCheckup: {
            try await WuwaJSEngine.shared.evaluateErCheckup(
                presetId: $0,
                detailsByRoleId: $1,
                options: $2,
                overrides: $3
            )
        },
        evaluateTeamHistory: {
            try await WuwaJSEngine.shared.evaluateTeamHistory(
                presetId: $0,
                detailsByRoleId: $1,
                historiesByRoleId: $2,
                options: $3
            )
        }
    )
}

@MainActor
@Observable
final class WuwaStore {
    typealias ResonatorDetailFetcher = @Sendable (WuwaSecureSession, WuwaCommunityRole, Int) async throws -> WuwaResonatorDetail

    // MARK: - Navigation & Chrome
    var section: WuwaSection = .roles
    var hasBootstrapped = false
    var isSyncingCloud = false
    var lastCloudSyncText: String? = nil
    @ObservationIgnored var onBanner: ((String, Bool) -> Void)? = nil
    @ObservationIgnored var relayAPIProvider: (@MainActor () -> RelayAPI?)? = nil
    @ObservationIgnored var historyPushHandler: (@MainActor ([WuwaResonatorHistoryEntry]) async -> Void)? = nil

    @ObservationIgnored private let storage: WuwaStorage
    @ObservationIgnored private let calcEvaluator: WuwaCalcLabEvaluator
    @ObservationIgnored private let fetchResonatorDetail: ResonatorDetailFetcher
    @ObservationIgnored private let calcDebounce: Duration

    // MARK: - Account & Community
    var session: WuwaSecureSession? = nil
    var snapshot: WuwaCommunitySnapshot = .signedOut
    var isSyncing = false
    var authBusy: String? = nil

    // MARK: - Resonators, Scores & Echo History
    var detailsByRoleId: [Int: WuwaResonatorDetail] = [:]
    var scoresByRoleId: [Int: WuwaEchoLoadoutScore] = [:]
    var historyByRoleId: [Int: [WuwaResonatorHistoryEntry]] = [:]
    var timelineByRoleId: [Int: [WuwaComputedTimelineItem]] = [:]
    var weightTablesByRoleId: [Int: WuwaEchoWeightTable] = [:]
    var loadingDetailIds: Set<Int> = []
    var detailErrors: [Int: String] = [:]

    // MARK: - Gacha & Planner
    var pulls: [WuwaPullRecord] = []
    var pools: [WuwaPoolHistory] = []
    var selectedPoolType: Int = 1
    var isImportingGacha = false
    var plannerInput = WuwaGachaPlannerInput()
    var plannerResult: WuwaGachaPlanResult? = nil

    // MARK: - Calc Lab
    var presets: [WuwaTeamPresetSummary] = []
    var selectedPresetId: String = ""
    var calcOptions = WuwaCalcOptions()
    var sandboxOverrides: [String: WuwaSlotSandboxOverride] = [:]
    var evalBundle: WuwaTeamEvalBundle? = nil
    var multiGoldBudget: Int = 2
    var multiGoldBundle: WuwaMultiGoldBundle? = nil
    var selectedLabSlot: Int = 0
    var compatibleWeaponsByType: [Int: [WuwaCompatibleWeapon]] = [:]
    var sandboxLadders: WuwaSandboxLadders? = nil
    var sensitivityBundle: WuwaSensitivityBundle? = nil
    var graduationReport: WuwaGraduationReport? = nil
    var erCheckup: [WuwaMemberErCheckup] = []
    var teamHistory: WuwaTeamDamageHistorySummary? = nil
    var isEvaluatingCalc = false
    var isEvaluatingLabExtras = false

    @ObservationIgnored private var calcTask: Task<Void, Never>? = nil
    @ObservationIgnored private(set) var calcGeneration: UInt64 = 0

    init(
        storage: WuwaStorage = .shared,
        calcEvaluator: WuwaCalcLabEvaluator = .live,
        fetchResonatorDetail: @escaping ResonatorDetailFetcher = { session, role, resonatorId in
            try await WuwaKuroAPI.fetchResonatorDetail(session: session, role: role, resonatorId: resonatorId)
        },
        calcDebounce: Duration = .milliseconds(40),
        loadPersistedSession: Bool = true
    ) {
        self.storage = storage
        self.calcEvaluator = calcEvaluator
        self.fetchResonatorDetail = fetchResonatorDetail
        self.calcDebounce = calcDebounce
        if loadPersistedSession {
            loadKeychainSession()
        }
    }

    var activeGameRole: WuwaCommunityRole? {
        snapshot.roles.first(where: { $0.roleId == snapshot.selectedRoleId })
            ?? snapshot.roles.first(where: \.isDefault)
            ?? snapshot.roles.first
    }

    // MARK: - Bootstrap

    func bootstrapIfNeeded() async {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true

        if let saved = await storage.loadSnapshot() {
            snapshot = saved
        }
        snapshot.loggedIn = (session != nil)

        if let roleId = activeGameRole?.roleId {
            detailsByRoleId = await storage.loadAllDetails(gameRoleId: roleId)
            historyByRoleId = await storage.loadAllHistories(gameRoleId: roleId)
            await recomputeAllScoresAndTimelines()
        }

        pulls = await storage.loadPulls()
        await recomputeGachaPools()
        await recomputeGachaPlan()

        if let loadedPresets = try? await WuwaJSEngine.shared.listTeamPresets(), !loadedPresets.isEmpty {
            presets = loadedPresets
            pickBestInitialPreset()
        }
        await recomputeCalcLab()
        await syncFromRelayServer(showToast: false)
    }

    func resonatorIconURL(for roleId: Int) -> String {
        if let fromSnap = snapshot.resonators.first(where: { $0.roleId == roleId })?.iconUrl, !fromSnap.isEmpty {
            return fromSnap
        }
        if let fromDetail = detailsByRoleId[roleId]?.role.iconUrl, !fromDetail.isEmpty {
            return fromDetail
        }
        return ""
    }

    func gachaItemIconURL(for record: WuwaPullRecord) -> String {
        let isWeapon = record.resourceType.contains("武器")
            || record.resourceId >= 21_000_000
            || [2, 4, 9, 11, 13].contains(record.poolType)
        if isWeapon {
            for detail in detailsByRoleId.values {
                if let w = detail.weapon,
                   (w.weaponId == record.resourceId || (!record.name.isEmpty && w.name == record.name)),
                   !w.iconUrl.isEmpty {
                    return w.iconUrl
                }
            }
            return ""
        }
        let byId = resonatorIconURL(for: record.resourceId)
        if !byId.isEmpty { return byId }
        if !record.name.isEmpty,
           let match = snapshot.resonators.first(where: { $0.name == record.name })?.iconUrl,
           !match.isEmpty {
            return match
        }
        return ""
    }

    /// Pulls PC/remote WaveShelf gacha pulls & resonator echo histories from the authenticated Relay server,
    /// merges them idempotently with local storage, and pushes any newer local-only records back up.
    func syncFromRelayServer(showToast: Bool = false) async {
        guard let api = relayAPIProvider?() else { return }
        guard !isSyncingCloud else { return }
        isSyncingCloud = true
        defer { isSyncingCloud = false }

        do {
            let remote = try await api.fetchWuwaSync(gameRoleId: nil)

            let prevPullsCount = pulls.count
            let pullMerge = await storage.mergePulls(remote.pulls)
            pulls = pullMerge.all
            await recomputeGachaPools()
            if prevPullsCount == 0 || pullMerge.added > 0 {
                syncPlannerFromCurrentPools()
            } else {
                await recomputeGachaPlan()
            }

            let grouped = Dictionary(grouping: remote.histories) { entry -> String in
                let gid = entry.gameRoleId.trimmingCharacters(in: .whitespacesAndNewlines)
                return gid.isEmpty ? (activeGameRole?.roleId ?? "default") : gid
            }
            var totalHistAdded = 0
            for (gid, items) in grouped {
                let histMerge = await storage.mergeHistories(gameRoleId: gid, incoming: items)
                totalHistAdded += histMerge.added
            }

            let targetRoleId = activeGameRole?.roleId ?? (grouped.count == 1 ? grouped.keys.first : nil)
            if let gid = targetRoleId {
                detailsByRoleId = await storage.loadAllDetails(gameRoleId: gid)
                historyByRoleId = await storage.loadAllHistories(gameRoleId: gid)
                await recomputeAllScoresAndTimelines()
                pickBestInitialPresetIfUnset()
                await recomputeCalcLab()
            }

            // Push any local-only pulls or histories back to Relay server so multi-device stays aligned
            let remotePullIds = Set(remote.pulls.map(\.id))
            let missingPulls = pulls.filter { !remotePullIds.contains($0.id) }
            var missingHistories: [WuwaResonatorHistoryEntry] = []
            if let gid = targetRoleId {
                let remoteHistKeys = Set(
                    remote.histories
                        .filter { $0.gameRoleId == gid }
                        .map { "\($0.resonatorId)|\($0.fingerprint)|\($0.recordedAt)" }
                )
                for entries in historyByRoleId.values {
                    for entry in entries {
                        let key = "\(entry.resonatorId)|\(entry.fingerprint)|\(entry.recordedAt)"
                        if !remoteHistKeys.contains(key) {
                            missingHistories.append(entry)
                        }
                    }
                }
            }
            if !missingPulls.isEmpty || !missingHistories.isEmpty {
                _ = try? await api.pushWuwaSync(
                    pulls: missingPulls.isEmpty ? nil : missingPulls,
                    histories: missingHistories.isEmpty ? nil : missingHistories
                )
            }

            lastCloudSyncText = "抽卡 \(pulls.count) · 声骸 \(historyByRoleId.values.reduce(0) { $0 + $1.count })"
            if showToast {
                onBanner?(
                    "已从 Relay 同步（抽卡 \(pulls.count) 条，声骸快照 \(remote.histories.count) 条，新增 \(totalHistAdded) 条）",
                    false
                )
            }
        } catch {
            if showToast {
                onBanner?("Relay 历史同步失败：\(error.localizedDescription)", true)
            }
        }
    }

    private func pushHistoriesToRelay(_ entries: [WuwaResonatorHistoryEntry]) async {
        guard !entries.isEmpty else { return }
        if let handler = historyPushHandler {
            await handler(entries)
            return
        }
        guard let api = relayAPIProvider?() else { return }
        _ = try? await api.pushWuwaSync(pulls: nil, histories: entries)
    }

    private func pushLocalHistoriesToRelay(gameRoleId: String) async {
        let entries = await storage.loadAllHistoriesList(gameRoleId: gameRoleId)
        await pushHistoriesToRelay(entries)
    }

    private func pushPullsToRelay(_ records: [WuwaPullRecord]) async {
        guard let api = relayAPIProvider?(), !records.isEmpty else { return }
        _ = try? await api.pushWuwaSync(pulls: records, histories: nil)
    }

    // MARK: - Auth

    private func loadKeychainSession() {
        guard let raw = KeychainStore.string(for: .kuroSession),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(WuwaSecureSession.self, from: data) else {
            session = nil
            return
        }
        session = decoded
    }

    private func saveKeychainSession(_ newSession: WuwaSecureSession) {
        if let data = try? JSONEncoder().encode(newSession),
           let raw = String(data: data, encoding: .utf8) {
            KeychainStore.set(raw, for: .kuroSession)
        }
        session = newSession
    }

    func getOrCreateDeviceId() -> String {
        if let existing = KeychainStore.string(for: .kuroDeviceId), !existing.isEmpty {
            return existing
        }
        let fresh = UUID().uuidString.lowercased()
        KeychainStore.set(fresh, for: .kuroDeviceId)
        return fresh
    }

    func sendSmsCode(mobile: String, captcha: WuwaCaptchaPayload) async -> Bool {
        authBusy = "code"
        defer { authBusy = nil }
        do {
            try await WuwaKuroAPI.requestSmsCode(mobile: mobile, captcha: captcha, deviceId: getOrCreateDeviceId())
            onBanner?("验证码已发送，请查看短信", false)
            return true
        } catch {
            onBanner?(error.localizedDescription, true)
            return false
        }
    }

    func loginWithSms(mobile: String, code: String) async -> Bool {
        authBusy = "login"
        defer { authBusy = nil }
        do {
            let newSession = try await WuwaKuroAPI.loginWithSms(mobile: mobile, code: code, deviceId: getOrCreateDeviceId())
            saveKeychainSession(newSession)
            await refreshCommunity(forceDetails: true)
            return true
        } catch {
            onBanner?(error.localizedDescription, true)
            return false
        }
    }

    func loginWithToken(_ rawToken: String, deviceId customDeviceId: String?) async -> Bool {
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            onBanner?("请输入有效的库街区 Token", true)
            return false
        }
        let devId = customDeviceId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? customDeviceId!.trimmingCharacters(in: .whitespacesAndNewlines)
            : getOrCreateDeviceId()
        KeychainStore.set(devId, for: .kuroDeviceId)

        authBusy = "login"
        defer { authBusy = nil }
        let candidate = WuwaSecureSession(
            token: token,
            deviceId: devId,
            mobileMasked: "Token 导入",
            userId: "",
            userName: "",
            signature: ""
        )
        do {
            let fetched = try await WuwaKuroAPI.fetchSnapshot(session: candidate)
            saveKeychainSession(fetched.resolvedSession)
            snapshot = fetched.snapshot
            await storage.saveSnapshot(fetched.snapshot)
            await hydrateAllResonatorDetails()
            await syncFromRelayServer(showToast: false)
            onBanner?("已绑定库街区账号", false)
            return true
        } catch {
            onBanner?(error.localizedDescription, true)
            return false
        }
    }

    func logout() async {
        calcTask?.cancel()
        calcTask = nil
        calcGeneration &+= 1
        isEvaluatingCalc = false
        isEvaluatingLabExtras = false

        KeychainStore.delete(.kuroSession)
        session = nil
        snapshot = .signedOut
        detailsByRoleId = [:]
        scoresByRoleId = [:]
        historyByRoleId = [:]
        timelineByRoleId = [:]
        weightTablesByRoleId = [:]
        evalBundle = nil
        multiGoldBundle = nil
        sandboxLadders = nil
        sensitivityBundle = nil
        graduationReport = nil
        erCheckup = []
        teamHistory = nil
        await storage.clearCommunityData()
        onBanner?("已退出库街区账号", false)
    }

    // MARK: - Sync & Details

    func refreshCommunity(roleId: String? = nil, forceDetails: Bool = true) async {
        guard let session else { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            let fetched = try await WuwaKuroAPI.fetchSnapshot(session: session, requestedRoleId: roleId ?? snapshot.selectedRoleId)
            saveKeychainSession(fetched.resolvedSession)
            snapshot = fetched.snapshot
            await storage.saveSnapshot(fetched.snapshot)
            if let gid = activeGameRole?.roleId {
                detailsByRoleId = await storage.loadAllDetails(gameRoleId: gid)
                historyByRoleId = await storage.loadAllHistories(gameRoleId: gid)
            }
            if forceDetails {
                await hydrateAllResonatorDetails()
            } else {
                await recomputeAllScoresAndTimelines()
                await recomputeCalcLab()
            }
            await syncFromRelayServer(showToast: false)
            onBanner?("已同步鸣潮角色面板", false)
        } catch {
            onBanner?(error.localizedDescription, true)
        }
    }

    func hydrateAllResonatorDetails() async {
        guard let session, let role = activeGameRole, !snapshot.resonators.isEmpty else { return }
        let ids = snapshot.resonators.map(\.roleId)
        do {
            let details = try await WuwaKuroAPI.fetchResonatorDetails(session: session, role: role, resonatorIds: ids)
            var addedEntries: [WuwaResonatorHistoryEntry] = []
            for detail in details {
                detailsByRoleId[detail.role.roleId] = detail
                let saved = await storage.saveDetailWithDelta(gameRoleId: role.roleId, detail: detail)
                historyByRoleId[detail.role.roleId] = saved.history
                if !saved.added.isEmpty {
                    addedEntries.append(contentsOf: saved.added)
                }
            }
            await recomputeAllScoresAndTimelines()
            pickBestInitialPresetIfUnset()
            await recomputeCalcLab()
            if !addedEntries.isEmpty {
                await pushHistoriesToRelay(addedEntries)
            }
        } catch {
            if let gid = activeGameRole?.roleId {
                detailsByRoleId = await storage.loadAllDetails(gameRoleId: gid)
                historyByRoleId = await storage.loadAllHistories(gameRoleId: gid)
                await recomputeAllScoresAndTimelines()
                await recomputeCalcLab()
            }
        }
    }

    func loadResonatorDetail(_ resonatorId: Int, forceRefresh: Bool = false) async {
        if !forceRefresh, detailsByRoleId[resonatorId] != nil {
            if weightTablesByRoleId[resonatorId] == nil || timelineByRoleId[resonatorId] == nil {
                await computeScoreAndTimeline(for: resonatorId)
            }
            return
        }
        guard let session, let role = activeGameRole else {
            detailErrors[resonatorId] = "请先登录库街区账号。"
            return
        }
        loadingDetailIds.insert(resonatorId)
        detailErrors[resonatorId] = nil
        defer { loadingDetailIds.remove(resonatorId) }

        do {
            let detail = try await fetchResonatorDetail(session, role, resonatorId)
            detailsByRoleId[resonatorId] = detail
            let saved = await storage.saveDetailWithDelta(gameRoleId: role.roleId, detail: detail)
            historyByRoleId[resonatorId] = saved.history
            await computeScoreAndTimeline(for: resonatorId)
            await recomputeCalcLab()
            if !saved.added.isEmpty {
                await pushHistoriesToRelay(saved.added)
            }
        } catch {
            if let cached = await storage.loadDetail(gameRoleId: role.roleId, resonatorId: resonatorId) {
                detailsByRoleId[resonatorId] = cached
                historyByRoleId[resonatorId] = await storage.loadHistory(gameRoleId: role.roleId, resonatorId: resonatorId)
                await computeScoreAndTimeline(for: resonatorId)
            } else {
                detailErrors[resonatorId] = error.localizedDescription
            }
        }
    }

    private func computeScoreAndTimeline(for resonatorId: Int) async {
        guard let detail = detailsByRoleId[resonatorId] else { return }
        if let scored = try? await WuwaJSEngine.shared.scoreEchoLoadout(roleId: resonatorId, echoes: detail.echoes) {
            scoresByRoleId[resonatorId] = scored
        }
        if let table = try? await WuwaJSEngine.shared.echoWeightTable(roleId: resonatorId, attributeName: detail.role.attributeName) {
            weightTablesByRoleId[resonatorId] = table
        }
        let entries = historyByRoleId[resonatorId] ?? []
        if let timeline = try? await WuwaJSEngine.shared.buildResonatorTimeline(detail: detail, history: entries) {
            timelineByRoleId[resonatorId] = timeline
        }
    }

    private func recomputeAllScoresAndTimelines() async {
        for rid in detailsByRoleId.keys {
            await computeScoreAndTimeline(for: rid)
        }
    }

    // MARK: - Gacha

    func importConveneURL(_ rawURL: String) async -> Bool {
        isImportingGacha = true
        defer { isImportingGacha = false }
        do {
            let res = try await WuwaKuroAPI.fetchConvenePulls(from: rawURL)
            let merged = await storage.mergePulls(res.records)
            pulls = merged.all
            await recomputeGachaPools()
            syncPlannerFromCurrentPools()
            await pushPullsToRelay(res.records)
            onBanner?("已读取 \(res.records.count) 条记录，新增 \(merged.added) 条", false)
            return true
        } catch {
            onBanner?(error.localizedDescription, true)
            return false
        }
    }

    func importBackupJSON(_ data: Data) async -> Bool {
        isImportingGacha = true
        defer { isImportingGacha = false }
        do {
            let gid = activeGameRole?.roleId
            let merged = try await storage.importBackupData(data, gameRoleId: gid)
            pulls = merged.all
            if let gid {
                historyByRoleId = await storage.loadAllHistories(gameRoleId: gid)
                await recomputeAllScoresAndTimelines()
            }
            await recomputeGachaPools()
            syncPlannerFromCurrentPools()
            await pushPullsToRelay(merged.all)
            if let gid { await pushLocalHistoriesToRelay(gameRoleId: gid) }
            onBanner?("已导入备份，新增 \(merged.added) 条唤取、\(merged.historiesAdded) 条声骸记录", false)
            return true
        } catch {
            onBanner?(error.localizedDescription, true)
            return false
        }
    }

    func exportBackupData() async throws -> Data {
        try await storage.exportBackupData(gameRoleId: activeGameRole?.roleId)
    }

    func recomputeGachaPools() async {
        guard !pulls.isEmpty else {
            pools = []
            return
        }
        if let built = try? await WuwaJSEngine.shared.buildAllPools(pulls: pulls) {
            pools = built
            if !built.contains(where: { $0.poolType == selectedPoolType }), let first = built.first {
                selectedPoolType = first.poolType
            }
        }
    }

    func syncPlannerFromCurrentPools() {
        if let charPool = pools.first(where: { $0.poolType == 1 }) {
            plannerInput.charPity = min(79, max(0, charPool.currentPity))
            if let guaranteed = charPool.guaranteed {
                plannerInput.charGuaranteed = guaranteed
            }
        }
        if let weapPool = pools.first(where: { $0.poolType == 2 }) {
            plannerInput.weaponPity = min(79, max(0, weapPool.currentPity))
        }
        Task { await recomputeGachaPlan() }
    }

    func recomputeGachaPlan() async {
        if let res = try? await WuwaJSEngine.shared.calculateGachaPlan(input: plannerInput) {
            plannerResult = res
        }
    }

    // MARK: - Calc Lab

    func presetForRole(_ roleId: Int) -> WuwaTeamPresetSummary? {
        presets.first(where: { preset in
            preset.slots.contains(where: { $0.roleId == roleId }) &&
            preset.slots.allSatisfy { detailsByRoleId[$0.roleId] != nil }
        }) ?? presets.first(where: { preset in
            preset.slots.contains(where: { $0.roleId == roleId })
        })
    }

    func openInCalcLab(roleId: Int) {
        if let target = presetForRole(roleId) {
            selectPreset(target.id)
        }
        section = .calc
    }

    private func pickBestInitialPreset() {
        let ready = presets.first(where: { p in
            p.slots.allSatisfy { detailsByRoleId[$0.roleId] != nil }
        })
        selectedPresetId = ready?.id ?? presets.first?.id ?? ""
    }

    private func pickBestInitialPresetIfUnset() {
        if let cur = presets.first(where: { $0.id == selectedPresetId }),
           cur.slots.allSatisfy({ detailsByRoleId[$0.roleId] != nil }) {
            return
        }
        pickBestInitialPreset()
    }

    func selectPreset(_ id: String) {
        guard selectedPresetId != id else { return }
        selectedPresetId = id
        sandboxOverrides = [:]
        selectedLabSlot = 0
        scheduleCalcRecompute()
    }

    func updateSandboxOverride(slot: Int, _ update: (inout WuwaSlotSandboxOverride) -> Void) {
        let key = String(slot)
        var current = sandboxOverrides[key] ?? WuwaSlotSandboxOverride()
        update(&current)
        if current.isEmpty {
            sandboxOverrides.removeValue(forKey: key)
        } else {
            sandboxOverrides[key] = current
        }
        scheduleCalcRecompute()
    }

    func applyTeamOverrides(_ next: [String: WuwaSlotSandboxOverride], message: String? = nil) {
        sandboxOverrides = next.filter { !$0.value.isEmpty }
        scheduleCalcRecompute()
        if let message {
            onBanner?(message, false)
        }
    }

    func resetSandbox() {
        sandboxOverrides = [:]
        scheduleCalcRecompute()
    }

    func scheduleCalcRecompute() {
        calcTask?.cancel()
        calcGeneration &+= 1
        let scheduledGen = calcGeneration
        let debounce = calcDebounce
        calcTask = Task { [weak self] in
            if debounce > .zero {
                do {
                    try await Task.sleep(for: debounce)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            await self?.recomputeCalcLab(expectedGeneration: scheduledGen)
        }
    }

    private func isCurrentCalcGeneration(_ gen: UInt64) -> Bool {
        !Task.isCancelled && calcGeneration == gen
    }

    func recomputeCalcLab(expectedGeneration: UInt64? = nil) async {
        let gen: UInt64
        if let expectedGeneration {
            guard isCurrentCalcGeneration(expectedGeneration) else { return }
            gen = expectedGeneration
        } else {
            calcTask?.cancel()
            calcTask = nil
            calcGeneration &+= 1
            gen = calcGeneration
        }

        guard let preset = presets.first(where: { $0.id == selectedPresetId }) else {
            if isCurrentCalcGeneration(gen) {
                evalBundle = nil
            }
            return
        }

        var stringDetails: [String: WuwaResonatorDetail] = [:]
        for slot in preset.slots {
            guard let detail = detailsByRoleId[slot.roleId] else {
                if isCurrentCalcGeneration(gen) {
                    evalBundle = nil
                    multiGoldBundle = nil
                    sandboxLadders = nil
                    sensitivityBundle = nil
                    graduationReport = nil
                    erCheckup = []
                    teamHistory = nil
                }
                return
            }
            stringDetails[String(slot.roleId)] = detail
        }

        let budget = multiGoldBudget
        let slot = selectedLabSlot
        let opts = calcOptions
        let overrides = sandboxOverrides
        let pid = preset.id

        var stringHistories: [String: [WuwaResonatorHistoryEntry]] = [:]
        for s in preset.slots {
            if let h = historyByRoleId[s.roleId] {
                stringHistories[String(s.roleId)] = h
            }
        }

        isEvaluatingCalc = true
        defer {
            if calcGeneration == gen {
                isEvaluatingCalc = false
                isEvaluatingLabExtras = false
            }
        }

        do {
            let bundle = try await calcEvaluator.evaluateTeam(pid, stringDetails, opts, overrides)
            guard isCurrentCalcGeneration(gen) else { return }
            evalBundle = bundle
        } catch is CancellationError {
            return
        } catch {
            guard isCurrentCalcGeneration(gen) else { return }
            evalBundle = nil
            return
        }

        if calcGeneration == gen {
            isEvaluatingCalc = false
        }

        // Load compatible weapons for current sandbox slot
        if isCurrentCalcGeneration(gen),
           let slotRoleId = preset.slots[safe: slot]?.roleId,
           let wTypeId = detailsByRoleId[slotRoleId]?.role.weaponTypeId,
           compatibleWeaponsByType[wTypeId] == nil {
            if let weapons = try? await calcEvaluator.listCompatibleWeapons(wTypeId),
               isCurrentCalcGeneration(gen) {
                compatibleWeaponsByType[wTypeId] = weapons
            }
        }

        guard isCurrentCalcGeneration(gen) else { return }
        isEvaluatingLabExtras = true

        // Run secondary panels sequentially against the single-context JS actor with generation +
        // cancellation checks between each stage so rapid slider/chain edits preempt immediately
        // instead of queuing 6 un-cancellable child tasks and overwriting newer UI state.
        let goldRes = try? await calcEvaluator.evaluateMultiGold(pid, stringDetails, budget, opts, overrides)
        guard isCurrentCalcGeneration(gen) else { return }
        multiGoldBundle = goldRes

        let ladderRes = try? await calcEvaluator.evaluateSandboxLadders(pid, stringDetails, slot, opts, overrides)
        guard isCurrentCalcGeneration(gen) else { return }
        sandboxLadders = ladderRes

        let sensRes = try? await calcEvaluator.evaluateSensitivity(pid, stringDetails, slot, opts, overrides)
        guard isCurrentCalcGeneration(gen) else { return }
        sensitivityBundle = sensRes

        let gradRes = try? await calcEvaluator.evaluateGraduation(pid, stringDetails, slot, opts, overrides)
        guard isCurrentCalcGeneration(gen) else { return }
        graduationReport = gradRes

        let erRes = try? await calcEvaluator.evaluateErCheckup(pid, stringDetails, opts, overrides)
        guard isCurrentCalcGeneration(gen) else { return }
        erCheckup = erRes ?? []

        let histRes = try? await calcEvaluator.evaluateTeamHistory(pid, stringDetails, stringHistories, opts)
        guard isCurrentCalcGeneration(gen) else { return }
        teamHistory = histRes
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
