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
        _ = try await storage.saveDetail(gameRoleId: "123456", detail: detailA, recordedAt: "2026-12-01T10:00:00Z")
        _ = try await storage.saveDetail(gameRoleId: "123456", detail: detailA, recordedAt: "2026-12-01T11:00:00Z")
        _ = try await storage.saveDetail(gameRoleId: "123456", detail: detailB, recordedAt: "2026-12-02T10:00:00Z")
        let hist = try await storage.saveDetail(gameRoleId: "123456", detail: detailA, recordedAt: "2026-12-03T10:00:00Z")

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
        let merged = try await storage.mergeHistories(gameRoleId: "123456", incoming: [incomingDupB])
        let mergedList = merged.byAgentId[1021] ?? []
        XCTAssertEqual(mergedList.count, 3)
        XCTAssertEqual(mergedList[1].recordedAt, "2026-12-02T10:00:00Z")
        XCTAssertNotNil(mergedList[1].detail)
    }

    // MARK: - Duplicate Slot Crash Safety, isAllHit, -100 Expiry & Capped History Accounting

    func testDiffDiscSlotsAndTimelineDoNotCrashOnDuplicateSlots() throws {
        // Malformed upstream discs missing `equipment_type` both default to slot = 1.
        let malformedJSON = """
        [
          { "id": 501, "level": 15, "name": "异常盘A", "rarity": "S" },
          { "id": 502, "level": 15, "name": "异常盘B", "rarity": "S" }
        ]
        """
        let duplicateSlotDiscs = try JSONDecoder().decode([ZzzDriveDisc].self, from: Data(malformedJSON.utf8))
        XCTAssertEqual(duplicateSlotDiscs.map(\.slot), [1, 1])

        // Order-insensitive equality & safe indexing must never trap.
        XCTAssertEqual(
            ZzzDiscScorer.diffDiscSlots(current: duplicateSlotDiscs, previous: Array(duplicateSlotDiscs.reversed())),
            []
        )
        let indexed = ZzzDiscScorer.indexDiscsBySlot(duplicateSlotDiscs)
        XCTAssertEqual(indexed[1]?.id, 502)

        let prevDiscs = [ZzzDriveDisc(id: 501, level: 15, name: "异常盘A", slot: 1)]
        XCTAssertEqual(ZzzDiscScorer.diffDiscSlots(current: duplicateSlotDiscs, previous: prevDiscs), [1])

        let entries: [ZzzAgentHistoryEntry] = [
            ZzzAgentHistoryEntry(
                id: 2,
                gameRoleId: "123456",
                agentId: 1091,
                fingerprint: "fp-2",
                recordedAt: "2026-12-02T12:00:00Z",
                level: 60,
                rank: 0,
                weaponName: "霰落星殿",
                weaponLevel: 60,
                weaponStar: 1,
                validHits: 10,
                equipRating: "A",
                properties: [],
                discs: duplicateSlotDiscs,
                detail: nil
            ),
            ZzzAgentHistoryEntry(
                id: 1,
                gameRoleId: "123456",
                agentId: 1091,
                fingerprint: "fp-1",
                recordedAt: "2026-12-01T12:00:00Z",
                level: 60,
                rank: 0,
                weaponName: "霰落星殿",
                weaponLevel: 60,
                weaponStar: 1,
                validHits: 8,
                equipRating: "B",
                properties: [],
                discs: prevDiscs,
                detail: nil
            ),
        ]
        let timeline = ZzzDiscScorer.buildTimeline(entries: entries, profession: 3, cachedEffectiveIds: nil)
        XCTAssertEqual(timeline.count, 2)
        XCTAssertTrue(timeline[0].milestones.contains("调整 1 号位驱动盘"))
    }

    func testIsAllHitReturnsFalseForZeroValidSubstatsAndTrueWhenAllUpgradesValid() {
        // Lv.0 trash disc: 3 invalid substats, 0 upgrades (invalidUpgrades == 0, invalidPropertyCnt == 0)
        let trashLv0Disc = ZzzDriveDisc(
            id: 901,
            level: 0,
            subProperties: [
                ZzzEquipProperty(propertyName: "生命值", propertyId: 11101, base: "112", level: 1, valid: false, add: 0),
                ZzzEquipProperty(propertyName: "防御力", propertyId: 13101, base: "15", level: 1, valid: false, add: 0),
                ZzzEquipProperty(propertyName: "攻击力", propertyId: 12101, base: "19", level: 1, valid: false, add: 0),
            ],
            slot: 1,
            invalidPropertyCnt: 0,
            allHit: false
        )
        // Malformed payload claiming allHit == true despite zero valid substats
        let malformedTrashDisc = ZzzDriveDisc(
            id: 902,
            level: 15,
            subProperties: [
                ZzzEquipProperty(propertyName: "防御力", propertyId: 13101, base: "45", level: 3, valid: false, add: 2),
            ],
            slot: 2,
            invalidPropertyCnt: 0,
            allHit: true
        )
        // Valid disc with no invalid upgrades
        let cleanHitDisc = ZzzDriveDisc(
            id: 903,
            level: 15,
            subProperties: [
                ZzzEquipProperty(propertyName: "暴击率", propertyId: 20103, base: "9.6%", level: 4, valid: false, add: 3),
                ZzzEquipProperty(propertyName: "防御力", propertyId: 13101, base: "15", level: 1, valid: false, add: 0),
            ],
            slot: 3,
            invalidPropertyCnt: 0,
            allHit: false
        )
        // Mixed disc with an upgrade wasted on an invalid substat
        let missedUpgradeDisc = ZzzDriveDisc(
            id: 904,
            level: 15,
            subProperties: [
                ZzzEquipProperty(propertyName: "暴击率", propertyId: 20103, base: "4.8%", level: 2, valid: false, add: 1),
                ZzzEquipProperty(propertyName: "防御力", propertyId: 13101, base: "30", level: 2, valid: false, add: 1),
            ],
            slot: 4,
            invalidPropertyCnt: 0,
            allHit: false
        )

        let detail = ZzzAgentDetail(
            id: 1021,
            name: "艾莲",
            profession: 1,
            discs: [trashLv0Disc, malformedTrashDisc, cleanHitDisc, missedUpgradeDisc],
            equipPlanInfo: nil
        )
        let scored = ZzzDiscScorer.score(detail: detail)
        XCTAssertEqual(scored.source, .fallback)
        XCTAssertEqual(scored.discs.count, 4)

        XCTAssertEqual(scored.discs[0].validHits, 0)
        XCTAssertFalse(scored.discs[0].allHit)

        XCTAssertEqual(scored.discs[1].validHits, 0)
        XCTAssertFalse(scored.discs[1].allHit)

        XCTAssertEqual(scored.discs[2].validHits, 4)
        XCTAssertTrue(scored.discs[2].allHit)

        XCTAssertEqual(scored.discs[3].validHits, 2)
        XCTAssertFalse(scored.discs[3].allHit)
    }

    func testRetcodeMappingAndDeviceFpAndSessionIsolation() {
        XCTAssertNil(ZzzMiyousheAPI.mapRetcodeError(retcode: 0, message: "OK", attachDS: false))
        XCTAssertEqual(
            ZzzMiyousheAPI.mapRetcodeError(retcode: -100, message: "Please login", attachDS: false),
            .cookieExpired
        )
        XCTAssertEqual(
            ZzzMiyousheAPI.mapRetcodeError(retcode: -100, message: "Please login", attachDS: true),
            .cookieExpired
        )
        XCTAssertEqual(
            ZzzMiyousheAPI.mapRetcodeError(retcode: 10001, message: "ds required", attachDS: false),
            .upstream(code: 10001, message: "ds required")
        )
        XCTAssertEqual(
            ZzzMiyousheAPI.mapRetcodeError(retcode: 10001, message: "still invalid", attachDS: true),
            .cookieExpired
        )
        XCTAssertEqual(
            ZzzMiyousheAPI.mapRetcodeError(retcode: 1034, message: "captcha", attachDS: false),
            .riskControl1034
        )

        // Isolated URLSession must not share global cookies.
        let cfg = ZzzMiyousheAPI.isolatedSession.configuration
        XCTAssertFalse(cfg.httpShouldSetCookies)
        XCTAssertNil(cfg.httpCookieStorage)

        // Device fingerprint ext_fields must use realistic duration deltas (not raw epoch ms) & vary per deviceId.
        let fieldsA1 = ZzzMiyousheAPI.buildDeviceFpExtFields(deviceId: "device-alpha")
        let fieldsA2 = ZzzMiyousheAPI.buildDeviceFpExtFields(deviceId: "device-alpha")
        let fieldsB = ZzzMiyousheAPI.buildDeviceFpExtFields(deviceId: "device-beta")

        let updateDiffA = fieldsA1["appUpdateTimeDiff"] as? Int
        XCTAssertNotNil(updateDiffA)
        XCTAssertGreaterThanOrEqual(updateDiffA ?? -1, 0)
        XCTAssertLessThan(updateDiffA ?? Int.max, 86_400_000)

        let installDiffA = (fieldsA1["appInstallTimeDiff"] as? String).flatMap(Int.init)
        XCTAssertNotNil(installDiffA)
        XCTAssertGreaterThan(installDiffA ?? 0, 0)
        XCTAssertLessThan(installDiffA ?? Int.max, 86_400_000 * 30)

        XCTAssertEqual(fieldsA1["oaid"] as? String, fieldsA2["oaid"] as? String)
        XCTAssertNotEqual(fieldsA1["oaid"] as? String, fieldsB["oaid"] as? String)
        XCTAssertNotEqual(fieldsA1["model"] as? String, "PHK110")
        XCTAssertNotEqual(fieldsB["model"] as? String, "PHK110")
    }

    @MainActor
    func testHydrateAllAgentDetailsAbortsOnCookieExpiredAndPushesIncrementalOnly() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("zzz-store-expiry-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let storage = ZzzStorage(directory: tmp)

        let requestedActor = ZzzTestRecorder<Int>()
        let store = ZzzStore(
            storage: storage,
            fetchAgentDetail: { agentId, _, _ in
                await requestedActor.append(agentId)
                // hydrateAllAgentDetails iterates agents in reversed order: 104, 103, 102, 101
                if agentId == 104 {
                    return ZzzAgentDetail(
                        id: 104,
                        level: 60,
                        name: "代理人104",
                        profession: 1,
                        discs: [ZzzDriveDisc(id: 4001, slot: 1)]
                    )
                }
                // Simulate Miyoushe returning retcode == -100 with attachDS == false
                throw ZzzMiyousheAPI.mapRetcodeError(retcode: -100, message: "登录失效", attachDS: false)!
            },
            hydrationDelay: .zero,
            loadPersistedSession: false
        )

        let pushedRecorder = ZzzTestRecorder<[ZzzAgentHistoryEntry]>()
        store.historyPushHandler = { entries in
            await pushedRecorder.append(entries)
        }
        var banners: [(String, Bool)] = []
        store.onBanner = { msg, isErr in
            banners.append((msg, isErr))
        }

        store.session = ZzzSecureSession(
            cookie: "ltoken_v2=expired",
            deviceId: "dev-1",
            deviceFp: "fp-1",
            accountId: "1",
            isOverseas: false,
            loginLabel: "test"
        )
        store.snapshot = ZzzCommunitySnapshot(
            loggedIn: true,
            roles: [ZzzGameRole(gameUid: "80000001", nickname: "测试绳匠", isChosen: true)],
            selectedRoleId: "80000001",
            agents: [
                ZzzAgentBasic(id: 101, name: "A101"),
                ZzzAgentBasic(id: 102, name: "A102"),
                ZzzAgentBasic(id: 103, name: "A103"),
                ZzzAgentBasic(id: 104, name: "A104"),
            ],
            syncedAt: nil
        )

        await store.hydrateAllAgentDetails()

        let requestedIds = await requestedActor.all()
        let pushedBatches = await pushedRecorder.all()
        // Must stop immediately after 104 succeeds and 103 fails with .cookieExpired (never touching 102 or 101)
        XCTAssertEqual(requestedIds, [104, 103])
        XCTAssertEqual(pushedBatches.count, 1)
        XCTAssertEqual(pushedBatches[0].count, 1)
        XCTAssertEqual(pushedBatches[0][0].agentId, 104)
        XCTAssertTrue(banners.contains(where: { $0.1 == true && $0.0.contains("1/4") }))

        // Re-running with identical detail for 104 must NOT push unchanged history again
        let storeRepeat = ZzzStore(
            storage: storage,
            fetchAgentDetail: { agentId, _, _ in
                ZzzAgentDetail(
                    id: agentId,
                    level: 60,
                    name: "代理人104",
                    profession: 1,
                    discs: [ZzzDriveDisc(id: 4001, slot: 1)]
                )
            },
            hydrationDelay: .zero,
            loadPersistedSession: false
        )
        let repeatRecorder = ZzzTestRecorder<[ZzzAgentHistoryEntry]>()
        storeRepeat.historyPushHandler = { await repeatRecorder.append($0) }
        storeRepeat.session = store.session
        storeRepeat.snapshot = ZzzCommunitySnapshot(
            loggedIn: true,
            roles: store.snapshot.roles,
            selectedRoleId: "80000001",
            agents: [ZzzAgentBasic(id: 104, name: "A104")],
            syncedAt: nil
        )
        await storeRepeat.hydrateAllAgentDetails()
        let repeatPushed = await repeatRecorder.all()
        XCTAssertTrue(repeatPushed.isEmpty)
    }

    func testStorageMergeHistoriesCountsNetAddedAccuratelyAtFiftyEntryCap() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("zzz-cap-merge-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let storage = ZzzStorage(directory: tmp)

        let baseTime = Date(timeIntervalSince1970: 1_760_000_000)
        let seedEntries: [ZzzAgentHistoryEntry] = (1...50).map { i in
            ZzzAgentHistoryEntry(
                id: i,
                gameRoleId: "80000001",
                agentId: 1021,
                fingerprint: "fp-seed-\(i)",
                recordedAt: SharedDateFormatters.iso8601String(from: baseTime.addingTimeInterval(Double(i * 60))),
                level: 60,
                rank: 0,
                weaponName: "深海访客",
                weaponLevel: 60,
                weaponStar: 1,
                validHits: 20,
                equipRating: "A",
                properties: [],
                discs: [],
                detail: nil
            )
        }
        let seeded = try await storage.mergeHistories(gameRoleId: "80000001", incoming: seedEntries)
        XCTAssertEqual(seeded.byAgentId[1021]?.count, 50)
        XCTAssertEqual(seeded.added, 50)

        // Incoming has 3 distinct newer snapshots + 1 adjacent duplicate of #53 -> netAdded must be 3 even when capped at 50.
        let incomingNew: [ZzzAgentHistoryEntry] = [
            ZzzAgentHistoryEntry(
                id: 101,
                gameRoleId: "80000001",
                agentId: 1021,
                fingerprint: "fp-new-51",
                recordedAt: SharedDateFormatters.iso8601String(from: baseTime.addingTimeInterval(Double(51 * 60))),
                level: 60, rank: 0, weaponName: "深海访客", weaponLevel: 60, weaponStar: 1,
                validHits: 21, equipRating: "A", properties: [], discs: [], detail: nil
            ),
            ZzzAgentHistoryEntry(
                id: 102,
                gameRoleId: "80000001",
                agentId: 1021,
                fingerprint: "fp-new-52",
                recordedAt: SharedDateFormatters.iso8601String(from: baseTime.addingTimeInterval(Double(52 * 60))),
                level: 60, rank: 0, weaponName: "深海访客", weaponLevel: 60, weaponStar: 1,
                validHits: 22, equipRating: "A", properties: [], discs: [], detail: nil
            ),
            ZzzAgentHistoryEntry(
                id: 103,
                gameRoleId: "80000001",
                agentId: 1021,
                fingerprint: "fp-new-53",
                recordedAt: SharedDateFormatters.iso8601String(from: baseTime.addingTimeInterval(Double(53 * 60))),
                level: 60, rank: 0, weaponName: "深海访客", weaponLevel: 60, weaponStar: 1,
                validHits: 23, equipRating: "S", properties: [], discs: [], detail: nil
            ),
            ZzzAgentHistoryEntry(
                id: 104,
                gameRoleId: "80000001",
                agentId: 1021,
                fingerprint: "fp-new-53",
                recordedAt: SharedDateFormatters.iso8601String(from: baseTime.addingTimeInterval(Double(54 * 60))),
                level: 60, rank: 0, weaponName: "深海访客", weaponLevel: 60, weaponStar: 1,
                validHits: 23, equipRating: "S", properties: [], discs: [], detail: nil
            ),
        ]

        let merged = try await storage.mergeHistories(gameRoleId: "80000001", incoming: incomingNew)
        XCTAssertEqual(merged.byAgentId[1021]?.count, 50)
        XCTAssertEqual(merged.added, 3)
        XCTAssertEqual(merged.byAgentId[1021]?.first?.fingerprint, "fp-new-53")

        // Merging a duplicate of the newest entry again must report netAdded == 0.
        let dupAgain = try await storage.mergeHistories(gameRoleId: "80000001", incoming: [incomingNew[3]])
        XCTAssertEqual(dupAgain.byAgentId[1021]?.count, 50)
        XCTAssertEqual(dupAgain.added, 0)
    }

    func testLv0DiscSingleValidSubstatIsNotAllHitAndDiscScoreIdUsesString() {
        let lv0Disc = ZzzDriveDisc(
            id: 9_000_000_001,
            level: 0,
            subProperties: [
                ZzzEquipProperty(propertyName: "暴击率", propertyId: 20103, base: "2.4%", level: 1, valid: true, add: 0),
                ZzzEquipProperty(propertyName: "生命值", propertyId: 11101, base: "112", level: 1, valid: false, add: 0),
                ZzzEquipProperty(propertyName: "防御力", propertyId: 13101, base: "15", level: 1, valid: false, add: 0),
                ZzzEquipProperty(propertyName: "攻击力", propertyId: 12101, base: "19", level: 1, valid: false, add: 0),
            ],
            slot: 5,
            invalidPropertyCnt: 0,
            allHit: false
        )
        let detail = ZzzAgentDetail(
            id: 1021,
            name: "艾莲",
            profession: 1,
            discs: [lv0Disc],
            equipPlanInfo: nil
        )
        let scored = ZzzDiscScorer.score(detail: detail)
        XCTAssertEqual(scored.discs.count, 1)
        XCTAssertEqual(scored.discs[0].validHits, 1)
        XCTAssertFalse(scored.discs[0].allHit)
        XCTAssertEqual(scored.discs[0].id, "5-9000000001")
    }

    func testTimelineStatDiffPreservesDecimalsAndThousandsComma() {
        let prevEntry = ZzzAgentHistoryEntry(
            id: 1,
            gameRoleId: "80000001",
            agentId: 1021,
            fingerprint: "fp-prev",
            recordedAt: "2026-12-01T10:00:00Z",
            level: 60,
            rank: 0,
            weaponName: "深海访客",
            weaponLevel: 60,
            weaponStar: 1,
            validHits: 20,
            equipRating: "A",
            properties: [
                ZzzPanelProperty(propertyName: "攻击力", propertyId: 12101, final: "2,800"),
                ZzzPanelProperty(propertyName: "暴击率", propertyId: 20103, final: "75.0%"),
                ZzzPanelProperty(propertyName: "能量自动回复", propertyId: 30501, final: "1.20"),
            ],
            discs: [],
            detail: nil
        )
        let curEntry = ZzzAgentHistoryEntry(
            id: 2,
            gameRoleId: "80000001",
            agentId: 1021,
            fingerprint: "fp-cur",
            recordedAt: "2026-12-02T10:00:00Z",
            level: 60,
            rank: 0,
            weaponName: "深海访客",
            weaponLevel: 60,
            weaponStar: 1,
            validHits: 22,
            equipRating: "S",
            properties: [
                ZzzPanelProperty(propertyName: "攻击力", propertyId: 12101, final: "2,960"),
                ZzzPanelProperty(propertyName: "暴击率", propertyId: 20103, final: "80.0%"),
                ZzzPanelProperty(propertyName: "能量自动回复", propertyId: 30501, final: "1.56"),
            ],
            discs: [],
            detail: nil
        )

        let timeline = ZzzDiscScorer.buildTimeline(
            entries: [curEntry, prevEntry],
            profession: 1,
            cachedEffectiveIds: nil
        )
        XCTAssertEqual(timeline.count, 2)
        let statsByLabel = Dictionary(uniqueKeysWithValues: timeline[0].stats.map { ($0.label, $0) })
        XCTAssertEqual(statsByLabel["能量自动回复"]?.diffText, "+0.36")
        XCTAssertEqual(statsByLabel["能量自动回复"]?.diffDir, "up")
        XCTAssertEqual(statsByLabel["攻击力"]?.diffText, "+160")
        XCTAssertEqual(statsByLabel["暴击率"]?.diffText, "+5.0%")
    }

    func testAuthCookieFilterDomainBoundaryExpiryAndRegionSwitch() throws {
        XCTAssertTrue(ZzzAuthCookieFilter.domainMatches(".mihoyo.com", suffixes: ZzzAuthCookieFilter.cnDomainSuffixes))
        XCTAssertTrue(ZzzAuthCookieFilter.domainMatches("bbs.miyoushe.com", suffixes: ZzzAuthCookieFilter.cnDomainSuffixes))
        XCTAssertFalse(ZzzAuthCookieFilter.domainMatches("mihoyo.com.evil.com", suffixes: ZzzAuthCookieFilter.cnDomainSuffixes))
        XCTAssertFalse(ZzzAuthCookieFilter.domainMatches("evilmihoyo.com", suffixes: ZzzAuthCookieFilter.cnDomainSuffixes))

        let now = Date(timeIntervalSince1970: 1_760_000_000)
        func makeCookie(name: String, value: String, domain: String, expires: Date?) throws -> HTTPCookie {
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: value,
                .domain: domain,
                .path: "/",
            ]
            if let expires { props[.expires] = expires }
            return try XCTUnwrap(HTTPCookie(properties: props))
        }

        let cookies = try [
            makeCookie(name: "ltoken_v2", value: "evil_tok", domain: "mihoyo.com.evil.com", expires: now.addingTimeInterval(3600)),
            makeCookie(name: "cookie_token_v2", value: "expired_cn", domain: ".mihoyo.com", expires: now.addingTimeInterval(-60)),
            makeCookie(name: "ltoken_v2", value: "cn_valid", domain: ".mihoyo.com", expires: now.addingTimeInterval(3600)),
            makeCookie(name: "account_id_v2", value: "1001", domain: ".miyoushe.com", expires: nil),
            makeCookie(name: "ltoken_v2", value: "os_valid", domain: ".hoyolab.com", expires: now.addingTimeInterval(3600)),
            makeCookie(name: "account_id_v2", value: "2002", domain: ".hoyoverse.com", expires: nil),
        ]

        let cnResult = ZzzAuthCookieFilter.filterAndAssemble(cookies, isOverseasHint: false, now: now)
        XCTAssertFalse(cnResult.overseasDetected)
        XCTAssertTrue(cnResult.cookieHeader.contains("ltoken_v2=cn_valid"))
        XCTAssertTrue(cnResult.cookieHeader.contains("account_id_v2=1001"))
        XCTAssertFalse(cnResult.cookieHeader.contains("evil_tok"))
        XCTAssertFalse(cnResult.cookieHeader.contains("expired_cn"))
        XCTAssertFalse(cnResult.cookieHeader.contains("os_valid"))

        let osResult = ZzzAuthCookieFilter.filterAndAssemble(cookies, isOverseasHint: true, now: now)
        XCTAssertTrue(osResult.overseasDetected)
        XCTAssertTrue(osResult.cookieHeader.contains("ltoken_v2=os_valid"))
        XCTAssertTrue(osResult.cookieHeader.contains("account_id_v2=2002"))
        XCTAssertFalse(osResult.cookieHeader.contains("cn_valid"))
        XCTAssertFalse(osResult.cookieHeader.contains("evil_tok"))
    }

    func testStorageCorruptHistoryQuarantinedWithoutOverwrite() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("zzz-corrupt-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let roleHistoryDir = tmp.appendingPathComponent("history/123456", isDirectory: true)
        try FileManager.default.createDirectory(at: roleHistoryDir, withIntermediateDirectories: true)
        let historyFile = roleHistoryDir.appendingPathComponent("1021.json")
        let corruptPayload = "{broken-zzz-history"
        try Data(corruptPayload.utf8).write(to: historyFile)

        let storage = ZzzStorage(directory: tmp)
        let incoming = ZzzAgentHistoryEntry(
            id: 1,
            gameRoleId: "123456",
            agentId: 1021,
            fingerprint: "fp-1",
            recordedAt: "2026-12-01T10:00:00Z",
            level: 60,
            rank: 0,
            weaponName: "深海访客",
            weaponLevel: 60,
            weaponStar: 1,
            validHits: 20,
            equipRating: "A",
            properties: [],
            discs: [],
            detail: nil
        )

        do {
            _ = try await storage.mergeHistories(gameRoleId: "123456", incoming: [incoming])
            XCTFail("Expected mergeHistories to throw ZzzStorageError.corruptedFile")
        } catch let err as ZzzStorageError {
            guard case .corruptedFile(let fileName, let backupName) = err else {
                XCTFail("Unexpected ZzzStorageError: \(err)")
                return
            }
            XCTAssertEqual(fileName, "1021.json")
            XCTAssertTrue(backupName.hasPrefix("1021.json.corrupt."))
            XCTAssertTrue(backupName.hasSuffix(".bak"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: historyFile.path))

            let backupURL = roleHistoryDir.appendingPathComponent(backupName)
            let backupText = try String(contentsOf: backupURL, encoding: .utf8)
            XCTAssertEqual(backupText, corruptPayload)
        }
    }
}

private actor ZzzTestRecorder<Value: Sendable> {
    private var values: [Value] = []
    func append(_ value: Value) { values.append(value) }
    func all() -> [Value] { values }
}
