import CryptoKit
import Foundation

// MARK: - Disk cache DTOs & stats

struct RelayCacheStats: Sendable, Equatable {
    let historyBytes: Int64
    let assetsBytes: Int64
    let agentBytes: Int64
    let externalBytes: Int64
    var totalBytes: Int64 { historyBytes + assetsBytes + agentBytes + externalBytes }
    let fileCount: Int

    init(
        historyBytes: Int64,
        assetsBytes: Int64,
        agentBytes: Int64,
        externalBytes: Int64 = 0,
        fileCount: Int
    ) {
        self.historyBytes = historyBytes
        self.assetsBytes = assetsBytes
        self.agentBytes = agentBytes
        self.externalBytes = externalBytes
        self.fileCount = fileCount
    }

    static let empty = RelayCacheStats(historyBytes: 0, assetsBytes: 0, agentBytes: 0, externalBytes: 0, fileCount: 0)
}

struct CachedTavernOverview: Codable, Sendable {
    var status: TavernStatus
    var characters: [TavernCharacter]
    var updatedAt: Double
}

struct CachedTavernConversation: Codable, Sendable {
    var characterId: Int
    var chatFile: String
    var character: TavernCharacter?
    var userName: String
    var messages: [TavernMessage]
    var variablesJSON: String
    var totalMessageCount: Int?
    var hasMore: Bool?
    var updatedAt: Double
}

struct CachedBootstrap: Codable, Sendable {
    var agents: [AgentInfo]
    var sessions: [SessionSummary]
    var swarms: [SwarmSummary]
    var defaultCwd: String
    var settings: ServerSettings
    var updatedAt: Double
}

struct CachedAgentSession: Codable, Sendable {
    var session: SessionSummary
    var messages: [Message]
    var updatedAt: Double
}

struct CachedSwarmDetail: Codable, Sendable {
    var swarm: SwarmSummary
    var messages: [SwarmBoardMessage]
    var updatedAt: Double
}

struct CachedDrafts: Codable, Sendable, Equatable {
    var agent: [String: String] = [:]
    var tavern: [Int: String] = [:]
}

// MARK: - Unified per-server disk cache with global multi-server LRU pruning & node isolation

actor RelayDiskCache {
    static let shared = RelayDiskCache()

    private let assetsSoftLimit: Int64
    private let metadataSoftLimit: Int64
    private let pruneWriteBytesThreshold: Int64

    private let fm = FileManager.default
    private let rootDir: URL
    private var serverKey: String = "default"
    private var writesSincePrune = 0
    private var bytesWrittenSincePrune: Int64 = 0
    private var clearGeneration: UInt64 = 0

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(
        rootDirectory: URL? = nil,
        assetsSoftLimit: Int64 = 150 * 1024 * 1024,
        metadataSoftLimit: Int64 = 70 * 1024 * 1024,
        pruneWriteBytesThreshold: Int64 = 4 * 1024 * 1024
    ) {
        if let rootDirectory {
            self.rootDir = rootDirectory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.rootDir = caches.appendingPathComponent("RelayCache", isDirectory: true)
        }
        self.assetsSoftLimit = max(64 * 1024, assetsSoftLimit)
        self.metadataSoftLimit = max(64 * 1024, metadataSoftLimit)
        self.pruneWriteBytesThreshold = max(32 * 1024, pruneWriteBytesThreshold)
    }

    // MARK: Canonical helpers

    nonisolated static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Computes the canonical disk namespace key for a server URL (safe to snapshot before async tasks).
    nonisolated static func serverKey(for rawURL: String) -> String {
        let normalized = RelayAPI.normalizedBaseURL(from: rawURL)?.absoluteString
            ?? rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty ? "default" : sha256Hex(normalized.lowercased())
    }

    nonisolated static func normalizeChatFile(_ raw: String?) -> String {
        var s = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasSuffix(".jsonl") {
            s = String(s.dropLast(6))
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Normalizes `relay-st://asset?path=...`, `/api/tavern/asset?path=...`, and raw relative ST paths
    /// onto a single cache key so native avatars and WebView cards share one disk file.
    nonisolated static func normalizeAssetKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("att:") || trimmed.hasPrefix("st:") || trimmed.hasPrefix("url:") || trimmed.hasPrefix("raw:") {
            return trimmed
        }
        if trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") {
            return "url:\(trimmed)"
        }
        if trimmed.lowercased().hasPrefix("relay-st://") {
            if let comps = URLComponents(string: trimmed) {
                if let p = comps.queryItems?.first(where: { $0.name == "path" })?.value, !p.isEmpty {
                    return "st:\(p.hasPrefix("/") ? p : "/" + p)"
                }
                if !comps.path.isEmpty && comps.path != "/" {
                    let full = (comps.percentEncodedQuery?.isEmpty == false)
                        ? "\(comps.path)?\(comps.percentEncodedQuery!)"
                        : comps.path
                    return "st:\(full)"
                }
            }
        }
        if trimmed.hasPrefix("/api/tavern/asset"),
           let comps = URLComponents(string: trimmed),
           let p = comps.queryItems?.first(where: { $0.name == "path" })?.value,
           !p.isEmpty {
            return "st:\(p.hasPrefix("/") ? p : "/" + p)"
        }
        if trimmed.hasPrefix("/") {
            return "st:\(trimmed)"
        }
        return "raw:\(trimmed)"
    }

    nonisolated static func conversationMemoryKey(characterId: Int, chatFile: String?) -> String {
        "\(characterId)|\(normalizeChatFile(chatFile))"
    }

    // MARK: Server scoping

    func setServerURL(_ rawURL: String) {
        serverKey = Self.serverKey(for: rawURL)
    }

    func currentServerKey() -> String {
        serverKey
    }

    func currentGeneration() -> UInt64 {
        clearGeneration
    }

    private func resolvedServerKey(_ explicit: String?) -> String {
        if let explicit, !explicit.isEmpty { return explicit }
        return serverKey
    }

    private func serverDir(for key: String) -> URL {
        rootDir.appendingPathComponent(key, isDirectory: true)
    }

    private func tavernDir(for key: String) -> URL {
        serverDir(for: key).appendingPathComponent("tavern", isDirectory: true)
    }

    private func tavernChatsDir(for key: String) -> URL {
        tavernDir(for: key).appendingPathComponent("chats", isDirectory: true)
    }

    private func tavernHistoryDir(for key: String) -> URL {
        tavernDir(for: key).appendingPathComponent("history", isDirectory: true)
    }

    private func assetsDir(for key: String) -> URL {
        serverDir(for: key).appendingPathComponent("assets", isDirectory: true)
    }

    private func agentDir(for key: String, scope: RelayNodeScope = .primary) -> URL {
        let folder = scope == .local ? "local_agent" : "agent"
        return serverDir(for: key).appendingPathComponent(folder, isDirectory: true)
    }

    private func agentSessionsDir(for key: String, scope: RelayNodeScope = .primary) -> URL {
        agentDir(for: key, scope: scope).appendingPathComponent("sessions", isDirectory: true)
    }

    private func agentSwarmsDir(for key: String) -> URL {
        agentDir(for: key, scope: .primary).appendingPathComponent("swarms", isDirectory: true)
    }

    // MARK: Tavern cache

    func loadTavernOverview(serverKey key: String? = nil) -> CachedTavernOverview? {
        let sk = resolvedServerKey(key)
        return readJSON(CachedTavernOverview.self, from: tavernDir(for: sk).appendingPathComponent("characters.json"))
    }

    func saveTavernOverview(_ overview: CachedTavernOverview, serverKey key: String? = nil) {
        let sk = resolvedServerKey(key)
        writeJSON(overview, to: tavernDir(for: sk).appendingPathComponent("characters.json"))
    }

    func loadTavernChats(characterId: Int, serverKey key: String? = nil) -> [TavernChatFile]? {
        let sk = resolvedServerKey(key)
        return readJSON([TavernChatFile].self, from: tavernChatsDir(for: sk).appendingPathComponent("\(characterId).json"))
    }

    func saveTavernChats(_ chats: [TavernChatFile], characterId: Int, serverKey key: String? = nil) {
        let sk = resolvedServerKey(key)
        writeJSON(chats, to: tavernChatsDir(for: sk).appendingPathComponent("\(characterId).json"))
    }

    func loadLatestChatByChar(serverKey key: String? = nil) -> [Int: String] {
        let sk = resolvedServerKey(key)
        return readJSON([Int: String].self, from: tavernDir(for: sk).appendingPathComponent("latest_chat_by_char.json")) ?? [:]
    }

    func saveLatestChatByChar(_ map: [Int: String], serverKey key: String? = nil) {
        let sk = resolvedServerKey(key)
        writeJSON(map, to: tavernDir(for: sk).appendingPathComponent("latest_chat_by_char.json"))
    }

    func loadTavernConversation(characterId: Int, chatFile: String, serverKey key: String? = nil) -> CachedTavernConversation? {
        let norm = Self.normalizeChatFile(chatFile)
        guard !norm.isEmpty else { return nil }
        let sk = resolvedServerKey(key)
        let file = tavernHistoryDir(for: sk).appendingPathComponent("\(Self.sha256Hex("\(characterId)|\(norm)")).json")
        return readJSON(CachedTavernConversation.self, from: file)
    }

    func saveTavernConversation(_ conversation: CachedTavernConversation, serverKey key: String? = nil) {
        let norm = Self.normalizeChatFile(conversation.chatFile)
        guard !norm.isEmpty else { return }
        let sk = resolvedServerKey(key)
        let file = tavernHistoryDir(for: sk).appendingPathComponent("\(Self.sha256Hex("\(conversation.characterId)|\(norm)")).json")
        writeJSON(conversation, to: file)
    }

    func loadHTMLHeights(serverKey key: String? = nil) -> [String: Double] {
        let sk = resolvedServerKey(key)
        return readJSON([String: Double].self, from: tavernDir(for: sk).appendingPathComponent("html_heights.json")) ?? [:]
    }

    func saveHTMLHeights(_ heights: [String: Double], serverKey key: String? = nil) {
        let sk = resolvedServerKey(key)
        writeJSON(heights, to: tavernDir(for: sk).appendingPathComponent("html_heights.json"))
    }

    // MARK: Asset cache (Tavern assets + Agent attachment images)

    func loadAsset(key rawKey: String, serverKey skParam: String? = nil) -> (data: Data, mimeType: String?)? {
        let sk = resolvedServerKey(skParam)
        let hash = Self.sha256Hex(Self.normalizeAssetKey(rawKey))
        let dir = assetsDir(for: sk)
        let binURL = dir.appendingPathComponent("\(hash).bin")
        guard let data = try? Data(contentsOf: binURL), !data.isEmpty else { return nil }
        touch(binURL)
        let mimeURL = dir.appendingPathComponent("\(hash).mime")
        let mime = (try? String(contentsOf: mimeURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (data, (mime?.isEmpty == false) ? mime : nil)
    }

    func saveAsset(
        key rawKey: String,
        data: Data,
        mimeType: String?,
        serverKey skParam: String? = nil,
        expectedGeneration: UInt64? = nil
    ) {
        guard !data.isEmpty else { return }
        if let expectedGeneration, expectedGeneration != clearGeneration { return }
        let sk = resolvedServerKey(skParam)
        let hash = Self.sha256Hex(Self.normalizeAssetKey(rawKey))
        let dir = assetsDir(for: sk)
        let binURL = dir.appendingPathComponent("\(hash).bin")
        let mimeURL = dir.appendingPathComponent("\(hash).mime")
        writeRaw(data, to: binURL)
        if let mimeType, !mimeType.isEmpty, let mimeData = mimeType.data(using: .utf8) {
            writeRaw(mimeData, to: mimeURL, countForPrune: false)
        }
    }

    // MARK: Agent & Swarm cache (primary + isolated local node scope)

    func loadBootstrap(scope: RelayNodeScope = .primary, serverKey key: String? = nil) -> CachedBootstrap? {
        let sk = resolvedServerKey(key)
        return readJSON(CachedBootstrap.self, from: agentDir(for: sk, scope: scope).appendingPathComponent("bootstrap.json"))
    }

    func saveBootstrap(_ boot: CachedBootstrap, scope: RelayNodeScope = .primary, serverKey key: String? = nil) {
        let sk = resolvedServerKey(key)
        var sanitized = boot
        // Never persist plaintext Bark URL in local node disk cache.
        if scope == .local {
            sanitized.settings = ServerSettings(barkUrl: "")
        }
        writeJSON(sanitized, to: agentDir(for: sk, scope: scope).appendingPathComponent("bootstrap.json"))
    }

    func clearLocalNodeCache(serverKey key: String) {
        guard !key.isEmpty else { return }
        clearGeneration &+= 1
        try? fm.removeItem(at: agentDir(for: key, scope: .local))
        // If local node uses a distinct server directory from the primary server, also clear its isolated assets & drafts.
        if key != serverKey {
            try? fm.removeItem(at: assetsDir(for: key))
            try? fm.removeItem(at: serverDir(for: key).appendingPathComponent("drafts.json"))
        }
    }

    func loadAgentSession(
        id: String,
        scope: RelayNodeScope = .primary,
        serverKey key: String? = nil
    ) -> CachedAgentSession? {
        let sk = resolvedServerKey(key)
        let file = agentSessionsDir(for: sk, scope: scope).appendingPathComponent("\(safeFileComponent(id)).json")
        return readJSON(CachedAgentSession.self, from: file)
    }

    func saveAgentSession(
        _ cached: CachedAgentSession,
        scope: RelayNodeScope = .primary,
        serverKey key: String? = nil
    ) {
        let sk = resolvedServerKey(key)
        let file = agentSessionsDir(for: sk, scope: scope).appendingPathComponent("\(safeFileComponent(cached.session.id)).json")
        writeJSON(cached, to: file)
    }

    func deleteAgentSession(
        id: String,
        scope: RelayNodeScope = .primary,
        serverKey key: String? = nil
    ) {
        let sk = resolvedServerKey(key)
        let file = agentSessionsDir(for: sk, scope: scope).appendingPathComponent("\(safeFileComponent(id)).json")
        try? fm.removeItem(at: file)
    }

    func loadSwarmDetail(id: String, serverKey key: String? = nil) -> CachedSwarmDetail? {
        let sk = resolvedServerKey(key)
        let file = agentSwarmsDir(for: sk).appendingPathComponent("\(safeFileComponent(id)).json")
        return readJSON(CachedSwarmDetail.self, from: file)
    }

    func saveSwarmDetail(_ cached: CachedSwarmDetail, serverKey key: String? = nil) {
        let sk = resolvedServerKey(key)
        let file = agentSwarmsDir(for: sk).appendingPathComponent("\(safeFileComponent(cached.swarm.id)).json")
        writeJSON(cached, to: file)
    }

    func deleteSwarmDetail(id: String, serverKey key: String? = nil) {
        let sk = resolvedServerKey(key)
        let file = agentSwarmsDir(for: sk).appendingPathComponent("\(safeFileComponent(id)).json")
        try? fm.removeItem(at: file)
    }

    // MARK: Persistent Drafts

    func loadDrafts(serverKey key: String? = nil) -> CachedDrafts? {
        let sk = resolvedServerKey(key)
        return readJSON(CachedDrafts.self, from: serverDir(for: sk).appendingPathComponent("drafts.json"))
    }

    func saveDrafts(_ drafts: CachedDrafts, serverKey key: String? = nil) {
        let sk = resolvedServerKey(key)
        let file = serverDir(for: sk).appendingPathComponent("drafts.json")
        if drafts.agent.isEmpty && drafts.tavern.isEmpty {
            try? fm.removeItem(at: file)
            return
        }
        writeJSON(drafts, to: file)
    }

    // MARK: Stats & Cleanup (across ALL server directories)

    func computeStats(externalBytes: Int64 = 0) -> RelayCacheStats {
        let serverDirs = allServerDirectories()
        var historyBytes: Int64 = 0
        var assetsBytes: Int64 = 0
        var agentBytes: Int64 = 0
        var fileCount = 0

        for sDir in serverDirs {
            let tavern = directoryUsage(sDir.appendingPathComponent("tavern", isDirectory: true))
            let assets = directoryUsage(sDir.appendingPathComponent("assets", isDirectory: true))
            let primaryAgent = directoryUsage(sDir.appendingPathComponent("agent", isDirectory: true))
            let localAgent = directoryUsage(sDir.appendingPathComponent("local_agent", isDirectory: true))

            historyBytes += tavern.bytes
            assetsBytes += assets.bytes
            agentBytes += primaryAgent.bytes + localAgent.bytes
            fileCount += tavern.count + assets.count + primaryAgent.count + localAgent.count
        }

        return RelayCacheStats(
            historyBytes: historyBytes,
            assetsBytes: assetsBytes,
            agentBytes: agentBytes,
            externalBytes: max(0, externalBytes),
            fileCount: fileCount
        )
    }

    func clearCurrentServer() {
        clearGeneration &+= 1
        try? fm.removeItem(at: serverDir(for: serverKey))
        writesSincePrune = 0
        bytesWrittenSincePrune = 0
    }

    func clearAll() {
        clearGeneration &+= 1
        try? fm.removeItem(at: rootDir)
        writesSincePrune = 0
        bytesWrittenSincePrune = 0
    }

    func pruneNow() {
        pruneIfNeeded()
    }

    // MARK: Low-level atomic IO & global multi-server LRU pruning

    private func allServerDirectories() -> [URL] {
        guard let children = try? fm.contentsOfDirectory(
            at: rootDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return children.filter { url in
            (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
    }

    private func safeFileComponent(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let str = String(cleaned)
        return str.isEmpty ? Self.sha256Hex(raw) : str
    }

    private func readJSON<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        touch(url)
        return try? decoder.decode(T.self, from: data)
    }

    private func writeJSON<T: Encodable>(_ value: T, to url: URL) {
        guard let data = try? encoder.encode(value) else { return }
        writeRaw(data, to: url)
    }

    private func writeRaw(_ data: Data, to url: URL, countForPrune: Bool = true) {
        let dir = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try? data.write(to: url, options: [.atomic])
        guard countForPrune else { return }
        writesSincePrune += 1
        bytesWrittenSincePrune += Int64(data.count)
        if writesSincePrune >= 24 || bytesWrittenSincePrune >= pruneWriteBytesThreshold {
            writesSincePrune = 0
            bytesWrittenSincePrune = 0
            pruneIfNeeded()
        }
    }

    private func touch(_ url: URL) {
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    private func directoryUsage(_ dir: URL) -> (bytes: Int64, count: Int) {
        guard let enumerator = fm.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return (0, 0)
        }
        var bytes: Int64 = 0
        var count = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else { continue }
            bytes += Int64(values.fileSize ?? 0)
            count += 1
        }
        return (bytes, count)
    }

    private func pruneIfNeeded() {
        let serverDirs = allServerDirectories()
        guard !serverDirs.isEmpty else { return }

        let allAssetsDirs = serverDirs.map { $0.appendingPathComponent("assets", isDirectory: true) }
        pruneBucket(directories: allAssetsDirs, limit: assetsSoftLimit, pairMime: true)

        var allMetadataDirs: [URL] = []
        for sDir in serverDirs {
            allMetadataDirs.append(sDir.appendingPathComponent("tavern/history", isDirectory: true))
            allMetadataDirs.append(sDir.appendingPathComponent("tavern/chats", isDirectory: true))
            allMetadataDirs.append(sDir.appendingPathComponent("agent/sessions", isDirectory: true))
            allMetadataDirs.append(sDir.appendingPathComponent("agent/swarms", isDirectory: true))
            allMetadataDirs.append(sDir.appendingPathComponent("local_agent/sessions", isDirectory: true))
        }
        pruneBucket(directories: allMetadataDirs, limit: metadataSoftLimit, pairMime: false)
    }

    private func pruneBucket(directories: [URL], limit: Int64, pairMime: Bool) {
        struct Entry {
            let url: URL
            let size: Int64
            let mtime: Date
        }
        var entries: [Entry] = []
        var total: Int64 = 0

        for dir in directories {
            guard let enumerator = fm.enumerator(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for case let fileURL as URL in enumerator {
                if pairMime && fileURL.pathExtension == "mime" { continue }
                guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                      vals.isRegularFile == true else { continue }
                let size = Int64(vals.fileSize ?? 0)
                total += size
                entries.append(Entry(url: fileURL, size: size, mtime: vals.contentModificationDate ?? .distantPast))
            }
        }

        guard total > limit else { return }
        let target = Int64(Double(limit) * 0.82)
        entries.sort { $0.mtime < $1.mtime }

        for entry in entries {
            guard total > target else { break }
            try? fm.removeItem(at: entry.url)
            if pairMime && entry.url.pathExtension == "bin" {
                let mimeURL = entry.url.deletingPathExtension().appendingPathExtension("mime")
                try? fm.removeItem(at: mimeURL)
            }
            total -= entry.size
        }
    }
}
