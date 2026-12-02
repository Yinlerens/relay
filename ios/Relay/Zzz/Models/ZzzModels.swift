import Foundation
import SwiftUI
import UIKit

// MARK: - Navigation

enum ZzzRoute: Hashable, Sendable {
    case agentDetail(Int)
}

// MARK: - Auth & Community Role

struct ZzzSecureSession: Codable, Hashable, Sendable {
    var cookie: String
    var deviceId: String
    var deviceFp: String
    var accountId: String
    var isOverseas: Bool
    var loginLabel: String
}

struct ZzzGameRole: Codable, Hashable, Sendable, Identifiable {
    var gameBiz: String
    var region: String
    var gameUid: String
    var nickname: String
    var level: Int
    var isChosen: Bool
    var regionName: String
    var isOfficial: Bool

    var id: String { gameUid }

    enum CodingKeys: String, CodingKey {
        case gameBiz = "game_biz"
        case region
        case gameUid = "game_uid"
        case nickname
        case level
        case isChosen = "is_chosen"
        case regionName = "region_name"
        case isOfficial = "is_official"
    }

    init(
        gameBiz: String = "nap_cn",
        region: String = "prod_gf_cn",
        gameUid: String,
        nickname: String = "",
        level: Int = 0,
        isChosen: Bool = false,
        regionName: String = "国服",
        isOfficial: Bool = true
    ) {
        self.gameBiz = gameBiz
        self.region = region
        self.gameUid = gameUid
        self.nickname = nickname
        self.level = level
        self.isChosen = isChosen
        self.regionName = regionName
        self.isOfficial = isOfficial
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        gameBiz = c.flexString(.gameBiz, default: "nap_cn")
        region = c.flexString(.region, default: "prod_gf_cn")
        gameUid = c.flexString(.gameUid)
        nickname = c.flexString(.nickname)
        level = c.flexInt(.level)
        isChosen = c.flexBool(.isChosen)
        regionName = c.flexString(.regionName)
        isOfficial = c.flexBool(.isOfficial, default: true)
    }
}

// MARK: - Roster & Snapshot

struct ZzzAvatarIconPaths: Codable, Hashable, Sendable {
    var groupIconPath: String
    var hollowIconPath: String

    enum CodingKeys: String, CodingKey {
        case groupIconPath = "group_icon_path"
        case hollowIconPath = "hollow_icon_path"
    }

    init(groupIconPath: String = "", hollowIconPath: String = "") {
        self.groupIconPath = groupIconPath
        self.hollowIconPath = hollowIconPath
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        groupIconPath = c.flexString(.groupIconPath)
        hollowIconPath = c.flexString(.hollowIconPath)
    }
}

struct ZzzAgentBasic: Codable, Hashable, Sendable, Identifiable {
    var id: Int
    var level: Int
    var name: String
    var fullName: String
    var elementType: Int
    var subElementType: Int
    var campName: String
    var profession: Int
    var rarity: String
    var rank: Int
    var roleSquareUrl: String
    var groupIconPath: String
    var hollowIconPath: String
    var iconPaths: ZzzAvatarIconPaths?
    var isChosen: Bool

    var avatarUrl: String {
        if !roleSquareUrl.isEmpty { return roleSquareUrl }
        if let g = iconPaths?.groupIconPath, !g.isEmpty { return g }
        if !groupIconPath.isEmpty { return groupIconPath }
        if let h = iconPaths?.hollowIconPath, !h.isEmpty { return h }
        return hollowIconPath
    }

    enum CodingKeys: String, CodingKey {
        case id, level
        case name = "name_mi18n"
        case fullName = "full_name_mi18n"
        case elementType = "element_type"
        case subElementType = "sub_element_type"
        case campName = "camp_name_mi18n"
        case profession = "avatar_profession"
        case rarity, rank
        case roleSquareUrl = "role_square_url"
        case groupIconPath = "group_icon_path"
        case hollowIconPath = "hollow_icon_path"
        case iconPaths = "icon_paths"
        case isChosen = "is_chosen"
    }

    init(
        id: Int,
        level: Int = 1,
        name: String = "",
        fullName: String = "",
        elementType: Int = 200,
        subElementType: Int = 0,
        campName: String = "",
        profession: Int = 1,
        rarity: String = "S",
        rank: Int = 0,
        roleSquareUrl: String = "",
        groupIconPath: String = "",
        hollowIconPath: String = "",
        iconPaths: ZzzAvatarIconPaths? = nil,
        isChosen: Bool = false
    ) {
        self.id = id
        self.level = level
        self.name = name
        self.fullName = fullName
        self.elementType = elementType
        self.subElementType = subElementType
        self.campName = campName
        self.profession = profession
        self.rarity = rarity
        self.rank = rank
        self.roleSquareUrl = roleSquareUrl
        self.groupIconPath = groupIconPath
        self.hollowIconPath = hollowIconPath
        self.iconPaths = iconPaths
        self.isChosen = isChosen
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.flexInt(.id)
        level = c.flexInt(.level, default: 1)
        name = c.flexString(.name)
        fullName = c.flexString(.fullName, default: name)
        elementType = c.flexInt(.elementType, default: 200)
        subElementType = c.flexInt(.subElementType)
        campName = c.flexString(.campName)
        profession = c.flexInt(.profession, default: 1)
        rarity = c.flexString(.rarity, default: "A")
        rank = c.flexInt(.rank)
        roleSquareUrl = c.flexString(.roleSquareUrl)
        groupIconPath = c.flexString(.groupIconPath)
        hollowIconPath = c.flexString(.hollowIconPath)
        iconPaths = try? c.decodeIfPresent(ZzzAvatarIconPaths.self, forKey: .iconPaths)
        isChosen = c.flexBool(.isChosen)
    }
}

struct ZzzCommunitySnapshot: Codable, Equatable, Sendable {
    var loggedIn: Bool
    var roles: [ZzzGameRole]
    var selectedRoleId: String?
    var agents: [ZzzAgentBasic]
    var syncedAt: String?

    static let signedOut = ZzzCommunitySnapshot(
        loggedIn: false,
        roles: [],
        selectedRoleId: nil,
        agents: [],
        syncedAt: nil
    )
}

// MARK: - Agent Detail, Weapon & Drive Discs

struct ZzzPanelProperty: Codable, Hashable, Sendable {
    var propertyName: String
    var propertyId: Int
    var base: String
    var add: String
    var final: String

    enum CodingKeys: String, CodingKey {
        case propertyName = "property_name"
        case propertyId = "property_id"
        case base, add, final
    }

    private enum AltKeys: String, CodingKey {
        case propertyName
        case propertyId
    }

    init(
        propertyName: String,
        propertyId: Int = 0,
        base: String = "",
        add: String = "",
        final: String
    ) {
        self.propertyName = propertyName
        self.propertyId = propertyId
        self.base = base
        self.add = add
        self.final = final
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let alt = try decoder.container(keyedBy: AltKeys.self)
        let rawName = c.flexString(.propertyName)
        propertyName = rawName.isEmpty ? alt.flexString(.propertyName) : rawName
        let rawPid = c.flexInt(.propertyId)
        propertyId = rawPid != 0 ? rawPid : alt.flexInt(.propertyId)
        base = c.flexString(.base)
        add = c.flexString(.add)
        final = c.flexString(.final)
    }
}

struct ZzzEquipProperty: Codable, Hashable, Sendable {
    var propertyName: String
    var propertyId: Int
    var base: String
    var level: Int
    var valid: Bool
    var systemId: Int
    var add: Int

    enum CodingKeys: String, CodingKey {
        case propertyName = "property_name"
        case propertyId = "property_id"
        case base, level, valid
        case systemId = "system_id"
        case add
    }

    init(
        propertyName: String,
        propertyId: Int = 0,
        base: String,
        level: Int = 1,
        valid: Bool = false,
        systemId: Int = 0,
        add: Int? = nil
    ) {
        self.propertyName = propertyName
        self.propertyId = propertyId
        self.base = base
        let resolvedAdd = add ?? max(0, level - 1)
        self.level = level > 0 ? level : (1 + max(0, resolvedAdd))
        self.valid = valid
        self.systemId = systemId
        self.add = add ?? max(0, self.level - 1)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        propertyName = c.flexString(.propertyName)
        propertyId = c.flexInt(.propertyId)
        base = c.flexString(.base)
        valid = c.flexBool(.valid)
        systemId = c.flexInt(.systemId)

        let rawLevel = try? c.decodeIfPresent(Int.self, forKey: .level)
        let rawAdd = try? c.decodeIfPresent(Int.self, forKey: .add)
        if let rawLevel, rawLevel > 0 {
            level = rawLevel
            add = rawAdd ?? max(0, rawLevel - 1)
        } else if let rawAdd {
            add = max(0, rawAdd)
            level = 1 + max(0, rawAdd)
        } else {
            level = 1
            add = 0
        }
    }
}

struct ZzzEquipSuit: Codable, Hashable, Sendable {
    var suitId: Int
    var name: String
    var own: Int
    var desc1: String
    var desc2: String

    enum CodingKeys: String, CodingKey {
        case suitId = "suit_id"
        case name, own, desc1, desc2
    }

    init(suitId: Int = 0, name: String = "", own: Int = 0, desc1: String = "", desc2: String = "") {
        self.suitId = suitId
        self.name = name
        self.own = own
        self.desc1 = desc1
        self.desc2 = desc2
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        suitId = c.flexInt(.suitId)
        name = c.flexString(.name)
        own = c.flexInt(.own)
        desc1 = c.flexString(.desc1)
        desc2 = c.flexString(.desc2)
    }
}

struct ZzzDriveDisc: Codable, Hashable, Sendable, Identifiable {
    var id: Int
    var level: Int
    var name: String
    var icon: String
    var rarity: String
    var subProperties: [ZzzEquipProperty]
    var mainProperties: [ZzzEquipProperty]
    var suit: ZzzEquipSuit?
    var slot: Int
    var invalidPropertyCnt: Int
    var allHit: Bool

    enum CodingKeys: String, CodingKey {
        case id, level, name, icon, rarity
        case subProperties = "properties"
        case mainProperties = "main_properties"
        case suit = "equip_suit"
        case slot = "equipment_type"
        case invalidPropertyCnt = "invalid_property_cnt"
        case allHit = "all_hit"
    }

    init(
        id: Int,
        level: Int = 15,
        name: String = "",
        icon: String = "",
        rarity: String = "S",
        subProperties: [ZzzEquipProperty] = [],
        mainProperties: [ZzzEquipProperty] = [],
        suit: ZzzEquipSuit? = nil,
        slot: Int = 1,
        invalidPropertyCnt: Int = 0,
        allHit: Bool = false
    ) {
        self.id = id
        self.level = level
        self.name = name
        self.icon = icon
        self.rarity = rarity
        self.subProperties = subProperties
        self.mainProperties = mainProperties
        self.suit = suit
        self.slot = slot
        self.invalidPropertyCnt = invalidPropertyCnt
        self.allHit = allHit
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.flexInt(.id)
        level = c.flexInt(.level)
        name = c.flexString(.name)
        icon = c.flexString(.icon)
        rarity = c.flexString(.rarity, default: "S")
        subProperties = c.flexArray(ZzzEquipProperty.self, .subProperties)
        mainProperties = c.flexArray(ZzzEquipProperty.self, .mainProperties)
        suit = try? c.decodeIfPresent(ZzzEquipSuit.self, forKey: .suit)
        slot = c.flexInt(.slot, default: 1)
        invalidPropertyCnt = c.flexInt(.invalidPropertyCnt)
        allHit = c.flexBool(.allHit)
    }
}

struct ZzzWeapon: Codable, Hashable, Sendable {
    var id: Int
    var level: Int
    var name: String
    var star: Int
    var icon: String
    var rarity: String
    var subProperties: [ZzzEquipProperty]
    var mainProperties: [ZzzEquipProperty]
    var talentTitle: String
    var talentContent: String
    var profession: Int

    enum CodingKeys: String, CodingKey {
        case id, level, name, star, icon, rarity
        case subProperties = "properties"
        case mainProperties = "main_properties"
        case talentTitle = "talent_title"
        case talentContent = "talent_content"
        case profession
    }

    init(
        id: Int,
        level: Int = 1,
        name: String = "",
        star: Int = 1,
        icon: String = "",
        rarity: String = "S",
        subProperties: [ZzzEquipProperty] = [],
        mainProperties: [ZzzEquipProperty] = [],
        talentTitle: String = "",
        talentContent: String = "",
        profession: Int = 1
    ) {
        self.id = id
        self.level = level
        self.name = name
        self.star = star
        self.icon = icon
        self.rarity = rarity
        self.subProperties = subProperties
        self.mainProperties = mainProperties
        self.talentTitle = talentTitle
        self.talentContent = talentContent
        self.profession = profession
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.flexInt(.id)
        level = c.flexInt(.level)
        name = c.flexString(.name)
        star = c.flexInt(.star, default: 1)
        icon = c.flexString(.icon)
        rarity = c.flexString(.rarity, default: "S")
        subProperties = c.flexArray(ZzzEquipProperty.self, .subProperties)
        mainProperties = c.flexArray(ZzzEquipProperty.self, .mainProperties)
        talentTitle = c.flexString(.talentTitle)
        talentContent = c.flexString(.talentContent)
        profession = c.flexInt(.profession)
    }
}

struct ZzzSkillItem: Codable, Hashable, Sendable {
    var title: String
    var text: String

    enum CodingKeys: String, CodingKey { case title, text }

    init(title: String = "", text: String = "") {
        self.title = title
        self.text = text
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = c.flexString(.title)
        text = c.flexString(.text)
    }
}

struct ZzzSkill: Codable, Hashable, Sendable {
    var level: Int
    var skillType: Int
    var items: [ZzzSkillItem]
    var awakenState: String

    enum CodingKeys: String, CodingKey {
        case level
        case skillType = "skill_type"
        case items
        case awakenState = "awaken_state"
    }

    init(level: Int = 1, skillType: Int = 0, items: [ZzzSkillItem] = [], awakenState: String = "") {
        self.level = level
        self.skillType = skillType
        self.items = items
        self.awakenState = awakenState
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        level = c.flexInt(.level)
        skillType = c.flexInt(.skillType)
        items = c.flexArray(ZzzSkillItem.self, .items)
        awakenState = c.flexString(.awakenState)
    }
}

struct ZzzMindscape: Codable, Hashable, Sendable, Identifiable {
    var id: Int
    var name: String
    var desc: String
    var pos: Int
    var isUnlocked: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, desc, pos
        case isUnlocked = "is_unlocked"
    }

    init(id: Int = 0, name: String = "", desc: String = "", pos: Int = 1, isUnlocked: Bool = false) {
        self.id = id
        self.name = name
        self.desc = desc
        self.pos = pos
        self.isUnlocked = isUnlocked
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.flexInt(.id)
        name = c.flexString(.name)
        desc = c.flexString(.desc)
        pos = c.flexInt(.pos)
        isUnlocked = c.flexBool(.isUnlocked)
    }
}

struct ZzzPlanProperty: Codable, Hashable, Sendable {
    var id: Int
    var name: String
    var fullName: String
    var systemId: Int
    var isSelect: Bool

    enum CodingKeys: String, CodingKey {
        case id, name
        case fullName = "full_name"
        case systemId = "system_id"
        case isSelect = "is_select"
    }

    init(id: Int, name: String = "", fullName: String = "", systemId: Int = 0, isSelect: Bool = false) {
        self.id = id
        self.name = name
        self.fullName = fullName.isEmpty ? name : fullName
        self.systemId = systemId
        self.isSelect = isSelect
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.flexInt(.id)
        name = c.flexString(.name)
        let full = c.flexString(.fullName)
        fullName = full.isEmpty ? name : full
        systemId = c.flexInt(.systemId)
        isSelect = c.flexBool(.isSelect)
    }
}

struct ZzzEquipPlanInfo: Codable, Hashable, Sendable {
    var type: Int
    var validPropertyCnt: Int
    var equipRating: String
    var equipRatingScore: Double
    var planEffectivePropertyList: [ZzzPlanProperty]

    enum CodingKeys: String, CodingKey {
        case type
        case validPropertyCnt = "valid_property_cnt"
        case equipRating = "equip_rating"
        case equipRatingScore = "equip_rating_score"
        case planEffectivePropertyList = "plan_effective_property_list"
    }

    init(
        type: Int = 1,
        validPropertyCnt: Int = 0,
        equipRating: String = "",
        equipRatingScore: Double = 0,
        planEffectivePropertyList: [ZzzPlanProperty] = []
    ) {
        self.type = type
        self.validPropertyCnt = validPropertyCnt
        self.equipRating = equipRating
        self.equipRatingScore = equipRatingScore
        self.planEffectivePropertyList = planEffectivePropertyList
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = c.flexInt(.type, default: 1)
        validPropertyCnt = c.flexInt(.validPropertyCnt)
        equipRating = c.flexString(.equipRating)
        equipRatingScore = c.flexDouble(.equipRatingScore)
        planEffectivePropertyList = c.flexArray(ZzzPlanProperty.self, .planEffectivePropertyList)
    }
}

struct ZzzAgentDetail: Codable, Hashable, Sendable {
    var id: Int
    var level: Int
    var name: String
    var fullName: String
    var elementType: Int
    var subElementType: Int
    var campName: String
    var profession: Int
    var rarity: String
    var rank: Int
    var roleVerticalPaintingUrl: String
    var roleSquareUrl: String
    var groupIconPath: String
    var hollowIconPath: String
    var verticalPaintingColor: String
    var properties: [ZzzPanelProperty]
    var weapon: ZzzWeapon?
    var discs: [ZzzDriveDisc]
    var skills: [ZzzSkill]
    var ranks: [ZzzMindscape]
    var equipPlanInfo: ZzzEquipPlanInfo?

    enum CodingKeys: String, CodingKey {
        case id, level
        case name = "name_mi18n"
        case fullName = "full_name_mi18n"
        case elementType = "element_type"
        case subElementType = "sub_element_type"
        case campName = "camp_name_mi18n"
        case profession = "avatar_profession"
        case rarity, rank
        case roleVerticalPaintingUrl = "role_vertical_painting_url"
        case roleSquareUrl = "role_square_url"
        case groupIconPath = "group_icon_path"
        case hollowIconPath = "hollow_icon_path"
        case verticalPaintingColor = "vertical_painting_color"
        case properties
        case weapon
        case discs = "equip"
        case skills
        case ranks
        case equipPlanInfo = "equip_plan_info"
    }

    var portraitUrl: String {
        if !roleVerticalPaintingUrl.isEmpty { return roleVerticalPaintingUrl }
        if !roleSquareUrl.isEmpty { return roleSquareUrl }
        if !groupIconPath.isEmpty { return groupIconPath }
        return hollowIconPath
    }

    var avatarUrl: String {
        if !roleSquareUrl.isEmpty { return roleSquareUrl }
        if !groupIconPath.isEmpty { return groupIconPath }
        return hollowIconPath
    }

    init(
        id: Int,
        level: Int = 60,
        name: String = "",
        fullName: String = "",
        elementType: Int = 200,
        subElementType: Int = 0,
        campName: String = "",
        profession: Int = 1,
        rarity: String = "S",
        rank: Int = 0,
        roleVerticalPaintingUrl: String = "",
        roleSquareUrl: String = "",
        groupIconPath: String = "",
        hollowIconPath: String = "",
        verticalPaintingColor: String = "",
        properties: [ZzzPanelProperty] = [],
        weapon: ZzzWeapon? = nil,
        discs: [ZzzDriveDisc] = [],
        skills: [ZzzSkill] = [],
        ranks: [ZzzMindscape] = [],
        equipPlanInfo: ZzzEquipPlanInfo? = nil
    ) {
        self.id = id
        self.level = level
        self.name = name
        self.fullName = fullName
        self.elementType = elementType
        self.subElementType = subElementType
        self.campName = campName
        self.profession = profession
        self.rarity = rarity
        self.rank = rank
        self.roleVerticalPaintingUrl = roleVerticalPaintingUrl
        self.roleSquareUrl = roleSquareUrl
        self.groupIconPath = groupIconPath
        self.hollowIconPath = hollowIconPath
        self.verticalPaintingColor = verticalPaintingColor
        self.properties = properties
        self.weapon = weapon
        self.discs = discs
        self.skills = skills
        self.ranks = ranks
        self.equipPlanInfo = equipPlanInfo
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.flexInt(.id)
        level = c.flexInt(.level, default: 1)
        name = c.flexString(.name)
        fullName = c.flexString(.fullName, default: name)
        elementType = c.flexInt(.elementType, default: 200)
        subElementType = c.flexInt(.subElementType)
        campName = c.flexString(.campName)
        profession = c.flexInt(.profession, default: 1)
        rarity = c.flexString(.rarity, default: "S")
        rank = c.flexInt(.rank)
        roleVerticalPaintingUrl = c.flexString(.roleVerticalPaintingUrl)
        roleSquareUrl = c.flexString(.roleSquareUrl)
        groupIconPath = c.flexString(.groupIconPath)
        hollowIconPath = c.flexString(.hollowIconPath)
        verticalPaintingColor = c.flexString(.verticalPaintingColor)
        properties = c.flexArray(ZzzPanelProperty.self, .properties)
        weapon = try? c.decodeIfPresent(ZzzWeapon.self, forKey: .weapon)
        discs = c.flexArray(ZzzDriveDisc.self, .discs)
        skills = c.flexArray(ZzzSkill.self, .skills)
        ranks = c.flexArray(ZzzMindscape.self, .ranks)
        equipPlanInfo = try? c.decodeIfPresent(ZzzEquipPlanInfo.self, forKey: .equipPlanInfo)
    }
}

// MARK: - Scoring & History

enum ZzzScoreSource: String, Codable, Equatable, Hashable, Sendable {
    case official
    case cachedRule
    case fallback
}

struct ZzzScoredSubProperty: Hashable, Sendable {
    var property: ZzzEquipProperty
    var isValid: Bool
}

struct ZzzDiscScoreItem: Hashable, Sendable, Identifiable {
    var disc: ZzzDriveDisc
    var subProperties: [ZzzScoredSubProperty]
    var validHits: Int
    var validUpgrades: Int
    var grade: String
    var allHit: Bool

    var id: Int { disc.slot * 100000 + disc.id }
}

struct ZzzSetBonusSummary: Hashable, Sendable, Identifiable {
    var suitId: Int
    var name: String
    var pieces: Int
    var activeBonus: Int // 4 or 2
    var desc1: String
    var desc2: String

    var id: Int { suitId }
}

struct ZzzDiscLoadoutScore: Hashable, Sendable {
    var totalValidHits: Int
    var grade: String
    var source: ZzzScoreSource
    var effectiveNames: [String]
    var discs: [ZzzDiscScoreItem]
    var sets: [ZzzSetBonusSummary]
}

struct ZzzAgentHistoryEntry: Codable, Equatable, Sendable, Identifiable {
    var id: Int
    var gameRoleId: String
    var agentId: Int
    var fingerprint: String
    var recordedAt: String
    var level: Int
    var rank: Int
    var weaponName: String
    var weaponLevel: Int
    var weaponStar: Int
    var validHits: Int
    var equipRating: String
    var properties: [ZzzPanelProperty]
    var discs: [ZzzDriveDisc]
    var detail: ZzzAgentDetail?
}

struct ZzzTimelineStatDiff: Hashable, Sendable, Identifiable {
    var label: String
    var valueText: String
    var diffText: String?
    var diffDir: String? // "up" | "down"

    var id: String { label }
}

struct ZzzComputedTimelineItem: Hashable, Sendable, Identifiable {
    var id: Int
    var recordedAt: String
    var recordedAtLabel: String
    var level: Int
    var rank: Int
    var weaponName: String
    var weaponLevel: Int
    var weaponStar: Int
    var discCount: Int
    var validHits: Int
    var hitsDelta: Int?
    var grade: String
    var isBaseline: Bool
    var milestones: [String]
    var stats: [ZzzTimelineStatDiff]
}

// MARK: - Relay Sync DTOs

struct ZzzSyncStats: Codable, Sendable {
    var historyCount: Int
}

struct ZzzSyncPayload: Codable, Sendable {
    var histories: [ZzzAgentHistoryEntry]
    var stats: ZzzSyncStats
}

struct ZzzSyncPushRequest: Codable, Sendable {
    var histories: [ZzzAgentHistoryEntry]
}

struct ZzzSyncPushResponse: Codable, Sendable {
    var ok: Bool
    var historiesAdded: Int
    var historiesTotal: Int
}

// MARK: - ZZZ Styling & Domain Mappings

enum ZzzStyle {
    /// Adaptive neon volt accent (crisp olive-lime in light mode, electric ZZZ neon volt in dark mode).
    static let accent = Color.adaptive(light: 0x628200, dark: 0xC8F000)
    static let accentInk = Color.adaptive(light: 0xFFFFFF, dark: 0x101307)

    static func elementName(elementType: Int, subElementType: Int = 0) -> String {
        if elementType == 202 && subElementType == 1 { return "烈霜" }
        if elementType == 205 && subElementType == 2 { return "玄墨" }
        switch elementType {
        case 200: return "物理"
        case 201: return "火"
        case 202: return "冰"
        case 203: return "电"
        case 204: return "风"
        case 205: return "以太"
        case 300: return "玄墨"
        default: return "未知"
        }
    }

    static func elementColor(elementType: Int, subElementType: Int = 0) -> Color {
        if elementType == 202 && subElementType == 1 {
            return Color.adaptive(light: 0x1680B8, dark: 0x5CC8FF)
        }
        if elementType == 205 && subElementType == 2 || elementType == 300 {
            return Color.adaptive(light: 0x7A4800, dark: 0xD8A24A)
        }
        switch elementType {
        case 200: return Color.adaptive(light: 0xA87616, dark: 0xF0BA4B)
        case 201: return Color.adaptive(light: 0xC94132, dark: 0xFF6B57)
        case 202: return Color.adaptive(light: 0x1E87B8, dark: 0x61D2FF)
        case 203: return Color.adaptive(light: 0x2970CC, dark: 0x5CA9FF)
        case 204: return Color.adaptive(light: 0x1E8F64, dark: 0x57DCA7)
        case 205: return Color.adaptive(light: 0xA82678, dark: 0xF25CB8)
        default: return accent
        }
    }

    static func professionName(_ profession: Int) -> String {
        switch profession {
        case 1: return "强攻"
        case 2: return "击破"
        case 3: return "异常"
        case 4: return "支援"
        case 5: return "防护"
        case 6: return "命破"
        default: return "代理人"
        }
    }

    static func rarityColor(_ rarity: String) -> Color {
        switch rarity.uppercased() {
        case "S": return Color.adaptive(light: 0xB87308, dark: 0xF7B838)
        case "A": return Color.adaptive(light: 0x7A47B8, dark: 0xBA82FF)
        case "B": return Color.adaptive(light: 0x2B7BBF, dark: 0x5FB2FF)
        default: return Palette.textSecondary
        }
    }

    static func gradeColor(_ grade: String) -> Color {
        let g = grade.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        switch g {
        case "SSS", "SSS+", "ACE", "MAX":
            return Color.adaptive(light: 0xB81D38, dark: 0xFF5270)
        case "SS+", "SS", "S+":
            return Color.adaptive(light: 0xD1364B, dark: 0xFF7082)
        case "S":
            return Color.adaptive(light: 0xBA7206, dark: 0xF7B838)
        case "A":
            return Color.adaptive(light: 0x7A47B8, dark: 0xBA82FF)
        case "B":
            return Color.adaptive(light: 0x227BB5, dark: 0x5EC0FF)
        default:
            if g.hasPrefix("S") {
                return Color.adaptive(light: 0xD1364B, dark: 0xFF7082)
            }
            return Palette.textSecondary
        }
    }

    static func skillTitle(skillType: Int) -> String {
        switch skillType {
        case 0: return "普攻"
        case 2: return "闪避"
        case 6: return "支援技"
        case 1: return "特殊技"
        case 3: return "连携技"
        case 5: return "核心技"
        default: return "技能"
        }
    }

    static let skillDisplayOrder: [Int] = [0, 2, 6, 1, 3, 5]

    static func formatSkillLevel(_ skill: ZzzSkill) -> String {
        if skill.skillType == 5 {
            let letters = ["0", "A", "B", "C", "D", "E", "F"]
            let idx = min(max(0, skill.level - 1), letters.count - 1)
            return idx == 0 ? "0" : letters[idx]
        }
        return "Lv.\(skill.level)"
    }

    private static let iconMapLabels: [(String, String)] = [
        ("<IconMap:Icon_Normal>", "[普攻]"),
        ("<IconMap:Icon_SpecialReady>", "[强化特殊技]"),
        ("<IconMap:Icon_Special>", "[特殊技]"),
        ("<IconMap:Icon_Evade>", "[闪避]"),
        ("<IconMap:Icon_UltimateReady>", "[终结技]"),
        ("<IconMap:Icon_Ultimate>", "[终结技]"),
        ("<IconMap:Icon_SwitchNext>", "[切换角色]"),
        ("<IconMap:Icon_SwitchPrev>", "[切换角色]"),
        ("<IconMap:Icon_Switch>", "[切换角色]"),
        ("<IconMap:Icon_Assist>", "[支援技]"),
        ("<IconMap:Icon_Support>", "[支援技]"),
        ("<IconMap:Icon_Core>", "[核心技]"),
        ("<IconMap:Icon_JoyStick>", "[方向键]"),
        ("<IconMap:Icon_Move>", "[方向键]"),
        ("<IconMap:Icon_Space>", "[冲刺]"),
    ]

    static func stripGameTags(_ raw: String) -> String {
        var out = raw
            .replacingOccurrences(of: #"\r\n"#, with: "\n")
            .replacingOccurrences(of: #"\n"#, with: "\n")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])

        for (token, label) in iconMapLabels {
            out = out.replacingOccurrences(of: token, with: label, options: .caseInsensitive)
        }

        out = out
            .replacingOccurrences(of: #"<IconMap:[^>]+>"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"<\/?[A-Za-z][^>]*>"#, with: "", options: .regularExpression)

        let lines = out
            .components(separatedBy: "\n")
            .map { line in
                line
                    .replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
            }
        out = lines.joined(separator: "\n")
        out = out.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
