import Foundation
import WebKit

/// Headless on-device WebKit JS sandbox running official `park_runtime.js` and 99 non-Tavern `.js` plugins.
/// Supports lazy per-source initialization, persisted `this.store` & settings, and GitHub hot-updates.
@MainActor
final class ParkJSRuntime: NSObject, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
    static let shared = ParkJSRuntime()

    private var webView: WKWebView?
    private var runtimeReady = false
    private var bootTask: Task<Void, Error>?
    private var navReadyContinuation: CheckedContinuation<Void, Never>?

    private var loadedManifests: [String: ParkSourceManifest] = [:]
    private var loadingSourceTasks: [String: Task<ParkSourceManifest, Error>] = [:]
    private var setupChain: Task<Void, Never> = Task {}

    private let appSupportRoot: URL
    private let stateRoot: URL
    private let settingsRoot: URL
    private let hotSourcesRoot: URL

    override init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.appSupportRoot = base.appendingPathComponent("RelayPark", isDirectory: true)
        self.stateRoot = appSupportRoot.appendingPathComponent("state", isDirectory: true)
        self.settingsRoot = appSupportRoot.appendingPathComponent("settings", isDirectory: true)
        self.hotSourcesRoot = appSupportRoot.appendingPathComponent("hot_sources", isDirectory: true)
        super.init()

        for dir in [appSupportRoot, stateRoot, settingsRoot, hotSourcesRoot] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    // MARK: - Bundled + Hot-Updated Catalog Discovery (Tavern Always Excluded)

    func loadCatalogIndex(bundle: Bundle = .main) -> [ParkIndexEntry] {
        let hotIndexURL = hotSourcesRoot.appendingPathComponent("sources_index.json")
        if let data = try? Data(contentsOf: hotIndexURL),
           let parsed = try? JSONDecoder().decode(ParkSourcesIndexFile.self, from: data),
           !parsed.sources.isEmpty {
            return parsed.sources.filter { !$0.isTavern }
        }

        let candidates: [URL?] = [
            bundle.url(forResource: "Park", withExtension: nil)?.appendingPathComponent("sources_index.json"),
            bundle.url(forResource: "sources_index", withExtension: "json"),
        ]
        guard let url = candidates.compactMap({ $0 }).first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let data = try? Data(contentsOf: url),
              let parsed = try? JSONDecoder().decode(ParkSourcesIndexFile.self, from: data) else {
            return []
        }
        return parsed.sources.filter { !$0.isTavern }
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
            ucc.addScriptMessageHandler(self, contentWorld: .page, name: "parkNative")

            let cfg = WKWebViewConfiguration()
            cfg.userContentController = ucc
            cfg.websiteDataStore = .default()

            let wv = WKWebView(frame: .zero, configuration: cfg)
            wv.navigationDelegate = self
            self.webView = wv

            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                self.navReadyContinuation = cont
                wv.loadHTMLString("<!doctype html><html><head><meta charset=\"utf-8\"></head><body></body></html>", baseURL: URL(string: "https://park.local/"))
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
            let savedData = self.loadPersistedDictionary(in: self.stateRoot, key: entry.key)
            let savedSettings = self.loadPersistedDictionary(in: self.settingsRoot, key: entry.key)

            let registerAndSetupJS = """
            Park.__pending = null;
            (0, eval)(scriptCode);
            if (!Park.__pending || !Park.__pending.key) {
              throw new Error('插件未注册有效定义: ' + expectedKey);
            }
            const regKey = Park.__pending.key;
            const mf = await Park.setup(regKey, { data: initialData || {}, settings: initialSettings || {} });
            return JSON.stringify(mf);
            """

            let rawJSON = try await wv.callAsyncJavaScript(
                registerAndSetupJS,
                arguments: [
                    "scriptCode": sourceCode,
                    "expectedKey": entry.key,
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
            self.loadedManifests[entry.key] = manifest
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
        loadPersistedDictionary(in: settingsRoot, key: sourceKey)
    }

    func updateSourceSettings(_ settings: [String: Any], for entry: ParkIndexEntry) async throws {
        savePersistedDictionary(settings, in: settingsRoot, key: entry.key)
        if loadedManifests[entry.key] != nil, let wv = webView {
            let settingsData = try JSONSerialization.data(withJSONObject: settings)
            let settingsJSON = String(decoding: settingsData, as: UTF8.self)
            let savedData = loadPersistedDictionary(in: stateRoot, key: entry.key)
            let js = """
            const src = Park.__sources && Park.__sources.get(sourceKey);
            if (src) {
              const nextSettings = JSON.parse(settingsJson);
              for (const s of (src.def.settings || [])) {
                src.config[s.key] = nextSettings[s.key] !== undefined ? nextSettings[s.key] : s.default;
              }
              if (typeof src.def.onSettingsChanged === 'function') {
                await src.def.onSettingsChanged.call(src.ctx);
              }
            }
            return true;
            """
            _ = try? await wv.callAsyncJavaScript(
                js,
                arguments: ["sourceKey": entry.key, "settingsJson": settingsJSON, "savedData": savedData],
                in: nil,
                contentWorld: .page
            )
        }
    }

    /// Hot-updates non-Tavern official plugins directly from `twobirdsfly/Hentai-Park` on GitHub.
    func hotUpdateSourcesFromGitHub() async throws -> Int {
        let baseRaw = "https://raw.githubusercontent.com/twobirdsfly/Hentai-Park/main/assets/sources"
        guard let idxURL = URL(string: "\(baseRaw)/index.json") else {
            throw ParkPluginError(code: "CONFIG", message: "更新源地址无效")
        }
        let (idxData, idxRes) = try await URLSession.shared.data(from: idxURL)
        if let http = idxRes as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw ParkPluginError(code: "HTTP", message: "拉取官方插件清单失败 (HTTP \(http.statusCode))")
        }
        var indexObj = try JSONDecoder().decode(ParkSourcesIndexFile.self, from: idxData)
        // Always strip tavern sources even on remote hot-updates!
        indexObj.sources.removeAll { $0.isTavern }

        let currentByKey = Dictionary(uniqueKeysWithValues: loadCatalogIndex().map { ($0.key, $0) })
        var updatedCount = 0

        for remoteEntry in indexObj.sources {
            let needsDownload: Bool
            if let existing = currentByKey[remoteEntry.key], existing.version == remoteEntry.version {
                needsDownload = false
            } else {
                needsDownload = true
            }
            guard needsDownload else { continue }
            guard let jsURL = URL(string: "\(baseRaw)/\(remoteEntry.file)") else { continue }
            if let (jsData, jsRes) = try? await URLSession.shared.data(from: jsURL),
               let http = jsRes as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               !jsData.isEmpty {
                let targetFile = hotSourcesRoot.appendingPathComponent(remoteEntry.file)
                try? jsData.write(to: targetFile, options: .atomic)
                loadedManifests.removeValue(forKey: remoteEntry.key)
                updatedCount += 1
            }
        }

        let filteredData = try JSONEncoder().encode(indexObj)
        try filteredData.write(to: hotSourcesRoot.appendingPathComponent("sources_index.json"), options: .atomic)
        return updatedCount
    }

    func resetHotUpdatedSources() {
        try? FileManager.default.removeItem(at: hotSourcesRoot)
        try? FileManager.default.createDirectory(at: hotSourcesRoot, withIntermediateDirectories: true)
        loadedManifests.removeAll()
        webView?.stopLoading()
        webView = nil
        runtimeReady = false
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
            let args = (body["args"] as? [String: Any]) ?? [:]
            do {
                let out = try ParkCrypto.execute(op: op, args: args)
                replyHandler(["result": out], nil)
            } catch {
                replyHandler([
                    "__parkBridgeError": true,
                    "code": "CONFIG",
                    "message": error.localizedDescription,
                ], nil)
            }

        case "persist":
            let key = (body["key"] as? String) ?? ""
            let data = (body["data"] as? [String: Any]) ?? [:]
            if !key.isEmpty {
                savePersistedDictionary(data, in: stateRoot, key: key)
            }
            replyHandler(["result": true], nil)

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

        case "request":
            let opts = (body["opts"] as? [String: Any]) ?? [:]
            let req = ParkNativeHTTPRequest(opts: opts)
            Task { @MainActor in
                do {
                    let res = try await ParkNetwork.shared.performJSRequest(req)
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

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        navReadyContinuation?.resume()
        navReadyContinuation = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        navReadyContinuation?.resume()
        navReadyContinuation = nil
    }

    // MARK: - Helpers

    private func readSourceScript(fileName: String, bundle: Bundle) throws -> String {
        let safeFile = URL(fileURLWithPath: fileName).lastPathComponent
        let hotCandidate = hotSourcesRoot.appendingPathComponent(safeFile)
        if FileManager.default.fileExists(atPath: hotCandidate.path),
           let hotStr = try? String(contentsOf: hotCandidate, encoding: .utf8),
           !hotStr.isEmpty {
            return hotStr
        }

        let baseName = (safeFile as NSString).deletingPathExtension
        let candidates: [URL?] = [
            bundle.url(forResource: "Park", withExtension: nil)?
                .appendingPathComponent("sources", isDirectory: true)
                .appendingPathComponent(safeFile),
            bundle.url(forResource: baseName, withExtension: "js"),
        ]
        guard let url = candidates.compactMap({ $0 }).first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let content = try? String(contentsOf: url, encoding: .utf8) else {
            throw ParkPluginError(code: "NOT_FOUND", message: "找不到站点插件脚本: \(safeFile)")
        }
        return content
    }

    private func fileURL(in dir: URL, key: String) -> URL {
        let safe = key.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
        return dir.appendingPathComponent("\(safe).json")
    }

    private func loadPersistedDictionary(in dir: URL, key: String) -> [String: Any] {
        let url = fileURL(in: dir, key: key)
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return dict
    }

    private func savePersistedDictionary(_ dict: [String: Any], in dir: URL, key: String) {
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict) else { return }
        try? data.write(to: fileURL(in: dir, key: key), options: .atomic)
    }
}
