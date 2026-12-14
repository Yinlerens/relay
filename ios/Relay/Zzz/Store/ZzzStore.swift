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

        planRulesByAgentId = await storage.loadPlanRules()
        if let saved = await storage.loadSnapshot() {
            snapshot = saved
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

    private func saveKeychainSession(_ newSession: ZzzSecureSession) {
        if let data = try? JSONEncoder().encode(newSession),
           let raw = String(data: data, encoding: .utf8) {
            KeychainStore.set(raw, for: .zzzSession)
        }
        session = newSession
    }

    func getOrCreateDeviceId() -> String {
        if let existing = KeychainStore.string(for: .zzzDeviceId), !existing.isEmpty {
            return existing
        }
        let fresh = UUID().uuidString.lowercased()
        KeychainStore.set(fresh, for: .zzzDeviceId)
        return fresh
    }

    func getOrFetchDeviceFp(deviceId: String, isOverseas: Bool) async -> String {
        if let cached = KeychainStore.string(for: .zzzDeviceFp), !cached.isEmpty {
            return cached
        }
        if isOverseas {
            let fp = String(ZzzMiyousheAPI.md5Hex(deviceId).prefix(13))
            KeychainStore.set(fp, for: .zzzDeviceFp)
            return fp
        }
        let fp = await ZzzMiyousheAPI.fetchDeviceFp(deviceId: deviceId)
        KeychainStore.set(fp, for: .zzzDeviceFp)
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
        let deviceFp = await getOrFetchDeviceFp(deviceId: deviceId, isOverseas: isOverseas)
        let accountId = ZzzMiyousheAPI.extractAccountId(from: cookie)

        do {
            let roleResult = try await ZzzMiyousheAPI.fetchGameRoles(
                cookie: cookie,
                isOverseas: isOverseas,
                deviceId: deviceId,
                deviceFp: deviceFp
            )
            let newSession = ZzzSecureSession(
                cookie: cookie,
                deviceId: deviceId,
                deviceFp: deviceFp,
                accountId: accountId,
                isOverseas: roleResult.resolvedOverseas,
                loginLabel: loginLabel
            )
            saveKeychainSession(newSession)

            let preferredRole = roleResult.roles.first(where: \.isChosen) ?? roleResult.roles.first
            guard let targetRole = preferredRole else {
                throw ZzzAPIError.noBoundRole
            }

            let agents = try await ZzzMiyousheAPI.fetchAvatarBasic(role: targetRole, session: newSession)
            let nextSnapshot = ZzzCommunitySnapshot(
                loggedIn: true,
                roles: roleResult.roles,
                selectedRoleId: targetRole.gameUid,
                agents: agents,
                syncedAt: SharedDateFormatters.iso8601String()
            )
            snapshot = nextSnapshot
            await storage.saveSnapshot(nextSnapshot)

            detailsByAgentId = await storage.loadAllDetails(gameRoleId: targetRole.gameUid)
            historyByAgentId = await storage.loadAllHistories(gameRoleId: targetRole.gameUid)
            planRulesByAgentId = await storage.loadPlanRules()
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
        KeychainStore.delete(.zzzSession)
        session = nil
        snapshot = .signedOut
        hydrationProgressText = nil
        detailsByAgentId = [:]
        scoresByAgentId = [:]
        historyByAgentId = [:]
        timelineByAgentId = [:]
        detailErrors = [:]
        await storage.clearCommunityData()
        onBanner?("已退出绝区零米游社账号", false)
    }

    // MARK: - Sync & Details

    func refreshRoster(roleId: String? = nil, hydrateDetails: Bool = false) async {
        guard let session else { return }
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }

        do {
            let rolesResp = try await ZzzMiyousheAPI.fetchGameRoles(
                cookie: session.cookie,
                isOverseas: session.isOverseas,
                deviceId: session.deviceId,
                deviceFp: session.deviceFp
            )
            let desiredId = roleId ?? snapshot.selectedRoleId
            guard let targetRole = rolesResp.roles.first(where: { $0.gameUid == desiredId })
                ?? rolesResp.roles.first(where: \.isChosen)
                ?? rolesResp.roles.first else {
                throw ZzzAPIError.noBoundRole
            }

            let agents = try await ZzzMiyousheAPI.fetchAvatarBasic(role: targetRole, session: session)
            let updatedSnapshot = ZzzCommunitySnapshot(
                loggedIn: true,
                roles: rolesResp.roles,
                selectedRoleId: targetRole.gameUid,
                agents: agents,
                syncedAt: SharedDateFormatters.iso8601String()
            )
            snapshot = updatedSnapshot
            await storage.saveSnapshot(updatedSnapshot)

            detailsByAgentId = await storage.loadAllDetails(gameRoleId: targetRole.gameUid)
            historyByAgentId = await storage.loadAllHistories(gameRoleId: targetRole.gameUid)
            planRulesByAgentId = await storage.loadPlanRules()
            recomputeAllScoresAndTimelines()

            if hydrateDetails {
                await hydrateAllAgentDetails()
            }
            await syncFromRelayServer(showToast: false)
            onBanner?("已同步绝区零代理人名单（\(agents.count) 位）", false)
        } catch {
            onBanner?(error.localizedDescription, true)
        }
    }

    func hydrateAllAgentDetails() async {
        guard let session, let role = activeGameRole, !snapshot.agents.isEmpty else { return }
        let orderedIds = snapshot.agents.reversed().map(\.id)
        let total = orderedIds.count
        var succeeded = 0
        var addedEntries: [ZzzAgentHistoryEntry] = []

        defer { hydrationProgressText = nil }

        for (idx, agentId) in orderedIds.enumerated() {
            guard !Task.isCancelled else { break }
            hydrationProgressText = "\(idx + 1)/\(total)"
            do {
                let detail = try await fetchAgentDetail(agentId, role, session)
                guard !Task.isCancelled else { break }
                detailsByAgentId[agentId] = detail
                let saved = await storage.saveDetailWithDelta(gameRoleId: role.gameUid, detail: detail)
                historyByAgentId[agentId] = saved.history
                if let list = detail.equipPlanInfo?.planEffectivePropertyList, !list.isEmpty {
                    planRulesByAgentId[agentId] = Set(list.map(\.id))
                }
                recomputeScoreAndTimeline(for: agentId)
                if !saved.added.isEmpty {
                    addedEntries.append(contentsOf: saved.added)
                }
                succeeded += 1
            } catch let err as ZzzAPIError where err == .riskControl1034 || err == .cookieExpired {
                onBanner?("已同步 \(succeeded)/\(total) 位，\(err.localizedDescription)", true)
                break
            } catch is CancellationError {
                break
            } catch {
                detailErrors[agentId] = error.localizedDescription
            }

            if idx + 1 < total, hydrationDelay > .zero {
                do {
                    try await Task.sleep(for: hydrationDelay)
                } catch {
                    break
                }
            }
        }

        if !addedEntries.isEmpty {
            await pushHistoriesToRelay(addedEntries)
        }
        if succeeded == total {
            onBanner?("已刷新全部 \(succeeded) 位代理人详情与驱动盘历史", false)
        }
    }

    func loadAgentDetail(_ agentId: Int, forceRefresh: Bool = false) async {
        if !forceRefresh, detailsByAgentId[agentId] != nil {
            if scoresByAgentId[agentId] == nil || timelineByAgentId[agentId] == nil {
                recomputeScoreAndTimeline(for: agentId)
            }
            return
        }
        guard let session, let role = activeGameRole else {
            detailErrors[agentId] = "请先登录米游社账号。"
            return
        }

        loadingDetailIds.insert(agentId)
        detailErrors[agentId] = nil
        defer { loadingDetailIds.remove(agentId) }

        do {
            let detail = try await fetchAgentDetail(agentId, role, session)
            detailsByAgentId[agentId] = detail
            let saved = await storage.saveDetailWithDelta(gameRoleId: role.gameUid, detail: detail)
            historyByAgentId[agentId] = saved.history
            if let list = detail.equipPlanInfo?.planEffectivePropertyList, !list.isEmpty {
                planRulesByAgentId[agentId] = Set(list.map(\.id))
            }
            recomputeScoreAndTimeline(for: agentId)
            if !saved.added.isEmpty {
                await pushHistoriesToRelay(saved.added)
            }
        } catch {
            if let cached = await storage.loadDetail(gameRoleId: role.gameUid, agentId: agentId) {
                detailsByAgentId[agentId] = cached
                historyByAgentId[agentId] = await storage.loadHistory(gameRoleId: role.gameUid, agentId: agentId)
                recomputeScoreAndTimeline(for: agentId)
                if forceRefresh {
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
                _ = await storage.mergeHistories(gameRoleId: gid, incoming: items)
            }

            let targetRoleId = activeGameRole?.gameUid ?? (grouped.count == 1 ? grouped.keys.first : nil)
            if let gid = targetRoleId {
                detailsByAgentId = await storage.loadAllDetails(gameRoleId: gid)
                historyByAgentId = await storage.loadAllHistories(gameRoleId: gid)
                planRulesByAgentId = await storage.loadPlanRules()
                recomputeAllScoresAndTimelines()
            }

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
                    _ = try? await api.pushZzzSync(histories: missing)
                }
            }

            let localCount = historyByAgentId.values.reduce(0) { $0 + $1.count }
            lastCloudSyncText = "驱动盘快照 \(localCount) 条"
            if showToast {
                onBanner?("已从 Relay 同步绝区零驱动盘历史（\(remote.histories.count) 条）", false)
            }
        } catch {
            if showToast {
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
        _ = try? await api.pushZzzSync(histories: entries)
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
