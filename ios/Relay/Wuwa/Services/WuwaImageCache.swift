import Foundation
import SwiftUI
import UIKit

/// Memory + disk LRU cache for KuroBBS / WaveShelf remote artwork (avatars, portraits, weapons, echoes),
/// backed by `SharedImageDiskCache` and registered with `SharedCacheCoordinator`.
@MainActor
final class WuwaImageCache {
    static let shared = WuwaImageCache()

    private let diskCache: SharedImageDiskCache

    init(customDirectory: URL? = nil, registerCoordinator: Bool = true) {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)

        let cache = SharedImageDiskCache(
            directoryName: "WuwaArtCache",
            customDirectory: customDirectory,
            memoryCountLimit: 220,
            memoryCostLimit: 96 * 1024 * 1024,
            diskByteLimit: 120 * 1024 * 1024,
            fileExtension: "img",
            session: session
        )
        self.diskCache = cache

        if registerCoordinator {
            SharedCacheCoordinator.shared.register(
                id: "wuwa.images",
                usageBytes: { await cache.diskUsageBytes() },
                clear: { await cache.clear() }
            )
        }
    }

    func cached(_ urlString: String) -> UIImage? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return diskCache.cachedImage(forKey: trimmed)
    }

    func image(for urlString: String) async -> UIImage? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return nil }
        return await diskCache.image(for: url, cacheKey: trimmed, timeout: 18)
    }

    func diskUsageBytes() async -> Int64 {
        await diskCache.diskUsageBytes()
    }

    func clear() async {
        await diskCache.clear()
    }
}

struct WuwaRemoteImage: View {
    var urlString: String
    var fallbackText: String
    var tint: Color = Palette.textSecondary
    var contentMode: ContentMode = .fill

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                ZStack {
                    tint.opacity(0.18)
                    Text(String(fallbackText.prefix(1)))
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(tint)
                }
            }
        }
        .task(id: urlString) {
            if let hit = WuwaImageCache.shared.cached(urlString) {
                image = hit
                return
            }
            image = nil
            let loaded = await WuwaImageCache.shared.image(for: urlString)
            guard !Task.isCancelled else { return }
            if let loaded {
                withAnimation(.easeOut(duration: 0.18)) {
                    image = loaded
                }
            }
        }
    }
}
