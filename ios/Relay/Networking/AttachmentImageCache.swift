import SwiftUI
import UIKit

/// Authenticated attachment image cache (`NSCache` + Bearer + generation token + per-server scoping).
/// Not `AsyncImage`, which cannot attach Bearer auth headers.
@MainActor
final class AttachmentImageCache {
    static let shared = AttachmentImageCache()

    private let cache = NSCache<NSString, UIImage>()
    private var inflight: [String: Task<UIImage?, Never>] = [:]
    private var generation: UInt64 = 0

    private init() {
        cache.countLimit = 160
        cache.totalCostLimit = 128 * 1024 * 1024
    }

    private func memoryKey(id: String, scopeKey: String?) -> String {
        if let scopeKey, !scopeKey.isEmpty {
            return "\(scopeKey)|\(id)"
        }
        return id
    }

    func cached(_ id: String, scopeKey: String? = nil) -> UIImage? {
        if let scopeKey, !scopeKey.isEmpty,
           let scopedHit = cache.object(forKey: memoryKey(id: id, scopeKey: scopeKey) as NSString) {
            return scopedHit
        }
        return cache.object(forKey: id as NSString)
    }

    /// Seed with the locally-picked image so freshly sent thumbnails render instantly.
    func store(_ image: UIImage, for id: String, scopeKey: String? = nil) {
        let key = memoryKey(id: id, scopeKey: scopeKey)
        cache.setObject(image, forKey: key as NSString, cost: Self.cost(of: image))
    }

    func clear() {
        generation &+= 1
        cache.removeAllObjects()
        let tasks = Array(inflight.values)
        inflight.removeAll()
        for task in tasks { task.cancel() }
    }

    func image(for id: String, api: RelayAPI) async -> UIImage? {
        let scope = api.cacheScopeKey
        let memKey = memoryKey(id: id, scopeKey: scope)
        if let hit = cached(id, scopeKey: scope) { return hit }
        if let running = inflight[memKey] { return await running.value }

        let capturedGen = generation
        let diskServerKey = RelayDiskCache.serverKey(for: api.baseURL.absoluteString)
        let diskKey = "att:\(scope):\(id)"

        let task = Task.detached(priority: .userInitiated) { () async -> UIImage? in
            if Task.isCancelled { return nil }
            let diskGen = await RelayDiskCache.shared.currentGeneration()
            if let disk = await RelayDiskCache.shared.loadAsset(key: diskKey, serverKey: diskServerKey),
               let img = UIImage(data: disk.data) {
                if Task.isCancelled { return nil }
                return await img.byPreparingForDisplay() ?? img
            }
            if Task.isCancelled { return nil }
            guard let data = try? await api.uploadData(id: id), !Task.isCancelled,
                  let image = UIImage(data: data) else {
                return nil
            }
            if !Task.isCancelled {
                await RelayDiskCache.shared.saveAsset(
                    key: diskKey,
                    data: data,
                    mimeType: nil,
                    serverKey: diskServerKey,
                    expectedGeneration: diskGen
                )
            }
            return await image.byPreparingForDisplay() ?? image
        }
        inflight[memKey] = task
        let result = await task.value
        if inflight[memKey] == task {
            inflight[memKey] = nil
        }
        // Only write back if `clear()` has not invalidated this generation and task was not cancelled.
        if let result, generation == capturedGen, !Task.isCancelled {
            store(result, for: id, scopeKey: scope)
        }
        return result
    }

    private static func cost(of image: UIImage) -> Int {
        SharedImageDiskCache.imageMemoryCost(image)
    }
}

/// Thumbnail / full image view backed by `AttachmentImageCache`.
struct AuthImageView: View {
    @Environment(AppStore.self) private var store
    var attachmentId: String
    var sessionId: String? = nil
    var contentMode: ContentMode = .fill

    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .transition(.opacity)
            } else if failed {
                ZStack {
                    Palette.fieldFill
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.system(size: 18))
                        .foregroundStyle(Palette.textTertiary)
                }
            } else {
                ZStack {
                    Palette.fieldFill
                    ProgressView()
                        .controlSize(.small)
                }
            }
        }
        .task(id: attachmentId) {
            let resolvedAPI = sessionId.flatMap({ store.api(forSession: $0) }) ?? store.api
            if let hit = AttachmentImageCache.shared.cached(attachmentId, scopeKey: resolvedAPI?.cacheScopeKey) {
                image = hit
                return
            }
            guard let api = resolvedAPI else { return }
            let loaded = await AttachmentImageCache.shared.image(for: attachmentId, api: api)
            withAnimation(.easeOut(duration: 0.25)) {
                image = loaded
                failed = loaded == nil
            }
        }
    }
}
