import SwiftUI
import UIKit
import Observation

struct Banner: Identifiable, Equatable, Sendable {
    let id = UUID()
    var message: String
    var isError: Bool = true
    var sessionId: String? = nil
    var tavernCharacterId: Int? = nil
}

enum HomeSection: String, CaseIterable, Identifiable, Sendable {
    case agent
    case tavern
    case tg
    case games
    case search
    var id: String { rawValue }

    var title: String {
        switch self {
        case .agent: return "Agent"
        case .tavern: return "酒馆"
        case .tg: return "TG"
        case .games: return "游戏"
        case .search: return "搜索"
        }
    }
}

/// Root reactive facade coordinating connection state, dual-node routing, sessions, swarms, tavern, quotas, and drafts.
/// Heavy pure logic is delegated to `ConnectionCoordinator`, `DualNodeRoutingTable`, `StreamDeltaBuffer`, and `SocketEventRouter`.
@MainActor
@Observable
final class AppStore {
    // MARK: Pairing
    var serverURLString: String
    var token: String
    var isPaired: Bool
    var isConnecting = false
    var connectError: String? = nil
    var pendingPairing: PairingRequest? = nil

    // MARK: Secondary LAN PC Node
    var localServerURLString: String
    var localToken: String
    var localSocketState: RelaySocket.State = .idle
    var isConnectingLocalNode = false
    var localNodeError: String? = nil

    // MARK: Server state
    var primaryAgents: [AgentInfo] = []
    var primarySessions: [SessionSummary] = []
    var localAgents: [AgentInfo] = []
    var localSessions: [SessionSummary] = []
    var localDefaultCwd: String = ""
    var agents: [AgentInfo] = []
    var sessions: [SessionSummary] = []
    var swarms: [SwarmSummary] = []
    var defaultCwd: String = ""
    var barkUrl: String = ""
    var hasBootstrapped = false
    var messages: [String: [Message]] = [:]
    var swarmBoardMessages: [String: [SwarmBoardMessage]] = [:]

    // MARK: UI state
    var homeSection: HomeSection = .agent
    var socketState: RelaySocket.State = .idle
    var loadingSessions: Set<String> = []
    var loadingSwarms: Set<String> = []
    var creatingAgentIds: Set<String> = []
    var creatingSwarm = false
    var pendingConfigKeys: Set<String> = []
    var banner: Banner? = nil
    var activeSessionId: String? = nil
    var pendingOpenSessionId: String? = nil
    var agentDrafts: [String: String] = [:]
    var tavernDrafts: [Int: String] = [:]

    // MARK: Quotas & credits
    var quotas: QuotaOverview? = nil
    var isLoadingQuotas = false
    var quotaError: String? = nil

    // MARK: Tavern (SillyTavern Bridge)
    var tavernStatus: TavernStatus? = nil
    var tavernLoginUsers: [TavernLoginUser] = []
    var tavernCharacters: [TavernCharacter] = []
    var tavernChats: [Int: [TavernChatFile]] = [:]
    var tavernStates: [Int: TavernChatState] = [:]
    var tavernVariablesByCharId: [Int: String] = [:]
    var tavernGeneratingCharIds: Set<Int> = []
    var tavernGenerationErrors: [Int: TavernGenerationError] = [:]
    var tavernLoadingCharIds: Set<Int> = []
    var tavernLoadingOlderCharIds: Set<Int> = []
    var tavernMutatingCharIds: Set<Int> = []
    var isLoadingTavern = false
    var isLoggingInTavern = false
    var isReloadingTavern = false
    var tavernError: String? = nil
    var activeTavernCharacterId: Int? = nil
    var pendingOpenTavernCharacterId: Int? = nil

    // MARK: Internal coordinators & lifecycle state shared across extensions
    let socket: RelaySocket
    let localSocket: RelaySocket
    @ObservationIgnored let streamBuffer = StreamDeltaBuffer()
    @ObservationIgnored var routingTable = DualNodeRoutingTable()
    @ObservationIgnored var bannerTask: Task<Void, Never>? = nil
    @ObservationIgnored var tavernConversationMemory: [String: CachedTavernConversation] = [:]
    @ObservationIgnored var tavernConversationMemoryOrder: [String] = []
    @ObservationIgnored var latestChatByChar: [Int: String] = [:]
    @ObservationIgnored var latestChatHydrated = false
    @ObservationIgnored var notifiedTavernErrorIds: Set<String> = []
    @ObservationIgnored var notifiedTavernErrorOrder: [String] = []
    @ObservationIgnored var tavernSelectSeqByChar: [Int: Int] = [:]
    @ObservationIgnored var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored weak var tgStore: TgStore? = nil
    @ObservationIgnored var draftsSaveTask: Task<Void, Never>? = nil
    @ObservationIgnored var managedTasks: [UUID: Task<Void, Never>] = [:]

    init() {
        let storedURL = KeychainStore.string(for: .serverURL) ?? ""
        let storedToken = KeychainStore.string(for: .bearerToken) ?? ""
        serverURLString = storedURL
        token = storedToken
        isPaired = !storedURL.isEmpty
        localServerURLString = KeychainStore.string(for: .localServerURL) ?? ""
        localToken = KeychainStore.string(for: .localBearerToken) ?? ""
        socket = RelaySocket()
        localSocket = RelaySocket()

        if !storedURL.isEmpty {
            let sk = storedURL
            Task { await RelayDiskCache.shared.setServerURL(sk) }
        }

        streamBuffer.onFlushAgent = { [weak self] batch in
            self?.applyFlushedAgentDeltas(batch)
        }
        streamBuffer.onFlushTavern = { [weak self] batch in
            self?.applyFlushedTavernDeltas(batch)
        }

        socket.onFrame = { [weak self] data in
            let event = SocketEventRouter.decode(data, isLocal: false)
            await MainActor.run { [weak self] in
                self?.applySocketEvent(event, isLocal: false)
            }
        }
        socket.onStateChange = { [weak self] state in
            self?.socketState = state
        }
        socket.onReconnected = { [weak self] in
            guard let self else { return }
            self.trackTask { await self.resync() }
        }
        socket.onAuthFailure = { [weak self] statusCode in
            self?.showBanner("服务端鉴权失败（\(statusCode)），请检查访问令牌并重新连接")
        }

        localSocket.onFrame = { [weak self] data in
            let event = SocketEventRouter.decode(data, isLocal: true)
            await MainActor.run { [weak self] in
                self?.applySocketEvent(event, isLocal: true)
            }
        }
        localSocket.onStateChange = { [weak self] state in
            self?.localSocketState = state
        }
        localSocket.onReconnected = { [weak self] in
            guard let self else { return }
            self.trackTask { await self.refreshLocalNode(silent: true) }
        }
        localSocket.onAuthFailure = { [weak self] statusCode in
            self?.localNodeError = "电脑节点鉴权失败（\(statusCode)），请更新令牌"
            self?.showBanner("电脑节点鉴权失败（\(statusCode)），请在设置中更新访问令牌")
        }

        NotificationManager.shared.onSelectTarget = { [weak self] target in
            guard let self else { return }
            if let cid = target.tavernCharacterId {
                self.pendingOpenTavernCharacterId = cid
            } else if let sid = target.sessionId {
                self.requestOpenSession(sid)
            }
        }
    }

    // MARK: - Task lifecycle helper

    func trackTask(_ operation: @escaping @MainActor () async -> Void) {
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            await operation()
            self?.managedTasks.removeValue(forKey: id)
        }
        managedTasks[id] = task
    }

    func cancelAllBackgroundWork() {
        streamBuffer.cancelAll()
        bannerTask?.cancel()
        bannerTask = nil
        draftsSaveTask?.cancel()
        draftsSaveTask = nil
        let tasks = Array(managedTasks.values)
        managedTasks.removeAll()
        for task in tasks { task.cancel() }
        endBackgroundTaskIfNeeded()
    }

    // MARK: - Derived & Dual-node routing

    var api: RelayAPI? {
        guard isPaired, let url = RelayAPI.normalizedBaseURL(from: serverURLString) else { return nil }
        return RelayAPI(baseURL: url, token: token)
    }

    var localApi: RelayAPI? {
        let trimmed = localServerURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = RelayAPI.normalizedBaseURL(from: trimmed) else { return nil }
        return RelayAPI(baseURL: url, token: localToken)
    }

    var isLocalNodeConfigured: Bool {
        localApi != nil
    }

    var primaryServerKey: String {
        RelayDiskCache.serverKey(for: serverURLString)
    }

    var localServerKey: String {
        RelayDiskCache.serverKey(for: localServerURLString)
    }

    func cacheServerKey(forScope scope: RelayNodeScope) -> String {
        scope == .local ? localServerKey : primaryServerKey
    }

    var serverHost: String {
        RelayAPI.normalizedBaseURL(from: serverURLString)?.host ?? serverURLString
    }

    var localServerHost: String {
        RelayAPI.normalizedBaseURL(from: localServerURLString)?.host ?? localServerURLString
    }

    func isLocalAgent(_ agentId: String) -> Bool {
        if routingTable.isLocalAgent(agentId) { return true }
        if routingTable.mergedAgents.isEmpty {
            return localAgents.contains(where: { $0.id == agentId })
                && !primaryAgents.contains(where: { $0.id == agentId })
        }
        return false
    }

    func isLocalSession(_ sessionId: String) -> Bool {
        if routingTable.isLocalSession(sessionId) { return true }
        if routingTable.mergedSessions.isEmpty {
            return localSessions.contains(where: { $0.id == sessionId })
                && !primarySessions.contains(where: { $0.id == sessionId })
        }
        return false
    }

    func nodeScope(forSession sessionId: String) -> RelayNodeScope {
        isLocalSession(sessionId) ? .local : .primary
    }

    func rawAgentId(for routeAgentId: String) -> String {
        routingTable.rawAgentId(for: routeAgentId)
    }

    func rawSessionId(for routeSessionId: String) -> String {
        routingTable.rawSessionId(for: routeSessionId)
    }

    func api(forAgent agentId: String) -> RelayAPI? {
        isLocalAgent(agentId) ? localApi : api
    }

    func api(forSession sessionId: String) -> RelayAPI? {
        isLocalSession(sessionId) ? localApi : api
    }

    func defaultCwd(forAgent agentId: String) -> String {
        isLocalAgent(agentId) ? localDefaultCwd : defaultCwd
    }

    func agent(for id: String) -> AgentInfo? {
        agents.first(where: { $0.id == id })
    }

    func session(_ id: String) -> SessionSummary? {
        sessions.first(where: { $0.id == id })
    }

    func messages(for sessionId: String) -> [Message] {
        messages[sessionId] ?? []
    }

    var topLevelSessions: [SessionSummary] {
        sessions.filter { !$0.isSwarmWorker }
    }

    func swarm(id: String) -> SwarmSummary? {
        swarms.first(where: { $0.id == id })
    }

    func swarm(forSessionId sessionId: String) -> SwarmSummary? {
        guard !isLocalSession(sessionId) else { return nil }
        if let direct = swarms.first(where: {
            $0.coordinatorSessionId == sessionId || $0.members.contains(where: { $0.sessionId == sessionId })
        }) {
            return direct
        }
        if let sid = session(sessionId)?.swarmId {
            return swarm(id: sid)
        }
        return nil
    }

    func boardMessages(for swarmId: String) -> [SwarmBoardMessage] {
        swarmBoardMessages[swarmId] ?? []
    }

    func requestOpenSession(_ sessionId: String) {
        pendingOpenSessionId = sessionId
    }

    func tavernState(for characterId: Int) -> TavernChatState? {
        tavernStates[characterId]
    }

    func tavernVariablesJSON(for characterId: Int) -> String {
        tavernVariablesByCharId[characterId] ?? "{}"
    }

    func isTavernGenerating(characterId: Int) -> Bool {
        tavernGeneratingCharIds.contains(characterId)
    }

    func tavernGenerationError(for characterId: Int) -> TavernGenerationError? {
        tavernGenerationErrors[characterId]
    }

    func isLoadingTavernChat(for characterId: Int) -> Bool {
        tavernLoadingCharIds.contains(characterId)
    }

    func isLoadingOlderTavernMessages(for characterId: Int) -> Bool {
        tavernLoadingOlderCharIds.contains(characterId)
    }

    func isMutatingTavern(for characterId: Int) -> Bool {
        tavernMutatingCharIds.contains(characterId)
    }

    var tavernMessages: [TavernMessage] {
        guard let activeId = activeTavernCharacterId else { return [] }
        return tavernStates[activeId]?.messages ?? []
    }

    var isTavernGenerating: Bool {
        !tavernGeneratingCharIds.isEmpty || (tavernStatus?.isGenerating ?? false)
    }

    func tavernChats(for characterId: Int) -> [TavernChatFile] {
        tavernChats[characterId] ?? []
    }

    func tavernCharacter(id: Int) -> TavernCharacter? {
        tavernCharacters.first(where: { $0.id == id })
    }

    func configKey(_ sessionId: String, _ kind: ConfigKind, _ configId: String?) -> String {
        "\(sessionId)|\(kind.rawValue)|\(configId ?? "")"
    }

    // MARK: - Lifecycle

    func start() async {
        // Migrate & purge legacy plaintext local bootstrap cache in UserDefaults.
        UserDefaults.standard.removeObject(forKey: "relay.localBootstrapCache")

        if isPaired, let api {
            await RelayDiskCache.shared.setServerURL(serverURLString)
            TavernHTMLHeightCache.shared.hydrateIfNeeded()
            await hydrateFromDiskCache()
            if let request = api.webSocketRequest(), socket.state == .idle {
                socket.connect(request)
            }
            if let localReq = localApi?.webSocketRequest(), localSocket.state == .idle {
                localSocket.connect(localReq)
            }
            if isLocalNodeConfigured {
                trackTask { await self.refreshLocalNode(silent: true) }
            }
            await refresh()
        } else if isLocalNodeConfigured {
            await hydrateLocalBootstrapCache()
            await hydrateDraftsIfEmpty()
            if let localReq = localApi?.webSocketRequest(), localSocket.state == .idle {
                localSocket.connect(localReq)
            }
            await refreshLocalNode(silent: true)
        }
    }

    private func hydrateLocalBootstrapCache() async {
        guard isLocalNodeConfigured else { return }
        let localKey = localServerKey
        if let localCached = await RelayDiskCache.shared.loadBootstrap(scope: .local, serverKey: localKey) {
            localAgents = localCached.agents
            localSessions = localCached.sessions
            localDefaultCwd = localCached.defaultCwd
            rebuildMergedAgentsAndSessions()
        }
    }

    private func hydrateFromDiskCache() async {
        await hydrateLocalBootstrapCache()
        let sk = primaryServerKey
        if !hasBootstrapped, let cachedBoot = await RelayDiskCache.shared.loadBootstrap(scope: .primary, serverKey: sk) {
            primaryAgents = cachedBoot.agents
            primarySessions = cachedBoot.sessions
            swarms = cachedBoot.swarms.sorted { $0.updatedAt > $1.updatedAt }
            defaultCwd = cachedBoot.defaultCwd
            barkUrl = cachedBoot.settings.barkUrl
            hasBootstrapped = true
        }
        rebuildMergedAgentsAndSessions()
        await hydrateDraftsIfEmpty()
        if !latestChatHydrated {
            latestChatByChar = await RelayDiskCache.shared.loadLatestChatByChar(serverKey: sk)
            latestChatHydrated = true
        }
        if tavernCharacters.isEmpty, let overview = await RelayDiskCache.shared.loadTavernOverview(serverKey: sk) {
            var st = overview.status
            st.isGenerating = false
            if tavernStatus == nil { tavernStatus = st }
            tavernCharacters = overview.characters
        }
    }

    func computeTotalCacheStats() async -> RelayCacheStats {
        let external = await SharedCacheCoordinator.shared.totalExternalCacheBytes()
        return await RelayDiskCache.shared.computeStats(externalBytes: external)
    }

    func clearLocalCache() async {
        TavernAssetCache.shared.clear()
        AttachmentImageCache.shared.clear()
        await AttachmentFileCache.shared.clearAndWait()
        TavernHTMLHeightCache.shared.clear()
        MermaidHeightCache.shared.clear()
        tavernConversationMemory.removeAll()
        tavernConversationMemoryOrder.removeAll()
        latestChatByChar.removeAll()
        latestChatHydrated = false
        clearDraftsState()
        UserDefaults.standard.removeObject(forKey: "relay.localBootstrapCache")
        URLCache.shared.removeAllCachedResponses()
        await RelayDiskCache.shared.clearAll()
        await SharedCacheCoordinator.shared.clearAllRegisteredCaches()
        Haptics.success()
        showBanner("已清空全部本地缓存", isError: false)
    }

    func refresh() async {
        if isLocalNodeConfigured {
            trackTask { await self.refreshLocalNode(silent: true) }
        }
        guard let api else { return }
        do {
            let boot = try await api.bootstrap()
            apply(boot)
        } catch {
            if let apiError = error as? RelayAPIError, case .unauthorized = apiError {
                showBanner("令牌已失效，请重新连接")
            } else if !hasBootstrapped {
                showBanner(error.localizedDescription)
            }
        }
    }

    private func resync() async {
        await refresh()
        if let active = activeSessionId {
            await reloadMessages(active)
            if let sw = swarm(forSessionId: active) {
                await loadSwarm(sw.id)
            }
        }
        if let activeCid = activeTavernCharacterId {
            await loadTavernCurrent(characterId: activeCid)
        } else if homeSection == .tavern {
            await loadTavernOverview()
        } else if homeSection == .tg {
            await tgStore?.loadDialogs(refresh: true)
        }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            endBackgroundTaskIfNeeded()
            if isPaired {
                socket.ensureConnected()
                if isLocalNodeConfigured {
                    localSocket.ensureConnected()
                }
                trackTask { await self.resync() }
            } else if isLocalNodeConfigured {
                localSocket.ensureConnected()
                trackTask { await self.refreshLocalNode(silent: true) }
            }
        case .background:
            if isTavernGenerating || sessions.contains(where: \.isRunning) {
                beginBackgroundGraceTask()
            }
        default:
            break
        }
    }

    private func beginBackgroundGraceTask() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "RelayErrorWatch") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endBackgroundTaskIfNeeded()
            }
        }
    }

    func endBackgroundTaskIfNeeded() {
        guard backgroundTaskID != .invalid else { return }
        let taskId = backgroundTaskID
        backgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(taskId)
    }

    func rebuildMergedAgentsAndSessions() {
        let table = DualNodeRoutingTable.build(
            primaryAgents: primaryAgents,
            localAgents: localAgents,
            primarySessions: primarySessions,
            localSessions: localSessions
        )
        routingTable = table
        agents = table.mergedAgents
        sessions = table.mergedSessions
    }

    private func applyLocal(_ boot: BootstrapResponse) {
        localAgents = boot.agents
        localSessions = boot.sessions
        localDefaultCwd = boot.defaultCwd
        rebuildMergedAgentsAndSessions()
        let snapshot = CachedBootstrap(
            agents: localAgents,
            sessions: localSessions,
            swarms: [],
            defaultCwd: localDefaultCwd,
            settings: ServerSettings(barkUrl: ""),
            updatedAt: Date().timeIntervalSince1970 * 1000
        )
        let localKey = localServerKey
        trackTask {
            await RelayDiskCache.shared.saveBootstrap(snapshot, scope: .local, serverKey: localKey)
        }
    }

    private func apply(_ boot: BootstrapResponse) {
        primaryAgents = boot.agents
        primarySessions = boot.sessions
        swarms = boot.swarms.sorted { $0.updatedAt > $1.updatedAt }
        defaultCwd = boot.defaultCwd
        barkUrl = boot.settings.barkUrl
        hasBootstrapped = true
        rebuildMergedAgentsAndSessions()
        let known = Set(sessions.map(\.id))
        messages = messages.filter { known.contains($0.key) || isLocalSession($0.key) }
        agentDrafts = agentDrafts.filter { known.contains($0.key) || isLocalSession($0.key) }
        let knownSwarms = Set(swarms.map(\.id))
        swarmBoardMessages = swarmBoardMessages.filter { knownSwarms.contains($0.key) }
        let snapshot = CachedBootstrap(
            agents: primaryAgents,
            sessions: primarySessions,
            swarms: swarms,
            defaultCwd: defaultCwd,
            settings: boot.settings,
            updatedAt: Date().timeIntervalSince1970 * 1000
        )
        let sk = primaryServerKey
        trackTask {
            await RelayDiskCache.shared.saveBootstrap(snapshot, scope: .primary, serverKey: sk)
        }
    }

    @discardableResult
    func connectLocalNode(serverURL raw: String, token rawToken: String) async -> Bool {
        localNodeError = nil
        guard let url = RelayAPI.normalizedBaseURL(from: raw) else {
            localNodeError = "请输入有效的局域网地址，例如 http://192.168.1.10:18661"
            return false
        }
        let cleanToken = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = RelayAPI(baseURL: url, token: cleanToken)
        isConnectingLocalNode = true
        defer { isConnectingLocalNode = false }

        do {
            let boot = try await candidate.bootstrap(timeout: 6)
            let oldLocalKey = localServerKey
            let oldLocalRoutes = routingTable.localSessionRouteIds
            let newLocalKey = RelayDiskCache.serverKey(for: url.absoluteString)
            localSocket.disconnect()
            try KeychainStore.save(url.absoluteString, for: .localServerURL)
            try KeychainStore.save(cleanToken, for: .localBearerToken)
            if !oldLocalKey.isEmpty && oldLocalKey != newLocalKey {
                for sid in oldLocalRoutes {
                    messages[sid] = nil
                    agentDrafts.removeValue(forKey: sid)
                    if activeSessionId == sid { activeSessionId = nil }
                }
                Task { await RelayDiskCache.shared.clearLocalNodeCache(serverKey: oldLocalKey) }
            }
            localServerURLString = url.absoluteString
            localToken = cleanToken
            applyLocal(boot)
            await hydrateLocalDraftsIfMissing()
            if let request = candidate.webSocketRequest() {
                localSocket.connect(request)
            }
            Haptics.success()
            return true
        } catch {
            localNodeError = error.localizedDescription
            Haptics.error()
            return false
        }
    }

    func disconnectLocalNode() {
        let removedRouteIds = routingTable.localSessionRouteIds
        let oldLocalKey = localServerKey
        localSocket.disconnect()
        KeychainStore.delete(.localServerURL)
        KeychainStore.delete(.localBearerToken)
        UserDefaults.standard.removeObject(forKey: "relay.localBootstrapCache")
        Task { await RelayDiskCache.shared.clearLocalNodeCache(serverKey: oldLocalKey) }
        withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) {
            localAgents = []
            localSessions = []
            localDefaultCwd = ""
            localNodeError = nil
            for sid in removedRouteIds {
                messages[sid] = nil
                agentDrafts.removeValue(forKey: sid)
                if activeSessionId == sid { activeSessionId = nil }
            }
            rebuildMergedAgentsAndSessions()
        }
        localServerURLString = ""
        localToken = ""
    }

    func refreshLocalNode(silent: Bool = false) async {
        guard let candidate = localApi else { return }
        if !silent {
            localNodeError = nil
        }
        do {
            let boot = try await candidate.bootstrap(timeout: silent ? 4 : 8)
            applyLocal(boot)
            if localSocket.state == .idle || localSocket.state == .disconnected {
                if let req = candidate.webSocketRequest() {
                    localSocket.connect(req)
                }
            }
        } catch {
            if !silent {
                localNodeError = error.localizedDescription
                showBanner("电脑节点连接失败：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - Pairing

    @discardableResult
    func connect(serverURL raw: String, token rawToken: String) async -> Bool {
        connectError = nil
        guard let url = RelayAPI.normalizedBaseURL(from: raw) else {
            connectError = "请输入有效的服务端地址，例如 https://relay.example.com"
            return false
        }
        let cleanToken = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = RelayAPI(baseURL: url, token: cleanToken)
        isConnecting = true
        defer { isConnecting = false }

        do {
            let boot = try await candidate.bootstrap()
            socket.disconnect()
            cancelAllBackgroundWork()
            try KeychainStore.save(url.absoluteString, for: .serverURL)
            try KeychainStore.save(cleanToken, for: .bearerToken)
            serverURLString = url.absoluteString
            token = cleanToken
            await RelayDiskCache.shared.setServerURL(url.absoluteString)
            messages = messages.filter { isLocalSession($0.key) }
            swarmBoardMessages = [:]
            if let active = activeSessionId, !isLocalSession(active) {
                activeSessionId = nil
            }
            pendingOpenSessionId = nil
            quotas = nil
            quotaError = nil
            clearPrimaryDraftsState()
            AttachmentImageCache.shared.clear()
            AttachmentFileCache.shared.clear()
            TavernHTMLHeightCache.shared.clear()
            MermaidHeightCache.shared.clear()
            resetTavernState()
            tgStore?.resetState()
            apply(boot)
            withAnimation(.spring(response: 0.5, dampingFraction: 0.85)) {
                isPaired = true
            }
            await hydrateDraftsIfEmpty()
            TavernHTMLHeightCache.shared.hydrateIfNeeded()
            if let request = candidate.webSocketRequest() {
                socket.connect(request)
            }
            if let localReq = localApi?.webSocketRequest(), localSocket.state == .idle {
                localSocket.connect(localReq)
            }
            Haptics.success()
            return true
        } catch {
            connectError = error.localizedDescription
            Haptics.error()
            return false
        }
    }

    func signOut() {
        socket.disconnect()
        cancelAllBackgroundWork()
        KeychainStore.delete(.serverURL)
        KeychainStore.delete(.bearerToken)
        withAnimation(.spring(response: 0.5, dampingFraction: 0.9)) {
            isPaired = false
            primarySessions = []
            primaryAgents = []
            swarms = []
            rebuildMergedAgentsAndSessions()
            // Preserve active local PC node sessions, messages, drafts, and socket connection.
            messages = messages.filter { isLocalSession($0.key) }
            swarmBoardMessages = [:]
            hasBootstrapped = false
            if let active = activeSessionId, !isLocalSession(active) {
                activeSessionId = nil
            }
            if let pending = pendingOpenSessionId, !isLocalSession(pending) {
                pendingOpenSessionId = nil
            }
            creatingSwarm = false
            loadingSwarms = []
            quotas = nil
            quotaError = nil
            clearPrimaryDraftsState()
            AttachmentImageCache.shared.clear()
            AttachmentFileCache.shared.clear()
            TavernHTMLHeightCache.shared.clear()
            MermaidHeightCache.shared.clear()
            resetTavernState()
            tgStore?.resetState()
        }
        serverURLString = ""
        token = ""
        barkUrl = ""
    }

    /// `relay://connect?url=https://host&token=XXXX` or `relay://local?url=http://192.168.x.x:18661&token=XXXX`
    /// Both targets ALWAYS prompt for explicit user confirmation via `pendingPairing`.
    func handleDeepLink(_ url: URL) {
        switch ConnectionCoordinator.parseDeepLink(url) {
        case .pairing(let request):
            pendingPairing = request
        case .missingURL(let target):
            showBanner(target == .local ? "电脑节点链接缺少 url 参数" : "配对链接缺少 url 参数")
        case .ignored:
            break
        }
    }

    func confirmPairing(_ request: PairingRequest) async {
        pendingPairing = nil
        switch request.target {
        case .primary:
            let ok = await connect(serverURL: request.serverURL, token: request.token)
            if ok {
                showBanner("已连接到 \(serverHost)", isError: false)
            } else if let err = connectError {
                showBanner(err)
            }
        case .local:
            let ok = await connectLocalNode(serverURL: request.serverURL, token: request.token)
            if ok {
                showBanner("已连接电脑节点 \(localServerHost)", isError: false)
            } else if let err = localNodeError {
                showBanner("连接电脑节点失败：\(err)")
            }
        }
    }

    // MARK: - Banner

    func showBanner(
        _ message: String,
        isError: Bool = true,
        sessionId: String? = nil,
        tavernCharacterId: Int? = nil
    ) {
        bannerTask?.cancel()
        withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) {
            banner = Banner(
                message: message,
                isError: isError,
                sessionId: sessionId,
                tavernCharacterId: tavernCharacterId
            )
        }
        let durationMs = isError ? 6000 : 3200
        bannerTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(durationMs))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.3)) {
                self?.banner = nil
            }
        }
    }
}
