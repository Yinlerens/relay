import Foundation

enum WuwaStorageError: LocalizedError, Sendable {
    case corruptedFile(fileName: String, backupName: String)
    case readFailed(fileName: String, reason: String)
    case writeFailed(fileName: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .corruptedFile(let fileName, let backupName):
            return "鸣潮本地数据文件 \(fileName) 已损坏，已自动备份至 \(backupName) 以防覆写丢失。"
        case .readFailed(let fileName, let reason):
            return "读取鸣潮本地文件 \(fileName) 失败：\(reason)"
        case .writeFailed(let fileName, let reason):
            return "写入鸣潮本地文件 \(fileName) 失败：\(reason)"
        }
    }
}

/// Persistent local store in `Application Support/RelayWuwa/` for snapshots, resonator details,
/// echo history timelines (SHA-256 fingerprinted), and Convene pull history + backup JSON compatibility.
actor WuwaStorage {
    static let shared = WuwaStorage()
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
            self.rootDir = base.appendingPathComponent("RelayWuwa", isDirectory: true)
        }
    }

    private var detailsDir: URL { rootDir.appendingPathComponent("details", isDirectory: true) }
    private var historyDir: URL { rootDir.appendingPathComponent("history", isDirectory: true) }

    // MARK: - Community Snapshot & Details

    func loadSnapshot() throws -> WuwaCommunitySnapshot? {
        try readJSONStrict(WuwaCommunitySnapshot.self, from: rootDir.appendingPathComponent("snapshot.json"))
    }

    func saveSnapshot(_ snapshot: WuwaCommunitySnapshot) throws {
        try writeJSON(snapshot, to: rootDir.appendingPathComponent("snapshot.json"))
    }

    func clearCommunityData() {
        try? fm.removeItem(at: rootDir.appendingPathComponent("snapshot.json"))
        try? fm.removeItem(at: detailsDir)
    }

    func loadAllDetails(gameRoleId: String) -> [Int: WuwaResonatorDetail] {
        let dir = detailsDir.appendingPathComponent(safeComponent(gameRoleId), isDirectory: true)
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return [:]
        }
        var out: [Int: WuwaResonatorDetail] = [:]
        for url in urls where url.pathExtension == "json" {
            if let detail = try? readJSONStrict(WuwaResonatorDetail.self, from: url) {
                out[detail.role.roleId] = detail
            }
        }
        return out
    }

    func loadDetail(gameRoleId: String, resonatorId: Int) throws -> WuwaResonatorDetail? {
        let file = detailURL(gameRoleId: gameRoleId, resonatorId: resonatorId)
        return try readJSONStrict(WuwaResonatorDetail.self, from: file)
    }

    @discardableResult
    func saveDetail(
        gameRoleId: String,
        detail: WuwaResonatorDetail,
        recordedAt: String? = nil
    ) throws -> [WuwaResonatorHistoryEntry] {
        try saveDetailWithDelta(gameRoleId: gameRoleId, detail: detail, recordedAt: recordedAt).history
    }

    /// Saves the latest resonator detail and appends newly changed echo history snapshot(s),
    /// returning both the updated full timeline and only the newly added entries for incremental cloud sync.
    func saveDetailWithDelta(
        gameRoleId: String,
        detail: WuwaResonatorDetail,
        recordedAt: String? = nil
    ) throws -> (history: [WuwaResonatorHistoryEntry], added: [WuwaResonatorHistoryEntry]) {
        let resonatorId = detail.role.roleId
        let timestamp = recordedAt ?? SharedDateFormatters.iso8601String()
        let detailFile = detailURL(gameRoleId: gameRoleId, resonatorId: resonatorId)

        var history = try loadHistory(gameRoleId: gameRoleId, resonatorId: resonatorId)
        let newFingerprint = Self.computeFingerprint(for: detail)
        var added: [WuwaResonatorHistoryEntry] = []

        if history.isEmpty, let oldDetail = try? readJSONStrict(WuwaResonatorDetail.self, from: detailFile) {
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
            try writeJSON(history, to: historyURL(gameRoleId: gameRoleId, resonatorId: resonatorId))
        }

        try writeJSON(detail, to: detailFile)
        return (history, added)
    }

    // MARK: - Echo History

    func loadHistory(gameRoleId: String, resonatorId: Int) throws -> [WuwaResonatorHistoryEntry] {
        let file = historyURL(gameRoleId: gameRoleId, resonatorId: resonatorId)
        return try readJSONStrict([WuwaResonatorHistoryEntry].self, from: file) ?? []
    }

    func loadAllHistories(gameRoleId: String) -> [Int: [WuwaResonatorHistoryEntry]] {
        let dir = historyDir.appendingPathComponent(safeComponent(gameRoleId), isDirectory: true)
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return [:]
        }
        var out: [Int: [WuwaResonatorHistoryEntry]] = [:]
        for url in urls where url.pathExtension == "json" {
            if let rid = Int(url.deletingPathExtension().lastPathComponent),
               let entries = try? readJSONStrict([WuwaResonatorHistoryEntry].self, from: url),
               !entries.isEmpty {
                out[rid] = entries
            }
        }
        return out
    }

    func loadAllHistoriesList(gameRoleId: String) -> [WuwaResonatorHistoryEntry] {
        loadAllHistories(gameRoleId: gameRoleId).values.flatMap { $0 }
    }

    /// Merges incoming history snapshots (e.g. from PC `waveshelf.db` via Relay server) into local storage:
    /// delegates timestamp ordering & adjacent fingerprint folding to `SharedHistoryFingerprint.foldAdjacentHistory`,
    /// keeps newest-first capped at 50 entries per resonator, accurately counts newly added unfolded entries even
    /// when capped at 50, and backfills missing detail caches for offline viewing / Calc Lab.
    @discardableResult
    func mergeHistories(
        gameRoleId: String,
        incoming: [WuwaResonatorHistoryEntry]
    ) throws -> (byRoleId: [Int: [WuwaResonatorHistoryEntry]], added: Int) {
        struct TaggedHistoryEntry {
            var entry: WuwaResonatorHistoryEntry
            var hadExisting: Bool
        }

        let cleanRoleId = gameRoleId.trimmingCharacters(in: .whitespacesAndNewlines)
        var incomingByRole: [Int: [WuwaResonatorHistoryEntry]] = [:]
        for item in incoming where item.resonatorId > 0 && !item.fingerprint.isEmpty {
            var copy = item
            if copy.gameRoleId.isEmpty { copy.gameRoleId = cleanRoleId }
            incomingByRole[item.resonatorId, default: []].append(copy)
        }

        guard !incomingByRole.isEmpty else {
            return (loadAllHistories(gameRoleId: gameRoleId), 0)
        }

        // Validate/load target resonator history files strictly first so corrupt files are quarantined
        // and never silently overwritten with an empty baseline.
        var existingTargetHistories: [Int: [WuwaResonatorHistoryEntry]] = [:]
        for resonatorId in incomingByRole.keys {
            existingTargetHistories[resonatorId] = try loadHistory(gameRoleId: gameRoleId, resonatorId: resonatorId)
        }

        var existingByRole = loadAllHistories(gameRoleId: gameRoleId)
        var netAdded = 0
        for (resonatorId, newEntries) in incomingByRole {
            let prevList = existingTargetHistories[resonatorId] ?? []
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
                    if earlier.entry.attributes.isEmpty, !later.entry.attributes.isEmpty {
                        earlier.entry.attributes = later.entry.attributes
                    }
                    if earlier.entry.echoes.isEmpty, !later.entry.echoes.isEmpty {
                        earlier.entry.echoes = later.entry.echoes
                    }
                    if earlier.entry.weaponName.isEmpty, !later.entry.weaponName.isEmpty {
                        earlier.entry.weaponName = later.entry.weaponName
                    }
                    if earlier.entry.weaponLevel == 0, later.entry.weaponLevel > 0 {
                        earlier.entry.weaponLevel = later.entry.weaponLevel
                    }
                    if earlier.entry.weaponResonanceLevel == 0, later.entry.weaponResonanceLevel > 0 {
                        earlier.entry.weaponResonanceLevel = later.entry.weaponResonanceLevel
                    }
                },
                assignSequentialId: { tagged, seqId in
                    tagged.entry.id = seqId
                }
            )

            let newestFirst = folded.newestFirst.map(\.entry)
            let roleAdded = folded.newestFirst.reduce(0) { $0 + ($1.hadExisting ? 0 : 1) }
            netAdded += roleAdded

            existingByRole[resonatorId] = newestFirst
            try writeJSON(newestFirst, to: historyURL(gameRoleId: gameRoleId, resonatorId: resonatorId))

            let detailFile = detailURL(gameRoleId: gameRoleId, resonatorId: resonatorId)
            if !fm.fileExists(atPath: detailFile.path),
               let newestDetail = newestFirst.compactMap(\.detail).first {
                try writeJSON(newestDetail, to: detailFile)
            }
        }

        return (existingByRole, netAdded)
    }

    nonisolated static func parseISO8601Timestamp(_ raw: String) -> TimeInterval? {
        SharedDateFormatters.parseISO8601Timestamp(raw)
    }

    nonisolated static func computeFingerprint(for detail: WuwaResonatorDetail) -> String {
        let weaponPart: String
        if let w = detail.weapon {
            weaponPart = "\(w.weaponId):\(w.level):\(w.resonanceLevel)"
        } else {
            weaponPart = "0:0:0"
        }
        let echoParts = detail.echoes.map { echo in
            let mains = SharedHistoryFingerprint.canonicalKeyValueList(
                echo.mainProps.map { ($0.name, $0.value) }
            )
            let subs = SharedHistoryFingerprint.canonicalKeyValueList(
                echo.subProps.map { ($0.name, $0.value) }
            )
            return "\(echo.phantomId):\(echo.cost):\(echo.level):[\(mains)]:[\(subs)]"
        }.joined(separator: ";")
        let material = "lv=\(detail.role.level)|ch=\(detail.role.chainLevel)|wp=\(weaponPart)|ec=\(echoParts)"
        return SharedHistoryFingerprint.sha256Hex(material)
    }

    private func makeHistoryEntry(
        id: Int,
        gameRoleId: String,
        detail: WuwaResonatorDetail,
        fingerprint: String,
        recordedAt: String
    ) -> WuwaResonatorHistoryEntry {
        WuwaResonatorHistoryEntry(
            id: id,
            gameRoleId: gameRoleId,
            resonatorId: detail.role.roleId,
            fingerprint: fingerprint,
            recordedAt: recordedAt,
            level: detail.role.level,
            chainLevel: detail.role.chainLevel,
            weaponName: detail.weapon?.name ?? "",
            weaponLevel: detail.weapon?.level ?? 0,
            weaponResonanceLevel: detail.weapon?.resonanceLevel ?? 0,
            attributes: detail.attributes,
            echoes: detail.echoes,
            detail: detail
        )
    }

    private func nextHistoryId(from entries: [WuwaResonatorHistoryEntry]) -> Int {
        (entries.map(\.id).max() ?? 0) + 1
    }

    // MARK: - Pulls & Backup Import/Export

    func loadPulls() throws -> [WuwaPullRecord] {
        try readJSONStrict([WuwaPullRecord].self, from: rootDir.appendingPathComponent("pulls.json")) ?? []
    }

    @discardableResult
    func mergePulls(_ incoming: [WuwaPullRecord]) throws -> (all: [WuwaPullRecord], added: Int) {
        let existingPulls = try loadPulls()
        var byId: [String: WuwaPullRecord] = [:]
        for existing in existingPulls {
            byId[existing.id] = existing
        }
        var added = 0
        for rec in incoming {
            if var prev = byId[rec.id] {
                // Enrich legacy records missing intra-second `seq` without counting as newly added.
                if prev.seq == nil, let seq = rec.seq {
                    prev.seq = seq
                    byId[rec.id] = prev
                }
            } else {
                byId[rec.id] = rec
                added += 1
            }
        }
        let sorted = byId.values.sorted { lhs, rhs in
            if lhs.pulledAt != rhs.pulledAt { return lhs.pulledAt > rhs.pulledAt }
            let lSeq = lhs.seq ?? 0
            let rSeq = rhs.seq ?? 0
            if lSeq != rSeq { return lSeq > rSeq }
            if lhs.occurrence != rhs.occurrence { return lhs.occurrence > rhs.occurrence }
            return lhs.id > rhs.id
        }
        try writeJSON(sorted, to: rootDir.appendingPathComponent("pulls.json"))
        return (sorted, added)
    }

    func exportBackupData(gameRoleId: String? = nil) throws -> Data {
        let histories = gameRoleId.map { loadAllHistoriesList(gameRoleId: $0) }
        let bundle = WuwaBackupBundle(
            schemaVersion: 1,
            exportedAt: SharedDateFormatters.iso8601String(),
            pulls: try loadPulls(),
            settings: [:],
            catalogStates: [],
            resonatorHistories: histories?.isEmpty == false ? histories : nil
        )
        return try encoder.encode(bundle)
    }

    func importBackupData(
        _ data: Data,
        gameRoleId: String? = nil
    ) throws -> (all: [WuwaPullRecord], added: Int, historiesAdded: Int) {
        if let bundle = try? decoder.decode(WuwaBackupBundle.self, from: data) {
            let pullResult = try mergePulls(bundle.pulls)
            var historiesAdded = 0
            if let entries = bundle.resonatorHistories, !entries.isEmpty {
                let grouped = Dictionary(grouping: entries) { entry -> String in
                    let raw = entry.gameRoleId.trimmingCharacters(in: .whitespacesAndNewlines)
                    return raw.isEmpty ? (gameRoleId ?? "default") : raw
                }
                for (gid, items) in grouped {
                    let res = try mergeHistories(gameRoleId: gid, incoming: items)
                    historiesAdded += res.added
                }
            }
            return (pullResult.all, pullResult.added, historiesAdded)
        }
        if let rawPulls = try? decoder.decode([WuwaPullRecord].self, from: data) {
            let pullResult = try mergePulls(rawPulls)
            return (pullResult.all, pullResult.added, 0)
        }
        throw WuwaAPIError.decodeError("备份文件不是有效的 WaveShelf 唤取 JSON 格式。")
    }

    // MARK: - Helpers

    private func detailURL(gameRoleId: String, resonatorId: Int) -> URL {
        detailsDir
            .appendingPathComponent(safeComponent(gameRoleId), isDirectory: true)
            .appendingPathComponent("\(resonatorId).json")
    }

    private func historyURL(gameRoleId: String, resonatorId: Int) -> URL {
        historyDir
            .appendingPathComponent(safeComponent(gameRoleId), isDirectory: true)
            .appendingPathComponent("\(resonatorId).json")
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
            throw WuwaStorageError.readFailed(fileName: url.lastPathComponent, reason: error.localizedDescription)
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            let backupName = quarantineCorruptFile(at: url)
            throw WuwaStorageError.corruptedFile(fileName: url.lastPathComponent, backupName: backupName)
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
            throw WuwaStorageError.writeFailed(fileName: url.lastPathComponent, reason: error.localizedDescription)
        }
    }
}
