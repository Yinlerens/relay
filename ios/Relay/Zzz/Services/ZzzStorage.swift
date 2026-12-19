import Foundation

enum ZzzStorageError: LocalizedError, Sendable {
    case corruptedFile(fileName: String, backupName: String)
    case readFailed(fileName: String, reason: String)
    case writeFailed(fileName: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .corruptedFile(let fileName, let backupName):
            return "绝区零本地数据文件 \(fileName) 已损坏，已自动备份至 \(backupName) 以防覆写丢失。"
        case .readFailed(let fileName, let reason):
            return "读取绝区零本地文件 \(fileName) 失败：\(reason)"
        case .writeFailed(let fileName, let reason):
            return "写入绝区零本地文件 \(fileName) 失败：\(reason)"
        }
    }
}

/// Persistent local store in `Application Support/RelayZzz/` for Miyoushe snapshots, plan rules,
/// agent details, and Drive Disc history timelines (SHA-256 fingerprinted).
actor ZzzStorage {
    static let shared = ZzzStorage()
    static let historyLimit = 50

    private let fm = FileManager.default
    private let rootDir: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(directory: URL? = nil) {
        if let directory {
            self.rootDir = directory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.rootDir = base.appendingPathComponent("RelayZzz", isDirectory: true)
        }
    }

    private var detailsDir: URL { rootDir.appendingPathComponent("details", isDirectory: true) }
    private var historyDir: URL { rootDir.appendingPathComponent("history", isDirectory: true) }
    private var planRulesFile: URL { rootDir.appendingPathComponent("plan_rules.json") }

    // MARK: - Snapshot & Plan Rules

    func loadSnapshot() throws -> ZzzCommunitySnapshot? {
        try readJSONStrict(ZzzCommunitySnapshot.self, from: rootDir.appendingPathComponent("snapshot.json"))
    }

    func saveSnapshot(_ snapshot: ZzzCommunitySnapshot) throws {
        try writeJSON(snapshot, to: rootDir.appendingPathComponent("snapshot.json"))
    }

    func loadPlanRules() throws -> [Int: Set<Int>] {
        guard let raw = try readJSONStrict([String: [Int]].self, from: planRulesFile) else { return [:] }
        var out: [Int: Set<Int>] = [:]
        for (k, ids) in raw {
            if let agentId = Int(k), !ids.isEmpty {
                out[agentId] = Set(ids)
            }
        }
        return out
    }

    @discardableResult
    func savePlanRuleIfOfficial(detail: ZzzAgentDetail) throws -> [Int: Set<Int>] {
        var rules = (try? loadPlanRules()) ?? [:]
        if let list = detail.equipPlanInfo?.planEffectivePropertyList, !list.isEmpty {
            let next = Set(list.map(\.id))
            if rules[detail.id] != next {
                rules[detail.id] = next
                try persistPlanRules(rules)
            }
        }
        return rules
    }

    private func persistPlanRules(_ rules: [Int: Set<Int>]) throws {
        var raw: [String: [Int]] = [:]
        for (k, v) in rules {
            raw[String(k)] = Array(v).sorted()
        }
        try writeJSON(raw, to: planRulesFile)
    }

    func clearCommunityData() {
        try? fm.removeItem(at: rootDir.appendingPathComponent("snapshot.json"))
        try? fm.removeItem(at: detailsDir)
    }

    // MARK: - Agent Details & Histories

    func loadAllDetails(gameRoleId: String) -> [Int: ZzzAgentDetail] {
        let dir = detailsDir.appendingPathComponent(safeComponent(gameRoleId), isDirectory: true)
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return [:]
        }
        var out: [Int: ZzzAgentDetail] = [:]
        for url in urls where url.pathExtension == "json" {
            if let detail = try? readJSONStrict(ZzzAgentDetail.self, from: url) {
                out[detail.id] = detail
            }
        }
        return out
    }

    func loadDetail(gameRoleId: String, agentId: Int) throws -> ZzzAgentDetail? {
        try readJSONStrict(ZzzAgentDetail.self, from: detailURL(gameRoleId: gameRoleId, agentId: agentId))
    }

    @discardableResult
    func saveDetail(
        gameRoleId: String,
        detail: ZzzAgentDetail,
        recordedAt: String? = nil
    ) throws -> [ZzzAgentHistoryEntry] {
        try saveDetailWithDelta(gameRoleId: gameRoleId, detail: detail, recordedAt: recordedAt).history
    }

    /// Saves the latest agent detail and appends newly changed Drive Disc history snapshot(s),
    /// returning both the updated full timeline and only the newly added entries for incremental cloud sync.
    func saveDetailWithDelta(
        gameRoleId: String,
        detail: ZzzAgentDetail,
        recordedAt: String? = nil
    ) throws -> (history: [ZzzAgentHistoryEntry], added: [ZzzAgentHistoryEntry]) {
        let agentId = detail.id
        let timestamp = recordedAt ?? SharedDateFormatters.iso8601String()
        let detailFile = detailURL(gameRoleId: gameRoleId, agentId: agentId)

        let rules = try savePlanRuleIfOfficial(detail: detail)
        let scored = ZzzDiscScorer.score(detail: detail, cachedEffectiveIds: rules[agentId])

        var history = try loadHistory(gameRoleId: gameRoleId, agentId: agentId)
        let newFingerprint = Self.computeFingerprint(for: detail)
        var added: [ZzzAgentHistoryEntry] = []

        if history.isEmpty, let oldDetail = try? readJSONStrict(ZzzAgentDetail.self, from: detailFile) {
            let oldScored = ZzzDiscScorer.score(detail: oldDetail, cachedEffectiveIds: rules[agentId])
            let oldFp = Self.computeFingerprint(for: oldDetail)
            let baselineTimestamp: String = {
                if oldFp != newFingerprint,
                   let parsedDate = SharedDateFormatters.parseISO8601Date(timestamp) {
                    return SharedDateFormatters.iso8601String(from: parsedDate.addingTimeInterval(-1))
                }
                return timestamp
            }()
            let baselineEntry = makeHistoryEntry(
                id: nextHistoryId(from: history),
                gameRoleId: gameRoleId,
                detail: oldDetail,
                validHits: oldScored.totalValidHits,
                grade: oldScored.grade,
                fingerprint: oldFp,
                recordedAt: baselineTimestamp
            )
            history.insert(baselineEntry, at: 0)
            added.append(baselineEntry)
        }

        if history.first?.fingerprint != newFingerprint {
            let entry = makeHistoryEntry(
                id: nextHistoryId(from: history),
                gameRoleId: gameRoleId,
                detail: detail,
                validHits: scored.totalValidHits,
                grade: scored.grade,
                fingerprint: newFingerprint,
                recordedAt: timestamp
            )
            history.insert(entry, at: 0)
            added.append(entry)
        }

        if !added.isEmpty {
            if history.count > Self.historyLimit {
                history = Array(history.prefix(Self.historyLimit))
            }
            try writeJSON(history, to: historyURL(gameRoleId: gameRoleId, agentId: agentId))
        }

        try writeJSON(detail, to: detailFile)
        return (history, added)
    }

    func loadHistory(gameRoleId: String, agentId: Int) throws -> [ZzzAgentHistoryEntry] {
        try readJSONStrict([ZzzAgentHistoryEntry].self, from: historyURL(gameRoleId: gameRoleId, agentId: agentId)) ?? []
    }

    func loadAllHistories(gameRoleId: String) -> [Int: [ZzzAgentHistoryEntry]] {
        let dir = historyDir.appendingPathComponent(safeComponent(gameRoleId), isDirectory: true)
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return [:]
        }
        var out: [Int: [ZzzAgentHistoryEntry]] = [:]
        for url in urls where url.pathExtension == "json" {
            if let aid = Int(url.deletingPathExtension().lastPathComponent),
               let entries = try? readJSONStrict([ZzzAgentHistoryEntry].self, from: url),
               !entries.isEmpty {
                out[aid] = entries
            }
        }
        return out
    }

    func loadAllHistoriesList(gameRoleId: String) -> [ZzzAgentHistoryEntry] {
        loadAllHistories(gameRoleId: gameRoleId).values.flatMap { $0 }
    }

    /// Merges incoming history snapshots (e.g. from Relay server SQLite):
    /// delegates timestamp ordering & adjacent fingerprint folding to `SharedHistoryFingerprint.foldAdjacentHistory`,
    /// keeps newest-first capped at 50 entries per agent, accurately counts newly added unfolded entries even
    /// when capped at 50, and backfills missing detail caches.
    @discardableResult
    func mergeHistories(
        gameRoleId: String,
        incoming: [ZzzAgentHistoryEntry]
    ) throws -> (byAgentId: [Int: [ZzzAgentHistoryEntry]], added: Int) {
        struct TaggedHistoryEntry {
            var entry: ZzzAgentHistoryEntry
            var hadExisting: Bool
        }

        let cleanRoleId = gameRoleId.trimmingCharacters(in: .whitespacesAndNewlines)
        var incomingByAgent: [Int: [ZzzAgentHistoryEntry]] = [:]
        for item in incoming where item.agentId > 0 && !item.fingerprint.isEmpty {
            var copy = item
            if copy.gameRoleId.isEmpty { copy.gameRoleId = cleanRoleId }
            incomingByAgent[item.agentId, default: []].append(copy)
        }

        guard !incomingByAgent.isEmpty else {
            return (loadAllHistories(gameRoleId: gameRoleId), 0)
        }

        // Validate/load target agent history files strictly first so corrupted JSON is quarantined
        // rather than silently overwritten with an empty baseline.
        var existingTargetHistories: [Int: [ZzzAgentHistoryEntry]] = [:]
        for agentId in incomingByAgent.keys {
            existingTargetHistories[agentId] = try loadHistory(gameRoleId: gameRoleId, agentId: agentId)
        }

        var existingByAgent = loadAllHistories(gameRoleId: gameRoleId)
        var netAdded = 0
        for (agentId, newEntries) in incomingByAgent {
            let prevList = existingTargetHistories[agentId] ?? []
            let taggedExisting = prevList.map { TaggedHistoryEntry(entry: $0, hadExisting: true) }
            let taggedIncoming = newEntries.map { TaggedHistoryEntry(entry: $0, hadExisting: false) }

            let folded = SharedHistoryFingerprint.foldAdjacentHistory(
                existing: taggedExisting,
                incoming: taggedIncoming,
                limit: Self.historyLimit,
                recordedAt: { $0.entry.recordedAt },
                fingerprint: { $0.entry.fingerprint },
                mergeDuplicate: { earlier, later in
                    earlier.hadExisting = earlier.hadExisting || later.hadExisting
                    if earlier.entry.detail == nil, later.entry.detail != nil {
                        earlier.entry.detail = later.entry.detail
                    }
                    if earlier.entry.properties.isEmpty, !later.entry.properties.isEmpty {
                        earlier.entry.properties = later.entry.properties
                    }
                    if earlier.entry.discs.isEmpty, !later.entry.discs.isEmpty {
                        earlier.entry.discs = later.entry.discs
                    }
                    if earlier.entry.weaponName.isEmpty, !later.entry.weaponName.isEmpty {
                        earlier.entry.weaponName = later.entry.weaponName
                    }
                    if earlier.entry.weaponLevel == 0, later.entry.weaponLevel > 0 {
                        earlier.entry.weaponLevel = later.entry.weaponLevel
                    }
                    if earlier.entry.weaponStar == 0, later.entry.weaponStar > 0 {
                        earlier.entry.weaponStar = later.entry.weaponStar
                    }
                    if earlier.entry.validHits == 0, later.entry.validHits > 0 {
                        earlier.entry.validHits = later.entry.validHits
                    }
                    if earlier.entry.equipRating.isEmpty, !later.entry.equipRating.isEmpty {
                        earlier.entry.equipRating = later.entry.equipRating
                    }
                },
                assignSequentialId: { tagged, seqId in
                    tagged.entry.id = seqId
                }
            )

            let newestFirst = folded.newestFirst.map(\.entry)
            let agentAdded = folded.newestFirst.reduce(0) { $0 + ($1.hadExisting ? 0 : 1) }
            netAdded += agentAdded

            existingByAgent[agentId] = newestFirst
            try writeJSON(newestFirst, to: historyURL(gameRoleId: gameRoleId, agentId: agentId))

            let detailFile = detailURL(gameRoleId: gameRoleId, agentId: agentId)
            if !fm.fileExists(atPath: detailFile.path),
               let newestDetail = newestFirst.compactMap(\.detail).first {
                try writeJSON(newestDetail, to: detailFile)
                _ = try? savePlanRuleIfOfficial(detail: newestDetail)
            }
        }

        return (existingByAgent, netAdded)
    }

    // MARK: - Helpers

    nonisolated static func parseISO8601Timestamp(_ raw: String) -> TimeInterval? {
        SharedDateFormatters.parseISO8601Timestamp(raw)
    }

    nonisolated static func computeFingerprint(for detail: ZzzAgentDetail) -> String {
        let weaponPart: String
        if let w = detail.weapon {
            weaponPart = "\(w.id):\(w.level):\(w.star)"
        } else {
            weaponPart = "0:0:0"
        }
        let skillsPart = detail.skills
            .sorted { $0.skillType < $1.skillType }
            .map { "\($0.skillType):\($0.level)" }
            .joined(separator: ",")
        let discsPart = detail.discs
            .sorted { ($0.slot, $0.id) < ($1.slot, $1.id) }
            .map { disc in
                let mains = SharedHistoryFingerprint.canonicalKeyValueList(
                    disc.mainProperties.map { (String($0.propertyId), $0.base) }
                )
                let subs = SharedHistoryFingerprint.canonicalKeyValueList(
                    disc.subProperties.map {
                        (String($0.propertyId), "\($0.base.trimmingCharacters(in: .whitespacesAndNewlines)):\($0.level)")
                    }
                )
                return "\(disc.slot):\(disc.id):\(disc.suit?.suitId ?? 0):\(disc.level):\(disc.rarity):[\(mains)]:[\(subs)]"
            }
            .joined(separator: ";")
        let material = "id=\(detail.id)|lv=\(detail.level)|rk=\(detail.rank)|wp=\(weaponPart)|sk=\(skillsPart)|ds=\(discsPart)"
        return SharedHistoryFingerprint.sha256Hex(material)
    }

    private func makeHistoryEntry(
        id: Int,
        gameRoleId: String,
        detail: ZzzAgentDetail,
        validHits: Int,
        grade: String,
        fingerprint: String,
        recordedAt: String
    ) -> ZzzAgentHistoryEntry {
        ZzzAgentHistoryEntry(
            id: id,
            gameRoleId: gameRoleId,
            agentId: detail.id,
            fingerprint: fingerprint,
            recordedAt: recordedAt,
            level: detail.level,
            rank: detail.rank,
            weaponName: detail.weapon?.name ?? "",
            weaponLevel: detail.weapon?.level ?? 0,
            weaponStar: detail.weapon?.star ?? 0,
            validHits: validHits,
            equipRating: grade,
            properties: detail.properties,
            discs: detail.discs,
            detail: detail
        )
    }

    private func nextHistoryId(from entries: [ZzzAgentHistoryEntry]) -> Int {
        (entries.map(\.id).max() ?? 0) + 1
    }

    private func detailURL(gameRoleId: String, agentId: Int) -> URL {
        detailsDir
            .appendingPathComponent(safeComponent(gameRoleId), isDirectory: true)
            .appendingPathComponent("\(agentId).json")
    }

    private func historyURL(gameRoleId: String, agentId: Int) -> URL {
        historyDir
            .appendingPathComponent(safeComponent(gameRoleId), isDirectory: true)
            .appendingPathComponent("\(agentId).json")
    }

    private func safeComponent(_ raw: String) -> String {
        SharedHistoryFingerprint.safePathComponent(raw)
    }

    private func quarantineCorruptFile(at url: URL) -> String {
        let ts = Int(Date().timeIntervalSince1970)
        let dir = url.deletingLastPathComponent()
        var candidate = dir.appendingPathComponent("\(url.lastPathComponent).corrupt.\(ts).bak")
        if fm.fileExists(atPath: candidate.path) {
            let suffix = String(UUID().uuidString.prefix(6)).lowercased()
            candidate = dir.appendingPathComponent("\(url.lastPathComponent).corrupt.\(ts).\(suffix).bak")
        }
        if (try? fm.moveItem(at: url, to: candidate)) == nil {
            if (try? fm.copyItem(at: url, to: candidate)) != nil {
                try? fm.removeItem(at: url)
            }
        }
        return candidate.lastPathComponent
    }

    private func readJSONStrict<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        guard fm.fileExists(atPath: url.path) else { return nil }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ZzzStorageError.readFailed(fileName: url.lastPathComponent, reason: error.localizedDescription)
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            let backupName = quarantineCorruptFile(at: url)
            throw ZzzStorageError.corruptedFile(fileName: url.lastPathComponent, backupName: backupName)
        }
    }

    private func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        do {
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            let data = try encoder.encode(value)
            try data.write(to: url, options: [.atomic])
        } catch {
            throw ZzzStorageError.writeFailed(fileName: url.lastPathComponent, reason: error.localizedDescription)
        }
    }
}
