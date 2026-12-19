import Foundation

extension Notification.Name {
    /// Broadcast whenever the user invokes global "Clear Local Cache" from Settings.
    static let relayClearAllCaches = Notification.Name("com.makima.relay.clearAllCaches")
}

/// Decoupled registry allowing vertical feature modules (Park / Telegram / Wuwa / Zzz) to participate
/// in Settings storage accounting and global cache clearing without forcing core stores to import them.
@MainActor
final class SharedCacheCoordinator {
    static let shared = SharedCacheCoordinator()

    private struct Registration {
        let usageBytes: (@Sendable () async -> Int64)?
        let clear: @Sendable () async -> Void
    }

    private var registrations: [String: Registration] = [:]
    private var inFlightClearTask: Task<Void, Never>? = nil

    private init() {}

    /// Registers (or replaces) a module cache participant identified by a stable `id`.
    func register(
        id: String,
        usageBytes: (@Sendable () async -> Int64)? = nil,
        clear: @escaping @Sendable () async -> Void
    ) {
        registrations[id] = Registration(usageBytes: usageBytes, clear: clear)
    }

    func unregister(id: String) {
        registrations.removeValue(forKey: id)
    }

    /// Computes aggregate bytes across all registered external module caches.
    func totalExternalCacheBytes() async -> Int64 {
        let providers = registrations.values.compactMap(\.usageBytes)
        guard !providers.isEmpty else { return 0 }
        return await withTaskGroup(of: Int64.self) { group in
            for provider in providers {
                group.addTask { await provider() }
            }
            var sum: Int64 = 0
            for await bytes in group {
                sum += max(0, bytes)
            }
            return sum
        }
    }

    /// Clears all registered external module caches and `URLCache.shared`, serializing concurrent
    /// invocations so overlapping clears never race on disk directories, then posts `.relayClearAllCaches`.
    func clearAllRegisteredCaches() async {
        if let running = inFlightClearTask {
            await running.value
            return
        }
        let actions = Array(registrations.values.map(\.clear))
        let task = Task {
            await withTaskGroup(of: Void.self) { group in
                for action in actions {
                    group.addTask { await action() }
                }
            }
            URLCache.shared.removeAllCachedResponses()
        }
        inFlightClearTask = task
        await task.value
        if inFlightClearTask == task {
            inFlightClearTask = nil
        }
        NotificationCenter.default.post(name: .relayClearAllCaches, object: nil)
    }

    /// Utility to measure disk bytes of a named subdirectory under `Caches` off-actor.
    nonisolated static func cachesSubdirectoryBytes(named folderName: String) async -> Int64 {
        await Task.detached(priority: .utility) {
            Self.computeCachesSubdirectoryBytesSync(named: folderName)
        }.value
    }

    /// Utility to measure disk bytes of an arbitrary directory off-actor (including hidden dotfiles when requested).
    nonisolated static func directoryBytes(at dir: URL, includeHidden: Bool = false) async -> Int64 {
        await Task.detached(priority: .utility) {
            Self.computeDirectoryBytesSync(at: dir, includeHidden: includeHidden)
        }.value
    }

    private nonisolated static func computeCachesSubdirectoryBytesSync(named folderName: String) -> Int64 {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return 0
        }
        let dir = caches.appendingPathComponent(folderName, isDirectory: true)
        return computeDirectoryBytesSync(at: dir, includeHidden: false)
    }

    private nonisolated static func computeDirectoryBytesSync(at dir: URL, includeHidden: Bool = false) -> Int64 {
        let fm = FileManager.default
        let options: FileManager.DirectoryEnumerationOptions = includeHidden ? [] : [.skipsHiddenFiles]
        guard let enumerator = fm.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: options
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
}
