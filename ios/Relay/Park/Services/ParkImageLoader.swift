import CryptoKit
import Foundation
import SwiftUI
import UIKit

/// Guards image downloads against HTTP redirects pointing to loopback/private/metadata/Relay addresses
/// and strips auth/cookie headers on cross-host redirects.
private final class ParkImageRedirectGuardDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url,
              (try? ParkNetworkSecurity.validatePublicURL(nextURL)) != nil else {
            completionHandler(nil)
            return
        }
        if let prevScheme = response.url?.scheme?.lowercased(),
           prevScheme == "https",
           nextURL.scheme?.lowercased() != "https" {
            completionHandler(nil)
            return
        }
        var sanitized = request
        if response.url?.host?.lowercased() != nextURL.host?.lowercased() {
            sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(sanitized)
    }
}

/// Downloads, caches (via `SharedImageDiskCache` with LRU quota & `generation` safety), optionally
/// AES-CBC decrypts (`imageDecrypt`), and horizontally unscrambles (`unscramble-strips`) remote images
/// for all Park plugins off the main thread.
final class ParkImageLoader: Sendable {
    static let shared = ParkImageLoader()

    private let cache: SharedImageDiskCache
    private let session: URLSession

    init(
        directoryName: String = "RelayParkImages",
        customDirectory: URL? = nil,
        memoryCountLimit: Int = 180,
        memoryCostLimit: Int = 96 * 1024 * 1024,
        diskByteLimit: Int64 = 200 * 1024 * 1024
    ) {
        self.cache = SharedImageDiskCache(
            directoryName: directoryName,
            customDirectory: customDirectory,
            memoryCountLimit: memoryCountLimit,
            memoryCostLimit: memoryCostLimit,
            diskByteLimit: diskByteLimit,
            pruneTargetRatio: 0.80,
            pruneWriteBytesThreshold: 4 * 1024 * 1024,
            maxDownloadBytes: 25 * 1024 * 1024,
            fileExtension: "img"
        )

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 22
        cfg.timeoutIntervalForResource = 40
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        self.session = URLSession(
            configuration: cfg,
            delegate: ParkImageRedirectGuardDelegate(),
            delegateQueue: nil
        )
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    @MainActor
    static func registerWithCacheCoordinator() {
        SharedCacheCoordinator.shared.register(
            id: "park.images",
            usageBytes: { await ParkImageLoader.shared.diskUsageBytes() },
            clear: { await ParkImageLoader.shared.clearCache() }
        )
    }

    func clearCache() async {
        await cache.clear()
    }

    func diskUsageBytes() async -> Int64 {
        await cache.diskUsageBytes()
    }

    /// Fast synchronous L1 memory lookup so SwiftUI cells can render cached covers without flicker.
    func cachedImage(
        urlString: String,
        sourceKey: String,
        decrypt: ParkImageDecryptSpec? = nil,
        unscrambleSegments: Int = 0
    ) -> UIImage? {
        let cacheId = Self.cacheIdentifier(
            urlString: urlString,
            sourceKey: sourceKey,
            decrypt: decrypt,
            segments: unscrambleSegments
        )
        return cache.cachedImage(forKey: cacheId)
    }

    func loadImage(
        urlString: String,
        fallbacks: [String] = [],
        sourceKey: String,
        headers: [String: String] = [:],
        decrypt: ParkImageDecryptSpec? = nil,
        unscrambleSegments: Int = 0
    ) async throws -> UIImage {
        if urlString.hasPrefix("data:image"),
           let comma = urlString.firstIndex(of: ",") {
            let b64 = String(urlString[urlString.index(after: comma)...])
            let decoded: UIImage? = await Task.detached(priority: .userInitiated) {
                guard let data = Data(base64Encoded: b64) else { return nil }
                return await SharedImageDiskCache.decodeImageForDisplay(data)
            }.value
            if let decoded {
                return decoded
            }
        }

        let cacheId = Self.cacheIdentifier(
            urlString: urlString,
            sourceKey: sourceKey,
            decrypt: decrypt,
            segments: unscrambleSegments
        )
        if let mem = cache.cachedImage(forKey: cacheId) {
            return mem
        }

        let session = self.session
        var candidates = [urlString]
        for fb in fallbacks where !fb.isEmpty && !candidates.contains(fb) {
            candidates.append(fb)
        }
        let candidateList = candidates

        return try await cache.load(cacheKey: cacheId) {
            var lastError: Error = URLError(.badURL)
            for candidate in candidateList {
                try Task.checkCancellation()
                guard let url = URL(string: candidate) else { continue }
                do {
                    try ParkNetworkSecurity.validatePublicURL(url, sourceKey: sourceKey)
                    let rawData = try await Self.downloadBytes(
                        session: session,
                        url: url,
                        sourceKey: sourceKey,
                        headers: headers
                    )
                    return try await Self.decodeTransformAndPrepare(
                        rawData: rawData,
                        decrypt: decrypt,
                        unscrambleSegments: unscrambleSegments
                    )
                } catch {
                    lastError = error
                }
            }
            throw lastError
        }
    }

    private static func downloadBytes(
        session: URLSession,
        url: URL,
        sourceKey: String,
        headers: [String: String]
    ) async throws -> Data {
        var req = URLRequest(url: url, timeoutInterval: 22)
        req.httpShouldHandleCookies = false
        let ua = await ParkNetwork.shared.effectiveUserAgent(for: sourceKey)
        var hasUA = false
        var hasCookie = false
        for (k, v) in headers {
            let lower = k.lowercased()
            if lower == "user-agent" { hasUA = true }
            if lower == "cookie" { hasCookie = true }
            req.setValue(v, forHTTPHeaderField: k)
        }
        if !hasUA {
            req.setValue(ua, forHTTPHeaderField: "User-Agent")
        }
        if !hasCookie, let cookieStr = await ParkNetwork.shared.cookieHeaderString(for: sourceKey, url: url) {
            req.setValue(cookieStr, forHTTPHeaderField: "Cookie")
        }

        let (data, res) = try await session.data(for: req)
        if let http = res as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw ParkPluginError(code: "HTTP", message: "图片加载 HTTP \(http.statusCode)", status: http.statusCode)
        }
        guard !data.isEmpty, data.count <= 25 * 1024 * 1024 else {
            throw ParkPluginError(code: "PARSE", message: "图片数据大小异常")
        }
        return data
    }

    // MARK: - AES-CBC Image Decryption & JMComic Horizontal Strip Reassembly

    /// Decodes, optionally decrypts / unscrambles, prepares for GPU display off-actor, and produces
    /// compact disk bytes (original bytes when untransformed; JPEG 0.88 for unscrambled strips instead of lossless PNG).
    static func decodeTransformAndPrepare(
        rawData: Data,
        decrypt: ParkImageDecryptSpec?,
        unscrambleSegments: Int
    ) async throws -> SharedImageDiskCache.LoadedImage {
        var baseImage: UIImage? = UIImage(data: rawData)
        var persistableData: Data = rawData

        // Matches `remote_image.rs`: if rawData is already a valid plaintext image, keep it; else decrypt via AES-CBC.
        if baseImage == nil,
           let decrypt,
           decrypt.type.lowercased() == "aes-cbc" {
            let decrypted = try ParkCrypto.aesCbcDecryptBytes(data: rawData, key: decrypt.key, iv: decrypt.iv)
            baseImage = UIImage(data: decrypted)
            persistableData = decrypted
        }

        guard let unwrapped = baseImage else {
            throw ParkPluginError(code: "PARSE", message: "无法解码图片格式")
        }

        if unscrambleSegments > 1 {
            let restored = try unscrambleStrips(unwrapped, segments: unscrambleSegments)
            let compressedDiskData = restored.jpegData(compressionQuality: 0.88) ?? restored.pngData()
            let prepared = await restored.byPreparingForDisplay() ?? restored
            return SharedImageDiskCache.LoadedImage(image: prepared, diskData: compressedDiskData)
        }

        let prepared = await unwrapped.byPreparingForDisplay() ?? unwrapped
        return SharedImageDiskCache.LoadedImage(image: prepared, diskData: persistableData)
    }

    static func decodeAndTransform(
        rawData: Data,
        decrypt: ParkImageDecryptSpec?,
        unscrambleSegments: Int
    ) throws -> UIImage {
        var baseImage: UIImage? = UIImage(data: rawData)

        if baseImage == nil,
           let decrypt,
           decrypt.type.lowercased() == "aes-cbc" {
            let decrypted = try ParkCrypto.aesCbcDecryptBytes(data: rawData, key: decrypt.key, iv: decrypt.iv)
            baseImage = UIImage(data: decrypted)
        }

        guard let unwrapped = baseImage else {
            throw ParkPluginError(code: "PARSE", message: "无法解码图片格式")
        }

        if unscrambleSegments > 1 {
            return try unscrambleStrips(unwrapped, segments: unscrambleSegments)
        }
        return unwrapped
    }

    /// Reassembles an image cut into `segments` reversed horizontal strips (JMComic `unscramble-strips`).
    /// Exact port of `native/park-media/src/images.rs` lines 125-137.
    static func unscrambleStrips(_ image: UIImage, segments: Int) throws -> UIImage {
        guard segments > 1 else { return image }
        let normalized = normalizeOrientation(image)
        guard let cg = normalized.cgImage else { return image }
        let width = cg.width
        let height = cg.height
        guard width > 0, height >= segments else { return image }

        let step = height / segments
        let rest = height % segments

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)

        return renderer.image { _ in
            for i in 0..<segments {
                let rows = step + (i == 0 ? rest : 0)
                let fromTopY = height - step * (i + 1) - rest
                let toTopY = step * i + (i == 0 ? 0 : rest)
                if let slice = cg.cropping(to: CGRect(x: 0, y: fromTopY, width: width, height: rows)) {
                    UIImage(cgImage: slice, scale: 1.0, orientation: .up)
                        .draw(in: CGRect(x: 0, y: toTopY, width: width, height: rows))
                }
            }
        }
    }

    private static func normalizeOrientation(_ image: UIImage) -> UIImage {
        if image.imageOrientation == .up, let cg = image.cgImage {
            return UIImage(cgImage: cg, scale: 1.0, orientation: .up)
        }
        let pixelSize = CGSize(
            width: image.size.width * image.scale,
            height: image.size.height * image.scale
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        return UIGraphicsImageRenderer(size: pixelSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: pixelSize))
        }
    }

    static func cacheIdentifier(
        urlString: String,
        sourceKey: String,
        decrypt: ParkImageDecryptSpec?,
        segments: Int
    ) -> String {
        let decPart = decrypt.map { "\($0.type):\($0.key):\($0.iv)" } ?? "plain"
        let raw = "\(sourceKey)|\(urlString)|\(decPart)|seg=\(segments)"
        return SharedImageDiskCache.sha256Hex(raw)
    }
}

// MARK: - Reusable Authenticated Cover & Image SwiftUI View

struct ParkRemoteImageView: View {
    var urlString: String
    var fallbacks: [String] = []
    var sourceKey: String
    var headers: [String: String] = [:]
    var decrypt: ParkImageDecryptSpec? = nil
    var unscrambleSegments: Int = 0
    var contentMode: ContentMode = .fill
    var blurred: Bool = false

    @State private var uiImage: UIImage?
    @State private var failed = false
    @State private var retrySeed = 0

    var body: some View {
        ZStack {
            if let uiImage {
                Image(uiImage: uiImage)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .blur(radius: blurred ? 20 : 0)
                    .overlay {
                        if blurred {
                            ZStack {
                                Color.black.opacity(0.18)
                                Image(systemName: "eye.slash.fill")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.88))
                                    .padding(8)
                                    .background(.ultraThinMaterial, in: Circle())
                            }
                        }
                    }
            } else if failed {
                VStack(spacing: 6) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.system(size: 20))
                        .foregroundStyle(Palette.textTertiary)
                    Button("重试") {
                        retrySeed += 1
                    }
                    .font(.system(size: 11, weight: .medium))
                    .buttonStyle(.plain)
                    .foregroundStyle(ParkTheme.tint)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.fieldFill)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Palette.fieldFill)
            }
        }
        .task(id: "\(urlString)|\(unscrambleSegments)|\(retrySeed)") {
            guard !urlString.isEmpty else {
                failed = true
                return
            }
            if let cached = ParkImageLoader.shared.cachedImage(
                urlString: urlString,
                sourceKey: sourceKey,
                decrypt: decrypt,
                unscrambleSegments: unscrambleSegments
            ) {
                uiImage = cached
                failed = false
                return
            }
            failed = false
            do {
                let loaded = try await ParkImageLoader.shared.loadImage(
                    urlString: urlString,
                    fallbacks: fallbacks,
                    sourceKey: sourceKey,
                    headers: headers,
                    decrypt: decrypt,
                    unscrambleSegments: unscrambleSegments
                )
                if !Task.isCancelled {
                    uiImage = loaded
                }
            } catch {
                if !Task.isCancelled {
                    failed = true
                }
            }
        }
    }
}
