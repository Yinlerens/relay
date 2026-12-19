import AVFoundation
import Observation
import os
import SwiftUI
import UIKit

// MARK: - Media Time Formatting

enum RelayMediaTimeFormatter {
    static func formatTimestamp(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%02d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    static func formatDelta(_ deltaSeconds: Double) -> String {
        guard deltaSeconds.isFinite else { return "+00:00" }
        let rounded = Int(deltaSeconds.rounded())
        if rounded == 0 {
            return "+00:00"
        }
        let sign = rounded > 0 ? "+" : "-"
        let absTotal = abs(rounded)
        let hours = absTotal / 3600
        let minutes = (absTotal % 3600) / 60
        let secs = absTotal % 60
        if hours > 0 {
            return String(format: "%@%02d:%02d:%02d", sign, hours, minutes, secs)
        }
        return String(format: "%@%02d:%02d", sign, minutes, secs)
    }
}

// MARK: - Scrub Bar State Machine (Pure Math & Invariants)

/// Deterministic, unit-testable state machine governing scrub gestures,
/// `[0, lockedDuration]` clamping, NaN/Inf/zero-duration guards, cancellation restore,
/// and duration locking while dragging.
struct RelayScrubBarStateMachine: Equatable, Sendable {
    private(set) var isScrubbing: Bool = false
    private(set) var lockedDuration: Double = 0
    private(set) var scrubSeconds: Double = 0
    private(set) var originalSeconds: Double = 0
    private(set) var progress: Double = 0

    static func sanitizeSeconds(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return 0 }
        return value
    }

    static func clamp(_ seconds: Double, duration: Double) -> Double {
        let safeDuration = sanitizeSeconds(duration)
        guard safeDuration > 0, seconds.isFinite else { return 0 }
        return min(max(0, seconds), safeDuration)
    }

    static func progress(for seconds: Double, duration: Double) -> Double {
        let safeDuration = sanitizeSeconds(duration)
        guard safeDuration > 0, seconds.isFinite else { return 0 }
        return min(max(0, seconds / safeDuration), 1.0)
    }

    /// Computes VoiceOver / keyboard adjustable step (`±5%` capped at `±10s`, minimum `1s` when duration >= 1s).
    static func steppedTime(currentTime: Double, duration: Double, forward: Bool) -> Double? {
        let safeDuration = sanitizeSeconds(duration)
        guard safeDuration > 0 else { return nil }
        let rawStep = min(10.0, max(min(1.0, safeDuration), safeDuration * 0.05))
        let delta = forward ? rawStep : -rawStep
        let base = clamp(currentTime, duration: safeDuration)
        return clamp(base + delta, duration: safeDuration)
    }

    /// Begins scrubbing at an arbitrary track fraction `[0, 1]` (supports tap-to-jump and drag-from-anywhere).
    /// Locks `lockedDuration` for the entire scrub session so external updates cannot shift the range.
    @discardableResult
    mutating func begin(atFraction fraction: Double, currentTime: Double, duration: Double) -> Double? {
        let safeDuration = Self.sanitizeSeconds(duration)
        guard safeDuration > 0 else { return nil }
        lockedDuration = safeDuration
        originalSeconds = Self.clamp(currentTime, duration: safeDuration)
        isScrubbing = true

        let clampedFraction = fraction.isFinite ? min(max(0, fraction), 1.0) : 0
        progress = clampedFraction
        scrubSeconds = Self.clamp(clampedFraction * safeDuration, duration: safeDuration)
        return scrubSeconds
    }

    @discardableResult
    mutating func update(atFraction fraction: Double) -> Double? {
        guard isScrubbing, lockedDuration.isFinite, lockedDuration > 0 else { return nil }
        let clampedFraction = fraction.isFinite ? min(max(0, fraction), 1.0) : 0
        progress = clampedFraction
        scrubSeconds = Self.clamp(clampedFraction * lockedDuration, duration: lockedDuration)
        return scrubSeconds
    }

    @discardableResult
    mutating func commit(atFraction fraction: Double? = nil) -> Double? {
        guard isScrubbing else { return nil }
        if let fraction, lockedDuration.isFinite, lockedDuration > 0 {
            let clampedFraction = fraction.isFinite ? min(max(0, fraction), 1.0) : progress
            progress = clampedFraction
            scrubSeconds = Self.clamp(clampedFraction * lockedDuration, duration: lockedDuration)
        }
        let committed = Self.clamp(scrubSeconds, duration: lockedDuration)
        isScrubbing = false
        return committed
    }

    @discardableResult
    mutating func cancel() -> Double {
        isScrubbing = false
        let restored = Self.clamp(originalSeconds, duration: lockedDuration)
        scrubSeconds = restored
        progress = Self.progress(for: restored, duration: lockedDuration)
        return restored
    }

    /// Syncs external playback state when NOT actively scrubbing.
    /// While `isScrubbing == true`, `lockedDuration` and `scrubSeconds` remain untouched.
    mutating func updateExternalPlayback(currentTime: Double, duration: Double) {
        guard !isScrubbing else { return }
        let safeDuration = Self.sanitizeSeconds(duration)
        lockedDuration = safeDuration
        scrubSeconds = Self.clamp(currentTime, duration: safeDuration)
        progress = Self.progress(for: scrubSeconds, duration: safeDuration)
    }
}

// MARK: - Preview Bubble Edge-Clamping Layout

/// Pure horizontal layout math ensuring the scrub preview popover never overflows
/// portrait or landscape track bounds while keeping its bottom pointer aligned to `pointerX`.
struct RelayScrubPreviewLayout: Equatable, Sendable {
    let pointerX: CGFloat
    let clampedCenterX: CGFloat
    let arrowOffsetX: CGFloat

    static func compute(
        progress: Double,
        trackWidth: CGFloat,
        bubbleWidth: CGFloat,
        edgePadding: CGFloat = 8,
        arrowCornerInset: CGFloat = 12
    ) -> RelayScrubPreviewLayout {
        let safeProgress = progress.isFinite ? min(max(0, progress), 1.0) : 0
        let safeWidth = trackWidth.isFinite ? max(0, trackWidth) : 0
        return compute(
            pointerX: CGFloat(safeProgress) * safeWidth,
            trackWidth: safeWidth,
            bubbleWidth: bubbleWidth,
            edgePadding: edgePadding,
            arrowCornerInset: arrowCornerInset
        )
    }

    static func compute(
        pointerX: CGFloat,
        trackWidth: CGFloat,
        bubbleWidth: CGFloat,
        edgePadding: CGFloat = 8,
        arrowCornerInset: CGFloat = 12
    ) -> RelayScrubPreviewLayout {
        let safeTrack = trackWidth.isFinite ? max(0, trackWidth) : 0
        let safeBubble = bubbleWidth.isFinite ? max(0, bubbleWidth) : 0
        let safePadding = edgePadding.isFinite ? max(0, edgePadding) : 8
        let rawPointer = pointerX.isFinite ? min(max(0, pointerX), safeTrack) : 0

        let clampedCenter: CGFloat
        if safeTrack <= safeBubble + safePadding * 2 {
            clampedCenter = safeTrack / 2
        } else {
            let minCenter = safeBubble / 2 + safePadding
            let maxCenter = max(minCenter, safeTrack - safeBubble / 2 - safePadding)
            clampedCenter = min(max(rawPointer, minCenter), maxCenter)
        }

        let maxArrowOffset = max(0, safeBubble / 2 - arrowCornerInset)
        let rawArrowOffset = rawPointer - clampedCenter
        let clampedArrowOffset = min(max(rawArrowOffset, -maxArrowOffset), maxArrowOffset)

        return RelayScrubPreviewLayout(
            pointerX: rawPointer,
            clampedCenterX: clampedCenter,
            arrowOffsetX: clampedArrowOffset
        )
    }

    static let defaultTrackHeight: CGFloat = 44
    static let defaultVerticalGapAboveTrackBounds: CGFloat = 4

    /// Deterministic vertical offset used with `.overlay(alignment: .bottomLeading)` + `.fixedSize()`.
    /// Lifts the popover's bottom pointer tip strictly above the 44pt scrub track (`-48pt` by default),
    /// ensuring zero overlap with the scrub thumb/track and zero drop into bottom toolbars
    /// for both fixed-height video thumbnails and variable-height audio subtitle previews.
    static func verticalOffset(
        trackHeight: CGFloat = defaultTrackHeight,
        gapAboveTrackBounds: CGFloat = defaultVerticalGapAboveTrackBounds
    ) -> CGFloat {
        let safeTrack = trackHeight.isFinite ? max(0, trackHeight) : defaultTrackHeight
        let safeGap = gapAboveTrackBounds.isFinite ? max(0, gapAboveTrackBounds) : defaultVerticalGapAboveTrackBounds
        return -(safeTrack + safeGap)
    }
}

// MARK: - Storyboard Sprite-Sheet Manifest & 0ms Preview Provider

/// Single tile frame entry inside a server-generated sprite-sheet storyboard.
struct RelayStoryboardFrame: Codable, Equatable, Sendable {
    let time: Double
    let x: Int
    let y: Int
    let w: Int
    let h: Int

    init(time: Double, x: Int, y: Int, w: Int, h: Int) {
        self.time = time
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }
}

/// JSON manifest matching Relay's `/api/tg/storyboard/:chatId/:msgId` contract.
struct RelayStoryboardManifest: Codable, Equatable, Sendable {
    let status: String
    let cacheKey: String
    let duration: Double
    let thumbWidth: Int
    let thumbHeight: Int
    let cols: Int
    let rows: Int
    let count: Int
    let intervalSeconds: Double
    let sheetUrl: String?
    let frames: [RelayStoryboardFrame]

    var isReady: Bool {
        status == "ready" && !frames.isEmpty
    }

    var isGenerating: Bool {
        status == "generating"
    }

    var isUnavailable: Bool {
        status == "unavailable"
    }

    init(
        status: String = "ready",
        cacheKey: String = "",
        duration: Double = 0,
        thumbWidth: Int = 160,
        thumbHeight: Int = 90,
        cols: Int = 0,
        rows: Int = 0,
        count: Int? = nil,
        intervalSeconds: Double = 0,
        sheetUrl: String? = nil,
        frames: [RelayStoryboardFrame] = []
    ) {
        self.status = status
        self.cacheKey = cacheKey
        self.duration = duration
        self.thumbWidth = thumbWidth
        self.thumbHeight = thumbHeight
        self.cols = cols
        self.rows = rows
        self.count = count ?? frames.count
        self.intervalSeconds = intervalSeconds
        self.sheetUrl = sheetUrl
        self.frames = frames
    }

    private enum CodingKeys: String, CodingKey {
        case status
        case cacheKey
        case duration
        case thumbWidth
        case thumbHeight
        case cols
        case rows
        case count
        case intervalSeconds
        case sheetUrl
        case frames
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.status = try container.decodeIfPresent(String.self, forKey: .status) ?? "unavailable"
        self.cacheKey = try container.decodeIfPresent(String.self, forKey: .cacheKey) ?? ""
        self.duration = try container.decodeIfPresent(Double.self, forKey: .duration) ?? 0
        self.thumbWidth = try container.decodeIfPresent(Int.self, forKey: .thumbWidth) ?? 160
        self.thumbHeight = try container.decodeIfPresent(Int.self, forKey: .thumbHeight) ?? 90
        self.cols = try container.decodeIfPresent(Int.self, forKey: .cols) ?? 0
        self.rows = try container.decodeIfPresent(Int.self, forKey: .rows) ?? 0
        let decodedFrames = try container.decodeIfPresent([RelayStoryboardFrame].self, forKey: .frames) ?? []
        self.frames = decodedFrames
        self.count = try container.decodeIfPresent(Int.self, forKey: .count) ?? decodedFrames.count
        self.intervalSeconds = try container.decodeIfPresent(Double.self, forKey: .intervalSeconds) ?? 0
        self.sheetUrl = try container.decodeIfPresent(String.self, forKey: .sheetUrl)
    }
}

/// Synchronous 0ms sprite-sheet storyboard preview provider.
/// Binary-searches the nearest frame for any timestamp `seconds` and crops directly
/// from the backing `CGImage` via `cgImage.cropping(to:)`, caching sliced `UIImage`s
/// by frame index so repeated scrubs hit memory in nanoseconds.
@MainActor
@Observable
final class RelayStoryboardPreviewProvider {
    private(set) var isReady: Bool = false
    private(set) var revision: UInt64 = 0
    private(set) var manifest: RelayStoryboardManifest? = nil
    private(set) var cacheKey: String = ""
    private(set) var frameCount: Int = 0

    @ObservationIgnored private var spriteCGImage: CGImage? = nil
    @ObservationIgnored private var sortedFrames: [RelayStoryboardFrame] = []
    @ObservationIgnored private var coordinateScale: CGFloat = 1.0
    @ObservationIgnored private var imageScale: CGFloat = 1.0
    @ObservationIgnored private var slicedCache: [Int: UIImage] = [:]

    init() {}

    init(manifest: RelayStoryboardManifest, spriteSheet: UIImage) {
        load(manifest: manifest, spriteSheet: spriteSheet)
    }

    init(cgImage: CGImage, frames: [RelayStoryboardFrame], cacheKey: String = "") {
        load(cgImage: cgImage, frames: frames, cacheKey: cacheKey)
    }

    var cachedSliceCount: Int {
        slicedCache.count
    }

    /// Loads a decoded `UIImage` sprite sheet paired with its `RelayStoryboardManifest`.
    func load(manifest: RelayStoryboardManifest, spriteSheet: UIImage) {
        guard let cgImage = Self.extractCGImage(from: spriteSheet) else {
            clear()
            return
        }
        let sanitized = Self.sanitizeAndSortFrames(manifest.frames)
        guard !sanitized.isEmpty else {
            clear()
            return
        }
        let scale = Self.effectiveCoordinateScale(
            spriteSheetScale: spriteSheet.scale,
            cgImageWidth: cgImage.width,
            cgImageHeight: cgImage.height,
            frames: sanitized
        )
        self.manifest = manifest
        self.cacheKey = manifest.cacheKey
        self.spriteCGImage = cgImage
        self.sortedFrames = sanitized
        self.coordinateScale = scale
        self.imageScale = scale
        self.slicedCache.removeAll(keepingCapacity: true)
        self.frameCount = sanitized.count
        self.isReady = true
        self.revision &+= 1
    }

    /// Loads a raw `CGImage` sprite sheet with explicit pixel-coordinate frame rects.
    func load(cgImage: CGImage, frames: [RelayStoryboardFrame], cacheKey: String = "") {
        let sanitized = Self.sanitizeAndSortFrames(frames)
        guard !sanitized.isEmpty else {
            clear()
            return
        }
        self.manifest = nil
        self.cacheKey = cacheKey
        self.spriteCGImage = cgImage
        self.sortedFrames = sanitized
        self.coordinateScale = 1.0
        self.imageScale = 1.0
        self.slicedCache.removeAll(keepingCapacity: true)
        self.frameCount = sanitized.count
        self.isReady = true
        self.revision &+= 1
    }

    /// Clears the loaded sprite sheet and releases all cached slices.
    func clear() {
        let hadState = isReady || spriteCGImage != nil || !sortedFrames.isEmpty || !slicedCache.isEmpty
        spriteCGImage = nil
        sortedFrames.removeAll()
        slicedCache.removeAll()
        manifest = nil
        cacheKey = ""
        frameCount = 0
        coordinateScale = 1.0
        imageScale = 1.0
        isReady = false
        if hadState {
            revision &+= 1
        }
    }

    /// Pure binary search returning the nearest frame index for `seconds` in ascending `sortedFrames`.
    nonisolated static func nearestFrameIndex(
        for seconds: Double,
        in sortedFrames: [RelayStoryboardFrame]
    ) -> Int? {
        guard !sortedFrames.isEmpty else { return nil }
        guard seconds.isFinite else { return 0 }
        if seconds <= sortedFrames[0].time {
            return 0
        }
        let lastIdx = sortedFrames.count - 1
        if seconds >= sortedFrames[lastIdx].time {
            return lastIdx
        }

        var lo = 0
        var hi = lastIdx
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if sortedFrames[mid].time < seconds {
                lo = mid + 1
            } else {
                hi = mid
            }
        }

        let prev = lo - 1
        let distPrev = abs(seconds - sortedFrames[prev].time)
        let distCurr = abs(sortedFrames[lo].time - seconds)
        return distPrev <= distCurr ? prev : lo
    }

    func frameIndex(at seconds: Double) -> Int? {
        Self.nearestFrameIndex(for: seconds, in: sortedFrames)
    }

    func frameMetadata(at seconds: Double) -> RelayStoryboardFrame? {
        guard let idx = Self.nearestFrameIndex(for: seconds, in: sortedFrames) else {
            return nil
        }
        return sortedFrames[idx]
    }

    /// Synchronously slices (or returns cached) the nearest storyboard tile in 0ms.
    func frame(at seconds: Double) -> UIImage? {
        guard isReady,
              let cgImage = spriteCGImage,
              let idx = Self.nearestFrameIndex(for: seconds, in: sortedFrames) else {
            return nil
        }
        if let cached = slicedCache[idx] {
            return cached
        }

        let entry = sortedFrames[idx]
        let imageBounds = CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
        let cropRect = CGRect(
            x: CGFloat(entry.x) * coordinateScale,
            y: CGFloat(entry.y) * coordinateScale,
            width: CGFloat(entry.w) * coordinateScale,
            height: CGFloat(entry.h) * coordinateScale
        )
        .integral
        .intersection(imageBounds)

        guard !cropRect.isEmpty,
              cropRect.width >= 1,
              cropRect.height >= 1,
              let cropped = cgImage.cropping(to: cropRect) else {
            return nil
        }

        let slice = UIImage(cgImage: cropped, scale: imageScale, orientation: .up)
        slicedCache[idx] = slice
        return slice
    }

    private static func extractCGImage(from image: UIImage) -> CGImage? {
        if let cg = image.cgImage {
            return cg
        }
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale > 0 ? image.scale : 1.0
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return rendered.cgImage
    }

    private static func sanitizeAndSortFrames(_ frames: [RelayStoryboardFrame]) -> [RelayStoryboardFrame] {
        let valid = frames.filter { $0.time.isFinite && $0.w > 0 && $0.h > 0 && $0.x >= 0 && $0.y >= 0 }
        guard valid.count > 1 else { return valid }
        var isSorted = true
        for i in 1..<valid.count where valid[i].time < valid[i - 1].time {
            isSorted = false
            break
        }
        return isSorted ? valid : valid.sorted { $0.time < $1.time }
    }

    private static func effectiveCoordinateScale(
        spriteSheetScale: CGFloat,
        cgImageWidth: Int,
        cgImageHeight: Int,
        frames: [RelayStoryboardFrame]
    ) -> CGFloat {
        guard spriteSheetScale > 1.0 else { return 1.0 }
        var maxRight = 0
        var maxBottom = 0
        for frame in frames {
            maxRight = max(maxRight, frame.x + frame.w)
            maxBottom = max(maxBottom, frame.y + frame.h)
        }
        let pointWidth = CGFloat(cgImageWidth) / spriteSheetScale
        let pointHeight = CGFloat(cgImageHeight) / spriteSheetScale
        if CGFloat(maxRight) <= pointWidth + 1 && CGFloat(maxBottom) <= pointHeight + 1 {
            return spriteSheetScale
        }
        return 1.0
    }
}

// MARK: - Pluggable Asynchronous Frame Extractor Protocol

/// Pluggable asynchronous video frame extractor (e.g. `AetherEngine.FrameExtractor`,
/// locally cached HLS `.ts`/`.m4s` segment decoder, or server `/api/tg/frame?t=...` endpoint).
/// Conformers must be `Sendable` and cancel-safe under rapid scrub preemption.
protocol RelayScrubFrameExtractor: Sendable {
    /// Stable identifier for the current media stream/source. When this changes,
    /// `RelayVideoThumbnailProvider` flushes its 64-frame LRU cache.
    var cacheIdentifier: String { get }

    /// Extracts a real video frame near `seconds` for a media item of total `duration`.
    /// Returning `nil` signals a transient extraction miss (triggers soft cooldown rather than permanent bricking).
    func extractFrame(at seconds: Double, duration: Double) async -> UIImage?

    /// Preempts/cancels any in-flight extraction work on rapid scrub moves, scrub end, or teardown.
    func cancelPending()
}

extension RelayScrubFrameExtractor {
    var cacheIdentifier: String {
        String(reflecting: Self.self)
    }

    func cancelPending() {}
}

// MARK: - Thumbnail Bucketing & Bounded LRU Cache Policy

/// Deterministic bucketing and LRU eviction policy (`bucketStep = max(1.0, duration / 120.0)`,
/// capacity `64`) preventing redundant video frame decodes while scrubbing.
struct RelayVideoThumbnailBucketPolicy: Equatable, Sendable {
    let maxCapacity: Int

    init(maxCapacity: Int = 64) {
        self.maxCapacity = max(1, maxCapacity)
    }

    static func bucketStep(for duration: Double) -> Double {
        guard duration.isFinite, duration > 0 else { return 1.0 }
        return max(1.0, duration / 120.0)
    }

    static func bucketIndex(for seconds: Double, duration: Double) -> Int {
        guard duration.isFinite, duration > 0 else { return 0 }
        let clamped = (seconds.isFinite && seconds > 0) ? min(seconds, duration) : 0
        let step = bucketStep(for: duration)
        return max(0, Int((clamped / step).rounded()))
    }

    static func bucketTimestamp(for seconds: Double, duration: Double) -> Double {
        guard duration.isFinite, duration > 0 else { return 0 }
        let step = bucketStep(for: duration)
        let index = bucketIndex(for: seconds, duration: duration)
        return min(max(0, Double(index) * step), duration)
    }
}

/// Pure, `Sendable` LRU cache backed by an ordered key array + dictionary.
struct RelayThumbnailLRUStore<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    let capacity: Int
    private var storage: [Key: Value] = [:]
    private var order: [Key] = [] // oldest first, most recently used last

    init(capacity: Int = 64) {
        self.capacity = max(1, capacity)
    }

    var count: Int { storage.count }
    var isEmpty: Bool { storage.isEmpty }
    var keysInOrder: [Key] { order }

    func contains(_ key: Key) -> Bool {
        storage[key] != nil
    }

    mutating func get(_ key: Key) -> Value? {
        guard let value = storage[key] else { return nil }
        promote(key)
        return value
    }

    mutating func set(_ key: Key, value: Value) {
        if storage[key] != nil {
            storage[key] = value
            promote(key)
            return
        }
        storage[key] = value
        order.append(key)
        while order.count > capacity {
            let evicted = order.removeFirst()
            storage.removeValue(forKey: evicted)
        }
    }

    mutating func removeAll() {
        storage.removeAll()
        order.removeAll()
    }

    private mutating func promote(_ key: Key) {
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
            order.append(key)
        }
    }
}

// MARK: - @MainActor 3-Tier Thumbnail Provider (Swift 6 Strict Concurrency)

private final class RelayImageGeneratorDriver: @unchecked Sendable {
    let generator: AVAssetImageGenerator

    @MainActor
    init(asset: AVAsset, maximumSize: CGSize) {
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = maximumSize
        gen.requestedTimeToleranceBefore = CMTime(seconds: 1.5, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 1.5, preferredTimescale: 600)
        self.generator = gen
    }

    func generateCGImage(at time: CMTime) async throws -> CGImage {
        let result = try await generator.image(at: time)
        return result.image
    }

    func cancelAll() {
        generator.cancelAllCGImageGeneration()
    }
}

/// Strictly `@MainActor`-isolated 3-tier video preview thumbnail provider:
/// - **Tier 1**: `RelayStoryboardPreviewProvider` — 0ms synchronous sprite-sheet slice (highest priority).
/// - **Tier 2**: Custom `RelayScrubFrameExtractor` — 60ms debounced, 64-frame LRU cache, resilient soft cooldown (never permanently bricks on transient errors).
/// - **Tier 3**: `AVAssetImageGenerator` — for local/file URLs or non-HLS assets when no custom extractor is provided, 64-frame LRU cache, ignoring cancellation/interruption errors (`NSURLErrorCancelled`, `AVError.operationInterrupted`).
/// Never substitutes a static movie/video cover poster when no real video frame is available.
@MainActor
@Observable
final class RelayVideoThumbnailProvider {
    enum ResolutionTier: String, Equatable, Sendable {
        case none
        case storyboard
        case customExtractor
        case avAssetGenerator
    }

    private(set) var currentThumbnail: UIImage? = nil
    private(set) var isCircuitBroken: Bool = false
    private(set) var consecutiveFailureCount: Int = 0
    private(set) var isGenerating: Bool = false
    private(set) var activeResolutionTier: ResolutionTier = .none
    private(set) var isExtractorInCooldown: Bool = false

    @ObservationIgnored let debounceDuration: Duration
    @ObservationIgnored let maxConsecutiveFailures: Int
    @ObservationIgnored let maximumSize: CGSize
    @ObservationIgnored let bucketPolicy: RelayVideoThumbnailBucketPolicy
    @ObservationIgnored let extractorCooldownThreshold: Int
    @ObservationIgnored let extractorCooldownBase: TimeInterval
    @ObservationIgnored let extractorCooldownMax: TimeInterval

    @ObservationIgnored private var storyboardProvider: RelayStoryboardPreviewProvider? = nil
    @ObservationIgnored private var storyboardRevision: UInt64? = nil
    @ObservationIgnored private var storyboardCacheKey: String? = nil
    @ObservationIgnored private var wasStoryboardReady: Bool = false

    @ObservationIgnored private var frameExtractor: (any RelayScrubFrameExtractor)? = nil
    @ObservationIgnored private var extractorIdentifier: String? = nil
    @ObservationIgnored private var extractorConsecutiveFailures: Int = 0
    @ObservationIgnored private var extractorCooldownUntil: TimeInterval? = nil

    @ObservationIgnored private var asset: AVAsset? = nil
    @ObservationIgnored private var assetIdentifier: String? = nil
    @ObservationIgnored private var circuitBrokenAssetIdentifier: String? = nil
    @ObservationIgnored private var enableFramePreview: Bool = true
    @ObservationIgnored private var lastValidThumbnail: UIImage? = nil

    @ObservationIgnored private var generatorDriver: RelayImageGeneratorDriver? = nil
    @ObservationIgnored private var lruStore: RelayThumbnailLRUStore<Int, UIImage>
    @ObservationIgnored private var activeBucket: Int? = nil
    @ObservationIgnored private var requestGeneration: UInt64 = 0
    @ObservationIgnored private let nowProvider: @Sendable () -> TimeInterval

    @ObservationIgnored private let pendingTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    @ObservationIgnored private let generatorLock = OSAllocatedUnfairLock<RelayImageGeneratorDriver?>(initialState: nil)
    @ObservationIgnored private let extractorLock = OSAllocatedUnfairLock<(any RelayScrubFrameExtractor)?>(initialState: nil)

    init(
        debounceDuration: Duration = .milliseconds(60),
        maxConsecutiveFailures: Int = 2,
        maximumSize: CGSize = CGSize(width: 320, height: 180),
        cacheCapacity: Int = 64,
        extractorCooldownThreshold: Int = 3,
        extractorCooldownBase: TimeInterval = 0.75,
        extractorCooldownMax: TimeInterval = 6.0,
        nowProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.debounceDuration = debounceDuration
        self.maxConsecutiveFailures = max(1, maxConsecutiveFailures)
        self.maximumSize = maximumSize
        self.bucketPolicy = RelayVideoThumbnailBucketPolicy(maxCapacity: cacheCapacity)
        self.lruStore = RelayThumbnailLRUStore(capacity: self.bucketPolicy.maxCapacity)
        self.extractorCooldownThreshold = max(1, extractorCooldownThreshold)
        self.extractorCooldownBase = (extractorCooldownBase.isFinite && extractorCooldownBase > 0) ? extractorCooldownBase : 0.75
        self.extractorCooldownMax = max(self.extractorCooldownBase, extractorCooldownMax.isFinite ? extractorCooldownMax : 6.0)
        self.nowProvider = nowProvider
    }

    deinit {
        let task = pendingTaskLock.withLock { current -> Task<Void, Never>? in
            let existing = current
            current = nil
            return existing
        }
        task?.cancel()

        let extractor = extractorLock.withLock { current -> (any RelayScrubFrameExtractor)? in
            let existing = current
            current = nil
            return existing
        }
        extractor?.cancelPending()

        let driver = generatorLock.withLock { current -> RelayImageGeneratorDriver? in
            let existing = current
            current = nil
            return existing
        }
        if let driver {
            Task { @MainActor in
                driver.cancelAll()
            }
        }
    }

    var cachedBucketCount: Int {
        lruStore.count
    }

    func cachedThumbnail(forBucket bucket: Int) -> UIImage? {
        lruStore.get(bucket)
    }

    static func isHLSAsset(_ asset: AVAsset) -> Bool {
        guard let urlAsset = asset as? AVURLAsset else { return false }
        if urlAsset.url.pathExtension.lowercased() == "m3u8" {
            return true
        }
        return urlAsset.url.absoluteString.lowercased().contains(".m3u8")
    }

    static func isLocalFileAsset(_ asset: AVAsset) -> Bool {
        guard let urlAsset = asset as? AVURLAsset else { return true }
        return urlAsset.url.isFileURL
    }

    /// Returns `true` for benign preemption/cancellation errors that must NOT count as real decode failures.
    nonisolated static func isCancellationOrInterruptionError(_ error: any Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if let avError = error as? AVError, avError.code == .operationInterrupted {
            return true
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return true
        }
        if nsError.domain == AVFoundationErrorDomain
            && nsError.code == AVError.Code.operationInterrupted.rawValue {
            return true
        }
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? any Error {
            return isCancellationOrInterruptionError(underlying)
        }
        return false
    }

    private static func identifier(for asset: AVAsset?) -> String? {
        guard let asset else { return nil }
        if let urlAsset = asset as? AVURLAsset {
            return urlAsset.url.absoluteString
        }
        return String(ObjectIdentifier(asset).hashValue)
    }

    /// Configures or updates the 3-tier preview sources (`storyboardProvider` -> `frameExtractor` -> `asset`).
    /// `fallbackPoster` is retained only for source-level backward compatibility and is intentionally
    /// ignored so static cover posters are never rendered as fake video scrub frames.
    func configure(
        asset: AVAsset? = nil,
        enableFramePreview: Bool = true,
        fallbackPoster: UIImage? = nil,
        storyboardProvider: RelayStoryboardPreviewProvider? = nil,
        frameExtractor: (any RelayScrubFrameExtractor)? = nil
    ) {
        _ = fallbackPoster
        let newAssetId = Self.identifier(for: asset)
        let newExtractorId = frameExtractor?.cacheIdentifier
        let newStoryboardRevision = storyboardProvider?.revision
        let newStoryboardCacheKey = storyboardProvider?.cacheKey
        let newStoryboardReady = storyboardProvider?.isReady ?? false

        let previousExtractor = self.frameExtractor
        let assetChanged = (newAssetId != assetIdentifier) || (self.asset !== asset)
        let extractorChanged = (newExtractorId != extractorIdentifier)
        let storyboardObjectChanged = (self.storyboardProvider !== storyboardProvider)
        let storyboardRevisionChanged = (newStoryboardRevision != storyboardRevision)
        let storyboardKeyChanged = (newStoryboardCacheKey != storyboardCacheKey)
        let storyboardDroppedOrSwitched = (wasStoryboardReady && !newStoryboardReady)
            || (wasStoryboardReady && storyboardRevisionChanged)
            || (storyboardKeyChanged && !(storyboardCacheKey?.isEmpty ?? true))
            || (storyboardObjectChanged && storyboardKeyChanged)
        let enableChanged = (self.enableFramePreview != enableFramePreview)

        self.storyboardProvider = storyboardProvider
        self.storyboardRevision = newStoryboardRevision
        self.storyboardCacheKey = newStoryboardCacheKey
        self.wasStoryboardReady = newStoryboardReady
        self.frameExtractor = frameExtractor
        self.extractorIdentifier = newExtractorId
        extractorLock.withLock { $0 = frameExtractor }

        let needsTier3Generator: Bool = {
            guard enableFramePreview, !newStoryboardReady, frameExtractor == nil, let asset else {
                return false
            }
            return !Self.isHLSAsset(asset) && !(newAssetId != nil && newAssetId == circuitBrokenAssetIdentifier)
        }()

        if !assetChanged
            && !extractorChanged
            && !storyboardObjectChanged
            && !storyboardRevisionChanged
            && !enableChanged
            && (!needsTier3Generator || generatorDriver != nil) {
            refreshActiveResolutionTier()
            return
        }

        let mediaSourceSwitched = assetChanged || extractorChanged || storyboardDroppedOrSwitched
        if mediaSourceSwitched {
            cancelPendingTaskOnly()
            previousExtractor?.cancelPending()
            generatorDriver?.cancelAll()
            generatorDriver = nil
            generatorLock.withLock { $0 = nil }
            lruStore.removeAll()
            lastValidThumbnail = nil
            currentThumbnail = nil
            consecutiveFailureCount = 0
            extractorConsecutiveFailures = 0
            extractorCooldownUntil = nil
            isExtractorInCooldown = false
            activeBucket = nil
        } else if enableChanged || newStoryboardReady || frameExtractor != nil {
            cancelPendingTaskOnly()
            previousExtractor?.cancelPending()
            generatorDriver?.cancelAll()
            if !enableFramePreview {
                generatorDriver = nil
                generatorLock.withLock { $0 = nil }
                currentThumbnail = nil
            }
        }

        self.asset = asset
        self.assetIdentifier = newAssetId
        self.enableFramePreview = enableFramePreview

        guard enableFramePreview else {
            isCircuitBroken = (asset != nil && frameExtractor == nil && !newStoryboardReady)
            currentThumbnail = nil
            activeResolutionTier = .none
            return
        }

        // Tier 1: Ready sprite-sheet storyboard takes highest priority (0ms synchronous slice)
        if newStoryboardReady {
            isCircuitBroken = false
            generatorDriver?.cancelAll()
            generatorDriver = nil
            generatorLock.withLock { $0 = nil }
            activeResolutionTier = .storyboard
            return
        }

        // Tier 2: Custom pluggable frame extractor (no AVAssetImageGenerator competition)
        if frameExtractor != nil {
            isCircuitBroken = false
            generatorDriver?.cancelAll()
            generatorDriver = nil
            generatorLock.withLock { $0 = nil }
            activeResolutionTier = .customExtractor
            return
        }

        // Tier 3: AVAssetImageGenerator fallback for local/file or non-HLS assets
        guard let asset else {
            isCircuitBroken = false
            generatorDriver?.cancelAll()
            generatorDriver = nil
            generatorLock.withLock { $0 = nil }
            activeResolutionTier = .none
            return
        }

        if Self.isHLSAsset(asset) || (newAssetId != nil && newAssetId == circuitBrokenAssetIdentifier) {
            isCircuitBroken = true
            generatorDriver?.cancelAll()
            generatorDriver = nil
            generatorLock.withLock { $0 = nil }
            currentThumbnail = lastValidThumbnail
            activeResolutionTier = .none
            return
        }

        isCircuitBroken = false
        if generatorDriver == nil {
            let driver = RelayImageGeneratorDriver(asset: asset, maximumSize: maximumSize)
            self.generatorDriver = driver
            generatorLock.withLock { $0 = driver }
        }
        activeResolutionTier = .avAssetGenerator
    }

    /// Requests a preview frame at `seconds` for a media item of `duration`.
    /// Priority: Tier 1 storyboard (0ms) -> Tier 2 custom extractor (60ms debounce + 64-LRU + soft cooldown)
    /// -> Tier 3 `AVAssetImageGenerator` (60ms debounce + 64-LRU + cancellation-safe).
    func requestThumbnail(at seconds: Double, duration: Double) {
        guard duration.isFinite, duration > 0 else {
            currentThumbnail = lastValidThumbnail
            return
        }

        guard enableFramePreview else {
            currentThumbnail = nil
            activeResolutionTier = .none
            return
        }

        // Tier 1: 0ms synchronous sprite-sheet slice (checked live even if storyboard finished loading mid-scrub)
        if let storyboard = storyboardProvider, storyboard.isReady {
            if let slice = storyboard.frame(at: seconds) {
                cancelPendingTaskOnly()
                frameExtractor?.cancelPending()
                generatorDriver?.cancelAll()
                activeBucket = nil
                isCircuitBroken = false
                isExtractorInCooldown = false
                activeResolutionTier = .storyboard
                lastValidThumbnail = slice
                currentThumbnail = slice
                return
            }
        }

        // Tier 2: Custom pluggable frame extractor (64-frame LRU + 60ms debounce + resilient soft cooldown)
        if let extractor = frameExtractor {
            activeResolutionTier = .customExtractor
            let bucket = RelayVideoThumbnailBucketPolicy.bucketIndex(for: seconds, duration: duration)
            if let cached = lruStore.get(bucket) {
                if activeBucket != bucket {
                    cancelPendingTaskOnly()
                    extractor.cancelPending()
                    activeBucket = bucket
                }
                currentThumbnail = cached
                return
            }

            let now = nowProvider()
            if let cooldownUntil = extractorCooldownUntil {
                if now < cooldownUntil {
                    isExtractorInCooldown = true
                    currentThumbnail = lastValidThumbnail
                    return
                } else {
                    extractorCooldownUntil = nil
                    isExtractorInCooldown = false
                }
            }

            if activeBucket == bucket, pendingTaskLock.withLock({ $0 != nil }) {
                return
            }

            cancelPendingTaskOnly()
            extractor.cancelPending()
            activeBucket = bucket
            requestGeneration &+= 1
            let genToken = requestGeneration
            let targetSeconds = RelayVideoThumbnailBucketPolicy.bucketTimestamp(for: seconds, duration: duration)
            let debounce = debounceDuration

            let task = Task { @MainActor [weak self] in
                if debounce > .zero {
                    do {
                        try await Task.sleep(for: debounce)
                    } catch {
                        return
                    }
                }

                guard !Task.isCancelled,
                      let self,
                      self.requestGeneration == genToken,
                      let activeExtractor = self.frameExtractor else {
                    return
                }

                // Upgrade to Tier 1 immediately if storyboard finished downloading during debounce
                if let storyboard = self.storyboardProvider,
                   storyboard.isReady,
                   let slice = storyboard.frame(at: targetSeconds) {
                    self.activeResolutionTier = .storyboard
                    self.lastValidThumbnail = slice
                    self.currentThumbnail = slice
                    self.pendingTaskLock.withLock { $0 = nil }
                    return
                }

                self.isGenerating = true
                defer {
                    if self.requestGeneration == genToken {
                        self.isGenerating = false
                        self.pendingTaskLock.withLock { $0 = nil }
                    }
                }

                let image = await activeExtractor.extractFrame(at: targetSeconds, duration: duration)
                guard !Task.isCancelled, self.requestGeneration == genToken else { return }

                if let image {
                    self.consecutiveFailureCount = 0
                    self.extractorConsecutiveFailures = 0
                    self.extractorCooldownUntil = nil
                    self.isExtractorInCooldown = false
                    self.lruStore.set(bucket, value: image)
                    self.lastValidThumbnail = image
                    self.currentThumbnail = image
                } else {
                    self.extractorConsecutiveFailures += 1
                    self.consecutiveFailureCount = self.extractorConsecutiveFailures
                    if self.extractorConsecutiveFailures >= self.extractorCooldownThreshold {
                        let exponent = min(6, self.extractorConsecutiveFailures - self.extractorCooldownThreshold)
                        let multiplier = Double(1 << exponent)
                        let backoff = min(self.extractorCooldownMax, self.extractorCooldownBase * multiplier)
                        self.extractorCooldownUntil = self.nowProvider() + backoff
                        self.isExtractorInCooldown = true
                    }
                    self.currentThumbnail = self.lastValidThumbnail
                }
            }

            pendingTaskLock.withLock { $0 = task }
            return
        }

        // Tier 3: AVAssetImageGenerator (local/file URLs or non-HLS assets when no custom extractor is provided)
        guard !isCircuitBroken, let driver = generatorDriver else {
            currentThumbnail = lastValidThumbnail
            return
        }

        activeResolutionTier = .avAssetGenerator
        let bucket = RelayVideoThumbnailBucketPolicy.bucketIndex(for: seconds, duration: duration)
        if let cached = lruStore.get(bucket) {
            if activeBucket != bucket {
                cancelPendingTaskOnly()
                driver.cancelAll()
                activeBucket = bucket
            }
            currentThumbnail = cached
            return
        }

        if activeBucket == bucket, pendingTaskLock.withLock({ $0 != nil }) {
            return
        }

        cancelPendingTaskOnly()
        driver.cancelAll()
        activeBucket = bucket
        requestGeneration &+= 1
        let genToken = requestGeneration
        let targetSeconds = RelayVideoThumbnailBucketPolicy.bucketTimestamp(for: seconds, duration: duration)
        let targetTime = CMTime(seconds: targetSeconds, preferredTimescale: 600)
        let debounce = debounceDuration

        let task = Task { @MainActor [weak self] in
            if debounce > .zero {
                do {
                    try await Task.sleep(for: debounce)
                } catch {
                    return
                }
            }

            guard !Task.isCancelled,
                  let self,
                  self.requestGeneration == genToken,
                  !self.isCircuitBroken,
                  let activeDriver = self.generatorDriver else {
                return
            }

            // Upgrade to Tier 1 immediately if storyboard finished downloading during debounce
            if let storyboard = self.storyboardProvider,
               storyboard.isReady,
               let slice = storyboard.frame(at: targetSeconds) {
                self.activeResolutionTier = .storyboard
                self.lastValidThumbnail = slice
                self.currentThumbnail = slice
                self.pendingTaskLock.withLock { $0 = nil }
                return
            }

            self.isGenerating = true
            defer {
                if self.requestGeneration == genToken {
                    self.isGenerating = false
                    self.pendingTaskLock.withLock { $0 = nil }
                }
            }

            do {
                let cgImage = try await activeDriver.generateCGImage(at: targetTime)
                guard !Task.isCancelled, self.requestGeneration == genToken else { return }
                let image = UIImage(cgImage: cgImage)
                self.consecutiveFailureCount = 0
                self.lruStore.set(bucket, value: image)
                self.lastValidThumbnail = image
                self.currentThumbnail = image
            } catch {
                if Self.isCancellationOrInterruptionError(error) {
                    return
                }
                guard !Task.isCancelled, self.requestGeneration == genToken else { return }
                self.consecutiveFailureCount += 1
                if self.consecutiveFailureCount >= self.maxConsecutiveFailures {
                    self.tripCircuitBreaker()
                }
            }
        }

        pendingTaskLock.withLock { $0 = task }
    }

    /// Awaits any currently pending debounced/in-flight generation task (primarily for deterministic tests).
    func waitForPendingTask() async {
        let task = pendingTaskLock.withLock { $0 }
        await task?.value
    }

    /// Cancels any debounced or in-flight frame extraction on scrub end while preserving
    /// the warm 64-frame LRU cache, storyboard slice cache, and `generatorDriver` for subsequent drags.
    func cancelPendingGeneration() {
        requestGeneration &+= 1
        cancelPendingTaskOnly()
        frameExtractor?.cancelPending()
        generatorDriver?.cancelAll()
        isGenerating = false
        activeBucket = nil
    }

    /// Cancels all pending generation tasks and clears cached thumbnails to ensure zero memory/task leaks.
    func invalidate() {
        requestGeneration &+= 1
        cancelPendingTaskOnly()
        frameExtractor?.cancelPending()
        frameExtractor = nil
        extractorIdentifier = nil
        extractorLock.withLock { $0 = nil }
        storyboardProvider = nil
        storyboardRevision = nil
        storyboardCacheKey = nil
        wasStoryboardReady = false
        generatorDriver?.cancelAll()
        generatorDriver = nil
        generatorLock.withLock { $0 = nil }
        isGenerating = false
        isExtractorInCooldown = false
        extractorConsecutiveFailures = 0
        extractorCooldownUntil = nil
        activeResolutionTier = .none
        activeBucket = nil
        lruStore.removeAll()
        lastValidThumbnail = nil
        currentThumbnail = nil
    }

    private func refreshActiveResolutionTier() {
        guard enableFramePreview else {
            activeResolutionTier = .none
            return
        }
        if storyboardProvider?.isReady == true {
            activeResolutionTier = .storyboard
        } else if frameExtractor != nil {
            activeResolutionTier = .customExtractor
        } else if generatorDriver != nil && !isCircuitBroken {
            activeResolutionTier = .avAssetGenerator
        } else {
            activeResolutionTier = .none
        }
    }

    private func cancelPendingTaskOnly() {
        let existing = pendingTaskLock.withLock { current -> Task<Void, Never>? in
            let t = current
            current = nil
            return t
        }
        existing?.cancel()
        isGenerating = false
    }

    private func tripCircuitBreaker() {
        isCircuitBroken = true
        circuitBrokenAssetIdentifier = assetIdentifier
        generatorDriver?.cancelAll()
        generatorDriver = nil
        generatorLock.withLock { $0 = nil }
        activeResolutionTier = .none
        currentThumbnail = lastValidThumbnail
    }
}

// MARK: - UIKit Scrub Control (44pt Hit Target + Exclusive Touch + Accessibility)

/// High-reliability UIKit `UIControl` scrub bar that eliminates SwiftUI `Slider` gesture conflicts
/// inside `ZStack` overlays and `.sheet` presentations.
/// - Minimum `44pt` vertical hit target + `isExclusiveTouch = true`
/// - Rejects ancestor pan/sheet-dismiss gesture recognizers via `gestureRecognizerShouldBegin(_:)`
/// - `0ms` immediate response in `beginTracking` (supports tap-anywhere-to-jump and drag-anywhere)
/// - VoiceOver `adjustable` trait (`±5%` / `±10s`)
final class RelayScrubUIControl: UIControl {
    var currentTime: Double = 0 {
        didSet { syncExternalStateIfIdle() }
    }
    var duration: Double = 0 {
        didSet { syncExternalStateIfIdle() }
    }
    var bufferedTime: Double? = nil {
        didSet {
            if !stateMachine.isScrubbing {
                updateTrackLayers(animated: false)
            }
        }
    }

    var onScrubStateChanged: (@MainActor (Bool) -> Void)?
    var onScrubPositionChanged: (@MainActor (Double, CGFloat) -> Void)?
    var onSeekCommitted: (@MainActor (Double) -> Void)?

    private(set) var stateMachine = RelayScrubBarStateMachine()

    var isScrubbingActive: Bool {
        stateMachine.isScrubbing
    }

    private let trackBackgroundView = UIView()
    private let bufferedTrackView = UIView()
    private let progressTrackView = UIView()
    private let thumbView = UIView()

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 44)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        backgroundColor = .clear
        isExclusiveTouch = true
        isMultipleTouchEnabled = false

        isAccessibilityElement = true
        accessibilityTraits = [.adjustable]
        accessibilityLabel = "播放进度"

        trackBackgroundView.backgroundColor = UIColor.white.withAlphaComponent(0.24)
        trackBackgroundView.isUserInteractionEnabled = false
        trackBackgroundView.layer.cornerCurve = .continuous

        bufferedTrackView.backgroundColor = UIColor.white.withAlphaComponent(0.42)
        bufferedTrackView.isUserInteractionEnabled = false
        bufferedTrackView.layer.cornerCurve = .continuous

        progressTrackView.backgroundColor = tintColor
        progressTrackView.isUserInteractionEnabled = false
        progressTrackView.layer.cornerCurve = .continuous

        thumbView.backgroundColor = .white
        thumbView.isUserInteractionEnabled = false
        thumbView.layer.shadowColor = UIColor.black.cgColor
        thumbView.layer.shadowOpacity = 0.28
        thumbView.layer.shadowRadius = 4
        thumbView.layer.shadowOffset = CGSize(width: 0, height: 1)

        addSubview(trackBackgroundView)
        addSubview(bufferedTrackView)
        addSubview(progressTrackView)
        addSubview(thumbView)
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        progressTrackView.backgroundColor = tintColor
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateTrackLayers(animated: false)
    }

    /// Prevents ancestor `UISheetPresentationController`, `UIScrollView`, or video gesture overlay
    /// recognizers from hijacking active scrub drags.
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer.view === self
    }

    // MARK: - Touch Tracking

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        let point = touch.location(in: self)
        return beginScrub(atX: point.x)
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        let point = touch.location(in: self)
        return continueScrub(atX: point.x)
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        let x = touch?.location(in: self).x
        endScrub(atX: x)
    }

    override func cancelTracking(with event: UIEvent?) {
        cancelScrub()
    }

    // MARK: - Deterministic Scrub Entry Points (Shared by UIKit Touch & Unit Tests)

    @discardableResult
    func beginScrub(atX x: CGFloat) -> Bool {
        guard duration.isFinite, duration > 0, bounds.width > 0 else {
            return false
        }
        let fraction = Self.fraction(forX: x, width: bounds.width)
        guard let targetSeconds = stateMachine.begin(
            atFraction: fraction,
            currentTime: currentTime,
            duration: duration
        ) else {
            return false
        }
        let pointerX = Self.clampedPointerX(forFraction: stateMachine.progress, width: bounds.width)
        updateTrackLayers(animated: true)
        updateAccessibilityValue(seconds: targetSeconds, duration: stateMachine.lockedDuration)
        onScrubStateChanged?(true)
        onScrubPositionChanged?(targetSeconds, pointerX)
        sendActions(for: .editingDidBegin)
        sendActions(for: .valueChanged)
        return true
    }

    @discardableResult
    func continueScrub(atX x: CGFloat) -> Bool {
        guard stateMachine.isScrubbing, bounds.width > 0 else {
            return false
        }
        let fraction = Self.fraction(forX: x, width: bounds.width)
        guard let targetSeconds = stateMachine.update(atFraction: fraction) else {
            return false
        }
        let pointerX = Self.clampedPointerX(forFraction: stateMachine.progress, width: bounds.width)
        updateTrackLayers(animated: false)
        updateAccessibilityValue(seconds: targetSeconds, duration: stateMachine.lockedDuration)
        onScrubPositionChanged?(targetSeconds, pointerX)
        sendActions(for: .valueChanged)
        return true
    }

    func endScrub(atX x: CGFloat? = nil) {
        guard stateMachine.isScrubbing else { return }
        let finalFraction: Double? = {
            guard let x, bounds.width > 0 else { return nil }
            return Self.fraction(forX: x, width: bounds.width)
        }()
        guard let committed = stateMachine.commit(atFraction: finalFraction) else { return }
        let pointerX = Self.clampedPointerX(forFraction: stateMachine.progress, width: bounds.width)
        updateTrackLayers(animated: true)
        updateAccessibilityValue(seconds: committed, duration: stateMachine.lockedDuration)
        onScrubPositionChanged?(committed, pointerX)
        onScrubStateChanged?(false)
        onSeekCommitted?(committed)
        sendActions(for: .editingDidEnd)
    }

    func cancelScrub() {
        guard stateMachine.isScrubbing else { return }
        let restored = stateMachine.cancel()
        let pointerX = Self.clampedPointerX(forFraction: stateMachine.progress, width: bounds.width)
        updateTrackLayers(animated: true)
        updateAccessibilityValue(seconds: restored, duration: stateMachine.lockedDuration)
        onScrubPositionChanged?(restored, pointerX)
        onScrubStateChanged?(false)
        sendActions(for: .touchCancel)
    }

    // MARK: - Accessibility Adjustable Support

    override func accessibilityIncrement() {
        guard let target = RelayScrubBarStateMachine.steppedTime(
            currentTime: currentTime,
            duration: duration,
            forward: true
        ) else {
            return
        }
        currentTime = target
        updateAccessibilityValue(seconds: target, duration: duration)
        onSeekCommitted?(target)
    }

    override func accessibilityDecrement() {
        guard let target = RelayScrubBarStateMachine.steppedTime(
            currentTime: currentTime,
            duration: duration,
            forward: false
        ) else {
            return
        }
        currentTime = target
        updateAccessibilityValue(seconds: target, duration: duration)
        onSeekCommitted?(target)
    }

    // MARK: - Internal Layout & Helpers

    private static func fraction(forX x: CGFloat, width: CGFloat) -> Double {
        guard width.isFinite, width > 0, x.isFinite else { return 0 }
        return min(max(0, Double(x / width)), 1.0)
    }

    private static func clampedPointerX(forFraction fraction: Double, width: CGFloat) -> CGFloat {
        guard width.isFinite, width > 0, fraction.isFinite else { return 0 }
        return CGFloat(min(max(0, fraction), 1.0)) * width
    }

    private func syncExternalStateIfIdle() {
        guard !stateMachine.isScrubbing else { return }
        stateMachine.updateExternalPlayback(currentTime: currentTime, duration: duration)
        isUserInteractionEnabled = duration.isFinite && duration > 0
        updateAccessibilityValue(seconds: stateMachine.scrubSeconds, duration: stateMachine.lockedDuration)
        updateTrackLayers(animated: false)
    }

    private func updateAccessibilityValue(seconds: Double, duration: Double) {
        if duration.isFinite && duration > 0 {
            accessibilityValue = "\(RelayMediaTimeFormatter.formatTimestamp(seconds)) / \(RelayMediaTimeFormatter.formatTimestamp(duration))"
        } else {
            accessibilityValue = "不可拖动"
        }
    }

    private func updateTrackLayers(animated: Bool) {
        let width = bounds.width
        let height = bounds.height
        guard width > 0, height > 0 else { return }

        let isActive = stateMachine.isScrubbing
        let trackHeight: CGFloat = isActive ? 6 : 4
        let thumbSize: CGFloat = (stateMachine.lockedDuration > 0) ? (isActive ? 20 : 14) : 0
        let trackY = (height - trackHeight) / 2
        let cornerRadius = trackHeight / 2

        let playedFraction = CGFloat(min(max(0, stateMachine.progress), 1.0))
        let playedWidth = width * playedFraction

        let bufferedFraction: CGFloat = {
            let dur = stateMachine.lockedDuration
            guard dur > 0, let buf = bufferedTime, buf.isFinite, buf > 0 else { return 0 }
            return CGFloat(min(max(0, buf / dur), 1.0))
        }()
        let bufferedWidth = max(playedWidth, width * bufferedFraction)

        let applyLayout = {
            self.trackBackgroundView.frame = CGRect(x: 0, y: trackY, width: width, height: trackHeight)
            self.trackBackgroundView.layer.cornerRadius = cornerRadius

            self.bufferedTrackView.frame = CGRect(x: 0, y: trackY, width: bufferedWidth, height: trackHeight)
            self.bufferedTrackView.layer.cornerRadius = cornerRadius

            self.progressTrackView.frame = CGRect(x: 0, y: trackY, width: playedWidth, height: trackHeight)
            self.progressTrackView.layer.cornerRadius = cornerRadius

            if thumbSize > 0 {
                self.thumbView.isHidden = false
                let centerX = min(max(thumbSize / 2, playedWidth), max(thumbSize / 2, width - thumbSize / 2))
                self.thumbView.frame = CGRect(
                    x: centerX - thumbSize / 2,
                    y: (height - thumbSize) / 2,
                    width: thumbSize,
                    height: thumbSize
                )
                self.thumbView.layer.cornerRadius = thumbSize / 2
            } else {
                self.thumbView.isHidden = true
            }
        }

        if animated {
            UIView.animate(withDuration: 0.14, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: applyLayout)
        } else {
            applyLayout()
        }
    }
}

private struct RelayScrubUIControlView: UIViewRepresentable {
    let currentTime: Double
    let duration: Double
    let bufferedTime: Double?
    let tintColor: UIColor
    let onScrubStateChanged: @MainActor (Bool) -> Void
    let onScrubPositionChanged: @MainActor (Double, CGFloat) -> Void
    let onSeekCommitted: @MainActor (Double) -> Void

    func makeUIView(context: Context) -> RelayScrubUIControl {
        let control = RelayScrubUIControl(frame: .zero)
        control.accessibilityIdentifier = "relay.scrubControl"
        control.tintColor = tintColor
        control.bufferedTime = bufferedTime
        control.duration = duration
        control.currentTime = currentTime
        control.onScrubStateChanged = onScrubStateChanged
        control.onScrubPositionChanged = onScrubPositionChanged
        control.onSeekCommitted = onSeekCommitted
        return control
    }

    func updateUIView(_ uiView: RelayScrubUIControl, context: Context) {
        uiView.tintColor = tintColor
        uiView.onScrubStateChanged = onScrubStateChanged
        uiView.onScrubPositionChanged = onScrubPositionChanged
        uiView.onSeekCommitted = onSeekCommitted

        if !uiView.isScrubbingActive {
            uiView.bufferedTime = bufferedTime
            uiView.duration = duration
            uiView.currentTime = currentTime
        }
    }

    static func dismantleUIView(_ uiView: RelayScrubUIControl, coordinator: ()) {
        if uiView.isScrubbingActive {
            uiView.cancelScrub()
        }
    }
}

// MARK: - Floating Scrub Preview Popover & Snapshot

struct RelayScrubPreviewSnapshot: Equatable, Sendable {
    let isVisible: Bool
    let targetSeconds: Double
    let deltaSeconds: Double
    let pointerX: CGFloat
    let clampedCenterX: CGFloat
    let arrowOffsetX: CGFloat
    let subtitleText: String?
    let hasThumbnailImage: Bool
}

private struct RelayPopoverPointerTriangle: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// Floating preview popover anchored cleanly above the 44pt scrub track during active scrubbing.
/// Shows real video preview frame (storyboard slice or extracted frame) + dark gradient scrim +
/// monospaced timestamp + offset when a genuine frame is available; otherwise shows a crisp
/// compact timestamp + offset pill (plus synchronized subtitle line in audio mode).
struct RelayScrubPreviewPopover: View {
    let targetSeconds: Double
    let deltaSeconds: Double
    let thumbnailImage: UIImage?
    let isVideoMode: Bool
    let subtitleText: String?
    let bubbleWidth: CGFloat
    let arrowOffsetX: CGFloat

    private var timeLabel: String {
        RelayMediaTimeFormatter.formatTimestamp(targetSeconds)
    }

    private var deltaLabel: String {
        RelayMediaTimeFormatter.formatDelta(deltaSeconds)
    }

    var body: some View {
        VStack(spacing: 0) {
            contentCard
                .frame(width: bubbleWidth)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(.white.opacity(0.18), lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(0.42), radius: 10, x: 0, y: 4)

            RelayPopoverPointerTriangle()
                .fill(Color.black.opacity(0.86))
                .frame(width: 10, height: 6)
                .offset(x: arrowOffsetX)
        }
        .frame(width: bubbleWidth)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("relay.scrubPreviewPopover")
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var contentCard: some View {
        if isVideoMode && thumbnailImage != nil {
            ZStack(alignment: .bottom) {
                if let thumbnailImage {
                    Image(uiImage: thumbnailImage)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: bubbleWidth, height: 90)
                        .clipped()
                }

                LinearGradient(
                    colors: [.clear, .black.opacity(0.35), .black.opacity(0.84)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 56)

                HStack(spacing: 6) {
                    Text(timeLabel)
                        .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("relay.scrubPreviewTime")
                    Text(deltaLabel)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.78))
                        .accessibilityIdentifier("relay.scrubPreviewDelta")
                }
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
            }
            .frame(width: bubbleWidth, height: 90)
            .background(Color.black.opacity(0.88))
        } else {
            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    Text(timeLabel)
                        .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("relay.scrubPreviewTime")
                    Text(deltaLabel)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.75))
                        .accessibilityIdentifier("relay.scrubPreviewDelta")
                }
                .lineLimit(1)
                .minimumScaleFactor(0.85)

                if let subtitleText, !subtitleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(subtitleText)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("relay.scrubPreviewSubtitle")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(width: bubbleWidth)
            .background(Color.black.opacity(0.86))
        }
    }
}

// MARK: - Shared Media Scrub Bar Component (§6.1 Contract)

/// Unified, high-reliability scrub bar shared across Telegram video, Park video, and Park voice players.
/// Supports instant tap-to-jump, drag-from-anywhere, deterministically positioned floating pointer preview popover,
/// 3-tier video frame previews (0ms storyboard sprite sheet -> custom extractor -> local AVAsset),
/// and audio subtitle previews without ever showing fake static cover posters.
struct RelayMediaScrubBar: View {
    let currentTime: Double
    let duration: Double
    var bufferedTime: Double? = nil
    var tintColor: Color = .accentColor
    var videoAsset: AVAsset? = nil
    var enableFramePreview: Bool = true
    /// Deprecated/ignored for scrub preview rendering (static cover posters are never shown as fake scrub frames).
    var fallbackPoster: UIImage? = nil
    var storyboardProvider: RelayStoryboardPreviewProvider? = nil
    var frameExtractor: (any RelayScrubFrameExtractor)? = nil
    var subtitlePreviewProvider: (@MainActor (Double) -> String?)? = nil
    var onScrubStateChanged: @MainActor (Bool) -> Void
    var onScrubPositionChanged: (@MainActor (Double) -> Void)? = nil
    var onSeekCommitted: @MainActor (Double) -> Void
    var onPreviewSnapshotChanged: (@MainActor (RelayScrubPreviewSnapshot) -> Void)? = nil

    @State private var thumbnailProvider = RelayVideoThumbnailProvider()
    @State private var isScrubbing = false
    @State private var scrubOriginSeconds: Double = 0
    @State private var scrubTargetSeconds: Double = 0
    @State private var scrubPointerX: CGFloat = 0
    @State private var scrubLockedDuration: Double = 0
    @State private var trackWidth: CGFloat = 0

    init(
        currentTime: Double,
        duration: Double,
        bufferedTime: Double? = nil,
        tintColor: Color = .accentColor,
        videoAsset: AVAsset? = nil,
        enableFramePreview: Bool = true,
        fallbackPoster: UIImage? = nil,
        storyboardProvider: RelayStoryboardPreviewProvider? = nil,
        frameExtractor: (any RelayScrubFrameExtractor)? = nil,
        subtitlePreviewProvider: (@MainActor (Double) -> String?)? = nil,
        onScrubStateChanged: @escaping @MainActor (Bool) -> Void,
        onScrubPositionChanged: (@MainActor (Double) -> Void)? = nil,
        onSeekCommitted: @escaping @MainActor (Double) -> Void,
        onPreviewSnapshotChanged: (@MainActor (RelayScrubPreviewSnapshot) -> Void)? = nil
    ) {
        self.currentTime = currentTime
        self.duration = duration
        self.bufferedTime = bufferedTime
        self.tintColor = tintColor
        self.videoAsset = videoAsset
        self.enableFramePreview = enableFramePreview
        self.fallbackPoster = fallbackPoster
        self.storyboardProvider = storyboardProvider
        self.frameExtractor = frameExtractor
        self.subtitlePreviewProvider = subtitlePreviewProvider
        self.onScrubStateChanged = onScrubStateChanged
        self.onScrubPositionChanged = onScrubPositionChanged
        self.onSeekCommitted = onSeekCommitted
        self.onPreviewSnapshotChanged = onPreviewSnapshotChanged
    }

    private var hasValidDuration: Bool {
        duration.isFinite && duration > 0
    }

    private var isVideoMode: Bool {
        storyboardProvider != nil || frameExtractor != nil || videoAsset != nil
    }

    private var activeSubtitlePreview: String? {
        guard isScrubbing, let subtitlePreviewProvider else { return nil }
        return subtitlePreviewProvider(scrubTargetSeconds)
    }

    private var activePreviewImage: UIImage? {
        // Strictly display genuine video preview frames (storyboard slice or extracted frame) — never a static cover poster.
        thumbnailProvider.currentThumbnail
    }

    private var previewBubbleWidth: CGFloat {
        if isVideoMode && activePreviewImage != nil {
            return 160
        }
        if let sub = activeSubtitlePreview, !sub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let safeTrack = max(160, trackWidth)
            return min(228, max(156, safeTrack * 0.72))
        }
        return 140
    }

    private var previewLayout: RelayScrubPreviewLayout {
        let effectiveWidth = trackWidth > 0 ? trackWidth : 300
        let frac = scrubLockedDuration > 0 ? (scrubTargetSeconds / scrubLockedDuration) : 0
        let x = scrubPointerX > 0 ? scrubPointerX : (CGFloat(min(max(0, frac), 1.0)) * effectiveWidth)
        return RelayScrubPreviewLayout.compute(
            pointerX: x,
            trackWidth: effectiveWidth,
            bubbleWidth: previewBubbleWidth,
            edgePadding: 8
        )
    }

    var body: some View {
        ZStack(alignment: .leading) {
            if hasValidDuration {
                RelayScrubUIControlView(
                    currentTime: currentTime,
                    duration: duration,
                    bufferedTime: bufferedTime,
                    tintColor: UIColor(tintColor),
                    onScrubStateChanged: { active in
                        handleScrubStateChange(active)
                    },
                    onScrubPositionChanged: { seconds, pointerX in
                        handleScrubPositionChange(seconds: seconds, pointerX: pointerX)
                    },
                    onSeekCommitted: { committedSeconds in
                        onSeekCommitted(committedSeconds)
                    }
                )
                .frame(height: 44)
                .onDisappear {
                    forceResetActiveScrubIfNeeded()
                }
            } else {
                nonInteractivePlaceholderTrack
            }
        }
        .frame(height: 44)
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear {
                        trackWidth = proxy.size.width
                    }
                    .onChange(of: proxy.size.width) { _, newWidth in
                        trackWidth = newWidth
                    }
            }
        )
        .overlay(alignment: .bottomLeading) {
            if isScrubbing && scrubLockedDuration > 0 {
                let layout = previewLayout
                RelayScrubPreviewPopover(
                    targetSeconds: scrubTargetSeconds,
                    deltaSeconds: scrubTargetSeconds - scrubOriginSeconds,
                    thumbnailImage: activePreviewImage,
                    isVideoMode: isVideoMode,
                    subtitleText: activeSubtitlePreview,
                    bubbleWidth: previewBubbleWidth,
                    arrowOffsetX: layout.arrowOffsetX
                )
                .fixedSize()
                .offset(
                    x: layout.clampedCenterX - previewBubbleWidth / 2,
                    y: RelayScrubPreviewLayout.verticalOffset()
                )
                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .bottom)))
            }
        }
        .zIndex(isScrubbing ? 50 : 0)
        .animation(.easeOut(duration: 0.16), value: isScrubbing)
        .onAppear {
            configureThumbnailProvider()
        }
        .onChange(of: videoAsset.map { ObjectIdentifier($0) }) { _, _ in
            handleThumbnailSourceUpdated()
        }
        .onChange(of: enableFramePreview) { _, _ in
            handleThumbnailSourceUpdated()
        }
        .onChange(of: storyboardProvider.map { ObjectIdentifier($0) }) { _, _ in
            handleThumbnailSourceUpdated()
        }
        .onChange(of: storyboardProvider?.revision) { _, _ in
            handleThumbnailSourceUpdated()
        }
        .onChange(of: frameExtractor?.cacheIdentifier) { _, _ in
            handleThumbnailSourceUpdated()
        }
        .onChange(of: hasValidDuration) { _, isValid in
            if !isValid {
                forceResetActiveScrubIfNeeded()
            }
        }
        .onDisappear {
            forceResetActiveScrubIfNeeded()
            thumbnailProvider.invalidate()
        }
    }

    private var nonInteractivePlaceholderTrack: some View {
        Capsule()
            .fill(Color.white.opacity(0.24))
            .frame(height: 4)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .contentShape(Rectangle())
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("播放进度")
            .accessibilityValue("不可拖动")
    }

    private func configureThumbnailProvider() {
        thumbnailProvider.configure(
            asset: videoAsset,
            enableFramePreview: enableFramePreview,
            fallbackPoster: nil,
            storyboardProvider: storyboardProvider,
            frameExtractor: frameExtractor
        )
    }

    private func handleThumbnailSourceUpdated() {
        configureThumbnailProvider()
        if isScrubbing && scrubLockedDuration > 0 {
            thumbnailProvider.requestThumbnail(at: scrubTargetSeconds, duration: scrubLockedDuration)
            emitSnapshot(visible: true)
        }
    }

    private func handleScrubStateChange(_ active: Bool) {
        if active {
            let origin = RelayScrubBarStateMachine.clamp(currentTime, duration: duration)
            scrubOriginSeconds = origin
            scrubTargetSeconds = origin
            scrubLockedDuration = RelayScrubBarStateMachine.sanitizeSeconds(duration)
            configureThumbnailProvider()
            withAnimation(.easeOut(duration: 0.14)) {
                isScrubbing = true
            }
            onScrubStateChanged(true)
            emitSnapshot(visible: true)
        } else {
            guard isScrubbing else { return }
            withAnimation(.easeOut(duration: 0.16)) {
                isScrubbing = false
            }
            scrubLockedDuration = 0
            emitSnapshot(visible: false)
            thumbnailProvider.cancelPendingGeneration()
            onScrubStateChanged(false)
        }
    }

    private func forceResetActiveScrubIfNeeded() {
        guard isScrubbing else { return }
        isScrubbing = false
        scrubLockedDuration = 0
        emitSnapshot(visible: false)
        thumbnailProvider.cancelPendingGeneration()
        onScrubStateChanged(false)
    }

    private func handleScrubPositionChange(seconds: Double, pointerX: CGFloat) {
        let locked = scrubLockedDuration > 0 ? scrubLockedDuration : RelayScrubBarStateMachine.sanitizeSeconds(duration)
        let clamped = RelayScrubBarStateMachine.clamp(seconds, duration: locked)
        scrubTargetSeconds = clamped
        scrubPointerX = pointerX
        onScrubPositionChanged?(clamped)
        if isScrubbing {
            thumbnailProvider.requestThumbnail(at: clamped, duration: locked)
            emitSnapshot(visible: true)
        }
    }

    private func emitSnapshot(visible: Bool) {
        guard let onPreviewSnapshotChanged else { return }
        let layout = previewLayout
        let snapshot = RelayScrubPreviewSnapshot(
            isVisible: visible,
            targetSeconds: scrubTargetSeconds,
            deltaSeconds: scrubTargetSeconds - scrubOriginSeconds,
            pointerX: layout.pointerX,
            clampedCenterX: layout.clampedCenterX,
            arrowOffsetX: layout.arrowOffsetX,
            subtitleText: visible ? activeSubtitlePreview : nil,
            hasThumbnailImage: activePreviewImage != nil
        )
        onPreviewSnapshotChanged(snapshot)
    }
}
