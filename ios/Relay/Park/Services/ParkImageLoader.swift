import CryptoKit
import Foundation
import SwiftUI
import UIKit

/// Downloads, caches, optionally AES-CBC decrypts (`imageDecrypt`), and horizontally unscrambles (`unscramble-strips`)
/// remote images for all Park plugins on-device.
actor ParkImageLoader {
    static let shared = ParkImageLoader()

    private let memoryCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 220
        c.totalCostLimit = 120 * 1024 * 1024
        return c
    }()

    private let diskDirectory: URL
    private let session: URLSession
    private var inFlight: [String: Task<UIImage, Error>] = [:]

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.diskDirectory = caches.appendingPathComponent("RelayParkImages", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 22
        cfg.timeoutIntervalForResource = 40
        cfg.httpShouldSetCookies = false
        self.session = URLSession(configuration: cfg)
    }

    func clearCache() {
        memoryCache.removeAllObjects()
        try? FileManager.default.removeItem(at: diskDirectory)
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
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
            if let data = Data(base64Encoded: b64), let img = UIImage(data: data) {
                return img
            }
        }

        let cacheId = Self.cacheIdentifier(
            urlString: urlString,
            sourceKey: sourceKey,
            decrypt: decrypt,
            segments: unscrambleSegments
        )
        if let mem = memoryCache.object(forKey: cacheId as NSString) {
            return mem
        }

        let diskFile = diskDirectory.appendingPathComponent("\(cacheId).img")
        if FileManager.default.fileExists(atPath: diskFile.path),
           let diskData = try? Data(contentsOf: diskFile),
           let diskImg = UIImage(data: diskData) {
            let cost = Int(diskImg.size.width * diskImg.size.height * 4)
            memoryCache.setObject(diskImg, forKey: cacheId as NSString, cost: cost)
            return diskImg
        }

        if let running = inFlight[cacheId] {
            return try await running.value
        }

        let task = Task<UIImage, Error> {
            var candidates = [urlString]
            for fb in fallbacks where !fb.isEmpty && !candidates.contains(fb) {
                candidates.append(fb)
            }

            var lastError: Error = URLError(.badURL)
            for candidate in candidates {
                guard let url = URL(string: candidate) else { continue }
                do {
                    let rawData = try await downloadBytes(url: url, sourceKey: sourceKey, headers: headers)
                    let decoded = try Self.decodeAndTransform(
                        rawData: rawData,
                        decrypt: decrypt,
                        unscrambleSegments: unscrambleSegments
                    )
                    // Persist final transformed PNG/JPEG to disk cache
                    if let outData = (unscrambleSegments > 1 ? decoded.pngData() : decoded.jpegData(compressionQuality: 0.92)) ?? decoded.pngData() {
                        try? outData.write(to: diskFile, options: .atomic)
                    }
                    return decoded
                } catch {
                    lastError = error
                }
            }
            throw lastError
        }

        inFlight[cacheId] = task
        defer { inFlight.removeValue(forKey: cacheId) }

        let finalImage = try await task.value
        let cost = Int(finalImage.size.width * finalImage.size.height * 4)
        memoryCache.setObject(finalImage, forKey: cacheId as NSString, cost: cost)
        return finalImage
    }

    private func downloadBytes(url: URL, sourceKey: String, headers: [String: String]) async throws -> Data {
        var req = URLRequest(url: url, timeoutInterval: 22)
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

    nonisolated static func decodeAndTransform(
        rawData: Data,
        decrypt: ParkImageDecryptSpec?,
        unscrambleSegments: Int
    ) throws -> UIImage {
        var baseImage: UIImage? = UIImage(data: rawData)

        // Matches `remote_image.rs`: if rawData is already valid plaintext image, keep it; else decrypt via AES-CBC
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
    nonisolated static func unscrambleStrips(_ image: UIImage, segments: Int) throws -> UIImage {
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

    nonisolated private static func normalizeOrientation(_ image: UIImage) -> UIImage {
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

    nonisolated private static func cacheIdentifier(
        urlString: String,
        sourceKey: String,
        decrypt: ParkImageDecryptSpec?,
        segments: Int
    ) -> String {
        let decPart = decrypt.map { "\($0.type):\($0.key):\($0.iv)" } ?? "plain"
        let raw = "\(sourceKey)|\(urlString)|\(decPart)|seg=\(segments)"
        return ParkCrypto.sha256Hex(raw)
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
