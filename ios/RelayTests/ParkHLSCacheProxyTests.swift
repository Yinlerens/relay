import Foundation
import os
import XCTest
@testable import Relay

final class ParkHLSCacheProxyTests: XCTestCase {
    // MARK: - Helpers

    private struct MockFixture: Sendable {
        let data: Data
        let mime: String
    }

    private struct RecordedUpstreamCall: Sendable {
        let url: URL
        let headers: [String: String]
        let byteRange: ParkHLSPlaylistRewriter.ByteRangeSpec?
        let sourceKey: String
    }

    private final class MockUpstreamRecorder: Sendable {
        private let lock = OSAllocatedUnfairLock<[RecordedUpstreamCall]>(initialState: [])

        func record(_ call: RecordedUpstreamCall) {
            lock.withLock { $0.append(call) }
        }

        func calls() -> [RecordedUpstreamCall] {
            lock.withLock { $0 }
        }

        func callCount(for url: URL) -> Int {
            lock.withLock { calls in
                calls.filter { $0.url == url }.count
            }
        }
    }

    private static func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("relay-park-hls-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func withTestProxy(
        configuration: ParkHLSCacheConfiguration = ParkHLSCacheConfiguration(
            ramByteLimit: 8 * 1024 * 1024,
            diskByteLimit: 32 * 1024 * 1024,
            maxConcurrentPrefetchDownloads: 4,
            immediatePrefetchCount: 4,
            slidingWindowAheadCount: 8,
            retainBehindCount: 1,
            enableBackgroundEagerPrefetch: false,
            maxUpstreamRetries: 0
        ),
        blockedHosts: Set<String> = ["relay.blocked.test"],
        upstreamFetcher: @escaping ParkHLSUpstreamFetcher,
        body: (ParkHLSCacheProxy, URLSession, URL) async throws -> Void
    ) async throws {
        let tempDir = try makeTempDirectory()
        let proxy = ParkHLSCacheProxy(
            configuration: configuration,
            customCacheDirectory: tempDir,
            upstreamFetcher: upstreamFetcher,
            urlValidator: { url, sourceKey in
                try ParkNetworkSecurity.validatePublicURL(
                    url,
                    blockedHosts: blockedHosts,
                    sourceKey: sourceKey
                )
            }
        )
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.urlCache = nil
        sessionConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        sessionConfig.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: sessionConfig)

        do {
            try await body(proxy, session, tempDir)
            session.invalidateAndCancel()
            await proxy.shutdown()
            try? FileManager.default.removeItem(at: tempDir)
        } catch {
            session.invalidateAndCancel()
            await proxy.shutdown()
            try? FileManager.default.removeItem(at: tempDir)
            throw error
        }
    }

    private static func waitForCachedSegmentFile(
        proxy: ParkHLSCacheProxy,
        atSeconds seconds: Double,
        includeEncrypted: Bool = false,
        timeoutSeconds: TimeInterval = 3.0
    ) async -> (url: URL, localOffset: Double)? {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let hit = proxy.cachedSegmentFileURL(atSeconds: seconds, includeEncrypted: includeEncrypted) {
                return hit
            }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return proxy.cachedSegmentFileURL(atSeconds: seconds, includeEncrypted: includeEncrypted)
    }

    // MARK: - 1. Detection, Nonce & URL Resolution

    func testHLSDetectionAndNonceGeneration() throws {
        XCTAssertTrue(ParkHLSPlaylistRewriter.looksLikeHLSURL(try XCTUnwrap(URL(string: "https://cdn.example.com/live/index.m3u8"))))
        XCTAssertTrue(ParkHLSPlaylistRewriter.looksLikeHLSURL(try XCTUnwrap(URL(string: "https://cdn.example.com/playlist.m3u8?token=abc"))))
        XCTAssertTrue(ParkHLSPlaylistRewriter.looksLikeHLSURL(try XCTUnwrap(URL(string: "https://cdn.example.com/video.m3u"))))
        XCTAssertFalse(ParkHLSPlaylistRewriter.looksLikeHLSURL(try XCTUnwrap(URL(string: "https://cdn.example.com/video.mp4"))))
        XCTAssertFalse(ParkHLSPlaylistRewriter.looksLikeHLSURL(try XCTUnwrap(URL(string: "https://cdn.example.com/clip.mkv"))))

        XCTAssertTrue(ParkHLSPlaylistRewriter.isValidM3U8Content("#EXTM3U\n#EXT-X-VERSION:3\n"))
        XCTAssertTrue(ParkHLSPlaylistRewriter.isValidM3U8Content("\u{FEFF}\n  #EXTM3U\r\n"))
        XCTAssertFalse(ParkHLSPlaylistRewriter.isValidM3U8Content("<html><body>not hls</body></html>"))
        XCTAssertFalse(ParkHLSPlaylistRewriter.isValidM3U8Content("   \n  "))

        let nonceA = ParkHLSPlaylistRewriter.generateSessionNonceHex()
        let nonceB = ParkHLSPlaylistRewriter.generateSessionNonceHex()
        XCTAssertEqual(nonceA.count, 32)
        XCTAssertEqual(nonceB.count, 32)
        XCTAssertNotEqual(nonceA, nonceB)
        let hexChars = CharacterSet(charactersIn: "0123456789abcdef")
        XCTAssertTrue(nonceA.unicodeScalars.allSatisfy { hexChars.contains($0) })
    }

    // MARK: - 2. Master Playlist Rewriting

    func testMasterPlaylistRewritingHandlesRelativeRootRelativeAbsoluteRenditionsAndSessionKey() throws {
        let baseURL = try XCTUnwrap(URL(string: "https://cdn.example.com/vod/ep1/master.m3u8"))
        let proxyBase = try XCTUnwrap(URL(string: "http://127.0.0.1:41234/s/0123456789abcdef0123456789abcdef"))

        let master = """
        #EXTM3U
        #EXT-X-VERSION:6
        #EXT-X-SESSION-KEY:METHOD=AES-128,URI="https://keys.example.com/session.key"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Chinese",DEFAULT=YES,URI="audio/zh.m3u8"
        #EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=120000,URI="/vod/ep1/iframes.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=1500000,RESOLUTION=1280x720,AUDIO="aud"
        720p/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=3500000,RESOLUTION=1920x1080,AUDIO="aud"
        /vod/ep1/1080p/index.m3u8?sig=abc
        #EXT-X-STREAM-INF:BANDWIDTH=8000000,RESOLUTION=3840x2160
        https://cdn2.example.net/4k/index.m3u8
        """

        let rewritten = try ParkHLSPlaylistRewriter.rewrite(
            playlistText: master,
            baseURL: baseURL,
            proxyBaseURL: proxyBase
        )

        XCTAssertEqual(rewritten.kind, .master)
        XCTAssertNil(rewritten.timeline)
        XCTAssertEqual(rewritten.variantPlaylists.count, 5)

        let primaryVariants = rewritten.variantPlaylists.filter(\.isPrimaryVideoVariant)
        let secondaryVariants = rewritten.variantPlaylists.filter { !$0.isPrimaryVideoVariant }
        XCTAssertEqual(primaryVariants.count, 3)
        XCTAssertEqual(secondaryVariants.count, 2)

        XCTAssertEqual(primaryVariants.map(\.upstreamURL.absoluteString), [
            "https://cdn.example.com/vod/ep1/720p/index.m3u8",
            "https://cdn.example.com/vod/ep1/1080p/index.m3u8?sig=abc",
            "https://cdn2.example.net/4k/index.m3u8",
        ])
        XCTAssertEqual(Set(secondaryVariants.map(\.upstreamURL.absoluteString)), Set([
            "https://cdn.example.com/vod/ep1/audio/zh.m3u8",
            "https://cdn.example.com/vod/ep1/iframes.m3u8",
        ]))

        XCTAssertEqual(rewritten.auxiliaryResources.count, 1)
        XCTAssertEqual(rewritten.auxiliaryResources.first?.kind, .key)
        XCTAssertEqual(
            rewritten.auxiliaryResources.first?.upstreamURL.absoluteString,
            "https://keys.example.com/session.key"
        )

        XCTAssertTrue(rewritten.rewrittenText.contains("\(proxyBase.absoluteString)/pl/"))
        XCTAssertTrue(rewritten.rewrittenText.contains("\(proxyBase.absoluteString)/key/"))
        XCTAssertFalse(rewritten.rewrittenText.contains("https://keys.example.com/session.key"))
        XCTAssertFalse(rewritten.rewrittenText.contains("https://cdn2.example.net/4k/index.m3u8"))
        XCTAssertFalse(rewritten.rewrittenText.contains("720p/index.m3u8"))
    }

    // MARK: - 3. Media Playlist Rewriting (Map, Key, ByteRange, LL-HLS Rejection)

    func testMediaPlaylistRewritingHandlesMapKeyByteRangesAndEncryptionState() throws {
        let baseURL = try XCTUnwrap(URL(string: "https://media.example.com/streams/ep2/index.m3u8"))
        let proxyBase = try XCTUnwrap(URL(string: "http://127.0.0.1:45555/s/abcdef0123456789abcdef0123456789"))

        let media = """
        #EXTM3U
        #EXT-X-VERSION:7
        #EXT-X-TARGETDURATION:6
        #EXT-X-MEDIA-SEQUENCE:42
        #EXT-X-PLAYLIST-TYPE:VOD
        #EXT-X-MAP:URI="init.mp4",BYTERANGE="720@0"
        #EXTINF:4.0,
        #EXT-X-BYTERANGE:1000@720
        media.m4s
        #EXTINF:5.5,
        #EXT-X-BYTERANGE:2000
        media.m4s
        #EXTINF:3.25,
        ../shared/seg_2.ts?v=9
        #EXT-X-KEY:METHOD=AES-128,URI="/keys/k1.key",IV=0x00000000000000000000000000000001
        #EXTINF:6.0,
        enc_3.ts
        #EXT-X-KEY:METHOD=NONE
        #EXTINF:2.25,
        plain_4.ts
        #EXT-X-ENDLIST
        """

        let rewritten = try ParkHLSPlaylistRewriter.rewrite(
            playlistText: media,
            baseURL: baseURL,
            proxyBaseURL: proxyBase,
            playlistId: "p0"
        )

        XCTAssertEqual(rewritten.kind, .media)
        let timeline = try XCTUnwrap(rewritten.timeline)
        XCTAssertTrue(timeline.isVOD)
        XCTAssertEqual(timeline.targetDuration, 6.0, accuracy: 0.001)
        XCTAssertEqual(timeline.mediaSequence, 42)
        XCTAssertEqual(timeline.segments.count, 5)
        XCTAssertEqual(timeline.totalDuration, 21.0, accuracy: 0.001)

        // Segment 0 & 1: explicit + implicit contiguous byte ranges on the same URI produce distinct cache keys.
        let seg0 = try XCTUnwrap(timeline.segment(at: 0))
        let seg1 = try XCTUnwrap(timeline.segment(at: 1))
        XCTAssertEqual(seg0.byteRange, ParkHLSPlaylistRewriter.ByteRangeSpec(length: 1000, offset: 720))
        XCTAssertEqual(seg0.byteRange?.httpRangeHeaderValue, "bytes=720-1719")
        XCTAssertEqual(seg1.byteRange, ParkHLSPlaylistRewriter.ByteRangeSpec(length: 2000, offset: 1720))
        XCTAssertEqual(seg1.byteRange?.httpRangeHeaderValue, "bytes=1720-3719")
        XCTAssertNotEqual(seg0.cacheKey, seg1.cacheKey)
        XCTAssertEqual(seg0.initMapURL?.absoluteString, "https://media.example.com/streams/ep2/init.mp4")
        XCTAssertEqual(seg0.initMapByteRange, ParkHLSPlaylistRewriter.ByteRangeSpec(length: 720, offset: 0))
        XCTAssertNotNil(seg0.initMapCacheKey)
        XCTAssertFalse(seg0.isEncrypted)

        // Segment 2: relative parent URI resolved properly.
        let seg2 = try XCTUnwrap(timeline.segment(at: 2))
        XCTAssertEqual(seg2.upstreamURL.absoluteString, "https://media.example.com/streams/shared/seg_2.ts?v=9")
        XCTAssertNil(seg2.byteRange)
        XCTAssertEqual(seg2.fileExtension, "ts")
        XCTAssertFalse(seg2.isEncrypted)

        // Segment 3 encrypted, segment 4 unencrypted after METHOD=NONE.
        let seg3 = try XCTUnwrap(timeline.segment(at: 3))
        let seg4 = try XCTUnwrap(timeline.segment(at: 4))
        XCTAssertTrue(seg3.isEncrypted)
        XCTAssertFalse(seg4.isEncrypted)

        // Auxiliary resources contain both initMap (with byteRange) and AES key.
        let mapAux = rewritten.auxiliaryResources.first { $0.kind == .initMap }
        let keyAux = rewritten.auxiliaryResources.first { $0.kind == .key }
        XCTAssertEqual(mapAux?.upstreamURL.absoluteString, "https://media.example.com/streams/ep2/init.mp4")
        XCTAssertEqual(mapAux?.byteRange, ParkHLSPlaylistRewriter.ByteRangeSpec(length: 720, offset: 0))
        XCTAssertEqual(keyAux?.upstreamURL.absoluteString, "https://media.example.com/keys/k1.key")

        // Rewritten text strips `#EXT-X-BYTERANGE:` and `BYTERANGE=` on `#EXT-X-MAP`, and routes through proxy.
        XCTAssertFalse(rewritten.rewrittenText.contains("#EXT-X-BYTERANGE:"))
        XCTAssertFalse(rewritten.rewrittenText.contains("BYTERANGE="))
        XCTAssertTrue(rewritten.rewrittenText.contains("\(proxyBase.absoluteString)/map/"))
        XCTAssertTrue(rewritten.rewrittenText.contains("\(proxyBase.absoluteString)/key/"))
        XCTAssertTrue(rewritten.rewrittenText.contains("\(proxyBase.absoluteString)/seg/p0/0.m4s"))
        XCTAssertTrue(rewritten.rewrittenText.contains("\(proxyBase.absoluteString)/seg/p0/1.m4s"))
        XCTAssertTrue(rewritten.rewrittenText.contains("\(proxyBase.absoluteString)/seg/p0/2.ts"))
        XCTAssertTrue(rewritten.rewrittenText.contains("\(proxyBase.absoluteString)/seg/p0/3.ts"))
        XCTAssertTrue(rewritten.rewrittenText.contains("\(proxyBase.absoluteString)/seg/p0/4.ts"))
    }

    func testMediaPlaylistPreservesDataAndSkdKeyURIsAndRejectsInvalidOrLLHLSPlaylists() throws {
        let baseURL = try XCTUnwrap(URL(string: "https://media.example.com/index.m3u8"))
        let proxyBase = try XCTUnwrap(URL(string: "http://127.0.0.1:45555/s/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"))

        let dataKeyPlaylist = """
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-KEY:METHOD=AES-128,URI="data:text/plain;base64,AAAAAAAAAAAAAAAAAAAAAA=="
        #EXTINF:4.0,
        seg0.ts
        #EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://fairplay-key-1"
        #EXTINF:4.0,
        seg1.ts
        #EXT-X-ENDLIST
        """
        let rewritten = try ParkHLSPlaylistRewriter.rewrite(
            playlistText: dataKeyPlaylist,
            baseURL: baseURL,
            proxyBaseURL: proxyBase
        )
        XCTAssertTrue(rewritten.rewrittenText.contains("data:text/plain;base64,AAAAAAAAAAAAAAAAAAAAAA=="))
        XCTAssertTrue(rewritten.rewrittenText.contains("skd://fairplay-key-1"))
        XCTAssertTrue(rewritten.auxiliaryResources.isEmpty)
        XCTAssertEqual(rewritten.timeline?.segments.map(\.isEncrypted), [true, true])

        let llhls = """
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-PART:DURATION=0.5,URI="part0.m4s"
        #EXTINF:4.0,
        seg0.m4s
        """
        XCTAssertThrowsError(
            try ParkHLSPlaylistRewriter.rewrite(playlistText: llhls, baseURL: baseURL, proxyBaseURL: proxyBase)
        ) { error in
            XCTAssertEqual(error as? ParkHLSPlaylistRewriter.RewriteError, .unsupportedLowLatencyPlaylist)
        }

        XCTAssertThrowsError(
            try ParkHLSPlaylistRewriter.rewrite(playlistText: "NOT_AN_M3U8", baseURL: baseURL, proxyBaseURL: proxyBase)
        ) { error in
            XCTAssertEqual(error as? ParkHLSPlaylistRewriter.RewriteError, .invalidPlaylistHeader)
        }
    }

    // MARK: - 4. Segment Timeline Binary Search

    func testSegmentTimelineLookupAndBoundaryClamping() throws {
        let baseURL = try XCTUnwrap(URL(string: "https://cdn.example.com/vod/index.m3u8"))
        let proxyBase = try XCTUnwrap(URL(string: "http://127.0.0.1:41000/s/11111111111111111111111111111111"))
        let media = """
        #EXTM3U
        #EXT-X-TARGETDURATION:7
        #EXTINF:4.0,
        s0.ts
        #EXTINF:6.5,
        s1.ts
        #EXTINF:3.5,
        s2.ts
        #EXTINF:5.0,
        s3.ts
        #EXT-X-ENDLIST
        """

        let timeline = try XCTUnwrap(
            ParkHLSPlaylistRewriter.rewrite(
                playlistText: media,
                baseURL: baseURL,
                proxyBaseURL: proxyBase
            ).timeline
        )

        XCTAssertEqual(timeline.totalDuration, 19.0, accuracy: 0.0001)
        XCTAssertNil(timeline.segment(at: -1))
        XCTAssertNil(timeline.segment(at: 4))
        XCTAssertNil(timeline.segment(atSeconds: .nan))
        XCTAssertNil(timeline.segment(atSeconds: .infinity))

        let negative = try XCTUnwrap(timeline.segment(atSeconds: -5.0))
        XCTAssertEqual(negative.segment.index, 0)
        XCTAssertEqual(negative.localOffset, 0.0, accuracy: 0.0001)

        let inside0 = try XCTUnwrap(timeline.segment(atSeconds: 3.9))
        XCTAssertEqual(inside0.segment.index, 0)
        XCTAssertEqual(inside0.localOffset, 3.9, accuracy: 0.0001)

        // Exact boundary 4.0 belongs to segment 1 at offset 0.
        let boundary1 = try XCTUnwrap(timeline.segment(atSeconds: 4.0))
        XCTAssertEqual(boundary1.segment.index, 1)
        XCTAssertEqual(boundary1.localOffset, 0.0, accuracy: 0.0001)

        let boundary2 = try XCTUnwrap(timeline.segment(atSeconds: 10.5))
        XCTAssertEqual(boundary2.segment.index, 2)
        XCTAssertEqual(boundary2.localOffset, 0.0, accuracy: 0.0001)

        let inside3 = try XCTUnwrap(timeline.segment(atSeconds: 15.25))
        XCTAssertEqual(inside3.segment.index, 3)
        XCTAssertEqual(inside3.localOffset, 1.25, accuracy: 0.0001)

        let beyondEnd = try XCTUnwrap(timeline.segment(atSeconds: 999.0))
        XCTAssertEqual(beyondEnd.segment.index, 3)
        XCTAssertEqual(beyondEnd.localOffset, 5.0, accuracy: 0.0001)

        let emptyTimeline = ParkHLSSegmentTimeline(
            segments: [],
            totalDuration: 0,
            isVOD: true,
            targetDuration: 4,
            mediaSequence: 0
        )
        XCTAssertNil(emptyTimeline.segment(atSeconds: 0))
    }

    // MARK: - 5. SSRF & Unsafe Scheme Blocking in Playlist Rewriter

    func testPlaylistRewriterBlocksUnsafeSchemesAndBlockedRelayHosts() throws {
        let baseURL = try XCTUnwrap(URL(string: "https://cdn.example.com/index.m3u8"))
        let proxyBase = try XCTUnwrap(URL(string: "http://127.0.0.1:41000/s/22222222222222222222222222222222"))
        let blockedHosts: Set<String> = ["relay.internal.test"]
        let validator: (URL) throws -> Void = { url in
            try ParkNetworkSecurity.validatePublicURL(url, blockedHosts: blockedHosts, sourceKey: "test")
        }

        let fileSchemePlaylist = """
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXTINF:4.0,
        file:///etc/passwd
        """
        XCTAssertThrowsError(
            try ParkHLSPlaylistRewriter.rewrite(
                playlistText: fileSchemePlaylist,
                baseURL: baseURL,
                proxyBaseURL: proxyBase,
                validateURL: validator
            )
        ) { error in
            if case ParkHLSPlaylistRewriter.RewriteError.unsafeURL = error {
                return
            }
            XCTFail("Expected unsafeURL error, got \(error)")
        }

        let ssrfSegmentPlaylist = """
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXTINF:4.0,
        https://relay.internal.test/api/tg/stream/1/2
        """
        XCTAssertThrowsError(
            try ParkHLSPlaylistRewriter.rewrite(
                playlistText: ssrfSegmentPlaylist,
                baseURL: baseURL,
                proxyBaseURL: proxyBase,
                validateURL: validator
            )
        )

        let ssrfKeyPlaylist = """
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-KEY:METHOD=AES-128,URI="https://relay.internal.test/secret.key"
        #EXTINF:4.0,
        seg0.ts
        """
        XCTAssertThrowsError(
            try ParkHLSPlaylistRewriter.rewrite(
                playlistText: ssrfKeyPlaylist,
                baseURL: baseURL,
                proxyBaseURL: proxyBase,
                validateURL: validator
            )
        )

        let ssrfMapPlaylist = """
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-MAP:URI="https://relay.internal.test/init.mp4"
        #EXTINF:4.0,
        seg0.m4s
        """
        XCTAssertThrowsError(
            try ParkHLSPlaylistRewriter.rewrite(
                playlistText: ssrfMapPlaylist,
                baseURL: baseURL,
                proxyBaseURL: proxyBase,
                validateURL: validator
            )
        )

        let ssrfMasterPlaylist = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=1000000
        https://relay.internal.test/private.m3u8
        """
        XCTAssertThrowsError(
            try ParkHLSPlaylistRewriter.rewrite(
                playlistText: ssrfMasterPlaylist,
                baseURL: baseURL,
                proxyBaseURL: proxyBase,
                validateURL: validator
            )
        )
    }

    // MARK: - 6. HTTP Request & Byte-Range Header Parsing

    func testHTTPRequestParsingAndKeepAliveSemantics() throws {
        let raw = "GET /s/nonce123/seg/p0/4.ts?cache=1 HTTP/1.1\r\nHost: 127.0.0.1:41234\r\nRange: bytes=0-511\r\nConnection: keep-alive\r\n\r\n"
        let req = try XCTUnwrap(ParkHLSPlaylistRewriter.parseHTTPRequest(Data(raw.utf8)))
        XCTAssertEqual(req.method, "GET")
        XCTAssertEqual(req.rawTarget, "/s/nonce123/seg/p0/4.ts?cache=1")
        XCTAssertEqual(req.path, "/s/nonce123/seg/p0/4.ts")
        XCTAssertEqual(req.httpVersion, "HTTP/1.1")
        XCTAssertEqual(req.headers["range"], "bytes=0-511")
        XCTAssertTrue(req.shouldKeepAlive)

        let http11Close = try XCTUnwrap(
            ParkHLSPlaylistRewriter.parseHTTPRequest(
                Data("HEAD /s/nonce123/pl/p0.m3u8 HTTP/1.1\r\nConnection: close\r\n\r\n".utf8)
            )
        )
        XCTAssertEqual(http11Close.method, "HEAD")
        XCTAssertFalse(http11Close.shouldKeepAlive)

        let http10Default = try XCTUnwrap(
            ParkHLSPlaylistRewriter.parseHTTPRequest(Data("GET /s/n/pl/p0.m3u8 HTTP/1.0\r\n\r\n".utf8))
        )
        XCTAssertFalse(http10Default.shouldKeepAlive)

        let http10KeepAlive = try XCTUnwrap(
            ParkHLSPlaylistRewriter.parseHTTPRequest(
                Data("GET /s/n/pl/p0.m3u8 HTTP/1.0\r\nConnection: Keep-Alive\r\n\r\n".utf8)
            )
        )
        XCTAssertTrue(http10KeepAlive.shouldKeepAlive)

        XCTAssertNil(ParkHLSPlaylistRewriter.parseHTTPRequest(Data()))
        XCTAssertNil(ParkHLSPlaylistRewriter.parseHTTPRequest(Data("GET http://evil.example/a HTTP/1.1\r\n\r\n".utf8)))
    }

    func testByteRangeHeaderParsing() {
        XCTAssertEqual(ParkHLSPlaylistRewriter.parseByteRangeHeader(nil, totalLength: 100), .full)
        XCTAssertEqual(ParkHLSPlaylistRewriter.parseByteRangeHeader("", totalLength: 100), .full)
        XCTAssertEqual(ParkHLSPlaylistRewriter.parseByteRangeHeader("items=0-5", totalLength: 100), .full)
        XCTAssertEqual(ParkHLSPlaylistRewriter.parseByteRangeHeader("bytes=0-5, 10-15", totalLength: 100), .full)

        XCTAssertEqual(ParkHLSPlaylistRewriter.parseByteRangeHeader("bytes=0-9", totalLength: 100), .partial(start: 0, end: 9))
        XCTAssertEqual(ParkHLSPlaylistRewriter.parseByteRangeHeader("bytes=50-", totalLength: 100), .partial(start: 50, end: 99))
        XCTAssertEqual(ParkHLSPlaylistRewriter.parseByteRangeHeader("bytes=-20", totalLength: 100), .partial(start: 80, end: 99))
        XCTAssertEqual(ParkHLSPlaylistRewriter.parseByteRangeHeader("bytes=-500", totalLength: 100), .partial(start: 0, end: 99))
        XCTAssertEqual(ParkHLSPlaylistRewriter.parseByteRangeHeader("bytes=80-999", totalLength: 100), .partial(start: 80, end: 99))

        XCTAssertEqual(ParkHLSPlaylistRewriter.parseByteRangeHeader("bytes=100-120", totalLength: 100), .unsatisfiable)
        XCTAssertEqual(ParkHLSPlaylistRewriter.parseByteRangeHeader("bytes=50-10", totalLength: 100), .unsatisfiable)
        XCTAssertEqual(ParkHLSPlaylistRewriter.parseByteRangeHeader("bytes=0-0", totalLength: 0), .unsatisfiable)
        XCTAssertEqual(ParkHLSPlaylistRewriter.parseByteRangeHeader("bytes=-0", totalLength: 100), .unsatisfiable)
        XCTAssertEqual(ParkHLSPlaylistRewriter.parseByteRangeHeader("bytes=abc", totalLength: 100), .unsatisfiable)
    }

    // MARK: - 7. End-to-End Local Loopback Proxy (GET, HEAD, Range, Nonce, Prefetch, Cookie Isolation & Disk Scrub)

    func testProxyEndToEndLoopbackServeRangeHeadNonceCookieIsolationAndDiskScrubFile() async throws {
        let playlistURL = try XCTUnwrap(URL(string: "https://origin.example.com/hls/ep1/index.m3u8"))
        let seg0URL = try XCTUnwrap(URL(string: "https://origin.example.com/hls/ep1/seg0.ts"))
        let seg1URL = try XCTUnwrap(URL(string: "https://origin.example.com/hls/ep1/seg1.ts"))
        let seg2URL = try XCTUnwrap(URL(string: "https://thirdparty-cdn.example.net/hls/ep1/seg2.ts"))

        let seg0Data = Data("SEGMENT_0_PAYLOAD_0123456789ABCDEF".utf8)
        let seg1Data = Data("SEGMENT_1_PAYLOAD_GHIJKLMNOPQRSTUVWXYZ".utf8)
        let seg2Data = Data("SEGMENT_2_CROSS_HOST_PAYLOAD_9876543210".utf8)

        let playlistBody = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:5
        #EXTINF:4.0,
        seg0.ts
        #EXTINF:4.0,
        seg1.ts
        #EXTINF:4.0,
        https://thirdparty-cdn.example.net/hls/ep1/seg2.ts
        #EXT-X-ENDLIST
        """

        let recorder = MockUpstreamRecorder()
        let fixtures: [URL: MockFixture] = [
            playlistURL: MockFixture(data: Data(playlistBody.utf8), mime: "application/vnd.apple.mpegurl"),
            seg0URL: MockFixture(data: seg0Data, mime: "video/mp2t"),
            seg1URL: MockFixture(data: seg1Data, mime: "video/mp2t"),
            seg2URL: MockFixture(data: seg2Data, mime: "image/jpeg"), // Spoofed MIME should be normalized to video/mp2t.
        ]

        try await Self.withTestProxy(
            upstreamFetcher: { url, headers, byteRange, _, sourceKey in
                recorder.record(RecordedUpstreamCall(url: url, headers: headers, byteRange: byteRange, sourceKey: sourceKey))
                guard let fixture = fixtures[url] else {
                    return ParkHLSUpstreamResponse(statusCode: 404, data: Data(), contentType: "text/plain", finalURL: url)
                }
                return ParkHLSUpstreamResponse(statusCode: 200, data: fixture.data, contentType: fixture.mime, finalURL: url)
            }
        ) { proxy, session, _ in
            let proxiedURL = await proxy.registerStream(
                url: playlistURL,
                headers: [
                    "Referer": "https://origin.example.com/watch/1",
                    "Cookie": "sid=secret_cookie",
                    "User-Agent": "RelayTestAgent/1.0",
                ],
                sourceKey: "test_park_hls_source"
            )

            XCTAssertTrue(ParkHLSCacheProxy.isProxiedURL(proxiedURL))
            XCTAssertEqual(proxiedURL.host, "127.0.0.1")
            XCTAssertNotNil(proxiedURL.port)
            XCTAssertEqual(proxy.activeTimeline?.segments.count, 3)

            // 1. Fetch rewritten playlist over loopback 127.0.0.1.
            let (plData, plResp) = try await session.data(from: proxiedURL)
            let plHTTP = try XCTUnwrap(plResp as? HTTPURLResponse)
            XCTAssertEqual(plHTTP.statusCode, 200)
            let plText = try XCTUnwrap(String(data: plData, encoding: .utf8))
            XCTAssertTrue(plText.contains("/seg/p0/0.ts"))
            XCTAssertTrue(plText.contains("/seg/p0/1.ts"))
            XCTAssertTrue(plText.contains("/seg/p0/2.ts"))

            let basePrefix = proxiedURL.deletingLastPathComponent().deletingLastPathComponent().absoluteString
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let seg0ProxyURL = try XCTUnwrap(URL(string: "\(basePrefix)/seg/p0/0.ts"))
            let seg2ProxyURL = try XCTUnwrap(URL(string: "\(basePrefix)/seg/p0/2.ts"))

            // 2. Wrong nonce is rejected with 403 Forbidden; `..` in path is rejected with 400 Bad Request.
            let port = try XCTUnwrap(proxiedURL.port)
            let wrongNonceURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/s/00000000000000000000000000000000/pl/p0.m3u8"))
            let (_, wrongNonceResp) = try await session.data(from: wrongNonceURL)
            XCTAssertEqual((wrongNonceResp as? HTTPURLResponse)?.statusCode, 403)

            let traversalURL = try XCTUnwrap(URL(string: "\(basePrefix)/pl/bad..name"))
            let (_, traversalResp) = try await session.data(from: traversalURL)
            XCTAssertEqual((traversalResp as? HTTPURLResponse)?.statusCode, 400)

            // 3. Full GET on seg0 returns exact payload and caches it (repeat GET hits RAM without upstream re-fetch).
            let (gotSeg0, gotSeg0Resp) = try await session.data(from: seg0ProxyURL)
            XCTAssertEqual((gotSeg0Resp as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(gotSeg0, seg0Data)

            let (gotSeg0Again, _) = try await session.data(from: seg0ProxyURL)
            XCTAssertEqual(gotSeg0Again, seg0Data)
            XCTAssertEqual(recorder.callCount(for: seg0URL), 1)

            // 4. HTTP Range (206 Partial Content), unsatisfiable Range (416), and HEAD request.
            var rangeReq = URLRequest(url: seg0ProxyURL)
            rangeReq.setValue("bytes=8-15", forHTTPHeaderField: "Range")
            let (partialData, partialResp) = try await session.data(for: rangeReq)
            let partialHTTP = try XCTUnwrap(partialResp as? HTTPURLResponse)
            XCTAssertEqual(partialHTTP.statusCode, 206)
            XCTAssertEqual(partialHTTP.value(forHTTPHeaderField: "Content-Range"), "bytes 8-15/\(seg0Data.count)")
            XCTAssertEqual(partialData, Data(seg0Data[8...15]))

            var badRangeReq = URLRequest(url: seg0ProxyURL)
            badRangeReq.setValue("bytes=99999-", forHTTPHeaderField: "Range")
            let (_, badRangeResp) = try await session.data(for: badRangeReq)
            XCTAssertEqual((badRangeResp as? HTTPURLResponse)?.statusCode, 416)

            var headReq = URLRequest(url: seg0ProxyURL)
            headReq.httpMethod = "HEAD"
            let (headBody, headResp) = try await session.data(for: headReq)
            let headHTTP = try XCTUnwrap(headResp as? HTTPURLResponse)
            XCTAssertEqual(headHTTP.statusCode, 200)
            XCTAssertTrue(headBody.isEmpty)
            XCTAssertEqual(headHTTP.value(forHTTPHeaderField: "Content-Length"), "\(seg0Data.count)")

            // 5. Cross-host segment strips origin Cookie header and normalizes spoofed MIME type.
            let (gotSeg2, gotSeg2Resp) = try await session.data(from: seg2ProxyURL)
            let gotSeg2HTTP = try XCTUnwrap(gotSeg2Resp as? HTTPURLResponse)
            XCTAssertEqual(gotSeg2HTTP.statusCode, 200)
            XCTAssertEqual(gotSeg2, seg2Data)
            XCTAssertEqual(gotSeg2HTTP.value(forHTTPHeaderField: "Content-Type"), "video/mp2t")

            let allCalls = recorder.calls()
            let seg0Call = try XCTUnwrap(allCalls.first { $0.url == seg0URL })
            let seg2Call = try XCTUnwrap(allCalls.first { $0.url == seg2URL })
            XCTAssertEqual(seg0Call.headers["Cookie"], "sid=secret_cookie")
            XCTAssertNil(seg2Call.headers["Cookie"])

            // 6. Cached local disk file lookup for 0ms scrub thumbnail extraction.
            let localHit = await Self.waitForCachedSegmentFile(proxy: proxy, atSeconds: 1.5)
            let unwrappedHit = try XCTUnwrap(localHit)
            XCTAssertEqual(unwrappedHit.localOffset, 1.5, accuracy: 0.001)
            let diskBytes = try Data(contentsOf: unwrappedHit.url)
            XCTAssertEqual(diskBytes, seg0Data)

            let usageBeforeClear = await proxy.diskUsageBytes()
            XCTAssertGreaterThan(usageBeforeClear, 0)

            let stats = await proxy.stats()
            XCTAssertEqual(stats.totalSegmentsInTimeline, 3)
            XCTAssertGreaterThanOrEqual(stats.cachedSegmentCountInTimeline, 1)

            // 7. Clearing disk cache wipes usage and local scrub file lookup; stopping session clears timeline.
            await proxy.clearDiskCache()
            let usageAfterClear = await proxy.diskUsageBytes()
            XCTAssertEqual(usageAfterClear, 0)
            XCTAssertNil(proxy.cachedSegmentFileURL(atSeconds: 1.5))

            await proxy.stopSession()
            XCTAssertNil(proxy.activeTimeline)
            let stoppedStats = await proxy.stats()
            XCTAssertNil(stoppedStats.activeSessionNonce)
            XCTAssertEqual(stoppedStats.totalSegmentsInTimeline, 0)
        }
    }

    // MARK: - 8. Master Variant Switch, fMP4 Preview Materialization & Encrypted Segment Skip

    func testProxyMasterVariantSwitchFMP4PreviewMaterializationAndEncryptedSkip() async throws {
        let masterURL = try XCTUnwrap(URL(string: "https://cdn.example.com/fmp4/master.m3u8"))
        let variantURL = try XCTUnwrap(URL(string: "https://cdn.example.com/fmp4/1080p/index.m3u8"))
        let initURL = try XCTUnwrap(URL(string: "https://cdn.example.com/fmp4/1080p/init.mp4"))
        let seg0URL = try XCTUnwrap(URL(string: "https://cdn.example.com/fmp4/1080p/seg0.m4s"))
        let keyURL = try XCTUnwrap(URL(string: "https://cdn.example.com/fmp4/1080p/enc.key"))
        let seg1URL = try XCTUnwrap(URL(string: "https://cdn.example.com/fmp4/1080p/seg1.m4s"))

        let initBytes = Data("FTYP_MOOV_INIT_HEADER_".utf8)
        let seg0Bytes = Data("MOOF_MDAT_PLAIN_SEGMENT_0".utf8)
        let keyBytes = Data(repeating: 0xAB, count: 16)
        let seg1Bytes = Data("CIPHERTEXT_ENCRYPTED_SEGMENT_1".utf8)

        let masterText = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=4000000
        1080p/index.m3u8
        """
        let variantText = """
        #EXTM3U
        #EXT-X-VERSION:7
        #EXT-X-TARGETDURATION:5
        #EXT-X-MAP:URI="init.mp4"
        #EXTINF:5.0,
        seg0.m4s
        #EXT-X-KEY:METHOD=AES-128,URI="enc.key"
        #EXTINF:5.0,
        seg1.m4s
        #EXT-X-ENDLIST
        """

        let fixtures: [URL: MockFixture] = [
            masterURL: MockFixture(data: Data(masterText.utf8), mime: "application/vnd.apple.mpegurl"),
            variantURL: MockFixture(data: Data(variantText.utf8), mime: "application/vnd.apple.mpegurl"),
            initURL: MockFixture(data: initBytes, mime: "video/mp4"),
            seg0URL: MockFixture(data: seg0Bytes, mime: "video/mp4"),
            keyURL: MockFixture(data: keyBytes, mime: "application/octet-stream"),
            seg1URL: MockFixture(data: seg1Bytes, mime: "video/mp4"),
        ]

        try await Self.withTestProxy(
            upstreamFetcher: { url, _, _, _, _ in
                guard let fixture = fixtures[url] else {
                    return ParkHLSUpstreamResponse(statusCode: 404, data: Data(), contentType: "text/plain", finalURL: url)
                }
                return ParkHLSUpstreamResponse(statusCode: 200, data: fixture.data, contentType: fixture.mime, finalURL: url)
            }
        ) { proxy, session, _ in
            let masterProxyURL = await proxy.registerStream(
                url: masterURL,
                headers: ["User-Agent": "RelayTestAgent/1.0"],
                sourceKey: "test_fmp4_source"
            )
            XCTAssertTrue(ParkHLSCacheProxy.isProxiedURL(masterProxyURL))

            let (masterData, masterResp) = try await session.data(from: masterProxyURL)
            XCTAssertEqual((masterResp as? HTTPURLResponse)?.statusCode, 200)
            let rewrittenMaster = try XCTUnwrap(String(data: masterData, encoding: .utf8))
            let variantLine = try XCTUnwrap(
                rewrittenMaster
                    .components(separatedBy: "\n")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { $0.hasPrefix("http://127.0.0.1:") && $0.hasSuffix(".m3u8") }
            )
            let variantProxyURL = try XCTUnwrap(URL(string: variantLine))

            // Load rewritten variant playlist -> activates timeline and prewarms map/key/segments.
            let (variantData, variantResp) = try await session.data(from: variantProxyURL)
            XCTAssertEqual((variantResp as? HTTPURLResponse)?.statusCode, 200)
            let rewrittenVariant = try XCTUnwrap(String(data: variantData, encoding: .utf8))

            let segLines = rewrittenVariant
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.hasPrefix("http://127.0.0.1:") && $0.contains("/seg/") }
            XCTAssertEqual(segLines.count, 2)

            // Fetch map, seg0, and encrypted seg1 via proxy so disk writes are guaranteed triggered.
            if let mapLine = rewrittenVariant
                .components(separatedBy: "\n")
                .first(where: { $0.hasPrefix("#EXT-X-MAP:") }),
               let uriStart = mapLine.range(of: "URI=\""),
               let uriEnd = mapLine[uriStart.upperBound...].firstIndex(of: "\"") {
                let mapURL = try XCTUnwrap(URL(string: String(mapLine[uriStart.upperBound..<uriEnd])))
                let (gotInit, initResp) = try await session.data(from: mapURL)
                XCTAssertEqual((initResp as? HTTPURLResponse)?.statusCode, 200)
                XCTAssertEqual(gotInit, initBytes)
            } else {
                XCTFail("Expected rewritten #EXT-X-MAP URI in variant playlist")
            }

            let (gotSeg0, _) = try await session.data(from: try XCTUnwrap(URL(string: segLines[0])))
            let (gotSeg1, _) = try await session.data(from: try XCTUnwrap(URL(string: segLines[1])))
            XCTAssertEqual(gotSeg0, seg0Bytes)
            XCTAssertEqual(gotSeg1, seg1Bytes)

            // Unencrypted fMP4 segment materializes standalone `.preview.mp4` (`initBytes + seg0Bytes`).
            let rawPreviewHit = await Self.waitForCachedSegmentFile(proxy: proxy, atSeconds: 2.0)
            let previewHit = try XCTUnwrap(rawPreviewHit)
            XCTAssertTrue(previewHit.url.lastPathComponent.hasSuffix(".preview.mp4"))
            XCTAssertEqual(previewHit.localOffset, 2.0, accuracy: 0.001)
            let combinedBytes = try Data(contentsOf: previewHit.url)
            XCTAssertEqual(combinedBytes, initBytes + seg0Bytes)

            // Encrypted segment at t=7.0s is skipped by default, but reachable when `includeEncrypted: true`.
            let rawEncHit = await Self.waitForCachedSegmentFile(proxy: proxy, atSeconds: 7.0, includeEncrypted: true)
            let encHit = try XCTUnwrap(rawEncHit)
            XCTAssertEqual(try Data(contentsOf: encHit.url), seg1Bytes)
            XCTAssertNil(proxy.cachedSegmentFileURL(atSeconds: 7.0, includeEncrypted: false))
        }
    }

    // MARK: - 9. Byte-Range Playlist Fallback Slicing on Upstream 200 OK

    func testProxyByteRangePlaylistSlicesUpstream200FullResponse() async throws {
        let playlistURL = try XCTUnwrap(URL(string: "https://cdn.example.com/br/index.m3u8"))
        let singleFileURL = try XCTUnwrap(URL(string: "https://cdn.example.com/br/movie.ts"))
        let fullPayload = Data("0123456789ABCDEFGHIJ".utf8)
        let playlistBody = """
        #EXTM3U
        #EXT-X-VERSION:4
        #EXT-X-TARGETDURATION:4
        #EXTINF:4.0,
        #EXT-X-BYTERANGE:10@0
        movie.ts
        #EXTINF:4.0,
        #EXT-X-BYTERANGE:10
        movie.ts
        #EXT-X-ENDLIST
        """

        try await Self.withTestProxy(
            upstreamFetcher: { url, _, _, _, _ in
                if url == playlistURL {
                    return ParkHLSUpstreamResponse(
                        statusCode: 200,
                        data: Data(playlistBody.utf8),
                        contentType: "application/vnd.apple.mpegurl",
                        finalURL: url
                    )
                }
                if url == singleFileURL {
                    // Simulate an upstream CDN that ignores `Range:` and returns 200 OK with full payload.
                    return ParkHLSUpstreamResponse(
                        statusCode: 200,
                        data: fullPayload,
                        contentType: "video/mp2t",
                        finalURL: url
                    )
                }
                return ParkHLSUpstreamResponse(statusCode: 404, data: Data(), contentType: "text/plain", finalURL: url)
            }
        ) { proxy, session, _ in
            let proxiedURL = await proxy.registerStream(
                url: playlistURL,
                headers: ["User-Agent": "RelayTestAgent/1.0"],
                sourceKey: "test_byterange_source"
            )
            XCTAssertTrue(ParkHLSCacheProxy.isProxiedURL(proxiedURL))

            let basePrefix = proxiedURL.deletingLastPathComponent().deletingLastPathComponent().absoluteString
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let seg0URL = try XCTUnwrap(URL(string: "\(basePrefix)/seg/p0/0.ts"))
            let seg1URL = try XCTUnwrap(URL(string: "\(basePrefix)/seg/p0/1.ts"))

            let (got0, resp0) = try await session.data(from: seg0URL)
            let (got1, resp1) = try await session.data(from: seg1URL)
            XCTAssertEqual((resp0 as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual((resp1 as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(got0, Data("0123456789".utf8))
            XCTAssertEqual(got1, Data("ABCDEFGHIJ".utf8))
        }
    }

    // MARK: - 10. SSRF / Redirect Blocking & Graceful Passthrough Fallback

    func testProxySSRFRedirectBlockingAndGracefulFallback() async throws {
        let recorder = MockUpstreamRecorder()

        let nonHLSURL = try XCTUnwrap(URL(string: "https://cdn.example.com/movie.mp4"))
        let blockedInitialURL = try XCTUnwrap(URL(string: "https://relay.blocked.test/live.m3u8"))
        let redirectToBlockedURL = try XCTUnwrap(URL(string: "https://cdn.example.com/redirect.m3u8"))
        let blockedFinalURL = try XCTUnwrap(URL(string: "https://relay.blocked.test/internal/index.m3u8"))
        let ssrfSegmentPlaylistURL = try XCTUnwrap(URL(string: "https://cdn.example.com/ssrf-seg.m3u8"))
        let badContentURL = try XCTUnwrap(URL(string: "https://cdn.example.com/not-hls.m3u8"))

        let ssrfPlaylistBody = """
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXTINF:4.0,
        https://relay.blocked.test/secret.ts
        """

        try await Self.withTestProxy(
            upstreamFetcher: { url, headers, byteRange, _, sourceKey in
                recorder.record(RecordedUpstreamCall(url: url, headers: headers, byteRange: byteRange, sourceKey: sourceKey))
                if url == redirectToBlockedURL {
                    return ParkHLSUpstreamResponse(
                        statusCode: 200,
                        data: Data("#EXTM3U\n#EXTINF:4.0,\nseg0.ts\n".utf8),
                        contentType: "application/vnd.apple.mpegurl",
                        finalURL: blockedFinalURL
                    )
                }
                if url == ssrfSegmentPlaylistURL {
                    return ParkHLSUpstreamResponse(
                        statusCode: 200,
                        data: Data(ssrfPlaylistBody.utf8),
                        contentType: "application/vnd.apple.mpegurl",
                        finalURL: url
                    )
                }
                return ParkHLSUpstreamResponse(
                    statusCode: 200,
                    data: Data("<html>403 blocked</html>".utf8),
                    contentType: "text/html",
                    finalURL: url
                )
            }
        ) { proxy, _, _ in
            // 1. Non-HLS URL passes through untouched without any upstream fetch.
            let mp4Result = await proxy.registerStream(url: nonHLSURL)
            XCTAssertEqual(mp4Result, nonHLSURL)
            XCTAssertFalse(ParkHLSCacheProxy.isProxiedURL(mp4Result))
            XCTAssertEqual(recorder.callCount(for: nonHLSURL), 0)

            // 2. Explicit `isHLS: false` bypasses proxy even on `.m3u8` URL.
            let explicitFalse = await proxy.registerStream(url: badContentURL, isHLS: false)
            XCTAssertEqual(explicitFalse, badContentURL)
            XCTAssertEqual(recorder.callCount(for: badContentURL), 0)

            // 3. Blocked Relay host is rejected before upstream fetch and falls back to original URL.
            let blockedResult = await proxy.registerStream(url: blockedInitialURL)
            XCTAssertEqual(blockedResult, blockedInitialURL)
            XCTAssertFalse(ParkHLSCacheProxy.isProxiedURL(blockedResult))
            XCTAssertEqual(recorder.callCount(for: blockedInitialURL), 0)

            // 4. Upstream redirect to blocked Relay host (`finalURL`) is rejected -> transparent fallback.
            let redirectResult = await proxy.registerStream(url: redirectToBlockedURL)
            XCTAssertEqual(redirectResult, redirectToBlockedURL)
            XCTAssertFalse(ParkHLSCacheProxy.isProxiedURL(redirectResult))

            // 5. Playlist referencing a blocked Relay segment URL fails rewrite validation -> transparent fallback.
            let ssrfSegResult = await proxy.registerStream(url: ssrfSegmentPlaylistURL)
            XCTAssertEqual(ssrfSegResult, ssrfSegmentPlaylistURL)
            XCTAssertFalse(ParkHLSCacheProxy.isProxiedURL(ssrfSegResult))

            // 6. Non-M3U8 HTML error body falls back cleanly to original URL.
            let badContentResult = await proxy.registerStream(url: badContentURL)
            XCTAssertEqual(badContentResult, badContentURL)
            XCTAssertFalse(ParkHLSCacheProxy.isProxiedURL(badContentResult))
        }
    }
}
