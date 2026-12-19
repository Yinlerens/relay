import CryptoKit
import Dispatch
import Foundation
import Network
import os

// MARK: - Configuration & Public Value Types

/// Tunable budgets and concurrency knobs for `ParkHLSCacheProxy`.
/// Defaults prioritize aggressive space-for-time playback & 0ms scrubbing on throttled third-party HLS hosts.
struct ParkHLSCacheConfiguration: Sendable, Equatable {
    var ramByteLimit: Int
    var diskByteLimit: Int64
    var pruneTargetRatio: Double
    var pruneWriteBytesThreshold: Int64
    var maxConcurrentPrefetchDownloads: Int
    var maxConcurrentConnectionsPerHost: Int
    var immediatePrefetchCount: Int
    var slidingWindowAheadCount: Int
    var retainBehindCount: Int
    var enableBackgroundEagerPrefetch: Bool
    var backgroundPrefetchConcurrency: Int
    var maxSegmentBytes: Int
    var maxPlaylistBytes: Int
    var playlistTimeoutSeconds: TimeInterval
    var segmentTimeoutSeconds: TimeInterval
    var maxUpstreamRetries: Int

    init(
        ramByteLimit: Int = 128 * 1024 * 1024,
        diskByteLimit: Int64 = 1_536 * 1024 * 1024,
        pruneTargetRatio: Double = 0.80,
        pruneWriteBytesThreshold: Int64 = 32 * 1024 * 1024,
        maxConcurrentPrefetchDownloads: Int = 6,
        maxConcurrentConnectionsPerHost: Int = 12,
        immediatePrefetchCount: Int = 12,
        slidingWindowAheadCount: Int = 20,
        retainBehindCount: Int = 2,
        enableBackgroundEagerPrefetch: Bool = true,
        backgroundPrefetchConcurrency: Int = 3,
        maxSegmentBytes: Int = 64 * 1024 * 1024,
        maxPlaylistBytes: Int = 16 * 1024 * 1024,
        playlistTimeoutSeconds: TimeInterval = 15.0,
        segmentTimeoutSeconds: TimeInterval = 25.0,
        maxUpstreamRetries: Int = 2
    ) {
        self.ramByteLimit = max(4 * 1024 * 1024, ramByteLimit)
        self.diskByteLimit = max(16 * 1024 * 1024, diskByteLimit)
        self.pruneTargetRatio = min(0.95, max(0.50, pruneTargetRatio))
        self.pruneWriteBytesThreshold = max(1024 * 1024, pruneWriteBytesThreshold)
        self.maxConcurrentPrefetchDownloads = max(1, min(16, maxConcurrentPrefetchDownloads))
        self.maxConcurrentConnectionsPerHost = max(4, min(24, maxConcurrentConnectionsPerHost))
        self.immediatePrefetchCount = max(2, immediatePrefetchCount)
        self.slidingWindowAheadCount = max(self.immediatePrefetchCount, slidingWindowAheadCount)
        self.retainBehindCount = max(0, retainBehindCount)
        self.enableBackgroundEagerPrefetch = enableBackgroundEagerPrefetch
        self.backgroundPrefetchConcurrency = max(1, min(6, backgroundPrefetchConcurrency))
        self.maxSegmentBytes = max(1024 * 1024, maxSegmentBytes)
        self.maxPlaylistBytes = max(256 * 1024, maxPlaylistBytes)
        self.playlistTimeoutSeconds = max(3.0, playlistTimeoutSeconds)
        self.segmentTimeoutSeconds = max(5.0, segmentTimeoutSeconds)
        self.maxUpstreamRetries = max(0, min(5, maxUpstreamRetries))
    }

    static let `default` = ParkHLSCacheConfiguration()
}

/// Snapshot of runtime proxy cache and prefetch metrics for diagnostics & tests.
struct ParkHLSCacheStats: Sendable, Equatable {
    let ramBytesUsed: Int
    let ramEntryCount: Int
    let activeInFlightCount: Int
    let activeSessionNonce: String?
    let activePort: UInt16?
    let cachedSegmentCountInTimeline: Int
    let totalSegmentsInTimeline: Int
}

/// Upstream HTTP payload abstraction (used internally by `URLSession` and injectable for offline tests).
struct ParkHLSUpstreamResponse: Sendable, Equatable {
    let statusCode: Int
    let data: Data
    let contentType: String?
    let finalURL: URL

    init(statusCode: Int, data: Data, contentType: String? = nil, finalURL: URL) {
        self.statusCode = statusCode
        self.data = data
        self.contentType = contentType
        self.finalURL = finalURL
    }
}

typealias ParkHLSUpstreamFetcher = @Sendable (
    _ url: URL,
    _ headers: [String: String],
    _ byteRange: ParkHLSPlaylistRewriter.ByteRangeSpec?,
    _ timeout: TimeInterval,
    _ sourceKey: String
) async throws -> ParkHLSUpstreamResponse

/// Parsed inbound local HTTP/1.x request from `AVPlayer` / `AetherEngine`.
struct ParkHLSHTTPRequest: Sendable, Equatable {
    let method: String
    let rawTarget: String
    let path: String
    let httpVersion: String
    let headers: [String: String]

    var shouldKeepAlive: Bool {
        if let conn = headers["connection"]?.lowercased() {
            if conn.contains("close") { return false }
            if conn.contains("keep-alive") { return true }
        }
        return httpVersion.uppercased() != "HTTP/1.0"
    }
}

/// Result of resolving an HTTP `Range: bytes=...` header against a known entity length.
enum ParkHLSHTTPByteRangeResult: Sendable, Equatable {
    case full
    case partial(start: Int64, end: Int64)
    case unsatisfiable
}

// MARK: - Pure Testable Timeline Model

/// Cumulative `#EXTINF` duration timeline for a parsed HLS media playlist.
/// Supports O(log N) timestamp -> segment lookup for instant local scrub-thumbnail decoding.
struct ParkHLSSegmentTimeline: Sendable, Equatable {
    struct SegmentEntry: Sendable, Equatable {
        let index: Int
        let upstreamURL: URL
        let startSeconds: Double
        let durationSeconds: Double
        let byteRange: ParkHLSPlaylistRewriter.ByteRangeSpec?
        let fileExtension: String
        let cacheKey: String
        let initMapURL: URL?
        let initMapByteRange: ParkHLSPlaylistRewriter.ByteRangeSpec?
        let initMapCacheKey: String?
        let isEncrypted: Bool

        var endSeconds: Double {
            startSeconds + durationSeconds
        }
    }

    struct TimelineLocation: Sendable, Equatable {
        let segment: SegmentEntry
        let localOffset: Double
    }

    let segments: [SegmentEntry]
    let totalDuration: Double
    let isVOD: Bool
    let targetDuration: Double
    let mediaSequence: Int

    init(
        segments: [SegmentEntry],
        totalDuration: Double,
        isVOD: Bool,
        targetDuration: Double,
        mediaSequence: Int
    ) {
        self.segments = segments
        self.totalDuration = totalDuration
        self.isVOD = isVOD
        self.targetDuration = targetDuration
        self.mediaSequence = mediaSequence
    }

    func segment(at index: Int) -> SegmentEntry? {
        guard segments.indices.contains(index) else { return nil }
        return segments[index]
    }

    /// Maps a media playback timestamp (in seconds) to the owning segment and local offset within that segment.
    func segment(atSeconds seconds: Double) -> TimelineLocation? {
        guard !segments.isEmpty, seconds.isFinite else { return nil }
        if seconds <= 0 {
            return TimelineLocation(segment: segments[0], localOffset: 0)
        }
        let target = totalDuration > 0 ? min(seconds, totalDuration) : seconds

        var lo = 0
        var hi = segments.count - 1
        var best = 0
        while lo <= hi {
            let mid = lo + (hi - lo) / 2
            if segments[mid].startSeconds <= target {
                best = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }

        let seg = segments[best]
        let offset = max(0, min(target - seg.startSeconds, seg.durationSeconds))
        return TimelineLocation(segment: seg, localOffset: offset)
    }
}

// MARK: - Pure Testable HLS Playlist Parser, Rewriter & HTTP Helpers

/// Pure, stateless, side-effect-free HLS playlist parser/rewriter and HTTP Range/request parser.
/// Designed for deterministic unit testing without external network access.
struct ParkHLSPlaylistRewriter: Sendable {
    enum PlaylistKind: String, Sendable, Equatable {
        case master
        case media
    }

    struct ByteRangeSpec: Sendable, Equatable, Hashable {
        let length: Int64
        let offset: Int64

        var upperBoundExclusive: Int64 { offset + length }
        var httpRangeHeaderValue: String { "bytes=\(offset)-\(offset + length - 1)" }
        var cacheSuffix: String { "@\(offset):\(length)" }
    }

    struct AuxiliaryResource: Sendable, Equatable {
        enum Kind: String, Sendable, Equatable {
            case initMap
            case key
            case subPlaylist
        }

        let id: String
        let kind: Kind
        let upstreamURL: URL
        let byteRange: ByteRangeSpec?
        let fileExtension: String
        let isPrimaryVideoVariant: Bool
    }

    struct RewrittenPlaylist: Sendable, Equatable {
        let kind: PlaylistKind
        let rewrittenText: String
        let baseURL: URL
        let timeline: ParkHLSSegmentTimeline?
        let variantPlaylists: [AuxiliaryResource]
        let auxiliaryResources: [AuxiliaryResource]
    }

    enum RewriteError: Error, Sendable, Equatable {
        case invalidPlaylistHeader
        case unsupportedLowLatencyPlaylist
        case unsafeURL(String)
        case invalidURI(String)
        case invalidByteRange(String)
    }

    private struct AttributeEntry {
        let name: String
        let rawValue: String

        var upperName: String { name.uppercased() }

        var unquotedValue: String {
            let trimmed = rawValue.trimmingCharacters(in: .whitespaces)
            if trimmed.count >= 2, trimmed.hasPrefix("\""), trimmed.hasSuffix("\"") {
                return String(trimmed.dropFirst().dropLast())
            }
            return trimmed
        }
    }

    private static let recognizedMediaExtensions: Set<String> = [
        "ts", "m2ts", "mts", "m4s", "mp4", "m4a", "m4v", "cmfv", "cmfa",
        "aac", "ac3", "ec3", "mp3", "vtt", "webvtt", "fmp4",
    ]

    // MARK: - Detection & URL Helpers

    static func looksLikeHLSURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "m3u8" || ext == "m3u" {
            return true
        }
        let lowerPath = url.path.lowercased()
        if lowerPath.contains(".m3u8") {
            return true
        }
        let lowerAbsolute = url.absoluteString.lowercased()
        return lowerAbsolute.contains(".m3u8")
    }

    static func isValidM3U8Content(_ text: String) -> Bool {
        let stripped = stripBOM(text)
        for line in stripped.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            return trimmed.hasPrefix("#EXTM3U")
        }
        return false
    }

    static func resolveURL(_ rawURI: String, relativeTo baseURL: URL) -> URL? {
        let trimmed = rawURI.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL {
            return resolved
        }
        if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let resolved = URL(string: encoded, relativeTo: baseURL)?.absoluteURL {
            return resolved
        }
        return nil
    }

    static func segmentCacheKey(url: URL, byteRange: ByteRangeSpec? = nil) -> String {
        let canonical = byteRange.map { "\(url.absoluteString)\($0.cacheSuffix)" } ?? url.absoluteString
        return sha256Hex(canonical)
    }

    static func sha256Hex(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func generateSessionNonceHex() -> String {
        var rng = SystemRandomNumberGenerator()
        var hex = ""
        hex.reserveCapacity(32)
        for _ in 0..<2 {
            let raw = String(rng.next(), radix: 16, uppercase: false)
            if raw.count < 16 {
                hex.append(String(repeating: "0", count: 16 - raw.count))
            }
            hex.append(raw)
        }
        return hex
    }

    static func sanitizeMediaExtension(from url: URL, fallback: String) -> String {
        let ext = url.pathExtension.lowercased()
        if recognizedMediaExtensions.contains(ext) {
            return ext
        }
        return fallback
    }

    // MARK: - Playlist Rewriting

    /// Parses and rewrites either a Master or Media `.m3u8` playlist to route all URIs through `proxyBaseURL`.
    /// Enforces `http`/`https` scheme checks and optional `validateURL` (e.g. `ParkNetworkSecurity.validatePublicURL`)
    /// on EVERY resolved upstream URL.
    static func rewrite(
        playlistText: String,
        baseURL: URL,
        proxyBaseURL: URL,
        playlistId: String = "p0",
        validateURL: ((URL) throws -> Void)? = nil
    ) throws -> RewrittenPlaylist {
        let normalized = stripBOM(playlistText)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let rawLines = normalized.components(separatedBy: "\n")

        guard let firstNonEmpty = rawLines.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
              firstNonEmpty.trimmingCharacters(in: .whitespaces).hasPrefix("#EXTM3U") else {
            throw RewriteError.invalidPlaylistHeader
        }

        var hasMasterTag = false
        var hasMediaTag = false
        for rawLine in rawLines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-PART:") || line.hasPrefix("#EXT-X-PRELOAD-HINT:") {
                throw RewriteError.unsupportedLowLatencyPlaylist
            }
            if line.hasPrefix("#EXT-X-STREAM-INF:") || line.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:") {
                hasMasterTag = true
            } else if line.hasPrefix("#EXTINF:") || line.hasPrefix("#EXT-X-TARGETDURATION:") {
                hasMediaTag = true
            }
        }

        let kind: PlaylistKind = (hasMasterTag && !hasMediaTag) ? .master : .media
        let proxyPrefix: String = {
            let raw = proxyBaseURL.absoluteString
            return raw.hasSuffix("/") ? String(raw.dropLast()) : raw
        }()

        switch kind {
        case .master:
            return try rewriteMasterPlaylist(
                lines: rawLines,
                baseURL: baseURL,
                proxyPrefix: proxyPrefix,
                validateURL: validateURL
            )
        case .media:
            return try rewriteMediaPlaylist(
                lines: rawLines,
                baseURL: baseURL,
                proxyPrefix: proxyPrefix,
                playlistId: playlistId,
                validateURL: validateURL
            )
        }
    }

    private static func rewriteMasterPlaylist(
        lines: [String],
        baseURL: URL,
        proxyPrefix: String,
        validateURL: ((URL) throws -> Void)?
    ) throws -> RewrittenPlaylist {
        var outLines: [String] = []
        outLines.reserveCapacity(lines.count)
        var variantPlaylists: [AuxiliaryResource] = []
        var auxiliaryResources: [AuxiliaryResource] = []
        var seenVariantIds: Set<String> = []
        var seenAuxIds: Set<String> = []
        var expectingVariantURI = false
        var variantIndex = 0

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                outLines.append("")
                continue
            }

            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                expectingVariantURI = true
                outLines.append(line)
                continue
            }

            if line.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:") || line.hasPrefix("#EXT-X-MEDIA:") {
                let rewritten = try rewriteAttributeListURI(
                    line: line,
                    baseURL: baseURL,
                    validateURL: validateURL,
                    stripByteRange: false
                ) { resolvedURL, _ in
                    let hash = String(sha256Hex(resolvedURL.absoluteString).prefix(16))
                    let subId = "r_\(hash)"
                    if seenVariantIds.insert(subId).inserted {
                        variantPlaylists.append(AuxiliaryResource(
                            id: subId,
                            kind: .subPlaylist,
                            upstreamURL: resolvedURL,
                            byteRange: nil,
                            fileExtension: "m3u8",
                            isPrimaryVideoVariant: false
                        ))
                    }
                    return "\(proxyPrefix)/pl/\(subId).m3u8"
                }
                outLines.append(rewritten)
                continue
            }

            if line.hasPrefix("#EXT-X-SESSION-KEY:") {
                let rewritten = try rewriteKeyTagLine(
                    line: line,
                    baseURL: baseURL,
                    proxyPrefix: proxyPrefix,
                    validateURL: validateURL,
                    seenAuxIds: &seenAuxIds,
                    auxiliaryResources: &auxiliaryResources
                ).rewrittenLine
                outLines.append(rewritten)
                continue
            }

            if line.hasPrefix("#") {
                outLines.append(line)
                continue
            }

            if expectingVariantURI {
                expectingVariantURI = false
                let resolved = try resolveAndValidate(line, relativeTo: baseURL, validateURL: validateURL)
                let hash = String(sha256Hex(resolved.absoluteString).prefix(12))
                let variantId = "v\(variantIndex)_\(hash)"
                variantIndex += 1
                if seenVariantIds.insert(variantId).inserted {
                    variantPlaylists.append(AuxiliaryResource(
                        id: variantId,
                        kind: .subPlaylist,
                        upstreamURL: resolved,
                        byteRange: nil,
                        fileExtension: "m3u8",
                        isPrimaryVideoVariant: true
                    ))
                }
                outLines.append("\(proxyPrefix)/pl/\(variantId).m3u8")
                continue
            }

            outLines.append(line)
        }

        return RewrittenPlaylist(
            kind: .master,
            rewrittenText: outLines.joined(separator: "\n"),
            baseURL: baseURL,
            timeline: nil,
            variantPlaylists: variantPlaylists,
            auxiliaryResources: auxiliaryResources
        )
    }

    private static func rewriteMediaPlaylist(
        lines: [String],
        baseURL: URL,
        proxyPrefix: String,
        playlistId: String,
        validateURL: ((URL) throws -> Void)?
    ) throws -> RewrittenPlaylist {
        var outLines: [String] = []
        outLines.reserveCapacity(lines.count)
        var segments: [ParkHLSSegmentTimeline.SegmentEntry] = []
        var auxiliaryResources: [AuxiliaryResource] = []
        var seenAuxIds: Set<String> = []

        var cumulativeSeconds: Double = 0
        var isVOD = false
        var targetDuration: Double = 6.0
        var mediaSequence = 0

        var pendingDuration: Double?
        var pendingByteRangeRaw: String?
        var lastByteRangeEndByURI: [URL: Int64] = [:]

        var activeInitMapURL: URL?
        var activeInitMapByteRange: ByteRangeSpec?
        var activeInitMapCacheKey: String?
        var activeKeyEncrypted = false

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                outLines.append("")
                continue
            }

            if line.hasPrefix("#EXT-X-TARGETDURATION:") {
                let raw = String(line.dropFirst("#EXT-X-TARGETDURATION:".count)).trimmingCharacters(in: .whitespaces)
                if let parsed = Double(raw), parsed.isFinite, parsed > 0 {
                    targetDuration = parsed
                }
                outLines.append(line)
                continue
            }

            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                let raw = String(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)).trimmingCharacters(in: .whitespaces)
                if let parsed = Int(raw) {
                    mediaSequence = parsed
                }
                outLines.append(line)
                continue
            }

            if line == "#EXT-X-ENDLIST" || line.hasPrefix("#EXT-X-ENDLIST:") {
                isVOD = true
                outLines.append(line)
                continue
            }

            if line.hasPrefix("#EXT-X-PLAYLIST-TYPE:") {
                let raw = String(line.dropFirst("#EXT-X-PLAYLIST-TYPE:".count))
                    .trimmingCharacters(in: .whitespaces)
                    .uppercased()
                if raw == "VOD" {
                    isVOD = true
                }
                outLines.append(line)
                continue
            }

            if line.hasPrefix("#EXT-X-MAP:") {
                let rewritten = try rewriteAttributeListURI(
                    line: line,
                    baseURL: baseURL,
                    validateURL: validateURL,
                    stripByteRange: true
                ) { resolvedURL, parsedByteRange in
                    let ext = sanitizeMediaExtension(from: resolvedURL, fallback: "mp4")
                    let mapCacheKey = segmentCacheKey(url: resolvedURL, byteRange: parsedByteRange)
                    let mapId = "m_\(String(mapCacheKey.prefix(16)))"
                    if seenAuxIds.insert(mapId).inserted {
                        auxiliaryResources.append(AuxiliaryResource(
                            id: mapId,
                            kind: .initMap,
                            upstreamURL: resolvedURL,
                            byteRange: parsedByteRange,
                            fileExtension: ext,
                            isPrimaryVideoVariant: false
                        ))
                    }
                    activeInitMapURL = resolvedURL
                    activeInitMapByteRange = parsedByteRange
                    activeInitMapCacheKey = mapCacheKey
                    return "\(proxyPrefix)/map/\(mapId).\(ext)"
                }
                outLines.append(rewritten)
                continue
            }

            if line.hasPrefix("#EXT-X-KEY:") {
                let keyOutcome = try rewriteKeyTagLine(
                    line: line,
                    baseURL: baseURL,
                    proxyPrefix: proxyPrefix,
                    validateURL: validateURL,
                    seenAuxIds: &seenAuxIds,
                    auxiliaryResources: &auxiliaryResources
                )
                activeKeyEncrypted = keyOutcome.isEncrypted
                outLines.append(keyOutcome.rewrittenLine)
                continue
            }

            if line.hasPrefix("#EXTINF:") {
                let payload = String(line.dropFirst("#EXTINF:".count))
                let durationToken: String
                if let comma = payload.firstIndex(of: ",") {
                    durationToken = String(payload[..<comma]).trimmingCharacters(in: .whitespaces)
                } else {
                    durationToken = payload.trimmingCharacters(in: .whitespaces)
                }
                if let parsed = Double(durationToken), parsed.isFinite, parsed >= 0 {
                    pendingDuration = parsed
                } else {
                    pendingDuration = 0
                }
                outLines.append(line)
                continue
            }

            if line.hasPrefix("#EXT-X-BYTERANGE:") {
                // Capture byte range and omit from rewritten playlist because the proxied
                // segment URL serves the exact sliced sub-range directly.
                pendingByteRangeRaw = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
                    .trimmingCharacters(in: .whitespaces)
                continue
            }

            if line.hasPrefix("#") {
                outLines.append(line)
                continue
            }

            // Media segment URI line
            let resolved = try resolveAndValidate(line, relativeTo: baseURL, validateURL: validateURL)

            let resolvedByteRange: ByteRangeSpec?
            if let rawBR = pendingByteRangeRaw {
                let fallbackOffset = lastByteRangeEndByURI[resolved] ?? 0
                let parsed = try parseHLSByteRangeValue(rawBR, defaultOffset: fallbackOffset)
                lastByteRangeEndByURI[resolved] = parsed.upperBoundExclusive
                resolvedByteRange = parsed
            } else {
                resolvedByteRange = nil
            }

            let segIndex = segments.count
            let duration = pendingDuration ?? 0
            let fallbackExt = activeInitMapURL != nil ? "m4s" : "ts"
            let segExt = sanitizeMediaExtension(from: resolved, fallback: fallbackExt)
            let cacheKey = segmentCacheKey(url: resolved, byteRange: resolvedByteRange)

            segments.append(ParkHLSSegmentTimeline.SegmentEntry(
                index: segIndex,
                upstreamURL: resolved,
                startSeconds: cumulativeSeconds,
                durationSeconds: duration,
                byteRange: resolvedByteRange,
                fileExtension: segExt,
                cacheKey: cacheKey,
                initMapURL: activeInitMapURL,
                initMapByteRange: activeInitMapByteRange,
                initMapCacheKey: activeInitMapCacheKey,
                isEncrypted: activeKeyEncrypted
            ))

            cumulativeSeconds += duration
            pendingDuration = nil
            pendingByteRangeRaw = nil

            outLines.append("\(proxyPrefix)/seg/\(playlistId)/\(segIndex).\(segExt)")
        }

        let timeline = ParkHLSSegmentTimeline(
            segments: segments,
            totalDuration: cumulativeSeconds,
            isVOD: isVOD,
            targetDuration: targetDuration,
            mediaSequence: mediaSequence
        )

        return RewrittenPlaylist(
            kind: .media,
            rewrittenText: outLines.joined(separator: "\n"),
            baseURL: baseURL,
            timeline: timeline,
            variantPlaylists: [],
            auxiliaryResources: auxiliaryResources
        )
    }

    // MARK: - HTTP Request & Range Parsing (Pure & Testable)

    static func parseHTTPRequest(_ headerData: Data) -> ParkHLSHTTPRequest? {
        guard !headerData.isEmpty else { return nil }
        let raw = String(data: headerData, encoding: .utf8)
            ?? String(data: headerData, encoding: .isoLatin1)
        guard let raw else { return nil }

        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        guard let requestLine = lines.first(where: { !$0.isEmpty }) else { return nil }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let httpVersion = parts.count >= 3 ? String(parts[2]).uppercased() : "HTTP/1.1"
        guard rawTarget.hasPrefix("/") else { return nil }

        let pathOnly: String = {
            if let qIdx = rawTarget.firstIndex(of: "?") {
                return String(rawTarget[..<qIdx])
            }
            if let fIdx = rawTarget.firstIndex(of: "#") {
                return String(rawTarget[..<fIdx])
            }
            return rawTarget
        }()

        var headers: [String: String] = [:]
        var passedRequestLine = false
        for line in lines {
            if !passedRequestLine {
                if !line.isEmpty { passedRequestLine = true }
                continue
            }
            guard !line.isEmpty, let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            let val = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if !key.isEmpty {
                headers[key] = val
            }
        }

        return ParkHLSHTTPRequest(
            method: method,
            rawTarget: rawTarget,
            path: pathOnly,
            httpVersion: httpVersion,
            headers: headers
        )
    }

    /// Parses RFC 7233 single byte range headers (`bytes=A-B`, `bytes=A-`, `bytes=-N`).
    static func parseByteRangeHeader(_ header: String?, totalLength: Int64) -> ParkHLSHTTPByteRangeResult {
        guard let rawHeader = header?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHeader.isEmpty else {
            return .full
        }
        guard rawHeader.lowercased().hasPrefix("bytes=") else {
            return .full
        }
        let spec = String(rawHeader.dropFirst("bytes=".count)).trimmingCharacters(in: .whitespaces)
        guard !spec.isEmpty else { return .unsatisfiable }
        // Multi-range requests are rare for HLS segments; per RFC 7233 returning full 200 is valid.
        if spec.contains(",") {
            return .full
        }
        guard let dash = spec.firstIndex(of: "-") else {
            return .unsatisfiable
        }
        guard totalLength > 0 else {
            return .unsatisfiable
        }

        let startToken = String(spec[..<dash]).trimmingCharacters(in: .whitespaces)
        let endToken = String(spec[spec.index(after: dash)...]).trimmingCharacters(in: .whitespaces)

        if startToken.isEmpty {
            // Suffix range: bytes=-N
            guard let suffix = Int64(endToken), suffix > 0 else { return .unsatisfiable }
            let start = max(0, totalLength - suffix)
            return .partial(start: start, end: totalLength - 1)
        }

        guard let start = Int64(startToken), start >= 0, start < totalLength else {
            return .unsatisfiable
        }

        if endToken.isEmpty {
            // Open-ended range: bytes=N-
            return .partial(start: start, end: totalLength - 1)
        }

        guard let rawEnd = Int64(endToken), rawEnd >= start else {
            return .unsatisfiable
        }
        return .partial(start: start, end: min(rawEnd, totalLength - 1))
    }

    // MARK: - Private Tag & Attribute Helpers

    private static func stripBOM(_ text: String) -> String {
        if text.hasPrefix("\u{FEFF}") {
            return String(text.dropFirst())
        }
        return text
    }

    private static func resolveAndValidate(
        _ rawURI: String,
        relativeTo baseURL: URL,
        validateURL: ((URL) throws -> Void)?
    ) throws -> URL {
        guard let resolved = resolveURL(rawURI, relativeTo: baseURL) else {
            throw RewriteError.invalidURI(rawURI)
        }
        guard let scheme = resolved.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw RewriteError.unsafeURL(resolved.absoluteString)
        }
        if let validateURL {
            try validateURL(resolved)
        }
        return resolved
    }

    private static func parseHLSByteRangeValue(_ raw: String, defaultOffset: Int64) throws -> ByteRangeSpec {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        guard let lenStr = parts.first, let length = Int64(lenStr), length > 0 else {
            throw RewriteError.invalidByteRange(raw)
        }
        let offset: Int64
        if parts.count == 2 {
            guard let parsedOffset = Int64(parts[1]), parsedOffset >= 0 else {
                throw RewriteError.invalidByteRange(raw)
            }
            offset = parsedOffset
        } else {
            offset = max(0, defaultOffset)
        }
        return ByteRangeSpec(length: length, offset: offset)
    }

    private static func splitTagAndAttributes(_ line: String) -> (prefix: String, attributes: [AttributeEntry])? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let prefix = String(line[...colon])
        let body = String(line[line.index(after: colon)...])
        var entries: [AttributeEntry] = []

        var current = ""
        var inQuotes = false
        var prevBackslash = false

        func flushToken(_ token: String) {
            let trimmed = token.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, let eq = trimmed.firstIndex(of: "=") else { return }
            let name = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty {
                entries.append(AttributeEntry(name: name, rawValue: value))
            }
        }

        for ch in body {
            if ch == "\"" && !prevBackslash {
                inQuotes.toggle()
                current.append(ch)
            } else if ch == "," && !inQuotes {
                flushToken(current)
                current.removeAll(keepingCapacity: true)
            } else {
                current.append(ch)
            }
            prevBackslash = (ch == "\\") && !prevBackslash
        }
        flushToken(current)
        return (prefix, entries)
    }

    private static func formatTag(prefix: String, attributes: [AttributeEntry]) -> String {
        let joined = attributes.map { "\($0.name)=\($0.rawValue)" }.joined(separator: ",")
        return prefix + joined
    }

    private static func rewriteAttributeListURI(
        line: String,
        baseURL: URL,
        validateURL: ((URL) throws -> Void)?,
        stripByteRange: Bool,
        makeProxyURI: (URL, ByteRangeSpec?) -> String
    ) throws -> String {
        guard let parsed = splitTagAndAttributes(line) else { return line }
        guard let uriAttr = parsed.attributes.first(where: { $0.upperName == "URI" }) else {
            return line
        }
        let rawURI = uriAttr.unquotedValue
        let resolved = try resolveAndValidate(rawURI, relativeTo: baseURL, validateURL: validateURL)

        var parsedByteRange: ByteRangeSpec?
        if let brAttr = parsed.attributes.first(where: { $0.upperName == "BYTERANGE" }) {
            parsedByteRange = try parseHLSByteRangeValue(brAttr.unquotedValue, defaultOffset: 0)
        }

        let replacementURI = makeProxyURI(resolved, parsedByteRange)
        var outAttrs: [AttributeEntry] = []
        outAttrs.reserveCapacity(parsed.attributes.count)
        for attr in parsed.attributes {
            if attr.upperName == "URI" {
                outAttrs.append(AttributeEntry(name: attr.name, rawValue: "\"\(replacementURI)\""))
            } else if stripByteRange && attr.upperName == "BYTERANGE" {
                continue
            } else {
                outAttrs.append(attr)
            }
        }
        return formatTag(prefix: parsed.prefix, attributes: outAttrs)
    }

    private static func rewriteKeyTagLine(
        line: String,
        baseURL: URL,
        proxyPrefix: String,
        validateURL: ((URL) throws -> Void)?,
        seenAuxIds: inout Set<String>,
        auxiliaryResources: inout [AuxiliaryResource]
    ) throws -> (rewrittenLine: String, isEncrypted: Bool) {
        guard let parsed = splitTagAndAttributes(line) else {
            return (line, false)
        }
        let method = parsed.attributes.first(where: { $0.upperName == "METHOD" })?.unquotedValue.uppercased() ?? "NONE"
        let isEncrypted = method != "NONE"

        guard let uriAttr = parsed.attributes.first(where: { $0.upperName == "URI" }) else {
            return (line, isEncrypted)
        }
        let rawURI = uriAttr.unquotedValue
        let lowerURI = rawURI.lowercased()
        if lowerURI.hasPrefix("data:") || lowerURI.hasPrefix("skd:") {
            return (line, isEncrypted)
        }

        let resolved = try resolveAndValidate(rawURI, relativeTo: baseURL, validateURL: validateURL)
        let keyCacheKey = segmentCacheKey(url: resolved, byteRange: nil)
        let keyId = "k_\(String(keyCacheKey.prefix(16)))"
        if seenAuxIds.insert(keyId).inserted {
            auxiliaryResources.append(AuxiliaryResource(
                id: keyId,
                kind: .key,
                upstreamURL: resolved,
                byteRange: nil,
                fileExtension: "key",
                isPrimaryVideoVariant: false
            ))
        }
        let proxyURI = "\(proxyPrefix)/key/\(keyId)"
        let outAttrs = parsed.attributes.map { attr in
            attr.upperName == "URI"
                ? AttributeEntry(name: attr.name, rawValue: "\"\(proxyURI)\"")
                : attr
        }
        return (formatTag(prefix: parsed.prefix, attributes: outAttrs), isEncrypted)
    }
}

// MARK: - Internal HTTP Response & Loopback Server (`NWListener` on 127.0.0.1)

private struct ParkHLSHTTPResponse: Sendable {
    let statusCode: Int
    let reasonPhrase: String
    let contentType: String
    let body: Data
    let contentLengthOverride: Int64?
    let contentRangeHeader: String?
    let allowKeepAlive: Bool

    init(
        statusCode: Int,
        reasonPhrase: String,
        contentType: String = "application/octet-stream",
        body: Data = Data(),
        contentLengthOverride: Int64? = nil,
        contentRangeHeader: String? = nil,
        allowKeepAlive: Bool = true
    ) {
        self.statusCode = statusCode
        self.reasonPhrase = reasonPhrase
        self.contentType = contentType
        self.body = body
        self.contentLengthOverride = contentLengthOverride
        self.contentRangeHeader = contentRangeHeader
        self.allowKeepAlive = allowKeepAlive
    }

    static func error(_ status: Int, _ reason: String, allowKeepAlive: Bool = false) -> ParkHLSHTTPResponse {
        ParkHLSHTTPResponse(
            statusCode: status,
            reasonPhrase: reason,
            contentType: "text/plain; charset=utf-8",
            body: Data(),
            allowKeepAlive: allowKeepAlive
        )
    }

    static func serving(
        data: Data,
        contentType: String,
        rangeHeader: String?,
        isHead: Bool
    ) -> ParkHLSHTTPResponse {
        let totalLength = Int64(data.count)
        switch ParkHLSPlaylistRewriter.parseByteRangeHeader(rangeHeader, totalLength: totalLength) {
        case .full:
            return ParkHLSHTTPResponse(
                statusCode: 200,
                reasonPhrase: "OK",
                contentType: contentType,
                body: isHead ? Data() : data,
                contentLengthOverride: totalLength,
                allowKeepAlive: true
            )
        case .partial(let start, let end):
            let sliceLength = end - start + 1
            let bodySlice: Data
            if isHead {
                bodySlice = Data()
            } else {
                let lower = data.index(data.startIndex, offsetBy: Int(start))
                let upper = data.index(data.startIndex, offsetBy: Int(end + 1))
                bodySlice = Data(data[lower..<upper])
            }
            return ParkHLSHTTPResponse(
                statusCode: 206,
                reasonPhrase: "Partial Content",
                contentType: contentType,
                body: bodySlice,
                contentLengthOverride: sliceLength,
                contentRangeHeader: "bytes \(start)-\(end)/\(totalLength)",
                allowKeepAlive: true
            )
        case .unsatisfiable:
            return ParkHLSHTTPResponse(
                statusCode: 416,
                reasonPhrase: "Range Not Satisfiable",
                contentType: "text/plain; charset=utf-8",
                body: Data(),
                contentLengthOverride: 0,
                contentRangeHeader: "bytes */\(totalLength)",
                allowKeepAlive: true
            )
        }
    }

    func formattedHeaderData(keepAlive: Bool) -> Data {
        let length = contentLengthOverride ?? Int64(body.count)
        var header = "HTTP/1.1 \(statusCode) \(reasonPhrase)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(length)\r\n"
        header += "Accept-Ranges: bytes\r\n"
        if let contentRangeHeader {
            header += "Content-Range: \(contentRangeHeader)\r\n"
        }
        header += "Cache-Control: no-store\r\n"
        if keepAlive {
            header += "Connection: keep-alive\r\n"
            header += "Keep-Alive: timeout=30, max=200\r\n"
        } else {
            header += "Connection: close\r\n"
        }
        header += "\r\n"
        return Data(header.utf8)
    }
}

private final class ParkHLSHTTPConnection: @unchecked Sendable {
    private static let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A])
    private static let maxHeaderBytes = 65_536

    private struct LifecycleState {
        var isClosed = false
        var activeTask: Task<Void, Never>?
    }

    let id: UUID
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let requestHandler: @Sendable (ParkHLSHTTPRequest) async -> ParkHLSHTTPResponse
    private let onClosed: @Sendable (UUID) -> Void
    private let lifecycleLock = OSAllocatedUnfairLock(initialState: LifecycleState())
    private var receiveBuffer = Data()

    init(
        id: UUID,
        connection: NWConnection,
        targetQueue: DispatchQueue,
        requestHandler: @escaping @Sendable (ParkHLSHTTPRequest) async -> ParkHLSHTTPResponse,
        onClosed: @escaping @Sendable (UUID) -> Void
    ) {
        self.id = id
        self.connection = connection
        self.queue = DispatchQueue(
            label: "com.makima.relay.park.hls.conn.\(id.uuidString.prefix(8))",
            qos: .userInitiated,
            target: targetQueue
        )
        self.requestHandler = requestHandler
        self.onClosed = onClosed
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.close()
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.async { [weak self] in
            self?.receiveMore()
        }
    }

    func close() {
        let (didClose, taskToCancel): (Bool, Task<Void, Never>?) = lifecycleLock.withLock { state in
            guard !state.isClosed else { return (false, nil) }
            state.isClosed = true
            let t = state.activeTask
            state.activeTask = nil
            return (true, t)
        }
        guard didClose else { return }
        taskToCancel?.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClosed(id)
    }

    private var isClosed: Bool {
        lifecycleLock.withLock { $0.isClosed }
    }

    private func receiveMore() {
        guard !isClosed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let content, !content.isEmpty {
                self.receiveBuffer.append(content)
            }
            if self.receiveBuffer.count > Self.maxHeaderBytes {
                self.writeAndClose(ParkHLSHTTPResponse.error(431, "Request Header Fields Too Large"))
                return
            }
            if self.tryDispatchBufferedRequest() {
                return
            }
            if isComplete || error != nil {
                self.close()
                return
            }
            self.receiveMore()
        }
    }

    @discardableResult
    private func tryDispatchBufferedRequest() -> Bool {
        guard !isClosed else { return true }
        guard let termRange = receiveBuffer.range(of: Self.headerTerminator) else {
            return false
        }
        let headerData = Data(receiveBuffer[receiveBuffer.startIndex..<termRange.lowerBound])
        receiveBuffer.removeSubrange(receiveBuffer.startIndex..<termRange.upperBound)

        guard let request = ParkHLSPlaylistRewriter.parseHTTPRequest(headerData) else {
            writeAndClose(ParkHLSHTTPResponse.error(400, "Bad Request"))
            return true
        }
        guard request.method == "GET" || request.method == "HEAD" else {
            writeAndClose(ParkHLSHTTPResponse.error(405, "Method Not Allowed"))
            return true
        }

        let handler = self.requestHandler
        let task = Task(priority: .userInitiated) { [weak self] in
            let response = await handler(request)
            guard !Task.isCancelled, let self, !self.isClosed else { return }
            self.queue.async { [weak self] in
                self?.sendResponse(response, for: request)
            }
        }
        lifecycleLock.withLock { state in
            if state.isClosed {
                task.cancel()
            } else {
                state.activeTask = task
            }
        }
        return true
    }

    private func sendResponse(_ response: ParkHLSHTTPResponse, for request: ParkHLSHTTPRequest) {
        guard !isClosed else { return }
        lifecycleLock.withLock { $0.activeTask = nil }

        let keepAlive = request.shouldKeepAlive && response.allowKeepAlive
        let headerData = response.formattedHeaderData(keepAlive: keepAlive)
        let shouldSendBody = request.method != "HEAD" && !response.body.isEmpty

        let completionBlock: @Sendable (NWError?) -> Void = { [weak self] error in
            guard let self else { return }
            if error != nil || !keepAlive {
                self.close()
            } else {
                self.queue.async { [weak self] in
                    guard let self, !self.isClosed else { return }
                    if !self.tryDispatchBufferedRequest() {
                        self.receiveMore()
                    }
                }
            }
        }

        if !shouldSendBody {
            connection.send(content: headerData, completion: .contentProcessed(completionBlock))
        } else if response.body.count <= 65_536 {
            var combined = Data(capacity: headerData.count + response.body.count)
            combined.append(headerData)
            combined.append(response.body)
            connection.send(content: combined, completion: .contentProcessed(completionBlock))
        } else {
            connection.send(content: headerData, completion: .contentProcessed { _ in })
            connection.send(content: response.body, completion: .contentProcessed(completionBlock))
        }
    }

    private func writeAndClose(_ response: ParkHLSHTTPResponse) {
        let headerData = response.formattedHeaderData(keepAlive: false)
        connection.send(content: headerData, completion: .contentProcessed { [weak self] _ in
            self?.close()
        })
    }
}

/// Sendable box around `NWListener` so closures never capture raw `NWListener` across Swift 6 domains.
private final class ParkHLSSendableListenerBox: @unchecked Sendable {
    let listener: NWListener

    init(_ listener: NWListener) {
        self.listener = listener
    }
}

/// Manages an `NWListener` bound strictly to IPv4 loopback (`127.0.0.1`) on an ephemeral port.
private final class ParkHLSLoopbackServer: @unchecked Sendable {
    private struct State {
        var listenerBox: ParkHLSSendableListenerBox?
        var port: UInt16?
        var connections: [UUID: ParkHLSHTTPConnection] = [:]
        var requestHandler: (@Sendable (ParkHLSHTTPRequest) async -> ParkHLSHTTPResponse)?
    }

    private enum ServerError: Error {
        case bindFailed
        case startupTimeout
    }

    private let listenerQueue = DispatchQueue(
        label: "com.makima.relay.park.hls.listener",
        qos: .userInitiated
    )
    private let connectionPoolQueue = DispatchQueue(
        label: "com.makima.relay.park.hls.connections",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    var currentPort: UInt16? {
        stateLock.withLock { $0.port }
    }

    func ensureStarted(
        handler: @escaping @Sendable (ParkHLSHTTPRequest) async -> ParkHLSHTTPResponse
    ) async throws -> UInt16 {
        if let existingPort = stateLock.withLock({ state -> UInt16? in
            state.requestHandler = handler
            return state.listenerBox != nil ? state.port : nil
        }) {
            return existingPort
        }

        // Attempt 1: ephemeral port `.any` bound strictly to 127.0.0.1.
        if let boundPort = try? await startListener(on: .any, handler: handler) {
            return boundPort
        }

        // Fallback: probe random high ephemeral ports strictly on 127.0.0.1.
        for _ in 0..<6 {
            let randomPortNum = UInt16.random(in: 49_152...65_000)
            guard let nwPort = NWEndpoint.Port(rawValue: randomPortNum) else { continue }
            if let boundPort = try? await startListener(on: nwPort, handler: handler) {
                return boundPort
            }
        }
        throw ServerError.bindFailed
    }

    func stopAllConnections() {
        let active = stateLock.withLock { state -> [ParkHLSHTTPConnection] in
            let list = Array(state.connections.values)
            state.connections.removeAll()
            return list
        }
        for conn in active {
            conn.close()
        }
    }

    func shutdown() {
        let (listenerBox, active) = stateLock.withLock { state -> (ParkHLSSendableListenerBox?, [ParkHLSHTTPConnection]) in
            let l = state.listenerBox
            let list = Array(state.connections.values)
            state.listenerBox = nil
            state.port = nil
            state.connections.removeAll()
            state.requestHandler = nil
            return (l, list)
        }
        listenerBox?.listener.stateUpdateHandler = nil
        listenerBox?.listener.newConnectionHandler = nil
        listenerBox?.listener.cancel()
        for conn in active {
            conn.close()
        }
    }

    private func startListener(
        on requestedPort: NWEndpoint.Port,
        handler: @escaping @Sendable (ParkHLSHTTPRequest) async -> ParkHLSHTTPResponse
    ) async throws -> UInt16 {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 15

        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.allowLocalEndpointReuse = true
        // Strictly bind IPv4 loopback 127.0.0.1 ONLY — NEVER 0.0.0.0!
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: requestedPort
        )

        let listenerBox = ParkHLSSendableListenerBox(try NWListener(using: parameters))

        let startupContinuation = OSAllocatedUnfairLock<CheckedContinuation<UInt16, Error>?>(initialState: nil)
        let timeoutTask = Task {
            try? await Task.sleep(for: .seconds(3))
            let pending = startupContinuation.withLock { cont -> CheckedContinuation<UInt16, Error>? in
                let existing = cont
                cont = nil
                return existing
            }
            if let pending {
                listenerBox.listener.stateUpdateHandler = nil
                listenerBox.listener.newConnectionHandler = nil
                listenerBox.listener.cancel()
                pending.resume(throwing: ServerError.startupTimeout)
            }
        }
        defer { timeoutTask.cancel() }

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            startupContinuation.withLock { $0 = cont }

            listenerBox.listener.newConnectionHandler = { [weak self] nwConnection in
                self?.acceptConnection(nwConnection)
            }

            listenerBox.listener.stateUpdateHandler = { [weak self, weak listenerBox] state in
                switch state {
                case .ready:
                    let resolvedPort = listenerBox?.listener.port?.rawValue ?? 0
                    let pending = startupContinuation.withLock { c -> CheckedContinuation<UInt16, Error>? in
                        let existing = c
                        c = nil
                        return existing
                    }
                    if let pending {
                        if resolvedPort > 0 {
                            pending.resume(returning: resolvedPort)
                        } else {
                            listenerBox?.listener.stateUpdateHandler = nil
                            listenerBox?.listener.newConnectionHandler = nil
                            listenerBox?.listener.cancel()
                            pending.resume(throwing: ServerError.bindFailed)
                        }
                    }
                case .failed(let error):
                    let pending = startupContinuation.withLock { c -> CheckedContinuation<UInt16, Error>? in
                        let existing = c
                        c = nil
                        return existing
                    }
                    if let pending {
                        listenerBox?.listener.stateUpdateHandler = nil
                        listenerBox?.listener.newConnectionHandler = nil
                        listenerBox?.listener.cancel()
                        pending.resume(throwing: error)
                    } else if let self, let box = listenerBox {
                        // Listener failed later (e.g. after background suspension): clear so next session restarts cleanly.
                        self.stateLock.withLock { s in
                            if s.listenerBox === box {
                                s.listenerBox = nil
                                s.port = nil
                            }
                        }
                    }
                case .cancelled:
                    let pending = startupContinuation.withLock { c -> CheckedContinuation<UInt16, Error>? in
                        let existing = c
                        c = nil
                        return existing
                    }
                    pending?.resume(throwing: CancellationError())
                default:
                    break
                }
            }

            listenerBox.listener.start(queue: listenerQueue)
        }

        // Install the active listener (tearing down any racing older listener).
        let replacedBox = stateLock.withLock { state -> ParkHLSSendableListenerBox? in
            let prev = state.listenerBox
            state.listenerBox = listenerBox
            state.port = boundPort
            state.requestHandler = handler
            return prev
        }
        if let replacedBox, replacedBox !== listenerBox {
            replacedBox.listener.stateUpdateHandler = nil
            replacedBox.listener.newConnectionHandler = nil
            replacedBox.listener.cancel()
        }
        return boundPort
    }

    private func acceptConnection(_ nwConnection: NWConnection) {
        // Belt-and-suspenders defense: reject any non-loopback peer immediately.
        guard Self.isLoopbackConnection(nwConnection) else {
            nwConnection.cancel()
            return
        }

        let handler = stateLock.withLock { $0.requestHandler }
        guard let handler else {
            nwConnection.cancel()
            return
        }

        let connId = UUID()
        let wrapped = ParkHLSHTTPConnection(
            id: connId,
            connection: nwConnection,
            targetQueue: connectionPoolQueue,
            requestHandler: handler,
            onClosed: { [weak self] closedId in
                self?.stateLock.withLock { state in
                    state.connections.removeValue(forKey: closedId)
                }
            }
        )
        stateLock.withLock { state in
            state.connections[connId] = wrapped
        }
        wrapped.start()
    }

    private static func isLoopbackConnection(_ connection: NWConnection) -> Bool {
        switch connection.endpoint {
        case .hostPort(let host, _):
            switch host {
            case .ipv4(let addr):
                return addr == .loopback
            case .ipv6(let addr):
                return addr == .loopback || addr.asIPv4 == .loopback
            case .name(let name, _):
                let lower = name.lowercased()
                return lower == "127.0.0.1" || lower == "localhost" || lower == "::1"
            @unknown default:
                return false
            }
        default:
            return false
        }
    }
}

// MARK: - Redirect-Guarded URLSession Delegate

private final class ParkHLSRedirectGuardDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let validateURL: @Sendable (URL) throws -> Void

    init(validateURL: @escaping @Sendable (URL) throws -> Void) {
        self.validateURL = validateURL
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url,
              (try? validateURL(nextURL)) != nil else {
            completionHandler(nil)
            return
        }
        if let prevScheme = response.url?.scheme?.lowercased(),
           prevScheme == "https",
           nextURL.scheme?.lowercased() != "https" {
            completionHandler(nil)
            return
        }
        var sanitized = request
        if response.url?.host?.lowercased() != nextURL.host?.lowercased() {
            sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(sanitized)
    }
}

// MARK: - RAM Hot Ring Cache

private struct ParkHLSRamCache: Sendable {
    struct Entry: Sendable {
        let data: Data
        let contentType: String
        var lastAccessTick: UInt64
    }

    private var entries: [String: Entry] = [:]
    private var tick: UInt64 = 0
    private(set) var totalBytes: Int = 0
    let byteLimit: Int

    init(byteLimit: Int) {
        self.byteLimit = max(1024 * 1024, byteLimit)
    }

    var count: Int { entries.count }

    mutating func get(_ key: String) -> (data: Data, contentType: String)? {
        guard var entry = entries[key] else { return nil }
        tick &+= 1
        entry.lastAccessTick = tick
        entries[key] = entry
        return (entry.data, entry.contentType)
    }

    func contains(_ key: String) -> Bool {
        entries[key] != nil
    }

    mutating func set(_ data: Data, contentType: String, forKey key: String) {
        guard data.count <= byteLimit else { return }
        if let existing = entries.removeValue(forKey: key) {
            totalBytes -= existing.data.count
        }
        tick &+= 1
        entries[key] = Entry(data: data, contentType: contentType, lastAccessTick: tick)
        totalBytes += data.count

        while totalBytes > byteLimit, !entries.isEmpty {
            var oldestKey: String?
            var oldestTick = UInt64.max
            for (k, v) in entries where v.lastAccessTick < oldestTick {
                oldestTick = v.lastAccessTick
                oldestKey = k
            }
            guard let evictKey = oldestKey, let removed = entries.removeValue(forKey: evictKey) else {
                break
            }
            totalBytes -= removed.data.count
        }
    }

    mutating func removeAll() {
        entries.removeAll()
        totalBytes = 0
    }
}

// MARK: - Notification Token Box

private struct ParkHLSObserverTokenBox: @unchecked Sendable {
    let token: NSObjectProtocol
}

// MARK: - Active Timeline Lock Snapshot (For Synchronous Scrub Thumbnail Lookup)

private struct ParkHLSActiveTimelineSnapshot: Sendable {
    let sessionNonce: String
    let timeline: ParkHLSSegmentTimeline
    let diskDirectory: URL
}

// MARK: - ParkHLSCacheProxy Actor

/// Localhost-only (`127.0.0.1`) concurrent HLS (`.m3u8`) prefetch & RAM/disk cache proxy for Park.
///
/// Key guarantees:
/// - Loopback-only `NWListener` on `127.0.0.1` + per-session 128-bit random hex path nonce (`/s/<nonce>/...`).
/// - Enforces `ParkNetworkSecurity.validatePublicURL` on every upstream playlist, variant, map, key, and segment URL
///   plus every HTTP redirect hop, while blocking recursive requests to the proxy's own loopback port.
/// - 128 MB hot RAM ring cache + 1.5 GiB persistent disk LRU cache under `Caches/ParkHLSCache`.
/// - Aggressive 6-way concurrent playhead prefetch (`k..k+12`, wider 20-segment sliding window), immediate
///   obsolete prefetch cancellation on seek, coalesced in-flight request deduplication, and idle background
///   eager full-episode filling for instant 0ms scrubbing.
/// - Exposes synchronous `cachedSegmentFileURL(atSeconds:)` backed by `#EXTINF` cumulative timestamps
///   so scrub bars / `FrameExtractor` can extract preview frames directly from local cached files with zero network cost.
actor ParkHLSCacheProxy {
    static let shared = ParkHLSCacheProxy()
    static let cacheDirectoryName = "ParkHLSCache"

    private enum UpstreamError: Error {
        case httpStatus(Int)
        case payloadTooLarge
        case securityBlocked
        case invalidResponse
    }

    private struct PlaylistRecord {
        let id: String
        let upstreamURL: URL
        let isPrimaryVideoVariant: Bool
        var rewrittenText: String?
        var timeline: ParkHLSSegmentTimeline?
        var lastPlayheadIndex: Int
    }

    private struct SessionState {
        let nonce: String
        let initialURL: URL
        let initialHost: String
        let sourceKey: String
        let headers: [String: String]
        let proxyBaseURL: URL
        var playlists: [String: PlaylistRecord] = [:]
        var auxiliaryResources: [String: ParkHLSPlaylistRewriter.AuxiliaryResource] = [:]
        var activeMediaPlaylistId: String?
        var failedPrefetchKeys: Set<String> = []
    }

    private struct FetchedPayload: Sendable {
        let data: Data
        let contentType: String
    }

    private final class InFlightFetch {
        let id = UUID()
        let cacheKey: String
        let sessionNonce: String
        let playlistId: String
        let segmentIndex: Int?
        var isBackgroundFill: Bool
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<FetchedPayload, Error>] = [:]

        init(
            cacheKey: String,
            sessionNonce: String,
            playlistId: String,
            segmentIndex: Int?,
            isBackgroundFill: Bool
        ) {
            self.cacheKey = cacheKey
            self.sessionNonce = sessionNonce
            self.playlistId = playlistId
            self.segmentIndex = segmentIndex
            self.isBackgroundFill = isBackgroundFill
        }
    }

    private let configuration: ParkHLSCacheConfiguration
    private let diskDirectory: URL
    private let server = ParkHLSLoopbackServer()
    private let customUpstreamFetcher: ParkHLSUpstreamFetcher?
    private let customURLValidator: (@Sendable (URL, String?) throws -> Void)?

    private let urlSessionLock = OSAllocatedUnfairLock<URLSession?>(initialState: nil)
    private let timelineSnapshotLock = OSAllocatedUnfairLock<ParkHLSActiveTimelineSnapshot?>(initialState: nil)
    private let memoryWarningObserverLock = OSAllocatedUnfairLock<ParkHLSObserverTokenBox?>(initialState: nil)

    private var ramCache: ParkHLSRamCache
    private var activeSession: SessionState?
    private var sessionGeneration: UInt64 = 0
    private var cacheGeneration: UInt64 = 0
    private var inFlight: [String: InFlightFetch] = [:]
    private var knownCachedDiskKeys: Set<String> = []
    private var pendingDiskWriteKeys: Set<String> = []
    private var bytesWrittenSincePrune: Int64 = 0
    private var writesSincePrune: Int = 0
    private var isPruningDisk = false
    private var rateLimitBackoffUntil: Date = .distantPast

    init(
        configuration: ParkHLSCacheConfiguration = .default,
        customCacheDirectory: URL? = nil,
        upstreamFetcher: ParkHLSUpstreamFetcher? = nil,
        urlValidator: (@Sendable (URL, String?) throws -> Void)? = nil
    ) {
        self.configuration = configuration
        self.customUpstreamFetcher = upstreamFetcher
        self.customURLValidator = urlValidator
        self.ramCache = ParkHLSRamCache(byteLimit: configuration.ramByteLimit)

        if let customCacheDirectory {
            self.diskDirectory = customCacheDirectory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.diskDirectory = caches.appendingPathComponent(Self.cacheDirectoryName, isDirectory: true)
        }
        ParkStorageProtection.ensureProtectedDirectory(self.diskDirectory)

        // Trim RAM cache automatically on iOS memory warnings while preserving the persistent disk cache.
        let token = NotificationCenter.default.addObserver(
            forName: Notification.Name("UIApplicationDidReceiveMemoryWarningNotification"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task { await self.clearMemoryCache() }
        }
        let tokenBox = ParkHLSObserverTokenBox(token: token)
        self.memoryWarningObserverLock.withLock { $0 = tokenBox }
    }

    deinit {
        if let box = memoryWarningObserverLock.withLock({ current -> ParkHLSObserverTokenBox? in
            let existing = current
            current = nil
            return existing
        }) {
            NotificationCenter.default.removeObserver(box.token)
        }
        server.shutdown()
        if let session = urlSessionLock.withLock({ current -> URLSession? in
            let existing = current
            current = nil
            return existing
        }) {
            session.finishTasksAndInvalidate()
        }
    }

    // MARK: - Cache Coordinator Registration & Helpers

    @MainActor
    static func registerWithCacheCoordinator() {
        SharedCacheCoordinator.shared.register(
            id: "park.hls",
            usageBytes: { await ParkHLSCacheProxy.shared.diskUsageBytes() },
            clear: { await ParkHLSCacheProxy.shared.clearDiskCache() }
        )
    }

    /// Returns `true` when `url` points to this local HLS loopback proxy (`/s/<nonce>/...`).
    nonisolated static func isProxiedURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "http"
            && url.host == "127.0.0.1"
            && url.path.hasPrefix("/s/")
    }

    /// Synchronous snapshot of the currently active media playlist timeline (if loaded).
    nonisolated var activeTimeline: ParkHLSSegmentTimeline? {
        timelineSnapshotLock.withLock { $0?.timeline }
    }

    /// Resolves a playback timestamp (in seconds) to a locally cached segment file on disk and the
    /// local offset within that segment so scrub preview / `FrameExtractor` can decode frames with zero network I/O.
    ///
    /// - Parameters:
    ///   - seconds: Target timeline position in seconds.
    ///   - includeEncrypted: When `false` (default), returns `nil` for `#EXT-X-KEY` encrypted segments because
    ///     raw ciphertext `.ts`/`.m4s` files cannot be decoded directly without decryption.
    /// - Returns: `(url, localOffset)` when the segment is already cached on disk, otherwise `nil`.
    nonisolated func cachedSegmentFileURL(
        atSeconds seconds: Double,
        includeEncrypted: Bool = false
    ) -> (url: URL, localOffset: Double)? {
        guard let snapshot = timelineSnapshotLock.withLock({ $0 }),
              let location = snapshot.timeline.segment(atSeconds: seconds) else {
            return nil
        }
        let seg = location.segment
        if seg.isEncrypted && !includeEncrypted {
            return nil
        }

        let segURL = Self.diskFileURL(
            in: snapshot.diskDirectory,
            cacheKey: seg.cacheKey,
            fileExtension: seg.fileExtension
        )
        let fm = FileManager.default
        guard Self.isNonEmptyFile(at: segURL, fileManager: fm) else {
            return nil
        }

        // For unencrypted fMP4 segments that depend on an `#EXT-X-MAP` init segment,
        // lazily materialize a standalone `<cacheKey>.preview.mp4` (initMap + m4s) so
        // `AVURLAsset` / `FrameExtractor` can decode local keyframes cleanly.
        if let initMapCacheKey = seg.initMapCacheKey, !seg.isEncrypted {
            let initExt = seg.initMapURL.map {
                ParkHLSPlaylistRewriter.sanitizeMediaExtension(from: $0, fallback: "mp4")
            } ?? "mp4"
            let initURL = Self.diskFileURL(
                in: snapshot.diskDirectory,
                cacheKey: initMapCacheKey,
                fileExtension: initExt
            )
            guard Self.isNonEmptyFile(at: initURL, fileManager: fm) else {
                return nil
            }
            let previewURL = snapshot.diskDirectory.appendingPathComponent("\(seg.cacheKey).preview.mp4")
            if Self.isNonEmptyFile(at: previewURL, fileManager: fm) {
                return (url: previewURL, localOffset: location.localOffset)
            }
            if let initBytes = try? Data(contentsOf: initURL),
               let segBytes = try? Data(contentsOf: segURL),
               !initBytes.isEmpty,
               !segBytes.isEmpty {
                var combined = Data(capacity: initBytes.count + segBytes.count)
                combined.append(initBytes)
                combined.append(segBytes)
                let tmp = snapshot.diskDirectory.appendingPathComponent(".tmp-prev-\(UUID().uuidString).part")
                if (try? combined.write(to: tmp, options: [.atomic])) != nil {
                    Self.promoteTempFile(tmp, to: previewURL, directory: snapshot.diskDirectory)
                    if Self.isNonEmptyFile(at: previewURL, fileManager: fm) {
                        return (url: previewURL, localOffset: location.localOffset)
                    }
                }
            }
            return nil
        }

        return (url: segURL, localOffset: location.localOffset)
    }

    // MARK: - Stream Registration & Lifecycle

    /// Registers an HLS (`.m3u8`) stream with the local concurrent prefetch & cache proxy.
    ///
    /// Transparently falls back to returning the original `url` whenever:
    /// - `url` is not HLS (unless `isHLS == true` is passed and upstream returns valid `#EXTM3U`),
    /// - `url` or any rewritten playlist URI fails `ParkNetworkSecurity.validatePublicURL`,
    /// - the playlist fails to fetch/parse or uses unsupported LL-HLS blocking reload tags, or
    /// - the loopback `NWListener` cannot bind on `127.0.0.1`.
    func registerStream(
        url: URL,
        headers: [String: String] = [:],
        sourceKey: String = "_default",
        isHLS: Bool? = nil
    ) async -> URL {
        // Explicit non-HLS hint or URL doesn't look like HLS -> immediate zero-cost passthrough.
        if isHLS == false {
            return url
        }
        if isHLS == nil && !ParkHLSPlaylistRewriter.looksLikeHLSURL(url) {
            return url
        }

        // Reject unsafe initial URLs immediately.
        do {
            try validateUpstreamURL(url, sourceKey: sourceKey)
        } catch {
            return url
        }

        // Bump generation and tear down previous session tasks before fetching the new playlist.
        sessionGeneration &+= 1
        let myGen = sessionGeneration
        cancelAllSessionWork(clearTimeline: true)

        // Ensure 127.0.0.1 loopback listener is active.
        let port: UInt16
        do {
            port = try await server.ensureStarted { [weak self] request in
                guard let self else {
                    return ParkHLSHTTPResponse.error(503, "Service Unavailable")
                }
                return await self.handleHTTPRequest(request)
            }
        } catch {
            return url
        }

        guard sessionGeneration == myGen, !Task.isCancelled else {
            return url
        }

        let nonce = ParkHLSPlaylistRewriter.generateSessionNonceHex()
        guard let proxyBaseURL = URL(string: "http://127.0.0.1:\(port)/s/\(nonce)") else {
            return url
        }

        // Fetch initial playlist with full redirect & security checks.
        let initialHost = ParkNetworkSecurity.normalizeHost(url.host ?? "")
        let effectiveHeaders = await buildUpstreamHeaders(
            baseHeaders: headers,
            targetURL: url,
            initialHost: initialHost,
            sourceKey: sourceKey
        )

        let playlistResponse: ParkHLSUpstreamResponse
        do {
            playlistResponse = try await fetchUpstream(
                url: url,
                headers: effectiveHeaders,
                byteRange: nil,
                timeout: configuration.playlistTimeoutSeconds,
                maxBytes: configuration.maxPlaylistBytes,
                sourceKey: sourceKey
            )
        } catch {
            return url
        }

        guard sessionGeneration == myGen, !Task.isCancelled else {
            return url
        }
        guard (200..<300).contains(playlistResponse.statusCode) else {
            return url
        }

        let playlistText = ParkNetwork.decodeHTTPText(data: playlistResponse.data, response: nil)
        guard ParkHLSPlaylistRewriter.isValidM3U8Content(playlistText) else {
            return url
        }

        let entryPlaylistId = "p0"
        let rewritten: ParkHLSPlaylistRewriter.RewrittenPlaylist
        do {
            rewritten = try ParkHLSPlaylistRewriter.rewrite(
                playlistText: playlistText,
                baseURL: playlistResponse.finalURL,
                proxyBaseURL: proxyBaseURL,
                playlistId: entryPlaylistId,
                validateURL: { [self] candidate in
                    try self.validateUpstreamURL(candidate, sourceKey: sourceKey)
                }
            )
        } catch {
            return url
        }

        guard sessionGeneration == myGen, !Task.isCancelled else {
            return url
        }

        var session = SessionState(
            nonce: nonce,
            initialURL: playlistResponse.finalURL,
            initialHost: ParkNetworkSecurity.normalizeHost(playlistResponse.finalURL.host ?? initialHost),
            sourceKey: sourceKey,
            headers: headers,
            proxyBaseURL: proxyBaseURL
        )

        for aux in rewritten.auxiliaryResources {
            session.auxiliaryResources[aux.id] = aux
        }

        switch rewritten.kind {
        case .master:
            session.playlists["master"] = PlaylistRecord(
                id: "master",
                upstreamURL: playlistResponse.finalURL,
                isPrimaryVideoVariant: false,
                rewrittenText: rewritten.rewrittenText,
                timeline: nil,
                lastPlayheadIndex: 0
            )
            for variant in rewritten.variantPlaylists {
                session.playlists[variant.id] = PlaylistRecord(
                    id: variant.id,
                    upstreamURL: variant.upstreamURL,
                    isPrimaryVideoVariant: variant.isPrimaryVideoVariant,
                    rewrittenText: nil,
                    timeline: nil,
                    lastPlayheadIndex: 0
                )
            }
            activeSession = session
            guard let masterProxyURL = URL(string: "\(proxyBaseURL.absoluteString)/pl/master.m3u8") else {
                return url
            }
            return masterProxyURL

        case .media:
            session.playlists[entryPlaylistId] = PlaylistRecord(
                id: entryPlaylistId,
                upstreamURL: playlistResponse.finalURL,
                isPrimaryVideoVariant: true,
                rewrittenText: rewritten.rewrittenText,
                timeline: rewritten.timeline,
                lastPlayheadIndex: 0
            )
            session.activeMediaPlaylistId = entryPlaylistId
            activeSession = session
            if let timeline = rewritten.timeline {
                publishActiveTimeline(timeline, nonce: nonce)
            }
            // Immediately prewarm init maps, keys, and first segments before AVPlayer parses the playlist!
            prewarmMediaPlaylistStartup(playlistId: entryPlaylistId)

            guard let mediaProxyURL = URL(string: "\(proxyBaseURL.absoluteString)/pl/\(entryPlaylistId).m3u8") else {
                return url
            }
            return mediaProxyURL
        }
    }

    /// Stops the active playback session and cancels all prefetch/background downloads while keeping
    /// the local listener warm for fast subsequent playback.
    func stopSession() {
        sessionGeneration &+= 1
        cancelAllSessionWork(clearTimeline: true)
        server.stopAllConnections()
    }

    /// Fully shuts down the proxy: cancels all downloads, tears down the `NWListener` and connections,
    /// and invalidates the upstream `URLSession`. Safe to re-start later via `registerStream(...)`.
    func shutdown() {
        sessionGeneration &+= 1
        cancelAllSessionWork(clearTimeline: true)
        server.shutdown()
        if let session = urlSessionLock.withLock({ current -> URLSession? in
            let existing = current
            current = nil
            return existing
        }) {
            session.invalidateAndCancel()
        }
    }

    /// Drops the in-memory RAM ring cache while keeping all segments persisted on disk.
    func clearMemoryCache() {
        ramCache.removeAll()
    }

    /// Clears both RAM and persistent disk cache (`Caches/ParkHLSCache`) safely using a monotonic
    /// generation guard and atomic trash swap so in-flight writes never resurrect deleted files.
    func clearDiskCache() async {
        cacheGeneration &+= 1
        ramCache.removeAll()
        knownCachedDiskKeys.removeAll()
        pendingDiskWriteKeys.removeAll()
        bytesWrittenSincePrune = 0
        writesSincePrune = 0

        // Cancel & drop background/prefetch downloads so they don't immediately refill a cleared cache.
        for (key, entry) in inFlight where entry.waiters.isEmpty {
            entry.task?.cancel()
            inFlight.removeValue(forKey: key)
        }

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
        ParkStorageProtection.ensureProtectedDirectory(dir)

        if movedToTrash {
            await Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: trashURL)
            }.value
        }
    }

    /// Computes total disk bytes occupied by `Caches/ParkHLSCache` off-actor.
    func diskUsageBytes() async -> Int64 {
        let dir = diskDirectory
        return await Task.detached(priority: .utility) {
            Self.computeDirectoryBytes(at: dir)
        }.value
    }

    /// Explicitly runs LRU pruning if disk usage exceeds `configuration.diskByteLimit`.
    func pruneDiskCacheIfNeeded() async {
        guard !isPruningDisk else { return }
        isPruningDisk = true
        defer { isPruningDisk = false }

        let dir = diskDirectory
        let limit = configuration.diskByteLimit
        let ratio = configuration.pruneTargetRatio
        let evictedKeys = await Task.detached(priority: .utility) {
            Self.pruneDirectory(at: dir, limitBytes: limit, targetRatio: ratio)
        }.value
        if !evictedKeys.isEmpty {
            knownCachedDiskKeys.subtract(evictedKeys)
        }
    }

    /// Returns a snapshot of current RAM cache usage, active downloads, and cached timeline progress.
    func stats() -> ParkHLSCacheStats {
        let totalInTimeline: Int
        let cachedInTimeline: Int
        if let session = activeSession,
           let pid = session.activeMediaPlaylistId,
           let timeline = session.playlists[pid]?.timeline {
            totalInTimeline = timeline.segments.count
            cachedInTimeline = timeline.segments.reduce(into: 0) { count, seg in
                if ramCache.contains(seg.cacheKey) || knownCachedDiskKeys.contains(seg.cacheKey) {
                    count += 1
                }
            }
        } else {
            totalInTimeline = 0
            cachedInTimeline = 0
        }

        return ParkHLSCacheStats(
            ramBytesUsed: ramCache.totalBytes,
            ramEntryCount: ramCache.count,
            activeInFlightCount: inFlight.count,
            activeSessionNonce: activeSession?.nonce,
            activePort: server.currentPort,
            cachedSegmentCountInTimeline: cachedInTimeline,
            totalSegmentsInTimeline: totalInTimeline
        )
    }

    // MARK: - Local HTTP Request Router

    private func handleHTTPRequest(_ request: ParkHLSHTTPRequest) async -> ParkHLSHTTPResponse {
        // Expect `/s/<nonce>/<route...>`
        guard !request.path.contains("..") else {
            return ParkHLSHTTPResponse.error(400, "Bad Request")
        }
        let segments = request.path.split(separator: "/", omittingEmptySubsequences: true)
        guard segments.count >= 4, segments[0] == "s" else {
            return ParkHLSHTTPResponse.error(404, "Not Found")
        }
        let reqNonce = String(segments[1])
        guard let session = activeSession, Self.constantTimeEquals(reqNonce, session.nonce) else {
            return ParkHLSHTTPResponse.error(403, "Forbidden")
        }

        let isHead = request.method == "HEAD"
        let rangeHeader = request.headers["range"]
        let routeKind = String(segments[2])

        switch routeKind {
        case "pl":
            let rawName = String(segments[3])
            let playlistId = rawName.hasSuffix(".m3u8")
                ? String(rawName.dropLast(".m3u8".count))
                : rawName
            return await servePlaylist(playlistId: playlistId, nonce: session.nonce, isHead: isHead)

        case "seg":
            guard segments.count >= 5 else {
                return ParkHLSHTTPResponse.error(404, "Not Found")
            }
            let playlistId = String(segments[3])
            let rawSegToken = String(segments[4])
            let idxToken = rawSegToken.split(separator: ".", maxSplits: 1).first.map(String.init) ?? rawSegToken
            guard let segIndex = Int(idxToken), segIndex >= 0 else {
                return ParkHLSHTTPResponse.error(404, "Not Found")
            }
            return await serveSegment(
                playlistId: playlistId,
                segmentIndex: segIndex,
                nonce: session.nonce,
                rangeHeader: rangeHeader,
                isHead: isHead
            )

        case "map":
            let rawToken = String(segments[3])
            let resourceId = rawToken.split(separator: ".", maxSplits: 1).first.map(String.init) ?? rawToken
            return await serveAuxiliaryResource(
                resourceId: resourceId,
                expectedKind: .initMap,
                nonce: session.nonce,
                rangeHeader: rangeHeader,
                isHead: isHead
            )

        case "key":
            let rawToken = String(segments[3])
            let resourceId = rawToken.split(separator: ".", maxSplits: 1).first.map(String.init) ?? rawToken
            return await serveAuxiliaryResource(
                resourceId: resourceId,
                expectedKind: .key,
                nonce: session.nonce,
                rangeHeader: rangeHeader,
                isHead: isHead
            )

        default:
            return ParkHLSHTTPResponse.error(404, "Not Found")
        }
    }

    private func servePlaylist(
        playlistId: String,
        nonce: String,
        isHead: Bool
    ) async -> ParkHLSHTTPResponse {
        guard let session = activeSession, session.nonce == nonce,
              let record = session.playlists[playlistId] else {
            return ParkHLSHTTPResponse.error(404, "Not Found")
        }

        // Fast path: VOD media playlist or master playlist already rewritten in memory.
        if let cachedText = record.rewrittenText {
            let isLiveReloadable = (record.timeline != nil && record.timeline?.isVOD == false)
            if !isLiveReloadable {
                if record.isPrimaryVideoVariant, let timeline = record.timeline {
                    activeSession?.activeMediaPlaylistId = playlistId
                    publishActiveTimeline(timeline, nonce: nonce)
                }
                let data = Data(cachedText.utf8)
                return ParkHLSHTTPResponse.serving(
                    data: data,
                    contentType: "application/vnd.apple.mpegurl; charset=utf-8",
                    rangeHeader: nil,
                    isHead: isHead
                )
            }
        }

        // Fetch & rewrite variant playlist (or live media playlist reload).
        do {
            try validateUpstreamURL(record.upstreamURL, sourceKey: session.sourceKey)
            let reqHeaders = await buildUpstreamHeaders(
                baseHeaders: session.headers,
                targetURL: record.upstreamURL,
                initialHost: session.initialHost,
                sourceKey: session.sourceKey
            )
            let upstream = try await fetchUpstream(
                url: record.upstreamURL,
                headers: reqHeaders,
                byteRange: nil,
                timeout: configuration.playlistTimeoutSeconds,
                maxBytes: configuration.maxPlaylistBytes,
                sourceKey: session.sourceKey
            )
            guard (200..<300).contains(upstream.statusCode) else {
                return ParkHLSHTTPResponse.error(502, "Bad Gateway")
            }

            let rawText = ParkNetwork.decodeHTTPText(data: upstream.data, response: nil)
            guard ParkHLSPlaylistRewriter.isValidM3U8Content(rawText) else {
                return ParkHLSHTTPResponse.error(502, "Bad Gateway")
            }

            let rewritten = try ParkHLSPlaylistRewriter.rewrite(
                playlistText: rawText,
                baseURL: upstream.finalURL,
                proxyBaseURL: session.proxyBaseURL,
                playlistId: playlistId,
                validateURL: { [self] candidate in
                    try self.validateUpstreamURL(candidate, sourceKey: session.sourceKey)
                }
            )

            guard activeSession?.nonce == nonce else {
                return ParkHLSHTTPResponse.error(410, "Gone")
            }

            for aux in rewritten.auxiliaryResources {
                activeSession?.auxiliaryResources[aux.id] = aux
            }
            for sub in rewritten.variantPlaylists where activeSession?.playlists[sub.id] == nil {
                activeSession?.playlists[sub.id] = PlaylistRecord(
                    id: sub.id,
                    upstreamURL: sub.upstreamURL,
                    isPrimaryVideoVariant: sub.isPrimaryVideoVariant,
                    rewrittenText: nil,
                    timeline: nil,
                    lastPlayheadIndex: 0
                )
            }

            activeSession?.playlists[playlistId]?.rewrittenText = rewritten.rewrittenText
            activeSession?.playlists[playlistId]?.timeline = rewritten.timeline

            if let timeline = rewritten.timeline {
                if record.isPrimaryVideoVariant || activeSession?.activeMediaPlaylistId == nil {
                    activeSession?.activeMediaPlaylistId = playlistId
                    publishActiveTimeline(timeline, nonce: nonce)
                }
                prewarmMediaPlaylistStartup(playlistId: playlistId)
            }

            let data = Data(rewritten.rewrittenText.utf8)
            return ParkHLSHTTPResponse.serving(
                data: data,
                contentType: "application/vnd.apple.mpegurl; charset=utf-8",
                rangeHeader: nil,
                isHead: isHead
            )
        } catch {
            return ParkHLSHTTPResponse.error(502, "Bad Gateway")
        }
    }

    private func serveSegment(
        playlistId: String,
        segmentIndex: Int,
        nonce: String,
        rangeHeader: String?,
        isHead: Bool
    ) async -> ParkHLSHTTPResponse {
        guard let session = activeSession, session.nonce == nonce,
              let record = session.playlists[playlistId],
              let timeline = record.timeline,
              let segment = timeline.segment(at: segmentIndex) else {
            return ParkHLSHTTPResponse.error(404, "Not Found")
        }

        // Update active playhead & immediately redirect prefetch bandwidth if the user seeked!
        let switchedPlaylist = (record.isPrimaryVideoVariant && session.activeMediaPlaylistId != playlistId)
        activeSession?.playlists[playlistId]?.lastPlayheadIndex = segmentIndex
        if record.isPrimaryVideoVariant {
            activeSession?.activeMediaPlaylistId = playlistId
            if switchedPlaylist {
                publishActiveTimeline(timeline, nonce: nonce)
            }
        }

        cancelObsoletePrefetches(for: playlistId, around: segmentIndex, nonce: nonce)

        let defaultMime = Self.defaultContentType(forExtension: segment.fileExtension)

        // 1. Hot RAM cache hit (<0.1ms)
        if let ramHit = ramCache.get(segment.cacheKey) {
            schedulePrefetch(for: playlistId, around: segmentIndex, nonce: nonce)
            return ParkHLSHTTPResponse.serving(
                data: ramHit.data,
                contentType: ramHit.contentType,
                rangeHeader: rangeHeader,
                isHead: isHead
            )
        }

        // 2. Persistent disk cache hit (<1ms)
        if let diskData = await readDiskCache(cacheKey: segment.cacheKey, fileExtension: segment.fileExtension) {
            ramCache.set(diskData, contentType: defaultMime, forKey: segment.cacheKey)
            schedulePrefetch(for: playlistId, around: segmentIndex, nonce: nonce)
            return ParkHLSHTTPResponse.serving(
                data: diskData,
                contentType: defaultMime,
                rangeHeader: rangeHeader,
                isHead: isHead
            )
        }

        // 3. Cache miss: yield any low-priority background-fill tasks, launch concurrent prefetch window,
        //    and fetch/join segment `k` at highest priority!
        cancelBackgroundFillTasks()
        schedulePrefetch(for: playlistId, around: segmentIndex, nonce: nonce)

        do {
            let fetched = try await fetchOrJoinResource(
                cacheKey: segment.cacheKey,
                upstreamURL: segment.upstreamURL,
                byteRange: segment.byteRange,
                fileExtension: segment.fileExtension,
                defaultContentType: defaultMime,
                persistToDisk: true,
                playlistId: playlistId,
                segmentIndex: segmentIndex,
                nonce: nonce
            )
            return ParkHLSHTTPResponse.serving(
                data: fetched.data,
                contentType: fetched.contentType,
                rangeHeader: rangeHeader,
                isHead: isHead
            )
        } catch is CancellationError {
            return ParkHLSHTTPResponse.error(499, "Client Closed Request")
        } catch UpstreamError.httpStatus(let code) where code == 404 || code == 410 {
            return ParkHLSHTTPResponse.error(code, "Not Found")
        } catch {
            return ParkHLSHTTPResponse.error(502, "Bad Gateway")
        }
    }

    private func serveAuxiliaryResource(
        resourceId: String,
        expectedKind: ParkHLSPlaylistRewriter.AuxiliaryResource.Kind,
        nonce: String,
        rangeHeader: String?,
        isHead: Bool
    ) async -> ParkHLSHTTPResponse {
        guard let session = activeSession, session.nonce == nonce,
              let resource = session.auxiliaryResources[resourceId],
              resource.kind == expectedKind else {
            return ParkHLSHTTPResponse.error(404, "Not Found")
        }

        let cacheKey = ParkHLSPlaylistRewriter.segmentCacheKey(
            url: resource.upstreamURL,
            byteRange: resource.byteRange
        )
        let persistToDisk = (expectedKind == .initMap)
        let defaultMime = expectedKind == .key
            ? "application/octet-stream"
            : Self.defaultContentType(forExtension: resource.fileExtension)

        if let ramHit = ramCache.get(cacheKey) {
            return ParkHLSHTTPResponse.serving(
                data: ramHit.data,
                contentType: ramHit.contentType,
                rangeHeader: rangeHeader,
                isHead: isHead
            )
        }

        if persistToDisk,
           let diskData = await readDiskCache(cacheKey: cacheKey, fileExtension: resource.fileExtension) {
            ramCache.set(diskData, contentType: defaultMime, forKey: cacheKey)
            return ParkHLSHTTPResponse.serving(
                data: diskData,
                contentType: defaultMime,
                rangeHeader: rangeHeader,
                isHead: isHead
            )
        }

        do {
            let fetched = try await fetchOrJoinResource(
                cacheKey: cacheKey,
                upstreamURL: resource.upstreamURL,
                byteRange: resource.byteRange,
                fileExtension: resource.fileExtension,
                defaultContentType: defaultMime,
                persistToDisk: persistToDisk,
                playlistId: "_aux",
                segmentIndex: nil,
                nonce: nonce
            )
            return ParkHLSHTTPResponse.serving(
                data: fetched.data,
                contentType: fetched.contentType,
                rangeHeader: rangeHeader,
                isHead: isHead
            )
        } catch is CancellationError {
            return ParkHLSHTTPResponse.error(499, "Client Closed Request")
        } catch {
            return ParkHLSHTTPResponse.error(502, "Bad Gateway")
        }
    }

    // MARK: - Coalesced In-Flight Fetching & Prefetch Scheduler

    private func prewarmMediaPlaylistStartup(playlistId: String) {
        guard let session = activeSession else { return }

        // Prewarm init maps & keys at high priority right away.
        for (_, aux) in session.auxiliaryResources where aux.kind == .initMap || aux.kind == .key {
            let cacheKey = ParkHLSPlaylistRewriter.segmentCacheKey(url: aux.upstreamURL, byteRange: aux.byteRange)
            if ramCache.contains(cacheKey)
                || knownCachedDiskKeys.contains(cacheKey)
                || pendingDiskWriteKeys.contains(cacheKey)
                || session.failedPrefetchKeys.contains(cacheKey)
                || inFlight[cacheKey] != nil {
                continue
            }
            let persist = (aux.kind == .initMap)
            let mime = aux.kind == .key
                ? "application/octet-stream"
                : Self.defaultContentType(forExtension: aux.fileExtension)
            launchBackgroundOrPrefetchDownload(
                cacheKey: cacheKey,
                upstreamURL: aux.upstreamURL,
                byteRange: aux.byteRange,
                fileExtension: aux.fileExtension,
                defaultContentType: mime,
                persistToDisk: persist,
                playlistId: "_aux",
                segmentIndex: nil,
                nonce: session.nonce,
                isBackgroundFill: false,
                priority: .userInitiated
            )
        }

        // Prewarm opening playhead window (segments 0..5 immediately concurrently!).
        schedulePrefetch(for: playlistId, around: 0, nonce: session.nonce)
    }

    private func cancelObsoletePrefetches(for playlistId: String, around playheadIndex: Int, nonce: String) {
        let minKeep = max(0, playheadIndex - configuration.retainBehindCount)
        let maxKeep = playheadIndex + configuration.slidingWindowAheadCount
        let requestedIsPrimaryVideo = activeSession?.playlists[playlistId]?.isPrimaryVideoVariant == true

        for (key, entry) in inFlight {
            // Never cancel an active direct AVPlayer request or auxiliary init map/key.
            guard entry.waiters.isEmpty, entry.playlistId != "_aux" else { continue }

            if entry.sessionNonce != nonce {
                entry.task?.cancel()
                inFlight.removeValue(forKey: key)
                continue
            }

            if entry.playlistId != playlistId {
                // Only cancel another playlist's prefetches when switching between primary video
                // variants (ABR switch). Never let demuxed audio/subtitle renditions cancel video
                // prefetches or vice versa.
                let entryIsPrimaryVideo = activeSession?.playlists[entry.playlistId]?.isPrimaryVideoVariant == true
                if requestedIsPrimaryVideo && entryIsPrimaryVideo {
                    entry.task?.cancel()
                    inFlight.removeValue(forKey: key)
                }
                continue
            }

            let isOutsideWindow: Bool = {
                guard let idx = entry.segmentIndex else { return false }
                return idx < minKeep || idx > maxKeep
            }()

            // Background-fill tasks are yielded only on cache miss / urgent window need so smooth
            // playback across cached segments lets background fill run uninterrupted.
            if !entry.isBackgroundFill && isOutsideWindow {
                entry.task?.cancel()
                inFlight.removeValue(forKey: key)
            }
        }
    }

    private func schedulePrefetch(for playlistId: String, around playheadIndex: Int, nonce: String) {
        guard let session = activeSession, session.nonce == nonce,
              let record = session.playlists[playlistId],
              let timeline = record.timeline,
              !timeline.segments.isEmpty else {
            return
        }

        // Pause all speculative prefetches during upstream 429/503 rate-limit backoff while
        // still allowing direct foreground `serveSegment` requests via `fetchOrJoinResource`.
        guard Date() >= rateLimitBackoffUntil else {
            return
        }

        let totalCount = timeline.segments.count
        let clampedPlayhead = max(0, min(playheadIndex, totalCount - 1))
        let effectiveMaxPrefetch = record.isPrimaryVideoVariant
            ? configuration.maxConcurrentPrefetchDownloads
            : min(3, configuration.maxConcurrentPrefetchDownloads)

        // Count active window prefetches (non-background, non-aux).
        var activeWindowPrefetchesForPlaylist = 0
        var activeAnyWindowPrefetches = 0
        var activeDirectRequests = 0
        var activeBackgroundFills = 0
        for entry in inFlight.values {
            if !entry.waiters.isEmpty {
                activeDirectRequests += 1
            } else if entry.isBackgroundFill {
                activeBackgroundFills += 1
            } else if entry.playlistId != "_aux" {
                activeAnyWindowPrefetches += 1
                if entry.playlistId == playlistId {
                    activeWindowPrefetchesForPlaylist += 1
                }
            }
        }

        // 1. Sliding window priority order:
        //    - k (if not already cached/in-flight/failed)
        //    - k+1 ... k+5 (urgent)
        //    - k+6 ... k+12 (high)
        //    - k+13 ... k+20 (medium sliding window)
        let windowEnd = min(totalCount - 1, clampedPlayhead + configuration.slidingWindowAheadCount)
        var uncachedInWindow = false

        for idx in clampedPlayhead...windowEnd {
            let seg = timeline.segments[idx]
            if session.failedPrefetchKeys.contains(seg.cacheKey) {
                continue
            }
            if isKnownOrDiskCached(cacheKey: seg.cacheKey, fileExtension: seg.fileExtension)
                || pendingDiskWriteKeys.contains(seg.cacheKey) {
                continue
            }
            uncachedInWindow = true
            if inFlight[seg.cacheKey] != nil {
                continue
            }
            if idx != clampedPlayhead && activeWindowPrefetchesForPlaylist >= effectiveMaxPrefetch {
                break
            }

            // Yield any background-fill tasks immediately when urgent playhead window needs bandwidth.
            if idx <= clampedPlayhead + configuration.immediatePrefetchCount {
                cancelBackgroundFillTasks()
            }

            let distance = idx - clampedPlayhead
            let priority: TaskPriority = distance <= 5 ? .userInitiated : .medium
            let mime = Self.defaultContentType(forExtension: seg.fileExtension)

            launchBackgroundOrPrefetchDownload(
                cacheKey: seg.cacheKey,
                upstreamURL: seg.upstreamURL,
                byteRange: seg.byteRange,
                fileExtension: seg.fileExtension,
                defaultContentType: mime,
                persistToDisk: true,
                playlistId: playlistId,
                segmentIndex: idx,
                nonce: nonce,
                isBackgroundFill: false,
                priority: priority
            )
            activeWindowPrefetchesForPlaylist += 1
            activeAnyWindowPrefetches += 1
        }

        // 2. Background Eager Prefetch ("Space for Time"):
        //    Only run for VOD primary video streams when the entire playhead sliding window is
        //    already cached and no urgent/direct fetches are competing for upstream bandwidth!
        guard configuration.enableBackgroundEagerPrefetch,
              record.isPrimaryVideoVariant,
              timeline.isVOD,
              !uncachedInWindow,
              activeDirectRequests == 0,
              activeAnyWindowPrefetches == 0 else {
            return
        }

        let maxBg = configuration.backgroundPrefetchConcurrency
        guard activeBackgroundFills < maxBg else { return }

        // Forward remainder first (`windowEnd+1 ..< totalCount`), then earlier segments (`0 ..< clampedPlayhead`).
        let forwardRange = (windowEnd + 1)..<totalCount
        let backwardRange = 0..<clampedPlayhead

        for idx in forwardRange {
            guard activeBackgroundFills < maxBg else { return }
            let seg = timeline.segments[idx]
            if session.failedPrefetchKeys.contains(seg.cacheKey)
                || isKnownOrDiskCached(cacheKey: seg.cacheKey, fileExtension: seg.fileExtension)
                || pendingDiskWriteKeys.contains(seg.cacheKey)
                || inFlight[seg.cacheKey] != nil {
                continue
            }
            launchBackgroundOrPrefetchDownload(
                cacheKey: seg.cacheKey,
                upstreamURL: seg.upstreamURL,
                byteRange: seg.byteRange,
                fileExtension: seg.fileExtension,
                defaultContentType: Self.defaultContentType(forExtension: seg.fileExtension),
                persistToDisk: true,
                playlistId: playlistId,
                segmentIndex: idx,
                nonce: nonce,
                isBackgroundFill: true,
                priority: .utility
            )
            activeBackgroundFills += 1
        }

        for idx in backwardRange {
            guard activeBackgroundFills < maxBg else { return }
            let seg = timeline.segments[idx]
            if session.failedPrefetchKeys.contains(seg.cacheKey)
                || isKnownOrDiskCached(cacheKey: seg.cacheKey, fileExtension: seg.fileExtension)
                || pendingDiskWriteKeys.contains(seg.cacheKey)
                || inFlight[seg.cacheKey] != nil {
                continue
            }
            launchBackgroundOrPrefetchDownload(
                cacheKey: seg.cacheKey,
                upstreamURL: seg.upstreamURL,
                byteRange: seg.byteRange,
                fileExtension: seg.fileExtension,
                defaultContentType: Self.defaultContentType(forExtension: seg.fileExtension),
                persistToDisk: true,
                playlistId: playlistId,
                segmentIndex: idx,
                nonce: nonce,
                isBackgroundFill: true,
                priority: .utility
            )
            activeBackgroundFills += 1
        }
    }

    private func cancelBackgroundFillTasks() {
        for (key, entry) in inFlight where entry.isBackgroundFill && entry.waiters.isEmpty {
            entry.task?.cancel()
            inFlight.removeValue(forKey: key)
        }
    }

    private func fetchOrJoinResource(
        cacheKey: String,
        upstreamURL: URL,
        byteRange: ParkHLSPlaylistRewriter.ByteRangeSpec?,
        fileExtension: String,
        defaultContentType: String,
        persistToDisk: Bool,
        playlistId: String,
        segmentIndex: Int?,
        nonce: String
    ) async throws -> FetchedPayload {
        // Re-check RAM cache before registering waiter.
        if let ramHit = ramCache.get(cacheKey) {
            return FetchedPayload(data: ramHit.data, contentType: ramHit.contentType)
        }

        if let existing = inFlight[cacheKey] {
            // Upgrade background-fill entry to foreground demand so it won't be preempted.
            existing.isBackgroundFill = false
        } else {
            launchBackgroundOrPrefetchDownload(
                cacheKey: cacheKey,
                upstreamURL: upstreamURL,
                byteRange: byteRange,
                fileExtension: fileExtension,
                defaultContentType: defaultContentType,
                persistToDisk: persistToDisk,
                playlistId: playlistId,
                segmentIndex: segmentIndex,
                nonce: nonce,
                isBackgroundFill: false,
                priority: .userInitiated
            )
        }

        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<FetchedPayload, Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                if let ramHit = self.ramCache.get(cacheKey) {
                    cont.resume(returning: FetchedPayload(data: ramHit.data, contentType: ramHit.contentType))
                    return
                }
                guard let entry = self.inFlight[cacheKey] else {
                    cont.resume(throwing: CancellationError())
                    return
                }
                entry.waiters[waiterID] = cont
            }
        } onCancel: {
            Task { await self.cancelWaiter(cacheKey: cacheKey, waiterID: waiterID) }
        }
    }

    private func cancelWaiter(cacheKey: String, waiterID: UUID) {
        guard let entry = inFlight[cacheKey] else { return }
        if let cont = entry.waiters.removeValue(forKey: waiterID) {
            cont.resume(throwing: CancellationError())
        }
        // If no waiters remain and this segment is outside the current playhead window, abort upstream fetch.
        guard entry.waiters.isEmpty, entry.playlistId != "_aux" else { return }
        guard let session = activeSession,
              session.nonce == entry.sessionNonce,
              let record = session.playlists[entry.playlistId],
              let segIndex = entry.segmentIndex else {
            entry.task?.cancel()
            inFlight.removeValue(forKey: cacheKey)
            return
        }
        let minKeep = max(0, record.lastPlayheadIndex - configuration.retainBehindCount)
        let maxKeep = record.lastPlayheadIndex + configuration.slidingWindowAheadCount
        if segIndex < minKeep || segIndex > maxKeep {
            entry.task?.cancel()
            inFlight.removeValue(forKey: cacheKey)
        }
    }

    private func launchBackgroundOrPrefetchDownload(
        cacheKey: String,
        upstreamURL: URL,
        byteRange: ParkHLSPlaylistRewriter.ByteRangeSpec?,
        fileExtension: String,
        defaultContentType: String,
        persistToDisk: Bool,
        playlistId: String,
        segmentIndex: Int?,
        nonce: String,
        isBackgroundFill: Bool,
        priority: TaskPriority
    ) {
        guard inFlight[cacheKey] == nil,
              let session = activeSession,
              session.nonce == nonce else {
            return
        }

        let entry = InFlightFetch(
            cacheKey: cacheKey,
            sessionNonce: nonce,
            playlistId: playlistId,
            segmentIndex: segmentIndex,
            isBackgroundFill: isBackgroundFill
        )
        inFlight[cacheKey] = entry

        let flightID = entry.id
        let capturedCacheGen = cacheGeneration
        let sourceKey = session.sourceKey
        let initialHost = session.initialHost
        let baseHeaders = session.headers
        let maxRetries = isBackgroundFill ? 0 : configuration.maxUpstreamRetries
        let timeout = configuration.segmentTimeoutSeconds
        let maxBytes = configuration.maxSegmentBytes

        entry.task = Task(priority: priority) { [weak self] in
            guard let self else { return }
            let outcome: Result<FetchedPayload, Error>
            do {
                try Task.checkCancellation()
                try self.validateUpstreamURL(upstreamURL, sourceKey: sourceKey)
                let reqHeaders = await self.buildUpstreamHeaders(
                    baseHeaders: baseHeaders,
                    targetURL: upstreamURL,
                    initialHost: initialHost,
                    sourceKey: sourceKey
                )
                let response = try await self.fetchSegmentWithRetry(
                    url: upstreamURL,
                    headers: reqHeaders,
                    byteRange: byteRange,
                    timeout: timeout,
                    maxBytes: maxBytes,
                    sourceKey: sourceKey,
                    maxRetries: maxRetries
                )
                let mime = Self.resolvedMediaContentType(
                    upstreamContentType: response.contentType,
                    fallback: defaultContentType
                )
                outcome = .success(FetchedPayload(data: response.data, contentType: mime))
            } catch {
                outcome = .failure(error)
            }

            await self.completeInFlightFetch(
                cacheKey: cacheKey,
                flightID: flightID,
                sessionNonce: nonce,
                playlistId: playlistId,
                startedAsBackgroundFill: isBackgroundFill,
                result: outcome,
                fileExtension: fileExtension,
                persistToDisk: persistToDisk,
                capturedCacheGen: capturedCacheGen
            )
        }
    }

    private func completeInFlightFetch(
        cacheKey: String,
        flightID: UUID,
        sessionNonce: String,
        playlistId: String,
        startedAsBackgroundFill: Bool,
        result: Result<FetchedPayload, Error>,
        fileExtension: String,
        persistToDisk: Bool,
        capturedCacheGen: UInt64
    ) {
        let matchedEntry: InFlightFetch?
        if let existing = inFlight[cacheKey], existing.id == flightID {
            inFlight.removeValue(forKey: cacheKey)
            matchedEntry = existing
        } else {
            matchedEntry = nil
        }

        let waiters = matchedEntry.map { Array($0.waiters.values) } ?? []
        matchedEntry?.waiters.removeAll()

        let isPureBackgroundFill: Bool = {
            if let matchedEntry {
                return matchedEntry.isBackgroundFill && waiters.isEmpty
            }
            return startedAsBackgroundFill && waiters.isEmpty
        }()

        switch result {
        case .success(let payload):
            if activeSession?.nonce == sessionNonce {
                activeSession?.failedPrefetchKeys.remove(cacheKey)
            }
            // Keep background eager fill out of the 128 MB hot RAM ring cache so it never evicts
            // active playhead segments; foreground/window fetches still populate RAM immediately.
            if !isPureBackgroundFill && cacheGeneration == capturedCacheGen {
                ramCache.set(payload.data, contentType: payload.contentType, forKey: cacheKey)
            }
            // Resume all coalesced AVPlayer waiters immediately (<0.1ms) BEFORE disk flush!
            for cont in waiters {
                cont.resume(returning: payload)
            }

            if persistToDisk && cacheGeneration == capturedCacheGen {
                scheduleDiskWrite(
                    data: payload.data,
                    cacheKey: cacheKey,
                    fileExtension: fileExtension,
                    capturedCacheGen: capturedCacheGen
                )
            }

        case .failure(let error):
            if case UpstreamError.httpStatus(let code) = error, code == 429 || code == 503 {
                rateLimitBackoffUntil = Date().addingTimeInterval(15.0)
            }
            // Record non-cancellation failures so speculative prefetching never tight-loops on
            // broken/rate-limited segments (direct foreground requests still bypass this set).
            if !(error is CancellationError), activeSession?.nonce == sessionNonce {
                activeSession?.failedPrefetchKeys.insert(cacheKey)
            }
            for cont in waiters {
                cont.resume(throwing: error)
            }
        }

        // Keep prefetch & background-fill pipeline saturated around the active playhead.
        if let session = activeSession, session.nonce == sessionNonce {
            if let activePid = session.activeMediaPlaylistId,
               let activeRecord = session.playlists[activePid] {
                schedulePrefetch(
                    for: activePid,
                    around: activeRecord.lastPlayheadIndex,
                    nonce: session.nonce
                )
            }
            if playlistId != "_aux",
               playlistId != session.activeMediaPlaylistId,
               let renditionRecord = session.playlists[playlistId],
               !renditionRecord.isPrimaryVideoVariant {
                schedulePrefetch(
                    for: playlistId,
                    around: renditionRecord.lastPlayheadIndex,
                    nonce: session.nonce
                )
            }
        }
    }

    private func cancelAllSessionWork(clearTimeline: Bool) {
        activeSession = nil
        rateLimitBackoffUntil = .distantPast
        if clearTimeline {
            timelineSnapshotLock.withLock { $0 = nil }
        }
        let entries = Array(inFlight.values)
        inFlight.removeAll()
        for entry in entries {
            entry.task?.cancel()
            let waiters = Array(entry.waiters.values)
            entry.waiters.removeAll()
            for cont in waiters {
                cont.resume(throwing: CancellationError())
            }
        }
    }

    private func publishActiveTimeline(_ timeline: ParkHLSSegmentTimeline, nonce: String) {
        let snapshot = ParkHLSActiveTimelineSnapshot(
            sessionNonce: nonce,
            timeline: timeline,
            diskDirectory: diskDirectory
        )
        timelineSnapshotLock.withLock { $0 = snapshot }
    }

    // MARK: - Upstream Fetching & Security Validation

    private nonisolated func validateUpstreamURL(_ url: URL, sourceKey: String?) throws {
        // Prevent recursive loopback requests back into our own proxy port.
        if let activePort = server.currentPort,
           let host = url.host.map(ParkNetworkSecurity.normalizeHost),
           (host == "127.0.0.1" || host == "localhost" || host == "::1"),
           url.port == Int(activePort) {
            throw UpstreamError.securityBlocked
        }

        if let customURLValidator {
            try customURLValidator(url, sourceKey)
        } else {
            try ParkNetworkSecurity.validatePublicURL(url, sourceKey: sourceKey)
        }
    }

    private func ensureURLSession() -> URLSession {
        if let existing = urlSessionLock.withLock({ $0 }) {
            return existing
        }

        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = configuration.maxConcurrentConnectionsPerHost
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = configuration.segmentTimeoutSeconds
        config.timeoutIntervalForResource = max(60.0, configuration.segmentTimeoutSeconds * 3.0)
        config.waitsForConnectivity = false

        let validator: @Sendable (URL) throws -> Void = { [weak self] candidate in
            guard let self else {
                throw UpstreamError.securityBlocked
            }
            try self.validateUpstreamURL(candidate, sourceKey: nil)
        }
        let delegate = ParkHLSRedirectGuardDelegate(validateURL: validator)
        let created = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        urlSessionLock.withLock { $0 = created }
        return created
    }

    private func buildUpstreamHeaders(
        baseHeaders: [String: String],
        targetURL: URL,
        initialHost: String,
        sourceKey: String
    ) async -> [String: String] {
        var out: [String: String] = [:]
        let targetHost = ParkNetworkSecurity.normalizeHost(targetURL.host ?? "")
        let isSameOriginZone: Bool = {
            guard !targetHost.isEmpty, !initialHost.isEmpty else { return false }
            if targetHost == initialHost { return true }
            return ParkNetworkSecurity.cookieDomain(targetHost, matchesAllowedZones: [initialHost])
        }()

        var hasUA = false
        var hasCookie = false
        for (k, v) in baseHeaders {
            let lower = k.lowercased()
            if ["host", "content-length", "connection", "transfer-encoding", "range"].contains(lower) {
                continue
            }
            // Never leak origin site cookies or auth tokens to unrelated third-party segment CDNs.
            if (lower == "cookie" || lower == "authorization") && !isSameOriginZone {
                continue
            }
            if lower == "user-agent" { hasUA = true }
            if lower == "cookie" { hasCookie = true }
            out[k] = v
        }

        if !hasUA {
            out["User-Agent"] = await ParkNetwork.shared.effectiveUserAgent(for: sourceKey)
        }
        if !hasCookie,
           let cookieStr = await ParkNetwork.shared.cookieHeaderString(for: sourceKey, url: targetURL) {
            out["Cookie"] = cookieStr
        }
        return out
    }

    private func fetchSegmentWithRetry(
        url: URL,
        headers: [String: String],
        byteRange: ParkHLSPlaylistRewriter.ByteRangeSpec?,
        timeout: TimeInterval,
        maxBytes: Int,
        sourceKey: String,
        maxRetries: Int
    ) async throws -> ParkHLSUpstreamResponse {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                let res = try await fetchUpstream(
                    url: url,
                    headers: headers,
                    byteRange: byteRange,
                    timeout: timeout,
                    maxBytes: maxBytes,
                    sourceKey: sourceKey
                )
                guard (200..<300).contains(res.statusCode) else {
                    throw UpstreamError.httpStatus(res.statusCode)
                }
                return res
            } catch is CancellationError {
                throw CancellationError()
            } catch let err as UpstreamError {
                let retryable: Bool
                switch err {
                case .httpStatus(let code):
                    retryable = (code == 429 || code == 500 || code == 502 || code == 503 || code == 504)
                default:
                    retryable = false
                }
                guard retryable, attempt < maxRetries else { throw err }
            } catch {
                guard attempt < maxRetries else { throw error }
            }

            attempt += 1
            let delayMs = attempt == 1 ? 180 : 450
            try await Task.sleep(for: .milliseconds(delayMs))
        }
    }

    private func fetchUpstream(
        url: URL,
        headers: [String: String],
        byteRange: ParkHLSPlaylistRewriter.ByteRangeSpec?,
        timeout: TimeInterval,
        maxBytes: Int,
        sourceKey: String
    ) async throws -> ParkHLSUpstreamResponse {
        try validateUpstreamURL(url, sourceKey: sourceKey)

        let rawResponse: ParkHLSUpstreamResponse
        if let customUpstreamFetcher {
            rawResponse = try await customUpstreamFetcher(url, headers, byteRange, timeout, sourceKey)
        } else {
            let session = ensureURLSession()
            var req = URLRequest(url: url, timeoutInterval: timeout)
            req.httpShouldHandleCookies = false
            req.cachePolicy = .reloadIgnoringLocalCacheData
            for (k, v) in headers {
                req.setValue(v, forHTTPHeaderField: k)
            }
            if let byteRange {
                req.setValue(byteRange.httpRangeHeaderValue, forHTTPHeaderField: "Range")
                req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            }

            let (data, urlResponse) = try await session.data(for: req)
            guard let http = urlResponse as? HTTPURLResponse else {
                throw UpstreamError.invalidResponse
            }
            let finalURL = http.url ?? url
            try validateUpstreamURL(finalURL, sourceKey: sourceKey)

            rawResponse = ParkHLSUpstreamResponse(
                statusCode: http.statusCode,
                data: data,
                contentType: http.value(forHTTPHeaderField: "Content-Type"),
                finalURL: finalURL
            )
        }

        try validateUpstreamURL(rawResponse.finalURL, sourceKey: sourceKey)

        // If upstream ignored `Range` and returned `200 OK` with full file, extract the requested slice.
        var body = rawResponse.data
        if let byteRange, rawResponse.statusCode == 200 {
            let start = Int(byteRange.offset)
            let end = Int(byteRange.upperBoundExclusive)
            if start >= 0, end <= body.count, start < end {
                let lo = body.index(body.startIndex, offsetBy: start)
                let hi = body.index(body.startIndex, offsetBy: end)
                body = Data(body[lo..<hi])
            }
        }

        guard body.count <= maxBytes else {
            throw UpstreamError.payloadTooLarge
        }

        return ParkHLSUpstreamResponse(
            statusCode: rawResponse.statusCode,
            data: body,
            contentType: rawResponse.contentType,
            finalURL: rawResponse.finalURL
        )
    }

    // MARK: - Disk Cache I/O & LRU Pruning

    private func isKnownOrDiskCached(cacheKey: String, fileExtension: String) -> Bool {
        if ramCache.contains(cacheKey) || knownCachedDiskKeys.contains(cacheKey) {
            return true
        }
        let fileURL = Self.diskFileURL(in: diskDirectory, cacheKey: cacheKey, fileExtension: fileExtension)
        if Self.isNonEmptyFile(at: fileURL, fileManager: .default) {
            knownCachedDiskKeys.insert(cacheKey)
            return true
        }
        return false
    }

    private func readDiskCache(cacheKey: String, fileExtension: String) async -> Data? {
        let fileURL = Self.diskFileURL(in: diskDirectory, cacheKey: cacheKey, fileExtension: fileExtension)
        let data = await Task.detached(priority: .userInitiated) {
            Self.readDiskFile(at: fileURL)
        }.value
        if data != nil {
            knownCachedDiskKeys.insert(cacheKey)
        } else {
            knownCachedDiskKeys.remove(cacheKey)
        }
        return data
    }

    private func scheduleDiskWrite(
        data: Data,
        cacheKey: String,
        fileExtension: String,
        capturedCacheGen: UInt64
    ) {
        pendingDiskWriteKeys.insert(cacheKey)
        let dir = diskDirectory
        let destURL = Self.diskFileURL(in: dir, cacheKey: cacheKey, fileExtension: fileExtension)
        let tempURL = dir.appendingPathComponent(".tmp-\(UUID().uuidString).part")
        let byteCount = Int64(data.count)

        Task.detached(priority: .utility) { [weak self] in
            let wrote = Self.writeTempDiskFile(data, to: tempURL, directory: dir)
            guard let self else {
                try? FileManager.default.removeItem(at: tempURL)
                return
            }
            await self.commitDiskWrite(
                wrote: wrote,
                tempURL: tempURL,
                destURL: destURL,
                cacheKey: cacheKey,
                byteCount: byteCount,
                capturedCacheGen: capturedCacheGen
            )
        }
    }

    private func commitDiskWrite(
        wrote: Bool,
        tempURL: URL,
        destURL: URL,
        cacheKey: String,
        byteCount: Int64,
        capturedCacheGen: UInt64
    ) {
        pendingDiskWriteKeys.remove(cacheKey)
        guard wrote, cacheGeneration == capturedCacheGen else {
            try? FileManager.default.removeItem(at: tempURL)
            return
        }
        Self.promoteTempFile(tempURL, to: destURL, directory: diskDirectory)
        knownCachedDiskKeys.insert(cacheKey)
        bytesWrittenSincePrune += byteCount
        writesSincePrune += 1
        if bytesWrittenSincePrune >= configuration.pruneWriteBytesThreshold || writesSincePrune >= 30 {
            bytesWrittenSincePrune = 0
            writesSincePrune = 0
            Task { await self.pruneDiskCacheIfNeeded() }
        }
    }

    // MARK: - Static Utilities

    private nonisolated static func diskFileURL(in directory: URL, cacheKey: String, fileExtension: String) -> URL {
        let ext = fileExtension.isEmpty ? "ts" : fileExtension
        return directory.appendingPathComponent("\(cacheKey).\(ext)")
    }

    private nonisolated static func isNonEmptyFile(at url: URL, fileManager: FileManager) -> Bool {
        guard fileManager.fileExists(atPath: url.path),
              let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              vals.isRegularFile == true,
              (vals.fileSize ?? 0) > 0 else {
            return false
        }
        return true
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

    private nonisolated static func writeTempDiskFile(_ data: Data, to tempURL: URL, directory: URL) -> Bool {
        ParkStorageProtection.ensureProtectedDirectory(directory)
        do {
            try data.write(to: tempURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var mutableURL = tempURL
            var vals = URLResourceValues()
            vals.isExcludedFromBackup = true
            try? mutableURL.setResourceValues(vals)
            return true
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }
    }

    private nonisolated static func promoteTempFile(_ tempURL: URL, to destURL: URL, directory: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: tempURL.path) else { return }
        if !fm.fileExists(atPath: directory.path) {
            ParkStorageProtection.ensureProtectedDirectory(directory)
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

    private nonisolated static func pruneDirectory(at dir: URL, limitBytes: Int64, targetRatio: Double) -> Set<String> {
        struct Entry {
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
            return []
        }

        var entries: [Entry] = []
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if fileURL.lastPathComponent.hasPrefix(".tmp-") { continue }
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  vals.isRegularFile == true else { continue }
            let size = Int64(vals.fileSize ?? 0)
            total += size
            entries.append(Entry(
                url: fileURL,
                size: size,
                mtime: vals.contentModificationDate ?? .distantPast
            ))
        }

        guard total > limitBytes else { return [] }
        let target = Int64(Double(limitBytes) * targetRatio)
        entries.sort { $0.mtime < $1.mtime }

        var evictedKeys: Set<String> = []
        for entry in entries {
            guard total > target else { break }
            try? fm.removeItem(at: entry.url)
            total -= entry.size
            let name = entry.url.lastPathComponent
            if !name.hasSuffix(".preview.mp4"), let dot = name.firstIndex(of: ".") {
                evictedKeys.insert(String(name[..<dot]))
            }
        }
        return evictedKeys
    }

    private nonisolated static func defaultContentType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "ts", "m2ts", "mts":
            return "video/mp2t"
        case "m4s", "mp4", "m4v", "cmfv", "fmp4":
            return "video/mp4"
        case "m4a", "cmfa":
            return "audio/mp4"
        case "aac":
            return "audio/aac"
        case "mp3":
            return "audio/mpeg"
        case "vtt", "webvtt":
            return "text/vtt; charset=utf-8"
        case "key":
            return "application/octet-stream"
        default:
            return "video/mp2t"
        }
    }

    private nonisolated static func resolvedMediaContentType(upstreamContentType: String?, fallback: String) -> String {
        guard let raw = upstreamContentType?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return fallback
        }
        let lower = raw.lowercased()
        // Ignore spoofed image/html MIME types used by third-party HLS hosts that disguise .ts as .jpg/.png.
        if lower.hasPrefix("video/")
            || lower.hasPrefix("audio/")
            || lower.hasPrefix("text/vtt")
            || lower.hasPrefix("application/mp4")
            || lower.hasPrefix("application/octet-stream") {
            return raw
        }
        return fallback
    }

    private nonisolated static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= (a[i] ^ b[i])
        }
        return diff == 0
    }
}
