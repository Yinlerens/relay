import CoreFoundation
import Foundation
import WebKit

private final class ParkNoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Return nil so ParkNetwork handles per-hop cookies and `followRedirects: false` cleanly.
        completionHandler(nil)
    }
}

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
        guard let host = url.host?.lowercased() else { return false }
        let dom = domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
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

/// Manages per-source cookie isolation, bidirectional sync with `WKWebsiteDataStore.default()`,
/// multi-hop native HTTP requests, GB18030/GBK/Big5/UTF-8 text decoding, and WebKit browser-mode fallback.
actor ParkNetwork {
    static let shared = ParkNetwork()

    static let fallbackUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.4 Mobile/15E148 Safari/604.1"

    private let session: URLSession
    private let delegate = ParkNoRedirectSessionDelegate()
    private let cookiesRoot: URL
    private var cookieJars: [String: [ParkPersistedCookie]] = [:]
    private var defaultUserAgent: String = ParkNetwork.fallbackUserAgent
    private var sourceUserAgents: [String: String] = [:]

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 45
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.cookiesRoot = appSupport.appendingPathComponent("RelayPark/cookies", isDirectory: true)
        try? FileManager.default.createDirectory(at: cookiesRoot, withIntermediateDirectories: true)
    }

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

        switch op {
        case "get":
            return .map(matchingCookieMap(for: source, url: url))

        case "set":
            let host = url.host?.lowercased() ?? ""
            guard !host.isEmpty else { return .bool(false) }
            var jar = loadJar(for: source)
            var toSync: [HTTPCookie] = []
            for (name, value) in incomingCookies {
                jar.removeAll { $0.name == name && $0.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) == host }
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
                await Self.pushCookiesToWebKit(toSync)
            }
            return .bool(true)

        case "clear":
            let host = url.host?.lowercased() ?? ""
            var jar = loadJar(for: source)
            jar.removeAll { c in
                let d = c.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                return host == d || host.hasSuffix("." + d)
            }
            saveJar(jar, for: source)
            await Self.clearWebKitCookies(matchingHost: host)
            return .bool(true)

        default:
            return .none
        }
    }

    func cookieHeaderString(for sourceKey: String, url: URL) -> String? {
        let map = matchingCookieMap(for: sourceKey, url: url)
        guard !map.isEmpty else { return nil }
        return map.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    /// Exports source cookies to `WKWebsiteDataStore.default()` before opening `ParkSiteWebSheet`.
    func prepareWebKitCookies(for sourceKey: String) async {
        let jar = loadJar(for: sourceKey)
        let httpCookies = jar.compactMap { $0.toHTTPCookie() }
        if !httpCookies.isEmpty {
            await Self.pushCookiesToWebKit(httpCookies)
        }
    }

    /// Imports cookies back from `WKWebsiteDataStore.default()` after the user logs in or clears Cloudflare in `ParkSiteWebSheet`.
    func importCookiesFromWebKit(for sourceKey: String, domains: [String], fallbackHost: String?) async -> Int {
        let allCookies = await Self.readAllWebKitCookies()
        var allowedZones = domains.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "*.")) }.filter { !$0.isEmpty }
        if let fh = fallbackHost?.lowercased(), !fh.isEmpty {
            let parts = fh.split(separator: ".")
            let base = parts.count >= 2 ? parts.suffix(2).joined(separator: ".") : fh
            if !allowedZones.contains(base) { allowedZones.append(base) }
        }
        guard !allowedZones.isEmpty else { return 0 }

        var jar = loadJar(for: sourceKey)
        var imported = 0
        for hc in allCookies {
            let cDom = hc.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let matched = allowedZones.contains { zone in
                cDom == zone || cDom.hasSuffix("." + zone) || zone.hasSuffix("." + cDom)
            }
            guard matched else { continue }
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
        guard let url = URL(string: domainUrlString), let host = url.host?.lowercased(), !host.isEmpty else { return 0 }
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
                domain: "." + host.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression),
                path: "/",
                isSecure: true,
                expiresAt: Date().addingTimeInterval(86400 * 365).timeIntervalSince1970
            )
            jar.append(entry)
            if let hc = entry.toHTTPCookie() { toSync.append(hc) }
            count += 1
        }
        saveJar(jar, for: sourceKey)
        if !toSync.isEmpty { await Self.pushCookiesToWebKit(toSync) }
        return count
    }

    // MARK: - HTTP Request Bridge (`Park.__native.request(opts)`)

    func performJSRequest(_ req: ParkNativeHTTPRequest) async throws -> ParkNativeHTTPResponse {
        guard !req.url.isEmpty,
              let initialURL = URL(string: req.url),
              let scheme = initialURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw ParkPluginError(code: "CONFIG", message: "请求地址无效")
        }

        let source = req.source
        let mode = req.mode
        let methodInput = req.method
        let headersInput = req.headers
        let responseType = req.responseType
        let followRedirects = req.followRedirects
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

        // If plugin explicitly requested `mode == "browser"` for GET/POST text fetch, try WebKit same-origin fetch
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

            // Capture Set-Cookie headers on every hop (including 302 login redirects!)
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

    // MARK: - Headless WebKit Browser-Mode Fetch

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
        await prepareWebKitCookies(for: sourceKey)
        let ua = effectiveUserAgent(for: sourceKey)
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

        let res = try await ParkWebKitBrowserFetcher.shared.fetch(
            url: url,
            origin: originURL,
            method: method,
            headers: headers,
            body: bodyString,
            responseType: responseType,
            userAgent: ua,
            timeout: timeout
        )
        if let host = url.host {
            _ = await importCookiesFromWebKit(for: sourceKey, domains: [host], fallbackHost: host)
        }
        return res
    }

    // MARK: - Internal Cookie Persistence

    private func jarFile(for sourceKey: String) -> URL {
        let safe = sourceKey.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
        return cookiesRoot.appendingPathComponent("\(safe).json")
    }

    private func loadJar(for sourceKey: String) -> [ParkPersistedCookie] {
        if let mem = cookieJars[sourceKey] { return mem }
        let file = jarFile(for: sourceKey)
        guard let data = try? Data(contentsOf: file),
              let decoded = try? JSONDecoder().decode([ParkPersistedCookie].self, from: data) else {
            cookieJars[sourceKey] = []
            return []
        }
        let now = Date().timeIntervalSince1970
        let active = decoded.filter { $0.expiresAt == nil || $0.expiresAt! > now }
        cookieJars[sourceKey] = active
        return active
    }

    private func saveJar(_ jar: [ParkPersistedCookie], for sourceKey: String) {
        cookieJars[sourceKey] = jar
        let file = jarFile(for: sourceKey)
        if let data = try? JSONEncoder().encode(jar) {
            try? data.write(to: file, options: .atomic)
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
        var headers: [String: String] = [:]
        for (k, v) in response.allHeaderFields {
            if let ks = k as? String, let vs = v as? String {
                headers[ks] = vs
            }
        }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: headers, for: url)
        guard !cookies.isEmpty else { return }
        var jar = loadJar(for: sourceKey)
        var toSync: [HTTPCookie] = []
        for hc in cookies {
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
        saveJar(jar, for: sourceKey)
        Task { await Self.pushCookiesToWebKit(toSync) }
    }

    @MainActor
    private static func readAllWebKitCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { cont in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                cont.resume(returning: cookies)
            }
        }
    }

    @MainActor
    private static func pushCookiesToWebKit(_ cookies: [HTTPCookie]) async {
        let store = WKWebsiteDataStore.default().httpCookieStore
        for c in cookies {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                store.setCookie(c) { cont.resume() }
            }
        }
    }

    @MainActor
    private static func clearWebKitCookies(matchingHost host: String) async {
        guard !host.isEmpty else { return }
        let store = WKWebsiteDataStore.default().httpCookieStore
        let all = await readAllWebKitCookies()
        for c in all {
            let d = c.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if host == d || host.hasSuffix("." + d) {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    store.delete(c) { cont.resume() }
                }
            }
        }
    }
}

// MARK: - Same-Origin WebKit Fetch Helper (`mode: "browser"`)

@MainActor
private final class ParkWebKitBrowserFetcher: NSObject, WKNavigationDelegate {
    static let shared = ParkWebKitBrowserFetcher()

    private var activeWebView: WKWebView?
    private var activeOriginHost: String?
    private var loadContinuation: CheckedContinuation<Void, Never>?

    func fetch(
        url: URL,
        origin: URL,
        method: String,
        headers: [String: String],
        body: String?,
        responseType: String,
        userAgent: String,
        timeout: TimeInterval
    ) async throws -> ParkNativeHTTPResponse {
        let wv = try await ensureWebView(for: origin, userAgent: userAgent)
        let js = """
        const opts = {
            method: method,
            headers: headers || {},
            credentials: 'include',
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
        return JSON.stringify({ status: res.status, headers: outHeaders, body: outBody, url: res.url || targetUrl });
        """

        let rawAny = try await wv.callAsyncJavaScript(
            js,
            arguments: [
                "targetUrl": url.absoluteString,
                "method": method,
                "headers": headers,
                "body": body as Any,
                "responseType": responseType,
            ],
            in: nil,
            contentWorld: .page
        )
        guard let jsonStr = rawAny as? String,
              let data = jsonStr.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ParkPluginError(code: "NETWORK", message: "浏览器模式请求失败", url: url.absoluteString)
        }
        return ParkNativeHTTPResponse(
            status: ParkJSON.int(parsed["status"]) ?? 200,
            headers: ParkJSON.stringDict(parsed["headers"]),
            body: ParkJSON.string(parsed["body"]) ?? "",
            url: ParkJSON.string(parsed["url"]) ?? url.absoluteString
        )
    }

    private func ensureWebView(for origin: URL, userAgent: String) async throws -> WKWebView {
        if let existing = activeWebView, activeOriginHost == origin.host?.lowercased() {
            return existing
        }
        activeWebView?.navigationDelegate = nil
        activeWebView?.stopLoading()

        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.customUserAgent = userAgent
        wv.navigationDelegate = self
        activeWebView = wv
        activeOriginHost = origin.host?.lowercased()

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            self.loadContinuation = cont
            wv.loadHTMLString("<!doctype html><html><body></body></html>", baseURL: origin)
        }
        return wv
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loadContinuation?.resume()
        loadContinuation = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadContinuation?.resume()
        loadContinuation = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loadContinuation?.resume()
        loadContinuation = nil
    }
}
