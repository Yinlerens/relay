import CryptoKit
import SwiftUI
import UIKit

/// Memory + disk cache for authenticated Telegram avatars, thumbnails, photos, and WebP stickers.
actor TgImageCache {
    static let shared = TgImageCache()

    private let memory = NSCache<NSString, UIImage>()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    private let diskDir: URL

    init() {
        memory.countLimit = 320
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = caches.appendingPathComponent("TgMediaThumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        diskDir = dir
    }

    private func diskPath(for key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return diskDir.appendingPathComponent(hex)
    }

    func image(relativePath: String, api: RelayAPI?) async -> UIImage? {
        guard let api, !relativePath.isEmpty else { return nil }
        let cacheKey = "\(api.baseURL.absoluteString)|\(relativePath)"
        if let hit = memory.object(forKey: cacheKey as NSString) {
            return hit
        }

        let fileURL = diskPath(for: cacheKey)
        if let diskData = try? Data(contentsOf: fileURL),
           let decoded = UIImage(data: diskData) {
            memory.setObject(decoded, forKey: cacheKey as NSString)
            return decoded
        }

        if let existing = inFlight[cacheKey] {
            return await existing.value
        }

        let task = Task<UIImage?, Never> {
            guard let fullURL = Self.resolveURL(baseURL: api.baseURL, relativePath: relativePath) else {
                return nil
            }
            var req = URLRequest(url: fullURL)
            req.timeoutInterval = 30
            if !api.token.isEmpty {
                req.setValue("Bearer \(api.token)", forHTTPHeaderField: "Authorization")
            }
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  !data.isEmpty,
                  let img = UIImage(data: data) else {
                return nil
            }
            try? data.write(to: fileURL, options: .atomic)
            return img
        }

        inFlight[cacheKey] = task
        let result = await task.value
        inFlight.removeValue(forKey: cacheKey)
        if let result {
            memory.setObject(result, forKey: cacheKey as NSString)
        }
        return result
    }

    func clear() {
        memory.removeAllObjects()
        try? FileManager.default.removeItem(at: diskDir)
        try? FileManager.default.createDirectory(at: diskDir, withIntermediateDirectories: true)
    }

    nonisolated static func resolveURL(baseURL: URL, relativePath: String, queryToken: String? = nil) -> URL? {
        var baseStr = baseURL.absoluteString
        while baseStr.hasSuffix("/") { baseStr.removeLast() }
        let pathStr = relativePath.hasPrefix("/") ? relativePath : "/\(relativePath)"
        guard var comps = URLComponents(string: baseStr + pathStr) else { return nil }
        if let queryToken, !queryToken.isEmpty {
            var items = comps.queryItems ?? []
            if !items.contains(where: { $0.name == "token" }) {
                items.append(URLQueryItem(name: "token", value: queryToken))
            }
            comps.queryItems = items
        }
        return comps.url
    }
}

// MARK: - Authentic Telegram Peer Avatar View

struct TgPeerAvatarView: View {
    let peerId: Int
    let title: String
    let avatarPath: String?
    var isSelf: Bool = false
    var size: CGFloat = 48
    var api: RelayAPI?

    @State private var image: UIImage? = nil

    var body: some View {
        ZStack {
            if isSelf {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [Color(hex: 0x4FACFE), Color(hex: 0x1D7EC9)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Image(systemName: "bookmark.fill")
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundStyle(.white)
            } else if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                let baseColor = TgFormatters.peerColor(for: peerId)
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [baseColor.opacity(0.82), baseColor],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                Text(TgFormatters.initials(for: title))
                    .font(.system(size: size * 0.39, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().stroke(Palette.hairline, lineWidth: 0.5))
        .task(id: avatarPath) {
            guard !isSelf, let avatarPath, !avatarPath.isEmpty else {
                image = nil
                return
            }
            image = await TgImageCache.shared.image(relativePath: avatarPath, api: api)
        }
    }
}

// MARK: - Authenticated Media Thumbnail / Photo View

struct TgRemoteImageView: View {
    let relativePath: String?
    let api: RelayAPI?
    var contentMode: ContentMode = .fill

    @State private var image: UIImage? = nil
    @State private var isLoading = false

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                Rectangle()
                    .fill(Palette.fieldFill)
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textTertiary)
                }
            }
        }
        .task(id: relativePath) {
            guard let relativePath, !relativePath.isEmpty else {
                image = nil
                return
            }
            isLoading = true
            image = await TgImageCache.shared.image(relativePath: relativePath, api: api)
            isLoading = false
        }
    }
}
