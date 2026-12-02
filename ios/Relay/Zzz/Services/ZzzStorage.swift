import CryptoKit
import Foundation

/// Persistent local store in `Application Support/RelayZzz/` for Miyoushe snapshots, plan rules,
/// agent details, and Drive Disc history timelines (SHA-256 fingerprinted).
actor ZzzStorage {
    static let shared = ZzzStorage()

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

    func loadSnapshot() -> ZzzCommunitySnapshot? {
        readJSON(ZzzCommunitySnapshot.self, from: rootDir.appendingPathComponent("snapshot.json"))
    }

    func saveSnapshot(_ snapshot: ZzzCommunitySnapshot) {
        writeJSON(snapshot, to: rootDir.appendingPathComponent("snapshot.json"))
    }

    func loadPlanRules() -> [Int: Set<Int>] {
        guard let raw = readJSON([String: [Int]].self, from: planRulesFile) else { return [:] }
        var out: [Int: Set<Int>] = [:]
        for (k, ids) in raw {
            if let agentId = Int(k), !ids.isEmpty {
                out[agentId] = Set(ids)
            }
        }
        return out
    }

    @discardableResult
    func savePlanRuleIfOfficial(detail: ZzzAgentDetail) -> [Int: Set<Int>] {
        var rules = loadPlanRules()
        if let list = detail.equipPlanInfo?.planEffectivePropertyList, !list.isEmpty {
            let next = Set(list.map(\.id))
            if rules[detail.id] != next {
                rules[detail.id] = next
                persistPlanRules(rules)
            }
        }
        return rules
    }

    private func persistPlanRules(_ rules: [Int: Set<Int>]) {
        var raw: [String: [Int]] = [:]
        for (k, v) in rules {
            raw[String(k)] = Array(v).sorted()
        }
        writeJSON(raw, to: planRulesFile)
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
            if let detail = readJSON(ZzzAgentDetail.self, from: url) {
                out[detail.id] = detail
            }
        }
        return out
    }

    func loadDetail(gameRoleId: String, agentId: Int) -> ZzzAgentDetail? {
        readJSON(ZzzAgentDetail.self, from: detailURL(gameRoleId: gameRoleId, agentId: agentId))
    }

    @discardableResult
    func saveDetail(
        gameRoleId: String,
        detail: ZzzAgentDetail,
        recordedAt: String? = nil
    ) -> [ZzzAgentHistoryEntry] {
        let agentId = detail.id
        let timestamp = recordedAt ?? ISO8601DateFormatter().string(from: Date())
        let detailFile = detailURL(gameRoleId: gameRoleId, agentId: agentId)

        let rules = savePlanRuleIfOfficial(detail: detail)
        let scored = ZzzDiscScorer.score(detail: detail, cachedEffectiveIds: rules[agentId])

        var history = loadHistory(gameRoleId: gameRoleId, agentId: agentId)
        let newFingerprint = Self.computeFingerprint(for: detail)

        if history.isEmpty, let oldDetail = readJSON(ZzzAgentDetail.self, from: detailFile) {
            let oldScored = ZzzDiscScorer.score(detail: oldDetail, cachedEffectiveIds: rules[agentId])
            let oldFp = Self.computeFingerprint(for: oldDetail)
            history.insert(makeHistoryEntry(
                id: nextHistoryId(from: history),
                gameRoleId: gameRoleId,
                detail: oldDetail,
                validHits: oldScored.totalValidHits,
                grade: oldScored.grade,
                fingerprint: oldFp,
                recordedAt: timestamp
            ), at: 0)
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
            if history.count > 50 {
                history = Array(history.prefix(50))
            }
            writeJSON(history, to: historyURL(gameRoleId: gameRoleId, agentId: agentId))
        }

        writeJSON(detail, to: detailFile)
        return history
    }

    func loadHistory(gameRoleId: String, agentId: Int) -> [ZzzAgentHistoryEntry] {
        readJSON([ZzzAgentHistoryEntry].self, from: historyURL(gameRoleId: gameRoleId, agentId: agentId)) ?? []
    }

    func loadAllHistories(gameRoleId: String) -> [Int: [ZzzAgentHistoryEntry]] {
        let dir = historyDir.appendingPathComponent(safeComponent(gameRoleId), isDirectory: true)
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return [:]
        }
        var out: [Int: [ZzzAgentHistoryEntry]] = [:]
        for url in urls where url.pathExtension == "json" {
            if let aid = Int(url.deletingPathExtension().lastPathComponent),
               let entries = readJSON([ZzzAgentHistoryEntry].self, from: url),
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
    /// sorts ascending by ISO timestamp, folds adjacent identical fingerprints (preserving A->B->A),
    /// keeps newest-first capped at 50 entries per agent, and backfills missing detail caches.
    @discardableResult
    func mergeHistories(
        gameRoleId: String,
        incoming: [ZzzAgentHistoryEntry]
    ) -> (byAgentId: [Int: [ZzzAgentHistoryEntry]], added: Int) {
        var existingByAgent = loadAllHistories(gameRoleId: gameRoleId)
        guard !incoming.isEmpty else {
            return (existingByAgent, 0)
        }

        let cleanRoleId = gameRoleId.trimmingCharacters(in: .whitespacesAndNewlines)
        var incomingByAgent: [Int: [ZzzAgentHistoryEntry]] = [:]
        for item in incoming where item.agentId > 0 && !item.fingerprint.isEmpty {
            var copy = item
            if copy.gameRoleId.isEmpty { copy.gameRoleId = cleanRoleId }
            incomingByAgent[item.agentId, default: []].append(copy)
        }

        var netAdded = 0
        for (agentId, newEntries) in incomingByAgent {
            let prevList = existingByAgent[agentId] ?? []
            let combined = (prevList + newEntries).sorted { lhs, rhs in
                Self.compareRecordedAtAsc(lhs.recordedAt, rhs.recordedAt)
            }

            var folded: [ZzzAgentHistoryEntry] = []
            for item in combined {
                if var last = folded.last, last.fingerprint == item.fingerprint {
                    if last.detail == nil, item.detail != nil { last.detail = item.detail }
                    if last.properties.isEmpty, !item.properties.isEmpty { last.properties = item.properties }
                    if last.discs.isEmpty, !item.discs.isEmpty { last.discs = item.discs }
                    if last.weaponName.isEmpty, !item.weaponName.isEmpty { last.weaponName = item.weaponName }
                    if last.weaponLevel == 0, item.weaponLevel > 0 { last.weaponLevel = item.weaponLevel }
                    if last.weaponStar == 0, item.weaponStar > 0 { last.weaponStar = item.weaponStar }
                    if last.validHits == 0, item.validHits > 0 { last.validHits = item.validHits }
                    if last.equipRating.isEmpty, !item.equipRating.isEmpty { last.equipRating = item.equipRating }
                    folded[folded.count - 1] = last
                } else {
                    folded.append(item)
                }
            }

            let capped = Array(folded.suffix(50))
            var newestFirst: [ZzzAgentHistoryEntry] = []
            newestFirst.reserveCapacity(capped.count)
            for (idx, var entry) in capped.enumerated() {
                entry.id = idx + 1
                newestFirst.append(entry)
            }
            newestFirst.reverse()

            netAdded += max(0, newestFirst.count - prevList.count)
            existingByAgent[agentId] = newestFirst
            writeJSON(newestFirst, to: historyURL(gameRoleId: gameRoleId, agentId: agentId))

            let detailFile = detailURL(gameRoleId: gameRoleId, agentId: agentId)
            if !fm.fileExists(atPath: detailFile.path),
               let newestDetail = newestFirst.compactMap(\.detail).first {
                writeJSON(newestDetail, to: detailFile)
                _ = savePlanRuleIfOfficial(detail: newestDetail)
            }
        }

        return (existingByAgent, netAdded)
    }

    // MARK: - Helpers

    nonisolated static func parseISO8601Timestamp(_ raw: String) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "current" else { return nil }
        let withT = trimmed.contains("T") ? trimmed : trimmed.replacingOccurrences(of: " ", with: "T")
        let normalized = withT.replacingOccurrences(
            of: #"(\.\d{3})\d+"#,
            with: "$1",
            options: .regularExpression
        )
        let fracFormatter = ISO8601DateFormatter()
        fracFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = fracFormatter.date(from: normalized) {
            return d.timeIntervalSince1970
        }
        let plainFormatter = ISO8601DateFormatter()
        plainFormatter.formatOptions = [.withInternetDateTime]
        if let d = plainFormatter.date(from: normalized) {
            return d.timeIntervalSince1970
        }
        let spaceFmt = DateFormatter()
        spaceFmt.locale = Locale(identifier: "en_US_POSIX")
        spaceFmt.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        spaceFmt.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return spaceFmt.date(from: normalized)?.timeIntervalSince1970
    }

    nonisolated private static func compareRecordedAtAsc(_ lhs: String, _ rhs: String) -> Bool {
        if let t1 = parseISO8601Timestamp(lhs), let t2 = parseISO8601Timestamp(rhs), t1 != t2 {
            return t1 < t2
        }
        return lhs < rhs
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
                let mains = disc.mainProperties
                    .map { "\($0.propertyId)=\($0.base.trimmingCharacters(in: .whitespaces))" }
                    .joined(separator: ",")
                let subs = disc.subProperties
                    .map { "\($0.propertyId)=\($0.base.trimmingCharacters(in: .whitespaces)):\($0.level)" }
                    .joined(separator: ",")
                return "\(disc.slot):\(disc.id):\(disc.suit?.suitId ?? 0):\(disc.level):\(disc.rarity):[\(mains)]:[\(subs)]"
            }
            .joined(separator: ";")
        let material = "id=\(detail.id)|lv=\(detail.level)|rk=\(detail.rank)|wp=\(weaponPart)|sk=\(skillsPart)|ds=\(discsPart)"
        return SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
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
        let cleaned = raw.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        return cleaned.isEmpty ? "default" : cleaned
    }

    private func readJSON<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(T.self, from: data)
    }

    private func writeJSON<T: Encodable>(_ value: T, to url: URL) {
        let dir = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        if let data = try? encoder.encode(value) {
            try? data.write(to: url, options: [.atomic])
        }
    }
}
