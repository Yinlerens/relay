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

    /// Dedicated ephemeral session with global `HTTPCookieStorage` disabled to prevent cross-account
    /// or cross-module cookie contamination when manually attaching `Cookie` headers.
    static let isolatedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 35
        return URLSession(configuration: config)
    }()

    private struct DeviceProfile: Sendable {
        let brand: String
        let manufacturer: String
        let model: String
        let deviceType: String
        let board: String
        let screenSize: String
        let osVersion: String
        let sdkVersion: String
        let buildId: String
        let display: String
        let deviceInfo: String
        let romCapacity: Int
        let ramCapacity: Int

        var userAgent: String {
            "Mozilla/5.0 (Linux; Android \(osVersion); \(model) Build/\(buildId); wv) "
            + "AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 "
            + "Chrome/126.0.6478.133 Mobile Safari/537.36 miHoYoBBS/\(ZzzMiyousheAPI.mysVersion)"
        }
    }

    private static let deviceProfiles: [DeviceProfile] = [
        DeviceProfile(
            brand: "Xiaomi",
            manufacturer: "Xiaomi",
            model: "23116PN5BC",
            deviceType: "houji",
            board: "pineapple",
            screenSize: "1200x2670",
            osVersion: "14",
            sdkVersion: "34",
            buildId: "UKQ1.230804.001",
            display: "UKQ1.230804.001 release-keys",
            deviceInfo: "Xiaomi/houji/houji:14/UKQ1.230804.001/V816.0.32.0:user/release-keys",
            romCapacity: 512,
            ramCapacity: 16384
        ),
        DeviceProfile(
            brand: "vivo",
            manufacturer: "vivo",
            model: "V2309A",
            deviceType: "PD2309",
            board: "k6989v1_64",
            screenSize: "1260x2800",
            osVersion: "14",
            sdkVersion: "34",
            buildId: "UP1A.231005.007",
            display: "PD2309_A_14.0.15.6",
            deviceInfo: "vivo/PD2309/PD2309:14/UP1A.231005.007/compiler:user/release-keys",
            romCapacity: 256,
            ramCapacity: 12288
        ),
        DeviceProfile(
            brand: "OPPO",
            manufacturer: "OPPO",
            model: "PHZ110",
            deviceType: "OP594DL1",
            board: "pineapple",
            screenSize: "1264x2780",
            osVersion: "14",
            sdkVersion: "34",
            buildId: "UKQ1.230924.001",
            display: "PHZ110_14.0.1.502(CN01)",
            deviceInfo: "OPPO/PHZ110/OP594DL1:14/UKQ1.230924.001/U.16f8e21_1_1:user/release-keys",
            romCapacity: 512,
            ramCapacity: 16384
        ),
        DeviceProfile(
            brand: "samsung",
            manufacturer: "samsung",
            model: "SM-S9210",
            deviceType: "e1q",
            board: "pineapple",
            screenSize: "1080x2340",
            osVersion: "14",
            sdkVersion: "34",
            buildId: "UP1A.231005.007",
            display: "UP1A.231005.007.S9210ZCU2AXD1",
            deviceInfo: "samsung/e1qzhx/e1q:14/UP1A.231005.007/S9210ZCU2AXD1:user/release-keys",
            romCapacity: 256,
            ramCapacity: 12288
        ),
    ]

    private static func stableSeed(for input: String) -> UInt64 {
        let digest = Array(SHA256.hash(data: Data(input.utf8)))
        var value: UInt64 = 0
        for i in 0..<8 {
            value = (value << 8) | UInt64(digest[i])
        }
        return value
    }

    private static func profile(for deviceId: String) -> DeviceProfile {
        let idx = Int(stableSeed(for: "profile:\(deviceId)") % UInt64(deviceProfiles.count))
        return deviceProfiles[idx]
    }

    static func cnUserAgent(for deviceId: String) -> String {
        profile(for: deviceId).userAgent
    }

    /// Maps a Miyoushe/HoYoLAB response `retcode` into `ZzzAPIError`.
    /// `retcode == -100` always signals an expired/invalid login session regardless of DS attachment,
    /// whereas `±10001` only retries DS once before escalating to `.cookieExpired`.
    static func mapRetcodeError(retcode: Int, message: String, attachDS: Bool) -> ZzzAPIError? {
        switch retcode {
        case 0:
            return nil
        case 1034, 10035, 5003, 10041:
            return .riskControl1034
        case -100:
            return .cookieExpired
        case 10001, -10001:
            if attachDS {
                return .cookieExpired
            }
            return .upstream(code: retcode, message: message)
        default:
            return .upstream(code: retcode, message: message)
        }
    }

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

    /// Builds deterministic per-device `ext_fields` for `getFp`, avoiding fixed single-device spoofing
    /// and ensuring `appUpdateTimeDiff` / `appInstallTimeDiff` represent realistic millisecond deltas.
    static func buildDeviceFpExtFields(deviceId: String) -> [String: Any] {
        let dev = profile(for: deviceId)
        let seedA = stableSeed(for: "fp-a:\(deviceId)")
        let seedB = stableSeed(for: "fp-b:\(deviceId)")
        let oaid = String(md5Hex("oaid:\(deviceId)").prefix(16))
        let hostSuffix = String(md5Hex("host:\(deviceId)").prefix(8))

        let romRemain = max(32, dev.romCapacity - Int(seedA % UInt64(max(32, dev.romCapacity / 2))))
        let sdCapacity = dev.romCapacity * 940
        let sdRemain = romRemain * 940
        let ramCapacity = dev.ramCapacity * 30
        let ramRemain = Int(Double(ramCapacity) * (0.35 + Double(seedB % 30) / 100.0))
        let batteryStatus = 35 + Int(seedA % 56)

        // Realistic non-negative duration deltas (ms), never raw Unix epoch timestamps.
        let appUpdateTimeDiff = Int(seedB % 3_600_000)
        let appInstallTimeDiff = appUpdateTimeDiff + Int((seedA % 14 + 1) * 86_400_000)

        return [
            "proxyStatus": 0,
            "isRoot": 0,
            "romCapacity": String(dev.romCapacity),
            "deviceName": dev.model,
            "productName": dev.deviceType,
            "romRemain": String(romRemain),
            "hostname": "android-\(hostSuffix)",
            "screenSize": dev.screenSize,
            "isTablet": 0,
            "model": dev.model,
            "brand": dev.brand,
            "hardware": "qcom",
            "deviceType": dev.deviceType,
            "devId": "REL",
            "serialNumber": "unknown",
            "sdCapacity": sdCapacity,
            "buildTime": "1717740969000",
            "buildUser": "build",
            "simState": 5,
            "ramRemain": String(ramRemain),
            "appUpdateTimeDiff": appUpdateTimeDiff,
            "deviceInfo": dev.deviceInfo,
            "buildType": "user",
            "sdkVersion": dev.sdkVersion,
            "ui_mode": "UI_MODE_TYPE_NORMAL",
            "isMockLocation": 0,
            "cpuType": "arm64-v8a",
            "isAirMode": 0,
            "ringMode": 1,
            "chargeStatus": 1,
            "manufacturer": dev.manufacturer,
            "emulatorStatus": 0,
            "appMemory": "512",
            "osVersion": dev.osVersion,
            "vendor": "unknown",
            "sdRemain": sdRemain,
            "buildTags": "release-keys",
            "packageName": "com.mihoyo.hyperion",
            "networkType": "WiFi",
            "oaid": oaid,
            "debugStatus": 0,
            "ramCapacity": String(ramCapacity),
            "display": dev.display,
            "appInstallTimeDiff": String(appInstallTimeDiff),
            "packageVersion": mysVersion,
            "batteryStatus": batteryStatus,
            "hasKeyboard": 0,
            "board": dev.board,
        ]
    }

    static func fetchDeviceFp(deviceId: String, urlSession: URLSession = isolatedSession) async -> String {
        let fallbackFp = String(md5Hex("zzz-fp:\(deviceId)").prefix(13))
        guard let url = URL(string: deviceFpURL) else { return fallbackFp }

        let seedId = UUID().uuidString.lowercased()
        let seedTime = String(Int(Date().timeIntervalSince1970 * 1000))
        let extFields = buildDeviceFpExtFields(deviceId: deviceId)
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
        request.setValue(cnUserAgent(for: deviceId), forHTTPHeaderField: "User-Agent")
        request.setValue(mysVersion, forHTTPHeaderField: "x-rpc-app_version")
        request.setValue("5", forHTTPHeaderField: "x-rpc-client_type")
        request.setValue("https://webstatic.mihoyo.com/", forHTTPHeaderField: "Referer")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        guard let (data, resp) = try? await urlSession.data(for: request),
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
        deviceFp: String,
        urlSession: URLSession = isolatedSession
    ) async throws -> (roles: [ZzzGameRole], resolvedOverseas: Bool) {
        if isOverseas {
            let roles = try await requestRoles(
                urlString: osBindURL,
                cookie: cookie,
                isOverseas: true,
                deviceId: deviceId,
                deviceFp: deviceFp,
                urlSession: urlSession
            )
            guard !roles.isEmpty else { throw ZzzAPIError.noBoundRole }
            return (roles, true)
        }

        var primaryError: Error? = nil
        do {
            let primaryRoles = try await requestRoles(
                urlString: cnBindURL,
                cookie: cookie,
                isOverseas: false,
                deviceId: deviceId,
                deviceFp: deviceFp,
                urlSession: urlSession
            )
            if !primaryRoles.isEmpty {
                return (primaryRoles, false)
            }
        } catch let err as ZzzAPIError where err == .cookieExpired {
            primaryError = err
        }

        if let fallbackRoles = try? await requestRoles(
            urlString: osBindURL,
            cookie: cookie,
            isOverseas: true,
            deviceId: deviceId,
            deviceFp: deviceFp,
            urlSession: urlSession
        ), !fallbackRoles.isEmpty {
            return (fallbackRoles, true)
        }

        if let primaryError {
            throw primaryError
        }
        throw ZzzAPIError.noBoundRole
    }

    private static func requestRoles(
        urlString: String,
        cookie: String,
        isOverseas: Bool,
        deviceId: String,
        deviceFp: String,
        urlSession: URLSession
    ) async throws -> [ZzzGameRole] {
        guard let url = URL(string: urlString) else { throw ZzzAPIError.invalidResponse }
        let dsQuery = isOverseas ? "" : "game_biz=nap_cn"
        do {
            let decoded: MysResponseEnvelope<MysRoleListData> = try await sendMysGET(
                url: url,
                sortedQueryForDS: dsQuery,
                cookie: cookie,
                isOverseas: isOverseas,
                deviceId: deviceId,
                deviceFp: deviceFp,
                attachDS: false,
                urlSession: urlSession
            )
            return decoded.data?.list ?? []
        } catch let err as ZzzAPIError {
            if case .upstream(let code, _) = err, code == -10001 || code == 10001 {
                let decoded: MysResponseEnvelope<MysRoleListData> = try await sendMysGET(
                    url: url,
                    sortedQueryForDS: dsQuery,
                    cookie: cookie,
                    isOverseas: isOverseas,
                    deviceId: deviceId,
                    deviceFp: deviceFp,
                    attachDS: true,
                    urlSession: urlSession
                )
                return decoded.data?.list ?? []
            }
            throw err
        }
    }

    static func fetchAvatarBasic(
        role: ZzzGameRole,
        session: ZzzSecureSession,
        urlSession: URLSession = isolatedSession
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
                attachDS: false,
                urlSession: urlSession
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
                    attachDS: true,
                    urlSession: urlSession
                )
                return env.data?.avatarList ?? []
            }
            throw err
        }
    }

    static func fetchAvatarDetail(
        agentId: Int,
        role: ZzzGameRole,
        session: ZzzSecureSession,
        urlSession: URLSession = isolatedSession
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
                attachDS: false,
                urlSession: urlSession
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
                    attachDS: true,
                    urlSession: urlSession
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
        attachDS: Bool,
        urlSession: URLSession
    ) async throws -> MysResponseEnvelope<T> {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 20
        req.httpShouldHandleCookies = false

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
            req.setValue(cnUserAgent(for: deviceId), forHTTPHeaderField: "User-Agent")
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
            (data, response) = try await urlSession.data(for: req)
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

        if let apiError = mapRetcodeError(retcode: envelope.retcode, message: envelope.message, attachDS: attachDS) {
            throw apiError
        }
        return envelope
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
