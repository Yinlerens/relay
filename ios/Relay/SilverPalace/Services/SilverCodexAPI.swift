import Foundation

enum SilverCodexAPIError: LocalizedError, Sendable {
    case httpStatus(Int)
    case graphqlError(String)
    case decodeError(String)

    var errorDescription: String? {
        switch self {
        case .httpStatus(let code):
            return "白银之城资料库返回 HTTP \(code)。"
        case .graphqlError(let msg), .decodeError(let msg):
            return msg
        }
    }
}

/// Pure Swift client for the Silver Palace Chinese game database (`sp.everness.info` GraphQL, `locale=zh`).
enum SilverCodexAPI {
    private static let metaURL = URL(string: "https://sp.everness.info/api/meta?locale=zh")!
    private static let graphqlURL = URL(string: "https://sp.everness.info/api/graphql")!

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 45
        return URLSession(configuration: config)
    }()

    // MARK: - Meta / Version Check

    static func fetchGameVersion() async throws -> String {
        var req = URLRequest(url: metaURL)
        req.setValue("Relay/1.0", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw SilverCodexAPIError.httpStatus(http.statusCode)
        }
        struct MetaResp: Decodable {
            var game_version: String?
        }
        let decoded = try JSONDecoder().decode(MetaResp.self, from: data)
        return (decoded.game_version ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Full Catalog (Characters + Motives + Equipment Suits)

    static func fetchCatalog(knownVersion: String? = nil) async throws -> SilverCodexSnapshot {
        let version: String
        if let knownVersion, !knownVersion.isEmpty {
            version = knownVersion
        } else {
            version = (try? await fetchGameVersion()) ?? ""
        }

        let query = """
        {
          characters(locale: "zh", limit: 100, offset: 0) {
            id name title rarity elementName identityName tagName
            teamHeadIconUrl portraitUrl elementIconUrl identityIconUrl
          }
          motives(locale: "zh", limit: 200, offset: 0) {
            id name desc iconUrl portraitUrl artworkUrl rarity
            identityName identityIconUrl
            stats { id name iconUrl bShowPercent values }
            effect { name desc params { refine values } }
            breakthrough { level items { id name iconUrl rarity amount } }
          }
          equipmentSlots(locale: "zh") { id name iconUrl }
          equipments(locale: "zh", limit: 500, offset: 0) {
            id name rarity slotId slotName iconUrl desc
            suit {
              id name desc icon
              bonuses {
                pieceCount
                attributes { type name icon value bShowPercent }
              }
            }
          }
        }
        """

        let payload: CatalogGraphQLData = try await executeGraphQL(query: query)
        let characters = decodeCharacters(payload.characters ?? [])
        let motives = decodeMotives(payload.motives ?? [])
        let slots = (payload.equipmentSlots ?? []).map {
            SilverEquipmentSlot(
                id: $0.id,
                name: SilverStyle.cleanRichText($0.name ?? ""),
                iconUrl: SilverStyle.normalizeAssetURL($0.iconUrl)
            )
        }
        let suits = groupEquipmentSuits(payload.equipments ?? [])

        return SilverCodexSnapshot(
            gameVersion: version,
            fetchedAt: SharedDateFormatters.iso8601String(),
            characters: characters,
            motives: motives,
            equipmentSlots: slots,
            equipmentSuits: suits
        )
    }

    // MARK: - Single Character Full Detail (1-80 Stats, 5 Skills Lv1-20, Personas, Breakthroughs)

    static func fetchCharacterDetail(id: String, gameVersion: String = "") async throws -> SilverCharacterDetail {
        let query = """
        query($id: ID!) {
          character(id: $id, locale: "zh") {
            id name title rarity birthday
            elementName elementDesc elementIconUrl
            identityName identityDesc identityIconUrl
            tagName tagDesc
            teamHeadIconUrl portraitUrl
            stats { id name iconUrl bShowPercent values }
            abilities {
              type typeName name briefIntro intro iconUrl
              stats { id name bShowPercent values }
              nodes { id type name iconUrl value bShowPercent }
              materials { level items { id name iconUrl rarity amount } }
            }
            persona { id name desc iconUrl }
            breakthrough { level items { id name iconUrl rarity amount } }
            bio { description likes dislikes impressions }
            preferrableGifts(locale: "zh") { id name iconUrl rarity amount }
          }
        }
        """

        let payload: CharacterDetailGraphQLData = try await executeGraphQL(
            query: query,
            variables: ["id": id]
        )
        guard let raw = payload.character else {
            throw SilverCodexAPIError.decodeError("资料库未找到该角色详情（ID: \(id)）。")
        }
        return decodeCharacterDetail(raw, gameVersion: gameVersion)
    }

    // MARK: - GraphQL Transport

    private struct GraphQLRequestBody: Encodable {
        let query: String
        let variables: [String: String]?
    }

    private struct GraphQLErrorItem: Decodable {
        let message: String?
    }

    private struct GraphQLResponseEnvelope<T: Decodable>: Decodable {
        let data: T?
        let errors: [GraphQLErrorItem]?
    }

    private static func executeGraphQL<T: Decodable>(
        query: String,
        variables: [String: String]? = nil
    ) async throws -> T {
        var req = URLRequest(url: graphqlURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Relay/1.0", forHTTPHeaderField: "User-Agent")
        req.httpBody = try JSONEncoder().encode(GraphQLRequestBody(query: query, variables: variables))

        var lastError: Error?
        for attempt in 0..<2 {
            do {
                let (data, resp) = try await session.data(for: req)
                if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    if http.statusCode >= 500 && attempt == 0 {
                        try? await Task.sleep(for: .milliseconds(450))
                        continue
                    }
                    throw SilverCodexAPIError.httpStatus(http.statusCode)
                }

                let envelope = try JSONDecoder().decode(GraphQLResponseEnvelope<T>.self, from: data)
                if let firstErr = envelope.errors?.first?.message, !firstErr.isEmpty {
                    throw SilverCodexAPIError.graphqlError("资料库接口异常：\(firstErr)")
                }
                guard let payload = envelope.data else {
                    throw SilverCodexAPIError.decodeError("资料库返回数据为空。")
                }
                return payload
            } catch let apiErr as SilverCodexAPIError {
                throw apiErr
            } catch {
                lastError = error
                if attempt == 0 {
                    try? await Task.sleep(for: .milliseconds(450))
                    continue
                }
                throw error
            }
        }
        throw lastError ?? SilverCodexAPIError.decodeError("资料库请求失败，请稍后重试。")
    }

    // MARK: - Raw GraphQL DTOs & Mapping

    private struct RawStatCurve: Decodable {
        var id: String?
        var name: String?
        var iconUrl: String?
        var bShowPercent: Bool?
        var values: [SilverFlexString]?
    }

    private struct RawMaterialItem: Decodable {
        var id: String?
        var name: String?
        var iconUrl: String?
        var rarity: Int?
        var amount: Int?
    }

    private struct RawStageMaterials: Decodable {
        var level: String?
        var items: [RawMaterialItem]?
    }

    private struct RawSkillStat: Decodable {
        var id: String?
        var name: String?
        var bShowPercent: Bool?
        var values: [SilverFlexString]?
    }

    private struct RawSkillNode: Decodable {
        var id: String?
        var type: String?
        var name: String?
        var iconUrl: String?
        var value: Double?
        var bShowPercent: Bool?
    }

    private struct RawAbility: Decodable {
        var type: String?
        var typeName: String?
        var name: String?
        var briefIntro: String?
        var intro: String?
        var iconUrl: String?
        var stats: [RawSkillStat]?
        var nodes: [RawSkillNode]?
        var materials: [RawStageMaterials]?
    }

    private struct RawPersona: Decodable {
        var id: String?
        var name: String?
        var desc: String?
        var iconUrl: String?
    }

    private struct RawBio: Decodable {
        var description: String?
        var likes: String?
        var dislikes: String?
        var impressions: [SilverFlexString]?

        private enum CodingKeys: String, CodingKey {
            case description, likes, dislikes, impressions
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            description = try? c.decodeIfPresent(String.self, forKey: .description)
            likes = try? c.decodeIfPresent(String.self, forKey: .likes)
            dislikes = try? c.decodeIfPresent(String.self, forKey: .dislikes)
            if let arr = try? c.decodeIfPresent([SilverFlexString].self, forKey: .impressions) {
                impressions = arr
            } else if let single = try? c.decodeIfPresent(String.self, forKey: .impressions), !single.isEmpty {
                impressions = [SilverFlexString(single)]
            } else {
                impressions = nil
            }
        }
    }

    private struct RawCharacterSummary: Decodable {
        var id: String
        var name: String?
        var title: String?
        var rarity: Int?
        var elementName: String?
        var identityName: String?
        var tagName: String?
        var teamHeadIconUrl: String?
        var portraitUrl: String?
        var elementIconUrl: String?
        var identityIconUrl: String?
    }

    private struct RawCharacterDetail: Decodable {
        var id: String
        var name: String?
        var title: String?
        var rarity: Int?
        var birthday: String?
        var elementName: String?
        var elementDesc: String?
        var elementIconUrl: String?
        var identityName: String?
        var identityDesc: String?
        var identityIconUrl: String?
        var tagName: String?
        var tagDesc: String?
        var teamHeadIconUrl: String?
        var portraitUrl: String?
        var stats: [RawStatCurve]?
        var abilities: [RawAbility]?
        var persona: [RawPersona]?
        var breakthrough: [RawStageMaterials]?
        var bio: RawBio?
        var preferrableGifts: [RawMaterialItem]?
    }

    private struct RawMotiveParams: Decodable {
        var refine: Int?
        var values: [SilverFlexString]?
    }

    private struct RawMotiveEffect: Decodable {
        var name: String?
        var desc: String?
        var params: [RawMotiveParams]?
    }

    private struct RawMotive: Decodable {
        var id: String
        var name: String?
        var desc: String?
        var iconUrl: String?
        var portraitUrl: String?
        var artworkUrl: String?
        var rarity: Int?
        var identityName: String?
        var identityIconUrl: String?
        var stats: [RawStatCurve]?
        var effect: RawMotiveEffect?
        var breakthrough: [RawStageMaterials]?
    }

    private struct RawEquipmentSlot: Decodable {
        var id: String
        var name: String?
        var iconUrl: String?
    }

    private struct RawSuitBonusAttr: Decodable {
        var type: String?
        var name: String?
        var icon: String?
        var value: Double?
        var bShowPercent: Bool?
    }

    private struct RawSuitBonus: Decodable {
        var pieceCount: Int?
        var attributes: [RawSuitBonusAttr]?
    }

    private struct RawEquipmentSuit: Decodable {
        var id: String?
        var name: String?
        var desc: String?
        var icon: String?
        var bonuses: [RawSuitBonus]?
    }

    private struct RawEquipment: Decodable {
        var id: String
        var name: String?
        var rarity: Int?
        var slotId: Int?
        var slotName: String?
        var iconUrl: String?
        var desc: String?
        var suit: RawEquipmentSuit?
    }

    private struct CatalogGraphQLData: Decodable {
        var characters: [RawCharacterSummary]?
        var motives: [RawMotive]?
        var equipmentSlots: [RawEquipmentSlot]?
        var equipments: [RawEquipment]?
    }

    private struct CharacterDetailGraphQLData: Decodable {
        var character: RawCharacterDetail?
    }

    private static func mapMaterial(_ raw: RawMaterialItem) -> SilverMaterialItem {
        SilverMaterialItem(
            id: raw.id ?? UUID().uuidString,
            name: SilverStyle.cleanRichText(raw.name ?? ""),
            iconUrl: SilverStyle.normalizeAssetURL(raw.iconUrl),
            rarity: raw.rarity ?? 0,
            amount: raw.amount ?? 1
        )
    }

    private static func mapStages(_ rawStages: [RawStageMaterials]?) -> [SilverStageMaterials] {
        (rawStages ?? []).compactMap { stage in
            let level = (stage.level ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let items = (stage.items ?? []).map(mapMaterial).filter { !$0.name.isEmpty }
            guard !level.isEmpty, !items.isEmpty else { return nil }
            return SilverStageMaterials(level: level, items: items)
        }
    }

    private static func mapStats(_ rawStats: [RawStatCurve]?) -> [SilverStatCurve] {
        (rawStats ?? []).compactMap { stat in
            let name = SilverStyle.cleanRichText(stat.name ?? "")
            let values = (stat.values ?? []).map(\.value)
            guard !name.isEmpty, !values.isEmpty else { return nil }
            return SilverStatCurve(
                statId: stat.id ?? name,
                name: name,
                iconUrl: SilverStyle.normalizeAssetURL(stat.iconUrl),
                bShowPercent: stat.bShowPercent ?? false,
                values: values
            )
        }
    }

    private static func decodeCharacters(_ rawList: [RawCharacterSummary]) -> [SilverCharacterSummary] {
        rawList.map { raw in
            let cleanTitle = SilverStyle.cleanRichText(raw.title ?? "")
            let displayName = SilverStyle.resolveCharacterDisplayName(
                name: raw.name ?? "",
                title: cleanTitle
            )
            return SilverCharacterSummary(
                id: raw.id,
                rawName: raw.name ?? "",
                title: cleanTitle,
                displayName: displayName,
                rarity: raw.rarity ?? 4,
                elementName: SilverStyle.cleanRichText(raw.elementName ?? ""),
                identityName: SilverStyle.cleanIdentityName(raw.identityName ?? ""),
                tagName: SilverStyle.cleanRichText(raw.tagName ?? ""),
                teamHeadIconUrl: SilverStyle.normalizeAssetURL(raw.teamHeadIconUrl),
                portraitUrl: SilverStyle.normalizeAssetURL(raw.portraitUrl),
                elementIconUrl: SilverStyle.normalizeAssetURL(raw.elementIconUrl),
                identityIconUrl: SilverStyle.normalizeAssetURL(raw.identityIconUrl)
            )
        }.sorted { lhs, rhs in
            if lhs.rarity != rhs.rarity { return lhs.rarity > rhs.rarity }
            return lhs.id < rhs.id
        }
    }

    static func decodeCharacterDetailEnvelope(from data: Data, gameVersion: String = "") throws -> SilverCharacterDetail {
        let envelope = try JSONDecoder().decode(GraphQLResponseEnvelope<CharacterDetailGraphQLData>.self, from: data)
        if let firstErr = envelope.errors?.first?.message, !firstErr.isEmpty {
            throw SilverCodexAPIError.graphqlError("资料库接口异常：\(firstErr)")
        }
        guard let raw = envelope.data?.character else {
            throw SilverCodexAPIError.decodeError("资料库返回角色详情为空。")
        }
        return decodeCharacterDetail(raw, gameVersion: gameVersion)
    }

    private static func decodeCharacterDetail(_ raw: RawCharacterDetail, gameVersion: String) -> SilverCharacterDetail {
        let cleanTitle = SilverStyle.cleanRichText(raw.title ?? "")
        let displayName = SilverStyle.resolveCharacterDisplayName(
            name: raw.name ?? "",
            title: cleanTitle
        )
        let summary = SilverCharacterSummary(
            id: raw.id,
            rawName: raw.name ?? "",
            title: cleanTitle,
            displayName: displayName,
            rarity: raw.rarity ?? 4,
            elementName: SilverStyle.cleanRichText(raw.elementName ?? ""),
            identityName: SilverStyle.cleanIdentityName(raw.identityName ?? ""),
            tagName: SilverStyle.cleanRichText(raw.tagName ?? ""),
            teamHeadIconUrl: SilverStyle.normalizeAssetURL(raw.teamHeadIconUrl),
            portraitUrl: SilverStyle.normalizeAssetURL(raw.portraitUrl),
            elementIconUrl: SilverStyle.normalizeAssetURL(raw.elementIconUrl),
            identityIconUrl: SilverStyle.normalizeAssetURL(raw.identityIconUrl)
        )

        let abilities: [SilverAbility] = (raw.abilities ?? []).map { ab in
            let stats = (ab.stats ?? []).compactMap { st -> SilverSkillStat? in
                let name = SilverStyle.cleanRichText(st.name ?? "")
                let values = (st.values ?? []).map(\.value)
                guard !name.isEmpty, !values.isEmpty else { return nil }
                return SilverSkillStat(
                    statId: st.id ?? name,
                    name: name,
                    bShowPercent: st.bShowPercent ?? false,
                    values: values
                )
            }
            let nodes = (ab.nodes ?? []).compactMap { node -> SilverSkillNode? in
                let name = SilverStyle.cleanRichText(node.name ?? "")
                guard !name.isEmpty else { return nil }
                return SilverSkillNode(
                    id: node.id ?? name,
                    type: node.type ?? "",
                    name: name,
                    iconUrl: SilverStyle.normalizeAssetURL(node.iconUrl),
                    value: node.value,
                    bShowPercent: node.bShowPercent ?? false
                )
            }
            return SilverAbility(
                type: ab.type ?? "",
                typeName: SilverStyle.cleanRichText(ab.typeName ?? "技能"),
                name: SilverStyle.cleanRichText(ab.name ?? ""),
                briefIntro: SilverStyle.cleanRichText(ab.briefIntro ?? ""),
                intro: SilverStyle.cleanRichText(ab.intro ?? ""),
                iconUrl: SilverStyle.normalizeAssetURL(ab.iconUrl),
                stats: stats,
                nodes: nodes,
                materials: mapStages(ab.materials)
            )
        }

        let personas: [SilverPersona] = (raw.persona ?? []).enumerated().map { idx, p in
            SilverPersona(
                id: p.id ?? "\(idx + 1)",
                stage: idx + 1,
                name: SilverStyle.cleanRichText(p.name ?? "潜能 \(idx + 1)"),
                desc: SilverStyle.cleanRichText(p.desc ?? ""),
                iconUrl: SilverStyle.normalizeAssetURL(p.iconUrl)
            )
        }

        let bio: SilverCharacterBio? = raw.bio.map {
            let impText = ($0.impressions ?? [])
                .map { SilverStyle.cleanRichText($0.value) }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            return SilverCharacterBio(
                description: SilverStyle.cleanRichText($0.description ?? ""),
                likes: SilverStyle.cleanRichText($0.likes ?? ""),
                dislikes: SilverStyle.cleanRichText($0.dislikes ?? ""),
                impressions: impText
            )
        }

        return SilverCharacterDetail(
            summary: summary,
            birthday: SilverStyle.cleanRichText(raw.birthday ?? ""),
            elementDesc: SilverStyle.cleanRichText(raw.elementDesc ?? ""),
            identityDesc: SilverStyle.cleanRichText(raw.identityDesc ?? ""),
            tagDesc: SilverStyle.cleanRichText(raw.tagDesc ?? ""),
            stats: mapStats(raw.stats),
            abilities: abilities,
            personas: personas,
            breakthroughs: mapStages(raw.breakthrough),
            bio: bio,
            preferrableGifts: (raw.preferrableGifts ?? []).map(mapMaterial).filter { !$0.name.isEmpty },
            gameVersion: gameVersion
        )
    }

    private static func decodeMotives(_ rawList: [RawMotive]) -> [SilverMotive] {
        rawList.map { raw in
            let effect: SilverMotiveEffect? = raw.effect.flatMap { ef in
                let name = SilverStyle.cleanRichText(ef.name ?? "")
                let desc = SilverStyle.cleanRichText(ef.desc ?? "")
                guard !name.isEmpty || !desc.isEmpty else { return nil }
                let params = (ef.params ?? []).compactMap { p -> SilverMotiveRefineParams? in
                    guard let refine = p.refine else { return nil }
                    return SilverMotiveRefineParams(refine: refine, values: (p.values ?? []).map(\.value))
                }.sorted { $0.refine < $1.refine }
                return SilverMotiveEffect(name: name, desc: desc, params: params)
            }
            return SilverMotive(
                id: raw.id,
                name: SilverStyle.cleanRichText(raw.name ?? ""),
                desc: SilverStyle.cleanRichText(raw.desc ?? ""),
                iconUrl: SilverStyle.normalizeAssetURL(raw.iconUrl),
                portraitUrl: SilverStyle.normalizeAssetURL(raw.portraitUrl),
                artworkUrl: SilverStyle.normalizeAssetURL(raw.artworkUrl),
                rarity: raw.rarity ?? 3,
                identityName: SilverStyle.cleanIdentityName(raw.identityName ?? ""),
                identityIconUrl: SilverStyle.normalizeAssetURL(raw.identityIconUrl),
                stats: mapStats(raw.stats),
                effect: effect,
                breakthroughs: mapStages(raw.breakthrough)
            )
        }.sorted { lhs, rhs in
            if lhs.rarity != rhs.rarity { return lhs.rarity > rhs.rarity }
            return lhs.id < rhs.id
        }
    }

    /// Groups equipment items by `suit.id`, keeping the highest-rarity representative per slot.
    private static func groupEquipmentSuits(_ rawList: [RawEquipment]) -> [SilverEquipmentSuit] {
        struct SuitAccumulator {
            var id: String
            var name: String
            var desc: String
            var iconUrl: String
            var bonuses: [SilverSuitBonus]
            var bestPieceBySlot: [Int: SilverEquipmentPiece]
        }

        var map: [String: SuitAccumulator] = [:]
        for item in rawList {
            guard let suit = item.suit,
                  let sid = suit.id?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !sid.isEmpty else { continue }
            let slotId = item.slotId ?? 0
            let piece = SilverEquipmentPiece(
                id: item.id,
                name: SilverStyle.cleanRichText(item.name ?? ""),
                rarity: item.rarity ?? 1,
                slotId: slotId,
                slotName: SilverStyle.cleanRichText(item.slotName ?? ""),
                iconUrl: SilverStyle.normalizeAssetURL(item.iconUrl),
                desc: SilverStyle.cleanRichText(item.desc ?? "")
            )

            let bonuses: [SilverSuitBonus] = (suit.bonuses ?? []).compactMap { b in
                guard let count = b.pieceCount else { return nil }
                let attrs = (b.attributes ?? []).compactMap { a -> SilverSuitBonusAttr? in
                    let name = SilverStyle.cleanRichText(a.name ?? "")
                    guard !name.isEmpty, let value = a.value else { return nil }
                    return SilverSuitBonusAttr(
                        type: a.type ?? name,
                        name: name,
                        iconUrl: SilverStyle.normalizeAssetURL(a.icon),
                        value: value,
                        bShowPercent: a.bShowPercent ?? false
                    )
                }
                guard !attrs.isEmpty else { return nil }
                return SilverSuitBonus(pieceCount: count, attributes: attrs)
            }.sorted { $0.pieceCount < $1.pieceCount }

            if var acc = map[sid] {
                if acc.bonuses.count < bonuses.count {
                    acc.bonuses = bonuses
                }
                if let existing = acc.bestPieceBySlot[slotId] {
                    if piece.rarity > existing.rarity {
                        acc.bestPieceBySlot[slotId] = piece
                    }
                } else {
                    acc.bestPieceBySlot[slotId] = piece
                }
                map[sid] = acc
            } else {
                map[sid] = SuitAccumulator(
                    id: sid,
                    name: SilverStyle.cleanRichText(suit.name ?? ""),
                    desc: SilverStyle.cleanRichText(suit.desc ?? ""),
                    iconUrl: SilverStyle.normalizeAssetURL(suit.icon),
                    bonuses: bonuses,
                    bestPieceBySlot: [slotId: piece]
                )
            }
        }

        return map.values.map { acc in
            let pieces = acc.bestPieceBySlot.values.sorted { $0.slotId < $1.slotId }
            let heroIcon = !acc.iconUrl.isEmpty ? acc.iconUrl : (pieces.first?.iconUrl ?? "")
            return SilverEquipmentSuit(
                id: acc.id,
                name: acc.name,
                desc: acc.desc,
                iconUrl: heroIcon,
                bonuses: acc.bonuses,
                pieces: pieces
            )
        }.sorted { lhs, rhs in
            if let li = Int(lhs.id), let ri = Int(rhs.id) { return li < ri }
            return lhs.id < rhs.id
        }
    }
}
