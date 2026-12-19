import Foundation

/// Downloads and materializes non-image attachments to local temporary files for `QuickLook` preview.
/// Performs all filesystem checks/writes off `@MainActor`, scopes previews per server, and enforces a 100 MB LRU cap.
@MainActor
final class AttachmentFileCache {
    static let shared = AttachmentFileCache()

    private nonisolated static let previewByteLimit: Int64 = 100 * 1024 * 1024
    private nonisolated static let previewMaxAgeSeconds: TimeInterval = 7 * 24 * 3600

    private var inflight: [String: Task<URL, Error>] = [:]
    private var generation: UInt64 = 0

    private init() {}

    func localPreviewURL(for attachment: Attachment, api: RelayAPI) async throws -> URL {
        let scope = api.cacheScopeKey
        let flightKey = "\(scope)|\(attachment.id)"
        if let running = inflight[flightKey] {
            return try await running.value
        }

        let capturedGen = generation
        let diskServerKey = RelayDiskCache.serverKey(for: api.baseURL.absoluteString)
        let safeId = Self.safeComponent(attachment.id)
        let safeFilename = Self.sanitizedFilename(attachment.filename, mimeType: attachment.mimeType)
        let previewRoot = Self.previewRootDirectory()
        let itemDir = previewRoot
            .appendingPathComponent(scope, isDirectory: true)
            .appendingPathComponent(safeId, isDirectory: true)
        let targetURL = itemDir.appendingPathComponent(safeFilename)

        let task = Task.detached(priority: .userInitiated) { () async throws -> URL in
            try Task.checkCancellation()
            let fm = FileManager.default
            if fm.fileExists(atPath: targetURL.path) {
                try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: targetURL.path)
                return targetURL
            }

            let diskGen = await RelayDiskCache.shared.currentGeneration()
            let diskKey = "att:\(scope):\(attachment.id)"
            let data: Data
            if let disk = await RelayDiskCache.shared.loadAsset(key: diskKey, serverKey: diskServerKey) {
                data = disk.data
            } else {
                try Task.checkCancellation()
                data = try await api.uploadData(id: attachment.id)
                try Task.checkCancellation()
                await RelayDiskCache.shared.saveAsset(
                    key: diskKey,
                    data: data,
                    mimeType: attachment.mimeType,
                    serverKey: diskServerKey,
                    expectedGeneration: diskGen
                )
            }

            try Task.checkCancellation()
            try fm.createDirectory(at: itemDir, withIntermediateDirectories: true)
            try data.write(to: targetURL, options: [.atomic])
            Self.prunePreviewsIfNeeded(root: previewRoot)
            return targetURL
        }

        inflight[flightKey] = task
        defer {
            if inflight[flightKey] == task {
                inflight[flightKey] = nil
            }
        }
        let resultURL = try await task.value
        if generation != capturedGen {
            // `clear()` raced with this preview download; remove the freshly written file.
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: itemDir)
            }
            throw CancellationError()
        }
        return resultURL
    }

    func diskUsageBytes() async -> Int64 {
        await SharedCacheCoordinator.directoryBytes(at: Self.previewRootDirectory(), includeHidden: true)
    }

    func clear() {
        generation &+= 1
        let tasks = Array(inflight.values)
        inflight.removeAll()
        for task in tasks { task.cancel() }
        let root = Self.previewRootDirectory()
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: root)
        }
    }

    func clearAndWait() async {
        generation &+= 1
        let tasks = Array(inflight.values)
        inflight.removeAll()
        for task in tasks { task.cancel() }
        let root = Self.previewRootDirectory()
        await Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: root)
        }.value
    }

    nonisolated static func previewRootDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("RelayPreviews", isDirectory: true)
    }

    private nonisolated static func prunePreviewsIfNeeded(root: URL) {
        struct Entry {
            let url: URL
            let size: Int64
            let mtime: Date
        }
        let fm = FileManager.default
        // Do NOT skip hidden dotfiles (e.g. `.env`, `.gitignore`) so coding-agent previews stay quota-bounded.
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: []
        ) else {
            return
        }

        let cutoff = Date().addingTimeInterval(-previewMaxAgeSeconds)
        var entries: [Entry] = []
        var total: Int64 = 0

        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  vals.isRegularFile == true else { continue }
            let size = Int64(vals.fileSize ?? 0)
            let mtime = vals.contentModificationDate ?? .distantPast
            if mtime < cutoff {
                try? fm.removeItem(at: fileURL)
                continue
            }
            total += size
            entries.append(Entry(url: fileURL, size: size, mtime: mtime))
        }

        guard total > previewByteLimit else { return }
        let target = Int64(Double(previewByteLimit) * 0.75)
        entries.sort { $0.mtime < $1.mtime }
        for entry in entries {
            guard total > target else { break }
            try? fm.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    private nonisolated static func safeComponent(_ raw: String) -> String {
        let cleaned = raw.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" ? Character($0) : "_" }
        let s = String(cleaned)
        return s.isEmpty ? "file" : s
    }

    private nonisolated static func sanitizedFilename(_ raw: String, mimeType: String) -> String {
        let base = (raw as NSString).lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !base.isEmpty && base != "." && base != ".." {
            return base
        }
        if mimeType == "application/pdf" { return "attachment.pdf" }
        if mimeType.hasPrefix("text/") { return "attachment.txt" }
        return "attachment.bin"
    }
}
