import Foundation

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

    func loadCodex() -> SilverCodexSnapshot? {
        readJSON(SilverCodexSnapshot.self, from: rootDir.appendingPathComponent("codex.json"))
    }

    func saveCodex(_ snapshot: SilverCodexSnapshot) {
        writeJSON(snapshot, to: rootDir.appendingPathComponent("codex.json"))
    }

    func loadAllCharacterDetails() -> [String: SilverCharacterDetail] {
        guard let urls = try? fm.contentsOfDirectory(at: detailsDir, includingPropertiesForKeys: nil) else {
            return [:]
        }
        var out: [String: SilverCharacterDetail] = [:]
        for url in urls where url.pathExtension == "json" {
            if let detail = readJSON(SilverCharacterDetail.self, from: url) {
                out[detail.id] = detail
            }
        }
        return out
    }

    func loadCharacterDetail(id: String) -> SilverCharacterDetail? {
        readJSON(SilverCharacterDetail.self, from: detailURL(id: id))
    }

    func saveCharacterDetail(_ detail: SilverCharacterDetail) {
        writeJSON(detail, to: detailURL(id: detail.id))
    }

    func clearCodexCache() {
        try? fm.removeItem(at: rootDir.appendingPathComponent("codex.json"))
        try? fm.removeItem(at: detailsDir)
    }

    // MARK: - Ownership Marks

    func loadOwnership() -> SilverOwnershipState {
        readJSON(SilverOwnershipState.self, from: rootDir.appendingPathComponent("ownership.json")) ?? .empty
    }

    func saveOwnership(_ state: SilverOwnershipState) {
        writeJSON(state, to: rootDir.appendingPathComponent("ownership.json"))
    }

    // MARK: - Gacha Pulls & Backup Import/Export

    func loadPulls() -> [SilverPullRecord] {
        readJSON([SilverPullRecord].self, from: rootDir.appendingPathComponent("pulls.json")) ?? []
    }

    @discardableResult
    func mergePulls(_ incoming: [SilverPullRecord]) -> (all: [SilverPullRecord], added: Int) {
        var byId: [String: SilverPullRecord] = [:]
        for existing in loadPulls() {
            byId[existing.id] = existing
        }
        var added = 0
        for rec in incoming where !rec.id.isEmpty && byId[rec.id] == nil {
            byId[rec.id] = rec
            added += 1
        }
        let sorted = SilverGachaAnalyzer.sortNewestFirst(Array(byId.values))
        writeJSON(sorted, to: rootDir.appendingPathComponent("pulls.json"))
        return (sorted, added)
    }

    func clearPulls() {
        try? fm.removeItem(at: rootDir.appendingPathComponent("pulls.json"))
    }

    func exportBackupData() throws -> Data {
        let own = loadOwnership()
        let bundle = SilverBackupBundle(
            schemaVersion: 1,
            exportedAt: SharedDateFormatters.iso8601String(),
            pulls: loadPulls(),
            manualCharacterIds: Array(own.manualCharacterIds).sorted(),
            manualMotiveIds: Array(own.manualMotiveIds).sorted()
        )
        return try encoder.encode(bundle)
    }

    func importBackupData(_ data: Data) throws -> (all: [SilverPullRecord], added: Int, ownership: SilverOwnershipState) {
        if let bundle = try? decoder.decode(SilverBackupBundle.self, from: data) {
            let merged = mergePulls(bundle.pulls)
            var own = loadOwnership()
            if let charIds = bundle.manualCharacterIds {
                own.manualCharacterIds.formUnion(charIds)
            }
            if let motiveIds = bundle.manualMotiveIds {
                own.manualMotiveIds.formUnion(motiveIds)
            }
            saveOwnership(own)
            return (merged.all, merged.added, own)
        }
        if let rawPulls = try? decoder.decode([SilverPullRecord].self, from: data) {
            let merged = mergePulls(rawPulls)
            return (merged.all, merged.added, loadOwnership())
        }
        throw SilverGachaAPIError.decodeError("备份文件不是有效的《白银之城》破幕 JSON 格式。")
    }

    // MARK: - Helpers

    private func detailURL(id: String) -> URL {
        detailsDir.appendingPathComponent("\(SharedHistoryFingerprint.safePathComponent(id)).json")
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
