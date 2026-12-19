import Foundation
import Observation

@MainActor
@Observable
final class ZzzStore {
    typealias AgentDetailFetcher = @Sendable (Int, ZzzGameRole, ZzzSecureSession) async throws -> ZzzAgentDetail

    var hasBootstrapped = false
    var isSyncing = false
    var isSyncingCloud = false
    var authBusy: String? = nil
    var hydrationProgressText: String? = nil
    var lastCloudSyncText: String? = nil

    @ObservationIgnored var onBanner: ((String, Bool) -> Void)? = nil
    @ObservationIgnored var relayAPIProvider: (@MainActor () -> RelayAPI?)? = nil
    @ObservationIgnored var historyPushHandler: (@MainActor ([ZzzAgentHistoryEntry]) async -> Void)? = nil

    @ObservationIgnored private let storage: ZzzStorage
    @ObservationIgnored private let fetchAgentDetail: AgentDetailFetcher
    @ObservationIgnored private let hydrationDelay: Duration
    @ObservationIgnored private var rosterTask: Task<Void, Never>? = nil
    @ObservationIgnored private var hydrationTask: Task<Void, Never>? = nil
    @ObservationIgnored private var authGeneration: UInt64 = 0

    private struct ZzzDeviceFpCache: Codable, Sendable {
        var cn: String?
        var os: String?
    }

    var session: ZzzSecureSession? = nil
    var snapshot: ZzzCommunitySnapshot = .signedOut

    var detailsByAgentId: [Int: ZzzAgentDetail] = [:]
    var scoresByAgentId: [Int: ZzzDiscLoadoutScore] = [:]
    var historyByAgentId: [Int: [ZzzAgentHistoryEntry]] = [:]
    var timelineByAgentId: [Int: [ZzzComputedTimelineItem]] = [:]
    var planRulesByAgentId: [Int: Set<Int>] = [:]
    var loadingDetailIds: Set<Int> = []
    var detailErrors: [Int: String] = [:]

    init(
        storage: ZzzStorage = .shared,
        fetchAgentDetail: @escaping AgentDetailFetcher = { agentId, role, session in
            try await ZzzMiyousheAPI.fetchAvatarDetail(agentId: agentId, role: role, session: session)
        },
        hydrationDelay: Duration = .milliseconds(220),
        loadPersistedSession: Bool = true
    ) {
        self.storage = storage
        self.fetchAgentDetail = fetchAgentDetail
        self.hydrationDelay = hydrationDelay
        if loadPersistedSession {
            loadKeychainSession()
        }
    }

    var activeGameRole: ZzzGameRole? {
        snapshot.roles.first(where: { $0.gameUid == snapshot.selectedRoleId })
            ?? snapshot.roles.first(where: \.isChosen)
            ?? snapshot.roles.first
    }

    func agentBasic(for agentId: Int) -> ZzzAgentBasic? {
        snapshot.agents.first(where: { $0.id == agentId })
    }

    // MARK: - Bootstrap

    func bootstrapIfNeeded() async {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true

        do {
            planRulesByAgentId = try await storage.loadPlanRules()
        } catch {
            planRulesByAgentId = [:]
            onBanner?(error.localizedDescription, true)
        }
        do {
            if let saved = try await storage.loadSnapshot() {
                snapshot = saved
            }
        } catch {
            onBanner?(error.localizedDescription, true)
        }
        snapshot.loggedIn = (session != nil)

        if let roleId = activeGameRole?.gameUid {
            detailsByAgentId = await storage.loadAllDetails(gameRoleId: roleId)
            historyByAgentId = await storage.loadAllHistories(gameRoleId: roleId)
            recomputeAllScoresAndTimelines()
        }

        await syncFromRelayServer(showToast: false)
    }

    // MARK: - Auth

    private func loadKeychainSession() {
        guard let raw = KeychainStore.string(for: .zzzSession),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(ZzzSecureSession.self, from: data) else {
            session = nil
            return
        }
        session = decoded
    }

    private func saveKeychainSession(_ newSession: ZzzSecureSession) throws {
        let data = try JSONEncoder().encode(newSession)
        guard let raw = String(data: data, encoding: .utf8) else {
            throw ZzzAPIError.invalidResponse
        }
        try KeychainStore.save(raw, for: .zzzSession)
        session = newSession
    }

    func getOrCreateDeviceId() -> String {
        if let existing = KeychainStore.string(for: .zzzDeviceId), !existing.isEmpty {
            return existing
        }
        let fresh = UUID().uuidString.lowercased()
        try? KeychainStore.save(fresh, for: .zzzDeviceId)
        return fresh
    }

    private func loadDeviceFpCache(deviceId: String) -> ZzzDeviceFpCache {
        guard let raw = KeychainStore.string(for: .zzzDeviceFp), !raw.isEmpty else {
            return ZzzDeviceFpCache()
        }
        if raw.hasPrefix("{"),
           let data = raw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(ZzzDeviceFpCache.self, from: data) {
            return decoded
        }
        // Migrate legacy plain-string FP without letting an overseas dummy MD5 poison CN requests.
        let osDummy = String(ZzzMiyousheAPI.md5Hex(deviceId).prefix(13))
        if raw == osDummy {
            return ZzzDeviceFpCache(cn: nil, os: raw)
        }
        return ZzzDeviceFpCache(cn: raw, os: nil)
    }

    private func saveDeviceFpCache(_ cache: ZzzDeviceFpCache) {
        if let data = try? JSONEncoder().encode(cache),
           let raw = String(data: data, encoding: .utf8) {
            try? KeychainStore.save(raw, for: .zzzDeviceFp)
        }
    }

    func getOrFetchDeviceFp(deviceId: String, isOverseas: Bool) async -> String {
        var cache = loadDeviceFpCache(deviceId: deviceId)
        if isOverseas {
            if let existing = cache.os, !existing.isEmpty {
                return existing
            }
            let fp = String(ZzzMiyousheAPI.md5Hex(deviceId).prefix(13))
            cache.os = fp
            saveDeviceFpCache(cache)
            return fp
        }
        if let existing = cache.cn, !existing.isEmpty {
            return existing
        }
        let fp = await ZzzMiyousheAPI.fetchDeviceFp(deviceId: deviceId)
        cache.cn = fp
        saveDeviceFpCache(cache)
        return fp
    }

    func loginWithCookie(
        _ rawCookie: String,
        isOverseas: Bool = false,
        loginLabel: String = "米游社账号"
    ) async -> Bool {
        let cookie = ZzzMiyousheAPI.sanitizeCookie(rawCookie)
        guard !cookie.isEmpty else {
            onBanner?("未检测到有效的登录 Cookie", true)
            return false
        }

        authBusy = "login"
        defer { authBusy = nil }

        let deviceId = getOrCreateDeviceId()
        let initialFp = await getOrFetchDeviceFp(deviceId: deviceId, isOverseas: isOverseas)
        let accountId = ZzzMiyousheAPI.extractAccountId(from: cookie)

        do {
            let roleResult = try await ZzzMiyousheAPI.fetchGameRoles(
                cookie: cookie,
                isOverseas: isOverseas,
                deviceId: deviceId,
                deviceFp: initialFp
            )
            let resolvedFp: String
            if roleResult.resolvedOverseas == isOverseas {
                resolvedFp = initialFp
            } else {
                resolvedFp = await getOrFetchDeviceFp(deviceId: deviceId, isOverseas: roleResult.resolvedOverseas)
            }
            let newSession = ZzzSecureSession(
                cookie: cookie,
                deviceId: deviceId,
                deviceFp: resolvedFp,
                accountId: accountId,
                isOverseas: roleResult.resolvedOverseas,
                loginLabel: loginLabel
            )

            let preferredRole = roleResult.roles.first(where: \.isChosen) ?? roleResult.roles.first
            guard let targetRole = preferredRole else {
                throw ZzzAPIError.noBoundRole
            }

            let agents = try await ZzzMiyousheAPI.fetchAvatarBasic(role: targetRole, session: newSession)
            try saveKeychainSession(newSession)
            authGeneration &+= 1

            let nextSnapshot = ZzzCommunitySnapshot(
                loggedIn: true,
                roles: roleResult.roles,
                selectedRoleId: targetRole.gameUid,
                agents: agents,
                syncedAt: SharedDateFormatters.iso8601String()
            )
            snapshot = nextSnapshot
            try await storage.saveSnapshot(nextSnapshot)

            detailsByAgentId = await storage.loadAllDetails(gameRoleId: targetRole.gameUid)
            historyByAgentId = await storage.loadAllHistories(gameRoleId: targetRole.gameUid)
            planRulesByAgentId = (try? await storage.loadPlanRules()) ?? [:]
            recomputeAllScoresAndTimelines()

            await syncFromRelayServer(showToast: false)
            onBanner?("已绑定绝区零角色 \(targetRole.nickname)（\(agents.count) 位代理人）", false)
            return true
        } catch {
            onBanner?(error.localizedDescription, true)
            return false
        }
    }

    func logout() async {
        authGeneration &+= 1
        hydrationTask?.cancel()
        hydrationTask = nil
        rosterTask?.cancel()
        rosterTask = nil
        isSyncing = false

        KeychainStore.delete(.zzzSession)
        session = nil
        snapshot = .signedOut
        hydrationProgressText = nil
        detailsByAgentId = [:]
        scoresByAgentId = [:]
        historyByAgentId = [:]
        timelineByAgentId = [:]
        loadingDetailIds = []
        detailErrors = [:]
        lastCloudSyncText = nil
        await storage.clearCommunityData()
        onBanner?("已退出绝区零米游社账号", false)
    }

    // MARK: - Sync & Details

    func refreshRoster(roleId: String? = nil, hydrateDetails: Bool = false) async {
        guard let currentSession = session else { return }
        guard !isSyncing else { return }

        let capturedGen = authGeneration
        let desiredId = roleId ?? snapshot.selectedRoleId

        isSyncing = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.authGeneration == capturedGen {
                    self.isSyncing = false
                }
            }
            do {
                let rolesResp = try await ZzzMiyousheAPI.fetchGameRoles(
                    cookie: currentSession.cookie,
                    isOverseas: currentSession.isOverseas,
                    deviceId: currentSession.deviceId,
                    deviceFp: currentSession.deviceFp
                )
                guard !Task.isCancelled, self.authGeneration == capturedGen, self.session != nil else { return }
                guard let targetRole = rolesResp.roles.first(where: { $0.gameUid == desiredId })
                    ?? rolesResp.roles.first(where: \.isChosen)
                    ?? rolesResp.roles.first else {
                    throw ZzzAPIError.noBoundRole
                }

                let agents = try await ZzzMiyousheAPI.fetchAvatarBasic(role: targetRole, session: currentSession)
                guard !Task.isCancelled, self.authGeneration == capturedGen, self.session != nil else { return }
                let updatedSnapshot = ZzzCommunitySnapshot(
                    loggedIn: true,
                    roles: rolesResp.roles,
                    selectedRoleId: targetRole.gameUid,
                    agents: agents,
                    syncedAt: SharedDateFormatters.iso8601String()
                )
                self.snapshot = updatedSnapshot
                try await self.storage.saveSnapshot(updatedSnapshot)
                guard !Task.isCancelled, self.authGeneration == capturedGen else { return }

                self.detailsByAgentId = await self.storage.loadAllDetails(gameRoleId: targetRole.gameUid)
                self.historyByAgentId = await self.storage.loadAllHistories(gameRoleId: targetRole.gameUid)
                self.planRulesByAgentId = (try? await self.storage.loadPlanRules()) ?? [:]
                self.recomputeAllScoresAndTimelines()

                if hydrateDetails {
                    await self.hydrateAllAgentDetails(expectedAuthGeneration: capturedGen)
                }
                guard !Task.isCancelled, self.authGeneration == capturedGen else { return }
                await self.syncFromRelayServer(showToast: false)
                self.onBanner?("已同步绝区零代理人名单（\(agents.count) 位）", false)
            } catch is CancellationError {
                return
            } catch {
                guard self.authGeneration == capturedGen else { return }
                self.onBanner?(error.localizedDescription, true)
            }
        }
        rosterTask = task
        await task.value
        if rosterTask == task {
            rosterTask = nil
        }
    }

    func hydrateAllAgentDetails(expectedAuthGeneration: UInt64? = nil) async {
        let capturedGen = expectedAuthGeneration ?? authGeneration
        guard let currentSession = session, let role = activeGameRole, !snapshot.agents.isEmpty else { return }
        let orderedIds = snapshot.agents.reversed().map(\.id)
        let total = orderedIds.count

        hydrationTask?.cancel()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            var succeeded = 0
            var addedEntries: [ZzzAgentHistoryEntry] = []

            defer {
                if self.authGeneration == capturedGen {
                    self.hydrationProgressText = nil
                }
            }

            for (idx, agentId) in orderedIds.enumerated() {
                guard !Task.isCancelled, self.authGeneration == capturedGen, self.session != nil else { break }
                self.hydrationProgressText = "\(idx + 1)/\(total)"
                do {
                    let detail = try await self.fetchAgentDetail(agentId, role, currentSession)
                    guard !Task.isCancelled, self.authGeneration == capturedGen, self.session != nil else { break }
                    self.detailsByAgentId[agentId] = detail
                    let saved = try await self.storage.saveDetailWithDelta(gameRoleId: role.gameUid, detail: detail)
                    guard !Task.isCancelled, self.authGeneration == capturedGen, self.session != nil else { break }
                    self.historyByAgentId[agentId] = saved.history
                    if let list = detail.equipPlanInfo?.planEffectivePropertyList, !list.isEmpty {
                        self.planRulesByAgentId[agentId] = Set(list.map(\.id))
                    }
                    self.recomputeScoreAndTimeline(for: agentId)
                    if !saved.added.isEmpty {
                        addedEntries.append(contentsOf: saved.added)
                    }
                    succeeded += 1
                } catch let err as ZzzAPIError where err == .riskControl1034 || err == .cookieExpired {
                    if self.authGeneration == capturedGen {
                        self.onBanner?("已同步 \(succeeded)/\(total) 位，\(err.localizedDescription)", true)
                    }
                    break
                } catch is CancellationError {
                    break
                } catch {
                    if self.authGeneration == capturedGen {
                        self.detailErrors[agentId] = error.localizedDescription
                        if error is ZzzStorageError {
                            self.onBanner?(error.localizedDescription, true)
                        }
                    }
                }

                if idx + 1 < total, self.hydrationDelay > .zero {
                    do {
                        try await Task.sleep(for: self.hydrationDelay)
                    } catch {
                        break
                    }
                }
            }

            guard !Task.isCancelled, self.authGeneration == capturedGen, self.session != nil else { return }
            if !addedEntries.isEmpty {
                await self.pushHistoriesToRelay(addedEntries)
            }
            if succeeded == total {
                self.onBanner?("已刷新全部 \(succeeded) 位代理人详情与驱动盘历史", false)
            }
        }
        hydrationTask = task
        await task.value
        if hydrationTask == task {
            hydrationTask = nil
        }
    }

    func loadAgentDetail(_ agentId: Int, forceRefresh: Bool = false) async {
        if !forceRefresh, detailsByAgentId[agentId] != nil {
            if scoresByAgentId[agentId] == nil || timelineByAgentId[agentId] == nil {
                recomputeScoreAndTimeline(for: agentId)
            }
            return
        }
        guard let currentSession = session, let role = activeGameRole else {
            detailErrors[agentId] = "请先登录米游社账号。"
            return
        }
        let capturedGen = authGeneration

        loadingDetailIds.insert(agentId)
        detailErrors[agentId] = nil
        defer { loadingDetailIds.remove(agentId) }

        do {
            let detail = try await fetchAgentDetail(agentId, role, currentSession)
            guard !Task.isCancelled, authGeneration == capturedGen, session != nil else { return }
            detailsByAgentId[agentId] = detail
            let saved = try await storage.saveDetailWithDelta(gameRoleId: role.gameUid, detail: detail)
            guard !Task.isCancelled, authGeneration == capturedGen, session != nil else { return }
            historyByAgentId[agentId] = saved.history
            if let list = detail.equipPlanInfo?.planEffectivePropertyList, !list.isEmpty {
                planRulesByAgentId[agentId] = Set(list.map(\.id))
            }
            recomputeScoreAndTimeline(for: agentId)
            if !saved.added.isEmpty {
                await pushHistoriesToRelay(saved.added)
            }
        } catch is CancellationError {
            return
        } catch {
            guard authGeneration == capturedGen else { return }
            if error is ZzzStorageError {
                onBanner?(error.localizedDescription, true)
            }
            if let cached = try? await storage.loadDetail(gameRoleId: role.gameUid, agentId: agentId) {
                detailsByAgentId[agentId] = cached
                historyByAgentId[agentId] = (try? await storage.loadHistory(gameRoleId: role.gameUid, agentId: agentId)) ?? []
                recomputeScoreAndTimeline(for: agentId)
                if forceRefresh, !(error is ZzzStorageError) {
                    onBanner?(error.localizedDescription, true)
                }
            } else {
                detailErrors[agentId] = error.localizedDescription
            }
        }
    }

    // MARK: - Relay Cloud Sync

    func syncFromRelayServer(showToast: Bool = false) async {
        guard let api = relayAPIProvider?() else { return }
        guard !isSyncingCloud else { return }
        isSyncingCloud = true
        defer { isSyncingCloud = false }

        do {
            let remote = try await api.fetchZzzSync(gameRoleId: nil)
            let grouped = Dictionary(grouping: remote.histories) { entry -> String in
                let gid = entry.gameRoleId.trimmingCharacters(in: .whitespacesAndNewlines)
                return gid.isEmpty ? (activeGameRole?.gameUid ?? "default") : gid
            }
            for (gid, items) in grouped {
                _ = try await storage.mergeHistories(gameRoleId: gid, incoming: items)
            }

            let targetRoleId = activeGameRole?.gameUid ?? (grouped.count == 1 ? grouped.keys.first : nil)
            if let gid = targetRoleId {
                detailsByAgentId = await storage.loadAllDetails(gameRoleId: gid)
                historyByAgentId = await storage.loadAllHistories(gameRoleId: gid)
                planRulesByAgentId = (try? await storage.loadPlanRules()) ?? [:]
                recomputeAllScoresAndTimelines()
            }

            var pushError: String? = nil
            if let gid = targetRoleId {
                let remoteKeys = Set(
                    remote.histories
                        .filter { $0.gameRoleId == gid }
                        .map { "\($0.agentId)|\($0.fingerprint)|\($0.recordedAt)" }
                )
                var missing: [ZzzAgentHistoryEntry] = []
                for list in historyByAgentId.values {
                    for item in list {
                        let key = "\(item.agentId)|\(item.fingerprint)|\(item.recordedAt)"
                        if !remoteKeys.contains(key) {
                            missing.append(item)
                        }
                    }
                }
                if !missing.isEmpty {
                    do {
                        _ = try await api.pushZzzSync(histories: missing)
                    } catch {
                        pushError = error.localizedDescription
                    }
                }
            }

            let localCount = historyByAgentId.values.reduce(0) { $0 + $1.count }
            lastCloudSyncText = "驱动盘快照 \(localCount) 条"
            if let pushError {
                onBanner?("已拉取 Relay 记录，但本地驱动盘历史回推失败：\(pushError)", true)
            } else if showToast {
                onBanner?("已从 Relay 同步绝区零驱动盘历史（\(remote.histories.count) 条）", false)
            }
        } catch {
            if showToast || error is ZzzStorageError {
                onBanner?("Relay 绝区零历史同步失败：\(error.localizedDescription)", true)
            }
        }
    }

    private func pushHistoriesToRelay(_ entries: [ZzzAgentHistoryEntry]) async {
        guard !entries.isEmpty else { return }
        if let handler = historyPushHandler {
            await handler(entries)
            return
        }
        guard let api = relayAPIProvider?() else { return }
        do {
            _ = try await api.pushZzzSync(histories: entries)
        } catch {
            onBanner?("驱动盘历史回推至 Relay 失败：\(error.localizedDescription)", true)
        }
    }

    // MARK: - Recomputation

    private func recomputeScoreAndTimeline(for agentId: Int) {
        guard let detail = detailsByAgentId[agentId] else { return }
        let cachedIds = planRulesByAgentId[agentId]
        scoresByAgentId[agentId] = ZzzDiscScorer.score(detail: detail, cachedEffectiveIds: cachedIds)
        let entries = historyByAgentId[agentId] ?? []
        timelineByAgentId[agentId] = ZzzDiscScorer.buildTimeline(
            entries: entries,
            profession: detail.profession,
            cachedEffectiveIds: cachedIds
        )
    }

    private func recomputeAllScoresAndTimelines() {
        for agentId in detailsByAgentId.keys {
            recomputeScoreAndTimeline(for: agentId)
        }
    }
}
