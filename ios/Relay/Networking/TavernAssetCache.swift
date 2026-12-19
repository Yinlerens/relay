import SwiftUI
import UIKit
import WebKit

// MARK: - Authenticated Tavern image & raw asset L1+L2 cache

final class CachedRawAsset: NSObject, @unchecked Sendable {
    let data: Data
    let mimeType: String?

    init(data: Data, mimeType: String?) {
        self.data = data
        self.mimeType = mimeType
    }
}

@MainActor
final class TavernAssetCache {
    static let shared = TavernAssetCache()

    private let cache = NSCache<NSString, UIImage>()
    private let rawCache = NSCache<NSString, CachedRawAsset>()
    private var inflight: [String: Task<UIImage?, Never>] = [:]
    private var inflightRaw: [String: Task<(Data, String?), Error>] = [:]
    private var generation: UInt64 = 0

    private init() {
        cache.countLimit = 220
        cache.totalCostLimit = 128 * 1024 * 1024
        rawCache.countLimit = 320
        rawCache.totalCostLimit = 48 * 1024 * 1024
    }

    func cached(_ key: String) -> UIImage? {
        let canonical = RelayDiskCache.normalizeAssetKey(key)
        return cache.object(forKey: canonical as NSString)
    }

    func store(_ image: UIImage, for key: String) {
        let canonical = RelayDiskCache.normalizeAssetKey(key)
        cache.setObject(image, forKey: canonical as NSString, cost: SharedImageDiskCache.imageMemoryCost(image))
    }

    func clear() {
        generation &+= 1
        cache.removeAllObjects()
        rawCache.removeAllObjects()
        let imgTasks = Array(inflight.values)
        inflight.removeAll()
        for task in imgTasks { task.cancel() }
        let rawTasks = Array(inflightRaw.values)
        inflightRaw.removeAll()
        for task in rawTasks { task.cancel() }
    }

    /// Two-tier raw asset loader (48MB memory NSCache -> RelayDiskCache -> network) with concurrent deduplication
    /// and generation fencing so `clear()` never suffers stale write-backs.
    func rawAsset(for pathOrUrl: String, api: RelayAPI) async throws -> (data: Data, mimeType: String?) {
        let trimmed = pathOrUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RelayAPIError.invalidURL }
        let canonical = RelayDiskCache.normalizeAssetKey(trimmed)

        if let hit = rawCache.object(forKey: canonical as NSString) {
            return (hit.data, hit.mimeType)
        }
        if let running = inflightRaw[canonical] {
            let value = try await running.value
            return (value.0, value.1)
        }

        let capturedGen = generation
        let diskServerKey = RelayDiskCache.serverKey(for: api.baseURL.absoluteString)

        let task = Task.detached(priority: .userInitiated) { () async throws -> (Data, String?) in
            try Task.checkCancellation()
            let diskGen = await RelayDiskCache.shared.currentGeneration()
            if let disk = await RelayDiskCache.shared.loadAsset(key: canonical, serverKey: diskServerKey) {
                return (disk.data, disk.mimeType)
            }
            try Task.checkCancellation()
            let fetched = try await api.tavernAssetData(pathOrRelativeUrl: trimmed)
            try Task.checkCancellation()
            await RelayDiskCache.shared.saveAsset(
                key: canonical,
                data: fetched.data,
                mimeType: fetched.mimeType,
                serverKey: diskServerKey,
                expectedGeneration: diskGen
            )
            return (fetched.data, fetched.mimeType)
        }
        inflightRaw[canonical] = task
        defer {
            if inflightRaw[canonical] == task {
                inflightRaw[canonical] = nil
            }
        }
        let result = try await task.value
        if generation == capturedGen && !Task.isCancelled {
            rawCache.setObject(CachedRawAsset(data: result.0, mimeType: result.1), forKey: canonical as NSString, cost: result.0.count)
        }
        return (result.0, result.1)
    }

    func image(for pathOrUrl: String, api: RelayAPI) async -> UIImage? {
        let trimmed = pathOrUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let canonical = RelayDiskCache.normalizeAssetKey(trimmed)

        if let hit = cache.object(forKey: canonical as NSString) { return hit }
        if let running = inflight[canonical] { return await running.value }

        let capturedGen = generation

        let task = Task.detached(priority: .userInitiated) { () async -> UIImage? in
            if Task.isCancelled { return nil }
            guard let (data, _) = try? await TavernAssetCache.shared.rawAsset(for: trimmed, api: api),
                  !Task.isCancelled,
                  let decoded = UIImage(data: data) else {
                return nil
            }
            return await decoded.byPreparingForDisplay() ?? decoded
        }
        inflight[canonical] = task
        let result = await task.value
        if inflight[canonical] == task {
            inflight[canonical] = nil
        }
        if let result, generation == capturedGen, !Task.isCancelled {
            store(result, for: canonical)
        }
        return result
    }
}

// MARK: - Native SwiftUI Tavern image view

struct TavernAssetImageView: View {
    @Environment(AppStore.self) private var store
    var pathOrUrl: String?
    var fallbackText: String = ""
    var fallbackSymbol: String = "person.fill"
    var contentMode: ContentMode = .fill

    @State private var image: UIImage?
    @State private var failed = false

    private var cleanKey: String {
        (pathOrUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .transition(.opacity)
            } else if failed || cleanKey.isEmpty {
                ZStack {
                    LinearGradient(
                        colors: [Color(hex: 0x2B283A).opacity(0.22), Color(hex: 0x6E73F0).opacity(0.16)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    if let first = fallbackText.trimmingCharacters(in: .whitespacesAndNewlines).first {
                        Text(String(first).uppercased())
                            .font(RelayFont.display(17, weight: .semibold))
                            .foregroundStyle(Palette.textSecondary)
                    } else {
                        Image(systemName: fallbackSymbol)
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(Palette.textTertiary)
                    }
                }
            } else {
                ZStack {
                    Palette.fieldFill
                    ProgressView()
                        .controlSize(.mini)
                }
            }
        }
        .task(id: cleanKey) {
            guard !cleanKey.isEmpty else {
                image = nil
                failed = true
                return
            }
            if let hit = TavernAssetCache.shared.cached(cleanKey) {
                image = hit
                failed = false
                return
            }
            guard let api = store.api else {
                image = nil
                failed = true
                return
            }
            failed = false
            let loaded = await TavernAssetCache.shared.image(for: cleanKey, api: api)
            withAnimation(.easeOut(duration: 0.22)) {
                image = loaded
                failed = loaded == nil
            }
        }
    }
}

// MARK: - Full-screen Tavern image viewer

struct TavernImageItem: Identifiable, Hashable, Sendable {
    let id = UUID()
    let url: String
    let alt: String
    let sourceId: String

    init(url: String, alt: String, sourceId: String? = nil) {
        self.url = url
        self.alt = alt
        self.sourceId = sourceId ?? url
    }
}

struct TavernImageViewer: View {
    let item: TavernImageItem

    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var failed = false
    @State private var retryNonce = 0
    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero
    @State private var chromeVisible = true

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .offset(offset)
                    .gesture(magnify)
                    .gesture(panDrag, isEnabled: scale > 1.01)
                    .onTapGesture(count: 2) {
                        Haptics.tap(.soft)
                        withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                            if scale > 1.01 {
                                resetZoom()
                            } else {
                                scale = 2.5
                                baseScale = 2.5
                            }
                        }
                    }
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.2)) { chromeVisible.toggle() }
                    }
                    .ignoresSafeArea()
                    .transition(.opacity)
            } else if failed {
                VStack(spacing: 14) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(.white.opacity(0.72))
                    Text("图片加载失败")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                    Button("重试") {
                        Haptics.tap(.soft)
                        failed = false
                        retryNonce &+= 1
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .glassCapsule(interactive: true)
                }
            } else {
                ProgressView()
                    .tint(.white)
                    .controlSize(.large)
            }
        }
        .overlay(alignment: .topTrailing) {
            if chromeVisible {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .padding(.trailing, 18)
                .padding(.top, 8)
                .transition(.opacity)
                .accessibilityLabel("关闭")
            }
        }
        .overlay(alignment: .bottom) {
            if chromeVisible {
                HStack(spacing: 12) {
                    Text(item.alt.isEmpty ? "图片预览" : item.alt)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let image {
                        ShareLink(
                            item: Image(uiImage: image),
                            preview: SharePreview(item.alt.isEmpty ? "酒馆图片" : item.alt, image: Image(uiImage: image))
                        ) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                    }
                }
                .padding(.horizontal, 18)
                .frame(height: 44)
                .glassCapsule()
                .padding(.bottom, 16)
                .transition(.opacity)
            }
        }
        .environment(\.colorScheme, .dark)
        .statusBarHidden(!chromeVisible)
        .task(id: "\(item.url)|\(retryNonce)") {
            image = nil
            failed = false
            if let cached = TavernAssetCache.shared.cached(item.url) {
                image = cached
                return
            }
            guard let api = store.api else {
                failed = true
                return
            }
            let loaded = await TavernAssetCache.shared.image(for: item.url, api: api)
            withAnimation(.easeOut(duration: 0.25)) {
                image = loaded
                failed = loaded == nil
            }
        }
    }

    private var magnify: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                scale = min(max(baseScale * value.magnification, 1), 6)
            }
            .onEnded { _ in
                baseScale = scale
                if scale <= 1.01 {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.82)) { resetZoom() }
                }
            }
    }

    private var panDrag: some Gesture {
        DragGesture()
            .onChanged { value in
                offset = CGSize(
                    width: baseOffset.width + value.translation.width,
                    height: baseOffset.height + value.translation.height
                )
            }
            .onEnded { _ in
                baseOffset = offset
            }
    }

    private func resetZoom() {
        scale = 1
        baseScale = 1
        offset = .zero
        baseOffset = .zero
    }
}

// MARK: - WKURLSchemeHandler for `relay-st://card/<nonce>` and `relay-st://asset?path=...`

/// Serves Tavern card main documents with HTTP-level `Content-Security-Policy` headers via
/// `relay-st://card/<nonce>` and proxies SillyTavern assets via `relay-st://asset?path=...`
/// using Bearer auth without ever embedding tokens in HTML.
@MainActor
final class TavernAssetSchemeHandler: NSObject, WKURLSchemeHandler {
    private var api: RelayAPI
    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var cardDocuments: [String: Data] = [:]

    init(api: RelayAPI) {
        self.api = api
    }

    func updateAPI(_ newAPI: RelayAPI) {
        self.api = newAPI
    }

    /// Registers a card HTML document under a fresh one-time nonce route (`relay-st://card/__card__/<nonce>`),
    /// replacing any previous document for this WebView instance.
    func registerCardDocument(html: String) -> URL {
        let nonce = UUID().uuidString.lowercased()
        cardDocuments = [nonce: Data(html.utf8)]
        return URL(string: "relay-st://card/__card__/\(nonce)")!
    }

    func clearCardDocuments() {
        cardDocuments.removeAll()
        let tasks = Array(activeTasks.values)
        activeTasks.removeAll()
        for task in tasks { task.cancel() }
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        let requestURL = urlSchemeTask.request.url ?? URL(string: "relay-st://asset")!

        // Main card document route: enforce CSP via HTTP response header (cannot be bypassed by HTML comments or body-first tags).
        if requestURL.host?.lowercased() == "card",
           requestURL.path.hasPrefix("/__card__/") {
            let nonce = String(requestURL.path.dropFirst("/__card__/".count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .lowercased()
            guard !nonce.isEmpty, let docData = cardDocuments[nonce] else {
                urlSchemeTask.didFailWithError(
                    NSError(
                        domain: "TavernAssetSchemeHandler",
                        code: 404,
                        userInfo: [NSLocalizedDescriptionKey: "Card document not found"]
                    )
                )
                return
            }
            let headers: [String: String] = [
                "Content-Type": "text/html; charset=utf-8",
                "Content-Length": "\(docData.count)",
                "Cache-Control": "no-store",
                "X-Content-Type-Options": "nosniff",
                "Content-Security-Policy": TavernHTMLSandboxPolicy.cspContent,
            ]
            let response: URLResponse = HTTPURLResponse(
                url: requestURL,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            ) ?? URLResponse(
                url: requestURL,
                mimeType: "text/html",
                expectedContentLength: docData.count,
                textEncodingName: "utf-8"
            )
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(docData)
            urlSchemeTask.didFinish()
            return
        }

        let rawURL = requestURL.absoluteString
        let currentAPI = self.api

        let task = Task { @MainActor [weak self] in
            do {
                let (data, serverMime) = try await TavernAssetCache.shared.rawAsset(for: rawURL, api: currentAPI)
                guard let self, self.activeTasks.removeValue(forKey: key) != nil, !Task.isCancelled else {
                    return
                }
                let resolved = Self.resolvedMime(serverMime: serverMime, rawURL: rawURL)
                let headers: [String: String] = [
                    "Content-Type": resolved.headerValue,
                    "Content-Length": "\(data.count)",
                    "Cache-Control": "private, max-age=3600",
                    "X-Content-Type-Options": "nosniff",
                    "Content-Security-Policy": TavernHTMLSandboxPolicy.assetCSPContent,
                    "Access-Control-Allow-Origin": "relay-st://card",
                ]
                let response: URLResponse = HTTPURLResponse(
                    url: requestURL,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: headers
                ) ?? URLResponse(
                    url: requestURL,
                    mimeType: resolved.mimeType,
                    expectedContentLength: data.count,
                    textEncodingName: resolved.isUTF8 ? "utf-8" : nil
                )
                urlSchemeTask.didReceive(response)
                urlSchemeTask.didReceive(data)
                urlSchemeTask.didFinish()
            } catch {
                guard let self, self.activeTasks.removeValue(forKey: key) != nil, !Task.isCancelled else {
                    return
                }
                urlSchemeTask.didFailWithError(error)
            }
        }
        activeTasks[key] = task
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        activeTasks.removeValue(forKey: key)?.cancel()
    }

    static func resolvedMime(serverMime: String?, rawURL: String) -> (mimeType: String, headerValue: String, isUTF8: Bool) {
        let target = URLComponents(string: rawURL)?.queryItems?.first(where: { $0.name == "path" })?.value ?? rawURL
        let pathOnly = target.split(separator: "?").first.map(String.init) ?? target
        let ext = (pathOnly as NSString).pathExtension.lowercased()

        // Never render untrusted asset paths as HTML documents.
        if ext == "html" || ext == "htm" || ext == "xhtml" {
            return ("application/octet-stream", "application/octet-stream", false)
        }

        // Enforce strict web MIME types by extension so scripts/styles/SVGs/fonts execute cleanly in WKWebView.
        switch ext {
        case "js", "mjs":
            return ("application/javascript", "application/javascript; charset=utf-8", true)
        case "css":
            return ("text/css", "text/css; charset=utf-8", true)
        case "svg":
            return ("image/svg+xml", "image/svg+xml", true)
        case "woff2":
            return ("font/woff2", "font/woff2", false)
        case "woff":
            return ("font/woff", "font/woff", false)
        case "ttf":
            return ("font/ttf", "font/ttf", false)
        default:
            break
        }

        if let serverMime {
            let trimmed = serverMime.split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
            if trimmed == "text/html" || trimmed == "application/xhtml+xml" {
                return ("application/octet-stream", "application/octet-stream", false)
            }
            if !trimmed.isEmpty && trimmed != "application/octet-stream" && trimmed != "text/plain" {
                let utf8 = trimmed.hasPrefix("text/") || trimmed.contains("javascript") || trimmed.contains("json") || trimmed.contains("xml")
                return (trimmed, utf8 ? "\(trimmed); charset=utf-8" : trimmed, utf8)
            }
        }

        switch ext {
        case "png": return ("image/png", "image/png", false)
        case "jpg", "jpeg": return ("image/jpeg", "image/jpeg", false)
        case "webp": return ("image/webp", "image/webp", false)
        case "gif": return ("image/gif", "image/gif", false)
        case "json": return ("application/json", "application/json; charset=utf-8", true)
        case "mp3": return ("audio/mpeg", "audio/mpeg", false)
        case "ogg": return ("audio/ogg", "audio/ogg", false)
        default: return ("application/octet-stream", "application/octet-stream", false)
        }
    }
}
