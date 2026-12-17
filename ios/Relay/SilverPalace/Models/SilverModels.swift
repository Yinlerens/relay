import Foundation
import SwiftUI

// MARK: - Section & Routing

enum SilverSection: String, CaseIterable, Identifiable, Sendable {
    case characters
    case archive
    case gacha

    var id: String { rawValue }

    var title: String {
        switch self {
        case .characters: return "角色"
        case .archive: return "图鉴"
        case .gacha: return "破幕"
        }
    }
}

enum SilverRoute: Hashable, Sendable {
    case character(String)
    case motive(String)
}

// MARK: - Theme & Text Helpers

enum SilverStyle {
    /// Moonlit liquid-silver indigo accent paired with Victorian amber gold.
    static let accent = Color.adaptive(light: 0x55689F, dark: 0x95AAE6)
    static let accentRaw = Color(hex: 0x6F84C4)
    static let gold = Color.adaptive(light: 0xB88224, dark: 0xE7B85B)
    static let purple = Color.adaptive(light: 0x7A54B8, dark: 0xB692F2)
    static let blue = Color.adaptive(light: 0x3D78B8, dark: 0x70ACEB)

    static func rarityColor(_ rarity: Int) -> Color {
        switch rarity {
        case 5...: return gold
        case 4: return purple
        case 3: return blue
        default: return Palette.textSecondary
        }
    }

    static func rarityLabel(_ rarity: Int) -> String {
        rarity > 0 ? "\(rarity)★" : "—"
    }

    static func elementColor(_ element: String) -> Color {
        switch element.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "燃烧": return Color(hex: 0xE25B45)
        case "凝结": return Color(hex: 0x4EA6D8)
        case "重力": return Color(hex: 0x8F6BC8)
        case "电激": return Color(hex: 0xD9A338)
        case "辐射": return Color(hex: 0x56B06E)
        case "纯化": return Color(hex: 0x66B2B2)
        case "腐化": return Color(hex: 0x9D4A6E)
        default: return accent
        }
    }

    static func elementSymbol(_ element: String) -> String {
        switch element.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "燃烧": return "flame.fill"
        case "凝结": return "snowflake"
        case "重力": return "globe.desk.fill"
        case "电激": return "bolt.fill"
        case "辐射": return "aqi.medium"
        case "纯化": return "sparkles"
        case "腐化": return "drop.triangle.fill"
        default: return "circle.hexagongrid.fill"
        }
    }

    /// Cleans in-game rich text tags such as `<img id="..."/>`, `<TextMask ...>`, `<color=...>`.
    static func cleanRichText(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var out = trimmed
        // Strip self-closing or paired angle-bracket tags used by UE rich text
        while let open = out.firstIndex(of: "<"),
              let close = out[open...].firstIndex(of: ">") {
            let tag = String(out[open...close])
            if tag.lowercased().hasPrefix("<br") {
                out.replaceSubrange(open...close, with: "\n")
            } else {
                out.replaceSubrange(open...close, with: "")
            }
        }
        return out
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func cleanIdentityName(_ raw: String) -> String {
        let cleaned = cleanRichText(raw)
        switch cleaned.lowercased() {
        case "hero": return "英雄"
        case "guardian": return "守护者"
        case "outlaw": return "亡命者"
        case "witness": return "证人"
        case "saviour", "savior": return "救世主"
        case "victim": return "受害者"
        default: return cleaned
        }
    }

    /// Resolves character display name safely when upstream uses spoiler `<TextMask MaskID="..."/>`.
    static func resolveCharacterDisplayName(name: String, title: String) -> String {
        let cleanName = cleanRichText(name)
        let cleanTitle = cleanRichText(title)
        if !cleanName.isEmpty {
            return cleanName
        }
        if !cleanTitle.isEmpty {
            return cleanTitle
        }
        return "未知角色"
    }

    /// Interpolates `{0}`, `{1}` placeholders in Motive effect descriptions using refine-stage values.
    static func interpolateMotiveEffect(template: String, values: [String]) -> String {
        var result = cleanRichText(template)
        for (idx, val) in values.enumerated() {
            result = result.replacingOccurrences(of: "{\(idx)}", with: val)
        }
        return result
    }

    /// Formats a numeric/string stat value cleanly with optional percent sign.
    static func formatStatValue(_ raw: String, isPercent: Bool) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "—" }
        if isPercent && !trimmed.hasSuffix("%") {
            return "\(trimmed)%"
        }
        return trimmed
    }

    /// Normalizes CDN icon paths that may omit the `https://api.everness.info/sp` host prefix.
    static func normalizeAssetURL(_ raw: String?) -> String {
        guard let raw else { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://") {
            return trimmed
        }
        if trimmed.hasPrefix("/Game/") {
            let suffix = trimmed.dropFirst("/Game".count)
            let webp = suffix.hasSuffix(".webp") ? String(suffix) : "\(suffix).webp"
            return "https://api.everness.info/sp\(webp)"
        }
        if trimmed.hasPrefix("/") {
            return "https://api.everness.info/sp\(trimmed)"
        }
        return trimmed
    }
}

// MARK: - Flexible Scalar Decoder

struct SilverFlexString: Codable, Hashable, Sendable {
    let value: String

    init(_ value: String) {
        self.value = value
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let s = try? container.decode(String.self) {
            self.value = s
        } else if let i = try? container.decode(Int.self) {
            self.value = String(i)
        } else if let d = try? container.decode(Double.self) {
            if d.rounded() == d && abs(d) < 1e12 {
                self.value = String(Int(d))
            } else {
                self.value = String(format: "%.2f", d)
                    .replacingOccurrences(of: #"0+$"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: #"\.$"#, with: "", options: .regularExpression)
            }
        } else if let b = try? container.decode(Bool.self) {
            self.value = b ? "true" : "false"
        } else {
            self.value = ""
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

// MARK: - Codex Models (Characters, Skills, Motives, Equipments)

struct SilverStatCurve: Codable, Hashable, Sendable, Identifiable {
    var id: String { "\(statId):\(name)" }
    var statId: String
    var name: String
    var iconUrl: String
    var bShowPercent: Bool
    var values: [String]

    func value(atLevel level: Int) -> String {
        guard !values.isEmpty else { return "—" }
        let idx = max(0, min(values.count - 1, level - 1))
        return SilverStyle.formatStatValue(values[idx], isPercent: bShowPercent)
    }
}

struct SilverMaterialItem: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var name: String
    var iconUrl: String
    var rarity: Int
    var amount: Int
}

struct SilverStageMaterials: Codable, Hashable, Sendable, Identifiable {
    var id: String { level }
    var level: String
    var items: [SilverMaterialItem]
}

struct SilverSkillStat: Codable, Hashable, Sendable, Identifiable {
    var id: String { "\(statId):\(name)" }
    var statId: String
    var name: String
    var bShowPercent: Bool
    var values: [String]

    func value(atLevel level: Int) -> String {
        guard !values.isEmpty else { return "—" }
        let idx = max(0, min(values.count - 1, level - 1))
        return SilverStyle.formatStatValue(values[idx], isPercent: bShowPercent)
    }
}

struct SilverSkillNode: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var type: String
    var name: String
    var iconUrl: String
    var value: Double?
    var bShowPercent: Bool

    var formattedValue: String? {
        guard let value else { return nil }
        let num = value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
        return bShowPercent ? "+\(num)%" : "+\(num)"
    }
}

struct SilverAbility: Codable, Hashable, Sendable, Identifiable {
    var id: String { "\(type):\(name)" }
    var type: String
    var typeName: String
    var name: String
    var briefIntro: String
    var intro: String
    var iconUrl: String
    var stats: [SilverSkillStat]
    var nodes: [SilverSkillNode]
    var materials: [SilverStageMaterials]

    var maxSkillLevel: Int {
        max(1, stats.map(\.values.count).max() ?? 1)
    }
}

struct SilverPersona: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var stage: Int
    var name: String
    var desc: String
    var iconUrl: String
}

struct SilverCharacterBio: Codable, Hashable, Sendable {
    var description: String
    var likes: String
    var dislikes: String
    var impressions: String
}

struct SilverMotiveRefineParams: Codable, Hashable, Sendable, Identifiable {
    var id: Int { refine }
    var refine: Int
    var values: [String]
}

struct SilverMotiveEffect: Codable, Hashable, Sendable {
    var name: String
    var desc: String
    var params: [SilverMotiveRefineParams]

    func renderedDescription(refine: Int) -> String {
        let target = params.first(where: { $0.refine == refine }) ?? params.first
        return SilverStyle.interpolateMotiveEffect(template: desc, values: target?.values ?? [])
    }

    var maxRefine: Int {
        max(1, params.map(\.refine).max() ?? 1)
    }
}

struct SilverCharacterSummary: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var rawName: String
    var title: String
    var displayName: String
    var rarity: Int
    var elementName: String
    var identityName: String
    var tagName: String
    var teamHeadIconUrl: String
    var portraitUrl: String
    var elementIconUrl: String
    var identityIconUrl: String

    /// All names/aliases used to match pulls in gacha records (e.g. `灰姑娘` / `厄什栗`).
    var matchKeys: [String] {
        var out: [String] = []
        let candidates = [displayName, SilverStyle.cleanRichText(rawName), SilverStyle.cleanRichText(title)]
        for c in candidates where !c.isEmpty && !out.contains(c) {
            out.append(c)
        }
        // Known CN official alias for Cinderella (1501 uses <TextMask> in game table)
        if id == "1501" {
            for alias in ["灰姑娘", "厄什栗"] where !out.contains(alias) {
                out.append(alias)
            }
        }
        return out
    }
}

struct SilverCharacterDetail: Codable, Hashable, Sendable, Identifiable {
    var summary: SilverCharacterSummary
    var birthday: String
    var elementDesc: String
    var identityDesc: String
    var tagDesc: String
    var stats: [SilverStatCurve]
    var abilities: [SilverAbility]
    var personas: [SilverPersona]
    var breakthroughs: [SilverStageMaterials]
    var bio: SilverCharacterBio?
    var preferrableGifts: [SilverMaterialItem]
    var gameVersion: String

    var id: String { summary.id }

    var maxStatLevel: Int {
        max(1, stats.map(\.values.count).max() ?? 80)
    }
}

struct SilverMotive: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var name: String
    var desc: String
    var iconUrl: String
    var portraitUrl: String
    var artworkUrl: String
    var rarity: Int
    var identityName: String
    var identityIconUrl: String
    var stats: [SilverStatCurve]
    var effect: SilverMotiveEffect?
    var breakthroughs: [SilverStageMaterials]

    var preferredArtworkUrl: String {
        if !artworkUrl.isEmpty { return artworkUrl }
        if !portraitUrl.isEmpty { return portraitUrl }
        return iconUrl
    }

    var maxStatLevel: Int {
        max(1, stats.map(\.values.count).max() ?? 80)
    }
}

struct SilverEquipmentSlot: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var name: String
    var iconUrl: String
}

struct SilverSuitBonusAttr: Codable, Hashable, Sendable, Identifiable {
    var id: String { "\(type):\(name)" }
    var type: String
    var name: String
    var iconUrl: String
    var value: Double
    var bShowPercent: Bool

    var formattedValue: String {
        let num = value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
        return bShowPercent ? "+\(num)%" : "+\(num)"
    }
}

struct SilverSuitBonus: Codable, Hashable, Sendable, Identifiable {
    var id: Int { pieceCount }
    var pieceCount: Int
    var attributes: [SilverSuitBonusAttr]
}

struct SilverEquipmentPiece: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var name: String
    var rarity: Int
    var slotId: Int
    var slotName: String
    var iconUrl: String
    var desc: String
}

struct SilverEquipmentSuit: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var name: String
    var desc: String
    var iconUrl: String
    var bonuses: [SilverSuitBonus]
    var pieces: [SilverEquipmentPiece]
}

struct SilverCodexSnapshot: Codable, Equatable, Sendable {
    var gameVersion: String
    var fetchedAt: String
    var characters: [SilverCharacterSummary]
    var motives: [SilverMotive]
    var equipmentSlots: [SilverEquipmentSlot]
    var equipmentSuits: [SilverEquipmentSuit]

    static let empty = SilverCodexSnapshot(
        gameVersion: "",
        fetchedAt: "",
        characters: [],
        motives: [],
        equipmentSlots: [],
        equipmentSuits: []
    )
}

// MARK: - Ownership State (Gacha-Derived + Manual Marks)

struct SilverOwnershipState: Codable, Equatable, Sendable {
    var manualCharacterIds: Set<String>
    var manualMotiveIds: Set<String>

    static let empty = SilverOwnershipState(manualCharacterIds: [], manualMotiveIds: [])
}

// MARK: - Gacha (破幕) Models & Analytics

struct SilverPoolRule: Hashable, Sendable {
    let poolId: Int
    let title: String
    let shortName: String
    let hardPity: Int
    /// In Silver Palace's 限时剧目 (2001), losing 50/50 to a standard 5★ (level 3) does NOT reset the 100-pull UP guarantee!
    let resetsUpOnly: Bool
    let isWeaponPool: Bool
    let baseFiveStarRate: Double
    let comprehensiveRate: Double

    static func rule(for poolId: Int, fallbackName: String = "") -> SilverPoolRule {
        switch poolId {
        case 2001:
            return SilverPoolRule(
                poolId: 2001,
                title: "限时剧目",
                shortName: "限时剧目",
                hardPity: 100,
                resetsUpOnly: true,
                isWeaponPool: false,
                baseFiveStarRate: 0.004,
                comprehensiveRate: 0.014
            )
        case 3001:
            return SilverPoolRule(
                poolId: 3001,
                title: "限时独白",
                shortName: "限时独白",
                hardPity: 80,
                resetsUpOnly: false,
                isWeaponPool: true,
                baseFiveStarRate: 0.004,
                comprehensiveRate: 0.015
            )
        case 1001:
            return SilverPoolRule(
                poolId: 1001,
                title: "固定剧目",
                shortName: "固定剧目",
                hardPity: 80,
                resetsUpOnly: false,
                isWeaponPool: false,
                baseFiveStarRate: 0.004,
                comprehensiveRate: 0.014
            )
        case 1002:
            return SilverPoolRule(
                poolId: 1002,
                title: "固定独白",
                shortName: "固定独白",
                hardPity: 80,
                resetsUpOnly: false,
                isWeaponPool: true,
                baseFiveStarRate: 0.004,
                comprehensiveRate: 0.015
            )
        case 4001:
            return SilverPoolRule(
                poolId: 4001,
                title: "首演剧目",
                shortName: "首演剧目",
                hardPity: 50,
                resetsUpOnly: false,
                isWeaponPool: false,
                baseFiveStarRate: 0.004,
                comprehensiveRate: 0.02
            )
        default:
            let name = fallbackName.trimmingCharacters(in: .whitespacesAndNewlines)
            return SilverPoolRule(
                poolId: poolId,
                title: name.isEmpty ? "卡池 \(poolId)" : name,
                shortName: name.isEmpty ? "池 \(poolId)" : name,
                hardPity: 80,
                resetsUpOnly: false,
                isWeaponPool: name.contains("独白"),
                baseFiveStarRate: 0.004,
                comprehensiveRate: 0.014
            )
        }
    }

    static let displayOrder: [Int] = [2001, 3001, 1001, 1002, 4001]
}

struct SilverPullRecord: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var roleId: String
    var poolId: Int
    var poolTypeName: String
    var itemTypeName: String
    var itemName: String
    /// Official `gacha.js` level classes: 0=normal (3★), 1=purple (4★), 2=purple-up (4★ UP), 3=yellow (5★ standard/off), 4=yellow-up (5★ UP).
    var level: Int
    var pulledAt: String
    var seq: Int
    var occurrence: Int
    var importedAt: String

    var starRank: Int {
        switch level {
        case 3, 4: return 5
        case 1, 2: return 4
        default: return 3
        }
    }

    var isFiveStar: Bool { level == 3 || level == 4 }
    var isUpFiveStar: Bool { level == 4 }
    var isStandardFiveStar: Bool { level == 3 }
    var isFourStar: Bool { level == 1 || level == 2 }
    var isUpItem: Bool { level == 2 || level == 4 }
}

struct SilverFiveStarEvent: Hashable, Sendable, Identifiable {
    var id: String
    var itemName: String
    var itemTypeName: String
    var pulledAt: String
    var isUp: Bool
    /// Pulls since previous 5★ of any type.
    var pitySinceAnyFive: Int
    /// Pulls since previous UP 5★ (meaningful for 限时剧目 2001 where off-banner 5★ does not reset UP count).
    var pitySinceUp: Int
    /// Cumulative pull index (1-based) in this pool.
    var pullIndex: Int
}

struct SilverPoolSummary: Hashable, Sendable, Identifiable {
    var id: Int { poolId }
    var poolId: Int
    var rule: SilverPoolRule
    var totalPulls: Int
    /// Pulls since last 5★ (either standard or UP).
    var currentPity: Int
    /// Pulls since last UP 5★ (for `resetsUpOnly == true`, this tracks progress toward the 100-pull UP guarantee).
    var currentUpPity: Int
    var fiveStarCount: Int
    var upFiveStarCount: Int
    var offBannerFiveStarCount: Int
    var fourStarCount: Int
    var averageFiveStarPity: Double?
    var averageUpPity: Double?
    /// Newest-first 5★ drop timeline.
    var fiveStarEvents: [SilverFiveStarEvent]
    /// Newest-first all pulls in this pool.
    var pulls: [SilverPullRecord]

    /// Primary pity progress shown in the main progress bar.
    var primaryPityCurrent: Int {
        rule.resetsUpOnly ? currentUpPity : currentPity
    }

    var primaryPityRemaining: Int {
        max(0, rule.hardPity - primaryPityCurrent)
    }

    var primaryPityFraction: Double {
        guard rule.hardPity > 0 else { return 0 }
        return min(1.0, max(0.0, Double(primaryPityCurrent) / Double(rule.hardPity)))
    }

    var upRate: Double? {
        guard rule.resetsUpOnly, fiveStarCount > 0 else { return nil }
        return Double(upFiveStarCount) / Double(fiveStarCount)
    }
}

enum SilverGachaAnalyzer {
    /// Sorts pulls chronologically (oldest -> newest) for accurate pity computation.
    static func sortChronological(_ pulls: [SilverPullRecord]) -> [SilverPullRecord] {
        pulls.sorted { lhs, rhs in
            if lhs.pulledAt != rhs.pulledAt {
                return SharedDateFormatters.compareISO8601Ascending(lhs.pulledAt, rhs.pulledAt)
            }
            if lhs.seq != rhs.seq { return lhs.seq < rhs.seq }
            if lhs.occurrence != rhs.occurrence { return lhs.occurrence < rhs.occurrence }
            return lhs.id < rhs.id
        }
    }

    /// Sorts pulls newest-first for UI display and storage.
    static func sortNewestFirst(_ pulls: [SilverPullRecord]) -> [SilverPullRecord] {
        Array(sortChronological(pulls).reversed())
    }

    static func summarizePools(from pulls: [SilverPullRecord]) -> [SilverPoolSummary] {
        guard !pulls.isEmpty else { return [] }
        let grouped = Dictionary(grouping: pulls, by: \.poolId)

        let sortedPoolIds = grouped.keys.sorted { a, b in
            let ia = SilverPoolRule.displayOrder.firstIndex(of: a) ?? Int.max
            let ib = SilverPoolRule.displayOrder.firstIndex(of: b) ?? Int.max
            if ia != ib { return ia < ib }
            return a < b
        }

        return sortedPoolIds.compactMap { poolId -> SilverPoolSummary? in
            guard let rawGroup = grouped[poolId], !rawGroup.isEmpty else { return nil }
            let chrono = sortChronological(rawGroup)
            let fallbackName = rawGroup.first(where: { !$0.poolTypeName.isEmpty })?.poolTypeName ?? ""
            let rule = SilverPoolRule.rule(for: poolId, fallbackName: fallbackName)

            var sinceAnyFive = 0
            var sinceUp = 0
            var fiveCount = 0
            var upCount = 0
            var offCount = 0
            var fourCount = 0
            var anyFivePities: [Int] = []
            var upPities: [Int] = []
            var events: [SilverFiveStarEvent] = []

            for (idx, pull) in chrono.enumerated() {
                sinceAnyFive += 1
                sinceUp += 1

                if pull.isFourStar {
                    fourCount += 1
                } else if pull.isFiveStar {
                    fiveCount += 1
                    let isUp = pull.isUpFiveStar || !rule.resetsUpOnly
                    if rule.resetsUpOnly {
                        if pull.isUpFiveStar {
                            upCount += 1
                            upPities.append(sinceUp)
                        } else {
                            offCount += 1
                        }
                    } else {
                        upCount += 1
                        upPities.append(sinceAnyFive)
                    }

                    anyFivePities.append(sinceAnyFive)
                    events.append(
                        SilverFiveStarEvent(
                            id: pull.id,
                            itemName: pull.itemName,
                            itemTypeName: pull.itemTypeName,
                            pulledAt: pull.pulledAt,
                            isUp: isUp,
                            pitySinceAnyFive: sinceAnyFive,
                            pitySinceUp: sinceUp,
                            pullIndex: idx + 1
                        )
                    )

                    sinceAnyFive = 0
                    if !rule.resetsUpOnly || pull.isUpFiveStar {
                        sinceUp = 0
                    }
                }
            }

            let avgFive = anyFivePities.isEmpty
                ? nil
                : Double(anyFivePities.reduce(0, +)) / Double(anyFivePities.count)
            let avgUp = upPities.isEmpty
                ? nil
                : Double(upPities.reduce(0, +)) / Double(upPities.count)

            return SilverPoolSummary(
                poolId: poolId,
                rule: rule,
                totalPulls: chrono.count,
                currentPity: sinceAnyFive,
                currentUpPity: sinceUp,
                fiveStarCount: fiveCount,
                upFiveStarCount: upCount,
                offBannerFiveStarCount: offCount,
                fourStarCount: fourCount,
                averageFiveStarPity: avgFive,
                averageUpPity: avgUp,
                fiveStarEvents: Array(events.reversed()),
                pulls: Array(chrono.reversed())
            )
        }
    }
}

// MARK: - Backup & Relay Sync DTOs

struct SilverBackupBundle: Codable, Sendable {
    var schemaVersion: Int
    var exportedAt: String
    var pulls: [SilverPullRecord]
    var manualCharacterIds: [String]?
    var manualMotiveIds: [String]?
}

struct SilverSyncStats: Codable, Sendable {
    var pullCount: Int
}

struct SilverSyncPayload: Codable, Sendable {
    var pulls: [SilverPullRecord]
    var stats: SilverSyncStats?
}

struct SilverSyncPushRequest: Codable, Sendable {
    var pulls: [SilverPullRecord]
}

struct SilverSyncPushResponse: Codable, Sendable {
    var ok: Bool
    var pullsAdded: Int?
    var pullsTotal: Int?
}

struct SilverDiscoveredPoolInfo: Codable, Hashable, Sendable, Identifiable {
    var id: String { "\(roleId):\(poolId)" }
    var poolId: Int
    var poolName: String
    var roleId: String
    var timestamp: Int
    var sourceFile: String
}

struct SilverLocalStatusResponse: Codable, Sendable {
    var available: Bool
    var logDirConfigured: Bool
    var discoveredPools: [SilverDiscoveredPoolInfo]
    var storedPullCount: Int
}

struct SilverLocalPoolScanResult: Codable, Hashable, Sendable, Identifiable {
    var id: String { "\(roleId):\(poolId)" }
    var poolId: Int
    var poolName: String
    var roleId: String
    var timestamp: Int
    var status: String
    var fetched: Int
    var added: Int
    var error: String?
}

struct SilverLocalScanResponse: Codable, Sendable {
    var ok: Bool
    var discoveredCount: Int
    var poolResults: [SilverLocalPoolScanResult]
    var pulls: [SilverPullRecord]
    var pullsAdded: Int
    var pullsTotal: Int
    var message: String?
}
