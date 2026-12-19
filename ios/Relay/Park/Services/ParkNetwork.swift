import CoreFoundation
import CryptoKit
import Foundation
import Security
import WebKit

private final class ParkNoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        // Return nil so ParkNetwork enforces per-hop SSRF/domain checks, cookies, and `followRedirects: false`.
        completionHandler(nil)
    }
}

// MARK: - Protected Local Storage Helpers (File Protection + Backup Exclusion)

enum ParkStorageProtection: Sendable {
    static func ensureProtectedDirectory(_ dir: URL) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            )
        } else {
            try? fm.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: dir.path
            )
        }
        var mutableDir = dir
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableDir.setResourceValues(values)
    }

    static func writeProtected(_ data: Data, to url: URL) throws {
        ensureProtectedDirectory(url.deletingLastPathComponent())
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }
}

// MARK: - Minimal Safety Guard (Scheme Check, Relay Control-Plane Isolation & Per-Site Cookie Matching)

enum ParkNetworkSecurity: Sendable {
    static func normalizeHost(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("*.") {
            s = String(s.dropFirst(2))
        }
        if s.hasPrefix("[") && s.hasSuffix("]") {
            s = String(s.dropFirst().dropLast())
        }
        if let pct = s.firstIndex(of: "%") {
            s = String(s[..<pct])
        }
        if let colon = s.firstIndex(of: ":"), !s.contains("]"), s.filter({ $0 == ":" }).count == 1 {
            s = String(s[..<colon])
        }
        while s.hasPrefix(".") { s.removeFirst() }
        while s.hasSuffix(".") { s.removeLast() }
        return s
    }

    static func isValidCookieHost(_ raw: String) -> Bool {
        let host = normalizeHost(raw)
        return !host.isEmpty && host.contains(".") && !host.contains("..")
    }

    /// Checks whether a cookie's `Domain` belongs to any allowed site zone (dot-boundary suffix match).
    static func cookieDomain(_ cookieDomain: String, matchesAllowedZones allowedZones: [String]) -> Bool {
        let cDom = normalizeHost(cookieDomain)
        guard isValidCookieHost(cDom) else { return false }

        for rawZone in allowedZones {
            let zone = normalizeHost(rawZone)
            guard isValidCookieHost(zone) else { continue }
            if cDom == zone || cDom.hasSuffix("." + zone) || zone.hasSuffix("." + cDom) {
                return true
            }
        }
        return false
    }

    /// Builds normalized cookie zones for a source. Explicit `domains` are never widened by `fallbackHost`.
    static func allowedCookieZones(domains: [String], fallbackHost: String?) -> [String] {
        var zones: [String] = []
        for raw in domains {
            let clean = normalizeHost(raw)
            guard isValidCookieHost(clean), !zones.contains(clean) else { continue }
            zones.append(clean)
        }
        if !zones.isEmpty {
            return zones
        }
        if let fh = fallbackHost {
            let clean = normalizeHost(fh)
            if isValidCookieHost(clean) {
                return [clean]
            }
        }
        return []
    }

    /// Extracts the user's configured Relay server hostnames so Park plugins can never probe Relay endpoints.
    static func relayServerBlockedHosts() -> Set<String> {
        var hosts: Set<String> = []
        for key in [KeychainStore.Key.serverURL, KeychainStore.Key.localServerURL] {
            if let raw = KeychainStore.string(for: key),
               let url = URL(string: raw),
               let host = url.host {
                let norm = normalizeHost(host)
                if !norm.isEmpty { hosts.insert(norm) }
            }
        }
        return hosts
    }

    /// Minimal foolproof guard: allows only `http`/`https` URLs with a non-empty host
    /// and blocks the user's configured Relay primary/local control-plane hosts.
    static func validatePublicURL(
        _ url: URL,
        blockedHosts: Set<String> = relayServerBlockedHosts(),
        sourceKey: String? = nil
    ) throws {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw ParkPluginError(
                code: "BLOCKED",
                message: "仅允许访问 http/https 协议地址",
                url: url.absoluteString,
                sourceKey: sourceKey
            )
        }
        guard let rawHost = url.host, !rawHost.isEmpty else {
            throw ParkPluginError(
                code: "BLOCKED",
                message: "请求地址缺少有效主机名",
                url: url.absoluteString,
                sourceKey: sourceKey
            )
        }
        let host = normalizeHost(rawHost)
        guard !host.isEmpty else {
            throw ParkPluginError(
                code: "BLOCKED",
                message: "请求地址缺少有效主机名",
                url: url.absoluteString,
                sourceKey: sourceKey
            )
        }
        if blockedHosts.contains(host) {
            throw ParkPluginError(
                code: "BLOCKED",
                message: "安全策略已拦截插件访问 Relay 服务端地址",
                url: url.absoluteString,
                sourceKey: sourceKey
            )
        }
    }
}

// MARK: - Keychain Backing Store for Sensitive Site Cookies

private enum ParkCookieKeychainStore {
    private static let service = "com.makima.relay.park.cookies"

    static func load(for sourceKey: String) -> Data? {
        var query = baseQuery(for: sourceKey)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return data
    }

    @discardableResult
    static func save(_ data: Data, for sourceKey: String) -> OSStatus {
        let query = baseQuery(for: sourceKey)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return errSecSuccess
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            for (k, v) in attributes { addQuery[k] = v }
            return SecItemAdd(addQuery as CFDictionary, nil)
        }
        return updateStatus
    }

    static func delete(for sourceKey: String) {
        _ = SecItemDelete(baseQuery(for: sourceKey) as CFDictionary)
    }

    private static func baseQuery(for sourceKey: String) -> [String: Any] {
        let account = sourceKey.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account.isEmpty ? "_default" : account,
        ]
    }
}

// MARK: - Native HTTP Bridge Payloads

struct ParkNativeHTTPRequest: Sendable {
    var url: String
    var source: String
    var mode: String
    var method: String
    var headers: [String: String]
    var responseType: String
    var followRedirects: Bool
    var timeoutMs: Double
    var body: String?
    var bodyBase64: String?
    var origin: String?

    init(opts: [String: Any]) {
        self.url = ParkJSON.string(opts["url"]) ?? ""
        self.source = ParkJSON.string(opts["source"]) ?? "_default"
        self.mode = ParkJSON.string(opts["mode"]) ?? "native"
        self.method = (ParkJSON.string(opts["method"]) ?? "GET").uppercased()
        self.headers = ParkJSON.stringDict(opts["headers"])
        self.responseType = ParkJSON.string(opts["responseType"]) ?? "text"
        self.followRedirects = (opts["followRedirects"] as? Bool) ?? true
        self.timeoutMs = ParkJSON.double(opts["timeout"]) ?? 25000
        self.body = ParkJSON.string(opts["body"])
        self.bodyBase64 = ParkJSON.string(opts["bodyBase64"])
        self.origin = ParkJSON.string(opts["origin"])
    }
}

struct ParkNativeHTTPResponse: Sendable {
    var status: Int
    var headers: [String: String]
    var body: String
    var url: String

    func toJSDictionary() -> [String: Any] {
        [
            "status": status,
            "headers": headers,
            "body": body,
            "url": url,
        ]
    }
}

enum ParkCookiesOpResult: Sendable {
    case map([String: String])
    case bool(Bool)
    case none
}

struct ParkPersistedCookie: Codable, Hashable, Sendable {
    var name: String
    var value: String
    var domain: String
    var path: String
    var isSecure: Bool
    var expiresAt: TimeInterval?

    func matches(url: URL) -> Bool {
        if let exp = expiresAt, exp < Date().timeIntervalSince1970 {
            return false
        }
        guard let rawHost = url.host else { return false }
        let host = ParkNetworkSecurity.normalizeHost(rawHost)
        let dom = ParkNetworkSecurity.normalizeHost(domain)
        guard !host.isEmpty, ParkNetworkSecurity.isValidCookieHost(dom) else { return false }
        guard host == dom || host.hasSuffix("." + dom) else { return false }
        if isSecure && url.scheme?.lowercased() != "https" {
            return false
        }
        let reqPath = url.path.isEmpty ? "/" : url.path
        let cPath = path.isEmpty ? "/" : path
        if cPath == "/" { return true }
        return reqPath == cPath || reqPath.hasPrefix(cPath.hasSuffix("/") ? cPath : cPath + "/")
    }

    func toHTTPCookie() -> HTTPCookie? {
        var props: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: domain,
            .path: path.isEmpty ? "/" : path,
        ]
        if isSecure {
            props[.secure] = "TRUE"
        }
        if let exp = expiresAt {
            props[.expires] = Date(timeIntervalSince1970: exp)
        }
        return HTTPCookie(properties: props)
    }
}

/// Manages per-source cookie isolation (Keychain-backed + per-site `WKWebsiteDataStore(forIdentifier:)`),
/// minimal foolproof scheme/Relay-host checks across redirects,
/// GB18030/GBK/Big5/UTF-8 text decoding, and serialized WebKit browser-mode fallback with timeouts.
actor ParkNetwork {
    static let shared = ParkNetwork()

    static let fallbackUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.4 Mobile/15E148 Safari/604.1"

    private let session: URLSession
    private let delegate = ParkNoRedirectSessionDelegate()
    private let cookiesRoot: URL
    private let allowFileFallbackInTests: Bool
    private var cookieJars: [String: [ParkPersistedCookie]] = [:]
    private var defaultUserAgent: String = ParkNetwork.fallbackUserAgent
    private var sourceUserAgents: [String: String] = [:]
    private var sourceCookieDomains: [String: [String]] = [:]

    init(allowFileFallbackInTests: Bool = false) {
        self.allowFileFallbackInTests = allowFileFallbackInTests
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 45
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let parkRoot = appSupport.appendingPathComponent("RelayPark", isDirectory: true)
        self.cookiesRoot = parkRoot.appendingPathComponent("cookies", isDirectory: true)
        ParkStorageProtection.ensureProtectedDirectory(parkRoot)
        ParkStorageProtection.ensureProtectedDirectory(cookiesRoot)
    }

    // MARK: - Per-Site Isolated WKWebsiteDataStore

    /// Deterministic RFC-4122 v5 UUID per plugin `sourceKey` so every site gets its own isolated
    /// `WKWebsiteDataStore` and never touches `WKWebsiteDataStore.default()` or other modules.
    nonisolated static func websiteDataStoreIdentifier(for sourceKey: String) -> UUID {
        let normalized = sourceKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var bytes = Array(SHA256.hash(data: Data("com.makima.relay.park.site.\(normalized)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    @MainActor
    static func websiteDataStore(for sourceKey: String) -> WKWebsiteDataStore {
        let trimmed = sourceKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "_default" else {
            return .nonPersistent()
        }
        return WKWebsiteDataStore(forIdentifier: websiteDataStoreIdentifier(for: trimmed))
    }

    // MARK: - Per-Source Cookie Domain Scope Registration

    func registerCookieDomains(_ cookieDomains: [String], for sourceKey: String) {
        let normalized = cookieDomains
            .map { ParkNetworkSecurity.normalizeHost($0) }
            .filter { ParkNetworkSecurity.isValidCookieHost($0) }
        sourceCookieDomains[sourceKey] = Self.dedupePreservingOrder(normalized)
    }

    private static func dedupePreservingOrder(_ items: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for item in items where seen.insert(item).inserted {
            result.append(item)
        }
        return result
    }

    func isDomainAllowedForCookies(_ host: String, sourceKey: String) -> Bool {
        let cleanHost = ParkNetworkSecurity.normalizeHost(host)
        guard ParkNetworkSecurity.isValidCookieHost(cleanHost) else { return false }
        guard let zones = sourceCookieDomains[sourceKey], !zones.isEmpty else {
            return true
        }
        return ParkNetworkSecurity.cookieDomain(cleanHost, matchesAllowedZones: zones)
    }

    // MARK: - User-Agent

    func setDefaultUserAgent(_ ua: String) {
        let trimmed = ua.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            defaultUserAgent = trimmed
        }
    }

    func setSourceUserAgent(_ ua: String?, for sourceKey: String) {
        if let ua, !ua.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sourceUserAgents[sourceKey] = ua
        }
    }

    func effectiveUserAgent(for sourceKey: String) -> String {
        sourceUserAgents[sourceKey] ?? defaultUserAgent
    }

    // MARK: - Cookie Bridge (`Park.__native.cookies(op, args)`)

    func handleCookiesOp(op: String, source: String, urlString: String?, incomingCookies: [String: String]) async throws -> ParkCookiesOpResult {
        guard let urlStr = urlString, let url = URL(string: urlStr) else {
            return op == "get" ? .map([:]) : .bool(false)
        }
        try ParkNetworkSecurity.validatePublicURL(url, sourceKey: source)

        let host = ParkNetworkSecurity.normalizeHost(url.host ?? "")
        guard ParkNetworkSecurity.isValidCookieHost(host) else {
            return op == "get" ? .map([:]) : .bool(false)
        }
        guard isDomainAllowedForCookies(host, sourceKey: source) else {
            return op == "get" ? .map([:]) : .bool(false)
        }

        switch op {
        case "get":
            return .map(matchingCookieMap(for: source, url: url))

        case "set":
            var jar = loadJar(for: source)
            var toSync: [HTTPCookie] = []
            for (name, value) in incomingCookies {
                jar.removeAll { $0.name == name && ParkNetworkSecurity.normalizeHost($0.domain) == host }
                let entry = ParkPersistedCookie(
                    name: name,
                    value: value,
                    domain: host,
                    path: "/",
                    isSecure: url.scheme?.lowercased() == "https",
                    expiresAt: Date().addingTimeInterval(86400 * 180).timeIntervalSince1970
                )
                jar.append(entry)
                if let hc = entry.toHTTPCookie() { toSync.append(hc) }
            }
            saveJar(jar, for: source)
            if !toSync.isEmpty {
                await Self.pushCookiesToWebKit(toSync, for: source)
            }
            return .bool(true)

        case "clear":
            var jar = loadJar(for: source)
            jar.removeAll { c in
                let d = ParkNetworkSecurity.normalizeHost(c.domain)
                return host == d || host.hasSuffix("." + d)
            }
            saveJar(jar, for: source)
            await Self.clearWebKitCookies(matchingHost: host, for: source)
            return .bool(true)

        default:
            return .none
        }
    }

    func cookieHeaderString(for sourceKey: String, url: URL) -> String? {
        guard let rawHost = url.host, isDomainAllowedForCookies(rawHost, sourceKey: sourceKey) else {
            return nil
        }
        let map = matchingCookieMap(for: sourceKey, url: url)
        guard !map.isEmpty else { return nil }
        return map.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    /// Exports source cookies to that source's isolated `WKWebsiteDataStore` before opening `ParkSiteWebSheet`.
    func prepareWebKitCookies(for sourceKey: String) async {
        let jar = loadJar(for: sourceKey)
        let httpCookies = jar.compactMap { $0.toHTTPCookie() }
        if !httpCookies.isEmpty {
            await Self.pushCookiesToWebKit(httpCookies, for: sourceKey)
        }
    }

    /// Imports cookies back from that source's isolated `WKWebsiteDataStore` after login / Cloudflare clearance.
    func importCookiesFromWebKit(for sourceKey: String, domains: [String], fallbackHost: String?) async -> Int {
        let allCookies = await Self.readAllWebKitCookies(for: sourceKey)
        let combinedDomains = domains.isEmpty ? (sourceCookieDomains[sourceKey] ?? []) : domains
        let allowedZones = ParkNetworkSecurity.allowedCookieZones(domains: combinedDomains, fallbackHost: fallbackHost)
        guard !allowedZones.isEmpty else { return 0 }

        var jar = loadJar(for: sourceKey)
        var imported = 0
        for hc in allCookies {
            guard ParkNetworkSecurity.cookieDomain(hc.domain, matchesAllowedZones: allowedZones) else {
                continue
            }
            jar.removeAll { $0.name == hc.name && $0.domain.lowercased() == hc.domain.lowercased() && $0.path == hc.path }
            jar.append(ParkPersistedCookie(
                name: hc.name,
                value: hc.value,
                domain: hc.domain,
                path: hc.path,
                isSecure: hc.isSecure,
                expiresAt: hc.expiresDate?.timeIntervalSince1970
            ))
            imported += 1
        }
        saveJar(jar, for: sourceKey)
        return imported
    }

    /// Allows manual `name=value; name2=value2` cookie string import in site settings.
    func importRawCookieHeader(_ rawHeader: String, for sourceKey: String, domainUrlString: String) async -> Int {
        guard let url = URL(string: domainUrlString),
              (try? ParkNetworkSecurity.validatePublicURL(url, sourceKey: sourceKey)) != nil,
              let rawHost = url.host else {
            return 0
        }
        let host = ParkNetworkSecurity.normalizeHost(rawHost)
        guard ParkNetworkSecurity.isValidCookieHost(host) else { return 0 }

        let stripped = host.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        let cookieDomain: String
        if ParkNetworkSecurity.isValidCookieHost(stripped) {
            cookieDomain = "." + stripped
        } else {
            cookieDomain = host
        }

        var jar = loadJar(for: sourceKey)
        var count = 0
        var toSync: [HTTPCookie] = []
        for pair in rawHeader.split(separator: ";") {
            let trimmed = pair.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let name = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            jar.removeAll { $0.name == name }
            let entry = ParkPersistedCookie(
                name: name,
                value: value,
                domain: cookieDomain,
                path: "/",
                isSecure: url.scheme?.lowercased() == "https",
                expiresAt: Date().addingTimeInterval(86400 * 365).timeIntervalSince1970
            )
            jar.append(entry)
            if let hc = entry.toHTTPCookie() { toSync.append(hc) }
            count += 1
        }
        saveJar(jar, for: sourceKey)
        if !toSync.isEmpty {
            await Self.pushCookiesToWebKit(toSync, for: sourceKey)
        }
        return count
    }

    // MARK: - HTTP Request Bridge (`Park.__native.request(opts)` & `chatRequest(opts)`)

    func performJSRequest(_ req: ParkNativeHTTPRequest, isChatRequest: Bool = false) async throws -> ParkNativeHTTPResponse {
        guard !req.url.isEmpty,
              let initialURL = URL(string: req.url),
              let scheme = initialURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw ParkPluginError(code: "CONFIG", message: "请求地址无效")
        }

        let source = req.source
        let mode = isChatRequest ? "native" : req.mode
        let methodInput = req.method
        let headersInput = req.headers
        let responseType = req.responseType
        let followRedirects = isChatRequest ? false : req.followRedirects
        let timeoutSec = max(5.0, min(60.0, req.timeoutMs / 1000.0))

        let initialBody: Data?
        if let b64 = req.bodyBase64 {
            guard let decoded = Data(base64Encoded: b64) else {
                throw ParkPluginError(code: "CONFIG", message: "二进制请求体无效")
            }
            initialBody = decoded
        } else if let strBody = req.body {
            initialBody = Data(strBody.utf8)
        } else {
            initialBody = nil
        }

        if isChatRequest && scheme != "https" {
            throw ParkPluginError(code: "BLOCKED", message: "弹幕请求仅允许 HTTPS", url: initialURL.absoluteString, sourceKey: source)
        }

        try ParkNetworkSecurity.validatePublicURL(initialURL, sourceKey: source)

        // If plugin explicitly requested `mode == "browser"` for GET/POST text fetch, try isolated WebKit fetch
        if mode == "browser" && followRedirects && req.bodyBase64 == nil {
            if let browserRes = try? await performBrowserFetch(
                url: initialURL,
                originString: req.origin,
                method: methodInput,
                headers: headersInput,
                bodyString: req.body,
                responseType: responseType,
                sourceKey: source,
                timeout: timeoutSec
            ) {
                return browserRes
            }
        }

        return try await performNativeRequest(
            initialURL: initialURL,
            initialMethod: methodInput,
            initialHeaders: headersInput,
            initialBody: initialBody,
            responseType: responseType,
            followRedirects: followRedirects,
            timeout: timeoutSec,
            sourceKey: source
        )
    }

    private func performNativeRequest(
        initialURL: URL,
        initialMethod: String,
        initialHeaders: [String: String],
        initialBody: Data?,
        responseType: String,
        followRedirects: Bool,
        timeout: TimeInterval,
        sourceKey: String
    ) async throws -> ParkNativeHTTPResponse {
        var currentURL = initialURL
        var currentMethod = initialMethod
        var currentBody = initialBody
        var workingHeaders = initialHeaders
        let ua = effectiveUserAgent(for: sourceKey)
        let redirectCodes: Set<Int> = [301, 302, 303, 307, 308]

        for _ in 0..<16 {
            try ParkNetworkSecurity.validatePublicURL(currentURL, sourceKey: sourceKey)

            var request = URLRequest(url: currentURL, timeoutInterval: timeout)
            request.httpMethod = currentMethod
            request.httpBody = currentBody
            request.httpShouldHandleCookies = false

            var hasUA = false
            var hasCookie = false
            for (k, v) in workingHeaders {
                let lower = k.lowercased()
                if ["host", "content-length", "connection", "transfer-encoding"].contains(lower) {
                    continue
                }
                if lower == "user-agent" { hasUA = true }
                if lower == "cookie" { hasCookie = true }
                request.setValue(v, forHTTPHeaderField: k)
            }
            if !hasUA {
                request.setValue(ua, forHTTPHeaderField: "User-Agent")
            }
            if !hasCookie, let cookieStr = cookieHeaderString(for: sourceKey, url: currentURL) {
                request.setValue(cookieStr, forHTTPHeaderField: "Cookie")
            }

            let data: Data
            let urlResponse: URLResponse
            do {
                (data, urlResponse) = try await session.data(for: request)
            } catch let urlErr as URLError {
                let code = urlErr.code == .timedOut ? "TIMEOUT" : "NETWORK"
                throw ParkPluginError(
                    code: code,
                    message: "网络连接失败：\(urlErr.localizedDescription)",
                    url: currentURL.absoluteString,
                    sourceKey: sourceKey
                )
            } catch {
                throw ParkPluginError(
                    code: "NETWORK",
                    message: "站点请求失败：\(error.localizedDescription)",
                    url: currentURL.absoluteString,
                    sourceKey: sourceKey
                )
            }

            guard let httpRes = urlResponse as? HTTPURLResponse else {
                throw ParkPluginError(code: "NETWORK", message: "无效的 HTTP 响应", url: currentURL.absoluteString, sourceKey: sourceKey)
            }

            // Capture Set-Cookie headers on every hop (only for allowed source cookie domains)
            storeResponseCookies(from: httpRes, forURL: currentURL, sourceKey: sourceKey)

            var outHeaders: [String: String] = [:]
            for (k, v) in httpRes.allHeaderFields {
                if let ks = k as? String, let vs = v as? String {
                    outHeaders[ks.lowercased()] = vs
                }
            }

            if followRedirects,
               redirectCodes.contains(httpRes.statusCode),
               let location = outHeaders["location"],
               let nextURL = URL(string: location, relativeTo: currentURL)?.absoluteURL {
                if currentURL.scheme?.lowercased() == "https" && nextURL.scheme?.lowercased() != "https" {
                    throw ParkPluginError(code: "BLOCKED", message: "拒绝从 HTTPS 降级跳转到 HTTP", url: currentURL.absoluteString, sourceKey: sourceKey)
                }
                if (httpRes.statusCode == 303 && currentMethod != "HEAD") || ([301, 302].contains(httpRes.statusCode) && currentMethod == "POST") {
                    currentMethod = "GET"
                    currentBody = nil
                    workingHeaders = workingHeaders.filter { !$0.key.lowercased().hasPrefix("content-") }
                }
                if nextURL.host?.lowercased() != currentURL.host?.lowercased() {
                    workingHeaders = workingHeaders.filter {
                        ["accept", "accept-language", "user-agent", "range", "cache-control"].contains($0.key.lowercased())
                    }
                }
                // Validate every redirect hop before issuing the next request (blocks illegal schemes / Relay hosts).
                try ParkNetworkSecurity.validatePublicURL(nextURL, sourceKey: sourceKey)
                currentURL = nextURL
                continue
            }

            let bodyString: String
            if responseType == "base64" {
                bodyString = data.base64EncodedString()
            } else {
                bodyString = Self.decodeHTTPText(data: data, response: httpRes)
            }

            // Detect Cloudflare / DDoS-Guard challenge page
            if httpRes.statusCode == 403 || httpRes.statusCode == 503 || httpRes.statusCode == 429 {
                let serverHeader = outHeaders["server"] ?? ""
                let cfMitigated = outHeaders["cf-mitigated"] ?? ""
                let probeSnippet = String(bodyString.prefix(4096))
                let looksLikeCF = cfMitigated == "challenge"
                    || ((serverHeader.localizedCaseInsensitiveContains("cloudflare") || outHeaders["cf-ray"] != nil)
                        && (probeSnippet.contains("Just a moment")
                            || probeSnippet.contains("Attention Required")
                            || probeSnippet.contains("cf-browser-verification")
                            || probeSnippet.contains("challenges.cloudflare.com")))
                if looksLikeCF {
                    throw ParkPluginError(
                        code: "CLOUDFLARE",
                        message: "站点触发了 Cloudflare 验证，请点击「内置网页过盾」完成验证后自动同步 Cookie",
                        url: currentURL.absoluteString,
                        status: httpRes.statusCode,
                        sourceKey: sourceKey
                    )
                }
            }

            return ParkNativeHTTPResponse(
                status: httpRes.statusCode,
                headers: outHeaders,
                body: bodyString,
                url: httpRes.url?.absoluteString ?? currentURL.absoluteString
            )
        }

        throw ParkPluginError(code: "NETWORK", message: "重定向次数过多", url: initialURL.absoluteString, sourceKey: sourceKey)
    }

    // MARK: - Smart Text Charset Decoder (UTF-8 + GB18030/GBK/GB2312 + Big5 + Shift-JIS)

    nonisolated static func decodeHTTPText(data: Data, response: HTTPURLResponse?) -> String {
        guard !data.isEmpty else { return "" }

        // 1. Explicit HTTP Content-Type charset
        if let iana = response?.textEncodingName,
           let enc = nsStringEncoding(fromIANA: iana),
           let decoded = String(data: data, encoding: enc) {
            return decoded
        }

        // 2. HTML <meta charset="..."> hint in first 2 KB (crucial for GBK Chinese novel boards like cool18)
        let prefixASCII = String(decoding: data.prefix(2048), as: UTF8.self)
        if let metaRange = prefixASCII.range(of: #"charset\s*=\s*["']?([A-Za-z0-9_\-]+)"#, options: [.regularExpression, .caseInsensitive]) {
            let matched = String(prefixASCII[metaRange])
            if let eqIdx = matched.firstIndex(of: "=") {
                let charset = matched[matched.index(after: eqIdx)...]
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \"';"))
                if let enc = nsStringEncoding(fromIANA: charset),
                   let decoded = String(data: data, encoding: enc) {
                    return decoded
                }
            }
        }

        // 3. Valid UTF-8
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }

        // 4. GB18030 (superset of GBK and GB2312)
        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            )
        )
        if let gb = String(data: data, encoding: gb18030) {
            return gb
        }

        // 5. Big5
        let big5 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.big5.rawValue)
            )
        )
        if let b5 = String(data: data, encoding: big5) {
            return b5
        }

        // 6. ISO-8859-1 lossless byte fallback
        return String(data: data, encoding: .isoLatin1) ?? String(decoding: data, as: UTF8.self)
    }

    nonisolated private static func nsStringEncoding(fromIANA name: String) -> String.Encoding? {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "utf-8" || lower == "utf8" { return .utf8 }
        if lower == "gb2312" || lower == "gbk" || lower == "gb18030" {
            return String.Encoding(
                rawValue: CFStringConvertEncodingToNSStringEncoding(
                    CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
                )
            )
        }
        let cfEnc = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        guard cfEnc != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEnc))
    }

    // MARK: - Headless WebKit Browser-Mode Fetch (Per-Site Isolated + Serialized + Timeout)

    private func performBrowserFetch(
        url: URL,
        originString: String?,
        method: String,
        headers: [String: String],
        bodyString: String?,
        responseType: String,
        sourceKey: String,
        timeout: TimeInterval
    ) async throws -> ParkNativeHTTPResponse {
        let originURL: URL
        if let originString, let o = URL(string: originString) {
            originURL = o
        } else {
            var comps = URLComponents()
            comps.scheme = url.scheme
            comps.host = url.host
            comps.port = url.port
            originURL = comps.url ?? url
        }

        try ParkNetworkSecurity.validatePublicURL(originURL, sourceKey: sourceKey)

        await prepareWebKitCookies(for: sourceKey)
        let ua = effectiveUserAgent(for: sourceKey)

        let res = try await ParkWebKitBrowserFetcher.shared.fetch(
            url: url,
            origin: originURL,
            sourceKey: sourceKey,
            method: method,
            headers: headers,
            body: bodyString,
            responseType: responseType,
            userAgent: ua,
            timeout: timeout
        )

        if let finalURL = URL(string: res.url) {
            try ParkNetworkSecurity.validatePublicURL(finalURL, sourceKey: sourceKey)
        }

        let domainsToImport = sourceCookieDomains[sourceKey] ?? (url.host.map { [$0] } ?? [])
        _ = await importCookiesFromWebKit(for: sourceKey, domains: domainsToImport, fallbackHost: url.host)
        return res
    }

    // MARK: - Internal Cookie Persistence (Keychain Primary + Legacy Migration Cleanup)

    private func legacyJarFile(for sourceKey: String) -> URL {
        let safe = sourceKey.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
        return cookiesRoot.appendingPathComponent("\(safe).json")
    }

    private func loadJar(for sourceKey: String) -> [ParkPersistedCookie] {
        if let mem = cookieJars[sourceKey] { return mem }

        let decoded: [ParkPersistedCookie]
        let legacyFile = legacyJarFile(for: sourceKey)

        if let kcData = ParkCookieKeychainStore.load(for: sourceKey),
           let kcCookies = try? JSONDecoder().decode([ParkPersistedCookie].self, from: kcData) {
            decoded = kcCookies
            if FileManager.default.fileExists(atPath: legacyFile.path) {
                try? FileManager.default.removeItem(at: legacyFile)
            }
        } else if let fileData = try? Data(contentsOf: legacyFile),
                  let legacyCookies = try? JSONDecoder().decode([ParkPersistedCookie].self, from: fileData) {
            decoded = legacyCookies
            // One-time migration from legacy plaintext cookie file into Keychain; remove plaintext file on success.
            let status = ParkCookieKeychainStore.save(fileData, for: sourceKey)
            if status == errSecSuccess {
                try? FileManager.default.removeItem(at: legacyFile)
            }
        } else {
            cookieJars[sourceKey] = []
            return []
        }

        let now = Date().timeIntervalSince1970
        let active = decoded.filter {
            ($0.expiresAt == nil || $0.expiresAt! > now)
                && ParkNetworkSecurity.isValidCookieHost($0.domain)
        }
        cookieJars[sourceKey] = active
        return active
    }

    private func saveJar(_ jar: [ParkPersistedCookie], for sourceKey: String) {
        cookieJars[sourceKey] = jar
        let legacyFile = legacyJarFile(for: sourceKey)
        if jar.isEmpty {
            ParkCookieKeychainStore.delete(for: sourceKey)
            try? FileManager.default.removeItem(at: legacyFile)
            return
        }
        guard let data = try? JSONEncoder().encode(jar) else { return }
        let status = ParkCookieKeychainStore.save(data, for: sourceKey)
        if status == errSecSuccess {
            try? FileManager.default.removeItem(at: legacyFile)
        } else {
            #if DEBUG
            if allowFileFallbackInTests {
                try? ParkStorageProtection.writeProtected(data, to: legacyFile)
            }
            #endif
        }
    }

    private func matchingCookieMap(for sourceKey: String, url: URL) -> [String: String] {
        let jar = loadJar(for: sourceKey)
        // Sort more specific paths first, matching `host.mjs`
        let matching = jar
            .filter { $0.matches(url: url) }
            .sorted { $0.path.count > $1.path.count }
        var out: [String: String] = [:]
        for c in matching where out[c.name] == nil {
            out[c.name] = c.value
        }
        return out
    }

    private func storeResponseCookies(from response: HTTPURLResponse, forURL url: URL, sourceKey: String) {
        guard let rawHost = url.host, isDomainAllowedForCookies(rawHost, sourceKey: sourceKey) else {
            return
        }
        var headers: [String: String] = [:]
        for (k, v) in response.allHeaderFields {
            if let ks = k as? String, let vs = v as? String {
                headers[ks] = vs
            }
        }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: headers, for: url)
        guard !cookies.isEmpty else { return }

        let allowedZones = ParkNetworkSecurity.allowedCookieZones(
            domains: sourceCookieDomains[sourceKey] ?? [],
            fallbackHost: rawHost
        )
        guard !allowedZones.isEmpty else { return }

        var jar = loadJar(for: sourceKey)
        var toSync: [HTTPCookie] = []
        for hc in cookies {
            guard ParkNetworkSecurity.cookieDomain(hc.domain, matchesAllowedZones: allowedZones) else {
                continue
            }
            jar.removeAll { $0.name == hc.name && $0.domain.lowercased() == hc.domain.lowercased() && $0.path == hc.path }
            jar.append(ParkPersistedCookie(
                name: hc.name,
                value: hc.value,
                domain: hc.domain,
                path: hc.path,
                isSecure: hc.isSecure,
                expiresAt: hc.expiresDate?.timeIntervalSince1970
            ))
            toSync.append(hc)
        }
        guard !toSync.isEmpty else { return }
        saveJar(jar, for: sourceKey)
        let targetSource = sourceKey
        let cookiesToSync = toSync
        Task { await Self.pushCookiesToWebKit(cookiesToSync, for: targetSource) }
    }

    @MainActor
    private static func readAllWebKitCookies(for sourceKey: String) async -> [HTTPCookie] {
        let store = websiteDataStore(for: sourceKey).httpCookieStore
        return await withCheckedContinuation { cont in
            store.getAllCookies { cookies in
                cont.resume(returning: cookies)
            }
        }
    }

    @MainActor
    private static func pushCookiesToWebKit(_ cookies: [HTTPCookie], for sourceKey: String) async {
        let store = websiteDataStore(for: sourceKey).httpCookieStore
        for c in cookies {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                store.setCookie(c) { cont.resume() }
            }
        }
    }

    @MainActor
    private static func clearWebKitCookies(matchingHost host: String, for sourceKey: String) async {
        let cleanHost = ParkNetworkSecurity.normalizeHost(host)
        guard !cleanHost.isEmpty else { return }
        let store = websiteDataStore(for: sourceKey).httpCookieStore
        let all = await readAllWebKitCookies(for: sourceKey)
        for c in all {
            let d = ParkNetworkSecurity.normalizeHost(c.domain)
            if cleanHost == d || cleanHost.hasSuffix("." + d) {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    store.delete(c) { cont.resume() }
                }
            }
        }
    }
}

// MARK: - Serialized Per-Site WebKit Fetch Helper (`mode: "browser"`)

@MainActor
private final class ParkWebKitBrowserFetcher: NSObject, WKNavigationDelegate {
    static let shared = ParkWebKitBrowserFetcher()

    private var activeWebView: WKWebView?
    private var activeSourceKey: String?
    private var activeOriginHost: String?
    private var activeWebViewLoaded = false
    private var loadContinuation: CheckedContinuation<Void, Error>?
    private var loadTimeoutTask: Task<Void, Never>?

    private var isBusy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func fetch(
        url: URL,
        origin: URL,
        sourceKey: String,
        method: String,
        headers: [String: String],
        body: String?,
        responseType: String,
        userAgent: String,
        timeout: TimeInterval
    ) async throws -> ParkNativeHTTPResponse {
        await acquireTurn()
        defer { releaseTurn() }
        try Task.checkCancellation()

        let clampedTimeout = max(3.0, min(60.0, timeout))
        let wv = try await ensureWebView(for: origin, sourceKey: sourceKey, userAgent: userAgent, timeout: clampedTimeout)
        try Task.checkCancellation()

        let js = """
        const controller = new AbortController();
        const timerId = setTimeout(() => controller.abort(), Math.max(1000, Math.min(60000, timeoutMs)));
        try {
            const opts = {
                method: method,
                headers: headers || {},
                credentials: 'include',
                signal: controller.signal,
            };
            if (body !== null && body !== undefined && method !== 'GET' && method !== 'HEAD') {
                opts.body = body;
            }
            const res = await fetch(targetUrl, opts);
            const outHeaders = {};
            res.headers.forEach((v, k) => { outHeaders[k] = v; });
            let outBody = '';
            if (responseType === 'base64') {
                const buf = new Uint8Array(await res.arrayBuffer());
                let bin = '';
                for (let i = 0; i < buf.length; i += 8192) {
                    bin += String.fromCharCode(...buf.subarray(i, i + 8192));
                }
                outBody = btoa(bin);
            } else {
                outBody = await res.text();
            }
            return JSON.stringify({
                ok: true,
                status: res.status,
                headers: outHeaders,
                body: outBody,
                url: res.url || targetUrl
            });
        } catch (err) {
            const isAbort = !!(err && (err.name === 'AbortError' || String(err).includes('AbortError')));
            return JSON.stringify({
                ok: false,
                timeout: isAbort,
                message: isAbort ? '浏览器模式请求超时' : String((err && err.message) || err)
            });
        } finally {
            clearTimeout(timerId);
        }
        """

        let rawAny = try await wv.callAsyncJavaScript(
            js,
            arguments: [
                "targetUrl": url.absoluteString,
                "method": method,
                "headers": headers,
                "body": body as Any,
                "responseType": responseType,
                "timeoutMs": Int(clampedTimeout * 1000.0),
            ],
            in: nil,
            contentWorld: .page
        )
        guard let jsonStr = rawAny as? String,
              let data = jsonStr.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ParkPluginError(code: "NETWORK", message: "浏览器模式请求失败", url: url.absoluteString, sourceKey: sourceKey)
        }
        if (parsed["ok"] as? Bool) == false {
            let timedOut = (parsed["timeout"] as? Bool) == true
            let msg = ParkJSON.string(parsed["message"]) ?? "浏览器模式请求失败"
            throw ParkPluginError(
                code: timedOut ? "TIMEOUT" : "NETWORK",
                message: msg,
                url: url.absoluteString,
                sourceKey: sourceKey
            )
        }
        return ParkNativeHTTPResponse(
            status: ParkJSON.int(parsed["status"]) ?? 200,
            headers: ParkJSON.stringDict(parsed["headers"]),
            body: ParkJSON.string(parsed["body"]) ?? "",
            url: ParkJSON.string(parsed["url"]) ?? url.absoluteString
        )
    }

    private func acquireTurn() async {
        if !isBusy {
            isBusy = true
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            waiters.append(cont)
        }
    }

    private func releaseTurn() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            isBusy = false
        }
    }

    private func ensureWebView(
        for origin: URL,
        sourceKey: String,
        userAgent: String,
        timeout: TimeInterval
    ) async throws -> WKWebView {
        let originHost = origin.host?.lowercased()
        if let existing = activeWebView,
           activeWebViewLoaded,
           activeSourceKey == sourceKey,
           activeOriginHost == originHost {
            existing.customUserAgent = userAgent
            return existing
        }

        resetActiveWebView()

        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = ParkNetwork.websiteDataStore(for: sourceKey)
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.customUserAgent = userAgent
        wv.navigationDelegate = self
        activeWebView = wv
        activeSourceKey = sourceKey
        activeOriginHost = originHost
        activeWebViewLoaded = false

        let navTimeout = min(timeout, 15.0)
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.loadContinuation = cont
                self.loadTimeoutTask?.cancel()
                self.loadTimeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(navTimeout))
                    self?.completePendingLoad(with: .failure(
                        ParkPluginError(
                            code: "TIMEOUT",
                            message: "浏览器会话初始化超时",
                            url: origin.absoluteString,
                            sourceKey: sourceKey
                        )
                    ))
                }
                wv.loadHTMLString("<!doctype html><html><body></body></html>", baseURL: origin)
            }
            activeWebViewLoaded = true
            return wv
        } catch {
            resetActiveWebView()
            throw error
        }
    }

    private func resetActiveWebView() {
        loadTimeoutTask?.cancel()
        loadTimeoutTask = nil
        if let pending = loadContinuation {
            loadContinuation = nil
            pending.resume(throwing: CancellationError())
        }
        activeWebView?.navigationDelegate = nil
        activeWebView?.stopLoading()
        activeWebView = nil
        activeSourceKey = nil
        activeOriginHost = nil
        activeWebViewLoaded = false
    }

    private func completePendingLoad(with result: Result<Void, Error>) {
        loadTimeoutTask?.cancel()
        loadTimeoutTask = nil
        guard let cont = loadContinuation else { return }
        loadContinuation = nil
        switch result {
        case .success:
            cont.resume()
        case .failure(let error):
            cont.resume(throwing: error)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url else {
            return .cancel
        }
        if url.absoluteString == "about:blank" {
            return .allow
        }
        if (try? ParkNetworkSecurity.validatePublicURL(url, sourceKey: activeSourceKey)) != nil {
            return .allow
        }
        return .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        completePendingLoad(with: .success(()))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        completePendingLoad(with: .failure(error))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        completePendingLoad(with: .failure(error))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        resetActiveWebView()
    }
}
