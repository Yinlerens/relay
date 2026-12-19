import os
import UIKit
import XCTest
@testable import Relay

final class SharedFoundationTests: XCTestCase {
    // MARK: - SharedDateFormatters

    func testSharedDateFormattersParsesNanosecondsSpaceAndTimezoneLessDates() {
        let t1 = SharedDateFormatters.parseISO8601Timestamp("2026-03-10T08:15:30.123456789Z")
        let t2 = SharedDateFormatters.parseISO8601Timestamp("2026-03-10 08:15:31Z")
        let t3 = SharedDateFormatters.parseISO8601Timestamp("2026-03-10T16:15:32")
        XCTAssertNotNil(t1)
        XCTAssertNotNil(t2)
        XCTAssertNotNil(t3)
        XCTAssertTrue(SharedDateFormatters.compareISO8601Ascending("2026-03-10T08:15:30.123456789Z", "2026-03-10T08:15:31Z"))
        XCTAssertNil(SharedDateFormatters.parseISO8601Timestamp("current"))
        XCTAssertNil(SharedDateFormatters.parseISO8601Timestamp("   "))
    }

    // MARK: - SharedHistoryFingerprint

    func testFoldAdjacentHistoryPreservesABATransitionsAndEnrichesFields() {
        struct Entry: Equatable {
            var id: Int
            var recordedAt: String
            var fingerprint: String
            var note: String
        }

        let existing = [
            Entry(id: 1, recordedAt: "2026-01-01T00:00:00Z", fingerprint: "fp-A", note: ""),
        ]
        let incoming = [
            Entry(id: 99, recordedAt: "2026-01-01T01:00:00Z", fingerprint: "fp-A", note: "enriched"),
            Entry(id: 98, recordedAt: "2026-01-02T00:00:00Z", fingerprint: "fp-B", note: "build-b"),
            Entry(id: 97, recordedAt: "2026-01-03T00:00:00Z", fingerprint: "fp-A", note: "reverted-a"),
        ]

        let result = SharedHistoryFingerprint.foldAdjacentHistory(
            existing: existing,
            incoming: incoming,
            limit: 50,
            recordedAt: \.recordedAt,
            fingerprint: \.fingerprint,
            mergeDuplicate: { earlier, later in
                if earlier.note.isEmpty && !later.note.isEmpty {
                    earlier.note = later.note
                }
            },
            assignSequentialId: { entry, seq in
                entry.id = seq
            }
        )

        // Newest-first: fp-A (id 3), fp-B (id 2), fp-A (id 1, enriched & kept earlier timestamp)
        XCTAssertEqual(result.newestFirst.map(\.fingerprint), ["fp-A", "fp-B", "fp-A"])
        XCTAssertEqual(result.newestFirst.map(\.id), [3, 2, 1])
        XCTAssertEqual(result.newestFirst.last?.recordedAt, "2026-01-01T00:00:00Z")
        XCTAssertEqual(result.newestFirst.last?.note, "enriched")
        XCTAssertEqual(result.netAdded, 2)
    }

    // MARK: - SharedImageDiskCache

    func testSharedImageDiskCacheStoresLoadsAndClearsGenerationSafely() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SharedImageDiskCacheTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let cache = SharedImageDiskCache(
            directoryName: "unused",
            customDirectory: tmpDir,
            memoryCountLimit: 16,
            memoryCostLimit: 8 * 1024 * 1024,
            diskByteLimit: 1024 * 1024
        )

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16))
        let img = renderer.image { ctx in
            UIColor.systemIndigo.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        let png = try XCTUnwrap(img.pngData())

        await cache.store(img, rawData: png, forKey: "sample-1")
        XCTAssertNotNil(cache.cachedImage(forKey: "sample-1"))
        let usageBefore = await cache.diskUsageBytes()
        XCTAssertGreaterThan(usageBefore, 0)

        await cache.clear()
        XCTAssertNil(cache.cachedImage(forKey: "sample-1"))
        let usageAfter = await cache.diskUsageBytes()
        XCTAssertEqual(usageAfter, 0)
    }

    func testSharedImageDiskCacheSingleCallerCancelPreservesDiskAndL1ForJoinedCaller() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SharedImageDiskCacheCancelTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let cache = SharedImageDiskCache(
            directoryName: "unused",
            customDirectory: tmpDir,
            memoryCountLimit: 16,
            memoryCostLimit: 8 * 1024 * 1024,
            diskByteLimit: 2 * 1024 * 1024
        )

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24))
        let img = renderer.image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        let png = try XCTUnwrap(img.pngData())

        let firstCaller = Task {
            try await cache.load(cacheKey: "shared-key") {
                try await Task.sleep(for: .milliseconds(80))
                return SharedImageDiskCache.LoadedImage(image: img, diskData: png)
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        let secondCaller = Task {
            try await cache.load(cacheKey: "shared-key") {
                XCTFail("Second caller must join single-flight task")
                return SharedImageDiskCache.LoadedImage(image: img, diskData: png)
            }
        }
        // Cancel first caller while single-flight download is still running
        firstCaller.cancel()

        let loaded = try await secondCaller.value
        XCTAssertEqual(loaded.size, img.size)
        XCTAssertNotNil(cache.cachedImage(forKey: "shared-key"))
        let diskBytes = await cache.diskUsageBytes()
        XCTAssertGreaterThan(diskBytes, 0)
    }

    @MainActor
    func testSharedCacheCoordinatorAggregatesAndClearsRegisteredCaches() async {
        let id = "test.coord.\(UUID().uuidString)"
        let clearedFlag = OSAllocatedUnfairLock(initialState: false)
        SharedCacheCoordinator.shared.register(
            id: id,
            usageBytes: { 4096 },
            clear: { clearedFlag.withLock { $0 = true } }
        )
        defer { SharedCacheCoordinator.shared.unregister(id: id) }

        let total = await SharedCacheCoordinator.shared.totalExternalCacheBytes()
        XCTAssertGreaterThanOrEqual(total, 4096)

        await SharedCacheCoordinator.shared.clearAllRegisteredCaches()
        XCTAssertTrue(clearedFlag.withLock { $0 })
    }

    // MARK: - RelayDiskCache multi-server & dual-node isolation

    func testRelayDiskCacheIsolatesPrimaryLocalAndMultipleServers() async {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RelayDiskCacheTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let cache = RelayDiskCache(rootDirectory: tmpRoot)
        let keyA = RelayDiskCache.serverKey(for: "https://server-a.example.com")
        let keyB = RelayDiskCache.serverKey(for: "https://server-b.example.com")

        let primarySnap = CachedAgentSession(
            session: SessionSummary(id: "same-id", agentId: "agy", title: "Primary Title"),
            messages: [Message(id: "m1", sessionId: "same-id", role: .user, content: "from primary")],
            updatedAt: 100
        )
        let localSnap = CachedAgentSession(
            session: SessionSummary(id: "same-id", agentId: "local", title: "Local Title"),
            messages: [Message(id: "m2", sessionId: "same-id", role: .user, content: "from local")],
            updatedAt: 200
        )
        let serverBSnap = CachedAgentSession(
            session: SessionSummary(id: "same-id", agentId: "agy", title: "Server B Title"),
            messages: [Message(id: "m3", sessionId: "same-id", role: .user, content: "from server B")],
            updatedAt: 300
        )

        await cache.saveAgentSession(primarySnap, scope: .primary, serverKey: keyA)
        await cache.saveAgentSession(localSnap, scope: .local, serverKey: keyA)
        await cache.saveAgentSession(serverBSnap, scope: .primary, serverKey: keyB)

        let loadedPrimary = await cache.loadAgentSession(id: "same-id", scope: .primary, serverKey: keyA)
        let loadedLocal = await cache.loadAgentSession(id: "same-id", scope: .local, serverKey: keyA)
        let loadedServerB = await cache.loadAgentSession(id: "same-id", scope: .primary, serverKey: keyB)

        XCTAssertEqual(loadedPrimary?.session.title, "Primary Title")
        XCTAssertEqual(loadedLocal?.session.title, "Local Title")
        XCTAssertEqual(loadedServerB?.session.title, "Server B Title")

        // Stats aggregate across all server directories and clearAll wipes all servers cleanly
        let stats = await cache.computeStats()
        XCTAssertEqual(stats.fileCount, 3)
        XCTAssertGreaterThan(stats.agentBytes, 0)

        await cache.clearAll()
        let emptyStats = await cache.computeStats()
        XCTAssertEqual(emptyStats.totalBytes, 0)
    }
}
