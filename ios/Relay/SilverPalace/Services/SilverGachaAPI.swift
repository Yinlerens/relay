import Foundation

enum SilverGachaAPIError: LocalizedError, Equatable, Sendable {
    case invalidURL(String)
    case httpStatus(Int)
    case upstreamError(String)
    case decodeError(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let msg), .upstreamError(let msg), .decodeError(let msg):
            return msg
        case .httpStatus(let code):
            return "官方破幕记录接口返回 HTTP \(code)。"
        }
    }
}

struct SilverRedirectTarget: Equatable, Sendable {
    var url: URL
    var poolId: Int
    var roleId: String
    var timestamp: Int
}

/// Pure Swift direct client for Silver Palace's official CEF3 gacha history API
/// (`https://pd-release-cn-gacha.happyelement.com.cn/gacha/redirect` -> `/server/index.php/gacha/get_list`).
enum SilverGachaAPI {
    private static let allowedHostSuffixes = [
        "happyelement.com.cn",
        "happyelement.com",
        "elementagames.com",
        "leyuansu.com",
        "silverpalacegame.com",
    ]

    private static let maxPages = 500

    private static let errorMessages: [String: String] = [
        "invalid_lang": "语言参数有误，请在游戏内重新打开破幕记录。",
        "invalid_params": "链接参数不完整，请在游戏内重新打开破幕记录。",
        "invalid_sign": "链接签名无效，请在游戏内重新打开对应卡池的破幕记录。",
        "invalid_time": "链接已超时，请在游戏内重新打开破幕记录后立即抓取。",
        "invalid_ticket": "登录票据已失效，请在游戏内重新打开破幕记录。",
        "gacha_login_expired": "登录已过期，请在游戏内重新打开破幕记录。",
        "network_busy": "官方破幕记录接口繁忙，请稍后再试。",
        "query_failed": "破幕记录查询失败，请在游戏内重新打开破幕记录。",
    ]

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

    static func isAllowedHost(_ host: String) -> Bool {
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !normalized.isEmpty else { return false }
        return allowedHostSuffixes.contains { suffix in
            normalized == suffix || normalized.hasSuffix(".\(suffix)")
        }
    }

    static func isAllowedEndpoint(_ url: URL) -> Bool {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              comps.scheme?.lowercased() == "https",
              comps.user == nil,
              comps.password == nil,
              comps.port == nil || comps.port == 443,
              let host = comps.host,
              isAllowedHost(host) else {
            return false
        }
        return true
    }

    static func parseRedirectURL(_ raw: String) -> SilverRedirectTarget? {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,;\"'<>()[]"))
            .replacingOccurrences(of: "&amp;", with: "&")
        guard let url = URL(string: cleaned),
              isAllowedEndpoint(url),
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              comps.path.contains("/gacha/redirect") else {
            return nil
        }

        let items = comps.queryItems ?? []
        func param(_ name: String) -> String {
            items.first(where: { $0.name == name })?.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }

        guard let poolId = Int(param("pool_id")), poolId > 0,
              !param("ticket").isEmpty,
              !param("sign").isEmpty else {
            return nil
        }

        let roleId = {
            let r = param("role_id")
            if !r.isEmpty { return r }
            let u = param("user_id")
            return u.isEmpty ? "default" : u
        }()
        let timestamp = Int(param("timestamp")) ?? 0

        return SilverRedirectTarget(url: url, poolId: poolId, roleId: roleId, timestamp: timestamp)
    }

    /// Extracts one or more official `/gacha/redirect?...` URLs from pasted text (single URL or `cef3.log` excerpt),
    /// keeping the newest URL per `(roleId, poolId)`.
    static func extractRedirectTargets(from rawText: String) -> [SilverRedirectTarget] {
        guard let regex = try? NSRegularExpression(
            pattern: #"https://[a-zA-Z0-9.-]+/gacha/redirect\?[^\s"'<>)\]]+"#,
            options: []
        ) else {
            return []
        }

        let ns = rawText as NSString
        let matches = regex.matches(in: rawText, range: NSRange(location: 0, length: ns.length))
        var bestByKey: [String: SilverRedirectTarget] = [:]

        for match in matches {
            let candidate = ns.substring(with: match.range)
            guard let target = parseRedirectURL(candidate) else { continue }
            let key = "\(target.roleId)::\(target.poolId)"
            if let existing = bestByKey[key] {
                if target.timestamp >= existing.timestamp {
                    bestByKey[key] = target
                }
            } else {
                bestByKey[key] = target
            }
        }

        return bestByKey.values.sorted {
            if $0.timestamp != $1.timestamp { return $0.timestamp > $1.timestamp }
            return $0.poolId < $1.poolId
        }
    }

    static func extractPageSession(html: String, finalURL: URL) throws -> (accessToken: String, listURL: URL) {
        if let comps = URLComponents(url: finalURL, resolvingAgainstBaseURL: false),
           let resultCode = comps.queryItems?.first(where: { $0.name == "result" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !resultCode.isEmpty,
           resultCode != "success" {
            let message = errorMessages[resultCode] ?? "破幕记录验证失败（\(resultCode)）。"
            throw SilverGachaAPIError.upstreamError(message)
        }

        let token = firstCapture(
            in: html,
            pattern: #"window\.GACHA_ACCESS_TOKEN\s*=\s*["']([^"']*)["']"#
        )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !token.isEmpty else {
            throw SilverGachaAPIError.upstreamError("破幕链接已失效或未返回访问令牌，请在游戏内重新打开该卡池的破幕记录。")
        }

        let listPath = firstCapture(
            in: html,
            pattern: #"window\.GACHA_LIST_URL\s*=\s*["']([^"']*)["']"#
        )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "/server/index.php/gacha/get_list"

        guard let listURL = URL(string: listPath, relativeTo: finalURL)?.absoluteURL,
              isAllowedEndpoint(listURL) else {
            throw SilverGachaAPIError.invalidURL("破幕记录列表地址不在官方域名白名单内。")
        }

        return (token, listURL)
    }

    struct RawLogRow: Decodable, Sendable {
        var id: SilverFlexString? = nil
        var record_id: SilverFlexString? = nil
        var log_id: SilverFlexString? = nil
        var item_type_name: String? = nil
        var item_name: String? = nil
        var pool_type_name: String? = nil
        var date: String? = nil
        var level: SilverFlexString? = nil
    }

    private struct RawListData: Decodable {
        var total_page: SilverFlexString?
        var next_cursor: SilverFlexString?
        var log_data: [RawLogRow]?

        private enum CodingKeys: String, CodingKey {
            case total_page, next_cursor, log_data
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            total_page = try? c.decodeIfPresent(SilverFlexString.self, forKey: .total_page)
            next_cursor = try? c.decodeIfPresent(SilverFlexString.self, forKey: .next_cursor)
            log_data = c.flexArray(RawLogRow.self, .log_data)
        }
    }

    /// Resilient envelope decoder tolerating PHP error shapes such as `"data": []` and string `"code"`.
    private struct RawListEnvelope: Decodable {
        var code: Int?
        var desc: String?
        var message: String?
        var data: RawListData?

        private enum CodingKeys: String, CodingKey {
            case code, desc, message, data
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if c.contains(.code) {
                if let i = try? c.decodeIfPresent(Int.self, forKey: .code) {
                    code = i
                } else if let s = try? c.decodeIfPresent(String.self, forKey: .code),
                          let parsed = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    code = parsed
                } else {
                    code = nil
                }
            } else {
                code = nil
            }
            let rawDesc = c.flexString(.desc)
            desc = rawDesc.isEmpty ? nil : rawDesc
            let rawMsg = c.flexString(.message)
            message = rawMsg.isEmpty ? nil : rawMsg
            // PHP `json_encode([])` emits `[]` for empty error payloads; treat non-object `data` as `nil`
            // so friendly error keys (`invalid_ticket`, `gacha_login_expired`, etc.) surface cleanly.
            data = try? c.decodeIfPresent(RawListData.self, forKey: .data)
        }
    }

    /// Decodes a single `/gacha/get_list` JSON envelope and maps upstream error keys to user-facing messages.
    static func decodeListPage(from data: Data) throws -> (totalPages: Int?, nextCursor: String, rows: [RawLogRow]) {
        let envelope: RawListEnvelope
        do {
            envelope = try JSONDecoder().decode(RawListEnvelope.self, from: data)
        } catch {
            throw SilverGachaAPIError.decodeError("破幕记录接口返回了无法解析的数据。")
        }

        guard envelope.code == 0, let payload = envelope.data else {
            let rawKey = (envelope.desc ?? envelope.message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let friendly = errorMessages[rawKey] ?? (rawKey.isEmpty ? "破幕记录接口返回异常。" : rawKey)
            throw SilverGachaAPIError.upstreamError(friendly)
        }

        let parsedTotal = Int((payload.total_page?.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        let totalPages = (parsedTotal ?? 0) > 0 ? parsedTotal : nil
        let nextCursor = (payload.next_cursor?.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (totalPages, nextCursor, payload.log_data ?? [])
    }

    /// Mirrors server-side `normalizeSilverRawRows` so PC node scans and iOS direct imports produce identical IDs.
    static func normalizeRawRows(
        _ rowsNewestFirst: [RawLogRow],
        roleId: String,
        poolId: Int,
        importedAt: String = SharedDateFormatters.iso8601String()
    ) -> [SilverPullRecord] {
        let cleanRole = roleId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "default" : roleId.trimmingCharacters(in: .whitespacesAndNewlines)
        let chronological = rowsNewestFirst.reversed()

        var seqByDate: [String: Int] = [:]
        var occByDateAndItem: [String: Int] = [:]
        var out: [SilverPullRecord] = []
        out.reserveCapacity(rowsNewestFirst.count)

        for row in chronological {
            let itemName = (row.item_name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let pulledAt = (row.date ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !itemName.isEmpty, !pulledAt.isEmpty else { continue }

            let seq = (seqByDate[pulledAt] ?? 0) + 1
            seqByDate[pulledAt] = seq

            let occKey = "\(pulledAt)\0\(itemName)"
            let occurrence = (occByDateAndItem[occKey] ?? 0) + 1
            occByDateAndItem[occKey] = occurrence

            let explicitId = [row.id?.value, row.record_id?.value, row.log_id?.value]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty })

            let recordId = explicitId.map { "\(cleanRole):\(poolId):\($0)" }
                ?? "\(cleanRole):\(poolId):\(pulledAt):\(itemName):\(occurrence)"

            let level = min(10, max(0, Int(row.level?.value ?? "0") ?? 0))
            let poolName = {
                let raw = (row.pool_type_name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return raw.isEmpty ? SilverPoolRule.rule(for: poolId).title : raw
            }()

            out.append(
                SilverPullRecord(
                    id: recordId,
                    roleId: cleanRole,
                    poolId: poolId,
                    poolTypeName: poolName,
                    itemTypeName: (row.item_type_name ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                    itemName: itemName,
                    level: level,
                    pulledAt: pulledAt,
                    seq: seq,
                    occurrence: occurrence,
                    importedAt: importedAt
                )
            )
        }

        return Array(out.reversed())
    }

    static func fetchPoolPulls(for target: SilverRedirectTarget) async throws -> [SilverPullRecord] {
        var pageReq = URLRequest(url: target.url)
        pageReq.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148",
            forHTTPHeaderField: "User-Agent"
        )
        pageReq.setValue("text/html,application/xhtml+xml,*/*;q=0.8", forHTTPHeaderField: "Accept")

        let (htmlData, resp) = try await session.data(for: pageReq)
        guard let http = resp as? HTTPURLResponse else {
            throw SilverGachaAPIError.decodeError("未收到有效的 HTTP 响应。")
        }
        guard (200...299).contains(http.statusCode) else {
            throw SilverGachaAPIError.httpStatus(http.statusCode)
        }
        guard let finalURL = http.url, isAllowedEndpoint(finalURL) else {
            throw SilverGachaAPIError.invalidURL("破幕记录重定向目标不在官方域名白名单内。")
        }

        let html = String(data: htmlData, encoding: .utf8) ?? ""
        let (accessToken, listEndpoint) = try extractPageSession(html: html, finalURL: finalURL)

        var allRows: [RawLogRow] = []
        var page = 1
        var totalPages: Int? = nil
        var cursor = ""
        var seenCursors: Set<String> = []

        while page <= maxPages {
            try Task.checkCancellation()
            if let knownTotal = totalPages, page > knownTotal {
                break
            }
            guard var comps = URLComponents(url: listEndpoint, resolvingAgainstBaseURL: false) else {
                throw SilverGachaAPIError.invalidURL("无法构造分页查询地址。")
            }
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            comps.queryItems = [
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "cursor", value: cursor),
                URLQueryItem(name: "t", value: String(nowMs)),
            ]
            guard let reqURL = comps.url else { break }

            var apiReq = URLRequest(url: reqURL)
            apiReq.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            apiReq.setValue("application/json", forHTTPHeaderField: "Accept")

            let (apiData, apiResp) = try await session.data(for: apiReq)
            if let apiHttp = apiResp as? HTTPURLResponse {
                guard (200...299).contains(apiHttp.statusCode) else {
                    throw SilverGachaAPIError.httpStatus(apiHttp.statusCode)
                }
                if let respURL = apiHttp.url, !isAllowedEndpoint(respURL) {
                    throw SilverGachaAPIError.invalidURL("破幕记录接口重定向目标不在官方域名白名单内。")
                }
            }

            let decodedPage = try decodeListPage(from: apiData)
            if page == 1, let parsedTotal = decodedPage.totalPages {
                totalPages = parsedTotal
            }
            allRows.append(contentsOf: decodedPage.rows)
            if decodedPage.rows.isEmpty {
                break
            }
            if let knownTotal = totalPages, page >= knownTotal {
                break
            }

            let nextCursor = decodedPage.nextCursor
            if totalPages == nil && nextCursor.isEmpty {
                break
            }
            if !nextCursor.isEmpty {
                if seenCursors.contains(nextCursor) { break }
                seenCursors.insert(nextCursor)
            }
            cursor = nextCursor
            page += 1
            try await Task.sleep(for: .milliseconds(80))
        }

        return normalizeRawRows(allRows, roleId: target.roleId, poolId: target.poolId)
    }

    private static func firstCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1 else {
            return nil
        }
        return ns.substring(with: match.range(at: 1))
    }
}
