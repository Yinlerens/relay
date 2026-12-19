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
    ) async throws -> WuwaMultiGoldBundle?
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
    var engineLoadError: String? = nil
    var calcError: String? = nil

    @ObservationIgnored private var calcTask: Task<Void, Never>? = nil
    @ObservationIgnored private(set) var calcGeneration: UInt64 = 0
    @ObservationIgnored private var plannerTask: Task<Void, Never>? = nil
    @ObservationIgnored private var plannerGeneration: UInt64 = 0
    @ObservationIgnored private var syncTask: Task<Void, Never>? = nil
    @ObservationIgnored private var authGeneration: UInt64 = 0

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

        do {
            if let saved = try await storage.loadSnapshot() {
                snapshot = saved
            }
        } catch {
            onBanner?(error.localizedDescription, true)
        }
        snapshot.loggedIn = (session != nil)

        if let roleId = activeGameRole?.roleId {
            detailsByRoleId = await storage.loadAllDetails(gameRoleId: roleId)
            historyByRoleId = await storage.loadAllHistories(gameRoleId: roleId)
            await recomputeAllScoresAndTimelines()
        }

        do {
            pulls = try await storage.loadPulls()
        } catch {
            pulls = []
            onBanner?(error.localizedDescription, true)
        }
        await recomputeGachaPools()
        await recomputeGachaPlan()

        await loadTeamPresetsIfNeeded()
        await recomputeCalcLab()
        await syncFromRelayServer(showToast: false)
    }

    func loadTeamPresetsIfNeeded() async {
        engineLoadError = nil
        do {
            let loadedPresets = try await WuwaJSEngine.shared.listTeamPresets()
            guard !loadedPresets.isEmpty else {
                engineLoadError = "伤害计算引擎未返回任何配队预设。"
                return
            }
            presets = loadedPresets
            pickBestInitialPresetIfUnset()
        } catch {
            engineLoadError = error.localizedDescription
        }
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
            || (21_000_000..<22_000_000).contains(record.resourceId)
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
            let pullMerge = try await storage.mergePulls(remote.pulls)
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
                let histMerge = try await storage.mergeHistories(gameRoleId: gid, incoming: items)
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
            var pushError: String? = nil
            if !missingPulls.isEmpty || !missingHistories.isEmpty {
                do {
                    _ = try await api.pushWuwaSync(
                        pulls: missingPulls.isEmpty ? nil : missingPulls,
                        histories: missingHistories.isEmpty ? nil : missingHistories
                    )
                } catch {
                    pushError = error.localizedDescription
                }
            }

            lastCloudSyncText = "抽卡 \(pulls.count) · 声骸 \(historyByRoleId.values.reduce(0) { $0 + $1.count })"
            if let pushError {
                onBanner?("已拉取 Relay 记录，但本地数据回推失败：\(pushError)", true)
            } else if showToast {
                onBanner?(
                    "已从 Relay 同步（抽卡 \(pulls.count) 条，声骸快照 \(remote.histories.count) 条，新增 \(totalHistAdded) 条）",
                    false
                )
            }
        } catch {
            if showToast || error is WuwaStorageError {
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
        do {
            _ = try await api.pushWuwaSync(pulls: nil, histories: entries)
        } catch {
            onBanner?("声骸历史回推至 Relay 失败：\(error.localizedDescription)", true)
        }
    }

    private func pushLocalHistoriesToRelay(gameRoleId: String) async {
        let entries = await storage.loadAllHistoriesList(gameRoleId: gameRoleId)
        await pushHistoriesToRelay(entries)
    }

    private func pushPullsToRelay(_ records: [WuwaPullRecord]) async {
        guard let api = relayAPIProvider?(), !records.isEmpty else { return }
        do {
            _ = try await api.pushWuwaSync(pulls: records, histories: nil)
        } catch {
            onBanner?("唤取记录回推至 Relay 失败：\(error.localizedDescription)", true)
        }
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

    private func saveKeychainSession(_ newSession: WuwaSecureSession) throws {
        let data = try JSONEncoder().encode(newSession)
        guard let raw = String(data: data, encoding: .utf8) else {
            throw WuwaAPIError.decodeError("无法编码库街区会话。")
        }
        try KeychainStore.save(raw, for: .kuroSession)
        session = newSession
    }

    func getOrCreateDeviceId() -> String {
        if let existing = KeychainStore.string(for: .kuroDeviceId), !existing.isEmpty {
            return existing
        }
        let fresh = UUID().uuidString.lowercased()
        try? KeychainStore.save(fresh, for: .kuroDeviceId)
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
        let devId = getOrCreateDeviceId()
        do {
            let newSession = try await WuwaKuroAPI.loginWithSms(mobile: mobile, code: code, deviceId: devId)
            let fetched = try await WuwaKuroAPI.fetchSnapshot(session: newSession)
            try KeychainStore.save(devId, for: .kuroDeviceId)
            try saveKeychainSession(fetched.resolvedSession)
            authGeneration &+= 1
            snapshot = fetched.snapshot
            try await storage.saveSnapshot(fetched.snapshot)
            if let gid = activeGameRole?.roleId {
                detailsByRoleId = await storage.loadAllDetails(gameRoleId: gid)
                historyByRoleId = await storage.loadAllHistories(gameRoleId: gid)
            }
            await hydrateAllResonatorDetails()
            await syncFromRelayServer(showToast: false)
            onBanner?("已登录并同步鸣潮角色面板", false)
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
        let trimmedCustom = customDeviceId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let devId = trimmedCustom.isEmpty ? getOrCreateDeviceId() : trimmedCustom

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
            try KeychainStore.save(devId, for: .kuroDeviceId)
            try saveKeychainSession(fetched.resolvedSession)
            authGeneration &+= 1
            snapshot = fetched.snapshot
            try await storage.saveSnapshot(fetched.snapshot)
            if let gid = activeGameRole?.roleId {
                detailsByRoleId = await storage.loadAllDetails(gameRoleId: gid)
                historyByRoleId = await storage.loadAllHistories(gameRoleId: gid)
            }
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
        authGeneration &+= 1
        syncTask?.cancel()
        syncTask = nil
        calcTask?.cancel()
        calcTask = nil
        calcGeneration &+= 1
        plannerTask?.cancel()
        plannerTask = nil
        plannerGeneration &+= 1
        isSyncing = false
        isEvaluatingCalc = false
        isEvaluatingLabExtras = false
        calcError = nil

        KeychainStore.delete(.kuroSession)
        session = nil
        snapshot = .signedOut
        detailsByRoleId = [:]
        scoresByRoleId = [:]
        historyByRoleId = [:]
        timelineByRoleId = [:]
        weightTablesByRoleId = [:]
        loadingDetailIds = []
        detailErrors = [:]
        sandboxOverrides = [:]
        lastCloudSyncText = nil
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
        guard let currentSession = session else { return }
        guard !isSyncing else { return }

        let capturedGen = authGeneration
        let requestedRole = roleId ?? snapshot.selectedRoleId

        isSyncing = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.authGeneration == capturedGen {
                    self.isSyncing = false
                }
            }
            do {
                let fetched = try await WuwaKuroAPI.fetchSnapshot(session: currentSession, requestedRoleId: requestedRole)
                guard !Task.isCancelled, self.authGeneration == capturedGen, self.session != nil else { return }
                try self.saveKeychainSession(fetched.resolvedSession)
                self.snapshot = fetched.snapshot
                try await self.storage.saveSnapshot(fetched.snapshot)
                guard !Task.isCancelled, self.authGeneration == capturedGen else { return }
                if let gid = self.activeGameRole?.roleId {
                    self.detailsByRoleId = await self.storage.loadAllDetails(gameRoleId: gid)
                    self.historyByRoleId = await self.storage.loadAllHistories(gameRoleId: gid)
                }
                if forceDetails {
                    await self.hydrateAllResonatorDetails(expectedAuthGeneration: capturedGen)
                } else {
                    await self.recomputeAllScoresAndTimelines()
                    await self.recomputeCalcLab()
                }
                guard !Task.isCancelled, self.authGeneration == capturedGen else { return }
                await self.syncFromRelayServer(showToast: false)
                self.onBanner?("已同步鸣潮角色面板", false)
            } catch is CancellationError {
                return
            } catch {
                guard self.authGeneration == capturedGen else { return }
                self.onBanner?(error.localizedDescription, true)
            }
        }
        syncTask = task
        await task.value
        if syncTask == task {
            syncTask = nil
        }
    }

    func hydrateAllResonatorDetails(expectedAuthGeneration: UInt64? = nil) async {
        let capturedGen = expectedAuthGeneration ?? authGeneration
        guard let currentSession = session, let role = activeGameRole, !snapshot.resonators.isEmpty else { return }
        let ids = snapshot.resonators.map(\.roleId)
        do {
            let details = try await WuwaKuroAPI.fetchResonatorDetails(session: currentSession, role: role, resonatorIds: ids)
            guard !Task.isCancelled, authGeneration == capturedGen, session != nil else { return }
            var addedEntries: [WuwaResonatorHistoryEntry] = []
            for detail in details {
                guard !Task.isCancelled, authGeneration == capturedGen else { return }
                detailsByRoleId[detail.role.roleId] = detail
                let saved = try await storage.saveDetailWithDelta(gameRoleId: role.roleId, detail: detail)
                guard !Task.isCancelled, authGeneration == capturedGen else { return }
                historyByRoleId[detail.role.roleId] = saved.history
                if !saved.added.isEmpty {
                    addedEntries.append(contentsOf: saved.added)
                }
            }
            await recomputeAllScoresAndTimelines()
            pickBestInitialPresetIfUnset()
            await recomputeCalcLab()
            guard !Task.isCancelled, authGeneration == capturedGen else { return }
            if !addedEntries.isEmpty {
                await pushHistoriesToRelay(addedEntries)
            }
        } catch is CancellationError {
            return
        } catch {
            guard authGeneration == capturedGen else { return }
            if error is WuwaStorageError {
                onBanner?(error.localizedDescription, true)
            }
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
        guard let currentSession = session, let role = activeGameRole else {
            detailErrors[resonatorId] = "请先登录库街区账号。"
            return
        }
        let capturedGen = authGeneration
        loadingDetailIds.insert(resonatorId)
        detailErrors[resonatorId] = nil
        defer { loadingDetailIds.remove(resonatorId) }

        do {
            let detail = try await fetchResonatorDetail(currentSession, role, resonatorId)
            guard !Task.isCancelled, authGeneration == capturedGen, session != nil else { return }
            detailsByRoleId[resonatorId] = detail
            let saved = try await storage.saveDetailWithDelta(gameRoleId: role.roleId, detail: detail)
            guard !Task.isCancelled, authGeneration == capturedGen else { return }
            historyByRoleId[resonatorId] = saved.history
            await computeScoreAndTimeline(for: resonatorId)
            await recomputeCalcLab()
            if !saved.added.isEmpty {
                await pushHistoriesToRelay(saved.added)
            }
        } catch is CancellationError {
            return
        } catch {
            guard authGeneration == capturedGen else { return }
            if error is WuwaStorageError {
                onBanner?(error.localizedDescription, true)
            }
            if let cached = try? await storage.loadDetail(gameRoleId: role.roleId, resonatorId: resonatorId) {
                detailsByRoleId[resonatorId] = cached
                historyByRoleId[resonatorId] = (try? await storage.loadHistory(gameRoleId: role.roleId, resonatorId: resonatorId)) ?? []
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
        guard !isImportingGacha else { return false }
        isImportingGacha = true
        defer { isImportingGacha = false }
        do {
            let res = try await WuwaKuroAPI.fetchConvenePulls(from: rawURL)
            let merged = try await storage.mergePulls(res.records)
            pulls = merged.all
            await recomputeGachaPools()
            syncPlannerFromCurrentPools()
            await pushPullsToRelay(res.records)
            if res.warnings.isEmpty {
                onBanner?("已读取 \(res.records.count) 条记录，新增 \(merged.added) 条", false)
            } else {
                onBanner?("已读取 \(res.records.count) 条（新增 \(merged.added) 条），部分卡池提示：\(res.warnings[0])", false)
            }
            return true
        } catch {
            onBanner?(error.localizedDescription, true)
            return false
        }
    }

    func importBackupJSON(_ data: Data) async -> Bool {
        guard !isImportingGacha else { return false }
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
        scheduleGachaPlanRecompute()
    }

    func scheduleGachaPlanRecompute() {
        plannerTask?.cancel()
        plannerGeneration &+= 1
        let scheduledGen = plannerGeneration
        let debounce = calcDebounce
        plannerTask = Task { [weak self] in
            if debounce > .zero {
                do {
                    try await Task.sleep(for: debounce)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            await self?.recomputeGachaPlan(expectedGeneration: scheduledGen)
        }
    }

    func recomputeGachaPlan(expectedGeneration: UInt64? = nil) async {
        let gen: UInt64
        if let expectedGeneration {
            guard !Task.isCancelled, plannerGeneration == expectedGeneration else { return }
            gen = expectedGeneration
        } else {
            plannerTask?.cancel()
            plannerTask = nil
            plannerGeneration &+= 1
            gen = plannerGeneration
        }
        let inputSnapshot = plannerInput
        if let res = try? await WuwaJSEngine.shared.calculateGachaPlan(input: inputSnapshot),
           !Task.isCancelled,
           plannerGeneration == gen {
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
                calcError = nil
            }
            return
        }

        var stringDetails: [String: WuwaResonatorDetail] = [:]
        for slot in preset.slots {
            guard let detail = detailsByRoleId[slot.roleId] else {
                if isCurrentCalcGeneration(gen) {
                    evalBundle = nil
                    calcError = nil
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

        calcError = nil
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
            if bundle.result == nil {
                calcError = "伤害计算引擎未返回当前配队的计算结果。"
            }
        } catch is CancellationError {
            return
        } catch {
            guard isCurrentCalcGeneration(gen) else { return }
            evalBundle = nil
            calcError = error.localizedDescription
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
        let goldRes = (try? await calcEvaluator.evaluateMultiGold(pid, stringDetails, budget, opts, overrides)) ?? nil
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
