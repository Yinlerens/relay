import CryptoKit
import Foundation

enum ZzzAPIError: LocalizedError, Equatable, Sendable {
    case riskControl1034
    case cookieExpired
    case noBoundRole
    case upstream(code: Int, message: String)
    case invalidResponse
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .riskControl1034:
            return "触发米游社风控验证 (1034)，请打开米游社 App 访问一次绝区零战绩页后再刷新。"
        case .cookieExpired:
            return "米游社登录凭证已过期或无效，请重新登录。"
        case .noBoundRole:
            return "当前账号未绑定绝区零角色，请先在米游社绑定游戏角色。"
        case .upstream(let code, let message):
            let tail = message.isEmpty ? "请求失败" : message
            return "米游社接口返回错误 (\(code))：\(tail)"
        case .invalidResponse:
            return "米游社响应格式无效。"
        case .transport(let detail):
            return "网络请求失败：\(detail)"
        }
    }
}

/// Pure Swift client for Miyoushe / HoYoLAB Zenless Zone Zero game record endpoints.
enum ZzzMiyousheAPI {
    static let mysVersion = "2.102.1"
    static let ds2Salt = "xV8v4Qu54lUKrEYFZkJhB8cuOh9Asafs"
    static let osDsSalt = "6cqshh5dhw73bzxn20oexa9k516chk7s"

    static let cnRecordBase = "https://api-takumi-record.mihoyo.com/event/game_record_zzz/api/zzz"
    static let osRecordBase = "https://sg-act-nap-api.hoyolab.com/event/game_record_zzz/api/zzz"
    static let cnBindURL = "https://api-takumi.mihoyo.com/binding/api/getUserGameRolesByCookie?game_biz=nap_cn"
    static let osBindURL = "https://api-os-takumi.mihoyo.com/binding/api/getUserGameRolesByCookie?game_biz=nap_global"
    static let deviceFpURL = "https://public-data-api.mihoyo.com/device-fp/api/getFp"

    static let cnUserAgent =
        "Mozilla/5.0 (Linux; Android 13; PHK110 Build/SKQ1.221119.001; wv) "
        + "AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 "
        + "Chrome/126.0.6478.133 Mobile Safari/537.36 miHoYoBBS/\(mysVersion)"

    // MARK: - Helpers

    static func sanitizeCookie(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.lowercased().hasPrefix("cookie:") {
            cleaned = String(cleaned.dropFirst(7))
        }
        let segments = cleaned
            .replacingOccurrences(of: "\r", with: ";")
            .replacingOccurrences(of: "\n", with: ";")
            .split(separator: ";")

        var seen: Set<String> = []
        var pairs: [String] = []
        for seg in segments {
            let part = seg.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eq = part.firstIndex(of: "=") else { continue }
            let key = String(part[..<eq]).trimmingCharacters(in: .whitespaces)
            let val = String(part[part.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, !val.isEmpty, !seen.contains(key) else { continue }
            seen.insert(key)
            pairs.append("\(key)=\(val)")
        }
        return pairs.joined(separator: "; ")
    }

    static func extractCookieValue(named keys: [String], from cookie: String) -> String {
        var map: [String: String] = [:]
        for seg in cookie.split(separator: ";") {
            let part = seg.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eq = part.firstIndex(of: "=") else { continue }
            let k = String(part[..<eq]).trimmingCharacters(in: .whitespaces)
            let v = String(part[part.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { map[k] = v }
        }
        for key in keys {
            if let val = map[key], !val.isEmpty {
                return val
            }
        }
        return ""
    }

    static func extractAccountId(from cookie: String) -> String {
        extractCookieValue(
            named: ["ltuid_v2", "account_id_v2", "ltuid", "account_id", "stuid"],
            from: cookie
        )
    }

    static func detectRegion(uid: String) -> String {
        let trimmed = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count < 10 {
            return "prod_gf_cn"
        }
        let prefix = String(trimmed.prefix(2))
        switch prefix {
        case "10": return "prod_gf_us"
        case "13": return "prod_gf_jp"
        case "15": return "prod_gf_eu"
        case "17": return "prod_gf_sg"
        default: return "prod_gf_jp"
        }
    }

    static func isOverseasUID(_ uid: String) -> Bool {
        uid.trimmingCharacters(in: .whitespacesAndNewlines).count >= 10
    }

    static func md5Hex(_ input: String) -> String {
        Insecure.MD5.hash(data: Data(input.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    static func computeDS2(
        query: String,
        body: String = "",
        timestamp: Int? = nil,
        randomInt: Int? = nil
    ) -> String {
        let t = timestamp ?? Int(Date().timeIntervalSince1970)
        let r = randomInt ?? Int.random(in: 100_000...200_000)
        let sign = md5Hex("salt=\(ds2Salt)&t=\(t)&r=\(r)&b=\(body)&q=\(query)")
        return "\(t),\(r),\(sign)"
    }

    static func computeOSDS(timestamp: Int? = nil, randomTag: String? = nil) -> String {
        let t = timestamp ?? Int(Date().timeIntervalSince1970)
        let letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
        let r = randomTag ?? String((0..<6).compactMap { _ in letters.randomElement() })
        let sign = md5Hex("salt=\(osDsSalt)&t=\(t)&r=\(r)")
        return "\(t),\(r),\(sign)"
    }

    // MARK: - Device Fingerprint

    static func fetchDeviceFp(deviceId: String) async -> String {
        let fallbackFp = String(md5Hex("zzz-fp:\(deviceId)").prefix(13))
        guard let url = URL(string: deviceFpURL) else { return fallbackFp }

        let seedId = UUID().uuidString.lowercased()
        let seedTime = String(Int(Date().timeIntervalSince1970 * 1000))
        let oaid = String(md5Hex("oaid:\(deviceId)").prefix(16))
        let extFields: [String: Any] = [
            "proxyStatus": 0,
            "isRoot": 0,
            "romCapacity": "512",
            "deviceName": "PHK110",
            "productName": "PHK110",
            "romRemain": "491",
            "hostname": "dg02-pool06-kvm82",
            "screenSize": "1264x2640",
            "isTablet": 0,
            "model": "PHK110",
            "brand": "OnePlus",
            "hardware": "qcom",
            "deviceType": "OP5913L1",
            "devId": "REL",
            "serialNumber": "unknown",
            "sdCapacity": 480000,
            "buildTime": "1717740969000",
            "buildUser": "root",
            "simState": 5,
            "ramRemain": "210000",
            "appUpdateTimeDiff": Int(Date().timeIntervalSince1970 * 1000),
            "deviceInfo": "OnePlus/PHK110/OP5913L1:14/SKQ1.221119.001/T.1328291_b9_41:user/release-keys",
            "buildType": "user",
            "sdkVersion": "34",
            "ui_mode": "UI_MODE_TYPE_NORMAL",
            "isMockLocation": 0,
            "cpuType": "arm64-v8a",
            "isAirMode": 0,
            "ringMode": 1,
            "chargeStatus": 1,
            "manufacturer": "OnePlus",
            "emulatorStatus": 0,
            "appMemory": "512",
            "osVersion": "14",
            "vendor": "中国联通",
            "sdRemain": 210000,
            "buildTags": "release-keys",
            "packageName": "com.mihoyo.hyperion",
            "networkType": "WiFi",
            "oaid": oaid,
            "debugStatus": 0,
            "ramCapacity": "480000",
            "display": "PHK110_14.0.0.810(CN01)",
            "appInstallTimeDiff": seedTime,
            "packageVersion": mysVersion,
            "batteryStatus": 50,
            "hasKeyboard": 0,
            "board": "taro",
        ]
        guard let extData = try? JSONSerialization.data(withJSONObject: extFields, options: [.sortedKeys]),
              let extStr = String(data: extData, encoding: .utf8) else {
            return fallbackFp
        }

        let body: [String: Any] = [
            "device_id": String(md5Hex("seed:\(deviceId)").prefix(16)),
            "seed_id": seedId,
            "platform": "2",
            "seed_time": seedTime,
            "ext_fields": extStr,
            "app_name": "bbs_cn",
            "bbs_device_id": deviceId,
            "device_fp": fallbackFp,
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(cnUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(mysVersion, forHTTPHeaderField: "x-rpc-app_version")
        request.setValue("5", forHTTPHeaderField: "x-rpc-client_type")
        request.setValue("https://webstatic.mihoyo.com/", forHTTPHeaderField: "Referer")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        guard let (data, resp) = try? await URLSession.shared.data(for: request),
              let http = resp as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = obj["data"] as? [String: Any],
              let fp = payload["device_fp"] as? String,
              !fp.isEmpty else {
            return fallbackFp
        }
        return fp
    }

    // MARK: - Roles & Agent APIs

    static func fetchGameRoles(
        cookie: String,
        isOverseas: Bool,
        deviceId: String,
        deviceFp: String
    ) async throws -> (roles: [ZzzGameRole], resolvedOverseas: Bool) {
        let primaryURL = isOverseas ? osBindURL : cnBindURL
        let primaryRoles = try await requestRoles(
            urlString: primaryURL,
            cookie: cookie,
            isOverseas: isOverseas,
            deviceId: deviceId,
            deviceFp: deviceFp
        )
        if !primaryRoles.isEmpty {
            return (primaryRoles, isOverseas)
        }
        if !isOverseas {
            let fallbackRoles = (try? await requestRoles(
                urlString: osBindURL,
                cookie: cookie,
                isOverseas: true,
                deviceId: deviceId,
                deviceFp: deviceFp
            )) ?? []
            if !fallbackRoles.isEmpty {
                return (fallbackRoles, true)
            }
        }
        throw ZzzAPIError.noBoundRole
    }

    private static func requestRoles(
        urlString: String,
        cookie: String,
        isOverseas: Bool,
        deviceId: String,
        deviceFp: String
    ) async throws -> [ZzzGameRole] {
        guard let url = URL(string: urlString) else { throw ZzzAPIError.invalidResponse }
        let decoded: MysResponseEnvelope<MysRoleListData> = try await sendMysGET(
            url: url,
            sortedQueryForDS: isOverseas ? "" : "game_biz=nap_cn",
            cookie: cookie,
            isOverseas: isOverseas,
            deviceId: deviceId,
            deviceFp: deviceFp,
            attachDS: false
        )
        return decoded.data?.list ?? []
    }

    static func fetchAvatarBasic(
        role: ZzzGameRole,
        session: ZzzSecureSession
    ) async throws -> [ZzzAgentBasic] {
        let os = session.isOverseas || isOverseasUID(role.gameUid)
        let base = os ? osRecordBase : cnRecordBase
        let server = role.region.isEmpty ? detectRegion(uid: role.gameUid) : role.region
        var comps = URLComponents(string: "\(base)/avatar/basic")
        comps?.queryItems = [
            URLQueryItem(name: "role_id", value: role.gameUid),
            URLQueryItem(name: "server", value: server),
        ]
        guard let url = comps?.url else { throw ZzzAPIError.invalidResponse }
        let dsQuery = "role_id=\(role.gameUid)&server=\(server)"

        do {
            let env: MysResponseEnvelope<MysAvatarBasicData> = try await sendMysGET(
                url: url,
                sortedQueryForDS: dsQuery,
                cookie: session.cookie,
                isOverseas: os,
                deviceId: session.deviceId,
                deviceFp: session.deviceFp,
                attachDS: false
            )
            return env.data?.avatarList ?? []
        } catch let err as ZzzAPIError {
            if case .upstream(let code, _) = err, code == -10001 || code == 10001 {
                let env: MysResponseEnvelope<MysAvatarBasicData> = try await sendMysGET(
                    url: url,
                    sortedQueryForDS: dsQuery,
                    cookie: session.cookie,
                    isOverseas: os,
                    deviceId: session.deviceId,
                    deviceFp: session.deviceFp,
                    attachDS: true
                )
                return env.data?.avatarList ?? []
            }
            throw err
        }
    }

    static func fetchAvatarDetail(
        agentId: Int,
        role: ZzzGameRole,
        session: ZzzSecureSession
    ) async throws -> ZzzAgentDetail {
        let os = session.isOverseas || isOverseasUID(role.gameUid)
        let base = os ? osRecordBase : cnRecordBase
        let server = role.region.isEmpty ? detectRegion(uid: role.gameUid) : role.region
        var comps = URLComponents(string: "\(base)/avatar/info")
        comps?.queryItems = [
            URLQueryItem(name: "id_list[]", value: String(agentId)),
            URLQueryItem(name: "need_wiki", value: "false"),
            URLQueryItem(name: "role_id", value: role.gameUid),
            URLQueryItem(name: "server", value: server),
        ]
        guard let url = comps?.url else { throw ZzzAPIError.invalidResponse }
        let dsQuery = "id_list[]=\(agentId)&need_wiki=false&role_id=\(role.gameUid)&server=\(server)"

        let list: [ZzzAgentDetail]
        do {
            let env: MysResponseEnvelope<MysAvatarInfoData> = try await sendMysGET(
                url: url,
                sortedQueryForDS: dsQuery,
                cookie: session.cookie,
                isOverseas: os,
                deviceId: session.deviceId,
                deviceFp: session.deviceFp,
                attachDS: false
            )
            list = env.data?.avatarList ?? []
        } catch let err as ZzzAPIError {
            if case .upstream(let code, _) = err, code == -10001 || code == 10001 {
                let env: MysResponseEnvelope<MysAvatarInfoData> = try await sendMysGET(
                    url: url,
                    sortedQueryForDS: dsQuery,
                    cookie: session.cookie,
                    isOverseas: os,
                    deviceId: session.deviceId,
                    deviceFp: session.deviceFp,
                    attachDS: true
                )
                list = env.data?.avatarList ?? []
            } else {
                throw err
            }
        }
        guard let detail = list.first(where: { $0.id == agentId }) ?? list.first else {
            throw ZzzAPIError.invalidResponse
        }
        return detail
    }

    // MARK: - Transport

    private static func sendMysGET<T: Decodable>(
        url: URL,
        sortedQueryForDS: String,
        cookie: String,
        isOverseas: Bool,
        deviceId: String,
        deviceFp: String,
        attachDS: Bool
    ) async throws -> MysResponseEnvelope<T> {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 20

        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        req.setValue("v1.0.14_#/zzz", forHTTPHeaderField: "x-rpc-page")
        req.setValue("2", forHTTPHeaderField: "x-rpc-platform")
        req.setValue(deviceId, forHTTPHeaderField: "x-rpc-device_id")
        if !deviceFp.isEmpty {
            req.setValue(deviceFp, forHTTPHeaderField: "x-rpc-device_fp")
        }

        if isOverseas {
            req.setValue("1.5.0", forHTTPHeaderField: "x-rpc-app_version")
            req.setValue("zh-cn", forHTTPHeaderField: "x-rpc-language")
            req.setValue("https://act.hoyolab.com/", forHTTPHeaderField: "Referer")
            req.setValue("https://act.hoyolab.com", forHTTPHeaderField: "Origin")
            req.setValue(
                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36",
                forHTTPHeaderField: "User-Agent"
            )
            if attachDS {
                req.setValue("5", forHTTPHeaderField: "x-rpc-client_type")
                req.setValue(computeOSDS(), forHTTPHeaderField: "DS")
            }
        } else {
            req.setValue(mysVersion, forHTTPHeaderField: "x-rpc-app_version")
            req.setValue("com.mihoyo.hyperion", forHTTPHeaderField: "X-Requested-With")
            req.setValue(cnUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("https://act.mihoyo.com/", forHTTPHeaderField: "Referer")
            req.setValue("https://act.mihoyo.com", forHTTPHeaderField: "Origin")
            if attachDS {
                req.setValue("5", forHTTPHeaderField: "x-rpc-client_type")
                req.setValue(computeDS2(query: sortedQueryForDS), forHTTPHeaderField: "DS")
            }
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: req)
        } catch {
            throw ZzzAPIError.transport(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse, (200..<500).contains(http.statusCode) else {
            throw ZzzAPIError.invalidResponse
        }

        let decoder = JSONDecoder()
        guard let envelope = try? decoder.decode(MysResponseEnvelope<T>.self, from: data) else {
            throw ZzzAPIError.invalidResponse
        }

        switch envelope.retcode {
        case 0:
            return envelope
        case 1034, 10035, 5003, 10041:
            throw ZzzAPIError.riskControl1034
        case -100, 10001:
            if attachDS {
                throw ZzzAPIError.cookieExpired
            }
            throw ZzzAPIError.upstream(code: envelope.retcode, message: envelope.message)
        default:
            throw ZzzAPIError.upstream(code: envelope.retcode, message: envelope.message)
        }
    }
}

private struct MysResponseEnvelope<T: Decodable>: Decodable {
    var retcode: Int
    var message: String
    var data: T?

    enum CodingKeys: String, CodingKey {
        case retcode, message, data
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        retcode = c.flexInt(.retcode)
        message = c.flexString(.message)
        data = try? c.decodeIfPresent(T.self, forKey: .data)
    }
}

private struct MysRoleListData: Decodable {
    var list: [ZzzGameRole]
    enum CodingKeys: String, CodingKey { case list }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        list = c.flexArray(ZzzGameRole.self, .list)
    }
}

private struct MysAvatarBasicData: Decodable {
    var avatarList: [ZzzAgentBasic]
    enum CodingKeys: String, CodingKey { case avatarList = "avatar_list" }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        avatarList = c.flexArray(ZzzAgentBasic.self, .avatarList)
    }
}

private struct MysAvatarInfoData: Decodable {
    var avatarList: [ZzzAgentDetail]
    enum CodingKeys: String, CodingKey { case avatarList = "avatar_list" }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        avatarList = c.flexArray(ZzzAgentDetail.self, .avatarList)
    }
}
