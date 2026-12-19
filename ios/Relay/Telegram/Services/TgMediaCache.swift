import Foundation
import os
import SwiftUI
import UIKit

/// Real-time progress snapshot emitted during background Telegram media downloads.
struct TgMediaDownloadProgress: Equatable, Sendable {
    let fraction: Double
    let bytesWritten: Int64
    let totalBytes: Int64
    let bytesPerSecond: Double
}

/// Managed disk cache & background downloader for Telegram videos/documents.
/// Enforces a bounded LRU disk quota and cancels all active downloads on `clear()` / logout.
actor TgMediaFileCache {
    static let shared = TgMediaFileCache()

    /// Thread-safe `URLSessionTaskDelegate` forwarding download progress & real-time speed off the MainActor.
    private final class DownloadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private struct ProgressState: Sendable {
            var onProgress: (@Sendable (Double) -> Void)?
            var onProgressUpdate: (@Sendable (TgMediaDownloadProgress) -> Void)?
            var estimator = RelayThroughputEstimator(
                smoothingAlpha: 0.35,
                minSampleInterval: 0.10,
                stallTimeout: 2.0
            )
            var lastEmitTimestamp: TimeInterval = 0
            var lastEmittedFraction: Double = -1
        }

        private let expectedBytesHint: Double
        private let stateLock: OSAllocatedUnfairLock<ProgressState>
        private let observationLock = OSAllocatedUnfairLock<NSKeyValueObservation?>(initialState: nil)

        init(
            expectedBytesHint: Double,
            onProgress: (@Sendable (Double) -> Void)?,
            onProgressUpdate: (@Sendable (TgMediaDownloadProgress) -> Void)?
        ) {
            self.expectedBytesHint = expectedBytesHint.isFinite ? max(0, expectedBytesHint) : 0
            self.stateLock = OSAllocatedUnfairLock(
                initialState: ProgressState(
                    onProgress: onProgress,
                    onProgressUpdate: onProgressUpdate
                )
            )
            super.init()
        }

        deinit {
            invalidate()
        }

        func invalidate() {
            stateLock.withLock { st in
                st.onProgress = nil
                st.onProgressUpdate = nil
                st.estimator.reset()
            }
            observationLock.withLockUnchecked { obs in
                obs?.invalidate()
                obs = nil
            }
        }

        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            let hint = expectedBytesHint
            let stateLock = self.stateLock
            let startNow = ProcessInfo.processInfo.systemUptime
            stateLock.withLock { st in
                st.estimator.reset()
                st.estimator.record(totalBytes: 0, at: startNow)
                st.lastEmitTimestamp = 0
                st.lastEmittedFraction = -1
            }

            let obs = task.progress.observe(\.completedUnitCount, options: [.new]) { progress, _ in
                let completedInt = max(Int64(0), progress.completedUnitCount)
                let reportedTotal = progress.totalUnitCount
                let totalInt = reportedTotal > 0 ? reportedTotal : Int64(hint.rounded())
                let denominator = reportedTotal > 0 ? Double(reportedTotal) : hint
                let hasKnownTotal = denominator > 0
                let fraction = hasKnownTotal
                    ? min(0.99, max(0.01, Double(completedInt) / denominator))
                    : 0.01
                let now = ProcessInfo.processInfo.systemUptime

                let dispatch: (
                    onProgress: (@Sendable (Double) -> Void)?,
                    onProgressUpdate: (@Sendable (TgMediaDownloadProgress) -> Void)?,
                    snapshot: TgMediaDownloadProgress
                )? = stateLock.withLock { st in
                    guard st.onProgress != nil || st.onProgressUpdate != nil else {
                        return nil
                    }
                    let bps = st.estimator.record(totalBytes: completedInt, at: now)
                    let elapsedSinceEmit = now - st.lastEmitTimestamp
                    let fractionDelta = abs(fraction - st.lastEmittedFraction)
                    guard st.lastEmitTimestamp == 0 || elapsedSinceEmit >= 0.12 || fractionDelta >= 0.01 else {
                        return nil
                    }
                    st.lastEmitTimestamp = now
                    st.lastEmittedFraction = fraction
                    let snapshot = TgMediaDownloadProgress(
                        fraction: fraction,
                        bytesWritten: completedInt,
                        totalBytes: max(0, totalInt),
                        bytesPerSecond: bps
                    )
                    return (
                        hasKnownTotal ? st.onProgress : nil,
                        st.onProgressUpdate,
                        snapshot
                    )
                }

                guard let dispatch else { return }
                dispatch.onProgress?(dispatch.snapshot.fraction)
                dispatch.onProgressUpdate?(dispatch.snapshot)
            }
            observationLock.withLockUnchecked { current in
                current?.invalidate()
                current = obs
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            invalidate()
        }
    }

    private let diskDirectory: URL
    private let diskByteLimit: Int64
    private let pruneTargetRatio: Double

    private var generation: UInt64 = 0
    private var activeDownloads: [UUID: Task<URL, Error>] = [:]
    private var leasedURLs: Set<URL> = []
    private var activePruneTask: Task<Void, Never>? = nil

    init(
        directoryName: String = "TgMediaFiles",
        customDirectory: URL? = nil,
        diskByteLimit: Int64 = 512 * 1024 * 1024,
        pruneTargetRatio: Double = 0.80
    ) {
        if let customDirectory {
            self.diskDirectory = customDirectory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.diskDirectory = caches.appendingPathComponent(directoryName, isDirectory: true)
        }
        self.diskByteLimit = max(1024, diskByteLimit)
        self.pruneTargetRatio = min(0.95, max(0.50, pruneTargetRatio))
    }

    /// Downloads a media stream to a managed file off the MainActor using `URLSession.download(for:delegate:)`.
    /// Callers should remove the returned file once imported (e.g. into Photos); any leftovers remain quota-bounded.
    func downloadTemporaryMedia(
        request: URLRequest,
        session: URLSession = .shared,
        expectedBytes: Double = 0,
        fileExtension: String = "mp4",
        onProgress: (@Sendable (Double) -> Void)? = nil,
        onProgressUpdate: (@Sendable (TgMediaDownloadProgress) -> Void)? = nil
    ) async throws -> URL {
        let capturedGen = generation
        let downloadId = UUID()
        let dir = diskDirectory
        let safeExt = Self.sanitizeExtension(fileExtension)
        let destURL = dir.appendingPathComponent("dl_\(downloadId.uuidString).\(safeExt)")
        let canonicalDest = Self.canonicalURL(destURL)
        leasedURLs.insert(canonicalDest)

        let task = Task.detached(priority: .userInitiated) { () async throws -> URL in
            try Task.checkCancellation()
            let delegate = DownloadProgressDelegate(
                expectedBytesHint: expectedBytes,
                onProgress: onProgress,
                onProgressUpdate: onProgressUpdate
            )
            defer { delegate.invalidate() }

            let (tempURL, response) = try await session.download(for: request, delegate: delegate)
            var moved = false
            defer {
                if !moved {
                    try? FileManager.default.removeItem(at: tempURL)
                }
            }

            guard let http = response as? HTTPURLResponse else {
                throw RelayAPIError.transport("无效的媒体下载响应")
            }
            if http.statusCode == 401 {
                throw RelayAPIError.unauthorized
            }
            guard (200..<300).contains(http.statusCode) else {
                throw RelayAPIError.server(
                    status: http.statusCode,
                    message: HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
                )
            }
            try Task.checkCancellation()

            let fm = FileManager.default
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            if fm.fileExists(atPath: destURL.path) {
                try? fm.removeItem(at: destURL)
            }
            try fm.moveItem(at: tempURL, to: destURL)
            moved = true
            return destURL
        }

        activeDownloads[downloadId] = task
        defer { activeDownloads.removeValue(forKey: downloadId) }

        do {
            let finalURL = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }

            guard generation == capturedGen, !Task.isCancelled else {
                leasedURLs.remove(canonicalDest)
                await Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: finalURL)
                }.value
                throw CancellationError()
            }

            leasedURLs.insert(Self.canonicalURL(finalURL))
            Task { await self.pruneIfNeeded() }
            return finalURL
        } catch {
            leasedURLs.remove(canonicalDest)
            throw error
        }
    }

    /// Stores a file payload under the managed disk directory, enforcing generation checks and LRU quota pruning.
    func storeFile(
        data: Data,
        forKey key: String,
        fileExtension: String = "bin"
    ) async throws -> URL {
        let capturedGen = generation
        let dir = diskDirectory
        let safeExt = Self.sanitizeExtension(fileExtension)
        let hashed = SharedImageDiskCache.sha256Hex(key)
        let destURL = dir.appendingPathComponent("\(hashed).\(safeExt)")

        try await Task.detached(priority: .utility) {
            let fm = FileManager.default
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            try data.write(to: destURL, options: [.atomic])
        }.value

        guard generation == capturedGen else {
            await Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: destURL)
            }.value
            throw CancellationError()
        }

        await pruneIfNeeded(exemptURLs: [Self.canonicalURL(destURL)])
        return destURL
    }

    func releaseLease(for url: URL) {
        leasedURLs.remove(Self.canonicalURL(url))
        leasedURLs.remove(url)
    }

    func isLeased(_ url: URL) -> Bool {
        leasedURLs.contains(Self.canonicalURL(url)) || leasedURLs.contains(url)
    }

    func activeDownloadCount() -> Int {
        activeDownloads.count
    }

    func diskUsageBytes() async -> Int64 {
        let dir = diskDirectory
        return await Task.detached(priority: .utility) {
            Self.computeDirectoryBytes(at: dir)
        }.value
    }

    func pruneIfNeeded(exemptURLs extraExempt: Set<URL> = []) async {
        if let existing = activePruneTask {
            await existing.value
        }
        let dir = diskDirectory
        let limit = diskByteLimit
        let ratio = pruneTargetRatio
        let protected = leasedURLs.union(extraExempt.map(Self.canonicalURL))
        let task = Task.detached(priority: .utility) {
            Self.pruneDirectory(
                at: dir,
                limitBytes: limit,
                targetRatio: ratio,
                exemptURLs: protected
            )
        }
        activePruneTask = task
        await task.value
        if activePruneTask == task {
            activePruneTask = nil
        }
    }

    /// Cancels all active downloads, bumps `generation` to prevent late write-backs, and wipes disk storage.
    func clear() async {
        generation &+= 1
        leasedURLs.removeAll()
        let tasks = Array(activeDownloads.values)
        activeDownloads.removeAll()
        for task in tasks {
            task.cancel()
        }
        let dir = diskDirectory
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            try? fm.removeItem(at: dir)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }.value
    }

    private nonisolated static func canonicalURL(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    private nonisolated static func sanitizeExtension(_ ext: String) -> String {
        let cleaned = ext.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        return cleaned.isEmpty ? "bin" : String(cleaned.prefix(12)).lowercased()
    }

    private nonisolated static func computeDirectoryBytes(at dir: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true else { continue }
            total += Int64(vals.fileSize ?? 0)
        }
        return total
    }

    private nonisolated static func pruneDirectory(
        at dir: URL,
        limitBytes: Int64,
        targetRatio: Double,
        exemptURLs: Set<URL> = []
    ) {
        struct Entry {
            let url: URL
            let canonicalURL: URL
            let size: Int64
            let mtime: Date
        }
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        var entries: [Entry] = []
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  vals.isRegularFile == true else { continue }
            let size = Int64(vals.fileSize ?? 0)
            total += size
            entries.append(Entry(
                url: fileURL,
                canonicalURL: Self.canonicalURL(fileURL),
                size: size,
                mtime: vals.contentModificationDate ?? .distantPast
            ))
        }
        guard total > limitBytes else { return }
        let target = Int64(Double(limitBytes) * targetRatio)
        entries.sort { $0.mtime < $1.mtime }
        for entry in entries {
            guard total > target else { break }
            if exemptURLs.contains(entry.canonicalURL) {
                continue
            }
            try? fm.removeItem(at: entry.url)
            total -= entry.size
        }
    }
}

/// Memory + LRU disk cache for authenticated Telegram avatars, thumbnails, photos, and WebP stickers.
/// Built on `SharedImageDiskCache` (off-actor I/O & display decoding, `inFlight` deduplication,
/// `generation` guard preventing post-logout write-back, and Bearer-header-only authentication).
actor TgImageCache {
    static let shared = TgImageCache()
    static let defaultMaxImageBytes: Int = 25 * 1024 * 1024

    private let diskCache: SharedImageDiskCache
    private let fileCache: TgMediaFileCache
    private let maxImageBytes: Int

    init(
        diskCache: SharedImageDiskCache = SharedImageDiskCache(
            directoryName: "TgMediaThumbs",
            memoryCountLimit: 320,
            memoryCostLimit: 96 * 1024 * 1024,
            diskByteLimit: 150 * 1024 * 1024,
            maxDownloadBytes: TgImageCache.defaultMaxImageBytes,
            fileExtension: "img"
        ),
        fileCache: TgMediaFileCache = .shared,
        maxImageBytes: Int = TgImageCache.defaultMaxImageBytes
    ) {
        self.diskCache = diskCache
        self.fileCache = fileCache
        self.maxImageBytes = max(1024 * 1024, maxImageBytes)
    }

    /// Idempotently registers Telegram image & local media caches with `SharedCacheCoordinator.shared`.
    @MainActor
    static func registerWithSharedCoordinator() {
        SharedCacheCoordinator.shared.register(
            id: "tg.images",
            usageBytes: { await TgImageCache.shared.totalDiskUsageBytes() },
            clear: { await TgImageCache.shared.clear() }
        )
    }

    nonisolated static func cacheKey(for api: RelayAPI, relativePath: String) -> String {
        "\(api.cacheScopeKey)|\(relativePath)"
    }

    /// Fast synchronous L1 memory-cache lookup for SwiftUI views.
    nonisolated func cachedImage(relativePath: String, api: RelayAPI?) -> UIImage? {
        guard let api, !relativePath.isEmpty else { return nil }
        return diskCache.cachedImage(forKey: Self.cacheKey(for: api, relativePath: relativePath))
    }

    func image(relativePath: String, api: RelayAPI?) async -> UIImage? {
        guard let api, !relativePath.isEmpty else { return nil }
        let key = Self.cacheKey(for: api, relativePath: relativePath)
        let maxBytes = self.maxImageBytes

        return try? await diskCache.load(cacheKey: key) {
            guard let fullURL = Self.resolveURL(baseURL: api.baseURL, relativePath: relativePath) else {
                throw SharedImageCacheError.invalidURL
            }
            var req = URLRequest(url: fullURL)
            req.timeoutInterval = 30
            req.cachePolicy = .reloadIgnoringLocalCacheData
            if !api.token.isEmpty {
                req.setValue("Bearer \(api.token)", forHTTPHeaderField: "Authorization")
            }
            let (bytes, resp) = try await api.session.bytes(for: req)
            guard let http = resp as? HTTPURLResponse else {
                throw SharedImageCacheError.httpStatus(0)
            }
            guard (200..<300).contains(http.statusCode) else {
                throw SharedImageCacheError.httpStatus(http.statusCode)
            }
            if http.expectedContentLength > Int64(maxBytes) {
                throw SharedImageCacheError.payloadTooLarge(limitBytes: maxBytes)
            }

            let initialCapacity: Int = http.expectedContentLength > 0
                ? min(Int(http.expectedContentLength), maxBytes)
                : 32 * 1024
            var data = Data()
            data.reserveCapacity(initialCapacity)
            var chunk: [UInt8] = []
            chunk.reserveCapacity(16 * 1024)

            for try await byte in bytes {
                chunk.append(byte)
                if chunk.count >= 16 * 1024 {
                    try Task.checkCancellation()
                    if data.count + chunk.count > maxBytes {
                        throw SharedImageCacheError.payloadTooLarge(limitBytes: maxBytes)
                    }
                    data.append(contentsOf: chunk)
                    chunk.removeAll(keepingCapacity: true)
                }
            }
            if !chunk.isEmpty {
                try Task.checkCancellation()
                if data.count + chunk.count > maxBytes {
                    throw SharedImageCacheError.payloadTooLarge(limitBytes: maxBytes)
                }
                data.append(contentsOf: chunk)
            }

            guard let decoded = await SharedImageDiskCache.decodeImageForDisplay(data) else {
                throw SharedImageCacheError.decodeFailed
            }
            return SharedImageDiskCache.LoadedImage(image: decoded, diskData: data)
        }
    }

    func diskUsageBytes() async -> Int64 {
        await diskCache.diskUsageBytes()
    }

    func totalDiskUsageBytes() async -> Int64 {
        let images = await diskCache.diskUsageBytes()
        let files = await fileCache.diskUsageBytes()
        return images + files
    }

    func pruneIfNeeded() async {
        await diskCache.pruneIfNeeded()
        await fileCache.pruneIfNeeded()
    }

    /// Cancels all in-flight image fetches and local media downloads, bumps cache generations,
    /// and clears both image and local video/file disk caches.
    func clear() async {
        await diskCache.clear()
        await fileCache.clear()
        URLCache.shared.removeAllCachedResponses()
    }

    /// Joins `relativePath` and optional `queryItems` onto `baseURL` via `URLComponents` + `URLQueryItem`.
    /// Encodes `&`, `=`, and `+` (`%2B`) safely and never appends long-lived bearer tokens to query strings.
    nonisolated static func resolveURL(
        baseURL: URL,
        relativePath: String,
        queryItems: [URLQueryItem]? = nil
    ) -> URL? {
        let pathPart: String
        let inlineQuery: String?
        if let qIdx = relativePath.firstIndex(of: "?") {
            pathPart = String(relativePath[..<qIdx])
            inlineQuery = String(relativePath[relativePath.index(after: qIdx)...])
        } else {
            pathPart = relativePath
            inlineQuery = nil
        }

        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }

        let basePath = comps.path.hasSuffix("/")
            ? String(comps.path.dropLast())
            : comps.path
        let normalizedRel = pathPart.hasPrefix("/") ? pathPart : "/\(pathPart)"
        comps.path = basePath + normalizedRel

        var mergedItems: [URLQueryItem] = []
        if let inlineQuery, !inlineQuery.isEmpty {
            var qComps = URLComponents()
            qComps.percentEncodedQuery = inlineQuery
            if let existing = qComps.queryItems {
                mergedItems.append(contentsOf: existing)
            }
        }
        if let queryItems, !queryItems.isEmpty {
            mergedItems.append(contentsOf: queryItems)
        }
        if !mergedItems.isEmpty {
            comps.queryItems = mergedItems
            // RFC 3986 leaves `+` unencoded in query items, whereas Fastify/form-urlencoded treats `+` as space.
            if let encoded = comps.percentEncodedQuery {
                comps.percentEncodedQuery = encoded.replacingOccurrences(of: "+", with: "%2B")
            }
        } else {
            comps.queryItems = nil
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

    private var loadTaskId: String {
        "\(api?.cacheScopeKey ?? "")|\(avatarPath ?? "")"
    }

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
        .task(id: loadTaskId) {
            guard !isSelf, let avatarPath, !avatarPath.isEmpty else {
                image = nil
                return
            }
            if let hit = TgImageCache.shared.cachedImage(relativePath: avatarPath, api: api) {
                image = hit
                return
            }
            let fetched = await TgImageCache.shared.image(relativePath: avatarPath, api: api)
            guard !Task.isCancelled else { return }
            image = fetched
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

    private var loadTaskId: String {
        "\(api?.cacheScopeKey ?? "")|\(relativePath ?? "")"
    }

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
        .task(id: loadTaskId) {
            guard let relativePath, !relativePath.isEmpty else {
                image = nil
                isLoading = false
                return
            }
            if let hit = TgImageCache.shared.cachedImage(relativePath: relativePath, api: api) {
                image = hit
                isLoading = false
                return
            }
            isLoading = true
            let fetched = await TgImageCache.shared.image(relativePath: relativePath, api: api)
            guard !Task.isCancelled else { return }
            image = fetched
            isLoading = false
        }
    }
}
