import Foundation

enum SilverStorageError: LocalizedError, Sendable {
    case corruptedFile(fileName: String, backupName: String)
    case readFailed(fileName: String, reason: String)
    case writeFailed(fileName: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .corruptedFile(let fileName, let backupName):
            return "白银之城本地数据文件 \(fileName) 已损坏，已自动备份至 \(backupName) 以防覆写丢失。"
        case .readFailed(let fileName, let reason):
            return "读取白银之城本地文件 \(fileName) 失败：\(reason)"
        case .writeFailed(let fileName, let reason):
            return "写入白银之城本地文件 \(fileName) 失败：\(reason)"
        }
    }
}

/// Persistent local store in `Application Support/RelaySilverPalace/` for versioned codex catalog,
/// full character skill details, deduplicated gacha pull history, ownership marks, and JSON backups.
actor SilverStorage {
    static let shared = SilverStorage()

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
            self.rootDir = base.appendingPathComponent("RelaySilverPalace", isDirectory: true)
        }
    }

    private var detailsDir: URL { rootDir.appendingPathComponent("details", isDirectory: true) }

    // MARK: - Codex Catalog & Character Details

    func loadCodex() throws -> SilverCodexSnapshot? {
        try readJSONStrict(SilverCodexSnapshot.self, from: rootDir.appendingPathComponent("codex.json"))
    }

    func saveCodex(_ snapshot: SilverCodexSnapshot) throws {
        try writeJSON(snapshot, to: rootDir.appendingPathComponent("codex.json"))
    }

    func loadAllCharacterDetails() -> [String: SilverCharacterDetail] {
        guard let urls = try? fm.contentsOfDirectory(at: detailsDir, includingPropertiesForKeys: nil) else {
            return [:]
        }
        var out: [String: SilverCharacterDetail] = [:]
        for url in urls where url.pathExtension == "json" {
            if let detail = try? readJSONStrict(SilverCharacterDetail.self, from: url) {
                out[detail.id] = detail
            }
        }
        return out
    }

    func loadCharacterDetail(id: String) throws -> SilverCharacterDetail? {
        try readJSONStrict(SilverCharacterDetail.self, from: detailURL(id: id))
    }

    func saveCharacterDetail(_ detail: SilverCharacterDetail) throws {
        try writeJSON(detail, to: detailURL(id: detail.id))
    }

    func clearCodexCache() {
        try? fm.removeItem(at: rootDir.appendingPathComponent("codex.json"))
        try? fm.removeItem(at: detailsDir)
    }

    // MARK: - Ownership Marks

    func loadOwnership() throws -> SilverOwnershipState {
        try readJSONStrict(SilverOwnershipState.self, from: rootDir.appendingPathComponent("ownership.json")) ?? .empty
    }

    func saveOwnership(_ state: SilverOwnershipState) throws {
        try writeJSON(state, to: rootDir.appendingPathComponent("ownership.json"))
    }

    // MARK: - Gacha Pulls & Backup Import/Export

    func loadPulls() throws -> [SilverPullRecord] {
        try readJSONStrict([SilverPullRecord].self, from: rootDir.appendingPathComponent("pulls.json")) ?? []
    }

    @discardableResult
    func mergePulls(_ incoming: [SilverPullRecord]) throws -> (all: [SilverPullRecord], added: Int) {
        let existingPulls = try loadPulls()
        var byId: [String: SilverPullRecord] = [:]
        for existing in existingPulls {
            byId[existing.id] = existing
        }
        var added = 0
        for rec in incoming where !rec.id.isEmpty && byId[rec.id] == nil {
            byId[rec.id] = rec
            added += 1
        }
        let sorted = SilverGachaAnalyzer.sortNewestFirst(Array(byId.values))
        try writeJSON(sorted, to: rootDir.appendingPathComponent("pulls.json"))
        return (sorted, added)
    }

    func clearPulls() {
        try? fm.removeItem(at: rootDir.appendingPathComponent("pulls.json"))
    }

    func exportBackupData() throws -> Data {
        let own = try loadOwnership()
        let bundle = SilverBackupBundle(
            schemaVersion: 1,
            exportedAt: SharedDateFormatters.iso8601String(),
            pulls: try loadPulls(),
            manualCharacterIds: Array(own.manualCharacterIds).sorted(),
            manualMotiveIds: Array(own.manualMotiveIds).sorted()
        )
        return try encoder.encode(bundle)
    }

    func importBackupData(_ data: Data) throws -> (all: [SilverPullRecord], added: Int, ownership: SilverOwnershipState) {
        if let bundle = try? decoder.decode(SilverBackupBundle.self, from: data) {
            let merged = try mergePulls(bundle.pulls)
            var own = try loadOwnership()
            if let charIds = bundle.manualCharacterIds {
                own.manualCharacterIds.formUnion(charIds)
            }
            if let motiveIds = bundle.manualMotiveIds {
                own.manualMotiveIds.formUnion(motiveIds)
            }
            try saveOwnership(own)
            return (merged.all, merged.added, own)
        }
        if let rawPulls = try? decoder.decode([SilverPullRecord].self, from: data) {
            let merged = try mergePulls(rawPulls)
            return (merged.all, merged.added, try loadOwnership())
        }
        throw SilverGachaAPIError.decodeError("备份文件不是有效的《白银之城》破幕 JSON 格式。")
    }

    // MARK: - Helpers

    private func detailURL(id: String) -> URL {
        detailsDir.appendingPathComponent("\(SharedHistoryFingerprint.safePathComponent(id)).json")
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
            throw SilverStorageError.readFailed(fileName: url.lastPathComponent, reason: error.localizedDescription)
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            let backupName = quarantineCorruptFile(at: url)
            throw SilverStorageError.corruptedFile(fileName: url.lastPathComponent, backupName: backupName)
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
            throw SilverStorageError.writeFailed(fileName: url.lastPathComponent, reason: error.localizedDescription)
        }
    }
}
