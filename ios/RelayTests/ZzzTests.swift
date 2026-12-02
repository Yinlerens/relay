import XCTest
@testable import Relay

final class ZzzTests: XCTestCase {

    // MARK: - DS2 Signing, Cookie Sanitization & Region Detection

    func testDS2SigningSanitizeAndRegion() {
        let ds = ZzzMiyousheAPI.computeDS2(
            query: "id_list[]=1091&need_wiki=false&role_id=12345678&server=prod_gf_cn",
            body: "",
            timestamp: 1700000000,
            randomInt: 123456
        )
        let expectedHash = ZzzMiyousheAPI.md5Hex(
            "salt=\(ZzzMiyousheAPI.ds2Salt)&t=1700000000&r=123456&b=&q=id_list[]=1091&need_wiki=false&role_id=12345678&server=prod_gf_cn"
        )
        XCTAssertEqual(ds, "1700000000,123456,\(expectedHash)")

        let rawCookie = "Cookie: ltoken_v2=abc; account_id_v2=9988;\nltoken_v2=dup; cookie_token_v2=xyz "
        let cleaned = ZzzMiyousheAPI.sanitizeCookie(rawCookie)
        XCTAssertEqual(cleaned, "ltoken_v2=abc; account_id_v2=9988; cookie_token_v2=xyz")
        XCTAssertEqual(ZzzMiyousheAPI.extractAccountId(from: cleaned), "9988")

        XCTAssertEqual(ZzzMiyousheAPI.detectRegion(uid: "12345678"), "prod_gf_cn")
        XCTAssertEqual(ZzzMiyousheAPI.detectRegion(uid: "1000123456"), "prod_gf_us")
        XCTAssertEqual(ZzzMiyousheAPI.detectRegion(uid: "1300123456"), "prod_gf_jp")
        XCTAssertEqual(ZzzMiyousheAPI.detectRegion(uid: "1500123456"), "prod_gf_eu")
        XCTAssertEqual(ZzzMiyousheAPI.detectRegion(uid: "1700123456"), "prod_gf_sg")
    }

    // MARK: - Miyoushe JSON Decoding

    func testDecodeAvatarBasicAndInfo() throws {
        let basicJSON = """
        [
          {
            "id": 1091,
            "level": 60,
            "name_mi18n": "星见雅",
            "full_name_mi18n": "星见雅",
            "element_type": 202,
            "sub_element_type": 1,
            "camp_name_mi18n": "对空洞特别行动部第六课",
            "avatar_profession": 3,
            "rarity": "S",
            "icon_paths": {
              "group_icon_path": "https://example.com/group.png",
              "hollow_icon_path": "https://example.com/hollow.png"
            },
            "rank": 2,
            "is_chosen": false
          }
        ]
        """
        let basics = try JSONDecoder().decode([ZzzAgentBasic].self, from: Data(basicJSON.utf8))
        XCTAssertEqual(basics.count, 1)
        XCTAssertEqual(basics[0].name, "星见雅")
        XCTAssertEqual(basics[0].avatarUrl, "https://example.com/group.png")
        XCTAssertEqual(ZzzStyle.elementName(elementType: basics[0].elementType, subElementType: basics[0].subElementType), "烈霜")
        XCTAssertEqual(ZzzStyle.professionName(basics[0].profession), "异常")

        let detailJSON = """
        {
          "id": 1091,
          "level": 60,
          "name_mi18n": "星见雅",
          "full_name_mi18n": "星见雅",
          "element_type": 202,
          "sub_element_type": 1,
          "camp_name_mi18n": "对空洞特别行动部第六课",
          "avatar_profession": 3,
          "rarity": "S",
          "rank": 2,
          "properties": [
            { "property_name": "攻击力", "property_id": 12101, "base": "1550", "add": "1410", "final": "2960" },
            { "property_name": "暴击率", "property_id": 20103, "base": "5%", "add": "75.0%", "final": "80.0%" }
          ],
          "weapon": {
            "id": 14109,
            "level": 60,
            "name": "霰落星殿",
            "star": 1,
            "icon": "",
            "rarity": "S",
            "main_properties": [
              { "property_name": "基础攻击力", "property_id": 12101, "base": "743", "level": 1, "valid": false, "system_id": 121, "add": 0 }
            ],
            "properties": [
              { "property_name": "暴击率", "property_id": 20103, "base": "24%", "level": 1, "valid": false, "system_id": 201, "add": 0 }
            ],
            "talent_title": "冰霜之锋",
            "talent_content": "<color=#FFFFFF>暴击伤害提升</color>50%",
            "profession": 3
          },
          "equip": [
            {
              "id": 1001,
              "level": 15,
              "name": "折枝剑歌 [1]",
              "rarity": "S",
              "equipment_type": 1,
              "equip_suit": { "suit_id": 32700, "name": "折枝剑歌", "own": 4, "desc1": "暴伤+16%", "desc2": "冻结强化" },
              "main_properties": [{ "property_name": "生命值", "property_id": 11101, "base": "2200" }],
              "properties": [
                { "property_name": "暴击率", "property_id": 20103, "base": "7.2%", "level": 3, "valid": true, "system_id": 201, "add": 2 },
                { "property_name": "暴击伤害", "property_id": 21103, "base": "14.4%", "level": 3, "valid": true, "system_id": 211, "add": 2 }
              ]
            }
          ],
          "skills": [
            { "level": 12, "skill_type": 0, "items": [{ "title": "普攻", "text": "<b>斩击</b>" }], "awaken_state": "" },
            { "level": 7, "skill_type": 5, "items": [], "awaken_state": "" }
          ],
          "ranks": [
            { "id": 1, "name": "披霜", "desc": "无视防御", "pos": 1, "is_unlocked": true }
          ],
          "equip_plan_info": {
            "type": 1,
            "valid_property_cnt": 32,
            "equip_rating": "ER_S",
            "equip_rating_score": 0,
            "plan_effective_property_list": [
              { "id": 20103, "name": "暴击率", "full_name": "暴击率", "system_id": 201, "is_select": true },
              { "id": 21103, "name": "暴击伤害", "full_name": "暴击伤害", "system_id": 211, "is_select": true }
            ]
          }
        }
        """
        let detail = try JSONDecoder().decode(ZzzAgentDetail.self, from: Data(detailJSON.utf8))
        XCTAssertEqual(detail.id, 1091)
        XCTAssertEqual(detail.discs.count, 1)
        XCTAssertEqual(detail.discs[0].subProperties[0].level, 3)
        XCTAssertEqual(detail.discs[0].subProperties[0].add, 2)
        XCTAssertEqual(ZzzStyle.stripGameTags(detail.weapon?.talentContent ?? ""), "暴击伤害提升50%")
        XCTAssertEqual(ZzzStyle.formatSkillLevel(detail.skills[1]), "F")
    }

    func testStripGameTagsHandlesNewlinesIconMapAndMarkup() {
        let raw = "长按 <IconMap:Icon_Normal> 发动：\\n快速攻击；\\n点按 <IconMap:Icon_SpecialReady> 或 <IconMap:Icon_Evade> 接招 <IconMap:Icon_Custom>，当生命值 < 50% 时触发<color=#FF0000><b>暴击</b></color>。"
        let expected = "长按 [普攻] 发动：\n快速攻击；\n点按 [强化特殊技] 或 [闪避] 接招 ，当生命值 < 50% 时触发暴击。"
        XCTAssertEqual(ZzzStyle.stripGameTags(raw), expected)
    }

    // MARK: - Disc Scorer (Official & Fallback)

    func testDiscScorerOfficialAndFallback() {
        let suitA = ZzzEquipSuit(suitId: 32700, name: "折枝剑歌", own: 4, desc1: "2件套", desc2: "4件套")
        let suitB = ZzzEquipSuit(suitId: 31000, name: "啄木鸟电音", own: 2, desc1: "暴击率+8%", desc2: "")

        let discs = [
            ZzzDriveDisc(
                id: 1,
                subProperties: [
                    ZzzEquipProperty(propertyName: "暴击率", propertyId: 20103, base: "4.8%", level: 2, valid: true),
                    ZzzEquipProperty(propertyName: "暴击伤害", propertyId: 21103, base: "9.6%", level: 2, valid: true),
                ],
                suit: suitA,
                slot: 1
            ),
            ZzzDriveDisc(
                id: 2,
                subProperties: [
                    ZzzEquipProperty(propertyName: "攻击力", propertyId: 12102, base: "6%", level: 2, valid: false),
                ],
                suit: suitA,
                slot: 2
            ),
            ZzzDriveDisc(id: 3, suit: suitA, slot: 3),
            ZzzDriveDisc(id: 4, suit: suitA, slot: 4),
            ZzzDriveDisc(id: 5, suit: suitB, slot: 5),
            ZzzDriveDisc(id: 6, suit: suitB, slot: 6),
        ]

        let officialPlan = ZzzEquipPlanInfo(
            type: 1,
            validPropertyCnt: 35,
            equipRating: "ER_S+",
            planEffectivePropertyList: [
                ZzzPlanProperty(id: 20103, name: "暴击率"),
                ZzzPlanProperty(id: 21103, name: "暴击伤害"),
            ]
        )
        let officialDetail = ZzzAgentDetail(
            id: 1091,
            name: "星见雅",
            profession: 3,
            discs: discs,
            equipPlanInfo: officialPlan
        )
        let officialScore = ZzzDiscScorer.score(detail: officialDetail)
        XCTAssertEqual(officialScore.source, .official)
        XCTAssertEqual(officialScore.grade, "S+")
        XCTAssertEqual(officialScore.totalValidHits, 35)
        XCTAssertEqual(officialScore.sets.count, 2)
        XCTAssertEqual(officialScore.sets.first?.activeBonus, 4)
        XCTAssertEqual(officialScore.discs.first?.validHits, 4)
        XCTAssertEqual(officialScore.discs.first?.allHit, true)

        XCTAssertEqual(ZzzDiscScorer.mapOfficialRating("ER_SS"), "SS")
        XCTAssertEqual(ZzzDiscScorer.mapOfficialRating("ER_SSS"), "SSS")
        XCTAssertEqual(ZzzDiscScorer.mapOfficialRating("ER_SS_PLUS"), "SS+")
        XCTAssertNotEqual(ZzzStyle.gradeColor("SS"), Palette.textSecondary)
        XCTAssertNotEqual(ZzzStyle.gradeColor("SSS"), Palette.textSecondary)

        // Fallback without official plan & with valid=false flags (uses profession=1 Attack rule)
        let unflaggedDiscs = discs.map { d in
            ZzzDriveDisc(
                id: d.id,
                subProperties: d.subProperties.map {
                    ZzzEquipProperty(propertyName: $0.propertyName, propertyId: $0.propertyId, base: $0.base, level: $0.level, valid: false)
                },
                suit: d.suit,
                slot: d.slot
            )
        }
        let fallbackDetail = ZzzAgentDetail(id: 1021, name: "艾莲", profession: 1, discs: unflaggedDiscs, equipPlanInfo: nil)
        let fallbackScore = ZzzDiscScorer.score(detail: fallbackDetail)
        XCTAssertEqual(fallbackScore.source, .fallback)
        XCTAssertEqual(fallbackScore.totalValidHits, 6) // 2 + 2 + 2 (攻击力% 12102 counts for profession 1)
    }

    // MARK: - Storage Fingerprint & History Merge

    func testStorageFingerprintAndHistoryMerge() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zzz-storage-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let storage = ZzzStorage(directory: tmp)

        let discA = ZzzDriveDisc(
            id: 11,
            subProperties: [ZzzEquipProperty(propertyName: "暴击率", propertyId: 20103, base: "7.2%", level: 3, valid: true)],
            mainProperties: [ZzzEquipProperty(propertyName: "暴击伤害", propertyId: 21103, base: "48%")],
            suit: ZzzEquipSuit(suitId: 31000, name: "啄木鸟电音"),
            slot: 4
        )
        let discB = ZzzDriveDisc(
            id: 22,
            subProperties: [ZzzEquipProperty(propertyName: "暴击伤害", propertyId: 21103, base: "19.2%", level: 4, valid: true)],
            mainProperties: [ZzzEquipProperty(propertyName: "暴击率", propertyId: 20103, base: "24%")],
            suit: ZzzEquipSuit(suitId: 31000, name: "啄木鸟电音"),
            slot: 4
        )

        let detailA = ZzzAgentDetail(
            id: 1021,
            level: 60,
            name: "艾莲",
            profession: 1,
            rank: 0,
            weapon: ZzzWeapon(id: 14119, level: 60, name: "深海访客", star: 1),
            discs: [discA]
        )
        let detailB = ZzzAgentDetail(
            id: 1021,
            level: 60,
            name: "艾莲",
            profession: 1,
            rank: 0,
            weapon: ZzzWeapon(id: 14119, level: 60, name: "深海访客", star: 1),
            discs: [discB]
        )

        XCTAssertEqual(ZzzStorage.computeFingerprint(for: detailA), ZzzStorage.computeFingerprint(for: detailA))
        XCTAssertNotEqual(ZzzStorage.computeFingerprint(for: detailA), ZzzStorage.computeFingerprint(for: detailB))

        // Save A -> A (deduped) -> B -> A (preserved A->B->A)
        _ = await storage.saveDetail(gameRoleId: "123456", detail: detailA, recordedAt: "2026-12-01T10:00:00Z")
        _ = await storage.saveDetail(gameRoleId: "123456", detail: detailA, recordedAt: "2026-12-01T11:00:00Z")
        _ = await storage.saveDetail(gameRoleId: "123456", detail: detailB, recordedAt: "2026-12-02T10:00:00Z")
        let hist = await storage.saveDetail(gameRoleId: "123456", detail: detailA, recordedAt: "2026-12-03T10:00:00Z")

        XCTAssertEqual(hist.count, 3)
        XCTAssertEqual(hist[0].recordedAt, "2026-12-03T10:00:00Z")
        XCTAssertEqual(hist[1].recordedAt, "2026-12-02T10:00:00Z")
        XCTAssertEqual(hist[2].recordedAt, "2026-12-01T10:00:00Z")

        // Verify mergeHistories folds duplicate B without dropping earlier timestamp
        let incomingDupB = ZzzAgentHistoryEntry(
            id: 99,
            gameRoleId: "123456",
            agentId: 1021,
            fingerprint: hist[1].fingerprint,
            recordedAt: "2026-12-02T15:00:00Z",
            level: 60,
            rank: 0,
            weaponName: "深海访客",
            weaponLevel: 60,
            weaponStar: 1,
            validHits: 4,
            equipRating: "A",
            properties: [],
            discs: [discB],
            detail: nil
        )
        let merged = await storage.mergeHistories(gameRoleId: "123456", incoming: [incomingDupB])
        let mergedList = merged.byAgentId[1021] ?? []
        XCTAssertEqual(mergedList.count, 3)
        XCTAssertEqual(mergedList[1].recordedAt, "2026-12-02T10:00:00Z")
        XCTAssertNotNil(mergedList[1].detail)
    }
}
