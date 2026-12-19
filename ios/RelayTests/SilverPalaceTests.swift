import XCTest
@testable import Relay

final class SilverPalaceTests: XCTestCase {

    // MARK: - Rich Text Cleaning, Identity Localization & Motive Interpolation

    func testRichTextCleaningIdentityAndMotiveInterpolation() {
        XCTAssertEqual(
            SilverStyle.resolveCharacterDisplayName(name: #"<TextMask MaskID="1">"#, title: "灰姑娘"),
            "灰姑娘"
        )
        XCTAssertEqual(
            SilverStyle.resolveCharacterDisplayName(name: "雾宁", title: "侦探"),
            "雾宁"
        )
        XCTAssertEqual(
            SilverStyle.cleanIdentityName(#"<img id="icon_character_charactertype_05"/> Hero"#),
            "英雄"
        )
        XCTAssertEqual(
            SilverStyle.cleanIdentityName(#"<img id="icon_character_charactertype_04"/> Outlaw"#),
            "亡命者"
        )
        XCTAssertEqual(
            SilverStyle.cleanIdentityName(#"<img id="icon_character_charactertype_06"/> Witness"#),
            "证人"
        )

        let effect = SilverMotiveEffect(
            name: "镜中你我",
            desc: "攻击力提升{0}%，持续{1}秒，可叠加{2}层。",
            params: [
                SilverMotiveRefineParams(refine: 1, values: ["16", "16", "4"]),
                SilverMotiveRefineParams(refine: 2, values: ["20", "16", "4"]),
            ]
        )
        XCTAssertEqual(effect.renderedDescription(refine: 1), "攻击力提升16%，持续16秒，可叠加4层。")
        XCTAssertEqual(effect.renderedDescription(refine: 2), "攻击力提升20%，持续16秒，可叠加4层。")
        XCTAssertEqual(
            SilverStyle.normalizeAssetURL("/Game/UI/Common/Atlas/Icon/Test"),
            "https://api.everness.info/sp/UI/Common/Atlas/Icon/Test.webp"
        )
        XCTAssertEqual(
            SilverStyle.cleanRichText("生命值 < 50% 时获得<color=#FFF>增伤</color><br/>防御 > 100"),
            "生命值 < 50% 时获得增伤\n防御 > 100"
        )
    }

    // MARK: - Gacha Redirect Extraction, Host Allowlist & Session Parsing

    func testGachaRedirectExtractionAndHostAllowlist() throws {
        XCTAssertTrue(SilverGachaAPI.isAllowedHost("pd-release-cn-gacha.happyelement.com.cn"))
        XCTAssertTrue(SilverGachaAPI.isAllowedHost("gacha.elementagames.com"))
        XCTAssertTrue(SilverGachaAPI.isAllowedHost("gacha.silverpalacegame.com"))
        XCTAssertFalse(SilverGachaAPI.isAllowedHost("pd-release-cn-gacha.happyelement.com.cn.evil.com"))
        XCTAssertFalse(SilverGachaAPI.isAllowedHost("127.0.0.1"))

        let logExcerpt = """
        [1:2:1216/005138.412] NetworkDelegate: https://pd-release-cn-gacha.happyelement.com.cn/gacha/redirect?inapp=1&lang=c_zh&pool_id=2001&role_id=9001&ticket=old&timestamp=1797353496&sign=s1
        [1:2:1216/234635.465] NetworkDelegate: https://pd-release-cn-gacha.happyelement.com.cn/gacha/redirect?inapp=1&lang=c_zh&pool_id=2001&role_id=9001&ticket=new&timestamp=1797435994&sign=s2
        [1:2:1216/234710.100] NetworkDelegate: https://pd-release-cn-gacha.happyelement.com.cn/gacha/redirect?inapp=1&lang=c_zh&pool_id=3001&role_id=9001&ticket=wp&timestamp=1797436030&sign=s3
        [1:2:1216/234715.100] NetworkDelegate: https://evil.example.com/gacha/redirect?pool_id=2001&role_id=9001&ticket=x&sign=y
        """

        let targets = SilverGachaAPI.extractRedirectTargets(from: logExcerpt)
        XCTAssertEqual(targets.count, 2)
        let pool2001 = try XCTUnwrap(targets.first(where: { $0.poolId == 2001 }))
        XCTAssertEqual(pool2001.timestamp, 1797435994)
        XCTAssertTrue(pool2001.url.absoluteString.contains("ticket=new"))
        XCTAssertNotNil(targets.first(where: { $0.poolId == 3001 }))

        let html = """
        <script>
          window.GACHA_LIST_URL = "/server/index.php/gacha/get_list";
          window.GACHA_ACCESS_TOKEN = "token_abc_123";
        </script>
        """
        let finalURL = try XCTUnwrap(URL(string: "https://pd-release-cn-gacha.happyelement.com.cn/c_zh/gacha"))
        let session = try SilverGachaAPI.extractPageSession(html: html, finalURL: finalURL)
        XCTAssertEqual(session.accessToken, "token_abc_123")
        XCTAssertEqual(session.listURL.absoluteString, "https://pd-release-cn-gacha.happyelement.com.cn/server/index.php/gacha/get_list")

        let expiredURL = try XCTUnwrap(URL(string: "https://pd-release-cn-gacha.happyelement.com.cn/c_zh/gacha?result=gacha_login_expired"))
        XCTAssertThrowsError(try SilverGachaAPI.extractPageSession(html: html, finalURL: expiredURL))
    }

    // MARK: - Deterministic Same-Second Normalization

    func testSameSecondTenPullNormalizationIsDeterministic() {
        let rowsNewestFirst = [
            SilverGachaAPI.RawLogRow(item_type_name: "动机", item_name: "旧怀表", pool_type_name: "限时剧目", date: "2026-12-16 20:00:00", level: SilverFlexString("0")),
            SilverGachaAPI.RawLogRow(item_type_name: "动机", item_name: "铜钥匙", pool_type_name: "限时剧目", date: "2026-12-16 20:00:00", level: SilverFlexString("0")),
            SilverGachaAPI.RawLogRow(item_type_name: "角色", item_name: "灰姑娘", pool_type_name: "限时剧目", date: "2026-12-16 20:00:00", level: SilverFlexString("4")),
            SilverGachaAPI.RawLogRow(item_type_name: "动机", item_name: "铜钥匙", pool_type_name: "限时剧目", date: "2026-12-16 20:00:00", level: SilverFlexString("0")),
        ]

        let pass1 = SilverGachaAPI.normalizeRawRows(rowsNewestFirst, roleId: "9001", poolId: 2001, importedAt: "2026-12-18T00:00:00Z")
        XCTAssertEqual(pass1.map(\.seq), [4, 3, 2, 1])
        XCTAssertEqual(pass1.map(\.occurrence), [1, 2, 1, 1])

        let pass2 = SilverGachaAPI.normalizeRawRows(
            [SilverGachaAPI.RawLogRow(item_type_name: "角色", item_name: "阿芙", pool_type_name: "限时剧目", date: "2026-12-17 09:00:00", level: SilverFlexString("2"))] + rowsNewestFirst,
            roleId: "9001",
            poolId: 2001,
            importedAt: "2026-12-18T01:00:00Z"
        )
        XCTAssertEqual(Array(pass2.dropFirst().map(\.id)), pass1.map(\.id))
    }

    // MARK: - Silver Palace 100-Pull Non-Resetting UP Pity Semantics

    func testLimitedCharacterPoolOffBannerDoesNotResetUpPity() throws {
        // Simulate 2001 限时剧目:
        // Pulls 1..29: 3★
        // Pull 30: off-banner 5★ 库拉蒂 (level=3) -> resets currentPity to 0, MUST NOT reset currentUpPity (stays 30)!
        // Pulls 31..49: 3★ (19 pulls)
        // Pull 50: UP 5★ 灰姑娘 (level=4) -> pitySinceAnyFive=20, pitySinceUp=50, resets both to 0!
        // Pulls 51..64: 3★ (14 pulls)
        // Pull 65: off-banner 5★ 摩戈 (level=3) -> pitySinceAnyFive=15, pitySinceUp=15 -> resets currentPity to 0, keeps currentUpPity=15!
        // Pulls 66..70: 3★ (5 pulls) -> end state: currentPity=5, currentUpPity=20 (remaining=80 / 100)!
        var pulls: [SilverPullRecord] = []
        for idx in 1...70 {
            let level: Int
            let name: String
            switch idx {
            case 30: level = 3; name = "库拉蒂"
            case 50: level = 4; name = "灰姑娘"
            case 65: level = 3; name = "摩戈"
            default: level = 0; name = "铜钥匙"
            }
            let minute = String(format: "%02d", idx / 60)
            let second = String(format: "%02d", idx % 60)
            pulls.append(
                SilverPullRecord(
                    id: "r1:2001:\(idx)",
                    roleId: "r1",
                    poolId: 2001,
                    poolTypeName: "限时剧目",
                    itemTypeName: level >= 3 ? "角色" : "动机",
                    itemName: name,
                    level: level,
                    pulledAt: "2026-12-16 12:\(minute):\(second)",
                    seq: 1,
                    occurrence: 1,
                    importedAt: "2026-12-18T00:00:00Z"
                )
            )
        }

        let summaries = SilverGachaAnalyzer.summarizePools(from: pulls)
        XCTAssertEqual(summaries.count, 1)
        let limited = try XCTUnwrap(summaries.first)

        XCTAssertEqual(limited.rule.hardPity, 100)
        XCTAssertTrue(limited.rule.resetsUpOnly)
        XCTAssertEqual(limited.totalPulls, 70)
        XCTAssertEqual(limited.fiveStarCount, 3)
        XCTAssertEqual(limited.upFiveStarCount, 1)
        XCTAssertEqual(limited.offBannerFiveStarCount, 2)
        XCTAssertEqual(limited.currentPity, 5)
        XCTAssertEqual(limited.currentUpPity, 20)
        XCTAssertEqual(limited.primaryPityRemaining, 80)
        XCTAssertEqual(limited.averageUpPity ?? 0, 50.0, accuracy: 0.01)

        // Newest-first 5★ events: [摩戈 (pull 65), 灰姑娘 (pull 50), 库拉蒂 (pull 30)]
        XCTAssertEqual(limited.fiveStarEvents.count, 3)
        XCTAssertEqual(limited.fiveStarEvents[0].itemName, "摩戈")
        XCTAssertFalse(limited.fiveStarEvents[0].isUp)
        XCTAssertEqual(limited.fiveStarEvents[0].pitySinceAnyFive, 15)
        XCTAssertEqual(limited.fiveStarEvents[0].pitySinceUp, 15)

        XCTAssertEqual(limited.fiveStarEvents[1].itemName, "灰姑娘")
        XCTAssertTrue(limited.fiveStarEvents[1].isUp)
        XCTAssertEqual(limited.fiveStarEvents[1].pitySinceAnyFive, 20)
        XCTAssertEqual(limited.fiveStarEvents[1].pitySinceUp, 50)

        XCTAssertEqual(limited.fiveStarEvents[2].itemName, "库拉蒂")
        XCTAssertFalse(limited.fiveStarEvents[2].isUp)
        XCTAssertEqual(limited.fiveStarEvents[2].pitySinceAnyFive, 30)
    }

    // MARK: - Storage Backup Round-Trip & Store Alias Matching

    @MainActor
    func testStorageBackupRoundTripAndStoreAliasOwnership() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("relay-silver-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let storage = SilverStorage(directory: tmpDir)
        let pull = SilverPullRecord(
            id: "r1:2001:2026-12-16 20:00:00:厄什栗:1",
            roleId: "r1",
            poolId: 2001,
            poolTypeName: "限时剧目",
            itemTypeName: "角色",
            itemName: "厄什栗",
            level: 4,
            pulledAt: "2026-12-16 20:00:00",
            seq: 1,
            occurrence: 1,
            importedAt: "2026-12-18T00:00:00Z"
        )
        let merged = try await storage.mergePulls([pull, pull])
        XCTAssertEqual(merged.added, 1)
        XCTAssertEqual(merged.all.count, 1)

        try await storage.saveOwnership(SilverOwnershipState(manualCharacterIds: ["1505"], manualMotiveIds: []))
        let backupData = try await storage.exportBackupData()

        let tmpDir2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("relay-silver-test-restore-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir2) }
        let storage2 = SilverStorage(directory: tmpDir2)
        let restored = try await storage2.importBackupData(backupData)
        XCTAssertEqual(restored.added, 1)
        XCTAssertTrue(restored.ownership.manualCharacterIds.contains("1505"))

        // Verify alias matching (1501 Cinderella matches both 灰姑娘 & 厄什栗)
        let store = SilverStore(storage: storage)
        let cinderella = SilverCharacterSummary(
            id: "1501",
            rawName: #"<TextMask MaskID="1">"#,
            title: "灰姑娘",
            displayName: "灰姑娘",
            rarity: 5,
            elementName: "燃烧",
            identityName: "亡命者",
            tagName: "战技输出",
            teamHeadIconUrl: "https://api.everness.info/sp/head_1501.webp",
            portraitUrl: "https://api.everness.info/sp/portrait_1501.webp",
            elementIconUrl: "",
            identityIconUrl: ""
        )
        store.codex = SilverCodexSnapshot(
            gameVersion: "1.0.1.5",
            fetchedAt: "2026-12-18T00:00:00Z",
            characters: [cinderella],
            motives: [],
            equipmentSlots: [],
            equipmentSuits: []
        )
        store.pulls = [pull]

        XCTAssertEqual(store.character(matchingName: "厄什栗")?.id, "1501")
        XCTAssertEqual(store.character(matchingName: "灰姑娘")?.id, "1501")
        XCTAssertEqual(store.pullCount(forCharacter: cinderella), 1)
        XCTAssertTrue(store.isOwned(character: cinderella))
        XCTAssertEqual(store.iconURL(forItemName: "厄什栗"), "https://api.everness.info/sp/head_1501.webp")
    }

    // MARK: - Live-Shape GraphQL Character Detail Decoding

    func testDecodeLiveShapeCharacterDetailWithArrayImpressionsAndNullMaterialLevel() throws {
        let json = """
        {
          "data": {
            "character": {
              "id": "1501",
              "name": "<TextMask MaskID=\\"1\\">",
              "title": "灰姑娘",
              "rarity": 5,
              "birthday": "12月14日",
              "elementName": "燃烧",
              "elementDesc": "",
              "elementIconUrl": "https://api.everness.info/sp/el.webp",
              "identityName": "<img id=\\"icon_character_charactertype_04\\"/> Outlaw",
              "identityDesc": "",
              "identityIconUrl": "",
              "tagName": "战技输出",
              "tagDesc": "",
              "teamHeadIconUrl": "https://api.everness.info/sp/head.webp",
              "portraitUrl": "https://api.everness.info/sp/portrait.webp",
              "stats": [
                { "id": "hp", "name": "生命值", "iconUrl": "", "bShowPercent": false, "values": [705, 5145] }
              ],
              "abilities": [
                {
                  "type": "passive",
                  "typeName": "被动技能",
                  "name": "热失控",
                  "briefIntro": "淬火状态下提升暴击",
                  "intro": "完整说明",
                  "iconUrl": "",
                  "stats": [
                    { "id": "s1", "name": "伤害", "bShowPercent": false, "values": ["19.92%", "85.95%"] }
                  ],
                  "nodes": [
                    { "id": "150101", "type": "ATK_Multi", "name": "攻击力百分比", "iconUrl": "", "value": 1.6, "bShowPercent": true }
                  ],
                  "materials": [
                    { "level": null, "items": [{ "id": "1", "name": "材料", "iconUrl": "", "rarity": 4, "amount": 2 }] }
                  ]
                }
              ],
              "persona": [
                { "id": "p1", "name": "灰烬重燃", "desc": "技能伤害提升20%", "iconUrl": "" }
              ],
              "breakthrough": [
                { "level": "20", "items": [{ "id": "2", "name": "突破石", "iconUrl": "", "rarity": 3, "amount": 4 }] }
              ],
              "bio": {
                "description": "简介",
                "likes": "火焰",
                "dislikes": "虚伪",
                "impressions": ["洞悉真相的侦探", "拯救我的“王子”", "改写结局之人"]
              },
              "preferrableGifts": [
                { "id": "21900001", "name": "永生花束", "iconUrl": "https://api.everness.info/sp/gift.webp", "rarity": 5, "amount": 400 }
              ]
            }
          }
        }
        """

        let detail = try SilverCodexAPI.decodeCharacterDetailEnvelope(from: Data(json.utf8), gameVersion: "1.0.1.5")
        XCTAssertEqual(detail.id, "1501")
        XCTAssertEqual(detail.summary.displayName, "灰姑娘")
        XCTAssertEqual(detail.summary.identityName, "亡命者")
        XCTAssertEqual(detail.abilities.count, 1)
        XCTAssertEqual(detail.abilities[0].nodes.first?.formattedValue, "+1.6%")
        XCTAssertEqual(detail.abilities[0].materials.count, 1)
        XCTAssertEqual(detail.abilities[0].materials[0].level, "通用")
        XCTAssertEqual(detail.abilities[0].materials[0].items.first?.name, "材料")
        XCTAssertEqual(detail.bio?.impressions, "洞悉真相的侦探 · 拯救我的“王子” · 改写结局之人")
        XCTAssertEqual(detail.preferrableGifts.first?.name, "永生花束")
    }

    func testGachaDecodeListPageHandlesPhpEmptyArrayErrorAndAmpersandURL() throws {
        // PHP error envelopes frequently serialize `"data": []` instead of null/object,
        // and may emit `"code"` as either an Int or a numeric String.
        let intCodeErr = #"{"code": 1001, "desc": "invalid_ticket", "data": []}"#
        XCTAssertThrowsError(try SilverGachaAPI.decodeListPage(from: Data(intCodeErr.utf8))) { error in
            XCTAssertEqual(
                error as? SilverGachaAPIError,
                .upstreamError("登录票据已失效，请在游戏内重新打开破幕记录。")
            )
        }

        let stringCodeErr = #"{"code": "1002", "desc": "gacha_login_expired", "data": []}"#
        XCTAssertThrowsError(try SilverGachaAPI.decodeListPage(from: Data(stringCodeErr.utf8))) { error in
            XCTAssertEqual(
                error as? SilverGachaAPIError,
                .upstreamError("登录已过期，请在游戏内重新打开破幕记录。")
            )
        }

        // Redirect URLs pasted from HTML/chats may carry `&amp;` entities.
        let escapedURL = "https://pd-release-cn-gacha.happyelement.com.cn/gacha/redirect?inapp=1&amp;pool_id=2001&amp;role_id=9001&amp;ticket=tk1&amp;timestamp=1797435994&amp;sign=sg1"
        let parsed = try XCTUnwrap(SilverGachaAPI.parseRedirectURL(escapedURL))
        XCTAssertEqual(parsed.poolId, 2001)
        XCTAssertEqual(parsed.roleId, "9001")
        XCTAssertEqual(parsed.timestamp, 1797435994)

        // Non-443 port or userinfo must be rejected by endpoint allowlist.
        XCTAssertNil(SilverGachaAPI.parseRedirectURL(
            "https://pd-release-cn-gacha.happyelement.com.cn:8443/gacha/redirect?pool_id=2001&role_id=9001&ticket=t&sign=s"
        ))
        XCTAssertNil(SilverGachaAPI.parseRedirectURL(
            "https://user:pass@pd-release-cn-gacha.happyelement.com.cn/gacha/redirect?pool_id=2001&role_id=9001&ticket=t&sign=s"
        ))
    }

    func testStorageCorruptPullsQuarantinedWithoutOverwrite() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("relay-silver-corrupt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let pullsFile = tmpDir.appendingPathComponent("pulls.json")
        let corruptPayload = "{broken-silver-pulls"
        try Data(corruptPayload.utf8).write(to: pullsFile)

        let storage = SilverStorage(directory: tmpDir)
        let incoming = SilverPullRecord(
            id: "r1:2001:2026-12-16 20:00:00:灰姑娘:1",
            roleId: "r1",
            poolId: 2001,
            poolTypeName: "限时剧目",
            itemTypeName: "角色",
            itemName: "灰姑娘",
            level: 4,
            pulledAt: "2026-12-16 20:00:00",
            seq: 1,
            occurrence: 1,
            importedAt: "2026-12-18T00:00:00Z"
        )

        do {
            _ = try await storage.mergePulls([incoming])
            XCTFail("Expected mergePulls to throw SilverStorageError.corruptedFile")
        } catch let err as SilverStorageError {
            guard case .corruptedFile(let fileName, let backupName) = err else {
                XCTFail("Unexpected SilverStorageError: \(err)")
                return
            }
            XCTAssertEqual(fileName, "pulls.json")
            XCTAssertTrue(backupName.hasPrefix("pulls.json.corrupt."))
            XCTAssertTrue(backupName.hasSuffix(".bak"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: pullsFile.path))

            let backupURL = tmpDir.appendingPathComponent(backupName)
            let backupText = try String(contentsOf: backupURL, encoding: .utf8)
            XCTAssertEqual(backupText, corruptPayload)
        }
    }
}
