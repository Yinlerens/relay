import Foundation

/// Pure Swift Drive Disc scorer & history timeline builder mirroring `ZZZeroUID/official_score.py` & `utils.py`.
enum ZzzDiscScorer {

    static func mapOfficialRating(_ raw: String) -> String {
        let upper = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !upper.isEmpty else { return "" }
        switch upper {
        case "ER_SSS+", "ER_SSS_PLUS", "SSS+": return "SSS+"
        case "ER_SSS", "SSS": return "SSS"
        case "ER_SS+", "ER_SS_PLUS", "SS+": return "SS+"
        case "ER_SS", "SS": return "SS"
        case "ER_S+", "ER_S_PLUS", "ER_SP", "S+": return "S+"
        case "ER_S", "S": return "S"
        case "ER_A", "A": return "A"
        case "ER_B", "B": return "B"
        case "ER_C", "C": return "C"
        default:
            if upper.hasPrefix("ER_") {
                return String(upper.dropFirst(3))
                    .replacingOccurrences(of: "_PLUS", with: "+")
                    .replacingOccurrences(of: "PLUS", with: "+")
            }
            return upper
        }
    }

    static func fallbackEffectiveIds(profession: Int) -> Set<Int> {
        switch profession {
        case 1, 2: // 强攻 / 击破
            return [20103, 21103, 12102, 23203]
        case 3: // 异常
            return [31203, 12102, 23203]
        case 4: // 支援
            return [12102, 20103, 21103, 31203]
        case 5: // 防护
            return [13102, 12102, 11102, 20103, 21103]
        case 6: // 命破
            return [11102, 20103, 21103, 12102]
        default:
            return [20103, 21103, 12102, 23203]
        }
    }

    static func propertyDisplayName(for propertyId: Int) -> String {
        switch propertyId {
        case 20103: return "暴击率"
        case 21103: return "暴击伤害"
        case 12102, 12103: return "攻击力%"
        case 12101: return "攻击力"
        case 11102, 11103: return "生命值%"
        case 11101: return "生命值"
        case 13102, 13103: return "防御力%"
        case 13101: return "防御力"
        case 31201, 31202, 31203: return "异常精通"
        case 23203: return "穿透值"
        default: return String(propertyId)
        }
    }

    static func discGrade(validHits: Int) -> String {
        switch validHits {
        case 7...: return "S+"
        case 5...: return "S"
        case 4: return "A"
        case 2...3: return "B"
        default: return "C"
        }
    }

    static func overallGrade(totalValidHits: Int) -> String {
        switch totalValidHits {
        case 36...: return "SSS"
        case 32...: return "SS"
        case 28...: return "S"
        case 22...: return "A"
        case 15...: return "B"
        default: return "C"
        }
    }

    static func score(detail: ZzzAgentDetail, cachedEffectiveIds: Set<Int>? = nil) -> ZzzDiscLoadoutScore {
        let sortedDiscs = detail.discs.sorted {
            if $0.slot != $1.slot { return $0.slot < $1.slot }
            return $0.id < $1.id
        }

        // Determine effective substat IDs & source
        let effectiveIds: Set<Int>
        let source: ZzzScoreSource
        var effectiveNames: [String] = []

        if let plan = detail.equipPlanInfo, !plan.planEffectivePropertyList.isEmpty {
            effectiveIds = Set(plan.planEffectivePropertyList.map(\.id))
            source = .official
            for item in plan.planEffectivePropertyList {
                let label = item.fullName.isEmpty ? item.name : item.fullName
                if !label.isEmpty && !effectiveNames.contains(label) {
                    effectiveNames.append(label)
                }
            }
        } else {
            let realValidProps = sortedDiscs.flatMap(\.subProperties).filter(\.valid)
            if !realValidProps.isEmpty {
                effectiveIds = Set(realValidProps.map(\.propertyId))
                source = .official
                for p in realValidProps where !p.propertyName.isEmpty && !effectiveNames.contains(p.propertyName) {
                    effectiveNames.append(p.propertyName)
                }
            } else if let cachedEffectiveIds, !cachedEffectiveIds.isEmpty {
                effectiveIds = cachedEffectiveIds
                source = .cachedRule
                effectiveNames = cachedEffectiveIds.sorted().map { propertyDisplayName(for: $0) }
            } else {
                let fallback = fallbackEffectiveIds(profession: detail.profession)
                effectiveIds = fallback
                source = .fallback
                effectiveNames = fallback.sorted().map { propertyDisplayName(for: $0) }
            }
        }

        var scoredDiscs: [ZzzDiscScoreItem] = []
        var computedTotalHits = 0

        for disc in sortedDiscs {
            var discHits = 0
            var discUpgrades = 0
            var invalidUpgrades = 0
            var subItems: [ZzzScoredSubProperty] = []

            for sub in disc.subProperties {
                let isValid = sub.valid || effectiveIds.contains(sub.propertyId)
                if isValid {
                    discHits += max(1, sub.level)
                    discUpgrades += max(0, sub.add)
                } else {
                    invalidUpgrades += max(0, sub.add)
                }
                subItems.append(ZzzScoredSubProperty(property: sub, isValid: isValid))
            }

            computedTotalHits += discHits
            let isAllHit = discHits > 0
                && discUpgrades > 0
                && !disc.subProperties.isEmpty
                && invalidUpgrades == 0
                && (disc.invalidPropertyCnt == 0)
            scoredDiscs.append(
                ZzzDiscScoreItem(
                    disc: disc,
                    subProperties: subItems,
                    validHits: discHits,
                    validUpgrades: discUpgrades,
                    grade: discGrade(validHits: discHits),
                    allHit: discHits > 0 && (disc.allHit || isAllHit)
                )
            )
        }

        let officialHits = detail.equipPlanInfo?.validPropertyCnt ?? 0
        let totalValidHits = (source == .official && officialHits > 0) ? officialHits : computedTotalHits

        let officialRating = detail.equipPlanInfo.map { mapOfficialRating($0.equipRating) } ?? ""
        let resolvedGrade = !officialRating.isEmpty ? officialRating : overallGrade(totalValidHits: totalValidHits)

        let sets = computeActiveSets(from: sortedDiscs)

        return ZzzDiscLoadoutScore(
            totalValidHits: totalValidHits,
            grade: resolvedGrade,
            source: source,
            effectiveNames: effectiveNames,
            discs: scoredDiscs,
            sets: sets
        )
    }

    static func computeActiveSets(from discs: [ZzzDriveDisc]) -> [ZzzSetBonusSummary] {
        var counts: [Int: (suit: ZzzEquipSuit, count: Int)] = [:]
        for disc in discs {
            guard let suit = disc.suit, suit.suitId > 0 else { continue }
            if let existing = counts[suit.suitId] {
                counts[suit.suitId] = (existing.suit, existing.count + 1)
            } else {
                counts[suit.suitId] = (suit, 1)
            }
        }
        return counts.values
            .compactMap { entry -> ZzzSetBonusSummary? in
                let actualCount = max(entry.count, entry.suit.own)
                guard actualCount >= 2 else { return nil }
                return ZzzSetBonusSummary(
                    suitId: entry.suit.suitId,
                    name: entry.suit.name,
                    pieces: actualCount,
                    activeBonus: actualCount >= 4 ? 4 : 2,
                    desc1: entry.suit.desc1,
                    desc2: entry.suit.desc2
                )
            }
            .sorted {
                if $0.activeBonus != $1.activeBonus { return $0.activeBonus > $1.activeBonus }
                if $0.pieces != $1.pieces { return $0.pieces > $1.pieces }
                return $0.suitId < $1.suitId
            }
    }

    /// Safely indexes discs by slot, keeping the latest disc if malformed upstream data repeats a slot.
    static func indexDiscsBySlot(_ discs: [ZzzDriveDisc]) -> [Int: ZzzDriveDisc] {
        Dictionary(discs.map { ($0.slot, $0) }, uniquingKeysWith: { _, latest in latest })
    }

    // MARK: - Timeline Builder

    static func buildTimeline(
        entries: [ZzzAgentHistoryEntry],
        profession: Int,
        cachedEffectiveIds: Set<Int>?
    ) -> [ZzzComputedTimelineItem] {
        guard !entries.isEmpty else { return [] }

        var out: [ZzzComputedTimelineItem] = []
        out.reserveCapacity(entries.count)

        for idx in entries.indices {
            let cur = entries[idx]
            let prev = idx + 1 < entries.count ? entries[idx + 1] : nil
            let isBaseline = (idx == entries.count - 1)

            let evalDetail = cur.detail ?? ZzzAgentDetail(
                id: cur.agentId,
                level: cur.level,
                profession: profession,
                rank: cur.rank,
                properties: cur.properties,
                discs: cur.discs
            )
            let scored = score(detail: evalDetail, cachedEffectiveIds: cachedEffectiveIds)
            let resolvedHits = cur.validHits > 0 ? cur.validHits : scored.totalValidHits
            let resolvedGrade = !mapOfficialRating(cur.equipRating).isEmpty
                ? mapOfficialRating(cur.equipRating)
                : scored.grade

            var hitsDelta: Int? = nil
            var milestones: [String] = []
            var statDiffs: [ZzzTimelineStatDiff] = []

            if let prev {
                let prevEval = prev.detail ?? ZzzAgentDetail(
                    id: prev.agentId,
                    level: prev.level,
                    profession: profession,
                    rank: prev.rank,
                    properties: prev.properties,
                    discs: prev.discs
                )
                let prevHits = prev.validHits > 0
                    ? prev.validHits
                    : score(detail: prevEval, cachedEffectiveIds: cachedEffectiveIds).totalValidHits
                hitsDelta = resolvedHits - prevHits

                if cur.level > prev.level {
                    milestones.append("等级 Lv.\(prev.level) → Lv.\(cur.level)")
                }
                if cur.rank > prev.rank {
                    milestones.append("影画 \(prev.rank)影 → \(cur.rank)影")
                }
                if !cur.weaponName.isEmpty && cur.weaponName != prev.weaponName {
                    milestones.append("音擎更换 \(cur.weaponName)")
                } else if cur.weaponLevel > prev.weaponLevel || cur.weaponStar > prev.weaponStar {
                    milestones.append("音擎提升 Lv.\(cur.weaponLevel) \(cur.weaponStar)★")
                }

                let changedSlots = diffDiscSlots(current: cur.discs, previous: prev.discs)
                if !changedSlots.isEmpty {
                    let slotStr = changedSlots.map(String.init).joined(separator: "/")
                    milestones.append("调整 \(slotStr) 号位驱动盘")
                }

                statDiffs = computeStatDiffs(current: cur.properties, previous: prev.properties)
            } else {
                statDiffs = computeStatDiffs(current: cur.properties, previous: nil)
            }

            out.append(
                ZzzComputedTimelineItem(
                    id: cur.id,
                    recordedAt: cur.recordedAt,
                    recordedAtLabel: formatRecordedAt(cur.recordedAt),
                    level: cur.level,
                    rank: cur.rank,
                    weaponName: cur.weaponName,
                    weaponLevel: cur.weaponLevel,
                    weaponStar: cur.weaponStar,
                    discCount: cur.discs.count,
                    validHits: resolvedHits,
                    hitsDelta: hitsDelta,
                    grade: resolvedGrade,
                    isBaseline: isBaseline,
                    milestones: milestones,
                    stats: statDiffs
                )
            )
        }

        return out
    }

    static func diffDiscSlots(current: [ZzzDriveDisc], previous: [ZzzDriveDisc]) -> [Int] {
        let curGrouped = Dictionary(grouping: current, by: \.slot)
        let prevGrouped = Dictionary(grouping: previous, by: \.slot)
        let allSlots = Set(1...6).union(curGrouped.keys).union(prevGrouped.keys).sorted()
        var changed: [Int] = []
        for slot in allSlots {
            let curBucket = (curGrouped[slot] ?? []).sorted { $0.id < $1.id }
            let prevBucket = (prevGrouped[slot] ?? []).sorted { $0.id < $1.id }
            if curBucket != prevBucket {
                changed.append(slot)
            }
        }
        return changed
    }

    private static let trackedStatLabels = ["生命值", "攻击力", "防御力", "暴击率", "暴击伤害", "异常精通", "穿透率", "能量自动回复"]

    private static func computeStatDiffs(
        current: [ZzzPanelProperty],
        previous: [ZzzPanelProperty]?
    ) -> [ZzzTimelineStatDiff] {
        var diffs: [ZzzTimelineStatDiff] = []
        for prop in current {
            guard trackedStatLabels.contains(where: { prop.propertyName.contains($0) }) else { continue }
            guard !prop.final.isEmpty else { continue }

            var diffText: String? = nil
            var diffDir: String? = nil

            if let previous,
               let oldProp = previous.first(where: { $0.propertyName == prop.propertyName }),
               let curVal = parseNumeric(prop.final),
               let oldVal = parseNumeric(oldProp.final) {
                let delta = curVal - oldVal
                if abs(delta) >= 0.05 {
                    let isPct = prop.final.contains("%")
                    let isDecimalStat = prop.final.contains(".") || oldProp.final.contains(".") || abs(delta) < 1.0
                    let sign = delta > 0 ? "+" : ""
                    if isPct {
                        diffText = "\(sign)\(String(format: "%.1f", delta))%"
                    } else if isDecimalStat {
                        diffText = "\(sign)\(String(format: "%.2f", delta))"
                    } else {
                        diffText = "\(sign)\(Int(delta.rounded()))"
                    }
                    diffDir = delta > 0 ? "up" : "down"
                } else {
                    continue
                }
            } else if previous != nil {
                continue
            }

            diffs.append(
                ZzzTimelineStatDiff(
                    label: prop.propertyName,
                    valueText: prop.final,
                    diffText: diffText,
                    diffDir: diffDir
                )
            )
        }
        return Array(diffs.prefix(6))
    }

    private static func parseNumeric(_ raw: String) -> Double? {
        let stripped = raw
            .replacingOccurrences(of: "%", with: "")
            .replacingOccurrences(of: ",", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Double(stripped)
    }

    static func formatRecordedAt(_ raw: String) -> String {
        if let date = SharedDateFormatters.parseISO8601Date(raw) {
            return SharedDateFormatters.formatDate(
                date,
                format: "MM-dd HH:mm",
                timeZone: .current,
                localeIdentifier: "zh_CN"
            )
        }
        return raw
    }
}
