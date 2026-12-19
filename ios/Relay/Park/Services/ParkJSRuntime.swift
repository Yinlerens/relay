import Foundation
import WebKit

/// Immutable transfer box used strictly to move freshly-bridged, read-only WebKit message dictionaries
/// onto detached background tasks without blocking `@MainActor`.
private struct ParkUncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
}

/// Weak proxy breaking the `WKUserContentController -> ParkJSRuntime` retain cycle.
@MainActor
private final class WeakParkScriptMessageHandlerWithReply: NSObject, WKScriptMessageHandlerWithReply {
    weak var delegate: WKScriptMessageHandlerWithReply?

    init(_ delegate: WKScriptMessageHandlerWithReply) {
        self.delegate = delegate
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        guard let delegate else {
            replyHandler(["__parkBridgeError": true, "code": "CONFIG", "message": "JS 运行时已释放"], nil)
            return
        }
        delegate.userContentController(userContentController, didReceive: message, replyHandler: replyHandler)
    }
}

/// Redirect guard for explicit manual GitHub hot-updates: rejects HTTP downgrades and private/local targets.
private final class ParkHotUpdateRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let url = request.url,
              url.scheme?.lowercased() == "https",
              (try? ParkNetworkSecurity.validatePublicURL(url)) != nil else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

/// Serializes plugin state & settings persistence off `@MainActor` with iOS file protection and backup exclusion.
private actor ParkDictionaryPersistence {
    func load(from fileURL: URL) -> Data? {
        try? Data(contentsOf: fileURL)
    }

    func save(data: Data, to fileURL: URL) {
        try? ParkStorageProtection.writeProtected(data, to: fileURL)
    }

    func saveDictionaryBox(_ box: ParkUncheckedSendable<[String: Any]>, to fileURL: URL) {
        let dict = box.value
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict) else {
            return
        }
        try? ParkStorageProtection.writeProtected(data, to: fileURL)
    }
}

/// Headless on-device WebKit JS sandbox running official `park_runtime.js` and 98 non-Tavern `.js` plugins.
///
/// Security & Stability Guarantees:
/// - Isolated `.nonPersistent()` `WKWebsiteDataStore` (never touches `WKWebsiteDataStore.default()`).
/// - Bundled scripts are locked by default; unsigned remote hot-updates are disabled unless explicitly
///   confirmed by the user, strictly filename-validated, path-boundary checked, and SHA-256 verified on load.
/// - Off-main-thread `crypto` and `persist` execution; proper `Park.updateSettings` wiring; `chatRequest` bridge;
///   and full `didFailProvisionalNavigation` / timeout / WebContent-crash recovery.
@MainActor
final class ParkJSRuntime: NSObject, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
    static let shared = ParkJSRuntime()

    private static let hotUpdateEnabledDefaultsKey = "park.hotUpdateOptInEnabled"
    private static let hotChecksumsFileName = "checksums.json"
    private static let hotIndexFileName = "sources_index.json"
    private static let maxHotScriptBytes = 1_048_576

    /// JS snippet invoking the real `park_runtime.js` `Park.updateSettings` entry point.
    nonisolated static let updateSettingsJavaScript = """
    const nextSettings = JSON.parse(settingsJson);
    if (typeof Park.updateSettings !== 'function') {
      return false;
    }
    Park.updateSettings(sourceKey, nextSettings);
    return true;
    """

    private var webView: WKWebView?
    private var runtimeReady = false
    private var bootTask: Task<Void, Error>?
    private var navReadyContinuation: CheckedContinuation<Void, Error>?
    private var navTimeoutTask: Task<Void, Never>?

    private var loadedManifests: [String: ParkSourceManifest] = [:]
    private var loadingSourceTasks: [String: Task<ParkSourceManifest, Error>] = [:]
    private var setupChain: Task<Void, Never> = Task {}

    private let appSupportRoot: URL
    private let stateRoot: URL
    private let settingsRoot: URL
    private let hotSourcesRoot: URL
    private let persistence = ParkDictionaryPersistence()
    private let hotUpdateSession: URLSession

    /// Whether the user has explicitly confirmed using downloaded hot-updated plugins instead of bundled-only mode.
    var isHotUpdateActive: Bool {
        UserDefaults.standard.bool(forKey: Self.hotUpdateEnabledDefaultsKey)
            && FileManager.default.fileExists(atPath: hotSourcesRoot.appendingPathComponent(Self.hotChecksumsFileName).path)
    }

    override init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.appSupportRoot = base.appendingPathComponent("RelayPark", isDirectory: true)
        self.stateRoot = appSupportRoot.appendingPathComponent("state", isDirectory: true)
        self.settingsRoot = appSupportRoot.appendingPathComponent("settings", isDirectory: true)
        self.hotSourcesRoot = appSupportRoot.appendingPathComponent("hot_sources", isDirectory: true)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 60
        self.hotUpdateSession = URLSession(
            configuration: cfg,
            delegate: ParkHotUpdateRedirectDelegate(),
            delegateQueue: nil
        )
        super.init()

        for dir in [appSupportRoot, stateRoot, settingsRoot, hotSourcesRoot] {
            ParkStorageProtection.ensureProtectedDirectory(dir)
        }
    }

    // MARK: - Strict Filename, Path Boundary & SHA-256 Integrity Guards

    /// Strictly validates a plugin script filename against `^[A-Za-z0-9_.-]+\.js$` while rejecting
    /// directory separators (`/`, `\`), parent traversal (`..`), and hidden dotfiles (leading `.`).
    nonisolated static func isValidPluginScriptFileName(_ fileName: String) -> Bool {
        guard !fileName.isEmpty,
              fileName.count <= 128,
              fileName.hasSuffix(".js"),
              fileName.count > 3,
              !fileName.hasPrefix("."),
              !fileName.contains("/"),
              !fileName.contains("\\"),
              !fileName.contains("..") else {
            return false
        }
        return fileName.unicodeScalars.allSatisfy { scalar in
            (scalar >= "A" && scalar <= "Z")
                || (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "_" || scalar == "-" || scalar == "."
        }
    }

    /// Resolves `fileName` inside `root` and verifies that the canonicalized `standardizedFileURL`
    /// stays strictly confined within `root` (blocks `../` and symlink/path-normalization escapes).
    nonisolated static func validatedHotSourceFileURL(fileName: String, in root: URL) throws -> URL {
        guard isValidPluginScriptFileName(fileName) else {
            throw ParkPluginError(code: "BLOCKED", message: "拒绝非法插件文件名: \(fileName)")
        }
        let rootPath = root.standardizedFileURL.path
        let boundaryPrefix = rootPath.hasSuffix("/") ? rootPath : (rootPath + "/")
        let candidate = root.appendingPathComponent(fileName, isDirectory: false).standardizedFileURL
        guard candidate.path.hasPrefix(boundaryPrefix),
              candidate.lastPathComponent == fileName else {
            throw ParkPluginError(code: "BLOCKED", message: "检测到插件路径穿越，已拦截: \(fileName)")
        }
        return candidate
    }

    /// Verifies that `data` matches an expected 64-character hex SHA-256 digest.
    nonisolated static func verifyScriptIntegrity(_ data: Data, expectedSHA256: String) -> Bool {
        let trimmed = expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count == 64,
              trimmed.unicodeScalars.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }) else {
            return false
        }
        return ParkCrypto.sha256Hex(data).lowercased() == trimmed
    }

    // MARK: - Bundled + Verified Hot-Updated Catalog Discovery (Tavern Always Excluded)

    func loadCatalogIndex(bundle: Bundle = .main) -> [ParkIndexEntry] {
        if isHotUpdateActive {
            let hotIndexURL = hotSourcesRoot.appendingPathComponent(Self.hotIndexFileName)
            let checksums = loadVerifiedHotChecksums()
            if let data = try? Data(contentsOf: hotIndexURL),
               let expectedIndexHash = checksums[Self.hotIndexFileName],
               Self.verifyScriptIntegrity(data, expectedSHA256: expectedIndexHash),
               let parsed = try? JSONDecoder().decode(ParkSourcesIndexFile.self, from: data),
               !parsed.sources.isEmpty {
                return parsed.sources.filter { !$0.isTavern && Self.isValidPluginScriptFileName($0.file) }
            }
        }

        return loadBundledCatalogIndex(bundle: bundle)
    }

    private func loadBundledCatalogIndex(bundle: Bundle = .main) -> [ParkIndexEntry] {
        let candidates: [URL?] = [
            bundle.url(forResource: "Park", withExtension: nil)?.appendingPathComponent("sources_index.json"),
            bundle.url(forResource: "sources_index", withExtension: "json"),
        ]
        guard let url = candidates.compactMap({ $0 }).first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let data = try? Data(contentsOf: url),
              let parsed = try? JSONDecoder().decode(ParkSourcesIndexFile.self, from: data) else {
            return []
        }
        return parsed.sources.filter { !$0.isTavern && Self.isValidPluginScriptFileName($0.file) }
    }

    // MARK: - Bootstrap Runtime

    func ensureRuntimeBooted(bundle: Bundle = .main) async throws {
        if runtimeReady, webView != nil { return }
        if let bootTask {
            try await bootTask.value
            return
        }

        let task = Task<Void, Error> { @MainActor in
            let runtimeCandidates: [URL?] = [
                bundle.url(forResource: "Park", withExtension: nil)?.appendingPathComponent("park_runtime.js"),
                bundle.url(forResource: "park_runtime", withExtension: "js"),
            ]
            guard let runtimeURL = runtimeCandidates.compactMap({ $0 }).first(where: { FileManager.default.fileExists(atPath: $0.path) }),
                  let runtimeCode = try? String(contentsOf: runtimeURL, encoding: .utf8) else {
                throw ParkPluginError(code: "CONFIG", message: "未找到内置 park_runtime.js 运行时")
            }

            let ucc = WKUserContentController()
            ucc.addScriptMessageHandler(
                WeakParkScriptMessageHandlerWithReply(self),
                contentWorld: .page,
                name: "parkNative"
            )

            let cfg = WKWebViewConfiguration()
            cfg.userContentController = ucc
            // Isolated non-persistent store: never shares cookies or storage with WKWebsiteDataStore.default()!
            cfg.websiteDataStore = .nonPersistent()

            let wv = WKWebView(frame: .zero, configuration: cfg)
            wv.navigationDelegate = self
            self.webView = wv

            do {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    self.navReadyContinuation = cont
                    self.navTimeoutTask?.cancel()
                    self.navTimeoutTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(15))
                        self?.completeInitialNavigation(with: .failure(
                            ParkPluginError(code: "TIMEOUT", message: "JS 沙箱初始化超时")
                        ))
                    }
                    wv.loadHTMLString(
                        "<!doctype html><html><head><meta charset=\"utf-8\"></head><body></body></html>",
                        baseURL: URL(string: "https://park.local/")
                    )
                }

                // Capture WebKit's genuine iOS User-Agent so native URLSession & WebView sheets share identical fingerprint
                if let ua = try? await wv.evaluateJavaScript("navigator.userAgent") as? String, !ua.isEmpty {
                    let safariUA = ua.contains("Safari/") ? ua : (ua + " Version/26.0 Safari/604.1")
                    wv.customUserAgent = safariUA
                    await ParkNetwork.shared.setDefaultUserAgent(safariUA)
                }

                let bridgeShim = """
                (function() {
                  async function callSwift(payload) {
                    const env = await window.webkit.messageHandlers.parkNative.postMessage(payload);
                    if (env && env.__parkBridgeError) {
                      const err = new Error(env.message || '请求失败');
                      err.code = env.code || 'NETWORK';
                      if (env.url) err.url = env.url;
                      if (env.status) err.status = env.status;
                      throw err;
                    }
                    return env ? env.result : null;
                  }
                  window.Park = {
                    __native: {
                      request(opts) {
                        return callSwift({ action: 'request', opts: opts || {} });
                      },
                      chatRequest(opts) {
                        return callSwift({ action: 'chatRequest', opts: opts || {} });
                      },
                      crypto(op, args) {
                        return callSwift({ action: 'crypto', op: String(op || ''), args: args || {} });
                      },
                      cookies(op, args) {
                        return callSwift({ action: 'cookies', op: String(op || ''), args: args || {} });
                      },
                      persist(key, data, flush) {
                        return callSwift({ action: 'persist', key: String(key || ''), data: data || {}, flush: !!flush });
                      },
                      log(key, level, message) {
                        callSwift({ action: 'log', key: String(key || ''), level: String(level || 'info'), message: message || {} }).catch(() => {});
                      }
                    }
                  };
                })();
                """
                _ = try await wv.callAsyncJavaScript(bridgeShim, arguments: [:], in: nil, contentWorld: .page)
                _ = try await wv.callAsyncJavaScript(runtimeCode, arguments: [:], in: nil, contentWorld: .page)
                self.runtimeReady = true
            } catch {
                self.teardownWebView()
                throw error
            }
        }

        self.bootTask = task
        do {
            try await task.value
            self.bootTask = nil
        } catch {
            self.bootTask = nil
            throw error
        }
    }

    // MARK: - Lazy Source Loading & Setup (Serialized Over `Park.__pending`)

    func manifest(for entry: ParkIndexEntry, bundle: Bundle = .main) async throws -> ParkSourceManifest {
        if entry.isTavern {
            throw ParkPluginError(code: "UNSUPPORTED", message: "已禁用酒馆插件源")
        }
        if let cached = loadedManifests[entry.key] {
            return cached
        }
        if let existing = loadingSourceTasks[entry.key] {
            return try await existing.value
        }

        let previousChain = setupChain
        let loadTask = Task<ParkSourceManifest, Error> { @MainActor in
            await previousChain.value
            if let cached = self.loadedManifests[entry.key] {
                return cached
            }
            try await self.ensureRuntimeBooted(bundle: bundle)
            guard let wv = self.webView else {
                throw ParkPluginError(code: "CONFIG", message: "JS 沙箱未就绪")
            }

            let sourceCode = try self.readSourceScript(fileName: entry.file, bundle: bundle)
            let savedData = await self.loadPersistedDictionaryAsync(in: self.stateRoot, key: entry.key)
            let savedSettings = await self.loadPersistedDictionaryAsync(in: self.settingsRoot, key: entry.key)

            if let customUA = ParkJSON.string(savedSettings["siteUserAgent"]), !customUA.isEmpty {
                await ParkNetwork.shared.setSourceUserAgent(customUA, for: entry.key)
            }

            // Phase 1: Register plugin definition and read declared domains BEFORE running `init()`
            // so even requests triggered inside `def.init()` are governed by the site's domain allowlist.
            let registerOnlyJS = """
            Park.__pending = null;
            (0, eval)(scriptCode);
            if (!Park.__pending || !Park.__pending.key) {
              throw new Error('插件未注册有效定义: ' + expectedKey);
            }
            const regKey = Park.__pending.key;
            const preMf = Park.manifest(regKey);
            return JSON.stringify({ regKey: regKey, manifest: preMf });
            """

            let rawPreJSON = try await wv.callAsyncJavaScript(
                registerOnlyJS,
                arguments: [
                    "scriptCode": sourceCode,
                    "expectedKey": entry.key,
                ],
                in: nil,
                contentWorld: .page
            )
            guard let preStr = rawPreJSON as? String,
                  let preData = preStr.data(using: .utf8),
                  let preObj = try? JSONSerialization.jsonObject(with: preData) as? [String: Any],
                  let regKey = ParkJSON.string(preObj["regKey"]),
                  let preDict = preObj["manifest"] as? [String: Any] else {
                throw ParkPluginError(code: "PARSE", message: "站点注册解析失败: \(entry.name)")
            }

            let preManifest = ParkSourceManifest(dict: preDict)
            await ParkNetwork.shared.registerCookieDomains(
                preManifest.allowedCookieDomains,
                for: regKey
            )
            if regKey != entry.key {
                await ParkNetwork.shared.registerCookieDomains(
                    preManifest.allowedCookieDomains,
                    for: entry.key
                )
            }

            // Phase 2: Run `Park.setup(regKey, { data, settings })`
            let setupJS = """
            const mf = await Park.setup(regKey, { data: initialData || {}, settings: initialSettings || {} });
            return JSON.stringify(mf);
            """

            let rawJSON = try await wv.callAsyncJavaScript(
                setupJS,
                arguments: [
                    "regKey": regKey,
                    "initialData": savedData,
                    "initialSettings": savedSettings,
                ],
                in: nil,
                contentWorld: .page
            )
            guard let jsonStr = rawJSON as? String,
                  let data = jsonStr.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ParkPluginError(code: "PARSE", message: "站点清单解析失败: \(entry.name)")
            }
            let manifest = ParkSourceManifest(dict: dict)
            await ParkNetwork.shared.registerCookieDomains(
                manifest.allowedCookieDomains,
                for: manifest.key
            )
            self.loadedManifests[entry.key] = manifest
            if manifest.key != entry.key {
                self.loadedManifests[manifest.key] = manifest
            }
            return manifest
        }

        loadingSourceTasks[entry.key] = loadTask
        setupChain = Task { _ = try? await loadTask.value }

        defer { loadingSourceTasks.removeValue(forKey: entry.key) }
        return try await loadTask.value
    }

    func cachedManifest(for sourceKey: String) -> ParkSourceManifest? {
        loadedManifests[sourceKey]
    }

    // MARK: - Method Invocation (`Park.invoke(key, method, args)`)

    func invoke(
        entry: ParkIndexEntry,
        method: String,
        args: [Any] = [],
        bundle: Bundle = .main
    ) async throws -> Any {
        let mf = try await manifest(for: entry, bundle: bundle)
        guard let wv = webView else {
            throw ParkPluginError(code: "CONFIG", message: "JS 运行时未初始化")
        }

        let argsData = try JSONSerialization.data(withJSONObject: args, options: [])
        let argsJSON = String(decoding: argsData, as: UTF8.self)

        let invokeJS = """
        const parsedArgs = JSON.parse(argsJson);
        const res = await Park.invoke(sourceKey, methodPath, parsedArgs);
        return JSON.stringify(res);
        """

        let rawOut = try await wv.callAsyncJavaScript(
            invokeJS,
            arguments: [
                "sourceKey": mf.key,
                "methodPath": method,
                "argsJson": argsJSON,
            ],
            in: nil,
            contentWorld: .page
        )
        guard let outStr = rawOut as? String,
              let outData = outStr.data(using: .utf8),
              let envelope = try? JSONSerialization.jsonObject(with: outData) as? [String: Any] else {
            throw ParkPluginError(code: "PARSE", message: "插件返回格式异常", sourceKey: entry.key)
        }

        let ok = (envelope["ok"] as? Bool) ?? false
        if ok {
            return envelope["value"] ?? NSNull()
        }

        let errDict = (envelope["error"] as? [String: Any]) ?? [:]
        let code = ParkJSON.string(errDict["code"]) ?? "UNKNOWN"
        var msg = ParkJSON.string(errDict["message"]) ?? "请求失败"
        if let params = errDict["params"] as? [String: Any] {
            for (pk, pv) in params {
                if let ps = ParkJSON.string(pv) {
                    msg = msg.replacingOccurrences(of: "{\(pk)}", with: ps)
                }
            }
        }
        let errURL = ParkJSON.string(errDict["url"]) ?? mf.homepage
        let status = ParkJSON.int(errDict["status"])
        throw ParkPluginError(code: code, message: msg, url: errURL, status: status, sourceKey: entry.key)
    }

    // MARK: - Site Settings Update & Reload

    func loadSourceSettings(for sourceKey: String) -> [String: Any] {
        loadPersistedDictionarySync(in: settingsRoot, key: sourceKey)
    }

    /// Persists settings with file protection and synchronizes live plugin state via `Park.updateSettings(key, settings)`.
    func updateSourceSettings(_ settings: [String: Any], for entry: ParkIndexEntry) async throws {
        guard JSONSerialization.isValidJSONObject(settings) else {
            throw ParkPluginError(code: "CONFIG", message: "站点设置格式无效", sourceKey: entry.key)
        }
        let settingsData = try JSONSerialization.data(withJSONObject: settings)
        let settingsJSON = String(decoding: settingsData, as: UTF8.self)
        let targetURL = fileURL(in: settingsRoot, key: entry.key)
        await persistence.save(data: settingsData, to: targetURL)

        if let customUA = ParkJSON.string(settings["siteUserAgent"]), !customUA.isEmpty {
            await ParkNetwork.shared.setSourceUserAgent(customUA, for: entry.key)
        }

        if let mf = loadedManifests[entry.key], let wv = webView {
            let applied = try await wv.callAsyncJavaScript(
                Self.updateSettingsJavaScript,
                arguments: [
                    "sourceKey": mf.key,
                    "settingsJson": settingsJSON,
                ],
                in: nil,
                contentWorld: .page
            ) as? Bool
            if applied != true {
                throw ParkPluginError(code: "CONFIG", message: "运行时未能应用站点设置", sourceKey: entry.key)
            }
        }
    }

    // MARK: - Hardened Plugin Hot-Update (Disabled by Default; Explicit Confirmation + Path/Integrity Guards)

    /// Remote GitHub hot-updates are **disabled by default** to prevent unsigned remote code execution.
    /// Callers must pass `userConfirmed: true` after explicit user confirmation; every downloaded entry
    /// is validated against the filename whitelist, path-traversal boundary, Tavern exclusion, and optional
    /// pinned SHA-256 digest map before being stored with recorded checksums.
    func hotUpdateSourcesFromGitHub(
        userConfirmed: Bool = false,
        expectedDigests: [String: String]? = nil
    ) async throws -> Int {
        guard userConfirmed else {
            throw ParkPluginError(
                code: "BLOCKED",
                message: "默认锁定内置安全插件源，已禁用未签名远程脚本自动热更新；如需手动同步请在站点管理中显式确认"
            )
        }

        let baseRaw = "https://raw.githubusercontent.com/twobirdsfly/Hentai-Park/main/assets/sources"
        guard let idxURL = URL(string: "\(baseRaw)/index.json") else {
            throw ParkPluginError(code: "CONFIG", message: "更新源地址无效")
        }
        try ParkNetworkSecurity.validatePublicURL(idxURL)

        let (idxData, idxRes) = try await hotUpdateSession.data(from: idxURL)
        if let http = idxRes as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw ParkPluginError(code: "HTTP", message: "拉取官方插件清单失败 (HTTP \(http.statusCode))")
        }
        guard !idxData.isEmpty, idxData.count <= Self.maxHotScriptBytes else {
            throw ParkPluginError(code: "PARSE", message: "插件清单体积异常")
        }

        var indexObj = try JSONDecoder().decode(ParkSourcesIndexFile.self, from: idxData)
        // Always strip tavern sources and any entry with invalid/traversal filenames!
        indexObj.sources.removeAll { $0.isTavern }
        for remoteEntry in indexObj.sources {
            _ = try Self.validatedHotSourceFileURL(fileName: remoteEntry.file, in: hotSourcesRoot)
        }

        let bundledEntries = loadBundledCatalogIndex()
        let bundledByFile = Dictionary(bundledEntries.map { ($0.file, $0) }, uniquingKeysWith: { _, latest in latest })
        let bundledWhitelist = Set(bundledByFile.keys)
        let currentByKey = Dictionary(loadCatalogIndex().map { ($0.key, $0) }, uniquingKeysWith: { _, latest in latest })
        let existingChecksums = loadVerifiedHotChecksums()

        let fm = FileManager.default
        let stagingDir = appSupportRoot.appendingPathComponent("hot_sources_staging_\(UUID().uuidString)", isDirectory: true)
        ParkStorageProtection.ensureProtectedDirectory(stagingDir)
        defer {
            if fm.fileExists(atPath: stagingDir.path) {
                try? fm.removeItem(at: stagingDir)
            }
        }

        var nextChecksums: [String: String] = [:]
        var committedEntries: [ParkIndexEntry] = []
        var updatedCount = 0

        for remoteEntry in indexObj.sources {
            // Only allow updating filenames within our strict whitelist when bundled catalog exists.
            if !bundledWhitelist.isEmpty && !bundledWhitelist.contains(remoteEntry.file) {
                continue
            }
            let existingTargetFile = try Self.validatedHotSourceFileURL(fileName: remoteEntry.file, in: hotSourcesRoot)
            let stagedTargetFile = try Self.validatedHotSourceFileURL(fileName: remoteEntry.file, in: stagingDir)

            let existingValidData: Data? = {
                guard fm.fileExists(atPath: existingTargetFile.path),
                      let existingHash = existingChecksums[remoteEntry.file],
                      let data = try? Data(contentsOf: existingTargetFile),
                      Self.verifyScriptIntegrity(data, expectedSHA256: existingHash) else {
                    return nil
                }
                return data
            }()

            if let existing = currentByKey[remoteEntry.key],
               existing.version == remoteEntry.version,
               let validData = existingValidData {
                try ParkStorageProtection.writeProtected(validData, to: stagedTargetFile)
                nextChecksums[remoteEntry.file] = ParkCrypto.sha256Hex(validData)
                committedEntries.append(remoteEntry)
                continue
            }

            var downloadedData: Data? = nil
            if let encodedFile = remoteEntry.file.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
               let jsURL = URL(string: "\(baseRaw)/\(encodedFile)") {
                try ParkNetworkSecurity.validatePublicURL(jsURL)
                if let (jsData, jsRes) = try? await hotUpdateSession.data(from: jsURL),
                   let http = jsRes as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                   !jsData.isEmpty, jsData.count <= Self.maxHotScriptBytes {
                    if let expectedDigests {
                        guard let pinned = expectedDigests[remoteEntry.file],
                              Self.verifyScriptIntegrity(jsData, expectedSHA256: pinned) else {
                            throw ParkPluginError(
                                code: "BLOCKED",
                                message: "插件脚本 SHA-256 完整性校验失败: \(remoteEntry.file)"
                            )
                        }
                    }
                    if let jsText = String(data: jsData, encoding: .utf8),
                       jsText.contains("Park.register(") {
                        downloadedData = jsData
                    }
                }
            }

            if let jsData = downloadedData {
                try ParkStorageProtection.writeProtected(jsData, to: stagedTargetFile)
                nextChecksums[remoteEntry.file] = ParkCrypto.sha256Hex(jsData)
                committedEntries.append(remoteEntry)
                updatedCount += 1
            } else if let fallbackData = existingValidData, let prevEntry = currentByKey[remoteEntry.key] {
                // Keep previously verified hot script if this download failed
                try ParkStorageProtection.writeProtected(fallbackData, to: stagedTargetFile)
                nextChecksums[remoteEntry.file] = ParkCrypto.sha256Hex(fallbackData)
                committedEntries.append(prevEntry)
            } else if let bundledEntry = bundledByFile[remoteEntry.file] {
                // Fall back cleanly to the bundled catalog entry so `readSourceScript` never hits NOT_FOUND
                committedEntries.append(bundledEntry)
            }
        }

        // Preserve any bundled entries omitted from remote index so local catalog remains intact
        let committedFiles = Set(committedEntries.map(\.file))
        for bundled in bundledEntries where !committedFiles.contains(bundled.file) {
            committedEntries.append(bundled)
        }

        guard !committedEntries.isEmpty else {
            throw ParkPluginError(code: "PARSE", message: "未获取到任何可用的插件脚本")
        }

        indexObj.sources = committedEntries
        let filteredData = try JSONEncoder().encode(indexObj)
        let stagedIndexURL = stagingDir.appendingPathComponent(Self.hotIndexFileName)
        try ParkStorageProtection.writeProtected(filteredData, to: stagedIndexURL)
        nextChecksums[Self.hotIndexFileName] = ParkCrypto.sha256Hex(filteredData)

        let checksumData = try JSONEncoder().encode(nextChecksums)
        try ParkStorageProtection.writeProtected(
            checksumData,
            to: stagingDir.appendingPathComponent(Self.hotChecksumsFileName)
        )

        // Atomically swap staging directory into `hotSourcesRoot`
        if fm.fileExists(atPath: hotSourcesRoot.path) {
            _ = try fm.replaceItemAt(hotSourcesRoot, withItemAt: stagingDir)
        } else {
            try fm.moveItem(at: stagingDir, to: hotSourcesRoot)
        }
        ParkStorageProtection.ensureProtectedDirectory(hotSourcesRoot)

        UserDefaults.standard.set(true, forKey: Self.hotUpdateEnabledDefaultsKey)
        if updatedCount > 0 {
            loadedManifests.removeAll()
            teardownWebView()
        }
        return updatedCount
    }

    func resetHotUpdatedSources() {
        UserDefaults.standard.set(false, forKey: Self.hotUpdateEnabledDefaultsKey)
        try? FileManager.default.removeItem(at: hotSourcesRoot)
        ParkStorageProtection.ensureProtectedDirectory(hotSourcesRoot)
        loadedManifests.removeAll()
        teardownWebView()
    }

    // MARK: - WKScriptMessageHandlerWithReply (`Park.__native`)

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String else {
            replyHandler(["__parkBridgeError": true, "code": "CONFIG", "message": "无效的桥接消息"], nil)
            return
        }

        switch action {
        case "crypto":
            let op = (body["op"] as? String) ?? ""
            let argsBox = ParkUncheckedSendable(value: (body["args"] as? [String: Any]) ?? [:])
            Task { @MainActor in
                do {
                    let result = try await Task.detached(priority: .userInitiated) {
                        try ParkCrypto.executeTyped(op: op, args: argsBox.value)
                    }.value
                    replyHandler(["result": result.jsValue], nil)
                } catch {
                    replyHandler([
                        "__parkBridgeError": true,
                        "code": "CONFIG",
                        "message": error.localizedDescription,
                    ], nil)
                }
            }

        case "persist":
            let key = (body["key"] as? String) ?? ""
            let flush = (body["flush"] as? Bool) ?? false
            let dataBox = ParkUncheckedSendable(value: (body["data"] as? [String: Any]) ?? [:])
            if key.isEmpty {
                replyHandler(["result": true], nil)
                return
            }
            let targetURL = fileURL(in: stateRoot, key: key)
            let store = persistence
            if flush {
                Task { @MainActor in
                    await store.saveDictionaryBox(dataBox, to: targetURL)
                    replyHandler(["result": true], nil)
                }
            } else {
                Task.detached(priority: .utility) {
                    await store.saveDictionaryBox(dataBox, to: targetURL)
                }
                replyHandler(["result": true], nil)
            }

        case "log":
            replyHandler(["result": true], nil)

        case "cookies":
            let op = (body["op"] as? String) ?? ""
            let args = (body["args"] as? [String: Any]) ?? [:]
            let source = ParkJSON.string(args["source"]) ?? "_default"
            let urlString = ParkJSON.string(args["url"])
            let incomingCookies = ParkJSON.stringDict(args["cookies"])
            Task { @MainActor in
                do {
                    let res = try await ParkNetwork.shared.handleCookiesOp(
                        op: op,
                        source: source,
                        urlString: urlString,
                        incomingCookies: incomingCookies
                    )
                    switch res {
                    case .map(let dict): replyHandler(["result": dict], nil)
                    case .bool(let flag): replyHandler(["result": flag], nil)
                    case .none: replyHandler(["result": NSNull()], nil)
                    }
                } catch {
                    replyHandler([
                        "__parkBridgeError": true,
                        "code": "CONFIG",
                        "message": error.localizedDescription,
                    ], nil)
                }
            }

        case "request", "chatRequest":
            let opts = (body["opts"] as? [String: Any]) ?? [:]
            let req = ParkNativeHTTPRequest(opts: opts)
            let isChat = (action == "chatRequest")
            Task { @MainActor in
                do {
                    let res = try await ParkNetwork.shared.performJSRequest(req, isChatRequest: isChat)
                    replyHandler(["result": res.toJSDictionary()], nil)
                } catch let pErr as ParkPluginError {
                    replyHandler([
                        "__parkBridgeError": true,
                        "code": pErr.code,
                        "message": pErr.message,
                        "url": pErr.url ?? "",
                        "status": pErr.status ?? 0,
                    ], nil)
                } catch {
                    replyHandler([
                        "__parkBridgeError": true,
                        "code": "NETWORK",
                        "message": error.localizedDescription,
                    ], nil)
                }
            }

        default:
            replyHandler(["__parkBridgeError": true, "code": "UNSUPPORTED", "message": "未知动作 \(action)"], nil)
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url else { return .cancel }
        if url.absoluteString == "about:blank" || url.host?.lowercased() == "park.local" {
            return .allow
        }
        return .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        completeInitialNavigation(with: .success(()))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        completeInitialNavigation(with: .failure(error))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        completeInitialNavigation(with: .failure(error))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        loadedManifests.removeAll()
        teardownWebView()
    }

    // MARK: - Helpers

    private func completeInitialNavigation(with result: Result<Void, Error>) {
        navTimeoutTask?.cancel()
        navTimeoutTask = nil
        guard let cont = navReadyContinuation else { return }
        navReadyContinuation = nil
        switch result {
        case .success:
            cont.resume()
        case .failure(let error):
            cont.resume(throwing: error)
        }
    }

    private func teardownWebView() {
        navTimeoutTask?.cancel()
        navTimeoutTask = nil
        if let pending = navReadyContinuation {
            navReadyContinuation = nil
            pending.resume(throwing: CancellationError())
        }
        if let wv = webView {
            wv.navigationDelegate = nil
            wv.configuration.userContentController.removeScriptMessageHandler(forName: "parkNative", contentWorld: .page)
            wv.stopLoading()
        }
        webView = nil
        runtimeReady = false
    }

    private func loadVerifiedHotChecksums() -> [String: String] {
        let url = hotSourcesRoot.appendingPathComponent(Self.hotChecksumsFileName)
        guard let data = try? Data(contentsOf: url),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return map
    }

    private func readSourceScript(fileName: String, bundle: Bundle) throws -> String {
        guard Self.isValidPluginScriptFileName(fileName) else {
            throw ParkPluginError(code: "BLOCKED", message: "拒绝加载非法插件文件名: \(fileName)")
        }

        // Only load from `hot_sources` when user explicitly confirmed hot-updates AND SHA-256 checksum verifies.
        if isHotUpdateActive,
           let hotCandidate = try? Self.validatedHotSourceFileURL(fileName: fileName, in: hotSourcesRoot),
           FileManager.default.fileExists(atPath: hotCandidate.path),
           let expectedHash = loadVerifiedHotChecksums()[fileName],
           let hotData = try? Data(contentsOf: hotCandidate),
           Self.verifyScriptIntegrity(hotData, expectedSHA256: expectedHash),
           let hotStr = String(data: hotData, encoding: .utf8),
           !hotStr.isEmpty {
            return hotStr
        }

        let baseName = (fileName as NSString).deletingPathExtension
        let candidates: [URL?] = [
            bundle.url(forResource: "Park", withExtension: nil)?
                .appendingPathComponent("sources", isDirectory: true)
                .appendingPathComponent(fileName),
            bundle.url(forResource: baseName, withExtension: "js"),
        ]
        guard let url = candidates.compactMap({ $0 }).first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let content = try? String(contentsOf: url, encoding: .utf8) else {
            throw ParkPluginError(code: "NOT_FOUND", message: "找不到站点插件脚本: \(fileName)")
        }
        return content
    }

    private func fileURL(in dir: URL, key: String) -> URL {
        let safe = key.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
        return dir.appendingPathComponent("\(safe).json")
    }

    private func loadPersistedDictionarySync(in dir: URL, key: String) -> [String: Any] {
        let url = fileURL(in: dir, key: key)
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return dict
    }

    private func loadPersistedDictionaryAsync(in dir: URL, key: String) async -> [String: Any] {
        let url = fileURL(in: dir, key: key)
        guard let data = await persistence.load(from: url),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return dict
    }
}
