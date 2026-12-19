import CryptoKit
import Foundation
import UIKit

/// Thread-safe memory wrapper around `NSCache<NSString, UIImage>` so views can perform synchronous
/// L1 hits without hopping onto an actor while writes stay coordinated by `SharedImageDiskCache`.
private final class SendableImageMemoryCache: @unchecked Sendable {
    private let cache = NSCache<NSString, UIImage>()

    init(countLimit: Int, costLimit: Int) {
        cache.countLimit = max(1, countLimit)
        cache.totalCostLimit = max(1024 * 1024, costLimit)
    }

    func object(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func setObject(_ image: UIImage, forKey key: String, cost: Int) {
        cache.setObject(image, forKey: key as NSString, cost: max(1, cost))
    }

    func removeAllObjects() {
        cache.removeAllObjects()
    }
}

/// Errors emitted by `SharedImageDiskCache` when a custom fetch or HTTP image load fails.
enum SharedImageCacheError: LocalizedError, Sendable {
    case invalidURL
    case httpStatus(Int)
    case payloadTooLarge(limitBytes: Int)
    case decodeFailed

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "无效的图片地址"
        case .httpStatus(let code):
            return "图片加载失败（HTTP \(code)）"
        case .payloadTooLarge(let limitBytes):
            return "图片体积超过上限（\(limitBytes / (1024 * 1024)) MB）"
        case .decodeFailed:
            return "无法解码图片数据"
        }
    }
}

/// Reusable two-tier (memory `NSCache` + disk LRU) image cache actor shared across Relay modules.
///
/// Guarantees:
/// - Configurable memory count/cost limits and disk byte quota with automatic mtime LRU pruning.
/// - `inFlight` request deduplication per canonical cache key.
/// - Monotonic `generation` token preventing stale in-flight tasks from writing back after `clear()`.
/// - Off-actor background disk I/O, network fetches, and `byPreparingForDisplay()` decoding.
/// - Injectable `URLSession` and per-request custom HTTP headers.
actor SharedImageDiskCache {
    struct LoadedImage: Sendable {
        let image: UIImage
        let diskData: Data?

        init(image: UIImage, diskData: Data? = nil) {
            self.image = image
            self.diskData = diskData
        }
    }

    private struct LoadOutcome: Sendable {
        let image: UIImage
        let tempFileURL: URL?
        let writtenBytes: Int64
    }

    /// Dedicated URLSession with `URLCache` and cookies disabled so authenticated/private images
    /// never leak into `URLCache.shared`.
    static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()

    private let memory: SendableImageMemoryCache
    private let diskDirectory: URL
    private let diskByteLimit: Int64
    private let pruneTargetRatio: Double
    private let pruneWriteBytesThreshold: Int64
    private let maxDownloadBytes: Int
    private let fileExtension: String
    private let session: URLSession

    private var generation: UInt64 = 0
    private var inFlight: [String: (id: UUID, task: Task<UIImage, Error>)] = [:]
    private var bytesWrittenSincePrune: Int64 = 0
    private var writesSincePrune: Int = 0
    private var isPruning = false

    init(
        directoryName: String,
        customDirectory: URL? = nil,
        memoryCountLimit: Int = 200,
        memoryCostLimit: Int = 96 * 1024 * 1024,
        diskByteLimit: Int64 = 150 * 1024 * 1024,
        pruneTargetRatio: Double = 0.80,
        pruneWriteBytesThreshold: Int64 = 4 * 1024 * 1024,
        maxDownloadBytes: Int = 25 * 1024 * 1024,
        fileExtension: String = "img",
        session: URLSession = SharedImageDiskCache.defaultSession
    ) {
        self.memory = SendableImageMemoryCache(countLimit: memoryCountLimit, costLimit: memoryCostLimit)
        if let customDirectory {
            self.diskDirectory = customDirectory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.diskDirectory = caches.appendingPathComponent(directoryName, isDirectory: true)
        }
        self.diskByteLimit = max(1024 * 1024, diskByteLimit)
        self.pruneTargetRatio = min(0.95, max(0.50, pruneTargetRatio))
        self.pruneWriteBytesThreshold = max(512 * 1024, pruneWriteBytesThreshold)
        self.maxDownloadBytes = max(1024 * 1024, maxDownloadBytes)
        self.fileExtension = fileExtension
        self.session = session
    }

    // MARK: - Static helpers

    nonisolated static func sha256Hex(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func imageMemoryCost(_ image: UIImage) -> Int {
        let pixels = image.size.width * image.size.height * image.scale * image.scale
        guard pixels.isFinite, pixels > 0 else { return 1024 }
        return Int(min(pixels * 4, Double(Int.max / 4)))
    }

    nonisolated static func decodeImageForDisplay(_ data: Data) async -> UIImage? {
        guard !data.isEmpty, let img = UIImage(data: data) else { return nil }
        return await img.byPreparingForDisplay() ?? img
    }

    // MARK: - Synchronous L1 lookup

    /// Fast synchronous memory-cache hit suitable for SwiftUI view `.task` pre-checks.
    nonisolated func cachedImage(forKey key: String) -> UIImage? {
        memory.object(forKey: key)
    }

    // MARK: - Manual store

    /// Seeds memory cache (and optionally persists `rawData` to disk) under the current generation.
    func store(_ image: UIImage, rawData: Data? = nil, forKey key: String) async {
        let capturedGen = generation
        memory.setObject(image, forKey: key, cost: Self.imageMemoryCost(image))
        guard let rawData, !rawData.isEmpty else { return }
        let fileURL = diskFileURL(forKey: key)
        let dir = diskDirectory
        let tempURL = dir.appendingPathComponent(".tmp-\(UUID().uuidString).part")
        await Task.detached(priority: .utility) {
            Self.writeDiskFile(rawData, to: tempURL, directory: dir)
        }.value
        guard generation == capturedGen else {
            try? FileManager.default.removeItem(at: tempURL)
            return
        }
        Self.promoteTempFile(tempURL, to: fileURL, directory: dir)
        recordDiskWrite(bytes: Int64(rawData.count))
    }

    // MARK: - Standard URL fetch

    /// Streams an image download with incremental `maxBytes` enforcement to prevent oversized response OOM.
    nonisolated static func downloadBoundedData(
        for request: URLRequest,
        using session: URLSession,
        maxBytes: Int
    ) async throws -> (data: Data, http: HTTPURLResponse) {
        let (asyncBytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw SharedImageCacheError.httpStatus(0)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw SharedImageCacheError.httpStatus(http.statusCode)
        }
        if http.expectedContentLength > Int64(maxBytes) {
            throw SharedImageCacheError.payloadTooLarge(limitBytes: maxBytes)
        }

        var data = Data()
        if http.expectedContentLength > 0 {
            data.reserveCapacity(Int(min(http.expectedContentLength, Int64(min(maxBytes, 2 * 1024 * 1024)))))
        }
        var chunk: [UInt8] = []
        chunk.reserveCapacity(16_384)
        for try await byte in asyncBytes {
            chunk.append(byte)
            if chunk.count >= 16_384 {
                if data.count + chunk.count > maxBytes {
                    throw SharedImageCacheError.payloadTooLarge(limitBytes: maxBytes)
                }
                data.append(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        if !chunk.isEmpty {
            if data.count + chunk.count > maxBytes {
                throw SharedImageCacheError.payloadTooLarge(limitBytes: maxBytes)
            }
            data.append(contentsOf: chunk)
        }
        return (data, http)
    }

    /// Loads an image from L1 memory -> L2 disk -> HTTP `URLRequest` with custom headers and streaming size guard.
    func image(
        for url: URL,
        cacheKey: String? = nil,
        headers: [String: String] = [:],
        timeout: TimeInterval = 20
    ) async -> UIImage? {
        let key = cacheKey ?? url.absoluteString
        let session = self.session
        let maxBytes = self.maxDownloadBytes
        return try? await load(cacheKey: key) {
            var request = URLRequest(url: url)
            request.timeoutInterval = timeout
            request.cachePolicy = .reloadIgnoringLocalCacheData
            for (header, value) in headers {
                request.setValue(value, forHTTPHeaderField: header)
            }
            let (data, _) = try await Self.downloadBoundedData(for: request, using: session, maxBytes: maxBytes)
            guard let decoded = await Self.decodeImageForDisplay(data) else {
                throw SharedImageCacheError.decodeFailed
            }
            return LoadedImage(image: decoded, diskData: data)
        }
    }

    // MARK: - Generic deduplicated load with custom fetcher/decoder

    /// Deduplicates concurrent loads for `cacheKey`, performs disk read & custom fetch off-actor,
    /// writes to a unique temp file, and atomically commits to L1/L2 only if `generation` still matches.
    /// Single-caller cancellation never deletes a valid cached file or breaks other joined callers.
    func load(
        cacheKey: String,
        fetcher: @escaping @Sendable () async throws -> LoadedImage
    ) async throws -> UIImage {
        if let hit = memory.object(forKey: cacheKey) {
            return hit
        }
        if let existing = inFlight[cacheKey] {
            return try await existing.task.value
        }

        let capturedGen = generation
        let fileURL = diskFileURL(forKey: cacheKey)
        let dir = diskDirectory
        let flightId = UUID()

        let workTask = Task<UIImage, Error> {
            defer {
                if self.inFlight[cacheKey]?.id == flightId {
                    self.inFlight.removeValue(forKey: cacheKey)
                }
            }

            let detached = Task.detached(priority: .userInitiated) { () async throws -> LoadOutcome in
                try Task.checkCancellation()
                if let diskData = Self.readDiskFile(at: fileURL),
                   let decoded = await Self.decodeImageForDisplay(diskData) {
                    return LoadOutcome(image: decoded, tempFileURL: nil, writtenBytes: 0)
                }
                try Task.checkCancellation()
                let loaded = try await fetcher()
                try Task.checkCancellation()
                if let raw = loaded.diskData, !raw.isEmpty {
                    let tempURL = dir.appendingPathComponent(".tmp-\(UUID().uuidString).part")
                    Self.writeDiskFile(raw, to: tempURL, directory: dir)
                    return LoadOutcome(image: loaded.image, tempFileURL: tempURL, writtenBytes: Int64(raw.count))
                }
                return LoadOutcome(image: loaded.image, tempFileURL: nil, writtenBytes: 0)
            }

            let outcome = try await withTaskCancellationHandler {
                try await detached.value
            } onCancel: {
                detached.cancel()
            }

            if self.generation == capturedGen {
                self.memory.setObject(outcome.image, forKey: cacheKey, cost: Self.imageMemoryCost(outcome.image))
                if let tempURL = outcome.tempFileURL {
                    Self.promoteTempFile(tempURL, to: fileURL, directory: dir)
                    self.recordDiskWrite(bytes: outcome.writtenBytes)
                }
            } else if let tempURL = outcome.tempFileURL {
                // `clear()` bumped generation while in flight: remove ONLY our own unique temp file.
                try? FileManager.default.removeItem(at: tempURL)
            }
            return outcome.image
        }

        inFlight[cacheKey] = (id: flightId, task: workTask)
        return try await workTask.value
    }

    // MARK: - Maintenance, stats & LRU pruning

    /// Invalidates all in-flight tasks, increments `generation` to prevent late write-backs,
    /// atomically swaps the disk directory so new generation writes never race with old deletion,
    /// and clears both memory and disk caches.
    func clear() async {
        generation &+= 1
        memory.removeAllObjects()
        let entries = Array(inFlight.values)
        inFlight.removeAll()
        for entry in entries { entry.task.cancel() }
        bytesWrittenSincePrune = 0
        writesSincePrune = 0

        let dir = diskDirectory
        let fm = FileManager.default
        let trashURL = dir.deletingLastPathComponent()
            .appendingPathComponent("\(dir.lastPathComponent).trash-\(UUID().uuidString)", isDirectory: true)
        var movedToTrash = false
        if fm.fileExists(atPath: dir.path) {
            if (try? fm.moveItem(at: dir, to: trashURL)) != nil {
                movedToTrash = true
            } else {
                try? fm.removeItem(at: dir)
            }
        }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        if movedToTrash {
            await Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: trashURL)
            }.value
        }
    }

    /// Computes total disk bytes used by this cache directory off-actor.
    func diskUsageBytes() async -> Int64 {
        let dir = diskDirectory
        return await Task.detached(priority: .utility) {
            Self.computeDirectoryBytes(at: dir)
        }.value
    }

    /// Explicitly triggers LRU disk pruning down to `diskByteLimit * pruneTargetRatio`.
    func pruneIfNeeded() async {
        guard !isPruning else { return }
        isPruning = true
        defer { isPruning = false }
        let dir = diskDirectory
        let limit = diskByteLimit
        let ratio = pruneTargetRatio
        await Task.detached(priority: .utility) {
            Self.pruneDirectory(at: dir, limitBytes: limit, targetRatio: ratio)
        }.value
    }

    // MARK: - Internals

    private func diskFileURL(forKey key: String) -> URL {
        let hex = Self.sha256Hex(key)
        if fileExtension.isEmpty {
            return diskDirectory.appendingPathComponent(hex)
        }
        return diskDirectory.appendingPathComponent("\(hex).\(fileExtension)")
    }

    private func recordDiskWrite(bytes: Int64) {
        bytesWrittenSincePrune += bytes
        writesSincePrune += 1
        if bytesWrittenSincePrune >= pruneWriteBytesThreshold || writesSincePrune >= 20 {
            bytesWrittenSincePrune = 0
            writesSincePrune = 0
            Task { await self.pruneIfNeeded() }
        }
    }

    private nonisolated static func readDiskFile(at url: URL) -> Data? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              !data.isEmpty else {
            return nil
        }
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }

    private nonisolated static func writeDiskFile(_ data: Data, to url: URL, directory: URL) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try? data.write(to: url, options: [.atomic])
    }

    private nonisolated static func promoteTempFile(_ tempURL: URL, to destURL: URL, directory: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: tempURL.path) else { return }
        if !fm.fileExists(atPath: directory.path) {
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        if fm.fileExists(atPath: destURL.path) {
            if (try? fm.replaceItemAt(destURL, withItemAt: tempURL)) == nil {
                try? fm.removeItem(at: destURL)
                try? fm.moveItem(at: tempURL, to: destURL)
            }
        } else {
            try? fm.moveItem(at: tempURL, to: destURL)
        }
        if fm.fileExists(atPath: tempURL.path) {
            try? fm.removeItem(at: tempURL)
        }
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

    private nonisolated static func pruneDirectory(at dir: URL, limitBytes: Int64, targetRatio: Double) {
        struct FileEntry {
            let url: URL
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
        var entries: [FileEntry] = []
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  vals.isRegularFile == true else { continue }
            let size = Int64(vals.fileSize ?? 0)
            total += size
            entries.append(FileEntry(url: fileURL, size: size, mtime: vals.contentModificationDate ?? .distantPast))
        }
        guard total > limitBytes else { return }
        let target = Int64(Double(limitBytes) * targetRatio)
        entries.sort { $0.mtime < $1.mtime }
        for entry in entries {
            guard total > target else { break }
            try? fm.removeItem(at: entry.url)
            total -= entry.size
        }
    }
}
