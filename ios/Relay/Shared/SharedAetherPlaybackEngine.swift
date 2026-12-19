import AetherEngine
import AVFoundation
import AVKit
import Combine
import CoreGraphics
import Foundation
import Observation
import os
import SwiftUI
import UIKit

// MARK: - Stream Profiles & Space-for-Time Load Configuration

/// Pre-tuned playback profiles tailored for Relay's streaming transports.
enum RelayAetherStreamProfile: String, Equatable, Sendable {
    /// Telegram direct / sparse HTTP Range video streams (MP4/MKV/MOV/WebM).
    /// Aggressively fills AetherEngine's 2 GiB local VOD disk cache (`forwardBufferSegments = Int.max`)
    /// with 2s fMP4 segments, 0.5s progressive fragments, prompt 1.5s start, and tight open probe.
    case telegramSparseRange

    /// Telegram server-side FFmpeg remux emergency fallback (sequential forward-only stream).
    case telegramRemuxFallback

    /// Park `.m3u8` / `ParkHLSCacheProxy` localhost HLS streams (`nativeRemoteHLS = true` bypass).
    case parkRemoteHLS

    /// Park direct non-HLS video streams (MP4/MKV/FLV/WebM) with custom Referer/Origin/Cookie headers.
    case parkDirectStream

    /// Local downloaded file URLs.
    case localFile
}

/// Space-for-time `LoadOptions` + engine configuration builder for `AetherEngine v7.84.0`.
/// Keeps every parameter deterministic, inspectable, and unit-testable.
struct RelayAetherLoadConfiguration: Equatable, Sendable {
    /// Default prewarm head byte budget (2 MiB). Passed explicitly as an `Int` literal so
    /// nonisolated callers never touch `@MainActor` `AetherEngine.defaultPrewarmByteBudget`.
    static let defaultPrewarmByteBudget: Int = 2 * 1024 * 1024

    /// Fast open-time probe size for sparse Telegram Range streams (512 KiB).
    static let fastProbeSizeBytes: Int64 = 512 * 1024
    /// Fast open-time probe duration in microseconds for sparse Telegram Range streams (0.8s).
    /// Note: Never pass `0` to FFmpeg `maxAnalyzeDuration` (AetherEngine #8 gotcha).
    static let fastMaxAnalyzeDurationMicroseconds: Int64 = 800_000

    /// Balanced fast open-time probe size for direct remote streams (1 MiB).
    static let directProbeSizeBytes: Int64 = 1_024 * 1024
    /// Balanced fast open-time probe duration in microseconds for direct remote streams (1.2s).
    static let directMaxAnalyzeDurationMicroseconds: Int64 = 1_200_000

    /// Tail prefetch bytes for MP4 `moov`-at-EOF instant opening (256 KiB; clamped by AetherEngine to 64 KiB...4 MiB).
    static let defaultTailPrefetchBytes: Int = 256 * 1024

    var httpHeaders: [String: String]
    var nativeRemoteHLS: Bool
    var nativeRemoteHLSIngestFallback: Bool
    var nativeRemoteHLSReadinessBudgetSeconds: Double?
    var forwardBufferSegments: Int?
    var vodSegmentDuration: Double?
    var vodStartsPromptly: Bool
    var progressiveSegmentDelivery: Bool
    var retainsSessionCacheAfterStop: Bool
    var sessionCacheByteBudget: Int?
    var sessionCacheHardLimitBytes: Int?
    var sessionCacheFreeReserveBytes: Int
    var softwarePacketCacheStorage: SoftwarePacketCacheStorage
    var probesize: Int64?
    var maxAnalyzeDuration: Int64?
    var sourceTailPrefetchBytes: Int?
    var sequentialOrigin: Bool
    var autoplay: Bool
    var backgroundPlaybackEnabled: Bool
    var generatesBackgroundScrubPreviews: Bool
    var declaredDurationSeconds: Double?
    var ownsVideoNowPlayingSession: Bool
    var ownsVideoNowPlayingCommands: Bool
    var ownsSoftwareNowPlaying: Bool

    init(
        httpHeaders: [String: String] = [:],
        nativeRemoteHLS: Bool = false,
        nativeRemoteHLSIngestFallback: Bool = true,
        nativeRemoteHLSReadinessBudgetSeconds: Double? = nil,
        forwardBufferSegments: Int? = Int.max,
        vodSegmentDuration: Double? = 2.0,
        vodStartsPromptly: Bool = true,
        progressiveSegmentDelivery: Bool = true,
        retainsSessionCacheAfterStop: Bool = true,
        sessionCacheByteBudget: Int? = nil,
        sessionCacheHardLimitBytes: Int? = nil,
        sessionCacheFreeReserveBytes: Int = 0,
        softwarePacketCacheStorage: SoftwarePacketCacheStorage = .automatic,
        probesize: Int64? = RelayAetherLoadConfiguration.fastProbeSizeBytes,
        maxAnalyzeDuration: Int64? = RelayAetherLoadConfiguration.fastMaxAnalyzeDurationMicroseconds,
        sourceTailPrefetchBytes: Int? = RelayAetherLoadConfiguration.defaultTailPrefetchBytes,
        sequentialOrigin: Bool = false,
        autoplay: Bool = true,
        backgroundPlaybackEnabled: Bool = true,
        generatesBackgroundScrubPreviews: Bool = true,
        declaredDurationSeconds: Double? = nil,
        ownsVideoNowPlayingSession: Bool = false,
        ownsVideoNowPlayingCommands: Bool = false,
        ownsSoftwareNowPlaying: Bool = false
    ) {
        self.httpHeaders = httpHeaders
        self.nativeRemoteHLS = nativeRemoteHLS
        self.nativeRemoteHLSIngestFallback = nativeRemoteHLSIngestFallback
        self.nativeRemoteHLSReadinessBudgetSeconds = nativeRemoteHLSReadinessBudgetSeconds
        self.forwardBufferSegments = forwardBufferSegments
        self.vodSegmentDuration = vodSegmentDuration
        self.vodStartsPromptly = vodStartsPromptly
        self.progressiveSegmentDelivery = progressiveSegmentDelivery
        self.retainsSessionCacheAfterStop = retainsSessionCacheAfterStop
        self.sessionCacheByteBudget = sessionCacheByteBudget
        self.sessionCacheHardLimitBytes = sessionCacheHardLimitBytes
        self.sessionCacheFreeReserveBytes = max(0, sessionCacheFreeReserveBytes)
        self.softwarePacketCacheStorage = softwarePacketCacheStorage
        self.probesize = probesize.flatMap { $0 > 0 ? $0 : nil }
        self.maxAnalyzeDuration = maxAnalyzeDuration.flatMap { $0 > 0 ? $0 : nil }
        self.sourceTailPrefetchBytes = sourceTailPrefetchBytes.flatMap { $0 > 0 ? $0 : nil }
        self.sequentialOrigin = sequentialOrigin
        self.autoplay = autoplay
        self.backgroundPlaybackEnabled = backgroundPlaybackEnabled
        self.generatesBackgroundScrubPreviews = generatesBackgroundScrubPreviews
        self.declaredDurationSeconds = declaredDurationSeconds.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        self.ownsVideoNowPlayingSession = ownsVideoNowPlayingSession
        self.ownsVideoNowPlayingCommands = ownsVideoNowPlayingCommands
        self.ownsSoftwareNowPlaying = ownsSoftwareNowPlaying
    }

    static func preset(
        _ profile: RelayAetherStreamProfile,
        httpHeaders: [String: String] = [:],
        autoplay: Bool = true,
        declaredDurationSeconds: Double? = nil
    ) -> RelayAetherLoadConfiguration {
        switch profile {
        case .telegramSparseRange:
            return RelayAetherLoadConfiguration(
                httpHeaders: httpHeaders,
                nativeRemoteHLS: false,
                nativeRemoteHLSIngestFallback: true,
                nativeRemoteHLSReadinessBudgetSeconds: nil,
                forwardBufferSegments: Int.max,
                vodSegmentDuration: 2.0,
                vodStartsPromptly: true,
                progressiveSegmentDelivery: true,
                retainsSessionCacheAfterStop: true,
                softwarePacketCacheStorage: .automatic,
                probesize: fastProbeSizeBytes,
                maxAnalyzeDuration: fastMaxAnalyzeDurationMicroseconds,
                sourceTailPrefetchBytes: defaultTailPrefetchBytes,
                sequentialOrigin: false,
                autoplay: autoplay,
                backgroundPlaybackEnabled: true,
                generatesBackgroundScrubPreviews: true,
                declaredDurationSeconds: declaredDurationSeconds
            )

        case .telegramRemuxFallback:
            return RelayAetherLoadConfiguration(
                httpHeaders: httpHeaders,
                nativeRemoteHLS: false,
                nativeRemoteHLSIngestFallback: true,
                nativeRemoteHLSReadinessBudgetSeconds: nil,
                forwardBufferSegments: Int.max,
                vodSegmentDuration: 2.0,
                vodStartsPromptly: true,
                progressiveSegmentDelivery: true,
                retainsSessionCacheAfterStop: false,
                softwarePacketCacheStorage: .automatic,
                probesize: fastProbeSizeBytes,
                maxAnalyzeDuration: fastMaxAnalyzeDurationMicroseconds,
                sourceTailPrefetchBytes: nil,
                sequentialOrigin: true,
                autoplay: autoplay,
                backgroundPlaybackEnabled: true,
                generatesBackgroundScrubPreviews: true,
                declaredDurationSeconds: declaredDurationSeconds
            )

        case .parkRemoteHLS:
            return RelayAetherLoadConfiguration(
                httpHeaders: httpHeaders,
                nativeRemoteHLS: true,
                nativeRemoteHLSIngestFallback: true,
                nativeRemoteHLSReadinessBudgetSeconds: 45.0,
                forwardBufferSegments: Int.max,
                vodSegmentDuration: 2.0,
                vodStartsPromptly: true,
                progressiveSegmentDelivery: true,
                retainsSessionCacheAfterStop: true,
                softwarePacketCacheStorage: .automatic,
                probesize: directProbeSizeBytes,
                maxAnalyzeDuration: directMaxAnalyzeDurationMicroseconds,
                sourceTailPrefetchBytes: nil,
                sequentialOrigin: false,
                autoplay: autoplay,
                backgroundPlaybackEnabled: true,
                generatesBackgroundScrubPreviews: false,
                declaredDurationSeconds: declaredDurationSeconds
            )

        case .parkDirectStream:
            return RelayAetherLoadConfiguration(
                httpHeaders: httpHeaders,
                nativeRemoteHLS: false,
                nativeRemoteHLSIngestFallback: true,
                nativeRemoteHLSReadinessBudgetSeconds: nil,
                forwardBufferSegments: Int.max,
                vodSegmentDuration: 2.0,
                vodStartsPromptly: true,
                progressiveSegmentDelivery: true,
                retainsSessionCacheAfterStop: true,
                softwarePacketCacheStorage: .automatic,
                probesize: directProbeSizeBytes,
                maxAnalyzeDuration: directMaxAnalyzeDurationMicroseconds,
                sourceTailPrefetchBytes: defaultTailPrefetchBytes,
                sequentialOrigin: false,
                autoplay: autoplay,
                backgroundPlaybackEnabled: true,
                generatesBackgroundScrubPreviews: true,
                declaredDurationSeconds: declaredDurationSeconds
            )

        case .localFile:
            return RelayAetherLoadConfiguration(
                httpHeaders: [:],
                nativeRemoteHLS: false,
                nativeRemoteHLSIngestFallback: false,
                nativeRemoteHLSReadinessBudgetSeconds: nil,
                forwardBufferSegments: Int.max,
                vodSegmentDuration: 2.0,
                vodStartsPromptly: true,
                progressiveSegmentDelivery: true,
                retainsSessionCacheAfterStop: false,
                softwarePacketCacheStorage: .automatic,
                probesize: nil,
                maxAnalyzeDuration: nil,
                sourceTailPrefetchBytes: nil,
                sequentialOrigin: false,
                autoplay: autoplay,
                backgroundPlaybackEnabled: true,
                generatesBackgroundScrubPreviews: true,
                declaredDurationSeconds: declaredDurationSeconds
            )
        }
    }

    static func isLikelyHLSURL(_ url: URL) -> Bool {
        if url.pathExtension.lowercased() == "m3u8" {
            return true
        }
        return url.absoluteString.lowercased().contains(".m3u8")
    }

    static func autoDetect(
        url: URL,
        httpHeaders: [String: String] = [:],
        isHLS: Bool? = nil,
        autoplay: Bool = true,
        declaredDurationSeconds: Double? = nil
    ) -> RelayAetherLoadConfiguration {
        if url.isFileURL {
            return preset(.localFile, autoplay: autoplay, declaredDurationSeconds: declaredDurationSeconds)
        }
        let hls = isHLS ?? isLikelyHLSURL(url)
        if hls {
            return preset(
                .parkRemoteHLS,
                httpHeaders: httpHeaders,
                autoplay: autoplay,
                declaredDurationSeconds: declaredDurationSeconds
            )
        }
        return preset(
            .parkDirectStream,
            httpHeaders: httpHeaders,
            autoplay: autoplay,
            declaredDurationSeconds: declaredDurationSeconds
        )
    }

    /// Materializes an exact `AetherEngine.LoadOptions` struct verified against v7.84.0.
    func makeLoadOptions() -> LoadOptions {
        var options = LoadOptions()
        options.httpHeaders = httpHeaders
        options.nativeRemoteHLS = nativeRemoteHLS
        options.nativeRemoteHLSIngestFallback = nativeRemoteHLSIngestFallback
        options.nativeRemoteHLSReadinessBudgetSeconds = nativeRemoteHLSReadinessBudgetSeconds
        options.forwardBufferSegments = forwardBufferSegments
        options.vodSegmentDuration = vodSegmentDuration
        options.vodStartsPromptly = vodStartsPromptly
        options.progressiveSegmentDelivery = progressiveSegmentDelivery
        options.retainsSessionCacheAfterStop = retainsSessionCacheAfterStop
        options.sessionCacheByteBudget = sessionCacheByteBudget
        options.sessionCacheHardLimitBytes = sessionCacheHardLimitBytes
        options.sessionCacheFreeReserveBytes = sessionCacheFreeReserveBytes
        options.softwarePacketCacheStorage = softwarePacketCacheStorage
        options.sequentialOrigin = sequentialOrigin
        options.autoplay = autoplay
        options.generatesBackgroundScrubPreviews = generatesBackgroundScrubPreviews
        options.declaredDurationSeconds = declaredDurationSeconds
        if let probesize, probesize > 0 {
            options.probesize = probesize
        }
        if let maxAnalyzeDuration, maxAnalyzeDuration > 0 {
            options.maxAnalyzeDuration = maxAnalyzeDuration
        }
        if let sourceTailPrefetchBytes, sourceTailPrefetchBytes > 0 {
            options.sourceTailPrefetchBytes = sourceTailPrefetchBytes
        }
        return options
    }
}

// MARK: - PiP Mode & Telemetry Conversion Helpers

enum RelayAetherPiPMode: String, Equatable, Sendable {
    case none
    case native
    case software
}

/// Pure telemetry signal extracted from `AetherEngine`'s 1 Hz `LiveTelemetry`.
enum RelayAetherThroughputSample: Equatable, Sendable {
    case cumulativeBytes(Int64, observedBitrateFallbackBps: Double?)
    case instantBytesPerSecond(Double)
    case idle
}

enum RelayAetherTelemetryBridge {
    /// Converts `LiveTelemetry.networkThroughputMbps` (megabits/sec) to bytes/sec (`* 125_000`).
    static func bytesPerSecond(fromMbps mbps: Double?) -> Double? {
        guard let mbps, mbps.isFinite, mbps > 0 else { return nil }
        return mbps * 125_000.0
    }

    /// Converts `LiveTelemetry.networkThroughputMbps` to bits/sec (`* 1_000_000`) for
    /// `RelayThroughputEstimator.record(totalBytes:at:observedBitrateFallback:)`.
    static func bitsPerSecond(fromMbps mbps: Double?) -> Double? {
        guard let mbps, mbps.isFinite, mbps > 0 else { return nil }
        return mbps * 1_000_000.0
    }

    /// Selects the highest-fidelity source throughput signal for the active `VideoRoute`.
    /// - On `.loopback` / `.software` / `.audio`: `demuxerBytesFetched` measures true origin bytes
    ///   pulled across the network (not localhost loopback speed), falling back to `networkThroughputMbps`.
    /// - On `.remoteBypass` (`nativeRemoteHLS`): uses `networkTransferredBytes` / `networkThroughputMbps`
    ///   from AVPlayer's access log.
    static func sample(
        from telemetry: LiveTelemetry?,
        route: VideoRoute
    ) -> RelayAetherThroughputSample {
        guard let telemetry else { return .idle }
        let fallbackBitsPerSec = bitsPerSecond(fromMbps: telemetry.networkThroughputMbps)

        switch route {
        case .remoteBypass:
            if let transferred = telemetry.networkTransferredBytes, transferred > 0 {
                return .cumulativeBytes(transferred, observedBitrateFallbackBps: fallbackBitsPerSec)
            }
            if let bps = bytesPerSecond(fromMbps: telemetry.networkThroughputMbps) {
                return .instantBytesPerSecond(bps)
            }
            return .idle

        case .loopback, .software, .audio, .none:
            if telemetry.demuxerBytesFetched > 0 {
                return .cumulativeBytes(telemetry.demuxerBytesFetched, observedBitrateFallbackBps: fallbackBitsPerSec)
            }
            if let transferred = telemetry.networkTransferredBytes, transferred > 0 {
                return .cumulativeBytes(transferred, observedBitrateFallbackBps: fallbackBitsPerSec)
            }
            if let bps = bytesPerSecond(fromMbps: telemetry.networkThroughputMbps) {
                return .instantBytesPerSecond(bps)
            }
            return .idle
        }
    }
}

// MARK: - Internal Thread-Safe Helper Boxes

private struct RelayAetherNotificationBox: @unchecked Sendable {
    let token: NSObjectProtocol
}

/// Separate `NSObject` delegate proxy so `RelayAetherPlaybackCoordinator` stays a pure Swift
/// `@Observable` class free of Objective-C / `@Observable` macro conflicts under Swift 6.4.
@MainActor
private final class RelayAetherPiPDelegateProxy: NSObject, AVPictureInPictureControllerDelegate {
    weak var owner: RelayAetherPlaybackCoordinator?

    init(owner: RelayAetherPlaybackCoordinator) {
        self.owner = owner
        super.init()
    }

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        MainActor.assumeIsolated {
            self.owner?.handlePiPWillStart()
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        MainActor.assumeIsolated {
            self.owner?.handlePiPDidStop()
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        MainActor.assumeIsolated {
            self.owner?.handlePiPFailedToStart(error)
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping @Sendable (Bool) -> Void
    ) {
        MainActor.assumeIsolated {
            self.owner?.handlePiPRestoreUIRequest()
        }
        completionHandler(true)
    }
}

// MARK: - Unified @MainActor @Observable AetherEngine Playback Coordinator

/// Unified high-speed playback engine shared by both `TgVideoPlayerView` and `ParkVideoPlayerView`.
/// Wraps a reusable `AetherEngine` (v7.84.0) with:
/// - Aggressive space-for-time VOD disk buffering (`forwardBufferSegments = Int.max`, 2s fMP4, prompt 1.5s start)
/// - `nativeAudioSessionActivationEnabled = true` set before every `load(...)`
/// - Keyframe-fast seeking (`exact: false` default) + `RelaySeekStabilizer` anti-snapback
/// - `RelayAdaptiveBufferPolicy` + fast keyframe-snap seeks on `nativeRemoteHLS` (`currentAVPlayer`)
/// - Seamless dual-path Picture-in-Picture (Native `AVPlayerLayer` + Software `SoftwarePiPSource`)
/// - Transparent `.ended` replay on `play()` or `seek(to:)`
/// - Live telemetry throughput bridge + gated stall watchdog + `RelayAetherFrameExtractorAdapter` factory
@MainActor
@Observable
final class RelayAetherPlaybackCoordinator {
    // MARK: - Global Single-PiP Ownership (Prevents Dual Audio Across Telegram & Park)

    private(set) static var activePiPCoordinator: RelayAetherPlaybackCoordinator? = nil

    static func stopActivePiP() {
        guard let existing = activePiPCoordinator else { return }
        activePiPCoordinator = nil
        existing.stop()
    }

    static func stopActivePiPIfDifferent(from coordinator: RelayAetherPlaybackCoordinator) {
        guard let existing = activePiPCoordinator, existing !== coordinator else { return }
        activePiPCoordinator = nil
        existing.stop()
    }

    // MARK: - Nonisolated Prewarm & Retained Session Cache Helpers

    /// Prewarms head bytes of a direct HTTP media URL in AetherEngine's process-wide prewarm store.
    /// Passes an explicit `Int` byte budget so nonisolated callers never touch `@MainActor`
    /// `AetherEngine.defaultPrewarmByteBudget` under Swift 6.4 strict concurrency.
    @discardableResult
    nonisolated static func prewarm(
        url: URL,
        httpHeaders: [String: String] = [:],
        byteBudget: Int = RelayAetherLoadConfiguration.defaultPrewarmByteBudget
    ) async -> SourcePrewarmReport {
        let clampedBudget = max(64 * 1024, byteBudget)
        return await AetherEngine.prewarm(
            url: url,
            httpHeaders: httpHeaders,
            byteBudget: clampedBudget
        )
    }

    nonisolated static func isPrewarmed(url: URL) -> Bool {
        AetherEngine.isPrewarmed(url: url)
    }

    nonisolated static func discardPrewarmedSources() {
        AetherEngine.discardPrewarmedSources()
    }

    nonisolated static func discardRetainedSessionCache() {
        AetherEngine.discardRetainedSessionCache()
    }

    nonisolated static var retainedSessionCacheBytes: Int {
        AetherEngine.retainedSessionCacheBytes
    }

    // MARK: - Observable Playback State

    private(set) var isEngineAvailable: Bool
    private(set) var engineInitError: String? = nil

    private(set) var playbackState: PlaybackState = .idle
    private(set) var playbackPhase: PlaybackPhase = .idle
    private(set) var videoRoute: VideoRoute = .none
    private(set) var isSessionReady: Bool = false
    private(set) var hasFirstFrameReadyForDisplay: Bool = false

    private(set) var isLoading: Bool = false
    private(set) var isPlaying: Bool = false
    private(set) var isBuffering: Bool = false
    private(set) var isSeeking: Bool = false
    private(set) var isScrubbing: Bool = false
    private(set) var hasReachedPlaybackEnd: Bool = false
    private(set) var rebufferProgress: RebufferProgress? = nil
    private(set) var errorMessage: String? = nil
    private(set) var errorInfo: PlaybackErrorInfo? = nil

    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    private(set) var bufferedTime: Double = 0
    private(set) var bufferedAheadSeconds: Double = 0
    private(set) var residentRanges: [ClosedRange<Double>] = []

    private(set) var liveTelemetry: LiveTelemetry? = nil
    private(set) var liveThroughputBytesPerSecond: Double = 0
    private(set) var formattedLiveSpeed: String? = nil

    private(set) var isPiPActive: Bool = false
    private(set) var isPiPPossible: Bool = false
    private(set) var isRestoringFromPiP: Bool = false
    private(set) var activePiPMode: RelayAetherPiPMode = .none

    private(set) var streamGeneration: UInt64 = 0
    private(set) var isStallWatchdogActive: Bool = false

    private var storedVideoGravity: AVLayerVideoGravity = .resizeAspect

    var videoGravity: AVLayerVideoGravity {
        get { storedVideoGravity }
        set {
            guard storedVideoGravity != newValue else { return }
            storedVideoGravity = newValue
            engine?.videoGravity = newValue
        }
    }

    private var storedPreferredRate: Float = 1.0

    var preferredRate: Float {
        get { storedPreferredRate }
        set {
            let sanitized = Self.sanitizeRate(newValue)
            guard storedPreferredRate != sanitized else { return }
            storedPreferredRate = sanitized
            if temporaryBoostRate == nil {
                applyActiveRateToEngine()
            }
        }
    }

    private(set) var temporaryBoostRate: Float? = nil

    var effectiveRate: Float {
        temporaryBoostRate ?? storedPreferredRate
    }

    var rate: Float {
        get { effectiveRate }
        set { setPreferredRate(newValue) }
    }

    var maxSupportedRate: Float {
        engine?.maxSupportedRate ?? 2.0
    }

    var volume: Float {
        get { engine?.volume ?? 1.0 }
        set { engine?.volume = min(max(0, newValue), 1.0) }
    }

    private var storedShouldPlayWhenReady: Bool = true

    var shouldPlayWhenReady: Bool {
        get { storedShouldPlayWhenReady }
        set {
            guard storedShouldPlayWhenReady != newValue else { return }
            storedShouldPlayWhenReady = newValue
            evaluateStallWatchdog()
        }
    }

    @ObservationIgnored private var storedCanStartPiPAutomaticallyFromInline: Bool = true

    var canStartPiPAutomaticallyFromInline: Bool {
        get { storedCanStartPiPAutomaticallyFromInline }
        set {
            guard storedCanStartPiPAutomaticallyFromInline != newValue else { return }
            storedCanStartPiPAutomaticallyFromInline = newValue
            pipController?.canStartPictureInPictureAutomaticallyFromInline = newValue
        }
    }

    var canSeek: Bool {
        engine?.canSeek ?? false
    }

    var supportsCacheBackedStills: Bool {
        engine?.supportsCacheBackedStills ?? false
    }

    var isPiPSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported() && pipController != nil
    }

    var needsForegroundVideoRestore: Bool {
        engine?.needsForegroundVideoRestore ?? false
    }

    var currentAVPlayer: AVPlayer? {
        engine?.currentAVPlayer
    }

    var currentAVPlayerItem: AVPlayerItem? {
        engine?.currentAVPlayerItem
    }

    var currentURL: URL? {
        lastLoadedURL
    }

    // Optional stream metadata preserved across PiP hosting (e.g. Telegram remux fallback).
    var isUsingRemux: Bool = false
    var remuxBaseOffset: Double = 0
    var lastKnownDuration: Double = 0

    var effectiveCurrentSeconds: Double {
        let base = currentTime.isFinite && currentTime >= 0 ? currentTime : 0
        return isUsingRemux ? (remuxBaseOffset + base) : base
    }

    var effectiveDurationSeconds: Double {
        max(duration, lastKnownDuration)
    }

    // MARK: - Resilience & Anti-Snapback State Machines

    @ObservationIgnored private(set) var seekStabilizer = RelaySeekStabilizer()
    @ObservationIgnored private(set) var adaptiveBufferPolicy = RelayAdaptiveBufferPolicy()
    @ObservationIgnored var recoveryPolicy: RelayStreamRecoveryPolicy

    // MARK: - Callbacks

    @ObservationIgnored var onTimeUpdate: (@MainActor (Double, Double, Double) -> Void)?
    @ObservationIgnored var onDurationChanged: (@MainActor (Double) -> Void)?
    @ObservationIgnored var onBufferedTimeUpdate: (@MainActor (Double) -> Void)?
    @ObservationIgnored var onBufferingChanged: (@MainActor (Bool) -> Void)?
    @ObservationIgnored var onPlaybackStateChanged: (@MainActor (PlaybackState) -> Void)?
    @ObservationIgnored var onTelemetryUpdate: (@MainActor (LiveTelemetry?, Double) -> Void)?
    @ObservationIgnored var onError: (@MainActor (String, PlaybackErrorInfo?) -> Void)?
    @ObservationIgnored var onStallTimeout: (@MainActor (String) -> Void)?
    @ObservationIgnored var onPlaybackEnded: (@MainActor () -> Void)?
    @ObservationIgnored var onPlaybackPausedExternally: (@MainActor () -> Void)?
    @ObservationIgnored var onPlaybackResumedExternally: (@MainActor () -> Void)?
    @ObservationIgnored var onPiPStarted: (@MainActor () -> Void)?
    @ObservationIgnored var onPiPStopped: (@MainActor () -> Void)?
    @ObservationIgnored var onRestoreFromPiP: (@MainActor () -> Void)?

    // MARK: - Internal Engine & PiP Machinery

    @ObservationIgnored private(set) var engine: AetherEngine?
    @ObservationIgnored private(set) var pipController: AVPictureInPictureController?
    @ObservationIgnored private var pipDelegateProxy: RelayAetherPiPDelegateProxy?
    @ObservationIgnored private var pipPossibleObservation: NSKeyValueObservation?
    @ObservationIgnored private weak var activeNativePiPLayer: AVPlayerLayer?
    @ObservationIgnored private var activeSoftwarePiPSourceID: ObjectIdentifier?
    @ObservationIgnored private var pipRetainedSurfaceView: AetherPlayerView?
    @ObservationIgnored private var isDetachedForPiP: Bool = false

    @ObservationIgnored private var cancellables: Set<AnyCancellable> = []
    @ObservationIgnored private var lastLoadedURL: URL? = nil
    @ObservationIgnored private var lastLoadConfiguration: RelayAetherLoadConfiguration? = nil
    @ObservationIgnored private var preparedForLoadGeneration: UInt64? = nil
    @ObservationIgnored private var didReportErrorForGeneration: Bool = false
    @ObservationIgnored private var lastReportedBuffering: Bool? = nil
    @ObservationIgnored private var isLoadInFlight: Bool = false
    @ObservationIgnored private var isInternalTransportAction: Bool = false

    @ObservationIgnored private var throughputEstimator = RelayThroughputEstimator()
    @ObservationIgnored private weak var boundSpeedTracker: RelayLiveSpeedTracker? = nil
    @ObservationIgnored private let nowProvider: @Sendable () -> TimeInterval

    @ObservationIgnored private let loadTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    @ObservationIgnored private let seekTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    @ObservationIgnored private let watchdogTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    @ObservationIgnored private let remoteStallObserverLock = OSAllocatedUnfairLock<RelayAetherNotificationBox?>(initialState: nil)

    // MARK: - Lifecycle

    init(
        recoveryPolicy: RelayStreamRecoveryPolicy = RelayStreamRecoveryPolicy(),
        nowProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.recoveryPolicy = recoveryPolicy
        self.nowProvider = nowProvider
        do {
            let instance = try AetherEngine()
            instance.nativeAudioSessionActivationEnabled = true
            instance.backgroundPlaybackEnabled = true
            instance.videoGravity = .resizeAspect
            self.engine = instance
            self.isEngineAvailable = true
        } catch {
            self.engine = nil
            self.isEngineAvailable = false
            self.engineInitError = error.localizedDescription
            self.errorMessage = error.localizedDescription
        }

        self.pipDelegateProxy = RelayAetherPiPDelegateProxy(owner: self)
        setupEngineSubscriptions()
    }

    deinit {
        loadTaskLock.withLock { task -> Task<Void, Never>? in
            let existing = task
            task = nil
            return existing
        }?.cancel()

        seekTaskLock.withLock { task -> Task<Void, Never>? in
            let existing = task
            task = nil
            return existing
        }?.cancel()

        watchdogTaskLock.withLock { task -> Task<Void, Never>? in
            let existing = task
            task = nil
            return existing
        }?.cancel()

        if let box = remoteStallObserverLock.withLock({ current -> RelayAetherNotificationBox? in
            let existing = current
            current = nil
            return existing
        }) {
            NotificationCenter.default.removeObserver(box.token)
        }
    }

    // MARK: - Surface Binding (`RelayAetherPlayerSurface`)

    func bindSurfaceView(_ view: AetherPlayerView) {
        guard let engine else { return }
        engine.videoGravity = videoGravity
        engine.bind(view: view)
        if let retained = pipRetainedSurfaceView, retained !== view {
            engine.unbind(view: retained)
            pipRetainedSurfaceView = nil
        }
        refreshPiPControllerIfNeeded()
    }

    func unbindSurfaceView(_ view: AetherPlayerView) {
        guard let engine else { return }
        // Preserve a live surface backing while dismissing fullscreen into Picture-in-Picture
        // so the native/software display layer never loses its superlayer mid-PiP.
        if isPiPActive {
            let backing: AetherPlayerView
            if let existing = pipRetainedSurfaceView {
                backing = existing
            } else {
                let fallback = AetherPlayerView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
                fallback.backgroundColor = .black
                pipRetainedSurfaceView = fallback
                backing = fallback
            }
            if backing !== view {
                engine.bind(view: backing)
            }
        }
        engine.unbind(view: view)
    }

    // MARK: - Speed Tracker Binding

    /// Binds a `RelayLiveSpeedTracker` (`RelayAVPlayerSpeedTracker`) so it receives both
    /// `AetherEngine` live telemetry throughput AND automatic `AVPlayerItem.accessLog()` fallback
    /// on `nativeRemoteHLS`.
    func bindSpeedTracker(_ tracker: RelayLiveSpeedTracker?) {
        boundSpeedTracker = tracker
        guard let tracker else { return }
        if let avPlayer = engine?.currentAVPlayer {
            tracker.attach(player: avPlayer)
        }
        tracker.attachExternalThroughputProvider { [weak self] in
            guard let self else { return nil }
            let bps = self.liveThroughputBytesPerSecond
            return (bps.isFinite && bps > 0) ? bps : nil
        }
    }

    // MARK: - Stream Loading & Reloading

    /// Immediately pauses the active session, cancels in-flight loads/seeks/watchdogs,
    /// bumps `streamGeneration`, and resets seek/buffer state BEFORE async URL/ticket resolution.
    @discardableResult
    func prepareForStreamSwitch() -> UInt64 {
        advanceStreamGeneration()
        preparedForLoadGeneration = streamGeneration
        cancelManagedTasks()
        cancelStallWatchdog()
        removeRemoteHLSStallObserver()

        isLoadInFlight = false
        didReportErrorForGeneration = false
        hasReachedPlaybackEnd = false
        errorMessage = nil
        errorInfo = nil
        temporaryBoostRate = nil

        if let engine {
            isInternalTransportAction = true
            engine.pause()
            isInternalTransportAction = false
        }

        seekStabilizer.reset()
        adaptiveBufferPolicy.resetForNewStream()
        throughputEstimator.reset()
        liveThroughputBytesPerSecond = 0
        formattedLiveSpeed = nil
        bufferedTime = 0
        bufferedAheadSeconds = 0
        residentRanges = []
        boundSpeedTracker?.reset()
        return streamGeneration
    }

    /// Loads `url` with aggressive space-for-time `LoadOptions`, reusing the owned `AetherEngine`.
    /// Sets `engine.nativeAudioSessionActivationEnabled = true` before every load and silently
    /// ignores `CancellationError` when superseded by a newer `load(...)`.
    @discardableResult
    func load(
        url: URL,
        startPosition: Double? = nil,
        configuration: RelayAetherLoadConfiguration? = nil,
        playbackRate: Float? = nil
    ) -> UInt64 {
        Self.stopActivePiPIfDifferent(from: self)
        isDetachedForPiP = false

        if preparedForLoadGeneration != streamGeneration {
            advanceStreamGeneration()
        }
        preparedForLoadGeneration = nil
        let generation = streamGeneration

        cancelManagedTasks()
        cancelStallWatchdog()
        removeRemoteHLSStallObserver()

        didReportErrorForGeneration = false
        hasReachedPlaybackEnd = false
        errorMessage = nil
        errorInfo = nil
        temporaryBoostRate = nil
        seekStabilizer.reset()
        adaptiveBufferPolicy.resetForNewStream()
        throughputEstimator.reset()
        liveThroughputBytesPerSecond = 0
        formattedLiveSpeed = nil
        bufferedTime = 0
        bufferedAheadSeconds = 0
        residentRanges = []
        boundSpeedTracker?.reset()

        guard let engine else {
            let msg = engineInitError ?? "视频播放引擎初始化失败"
            handleLoadOrPlaybackError(message: msg, errorInfo: nil, generation: generation)
            return generation
        }

        let effectiveConfig = configuration ?? RelayAetherLoadConfiguration.autoDetect(url: url)
        lastLoadedURL = url
        lastLoadConfiguration = effectiveConfig

        if let playbackRate {
            preferredRate = Self.sanitizeRate(playbackRate)
        }
        shouldPlayWhenReady = effectiveConfig.autoplay

        let sanitizedStart: Double? = {
            guard let startPosition, startPosition.isFinite, startPosition > 0.5 else { return nil }
            return startPosition
        }()
        if let sanitizedStart {
            currentTime = sanitizedStart
            _ = seekStabilizer.commitSeek(target: sanitizedStart, now: nowProvider())
        } else {
            currentTime = 0
        }

        isLoading = true
        isLoadInFlight = true
        updateEffectiveBufferingState(force: true)

        // CRITICAL AetherEngine v7.84.0 gotcha (#8):
        // Activate AVAudioSession on native AVPlayerLayer paths before EVERY load().
        engine.nativeAudioSessionActivationEnabled = true
        engine.backgroundPlaybackEnabled = effectiveConfig.backgroundPlaybackEnabled
        engine.ownsVideoNowPlayingSession = effectiveConfig.ownsVideoNowPlayingSession
        engine.ownsVideoNowPlayingCommands = effectiveConfig.ownsVideoNowPlayingCommands
        engine.ownsSoftwareNowPlaying = effectiveConfig.ownsSoftwareNowPlaying
        engine.videoGravity = videoGravity

        let loadOptions = effectiveConfig.makeLoadOptions()

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await engine.load(
                    url: url,
                    startPosition: sanitizedStart,
                    options: loadOptions
                )
                guard !Task.isCancelled, self.streamGeneration == generation else { return }
                self.isLoadInFlight = false
                self.isLoading = false
                self.applyActiveRateToEngine()
                self.configureNativeRemoteHLSIfNeeded()
                self.refreshPiPControllerIfNeeded()
                self.updateEffectiveBufferingState(force: true)
                self.evaluateStallWatchdog()
            } catch is CancellationError {
                // Superseded load() or cancelled Task — never surface as user-facing error.
                if self.streamGeneration == generation {
                    self.isLoadInFlight = false
                }
                return
            } catch {
                guard !Task.isCancelled, self.streamGeneration == generation else { return }
                self.isLoadInFlight = false
                self.isLoading = false
                let info = self.engine?.errorInfo
                let message = info?.message ?? error.localizedDescription
                self.handleLoadOrPlaybackError(message: message, errorInfo: info, generation: generation)
            }
        }
        setLoadTask(task)
        return generation
    }

    /// Updates custom HTTP headers mid-session (e.g. rotating cookies/tokens) without restarting playback.
    @discardableResult
    func updateRequestHeaders(_ headers: [String: String]) -> RequestHeaderUpdateOutcome {
        if var config = lastLoadConfiguration {
            config.httpHeaders = headers
            lastLoadConfiguration = config
        }
        return engine?.updateRequestHeaders(headers) ?? .noActiveSession
    }

    /// Rebuilds the video pipeline after returning from background suspension when required.
    func restoreForegroundVideoIfNeeded() {
        guard let engine, engine.needsForegroundVideoRestore else { return }
        let generation = streamGeneration
        engine.nativeAudioSessionActivationEnabled = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await engine.reloadAtCurrentPosition()
                guard !Task.isCancelled, self.streamGeneration == generation else { return }
                self.applyActiveRateToEngine()
                self.configureNativeRemoteHLSIfNeeded()
                self.refreshPiPControllerIfNeeded()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.streamGeneration == generation else { return }
                let info = self.engine?.errorInfo
                self.handleLoadOrPlaybackError(
                    message: info?.message ?? error.localizedDescription,
                    errorInfo: info,
                    generation: generation
                )
            }
        }
        setLoadTask(task)
    }

    // MARK: - Playback Transport Controls

    /// Starts or resumes playback. When in `.ended` terminal state (where `AetherEngine.play()`
    /// is a no-op), transparently reloads from `0` using the last URL & configuration.
    func play() {
        guard let engine else { return }
        shouldPlayWhenReady = true
        errorMessage = nil
        errorInfo = nil

        if engine.state == .ended || hasReachedPlaybackEnd {
            replayFrom(seconds: 0, autoPlay: true)
            return
        }

        if engine.needsForegroundVideoRestore {
            restoreForegroundVideoIfNeeded()
            return
        }

        engine.nativeAudioSessionActivationEnabled = true
        isInternalTransportAction = true
        engine.play()
        applyActiveRateToEngine()
        isInternalTransportAction = false

        isPlaying = true
        updateEffectiveBufferingState(force: true)
        evaluateStallWatchdog()
    }

    func pause() {
        shouldPlayWhenReady = false
        temporaryBoostRate = nil
        isInternalTransportAction = true
        engine?.pause()
        isInternalTransportAction = false

        isPlaying = false
        updateEffectiveBufferingState(force: true)
        cancelStallWatchdog()
    }

    func togglePlayPause() {
        if isPlaying || playbackState == .playing {
            pause()
        } else {
            play()
        }
    }

    func setPreferredRate(_ newRate: Float) {
        preferredRate = Self.sanitizeRate(newRate)
    }

    /// Activates temporary long-press playback boost (e.g. 2x / 3x, clamped to `maxSupportedRate`).
    func beginTemporaryBoost(rate boostRate: Float) {
        let sanitized = Self.sanitizeRate(boostRate)
        temporaryBoostRate = sanitized
        applyActiveRateToEngine()
    }

    /// Ends temporary long-press playback boost and restores `preferredRate`.
    func endTemporaryBoost(restorePlaying: Bool? = nil) {
        guard temporaryBoostRate != nil else { return }
        temporaryBoostRate = nil
        let shouldPlay = restorePlaying ?? shouldPlayWhenReady
        if shouldPlay {
            applyActiveRateToEngine()
        } else {
            pause()
        }
    }

    // MARK: - Scrubbing & Ultra-Fast Keyframe-Snap Seeking

    func beginScrub() {
        isScrubbing = true
        seekStabilizer.beginScrub()
        evaluateStallWatchdog()
    }

    func endScrubWithoutSeek() {
        isScrubbing = false
        seekStabilizer.endScrubWithoutSeek()
        evaluateStallWatchdog()
        releaseScrubPreviewDecoders()
    }

    /// Frees 4K scrub preview decoders immediately (non-blocking wrapper).
    func releaseScrubPreviewDecoders() {
        guard let engine else { return }
        engine.clearResidentPreviewFrames()
        Task { @MainActor [weak engine] in
            await engine?.releaseScrubPreviewDecoders()
        }
    }

    /// Async variant of `releaseScrubPreviewDecoders()`.
    func releaseScrubPreviewDecodersAsync() async {
        guard let engine else { return }
        engine.clearResidentPreviewFrames()
        await engine.releaseScrubPreviewDecoders()
    }

    /// Seeks to `seconds` with keyframe-fast `exact: false` by default (never `.zero` on scrub!).
    /// - Integrates `RelaySeekStabilizer` anti-snapback so 10 Hz clock updates never jump backward.
    /// - Transparently reloads at `seconds` if the engine is currently in `.ended` terminal state.
    /// - On `nativeRemoteHLS` (`.remoteBypass`) with `exact == false` and a ready item, applies
    ///   `RelayAdaptiveBufferPolicy.noteSeek()` (1.5s buffer) + `RelayVideoSeekConfig.fastKeyframe` (`±2.0s`).
    @discardableResult
    func seek(
        to seconds: Double,
        exact: Bool = false,
        shouldResume: Bool? = nil,
        completion: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) -> UInt64 {
        let clamped = clampSeekTarget(seconds)
        let targetResume = shouldResume ?? shouldPlayWhenReady
        shouldPlayWhenReady = targetResume
        isScrubbing = false
        currentTime = clamped

        let seekToken = seekStabilizer.commitSeek(target: clamped, now: nowProvider())
        adaptiveBufferPolicy.noteSeek()
        throughputEstimator.reset()
        boundSpeedTracker?.reset()

        cancelSeekTask()

        guard let engine else {
            completion?(false)
            return seekToken
        }

        // `.ended` is terminal in AetherEngine (`seek` is a no-op) — reload transparently at target!
        if engine.state == .ended || hasReachedPlaybackEnd {
            replayFrom(seconds: clamped, autoPlay: targetResume)
            completion?(true)
            return seekToken
        }

        // If caller explicitly requested paused landing (`shouldResume: false`), pause engine up front
        // so playback does not continue running during or after the seek.
        if !targetResume {
            temporaryBoostRate = nil
            if engine.state == .playing || engine.state == .seeking || engine.state == .loading || isPlaying {
                isInternalTransportAction = true
                engine.pause()
                isInternalTransportAction = false
                isPlaying = false
            }
        }

        let generation = streamGeneration

        // Fast keyframe-snapping path on nativeRemoteHLS (`AVPlayer` bypass) when item is ready.
        if !exact,
           videoRoute == .remoteBypass,
           let avPlayer = engine.currentAVPlayer,
           let item = engine.currentAVPlayerItem,
           item.status == .readyToPlay {
            item.cancelPendingSeeks()
            adaptiveBufferPolicy.apply(to: item)
            updateEffectiveBufferingState(force: true)
            evaluateStallWatchdog()

            RelayVideoSeekConfig.fastKeyframe.seek(player: avPlayer, to: clamped) { [weak self] finished in
                guard let self, self.streamGeneration == generation else { return }
                self.seekStabilizer.markSeekCompletion(token: seekToken, finished: finished, now: self.nowProvider())
                guard seekToken == self.seekStabilizer.activeToken else { return }
                if targetResume && self.shouldPlayWhenReady {
                    self.isInternalTransportAction = true
                    self.engine?.play()
                    self.applyActiveRateToEngine()
                    self.isInternalTransportAction = false
                } else if !targetResume && !self.shouldPlayWhenReady && (self.engine?.state == .playing || self.isPlaying) {
                    self.isInternalTransportAction = true
                    self.engine?.pause()
                    self.isInternalTransportAction = false
                    self.isPlaying = false
                }
                self.updateEffectiveBufferingState(force: true)
                self.evaluateStallWatchdog()
                completion?(finished)
            }
            return seekToken
        }

        // Standard AetherEngine seek (loopback fMP4 cache-hit, SW keyframe-snap, pre-ready stash, or exact).
        if videoRoute == .remoteBypass, let item = engine.currentAVPlayerItem {
            adaptiveBufferPolicy.apply(to: item)
        }
        updateEffectiveBufferingState(force: true)
        evaluateStallWatchdog()

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await engine.seek(to: clamped, exact: exact)
            guard !Task.isCancelled, self.streamGeneration == generation else { return }
            self.seekStabilizer.markSeekCompletion(token: seekToken, finished: true, now: self.nowProvider())
            guard seekToken == self.seekStabilizer.activeToken else { return }
            if targetResume && self.shouldPlayWhenReady && self.engine?.state == .paused {
                self.isInternalTransportAction = true
                self.engine?.play()
                self.applyActiveRateToEngine()
                self.isInternalTransportAction = false
            } else if !targetResume && !self.shouldPlayWhenReady && (self.engine?.state == .playing || self.isPlaying) {
                self.isInternalTransportAction = true
                self.engine?.pause()
                self.isInternalTransportAction = false
                self.isPlaying = false
            }
            self.updateEffectiveBufferingState(force: true)
            self.evaluateStallWatchdog()
            completion?(true)
        }
        setSeekTask(task)
        return seekToken
    }

    // MARK: - Stop & Teardown

    func stop(clearCallbacks: Bool = true) {
        isDetachedForPiP = false
        if Self.activePiPCoordinator === self {
            Self.activePiPCoordinator = nil
        }

        stopPiPAndReleaseController()
        releasePiPRetainedSurface()

        advanceStreamGeneration()
        preparedForLoadGeneration = nil
        cancelManagedTasks()
        cancelStallWatchdog()
        removeRemoteHLSStallObserver()

        isLoadInFlight = false
        isLoading = false
        isPlaying = false
        isBuffering = false
        isSeeking = false
        isScrubbing = false
        shouldPlayWhenReady = false
        hasReachedPlaybackEnd = false
        isRestoringFromPiP = false
        temporaryBoostRate = nil
        rebufferProgress = nil
        didReportErrorForGeneration = false
        lastReportedBuffering = nil

        seekStabilizer.reset()
        adaptiveBufferPolicy.resetForNewStream()
        throughputEstimator.reset()
        liveTelemetry = nil
        liveThroughputBytesPerSecond = 0
        formattedLiveSpeed = nil
        bufferedTime = 0
        bufferedAheadSeconds = 0
        residentRanges = []

        if let engine {
            engine.pictureInPictureActive = false
            engine.clearResidentPreviewFrames()
            engine.stop()
        }

        if clearCallbacks {
            self.clearCallbacks()
            boundSpeedTracker = nil
        } else {
            boundSpeedTracker?.reset()
        }
    }

    func clearCallbacks() {
        onTimeUpdate = nil
        onDurationChanged = nil
        onBufferedTimeUpdate = nil
        onBufferingChanged = nil
        onPlaybackStateChanged = nil
        onTelemetryUpdate = nil
        onError = nil
        onStallTimeout = nil
        onPlaybackEnded = nil
        onPlaybackPausedExternally = nil
        onPlaybackResumedExternally = nil
        onPiPStarted = nil
        onPiPStopped = nil
        onRestoreFromPiP = nil
    }

    // MARK: - Dual-Path Picture-in-Picture (Native AVPlayerLayer + SoftwarePiPSource)

    func startPiP() {
        refreshPiPControllerIfNeeded()
        guard let pip = pipController, !pip.isPictureInPictureActive else { return }
        pip.startPictureInPicture()
    }

    func stopPiP() {
        guard let pip = pipController, pip.isPictureInPictureActive else { return }
        pip.stopPictureInPicture()
    }

    func togglePiP() {
        refreshPiPControllerIfNeeded()
        guard let pip = pipController else { return }
        if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        } else {
            pip.startPictureInPicture()
        }
    }

    func clearRestoringFromPiPFlag() {
        isRestoringFromPiP = false
    }

    /// Detaches view-scoped callbacks when a player view dismisses while PiP is active,
    /// retaining this coordinator globally so PiP continues seamlessly without leaking views.
    func detachForPiP(
        onRestore: (@MainActor () -> Void)? = nil,
        onStopped: (@MainActor () -> Void)? = nil
    ) {
        isDetachedForPiP = true
        onTimeUpdate = nil
        onDurationChanged = nil
        onBufferedTimeUpdate = nil
        onBufferingChanged = nil
        onPlaybackStateChanged = nil
        onTelemetryUpdate = nil
        onError = nil
        onStallTimeout = nil
        onPlaybackEnded = nil
        onPlaybackPausedExternally = nil
        onPlaybackResumedExternally = nil
        boundSpeedTracker = nil
        if let onRestore {
            onRestoreFromPiP = onRestore
        }
        if let onStopped {
            onPiPStopped = onStopped
        }
        Self.registerActivePiP(self)
    }

    /// Reattaches a PiP-hosted coordinator back to a newly presented fullscreen player view.
    func reattachFromPiP() {
        isDetachedForPiP = false
        if isPiPActive && !isRestoringFromPiP {
            pipController?.stopPictureInPicture()
        }
        isRestoringFromPiP = false
    }

    func refreshPiPControllerIfNeeded() {
        guard let engine, AVPictureInPictureController.isPictureInPictureSupported() else {
            if !isPiPActive {
                teardownPiPControllerOnly()
            }
            return
        }

        // Software path (`SoftwarePiPSource`): rebuild on every `$softwarePiPSource` change.
        if let swSource = engine.softwarePiPSource {
            let swID = ObjectIdentifier(swSource)
            if activePiPMode != .software || activeSoftwarePiPSourceID != swID || pipController == nil {
                teardownPiPControllerOnly()
                if let controller = swSource.makePictureInPictureController() {
                    installPiPController(controller, mode: .software, nativeLayer: nil, softwareSourceID: swID)
                }
            }
            return
        }

        // Native path (`AVPlayerLayer`): survives item swaps; recreated after stop() + load().
        if let playerLayer = engine.nativePlayerLayer {
            if activePiPMode != .native || activeNativePiPLayer !== playerLayer || pipController == nil {
                if !isPiPActive {
                    teardownPiPControllerOnly()
                    if let controller = AVPictureInPictureController(playerLayer: playerLayer) {
                        installPiPController(controller, mode: .native, nativeLayer: playerLayer, softwareSourceID: nil)
                    }
                }
            }
            return
        }

        if !isPiPActive {
            teardownPiPControllerOnly()
        }
    }

    // MARK: - Scrub Frame Extractor Factory

    /// Creates a `RelayScrubFrameExtractor` adapter backed by this coordinator's `AetherEngine`
    /// local cache (`supportsCacheBackedStills == true`), with optional local HLS segment decoding
    /// (`ParkHLSCacheProxy.cachedSegmentFileURL(atSeconds:)`) and optional remote frame fallback.
    func makeScrubFrameExtractor(
        cacheIdentifier: String? = nil,
        maxWidth: Int = 320,
        refined: Bool = false,
        localSegmentResolver: RelayAetherFrameExtractorAdapter.LocalSegmentResolver? = nil,
        fallbackFrameFetcher: RelayAetherFrameExtractorAdapter.FallbackFrameFetcher? = nil
    ) -> RelayAetherFrameExtractorAdapter {
        let resolvedId = cacheIdentifier
            ?? lastLoadedURL?.absoluteString
            ?? "relay.aether.stream.\(streamGeneration)"
        return RelayAetherFrameExtractorAdapter(
            coordinator: self,
            cacheIdentifier: resolvedId,
            maxWidth: maxWidth,
            refined: refined,
            localSegmentResolver: localSegmentResolver,
            fallbackFrameFetcher: fallbackFrameFetcher
        )
    }

    // MARK: - Recovery Policy Convenience Helpers

    func resetRecoveryState() {
        recoveryPolicy.resetAll()
    }

    func resetReconnectAttempts() {
        recoveryPolicy.resetReconnectAttempts()
    }

    func consumeNextReconnectDelay() -> TimeInterval? {
        recoveryPolicy.nextReconnectDelay()
    }

    func markStreamTried(_ index: Int) {
        recoveryPolicy.markStreamTried(index)
    }

    func selectNextUntriedStream(currentIndex: Int, totalCount: Int) -> Int? {
        recoveryPolicy.selectNextUntriedStream(currentIndex: currentIndex, totalCount: totalCount)
    }

    // MARK: - Deterministic Time & Telemetry Ingestion (Unit-Testable Entry Points)

    @discardableResult
    func processClockTimeUpdate(
        _ reportedSeconds: Double,
        now: TimeInterval? = nil
    ) -> Bool {
        let timestamp = now ?? nowProvider()
        let safeCur = (reportedSeconds.isFinite && reportedSeconds >= 0) ? reportedSeconds : 0
        bufferedAheadSeconds = max(0, bufferedTime - safeCur)

        let activelyPlaying = shouldPlayWhenReady && isPlaying && !isBuffering
        adaptiveBufferPolicy.notePlaybackProgress(
            isPlaying: activelyPlaying,
            isBuffering: isBuffering,
            now: timestamp
        )
        if videoRoute == .remoteBypass, let item = engine?.currentAVPlayerItem {
            adaptiveBufferPolicy.apply(to: item)
        }
        if adaptiveBufferPolicy.phase == .steady {
            recoveryPolicy.resetReconnectAttempts()
        }

        guard seekStabilizer.shouldAcceptTimeUpdate(safeCur, now: timestamp) else {
            return false
        }

        currentTime = safeCur
        onTimeUpdate?(safeCur, effectiveDurationSeconds, bufferedTime)
        return true
    }

    @discardableResult
    func ingestLiveTelemetry(
        _ telemetry: LiveTelemetry?,
        route: VideoRoute? = nil,
        now: TimeInterval? = nil
    ) -> Double {
        let timestamp = now ?? nowProvider()
        liveTelemetry = telemetry
        let effectiveRoute = route ?? videoRoute
        let sample = RelayAetherTelemetryBridge.sample(from: telemetry, route: effectiveRoute)

        let bps: Double
        switch sample {
        case .cumulativeBytes(let totalBytes, let fallbackBitrateBps):
            bps = throughputEstimator.record(
                totalBytes: totalBytes,
                at: timestamp,
                observedBitrateFallback: fallbackBitrateBps
            )
        case .instantBytesPerSecond(let instantBps):
            bps = throughputEstimator.recordInstantRate(instantBps, at: timestamp)
        case .idle:
            bps = throughputEstimator.recordInstantRate(0, at: timestamp)
        }

        liveThroughputBytesPerSecond = bps
        formattedLiveSpeed = RelayNetworkSpeedFormatter.formatOptional(bytesPerSecond: bps)

        if let tracker = boundSpeedTracker, tracker.isTracking, bps > 0 {
            tracker.ingestExternalThroughput(bytesPerSecond: bps, at: timestamp)
        }

        onTelemetryUpdate?(telemetry, bps)
        return bps
    }

    // MARK: - Combine Engine Observation

    private func setupEngineSubscriptions() {
        guard let engine else { return }

        engine.$state
            .sink { [weak self] newState in
                MainActor.assumeIsolated {
                    self?.handleEngineStateChange(newState)
                }
            }
            .store(in: &cancellables)

        engine.$playbackPhase
            .sink { [weak self] phase in
                MainActor.assumeIsolated {
                    self?.handlePlaybackPhaseChange(phase)
                }
            }
            .store(in: &cancellables)

        engine.$isBuffering
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateEffectiveBufferingState()
                }
            }
            .store(in: &cancellables)

        engine.$rebufferProgress
            .sink { [weak self] progress in
                MainActor.assumeIsolated {
                    self?.rebufferProgress = progress
                }
            }
            .store(in: &cancellables)

        engine.$duration
            .sink { [weak self] newDuration in
                MainActor.assumeIsolated {
                    self?.handleDurationChange(newDuration)
                }
            }
            .store(in: &cancellables)

        engine.$residentRanges
            .sink { [weak self] ranges in
                MainActor.assumeIsolated {
                    self?.residentRanges = ranges
                }
            }
            .store(in: &cancellables)

        engine.$isSeeking
            .sink { [weak self] seeking in
                MainActor.assumeIsolated {
                    self?.isSeeking = seeking
                }
            }
            .store(in: &cancellables)

        engine.$isSessionReady
            .sink { [weak self] ready in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isSessionReady = ready
                    if ready {
                        self.applyActiveRateToEngine()
                        self.configureNativeRemoteHLSIfNeeded()
                        self.refreshPiPControllerIfNeeded()
                    }
                }
            }
            .store(in: &cancellables)

        engine.$hasFirstFrameReadyForDisplay
            .sink { [weak self] firstFrame in
                MainActor.assumeIsolated {
                    self?.hasFirstFrameReadyForDisplay = firstFrame
                }
            }
            .store(in: &cancellables)

        engine.$videoRoute
            .sink { [weak self] route in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.videoRoute = route
                    self.configureNativeRemoteHLSIfNeeded()
                    self.refreshPiPControllerIfNeeded()
                }
            }
            .store(in: &cancellables)

        engine.$errorInfo
            .sink { [weak self] info in
                MainActor.assumeIsolated {
                    self?.errorInfo = info
                }
            }
            .store(in: &cancellables)

        engine.$currentAVPlayer
            .sink { [weak self] player in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let player, let tracker = self.boundSpeedTracker {
                        tracker.attach(player: player)
                    }
                    self.configureNativeRemoteHLSIfNeeded()
                    self.refreshPiPControllerIfNeeded()
                }
            }
            .store(in: &cancellables)

        engine.$currentAVPlayerItem
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.configureNativeRemoteHLSIfNeeded()
                }
            }
            .store(in: &cancellables)

        engine.$softwarePiPSource
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshPiPControllerIfNeeded()
                }
            }
            .store(in: &cancellables)

        engine.clock.$currentTime
            .sink { [weak self] seconds in
                MainActor.assumeIsolated {
                    self?.processClockTimeUpdate(seconds)
                }
            }
            .store(in: &cancellables)

        engine.clock.$bufferedPosition
            .sink { [weak self] bufferedPos in
                MainActor.assumeIsolated {
                    self?.handleBufferedPositionChange(bufferedPos)
                }
            }
            .store(in: &cancellables)

        engine.diagnostics.$liveTelemetry
            .sink { [weak self] telemetry in
                MainActor.assumeIsolated {
                    self?.ingestLiveTelemetry(telemetry)
                }
            }
            .store(in: &cancellables)
    }

    private func handleEngineStateChange(_ newState: PlaybackState) {
        let previousState = playbackState
        playbackState = newState

        switch newState {
        case .idle:
            isLoading = false
            isPlaying = false
            isSeeking = false
            cancelStallWatchdog()

        case .loading:
            isLoading = true
            isPlaying = false
            hasReachedPlaybackEnd = false

        case .playing:
            let externalResume = (previousState == .paused && !isLoadInFlight && !isInternalTransportAction && !shouldPlayWhenReady)
            isLoading = false
            isPlaying = true
            isSeeking = false
            hasReachedPlaybackEnd = false
            errorMessage = nil
            errorInfo = nil
            if externalResume {
                shouldPlayWhenReady = true
                onPlaybackResumedExternally?()
            }

        case .paused:
            let externalPause = (previousState == .playing && !isLoadInFlight && !isInternalTransportAction && shouldPlayWhenReady)
            isPlaying = false
            if !isLoadInFlight {
                isLoading = false
            }
            if externalPause {
                shouldPlayWhenReady = false
                temporaryBoostRate = nil
                onPlaybackPausedExternally?()
            }

        case .seeking:
            isSeeking = true

        case .ended:
            isLoading = false
            isPlaying = false
            isSeeking = false
            shouldPlayWhenReady = false
            temporaryBoostRate = nil
            cancelStallWatchdog()
            let didJustEnd = !hasReachedPlaybackEnd
            hasReachedPlaybackEnd = true
            if didJustEnd {
                onPlaybackEnded?()
            }

        case .error(let rawMessage):
            isLoading = false
            isPlaying = false
            isSeeking = false
            shouldPlayWhenReady = false
            temporaryBoostRate = nil
            cancelStallWatchdog()
            let message = engine?.errorInfo?.message ?? rawMessage
            handleLoadOrPlaybackError(message: message, errorInfo: engine?.errorInfo, generation: streamGeneration)
        }

        updateEffectiveBufferingState()
        evaluateStallWatchdog()
        onPlaybackStateChanged?(newState)
    }

    private func handlePlaybackPhaseChange(_ phase: PlaybackPhase) {
        playbackPhase = phase
        if case .stalled = phase, videoRoute == .remoteBypass {
            adaptiveBufferPolicy.noteStall()
            if let item = engine?.currentAVPlayerItem {
                adaptiveBufferPolicy.apply(to: item)
            }
        }
        updateEffectiveBufferingState()
        evaluateStallWatchdog()
    }

    private func handleDurationChange(_ reportedDuration: Double) {
        let safeDur = (reportedDuration.isFinite && reportedDuration > 0) ? reportedDuration : 0
        guard safeDur > 0 else { return }
        duration = safeDur
        if !isUsingRemux {
            lastKnownDuration = max(lastKnownDuration, safeDur)
        }
        onDurationChanged?(safeDur)
    }

    private func handleBufferedPositionChange(_ reportedBuffered: Double) {
        let safeBuffered = (reportedBuffered.isFinite && reportedBuffered > 0) ? reportedBuffered : 0
        bufferedTime = safeBuffered
        bufferedAheadSeconds = max(0, safeBuffered - currentTime)
        onBufferedTimeUpdate?(safeBuffered)
    }

    private func computeEffectiveBuffering() -> Bool {
        guard let engine else { return false }
        if isLoadInFlight {
            return shouldPlayWhenReady
        }
        switch engine.state {
        case .idle, .ended, .error:
            return false
        case .loading:
            return shouldPlayWhenReady
        case .paused:
            return isLoadInFlight && shouldPlayWhenReady
        case .seeking:
            return shouldPlayWhenReady
        case .playing:
            if engine.isBuffering {
                return true
            }
            switch playbackPhase {
            case .rebuffering, .stalled:
                return true
            default:
                return false
            }
        }
    }

    private func updateEffectiveBufferingState(force: Bool = false) {
        let buffering = computeEffectiveBuffering()
        isBuffering = buffering
        if force || lastReportedBuffering != buffering {
            lastReportedBuffering = buffering
            onBufferingChanged?(buffering)
        }
    }

    // MARK: - Native Remote HLS Adaptive Buffer Configuration

    private func configureNativeRemoteHLSIfNeeded() {
        removeRemoteHLSStallObserver()
        guard let engine,
              videoRoute == .remoteBypass,
              let item = engine.currentAVPlayerItem else {
            return
        }
        adaptiveBufferPolicy.apply(to: item)

        let generation = streamGeneration
        let token = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.streamGeneration == generation else { return }
                self.adaptiveBufferPolicy.noteStall()
                if let activeItem = self.engine?.currentAVPlayerItem {
                    self.adaptiveBufferPolicy.apply(to: activeItem)
                }
                self.updateEffectiveBufferingState(force: true)
                self.evaluateStallWatchdog()
            }
        }
        let tokenBox = RelayAetherNotificationBox(token: token)
        remoteStallObserverLock.withLock { $0 = tokenBox }
    }

    private func removeRemoteHLSStallObserver() {
        if let existing = remoteStallObserverLock.withLock({ current -> RelayAetherNotificationBox? in
            let box = current
            current = nil
            return box
        }) {
            NotificationCenter.default.removeObserver(existing.token)
        }
    }

    // MARK: - Gated Stall Watchdog

    func evaluateStallWatchdog() {
        let shouldRun = recoveryPolicy.shouldRunStallWatchdog(
            shouldPlayWhenReady: shouldPlayWhenReady,
            isBuffering: isBuffering || isLoading,
            isScrubbing: isScrubbing
        )
        guard shouldRun, engine != nil, lastLoadedURL != nil else {
            cancelStallWatchdog()
            return
        }
        guard !isStallWatchdogActive else { return }

        let generation = streamGeneration
        let timeout = recoveryPolicy.stallWatchdogTimeout
        isStallWatchdogActive = true

        let task = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(timeout))
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.streamGeneration == generation else { return }
            self.watchdogTaskLock.withLock { $0 = nil }
            self.isStallWatchdogActive = false

            let stillStalled = self.recoveryPolicy.shouldRunStallWatchdog(
                shouldPlayWhenReady: self.shouldPlayWhenReady,
                isBuffering: self.isBuffering || self.isLoading,
                isScrubbing: self.isScrubbing
            )
            guard stillStalled else { return }

            self.adaptiveBufferPolicy.noteStall()
            if self.videoRoute == .remoteBypass, let item = self.engine?.currentAVPlayerItem {
                self.adaptiveBufferPolicy.apply(to: item)
            }
            self.onStallTimeout?("视频流缓冲超时")
        }
        watchdogTaskLock.withLock { $0 = task }
    }

    func cancelStallWatchdog() {
        let existing = watchdogTaskLock.withLock { current -> Task<Void, Never>? in
            let task = current
            current = nil
            return task
        }
        existing?.cancel()
        isStallWatchdogActive = false
    }

    // MARK: - PiP Delegate Handlers

    fileprivate func handlePiPWillStart() {
        engine?.pictureInPictureActive = true
        isPiPActive = true
        Self.registerActivePiP(self)
        onPiPStarted?()
    }

    fileprivate func handlePiPDidStop() {
        engine?.pictureInPictureActive = false
        isPiPActive = false
        releasePiPRetainedSurface()
        if Self.activePiPCoordinator === self {
            Self.activePiPCoordinator = nil
        }
        refreshPiPControllerIfNeeded()
        onPiPStopped?()

        if isDetachedForPiP && !isRestoringFromPiP {
            stop()
        }
    }

    fileprivate func handlePiPFailedToStart(_ error: Error) {
        engine?.pictureInPictureActive = false
        isPiPActive = false
        isRestoringFromPiP = false
        releasePiPRetainedSurface()
        if Self.activePiPCoordinator === self {
            Self.activePiPCoordinator = nil
        }
        if isDetachedForPiP {
            stop()
        }
    }

    fileprivate func handlePiPRestoreUIRequest() {
        isRestoringFromPiP = true
        onRestoreFromPiP?()
    }

    // MARK: - Internal Helpers

    private static func registerActivePiP(_ coordinator: RelayAetherPlaybackCoordinator) {
        if let existing = activePiPCoordinator, existing !== coordinator {
            existing.stop()
        }
        activePiPCoordinator = coordinator
    }

    private func installPiPController(
        _ controller: AVPictureInPictureController,
        mode: RelayAetherPiPMode,
        nativeLayer: AVPlayerLayer?,
        softwareSourceID: ObjectIdentifier?
    ) {
        controller.delegate = pipDelegateProxy
        controller.canStartPictureInPictureAutomaticallyFromInline = canStartPiPAutomaticallyFromInline
        pipController = controller
        activePiPMode = mode
        activeNativePiPLayer = nativeLayer
        activeSoftwarePiPSourceID = softwareSourceID
        isPiPPossible = controller.isPictureInPicturePossible

        pipPossibleObservation?.invalidate()
        pipPossibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.new, .initial]) { [weak self] _, change in
            guard let possible = change.newValue else { return }
            Task { @MainActor in
                self?.isPiPPossible = possible
            }
        }
    }

    private func teardownPiPControllerOnly() {
        pipPossibleObservation?.invalidate()
        pipPossibleObservation = nil
        pipController?.delegate = nil
        pipController = nil
        activePiPMode = .none
        activeNativePiPLayer = nil
        activeSoftwarePiPSourceID = nil
        isPiPPossible = false
    }

    private func stopPiPAndReleaseController() {
        if let pip = pipController, pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        }
        teardownPiPControllerOnly()
        isPiPActive = false
    }

    private func releasePiPRetainedSurface() {
        if let retained = pipRetainedSurfaceView {
            engine?.unbind(view: retained)
            pipRetainedSurfaceView = nil
        }
    }

    private func replayFrom(seconds: Double, autoPlay: Bool) {
        guard let url = lastLoadedURL else { return }
        var config = lastLoadConfiguration ?? RelayAetherLoadConfiguration.autoDetect(url: url)
        config.autoplay = autoPlay
        load(
            url: url,
            startPosition: seconds > 0.5 ? seconds : 0,
            configuration: config,
            playbackRate: preferredRate
        )
    }

    private func applyActiveRateToEngine() {
        guard let engine else { return }
        let target = Self.sanitizeRate(effectiveRate)
        engine.setRate(target)
    }

    private func handleLoadOrPlaybackError(
        message: String,
        errorInfo info: PlaybackErrorInfo?,
        generation: UInt64
    ) {
        guard streamGeneration == generation, !didReportErrorForGeneration else { return }
        didReportErrorForGeneration = true
        cancelStallWatchdog()
        errorInfo = info
        errorMessage = message
        isLoading = false
        isPlaying = false
        isBuffering = false
        lastReportedBuffering = false
        onBufferingChanged?(false)
        onError?(message, info)
    }

    private func clampSeekTarget(_ seconds: Double) -> Double {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let maxDur = effectiveDurationSeconds
        return maxDur > 0 ? min(seconds, maxDur) : seconds
    }

    private static func sanitizeRate(_ rate: Float) -> Float {
        guard rate.isFinite, rate > 0 else { return 1.0 }
        return min(max(0.25, rate), 4.0)
    }

    private func advanceStreamGeneration() {
        streamGeneration &+= 1
        if streamGeneration == 0 {
            streamGeneration = 1
        }
    }

    private func setLoadTask(_ task: Task<Void, Never>?) {
        let previous = loadTaskLock.withLock { current -> Task<Void, Never>? in
            let existing = current
            current = task
            return existing
        }
        previous?.cancel()
    }

    private func setSeekTask(_ task: Task<Void, Never>?) {
        let previous = seekTaskLock.withLock { current -> Task<Void, Never>? in
            let existing = current
            current = task
            return existing
        }
        previous?.cancel()
    }

    private func cancelSeekTask() {
        setSeekTask(nil)
    }

    private func cancelManagedTasks() {
        setLoadTask(nil)
        setSeekTask(nil)
    }
}

// MARK: - SwiftUI Render Surface Wrapper

/// SwiftUI render surface binding an `AetherPlayerView` to a `RelayAetherPlaybackCoordinator`.
/// Handles coordinator swaps, live `videoGravity` updates, and PiP-safe unbinding on dismiss.
struct RelayAetherPlayerSurface: UIViewRepresentable {
    let coordinator: RelayAetherPlaybackCoordinator
    var videoGravity: AVLayerVideoGravity? = nil

    @MainActor
    final class SurfaceCoordinator {
        weak var playbackCoordinator: RelayAetherPlaybackCoordinator?
    }

    func makeCoordinator() -> SurfaceCoordinator {
        SurfaceCoordinator()
    }

    func makeUIView(context: Context) -> AetherPlayerView {
        let view = AetherPlayerView(frame: .zero)
        view.backgroundColor = .black
        context.coordinator.playbackCoordinator = coordinator
        if let videoGravity {
            coordinator.videoGravity = videoGravity
        }
        coordinator.bindSurfaceView(view)
        return view
    }

    func updateUIView(_ uiView: AetherPlayerView, context: Context) {
        if let previous = context.coordinator.playbackCoordinator, previous !== coordinator {
            previous.unbindSurfaceView(uiView)
        }
        context.coordinator.playbackCoordinator = coordinator
        if let videoGravity, coordinator.videoGravity != videoGravity {
            coordinator.videoGravity = videoGravity
        }
        coordinator.bindSurfaceView(uiView)
    }

    static func dismantleUIView(_ uiView: AetherPlayerView, coordinator: SurfaceCoordinator) {
        coordinator.playbackCoordinator?.unbindSurfaceView(uiView)
        coordinator.playbackCoordinator = nil
    }
}

// MARK: - Cached Frame Extraction Adapter (`RelayScrubFrameExtractor`)

/// Bounded LRU pool of `FrameExtractor` actors for locally cached HLS `.ts`/`.m4s` segment files
/// so repeated scrubs within the same segment reuse one warm FFmpeg decoder and evicted files close immediately.
private actor RelaySegmentFrameExtractorPool {
    private let maxExtractors: Int
    private var extractors: [URL: FrameExtractor] = [:]
    private var order: [URL] = []

    init(maxExtractors: Int = 4) {
        self.maxExtractors = max(1, maxExtractors)
    }

    func extractor(for url: URL, httpHeaders: [String: String] = [:]) async -> FrameExtractor {
        if let existing = extractors[url] {
            if let idx = order.firstIndex(of: url) {
                order.remove(at: idx)
                order.append(url)
            }
            return existing
        }

        let created = FrameExtractor(url: url, httpHeaders: httpHeaders)
        extractors[url] = created
        order.append(url)

        while order.count > maxExtractors {
            let evictedURL = order.removeFirst()
            if let evicted = extractors.removeValue(forKey: evictedURL) {
                await evicted.shutdown()
            }
        }
        return created
    }

    func shutdownAll() async {
        let active = Array(extractors.values)
        extractors.removeAll()
        order.removeAll()
        for extractor in active {
            await extractor.shutdown()
        }
    }
}

/// `Sendable` scrub frame extractor adapter conforming to `RelayScrubFrameExtractor`.
/// Resolution order:
/// 1. `AetherEngine` cache-backed stills (`scrubPreviewFrame` -> `scrubThumbnail`) when
///    `engine.supportsCacheBackedStills == true` (loopback VOD / software / local file).
/// 2. Local cached HLS `.ts`/`.m4s` segment decoding via `FrameExtractor(url:)` using an injected
///    `localSegmentResolver` (e.g. `ParkHLSCacheProxy.shared.cachedSegmentFileURL(atSeconds:)`).
/// 3. Optional asynchronous fallback fetcher (e.g. server `/api/tg/frame/:chatId/:msgId?t=...`).
final class RelayAetherFrameExtractorAdapter: RelayScrubFrameExtractor, @unchecked Sendable {
    typealias LocalSegmentResolver = @Sendable (Double) async -> (url: URL, localOffset: Double)?
    typealias FallbackFrameFetcher = @Sendable (Double, Double) async -> UIImage?

    let cacheIdentifier: String
    let maxWidth: Int
    let refined: Bool

    private weak var coordinator: RelayAetherPlaybackCoordinator?
    private let localSegmentResolver: LocalSegmentResolver?
    private let fallbackFrameFetcher: FallbackFrameFetcher?
    private let segmentPool = RelaySegmentFrameExtractorPool(maxExtractors: 4)
    private let generationLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    init(
        coordinator: RelayAetherPlaybackCoordinator?,
        cacheIdentifier: String,
        maxWidth: Int = 320,
        refined: Bool = false,
        localSegmentResolver: LocalSegmentResolver? = nil,
        fallbackFrameFetcher: FallbackFrameFetcher? = nil
    ) {
        self.coordinator = coordinator
        self.cacheIdentifier = cacheIdentifier
        self.maxWidth = max(64, maxWidth)
        self.refined = refined
        self.localSegmentResolver = localSegmentResolver
        self.fallbackFrameFetcher = fallbackFrameFetcher
    }

    deinit {
        let pool = segmentPool
        Task {
            await pool.shutdownAll()
        }
    }

    func cancelPending() {
        generationLock.withLock { gen in
            gen &+= 1
            if gen == 0 { gen = 1 }
        }
    }

    func extractFrame(at seconds: Double, duration: Double) async -> UIImage? {
        guard seconds.isFinite else { return nil }
        let clampedSeconds: Double = {
            let nonNegative = max(0, seconds)
            return (duration.isFinite && duration > 0) ? min(nonNegative, duration) : nonNegative
        }()

        let requestGen = beginRequestGeneration()
        let isCancelledCheck: @Sendable () -> Bool = { [weak self] in
            guard let self else { return true }
            return self.isCancelled(generation: requestGen)
        }

        guard !Task.isCancelled, !isCancelledCheck() else { return nil }

        // Path 1: AetherEngine cache-backed stills (loopback VOD / software / local file)
        if let cgImage = await extractFromAetherCache(
            at: clampedSeconds,
            isCancelled: isCancelledCheck
        ) {
            guard !Task.isCancelled, !isCancelledCheck() else { return nil }
            return UIImage(cgImage: cgImage)
        }

        guard !Task.isCancelled, !isCancelledCheck() else { return nil }

        // Path 2: Local cached HLS segment file decoded via AetherEngine FrameExtractor
        if let resolver = localSegmentResolver,
           let segment = await resolver(clampedSeconds) {
            guard !Task.isCancelled, !isCancelledCheck() else { return nil }
            let extractor = await segmentPool.extractor(for: segment.url)
            guard !Task.isCancelled, !isCancelledCheck() else { return nil }

            let offset = (segment.localOffset.isFinite && segment.localOffset > 0) ? segment.localOffset : 0
            if let cgImage = await extractor.thumbnail(at: offset, maxWidth: maxWidth) {
                guard !Task.isCancelled, !isCancelledCheck() else { return nil }
                return UIImage(cgImage: cgImage)
            }
            if offset > 0, !Task.isCancelled, !isCancelledCheck(),
               let cgImage = await extractor.thumbnail(at: 0, maxWidth: maxWidth) {
                guard !Task.isCancelled, !isCancelledCheck() else { return nil }
                return UIImage(cgImage: cgImage)
            }
        }

        guard !Task.isCancelled, !isCancelledCheck() else { return nil }

        // Path 3: Optional fallback fetcher (e.g. Telegram server /api/tg/frame?t=...)
        if let fallbackFrameFetcher {
            let image = await fallbackFrameFetcher(clampedSeconds, duration)
            guard !Task.isCancelled, !isCancelledCheck() else { return nil }
            return image
        }

        return nil
    }

    /// Shuts down all cached local-segment `FrameExtractor` instances and releases AetherEngine's
    /// scrub preview decoders immediately.
    func shutdown() async {
        cancelPending()
        await segmentPool.shutdownAll()
        await releaseCoordinatorDecoders()
    }

    // MARK: - Internal Helpers

    private func beginRequestGeneration() -> UInt64 {
        generationLock.withLock { gen in
            gen &+= 1
            if gen == 0 { gen = 1 }
            return gen
        }
    }

    private func isCancelled(generation: UInt64) -> Bool {
        generationLock.withLock { $0 != generation }
    }

    @MainActor
    private func extractFromAetherCache(
        at seconds: Double,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> CGImage? {
        guard let engine = coordinator?.engine, engine.supportsCacheBackedStills else {
            return nil
        }
        if let frame = await engine.scrubPreviewFrame(
            atSeconds: seconds,
            refined: refined,
            maxWidth: maxWidth,
            isCancelled: isCancelled
        ) {
            return frame.image
        }
        guard !Task.isCancelled, !isCancelled() else { return nil }
        return await engine.scrubThumbnail(atSeconds: seconds, maxWidth: maxWidth)
    }

    @MainActor
    private func releaseCoordinatorDecoders() async {
        await coordinator?.releaseScrubPreviewDecodersAsync()
    }
}
