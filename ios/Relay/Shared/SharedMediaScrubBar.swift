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
}

// MARK: - Thumbnail Bucketing & Bounded LRU Cache Policy

/// Deterministic bucketing and LRU eviction policy (`bucketStep = max(1.0, duration / 120.0)`,
/// capacity `32`) preventing redundant video frame decodes while scrubbing.
struct RelayVideoThumbnailBucketPolicy: Equatable, Sendable {
    let maxCapacity: Int

    init(maxCapacity: Int = 32) {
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

    init(capacity: Int = 32) {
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

// MARK: - @MainActor Thumbnail Provider (Swift 6 Strict Concurrency)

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

/// Strictly `@MainActor`-isolated thumbnail decoder using Swift 6 `try await generator.image(at:)`.
/// Enforces single-flight decoding, `150ms` debounce, HLS (`.m3u8`) bypass, consecutive failure
/// circuit breaking (`>= 2`), `cancelAllCGImageGeneration()` preemption, and zero-network poster fallback.
@MainActor
@Observable
final class RelayVideoThumbnailProvider {
    private(set) var currentThumbnail: UIImage? = nil
    private(set) var isCircuitBroken: Bool = false
    private(set) var consecutiveFailureCount: Int = 0
    private(set) var isGenerating: Bool = false

    @ObservationIgnored let debounceDuration: Duration
    @ObservationIgnored let maxConsecutiveFailures: Int
    @ObservationIgnored let maximumSize: CGSize
    @ObservationIgnored let bucketPolicy: RelayVideoThumbnailBucketPolicy

    @ObservationIgnored private var asset: AVAsset? = nil
    @ObservationIgnored private var assetIdentifier: String? = nil
    @ObservationIgnored private var circuitBrokenAssetIdentifier: String? = nil
    @ObservationIgnored private var enableFramePreview: Bool = true
    @ObservationIgnored private var fallbackPoster: UIImage? = nil
    @ObservationIgnored private var lastValidThumbnail: UIImage? = nil

    @ObservationIgnored private var generatorDriver: RelayImageGeneratorDriver? = nil
    @ObservationIgnored private var lruStore: RelayThumbnailLRUStore<Int, UIImage>
    @ObservationIgnored private var activeBucket: Int? = nil
    @ObservationIgnored private var requestGeneration: UInt64 = 0

    @ObservationIgnored private let pendingTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    @ObservationIgnored private let generatorLock = OSAllocatedUnfairLock<RelayImageGeneratorDriver?>(initialState: nil)

    init(
        debounceDuration: Duration = .milliseconds(150),
        maxConsecutiveFailures: Int = 2,
        maximumSize: CGSize = CGSize(width: 320, height: 180),
        cacheCapacity: Int = 32
    ) {
        self.debounceDuration = debounceDuration
        self.maxConsecutiveFailures = max(1, maxConsecutiveFailures)
        self.maximumSize = maximumSize
        self.bucketPolicy = RelayVideoThumbnailBucketPolicy(maxCapacity: cacheCapacity)
        self.lruStore = RelayThumbnailLRUStore(capacity: self.bucketPolicy.maxCapacity)
    }

    deinit {
        let task = pendingTaskLock.withLock { current -> Task<Void, Never>? in
            let existing = current
            current = nil
            return existing
        }
        task?.cancel()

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

    private static func identifier(for asset: AVAsset?) -> String? {
        guard let asset else { return nil }
        if let urlAsset = asset as? AVURLAsset {
            return urlAsset.url.absoluteString
        }
        return String(ObjectIdentifier(asset).hashValue)
    }

    /// Configures or updates the active `AVAsset` and preview policy.
    /// Reuses existing generator and LRU cache when the same asset & enabled flag remain active.
    func configure(asset: AVAsset?, enableFramePreview: Bool, fallbackPoster: UIImage?) {
        self.fallbackPoster = fallbackPoster
        let newId = Self.identifier(for: asset)
        let assetChanged = (newId != assetIdentifier) || (self.asset !== asset)
        let enableChanged = (self.enableFramePreview != enableFramePreview)

        if !assetChanged && !enableChanged && (generatorDriver != nil || isCircuitBroken || !enableFramePreview || asset == nil) {
            if currentThumbnail == nil {
                currentThumbnail = lastValidThumbnail ?? fallbackPoster
            }
            return
        }

        cancelPendingTaskOnly()
        generatorDriver?.cancelAll()
        generatorDriver = nil
        generatorLock.withLock { $0 = nil }

        if assetChanged {
            lruStore.removeAll()
            lastValidThumbnail = nil
            consecutiveFailureCount = 0
            activeBucket = nil
        }

        self.asset = asset
        self.assetIdentifier = newId
        self.enableFramePreview = enableFramePreview

        guard enableFramePreview, let asset else {
            isCircuitBroken = (asset != nil && !enableFramePreview)
            currentThumbnail = lastValidThumbnail ?? fallbackPoster
            return
        }

        if Self.isHLSAsset(asset) || (newId != nil && newId == circuitBrokenAssetIdentifier) {
            isCircuitBroken = true
            currentThumbnail = lastValidThumbnail ?? fallbackPoster
            return
        }

        isCircuitBroken = false
        let driver = RelayImageGeneratorDriver(asset: asset, maximumSize: maximumSize)
        self.generatorDriver = driver
        generatorLock.withLock { $0 = driver }
        if currentThumbnail == nil {
            currentThumbnail = lastValidThumbnail ?? fallbackPoster
        }
    }

    /// Requests a preview frame at `seconds` for a media item of `duration`.
    /// Cache hits render synchronously in `0ms`; cache misses coalesce with a `150ms` debounce
    /// and cancel any prior in-flight `AVAssetImageGenerator` work.
    func requestThumbnail(at seconds: Double, duration: Double) {
        guard duration.isFinite, duration > 0 else {
            currentThumbnail = lastValidThumbnail ?? fallbackPoster
            return
        }

        guard enableFramePreview, !isCircuitBroken, let driver = generatorDriver else {
            currentThumbnail = lastValidThumbnail ?? fallbackPoster
            return
        }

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
            } catch is CancellationError {
                return
            } catch {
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
    /// the warm 32-frame LRU cache and `generatorDriver` for subsequent drags on the same video.
    func cancelPendingGeneration() {
        requestGeneration &+= 1
        cancelPendingTaskOnly()
        generatorDriver?.cancelAll()
        isGenerating = false
        activeBucket = nil
    }

    /// Cancels all pending generation tasks and clears cached thumbnails to ensure zero memory/task leaks.
    func invalidate() {
        requestGeneration &+= 1
        cancelPendingTaskOnly()
        generatorDriver?.cancelAll()
        generatorDriver = nil
        generatorLock.withLock { $0 = nil }
        isGenerating = false
        activeBucket = nil
        lruStore.removeAll()
        lastValidThumbnail = nil
        currentThumbnail = nil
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
        currentThumbnail = lastValidThumbnail ?? fallbackPoster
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

/// Floating preview popover displayed `12pt` above the scrub pointer during active scrubbing.
/// Video mode shows decoded/fallback frame + dark gradient scrim + monospaced timestamp + offset;
/// audio mode shows timestamp + offset + synchronized subtitle line preview.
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
/// Supports instant tap-to-jump, drag-from-anywhere, floating pointer preview popover,
/// `AVAssetImageGenerator` frame previews with HLS/failure circuit breaking, and audio subtitle previews.
struct RelayMediaScrubBar: View {
    let currentTime: Double
    let duration: Double
    var bufferedTime: Double? = nil
    var tintColor: Color = .accentColor
    var videoAsset: AVAsset? = nil
    var enableFramePreview: Bool = true
    var fallbackPoster: UIImage? = nil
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
        videoAsset != nil || fallbackPoster != nil
    }

    private var activeSubtitlePreview: String? {
        guard isScrubbing, let subtitlePreviewProvider else { return nil }
        return subtitlePreviewProvider(scrubTargetSeconds)
    }

    private var activePreviewImage: UIImage? {
        thumbnailProvider.currentThumbnail ?? fallbackPoster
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
        .overlay(alignment: .topLeading) {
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
                .alignmentGuide(.top) { d in
                    d[.bottom] + 12
                }
                .offset(x: layout.clampedCenterX - previewBubbleWidth / 2)
                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .bottom)))
            }
        }
        .animation(.easeOut(duration: 0.16), value: isScrubbing)
        .onAppear {
            configureThumbnailProvider()
        }
        .onChange(of: videoAsset.map { ObjectIdentifier($0) }) { _, _ in
            configureThumbnailProvider()
        }
        .onChange(of: enableFramePreview) { _, _ in
            configureThumbnailProvider()
        }
        .onChange(of: fallbackPoster) { _, _ in
            configureThumbnailProvider()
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
            fallbackPoster: fallbackPoster
        )
    }

    private func handleScrubStateChange(_ active: Bool) {
        if active {
            scrubOriginSeconds = RelayScrubBarStateMachine.clamp(currentTime, duration: duration)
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
