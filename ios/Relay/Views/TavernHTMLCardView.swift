import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import WebKit

// MARK: - Persistent height cache to prevent scroll jitter across launches

@MainActor
final class TavernHTMLHeightCache {
    static let shared = TavernHTMLHeightCache()
    private var heights: [String: CGFloat] = [:]
    private var hasHydrated = false
    private var generation: UInt64 = 0
    private var hydrateTask: Task<Void, Never>? = nil
    private var saveTask: Task<Void, Never>? = nil

    private init() {}

    func hydrateIfNeeded() {
        guard !hasHydrated else { return }
        hasHydrated = true
        let capturedGen = generation
        hydrateTask?.cancel()
        hydrateTask = Task { [weak self] in
            let saved = await RelayDiskCache.shared.loadHTMLHeights()
            guard let self, !Task.isCancelled, self.generation == capturedGen, !saved.isEmpty else { return }
            for (k, v) in saved where self.heights[k] == nil && v.isFinite && v >= 32 {
                self.heights[k] = CGFloat(v)
            }
        }
    }

    static func baseKey(blockId: String, renderedHash: String) -> String {
        "\(blockId)|\(renderedHash)"
    }

    func height(for key: String) -> CGFloat? {
        heights[key]
    }

    func initialHeight(blockId: String, renderedHash: String, estimatedHeight: Double?, isIframe: Bool) -> CGFloat {
        if let cached = heights[Self.baseKey(blockId: blockId, renderedHash: renderedHash)] {
            return cached
        }
        if let est = estimatedHeight, est.isFinite, est > 20 {
            return min(max(CGFloat(est), 40), 2400)
        }
        return isIframe ? 180 : 96
    }

    func store(_ height: CGFloat, for key: String, fallbackKey: String? = nil) {
        let existingMain = heights[key]
        let existingFallback = fallbackKey.flatMap { heights[$0] }
        let mainUnchanged = existingMain != nil && abs(existingMain! - height) < 1
        let fallbackUnchanged = fallbackKey == nil || (existingFallback != nil && abs(existingFallback! - height) < 1)
        if mainUnchanged && fallbackUnchanged { return }
        heights[key] = height
        if let fallbackKey, !fallbackKey.isEmpty {
            heights[fallbackKey] = height
        }
        if heights.count > 1600 {
            let overflow = heights.count - 1200
            for k in heights.keys.prefix(overflow) {
                heights.removeValue(forKey: k)
            }
        }
        scheduleSave()
    }

    func clear() {
        generation &+= 1
        hydrateTask?.cancel()
        hydrateTask = nil
        saveTask?.cancel()
        saveTask = nil
        heights.removeAll()
        hasHydrated = false
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled else { return }
            var snapshot: [String: Double] = [:]
            snapshot.reserveCapacity(self.heights.count)
            for (k, v) in self.heights {
                snapshot[k] = Double(v)
            }
            await RelayDiskCache.shared.saveHTMLHeights(snapshot)
        }
    }
}

// MARK: - Weak WKScriptMessageHandler wrapper (prevents retain cycles)

@MainActor
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?

    init(_ delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - Passive native touch observer (non-spoofable user gesture gate)

@MainActor
private final class NativeTouchObserverGestureRecognizer: UIGestureRecognizer {
    var onNativeTouch: (() -> Void)?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        onNativeTouch?()
        state = .failed
    }
}

// MARK: - Pending user-confirmed bridge action

private enum PendingCardBridgeAction: Identifiable, Equatable {
    case slash(String)
    case send(String)

    var id: String {
        switch self {
        case .slash(let cmd): return "slash|\(cmd)"
        case .send(let text): return "send|\(text)"
        }
    }

    var title: String {
        switch self {
        case .slash: return "允许卡片执行酒馆指令？"
        case .send: return "允许卡片发送消息？"
        }
    }

    var confirmButtonTitle: String {
        switch self {
        case .slash: return "执行指令"
        case .send: return "发送消息"
        }
    }

    var rawText: String {
        switch self {
        case .slash(let cmd): return cmd
        case .send(let text): return text
        }
    }

    var previewText: String {
        TavernHTMLSandboxPolicy.formatBridgePreview(rawText)
    }
}

// MARK: - Sandboxed SwiftUI HTML / iframe card for SillyTavern blocks

struct TavernHTMLCardView: View {
    let blockId: String
    let renderedHash: String
    let html: String
    let estimatedHeight: Double?
    let variablesJSON: String
    let mvuDataJSON: String
    var isIframe: Bool = false
    var onSlash: (String) -> Void
    var onSend: (String) -> Void
    var onFillDraft: (String) -> Void

    @Environment(AppStore.self) private var store
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @State private var measuredHeight: CGFloat
    @State private var pendingAction: PendingCardBridgeAction? = nil

    init(
        blockId: String,
        renderedHash: String,
        html: String,
        estimatedHeight: Double?,
        variablesJSON: String,
        mvuDataJSON: String,
        isIframe: Bool = false,
        onSlash: @escaping (String) -> Void,
        onSend: @escaping (String) -> Void,
        onFillDraft: @escaping (String) -> Void
    ) {
        self.blockId = blockId
        self.renderedHash = renderedHash
        self.html = html
        self.estimatedHeight = estimatedHeight
        self.variablesJSON = variablesJSON
        self.mvuDataJSON = mvuDataJSON
        self.isIframe = isIframe
        self.onSlash = onSlash
        self.onSend = onSend
        self.onFillDraft = onFillDraft
        _measuredHeight = State(
            initialValue: TavernHTMLHeightCache.shared.initialHeight(
                blockId: blockId,
                renderedHash: renderedHash,
                estimatedHeight: estimatedHeight,
                isIframe: isIframe
            )
        )
    }

    private var cacheKey: String {
        "\(blockId)|\(renderedHash)|\(colorScheme == .dark ? "d" : "l")"
    }

    private var initialHeight: CGFloat {
        if let cached = TavernHTMLHeightCache.shared.height(for: cacheKey) {
            return cached
        }
        if let est = estimatedHeight, est.isFinite, est > 20 {
            return min(max(CGFloat(est), 40), 2400)
        }
        return isIframe ? 180 : 96
    }

    var body: some View {
        Group {
            if let api = store.api {
                TavernWebViewRepresentable(
                    api: api,
                    html: html,
                    renderedHash: renderedHash,
                    variablesJSON: variablesJSON,
                    mvuDataJSON: mvuDataJSON,
                    isDark: colorScheme == .dark,
                    openURL: openURL,
                    onHeightChange: { newHeight in
                        let clamped = min(max(newHeight, 32), 4000)
                        TavernHTMLHeightCache.shared.store(
                            clamped,
                            for: cacheKey,
                            fallbackKey: TavernHTMLHeightCache.baseKey(blockId: blockId, renderedHash: renderedHash)
                        )
                        if abs(clamped - measuredHeight) >= 2 {
                            measuredHeight = clamped
                        }
                    },
                    onSlashRequest: { cmd in
                        pendingAction = .slash(cmd)
                    },
                    onSendRequest: { text in
                        pendingAction = .send(text)
                    },
                    onFillDraft: onFillDraft
                )
                .frame(maxWidth: .infinity)
                .frame(height: max(32, measuredHeight))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
        .onAppear {
            TavernHTMLHeightCache.shared.hydrateIfNeeded()
            if let schemeCached = TavernHTMLHeightCache.shared.height(for: cacheKey),
               abs(schemeCached - measuredHeight) >= 2 {
                measuredHeight = schemeCached
            }
        }
        .onChange(of: cacheKey) { _, _ in
            measuredHeight = initialHeight
        }
        .alert(
            pendingAction?.title ?? "",
            isPresented: Binding(
                get: { pendingAction != nil },
                set: { if !$0 { pendingAction = nil } }
            ),
            presenting: pendingAction
        ) { action in
            Button(action.confirmButtonTitle) {
                pendingAction = nil
                switch action {
                case .slash(let cmd):
                    onSlash(cmd)
                case .send(let text):
                    onSend(text)
                }
            }
            Button("取消", role: .cancel) {
                pendingAction = nil
            }
        } message: { action in
            Text(action.previewText)
        }
    }
}

// MARK: - Sandboxed UIViewRepresentable WKWebView wrapper

enum TavernHTMLSandboxPolicy {
    /// Strict Content Security Policy delivered as an HTTP response header on `relay-st://card/__card__/<nonce>`:
    /// restricts assets/network exclusively to `relay-st:` and inline style/script blocks; blocks all external
    /// `connect-src`, `img-src`, `script-src`, frames & forms regardless of malformed card HTML.
    static let cspContent =
        "default-src 'none'; script-src 'unsafe-inline' relay-st:; style-src 'unsafe-inline' relay-st:; img-src relay-st: data: blob:; font-src relay-st: data:; media-src relay-st: data: blob:; connect-src relay-st:; object-src 'none'; frame-src 'none'; base-uri 'none'; form-action 'none';"

    /// Strict sandbox CSP attached to `relay-st://asset` responses so direct document navigation cannot execute scripts.
    static let assetCSPContent = "default-src 'none'; sandbox"

    /// Maximum age of a native UIKit hardware touch accepted by JS bridge actions.
    static let nativeTouchMaxAge: Duration = .milliseconds(1500)

    /// Whitelist navigation policy evaluator (extracted for deterministic unit testing).
    /// Main-frame loads are restricted strictly to the exact registered `allowedCardURL`
    /// (`relay-st://card/__card__/<nonce>`) or `about:blank`. Arbitrary `relay-st://asset`
    /// main-frame navigations and `nil` URLs are rejected (fail-closed).
    static func navigationDecision(
        url: URL?,
        isMainFrame: Bool,
        isLinkActivated: Bool,
        allowedCardURL: URL? = nil
    ) -> (allowInWebView: Bool, openExternally: URL?) {
        if isLinkActivated,
           let url,
           let scheme = url.scheme?.lowercased(),
           (scheme == "http" || scheme == "https"),
           url.host != nil {
            return (false, url)
        }
        guard isMainFrame, !isLinkActivated, let url else {
            return (false, nil)
        }
        if url.absoluteString.lowercased() == "about:blank" {
            return (true, nil)
        }
        guard url.scheme?.lowercased() == "relay-st",
              url.host?.lowercased() == "card",
              url.path.hasPrefix("/__card__/") else {
            return (false, nil)
        }
        if let allowedCardURL {
            return (url.path == allowedCardURL.path, nil)
        }
        return (true, nil)
    }

    /// Validates whether a native touch timestamp is recent enough to authorize a bridge action.
    static func isNativeTouchRecent(
        lastTouch: ContinuousClock.Instant?,
        now: ContinuousClock.Instant = .now,
        maxAge: Duration = nativeTouchMaxAge
    ) -> Bool {
        guard let lastTouch else { return false }
        let elapsed = lastTouch.duration(to: now)
        return elapsed >= .zero && elapsed <= maxAge
    }

    /// Formats a bridge confirmation preview showing the full payload (up to 600 chars) with total length,
    /// or head + tail with an explicit truncation notice so trailing commands cannot be hidden.
    static func formatBridgePreview(_ rawText: String) -> String {
        let count = rawText.count
        if count <= 600 {
            return "\(rawText)\n\n（共 \(count) 字）"
        }
        let head = rawText.prefix(360)
        let tail = rawText.suffix(180)
        return "\(head)\n…（省略中间 \(count - 540) 字）…\n\(tail)\n\n（共 \(count) 字，请核对完整指令后再执行）"
    }
}

private struct TavernWebViewRepresentable: UIViewRepresentable {
    let api: RelayAPI
    let html: String
    let renderedHash: String
    let variablesJSON: String
    let mvuDataJSON: String
    let isDark: Bool
    let openURL: OpenURLAction
    var onHeightChange: (CGFloat) -> Void
    var onSlashRequest: (String) -> Void
    var onSendRequest: (String) -> Void
    var onFillDraft: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            api: api,
            openURL: openURL,
            onHeightChange: onHeightChange,
            onSlashRequest: onSlashRequest,
            onSendRequest: onSendRequest,
            onFillDraft: onFillDraft
        )
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Ephemeral non-persistent data store isolates every card's cookies/storage/cache.
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.setURLSchemeHandler(context.coordinator.schemeHandler, forURLScheme: "relay-st")

        let weakHandler = WeakScriptMessageHandler(context.coordinator)
        config.userContentController.add(weakHandler, name: "relayHeight")
        config.userContentController.add(weakHandler, name: "relaySlash")
        config.userContentController.add(weakHandler, name: "relaySend")
        config.userContentController.add(weakHandler, name: "relayFillDraft")

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.scrollView.showsHorizontalScrollIndicator = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never

        // Passive native touch tracker so untrusted JS cannot spoof user gesture authorization.
        let touchObserver = NativeTouchObserverGestureRecognizer(target: nil, action: nil)
        touchObserver.onNativeTouch = { [weak coordinator = context.coordinator] in
            coordinator?.recordNativeTouch()
        }
        webView.addGestureRecognizer(touchObserver)

        syncDocumentAndVariables(into: webView, coordinator: context.coordinator)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        // Keep the scheme handler's API token/baseURL live across reconnects and token refreshes.
        context.coordinator.schemeHandler.updateAPI(api)
        context.coordinator.openURL = openURL
        context.coordinator.onHeightChange = onHeightChange
        context.coordinator.onSlashRequest = onSlashRequest
        context.coordinator.onSendRequest = onSendRequest
        context.coordinator.onFillDraft = onFillDraft
        syncDocumentAndVariables(into: webView, coordinator: context.coordinator)
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        controller.removeScriptMessageHandler(forName: "relayHeight")
        controller.removeScriptMessageHandler(forName: "relaySlash")
        controller.removeScriptMessageHandler(forName: "relaySend")
        controller.removeScriptMessageHandler(forName: "relayFillDraft")
        coordinator.schemeHandler.clearCardDocuments()
        coordinator.allowedCardURL = nil
        webView.navigationDelegate = nil
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
    }

    /// Reloads the full HTML document ONLY when card HTML, renderedHash, theme, or per-message MVU changes.
    /// Global `variablesJSON` updates are pushed incrementally via JavaScript so historical cards never reload.
    private func syncDocumentAndVariables(into webView: WKWebView, coordinator: Coordinator) {
        let docSignature = "\(renderedHash)|\(isDark ? 1 : 0)|\(html.utf8.count)|\(html.hashValue)|\(mvuDataJSON.utf8.count)|\(mvuDataJSON.hashValue)"
        if coordinator.lastDocumentSignature != docSignature {
            coordinator.lastDocumentSignature = docSignature
            coordinator.lastVariablesJSON = variablesJSON
            coordinator.isDocumentLoaded = false
            coordinator.pendingVariablesUpdate = nil

            // Inject theme CSS, ST shim, and resize observer via WKUserScript rather than fragile HTML regex splicing.
            let controller = webView.configuration.userContentController
            controller.removeAllUserScripts()
            let startScript = WKUserScript(
                source: Self.buildStartUserScript(
                    variablesJSON: variablesJSON,
                    mvuDataJSON: mvuDataJSON,
                    isDark: isDark
                ),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
            let endScript = WKUserScript(
                source: Self.buildResizeUserScript(),
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            )
            controller.addUserScript(startScript)
            controller.addUserScript(endScript)

            let document = Self.wrapDocumentIfFragment(html)
            let cardURL = coordinator.schemeHandler.registerCardDocument(html: document)
            coordinator.allowedCardURL = cardURL
            webView.load(URLRequest(url: cardURL))
            return
        }

        if coordinator.lastVariablesJSON != variablesJSON {
            coordinator.lastVariablesJSON = variablesJSON
            coordinator.pushVariablesUpdate(variablesJSON, into: webView)
        }
    }

    // MARK: Document wrapping & WKUserScript injection (HTTP header CSP + theme + shims + resize)

    private static func wrapDocumentIfFragment(_ html: String) -> String {
        let trimmed = html.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("<!doctype") || lower.hasPrefix("<html") {
            return trimmed
        }
        return """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
        </head>
        <body>
        \(trimmed)
        </body>
        </html>
        """
    }

    private static func buildStartUserScript(
        variablesJSON: String,
        mvuDataJSON: String,
        isDark: Bool
    ) -> String {
        let safeVars = sanitizeJSONForScript(variablesJSON)
        let safeMvu = sanitizeJSONForScript(mvuDataJSON)
        let themeName = isDark ? "dark" : "light"
        let themeCSS = (isDark
            ? """
              :root {
                color-scheme: dark;
                --SmartThemeBodyColor: #F2F1EE;
                --SmartThemeEmColor: #B8B6C6;
                --SmartThemeQuoteColor: #9AA5FF;
                --SmartThemeUnderlineColor: #9AA5FF;
                --SmartThemeBlurTintColor: rgba(21, 21, 27, 0.86);
                --SmartThemeChatTintColor: rgba(28, 28, 36, 0.92);
                --SmartThemeUserMesBlurTintColor: rgba(28, 28, 36, 0.92);
                --SmartThemeBotMesBlurTintColor: rgba(21, 21, 27, 0.92);
                --SmartThemeBorderColor: rgba(255, 255, 255, 0.12);
                --SmartThemeShadowColor: rgba(0, 0, 0, 0.45);
              }
              """
            : """
              :root {
                color-scheme: light;
                --SmartThemeBodyColor: #16161A;
                --SmartThemeEmColor: #5F5E6B;
                --SmartThemeQuoteColor: #5458D8;
                --SmartThemeUnderlineColor: #5458D8;
                --SmartThemeBlurTintColor: rgba(255, 255, 255, 0.90);
                --SmartThemeChatTintColor: rgba(251, 250, 248, 0.96);
                --SmartThemeUserMesBlurTintColor: rgba(251, 250, 248, 0.96);
                --SmartThemeBotMesBlurTintColor: rgba(255, 255, 255, 0.96);
                --SmartThemeBorderColor: rgba(0, 0, 0, 0.10);
                --SmartThemeShadowColor: rgba(0, 0, 0, 0.10);
              }
              """)
            + """

            html, body {
              margin: 0;
              padding: 0;
              background: transparent !important;
              color: var(--SmartThemeBodyColor);
              font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif;
              font-size: 15px;
              line-height: 1.55;
              overflow-x: hidden;
              word-wrap: break-word;
              -webkit-text-size-adjust: 100%;
            }
            img, video, svg { max-width: 100%; height: auto; }
            """
        let themeCSSJSON = (try? String(data: JSONEncoder().encode(themeCSS), encoding: .utf8)) ?? "\"\""

        return """
        (function() {
          var __theme = "\(themeName)";
          var __vars = \(safeVars);
          var __mvu = \(safeMvu);
          window.__RELAY_VARS__ = __vars;
          window.__RELAY_MVU__ = __mvu;

          function __ensureThemeStyle() {
            try {
              if (document.getElementById("relay-st-theme")) return;
              var target = document.head || document.documentElement;
              if (!target) return;
              var meta = document.querySelector('meta[name="viewport"]');
              if (!meta && document.head) {
                meta = document.createElement("meta");
                meta.name = "viewport";
                meta.content = "width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no";
                document.head.appendChild(meta);
              }
              var style = document.createElement("style");
              style.id = "relay-st-theme";
              style.textContent = \(themeCSSJSON);
              target.insertBefore(style, target.firstChild);
            } catch (e) {}
          }
          __ensureThemeStyle();
          document.addEventListener("DOMContentLoaded", __ensureThemeStyle, { once: true });

          // Incremental variable update hook invoked by native without reloading the card document.
          window.__RELAY_UPDATE_VARS__ = function(nextVars) {
            if (nextVars && typeof nextVars === "object") {
              __vars = nextVars;
              window.__RELAY_VARS__ = nextVars;
              try {
                window.dispatchEvent(new CustomEvent("relay:variablesUpdated", { detail: nextVars }));
              } catch (e) {}
            }
          };

          // Track genuine trusted user gestures as secondary UX hint (native UIKit touch timestamp is authoritative).
          var __lastTrustedInteractionAt = 0;
          function __markUserGesture(ev) {
            if (ev && ev.isTrusted === true) {
              __lastTrustedInteractionAt = Date.now();
            }
          }
          document.addEventListener("pointerdown", __markUserGesture, true);
          document.addEventListener("touchstart", __markUserGesture, true);
          document.addEventListener("click", __markUserGesture, true);
          document.addEventListener("keydown", __markUserGesture, true);
          function __hasRecentUserGesture() {
            return __lastTrustedInteractionAt > 0 && (Date.now() - __lastTrustedInteractionAt) <= 1500;
          }

          // Isolated in-memory storage shim for non-persistent relay-st:// cards.
          var __memMap = Object.create(null);
          __memMap["CatGod_Oracle_UI"] = JSON.stringify({ theme: __theme });
          var __memStorage = {
            getItem: function(k) { return Object.prototype.hasOwnProperty.call(__memMap, String(k)) ? __memMap[String(k)] : null; },
            setItem: function(k, v) { __memMap[String(k)] = String(v); },
            removeItem: function(k) { delete __memMap[String(k)]; },
            clear: function() { __memMap = Object.create(null); },
            key: function(i) { var keys = Object.keys(__memMap); return i >= 0 && i < keys.length ? keys[i] : null; },
            get length() { return Object.keys(__memMap).length; }
          };
          try {
            Object.defineProperty(window, "localStorage", {
              configurable: true,
              get: function() { return __memStorage; }
            });
          } catch (e) {}
          try {
            Object.defineProperty(window, "sessionStorage", {
              configurable: true,
              get: function() { return __memStorage; }
            });
          } catch (e2) {}

          function deepClone(obj) {
            try { return JSON.parse(JSON.stringify(obj)); } catch (e) { return {}; }
          }
          function cloneVars() {
            return deepClone(window.__RELAY_VARS__ || {});
          }
          function resolveMvuObject() {
            var base = window.__RELAY_MVU__;
            if (!base || typeof base !== "object" || Object.keys(base).length === 0) {
              var latest = window.__RELAY_VARS__ && window.__RELAY_VARS__.__mvu_latest;
              base = (latest && typeof latest === "object") ? latest : { stat_data: {} };
            }
            var cloned = deepClone(base);
            if (!cloned || typeof cloned !== "object") cloned = { stat_data: {} };
            if (!cloned.stat_data || typeof cloned.stat_data !== "object") cloned.stat_data = {};
            return cloned;
          }
          function getByPath(root, pathStr) {
            if (root == null || typeof root !== "object") return undefined;
            var segs = String(pathStr).replace(/\\[(\\d+)\\]/g, ".$1").split(".").filter(function(s) { return s.length > 0; });
            var cur = root;
            for (var i = 0; i < segs.length; i++) {
              if (cur == null || typeof cur !== "object") return undefined;
              if (Object.prototype.hasOwnProperty.call(cur, segs[i])) {
                cur = cur[segs[i]];
              } else {
                return undefined;
              }
            }
            return cur;
          }

          function postSlash(cmd) {
            try {
              if (typeof cmd === "string" && cmd.trim().length > 0) {
                window.webkit.messageHandlers.relaySlash.postMessage({
                  text: cmd,
                  userActivated: __hasRecentUserGesture()
                });
              }
            } catch (e) {}
            return Promise.resolve("");
          }
          function postSend(text) {
            try {
              if (typeof text === "string" && text.trim().length > 0) {
                window.webkit.messageHandlers.relaySend.postMessage({
                  text: text,
                  userActivated: __hasRecentUserGesture()
                });
              }
            } catch (e) {}
            return Promise.resolve();
          }
          function postFillDraft(text) {
            try {
              if (typeof text === "string" && __hasRecentUserGesture()) {
                window.webkit.messageHandlers.relayFillDraft.postMessage({
                  text: text,
                  userActivated: true
                });
              }
            } catch (e) {}
          }

          // Mvu extension shim
          window.Mvu = Object.assign(window.Mvu || {}, {
            getMvuData: function(opts) {
              return resolveMvuObject();
            },
            getVariable: function(data, path, fallback) {
              var source = (data && typeof data === "object") ? data : resolveMvuObject();
              if (typeof path !== "string" || !path) return source;
              var val;
              if (source.stat_data && typeof source.stat_data === "object" && path.indexOf("stat_data.") !== 0 && path !== "stat_data") {
                val = getByPath(source.stat_data, path);
              }
              if (val === undefined) {
                val = getByPath(source, path);
              }
              return val === undefined ? fallback : val;
            }
          });

          // CatGodOracle UI theme shim
          window.CatGodOracle = Object.assign(window.CatGodOracle || {}, {
            theme: __theme,
            version: "relay"
          });

          var __extensionSettings = {};
          var __fillDraftTimer = 0;

          var __taDesc = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, "value");
          var __nativeTASetter = __taDesc && __taDesc.set;
          var __nativeTAGetter = __taDesc && __taDesc.get;
          var __virtualTextarea = document.createElement("textarea");
          __virtualTextarea.id = "send_textarea";

          function __getTextareaValue() {
            return __nativeTAGetter
              ? String(__nativeTAGetter.call(__virtualTextarea) || "")
              : "";
          }
          function __setTextareaValueSilently(v) {
            var str = (v == null) ? "" : String(v);
            if (__nativeTASetter) __nativeTASetter.call(__virtualTextarea, str);
          }
          function __scheduleFillDraft() {
            if (__fillDraftTimer) clearTimeout(__fillDraftTimer);
            __fillDraftTimer = setTimeout(function() {
              __fillDraftTimer = 0;
              var current = __getTextareaValue();
              if (current.length > 0) postFillDraft(current);
            }, 45);
          }
          function __triggerVirtualSend() {
            if (__fillDraftTimer) {
              clearTimeout(__fillDraftTimer);
              __fillDraftTimer = 0;
            }
            var toSend = __getTextareaValue().trim();
            if (toSend.length > 0) {
              __setTextareaValueSilently("");
              postSend(toSend);
            }
          }

          Object.defineProperty(__virtualTextarea, "value", {
            configurable: true,
            get: __getTextareaValue,
            set: function(v) {
              __setTextareaValueSilently(v);
              __scheduleFillDraft();
            }
          });
          __virtualTextarea.addEventListener("input", __scheduleFillDraft);
          __virtualTextarea.addEventListener("change", __scheduleFillDraft);
          __virtualTextarea.focus = function() {};
          __virtualTextarea.blur = function() {};

          var __virtualSendBtn = document.createElement("button");
          __virtualSendBtn.id = "send_but";
          __virtualSendBtn.type = "button";
          __virtualSendBtn.addEventListener("click", function() {
            __triggerVirtualSend();
          });

          window.TavernHelper = Object.assign(window.TavernHelper || {}, {
            getVariables: function() { return cloneVars(); },
            getAllVariables: function() { return cloneVars(); },
            getChatMessages: function() { return []; },
            triggerSlash: postSlash,
            send: postSend
          });
          window.SillyTavern = Object.assign(window.SillyTavern || {}, {
            getContext: function() {
              return {
                chatMetadata: { variables: cloneVars() },
                extensionSettings: __extensionSettings,
                characters: [],
                chat: [],
                saveSettingsDebounced: function() {},
                executeSlashCommandsWithOptions: postSlash,
                generate: function() { __triggerVirtualSend(); }
              };
            }
          });
          window.triggerSlash = window.triggerSlash || postSlash;
          window.getVariables = window.getVariables || function() { return cloneVars(); };

          var __origGetById = Document.prototype.getElementById;
          Document.prototype.getElementById = function(id) {
            var real = __origGetById.call(this, id);
            if (real) return real;
            if (id === "send_textarea") return __virtualTextarea;
            if (id === "send_but") return __virtualSendBtn;
            return null;
          };
          var __origQuerySelector = Document.prototype.querySelector;
          Document.prototype.querySelector = function(sel) {
            var real = __origQuerySelector.call(this, sel);
            if (real) return real;
            if (sel === "#send_textarea") return __virtualTextarea;
            if (sel === "#send_but") return __virtualSendBtn;
            return null;
          };

          window.addEventListener("message", function(ev) {
            try {
              var d = ev && ev.data;
              if (d && d.type === "resizeIframe" && typeof d.height === "number" && isFinite(d.height) && d.height > 0) {
                window.webkit.messageHandlers.relayHeight.postMessage(Math.ceil(d.height));
              }
            } catch (e) {}
          });
        })();
        """
    }

    private static func buildResizeUserScript() -> String {
        """
        (function() {
          var lastH = 0;
          var raf = 0;
          function measureHeight() {
            var body = document.body;
            var docEl = document.documentElement;
            if (!body) return Math.ceil(docEl ? docEl.scrollHeight : 0);
            var bodyTop = body.getBoundingClientRect().top;
            var maxBottom = 0;
            var children = body.children;
            for (var i = 0; i < children.length; i++) {
              var el = children[i];
              var tag = el.tagName;
              if (tag === "SCRIPT" || tag === "STYLE" || tag === "LINK" || tag === "META") continue;
              var cs = window.getComputedStyle(el);
              if (cs.display === "none" || cs.visibility === "hidden") continue;
              var rect = el.getBoundingClientRect();
              if (rect.height <= 0 && rect.width <= 0) continue;
              var mb = parseFloat(cs.marginBottom) || 0;
              var bottom = rect.bottom - bodyTop + mb;
              if (bottom > maxBottom) maxBottom = bottom;
            }
            var bodyCS = window.getComputedStyle(body);
            var padBottom = parseFloat(bodyCS.paddingBottom) || 0;
            var childH = Math.ceil(maxBottom + padBottom);
            var scrollH = Math.ceil(body.scrollHeight || 0);
            var vpH = Math.ceil(window.innerHeight || 0);
            if (childH > 0) {
              return scrollH > vpH + 2 ? Math.max(childH, scrollH) : childH;
            }
            return Math.max(scrollH, Math.ceil(docEl ? docEl.scrollHeight : 0));
          }
          function report() {
            raf = 0;
            try {
              var h = measureHeight();
              if (h > 0 && Math.abs(h - lastH) >= 2) {
                lastH = h;
                window.webkit.messageHandlers.relayHeight.postMessage(h);
              }
            } catch (e) {}
          }
          function schedule() {
            if (!raf) raf = window.requestAnimationFrame(report);
          }
          function scheduleAfterInteraction() {
            schedule();
            setTimeout(schedule, 50);
            setTimeout(schedule, 180);
            setTimeout(schedule, 380);
          }
          if (typeof ResizeObserver !== "undefined") {
            var ro = new ResizeObserver(schedule);
            if (document.documentElement) ro.observe(document.documentElement);
            if (document.body) ro.observe(document.body);
          }
          if (typeof MutationObserver !== "undefined" && document.body) {
            var mo = new MutationObserver(schedule);
            mo.observe(document.body, { childList: true, subtree: true, attributes: true, characterData: true });
          }
          document.addEventListener("click", scheduleAfterInteraction, true);
          document.addEventListener("toggle", scheduleAfterInteraction, true);
          document.addEventListener("transitionend", schedule, true);
          function watchImages() {
            var imgs = document.querySelectorAll("img");
            for (var i = 0; i < imgs.length; i++) {
              imgs[i].addEventListener("load", schedule);
              imgs[i].addEventListener("error", schedule);
            }
          }
          window.addEventListener("DOMContentLoaded", function() { watchImages(); schedule(); });
          window.addEventListener("load", function() { watchImages(); scheduleAfterInteraction(); });
          watchImages();
          schedule();
          setTimeout(schedule, 120);
          setTimeout(schedule, 420);
        })();
        """
    }

    static func sanitizeJSONForScript(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = trimmed.isEmpty ? "{}" : trimmed
        return candidate
            .replacingOccurrences(of: "</", with: "<\\/")
            .replacingOccurrences(of: "<!--", with: "<\\!--")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    // MARK: Coordinator

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        let schemeHandler: TavernAssetSchemeHandler
        var openURL: OpenURLAction
        var onHeightChange: (CGFloat) -> Void
        var onSlashRequest: (String) -> Void
        var onSendRequest: (String) -> Void
        var onFillDraft: (String) -> Void
        var lastDocumentSignature: String = ""
        var lastVariablesJSON: String = ""
        var allowedCardURL: URL? = nil
        var isDocumentLoaded: Bool = false
        var pendingVariablesUpdate: String? = nil
        private var lastNativeTouchAt: ContinuousClock.Instant? = nil
        private var reloadTimestamps: [Date] = []

        init(
            api: RelayAPI,
            openURL: OpenURLAction,
            onHeightChange: @escaping (CGFloat) -> Void,
            onSlashRequest: @escaping (String) -> Void,
            onSendRequest: @escaping (String) -> Void,
            onFillDraft: @escaping (String) -> Void
        ) {
            self.schemeHandler = TavernAssetSchemeHandler(api: api)
            self.openURL = openURL
            self.onHeightChange = onHeightChange
            self.onSlashRequest = onSlashRequest
            self.onSendRequest = onSendRequest
            self.onFillDraft = onFillDraft
        }

        func recordNativeTouch() {
            lastNativeTouchAt = .now
        }

        private func hasValidNativeTouch(consume: Bool) -> Bool {
            guard TavernHTMLSandboxPolicy.isNativeTouchRecent(lastTouch: lastNativeTouchAt) else {
                return false
            }
            if consume {
                lastNativeTouchAt = nil
            }
            return true
        }

        func pushVariablesUpdate(_ variablesJSON: String, into webView: WKWebView) {
            guard isDocumentLoaded else {
                pendingVariablesUpdate = variablesJSON
                return
            }
            let safe = TavernWebViewRepresentable.sanitizeJSONForScript(variablesJSON)
            let script = "window.__RELAY_UPDATE_VARS__ && window.__RELAY_UPDATE_VARS__(\(safe));"
            webView.evaluateJavaScript(script, completionHandler: nil)
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            // Only accept bridge messages originating from the main frame.
            guard message.frameInfo.isMainFrame else { return }

            switch message.name {
            case "relayHeight":
                if let num = message.body as? NSNumber {
                    let raw = num.doubleValue
                    guard raw.isFinite, raw > 0 else { return }
                    let h = CGFloat(raw)
                    Task { @MainActor [weak self] in
                        self?.onHeightChange(h)
                    }
                }
            case "relaySlash":
                guard isDocumentLoaded,
                      hasValidNativeTouch(consume: true),
                      let payload = message.body as? [String: Any],
                      let cmd = payload["text"] as? String,
                      !cmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    // Reject silent page-load or non-natively-touched slash invocations.
                    return
                }
                Task { @MainActor [weak self] in
                    self?.onSlashRequest(cmd)
                }
            case "relaySend":
                guard isDocumentLoaded,
                      hasValidNativeTouch(consume: true),
                      let payload = message.body as? [String: Any],
                      let text = payload["text"] as? String,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    // Reject silent page-load or non-natively-touched message sends.
                    return
                }
                Task { @MainActor [weak self] in
                    self?.onSendRequest(text)
                }
            case "relayFillDraft":
                guard isDocumentLoaded,
                      hasValidNativeTouch(consume: false),
                      let payload = message.body as? [String: Any],
                      let text = payload["text"] as? String else {
                    return
                }
                Task { @MainActor [weak self] in
                    self?.onFillDraft(text)
                }
            default:
                break
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isDocumentLoaded = true
            if let queued = pendingVariablesUpdate {
                pendingVariablesUpdate = nil
                pushVariablesUpdate(queued, into: webView)
            }
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
            let decision = TavernHTMLSandboxPolicy.navigationDecision(
                url: navigationAction.request.url,
                isMainFrame: navigationAction.targetFrame?.isMainFrame ?? false,
                isLinkActivated: navigationAction.navigationType == .linkActivated,
                allowedCardURL: allowedCardURL
            )
            if let external = decision.openExternally {
                openURL(external)
            }
            return decision.allowInWebView ? .allow : .cancel
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            isDocumentLoaded = false
            guard let cardURL = allowedCardURL else { return }
            let now = Date()
            reloadTimestamps.removeAll { now.timeIntervalSince($0) > 30 }
            guard reloadTimestamps.count < 3 else { return }
            reloadTimestamps.append(now)
            webView.load(URLRequest(url: cardURL))
        }
    }
}
