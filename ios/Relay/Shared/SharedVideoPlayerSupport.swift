import AVFoundation
import Observation
import os
import SwiftUI
import UIKit

/// Global runtime orientation policy consulted by `RelayAppDelegate` so fullscreen video players
/// (e.g. Telegram and Park video views) can unlock iPhone landscape without cross-module coupling.
@MainActor
enum RelayOrientationLock {
    private static var activeLeases: [UUID] = []

    /// Derived landscape permission flag backed by active player leases (remains true while any lease is held).
    static var allowLandscape: Bool {
        !activeLeases.isEmpty
    }

    static var isLandscape: Bool {
        activeWindowScene()?.effectiveGeometry.interfaceOrientation.isLandscape ?? false
    }

    static func supportedInterfaceOrientations(for window: UIWindow?) -> UIInterfaceOrientationMask {
        if UIDevice.current.userInterfaceIdiom == .pad {
            return .all
        }
        return allowLandscape ? .allButUpsideDown : .portrait
    }

    /// Acquires a landscape orientation lease and returns its token (safe to ignore for legacy callers).
    @discardableResult
    static func unlockForPlayer() -> UUID {
        let leaseId = UUID()
        activeLeases.append(leaseId)
        notifySystemRotation()
        return leaseId
    }

    /// Releases a specific player lease (or pops the latest lease when `leaseId == nil`).
    /// Restores portrait only after the final active lease is released, refreshing supported orientations first.
    static func restorePortrait(leaseId: UUID? = nil) {
        if let leaseId {
            activeLeases.removeAll { $0 == leaseId }
        } else if !activeLeases.isEmpty {
            activeLeases.removeLast()
        }
        guard activeLeases.isEmpty else { return }
        notifySystemRotation()
        requestOrientation(.portrait)
    }

    static func toggleLandscape() {
        guard allowLandscape, let scene = activeWindowScene() else { return }
        let isCurrentlyLandscape = scene.effectiveGeometry.interfaceOrientation.isLandscape
        requestOrientation(isCurrentlyLandscape ? .portrait : .landscapeRight)
    }

    /// Test helper to clear all active orientation leases.
    static func resetAllLeasesForTesting() {
        activeLeases.removeAll()
    }

    static func requestOrientation(_ mask: UIInterfaceOrientationMask) {
        guard let scene = activeWindowScene() else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
    }

    private static func notifySystemRotation() {
        guard let scene = activeWindowScene() else { return }
        for window in scene.windows {
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }

    private static func activeWindowScene() -> UIWindowScene? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    }
}

/// Bare-metal `AVPlayerLayer` host view shared across video player modules.
final class RelayPlayerLayerUIView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer {
        layer as! AVPlayerLayer
    }
}

/// SwiftUI `UIViewRepresentable` wrapper around `RelayPlayerLayerUIView`.
struct RelayPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    var videoGravity: AVLayerVideoGravity = .resizeAspect
    var onLayerReady: (@MainActor (AVPlayerLayer) -> Void)? = nil

    func makeUIView(context: Context) -> RelayPlayerLayerUIView {
        let view = RelayPlayerLayerUIView()
        view.backgroundColor = .black
        view.playerLayer.player = player
        view.playerLayer.videoGravity = videoGravity
        onLayerReady?(view.playerLayer)
        return view
    }

    func updateUIView(_ uiView: RelayPlayerLayerUIView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
        if uiView.playerLayer.videoGravity != videoGravity {
            uiView.playerLayer.videoGravity = videoGravity
        }
    }
}

// MARK: - Network Speed Formatting & Throughput Estimation

/// Formats raw throughput values (`bytesPerSecond`) into concise, non-jittering speed labels.
enum RelayNetworkSpeedFormatter {
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    static func format(bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond > 0 else {
            return "0 B/s"
        }

        let kb = 1024.0
        let mb = 1024.0 * 1024.0
        let gb = 1024.0 * 1024.0 * 1024.0

        if bytesPerSecond < kb {
            let rounded = bytesPerSecond.rounded()
            if rounded >= kb {
                return "1.0 KB/s"
            }
            return "\(Int(rounded)) B/s"
        }

        if bytesPerSecond < mb {
            let value = bytesPerSecond / kb
            if value >= 1023.5 {
                return "1.0 MB/s"
            }
            if value >= 10 {
                return String(format: "%.0f KB/s", locale: posixLocale, value)
            }
            return String(format: "%.1f KB/s", locale: posixLocale, value)
        }

        if bytesPerSecond < gb {
            let value = bytesPerSecond / mb
            if value >= 1023.95 {
                return "1.00 GB/s"
            }
            return String(format: "%.1f MB/s", locale: posixLocale, value)
        }

        let value = bytesPerSecond / gb
        return String(format: "%.2f GB/s", locale: posixLocale, value)
    }

    static func formatOptional(bytesPerSecond: Double?) -> String? {
        guard let bytesPerSecond, bytesPerSecond.isFinite, bytesPerSecond >= 1 else {
            return nil
        }
        return format(bytesPerSecond: bytesPerSecond)
    }
}

/// Aggregated snapshot extracted from `AVPlayerItemAccessLog` events.
struct RelayAccessLogSnapshot: Equatable, Sendable {
    let totalBytesTransferred: Int64
    let latestObservedBitrate: Double?

    static func aggregate(
        events: [(bytesTransferred: Int64, observedBitrate: Double)]
    ) -> RelayAccessLogSnapshot {
        var totalBytes: Int64 = 0
        var latestBitrate: Double? = nil
        for event in events {
            if event.bytesTransferred > 0 {
                totalBytes = totalBytes.addingReportingOverflow(event.bytesTransferred).overflow
                    ? Int64.max
                    : (totalBytes + event.bytesTransferred)
            }
            if event.observedBitrate.isFinite && event.observedBitrate > 0 {
                latestBitrate = event.observedBitrate
            }
        }
        return RelayAccessLogSnapshot(
            totalBytesTransferred: max(0, totalBytes),
            latestObservedBitrate: latestBitrate
        )
    }
}

/// Pure, deterministic throughput estimator shared by `AVPlayer` access-log sampling
/// and background `URLSession` media downloads. Applies EMA smoothing to suppress jitter,
/// supports initial `observedBitrate / 8` fallback, and cleanly zeros out on stalls.
struct RelayThroughputEstimator: Sendable {
    let smoothingAlpha: Double
    let minSampleInterval: TimeInterval
    let stallTimeout: TimeInterval

    private(set) var lastTotalBytes: Int64?
    private(set) var lastSampleTimestamp: TimeInterval?
    private(set) var firstSampleTimestamp: TimeInterval?
    private(set) var lastTransferTimestamp: TimeInterval?
    private(set) var hasMeasuredTransfer: Bool = false
    private(set) var smoothedBytesPerSecond: Double = 0

    init(
        smoothingAlpha: Double = 0.35,
        minSampleInterval: TimeInterval = 0.15,
        stallTimeout: TimeInterval = 2.0
    ) {
        self.smoothingAlpha = min(1.0, max(0.05, smoothingAlpha))
        self.minSampleInterval = max(0.01, minSampleInterval)
        self.stallTimeout = max(0.5, stallTimeout)
    }

    mutating func reset() {
        lastTotalBytes = nil
        lastSampleTimestamp = nil
        firstSampleTimestamp = nil
        lastTransferTimestamp = nil
        hasMeasuredTransfer = false
        smoothedBytesPerSecond = 0
    }

    @discardableResult
    mutating func record(
        totalBytes: Int64,
        at timestamp: TimeInterval,
        observedBitrateFallback: Double? = nil
    ) -> Double {
        let safeBytes = max(0, totalBytes)
        let fallbackBps: Double? = {
            guard let bitrate = observedBitrateFallback, bitrate.isFinite, bitrate > 0 else {
                return nil
            }
            return bitrate / 8.0
        }()

        guard let prevBytes = lastTotalBytes, let prevTime = lastSampleTimestamp else {
            lastTotalBytes = safeBytes
            lastSampleTimestamp = timestamp
            firstSampleTimestamp = timestamp
            if safeBytes > 0 {
                lastTransferTimestamp = timestamp
            }
            if let fallbackBps {
                smoothedBytesPerSecond = fallbackBps
            } else {
                smoothedBytesPerSecond = 0
            }
            return smoothedBytesPerSecond
        }

        // Stream switched or player item counter reset
        if safeBytes < prevBytes {
            lastTotalBytes = safeBytes
            lastSampleTimestamp = timestamp
            firstSampleTimestamp = timestamp
            lastTransferTimestamp = safeBytes > 0 ? timestamp : nil
            hasMeasuredTransfer = false
            smoothedBytesPerSecond = fallbackBps ?? 0
            return smoothedBytesPerSecond
        }

        let dt = timestamp - prevTime
        if dt < minSampleInterval {
            return smoothedBytesPerSecond
        }

        let deltaBytes = safeBytes - prevBytes
        lastTotalBytes = safeBytes
        lastSampleTimestamp = timestamp

        if deltaBytes > 0 {
            let instantBps = Double(deltaBytes) / dt
            if hasMeasuredTransfer && smoothedBytesPerSecond > 0 {
                smoothedBytesPerSecond = smoothingAlpha * instantBps + (1.0 - smoothingAlpha) * smoothedBytesPerSecond
            } else {
                smoothedBytesPerSecond = instantBps
            }
            hasMeasuredTransfer = true
            lastTransferTimestamp = timestamp
            return smoothedBytesPerSecond
        }

        // deltaBytes == 0
        let referenceTime = lastTransferTimestamp ?? firstSampleTimestamp ?? prevTime
        let idleDuration = timestamp - referenceTime
        if idleDuration >= stallTimeout {
            smoothedBytesPerSecond = 0
            return 0
        }

        if !hasMeasuredTransfer, let fallbackBps {
            if smoothedBytesPerSecond > 0 {
                smoothedBytesPerSecond = smoothingAlpha * fallbackBps + (1.0 - smoothingAlpha) * smoothedBytesPerSecond
            } else {
                smoothedBytesPerSecond = fallbackBps
            }
            return smoothedBytesPerSecond
        }

        if smoothedBytesPerSecond > 0 {
            let decayed = smoothedBytesPerSecond * 0.55
            smoothedBytesPerSecond = decayed >= 1 ? decayed : 0
        }
        return smoothedBytesPerSecond
    }

    /// Records a direct instantaneous throughput sample (`bytes/sec`, e.g. from `AetherEngine`
    /// live telemetry). Applies EMA smoothing to suppress jitter and decays/zeros cleanly on stalls.
    @discardableResult
    mutating func recordInstantRate(
        _ bytesPerSecond: Double,
        at timestamp: TimeInterval
    ) -> Double {
        let safeRate = (bytesPerSecond.isFinite && bytesPerSecond > 0) ? bytesPerSecond : 0
        if firstSampleTimestamp == nil {
            firstSampleTimestamp = timestamp
        }
        lastSampleTimestamp = timestamp

        if safeRate > 0 {
            if hasMeasuredTransfer && smoothedBytesPerSecond > 0 {
                smoothedBytesPerSecond = smoothingAlpha * safeRate + (1.0 - smoothingAlpha) * smoothedBytesPerSecond
            } else {
                smoothedBytesPerSecond = safeRate
            }
            hasMeasuredTransfer = true
            lastTransferTimestamp = timestamp
            return smoothedBytesPerSecond
        }

        let referenceTime = lastTransferTimestamp ?? firstSampleTimestamp ?? timestamp
        if (timestamp - referenceTime) >= stallTimeout {
            smoothedBytesPerSecond = 0
            return 0
        }

        if smoothedBytesPerSecond > 0 {
            let decayed = smoothedBytesPerSecond * 0.55
            smoothedBytesPerSecond = decayed >= 1 ? decayed : 0
        }
        return smoothedBytesPerSecond
    }
}

/// Reusable `@MainActor` live throughput tracker supporting BOTH `AVPlayerItem.accessLog()`
/// sampling and direct external throughput feeds (e.g. `AetherEngine` live telemetry or
/// local HLS cache proxy download meters).
@MainActor
@Observable
final class RelayAVPlayerSpeedTracker {
    private(set) var bytesPerSecond: Double = 0
    private(set) var formattedSpeed: String? = nil
    private(set) var isTracking: Bool = false

    @ObservationIgnored private weak var player: AVPlayer?
    @ObservationIgnored private var externalThroughputProvider: (@MainActor () -> Double?)? = nil
    @ObservationIgnored private var estimator = RelayThroughputEstimator()
    @ObservationIgnored private var externalEstimator = RelayThroughputEstimator()
    @ObservationIgnored private var lastExternalSampleTimestamp: TimeInterval? = nil
    @ObservationIgnored private let nowProvider: @Sendable () -> TimeInterval
    @ObservationIgnored private let sampleTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    @ObservationIgnored private var active = false

    init(
        nowProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.nowProvider = nowProvider
    }

    deinit {
        let task = sampleTaskLock.withLock { current -> Task<Void, Never>? in
            let existing = current
            current = nil
            return existing
        }
        task?.cancel()
    }

    func attach(player: AVPlayer) {
        if self.player !== player {
            self.player = player
            reset()
        }
    }

    /// Attaches an external pull throughput provider returning live `bytes/sec` (e.g. from
    /// `AetherEngine` telemetry). Returning `nil` falls back to `AVPlayerItem.accessLog()`.
    func attachExternalThroughputProvider(_ provider: (@MainActor () -> Double?)?) {
        self.externalThroughputProvider = provider
        if provider == nil {
            externalEstimator.reset()
            lastExternalSampleTimestamp = nil
        }
        if active {
            sampleOnce()
        }
    }

    /// Directly ingests a live instantaneous throughput sample (`bytes/sec`) from an external
    /// engine (such as `AetherEngine` live telemetry), updating `bytesPerSecond` and
    /// `formattedSpeed` immediately with EMA smoothing.
    func ingestExternalThroughput(
        bytesPerSecond rawBytesPerSecond: Double,
        at timestamp: TimeInterval? = nil
    ) {
        let now = timestamp ?? nowProvider()
        lastExternalSampleTimestamp = now
        let bps = externalEstimator.recordInstantRate(rawBytesPerSecond, at: now)
        bytesPerSecond = bps
        formattedSpeed = RelayNetworkSpeedFormatter.formatOptional(bytesPerSecond: bps)
    }

    /// Directly ingests a cumulative byte counter from an external streaming engine or cache proxy.
    func ingestExternalTotalBytes(
        _ totalBytes: Int64,
        at timestamp: TimeInterval? = nil,
        observedBitrateFallback: Double? = nil
    ) {
        let now = timestamp ?? nowProvider()
        lastExternalSampleTimestamp = now
        let bps = externalEstimator.record(
            totalBytes: totalBytes,
            at: now,
            observedBitrateFallback: observedBitrateFallback
        )
        bytesPerSecond = bps
        formattedSpeed = RelayNetworkSpeedFormatter.formatOptional(bytesPerSecond: bps)
    }

    func reset() {
        estimator.reset()
        externalEstimator.reset()
        lastExternalSampleTimestamp = nil
        bytesPerSecond = 0
        formattedSpeed = nil
    }

    func setActive(_ shouldTrack: Bool) {
        guard active != shouldTrack else { return }
        active = shouldTrack
        isTracking = shouldTrack

        if shouldTrack {
            startSamplingLoop()
        } else {
            cancelSamplingLoop()
            estimator.reset()
            externalEstimator.reset()
            lastExternalSampleTimestamp = nil
            bytesPerSecond = 0
            formattedSpeed = nil
        }
    }

    func stop() {
        active = false
        isTracking = false
        cancelSamplingLoop()
        player = nil
        externalThroughputProvider = nil
        estimator.reset()
        externalEstimator.reset()
        lastExternalSampleTimestamp = nil
        bytesPerSecond = 0
        formattedSpeed = nil
    }

    private func startSamplingLoop() {
        cancelSamplingLoop()
        sampleOnce()

        let task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self, self.active else { break }
                self.sampleOnce()
            }
        }
        sampleTaskLock.withLock { $0 = task }
    }

    private func cancelSamplingLoop() {
        let existing = sampleTaskLock.withLock { current -> Task<Void, Never>? in
            let task = current
            current = nil
            return task
        }
        existing?.cancel()
    }

    private func sampleOnce() {
        let now = nowProvider()

        // 1. Pull external throughput provider (e.g. AetherEngine live telemetry)
        if let provider = externalThroughputProvider, let externalBps = provider() {
            if (externalBps.isFinite && externalBps > 0) || player?.currentItem == nil {
                lastExternalSampleTimestamp = now
                let bps = externalEstimator.recordInstantRate(externalBps, at: now)
                bytesPerSecond = bps
                formattedSpeed = RelayNetworkSpeedFormatter.formatOptional(bytesPerSecond: bps)
                return
            }
        }

        // 2. Preserve recently pushed external telemetry; zero it cleanly after stallTimeout if idle
        if let lastExternal = lastExternalSampleTimestamp {
            let idleDuration = now - lastExternal
            if idleDuration < externalEstimator.stallTimeout {
                return
            }
            if player?.currentItem == nil {
                let bps = externalEstimator.recordInstantRate(0, at: now)
                bytesPerSecond = bps
                formattedSpeed = RelayNetworkSpeedFormatter.formatOptional(bytesPerSecond: bps)
                return
            }
        }

        // 3. Fallback to AVPlayerItem.accessLog() sampling
        guard let item = player?.currentItem else {
            bytesPerSecond = 0
            formattedSpeed = nil
            return
        }
        let rawEvents = (item.accessLog()?.events ?? []).map {
            (bytesTransferred: $0.numberOfBytesTransferred, observedBitrate: $0.observedBitrate)
        }
        let snapshot = RelayAccessLogSnapshot.aggregate(events: rawEvents)
        let bps = estimator.record(
            totalBytes: snapshot.totalBytesTransferred,
            at: now,
            observedBitrateFallback: snapshot.latestObservedBitrate
        )
        bytesPerSecond = bps
        formattedSpeed = RelayNetworkSpeedFormatter.formatOptional(bytesPerSecond: bps)
    }
}

/// Unified alias for `RelayAVPlayerSpeedTracker`, reflecting support for both `AetherEngine`
/// live telemetry feeds and `AVPlayerItemAccessLog` sampling.
typealias RelayLiveSpeedTracker = RelayAVPlayerSpeedTracker

// MARK: - Video Player Gesture State Machine & Native UIKit Overlay

enum RelayVideoGestureAction: Equatable, Sendable {
    case none
    case toggleControls(visible: Bool)
    case togglePlayPause
    case startLongPressBoost(rate: Float)
    case endLongPressBoost(restoreRate: Float, shouldResumePlaying: Bool)
}

/// Deterministic, unit-testable state machine governing tap vs. true long-press speed boost.
/// Guarantees that a short tap (< 0.35s) toggles HUD controls and NEVER triggers 2x playback.
struct RelayVideoGestureStateMachine: Sendable {
    static let longPressThreshold: TimeInterval = 0.35
    static let maxLongPressMovement: CGFloat = 14

    private(set) var isControlsVisible: Bool
    private(set) var isLongPressSpeeding: Bool = false
    private(set) var activeBoostRate: Float? = nil

    private var pressStartTime: TimeInterval? = nil
    private var pressStartLocation: CGPoint? = nil
    private var pressCancelledByMovement: Bool = false
    private var savedRateBeforeBoost: Float = 1.0
    private var wasPlayingBeforeBoost: Bool = false

    init(isControlsVisible: Bool = true) {
        self.isControlsVisible = isControlsVisible
    }

    static func boostRate(for baseRate: Float) -> Float {
        baseRate >= 2.0 ? 3.0 : 2.0
    }

    mutating func setControlsVisible(_ visible: Bool) {
        isControlsVisible = visible
    }

    mutating func updateSelectedRate(_ rate: Float) {
        if isLongPressSpeeding {
            savedRateBeforeBoost = rate
        }
    }

    /// Touch down at t = 0ms. Never activates speed boost immediately.
    @discardableResult
    mutating func beginPress(at point: CGPoint, timestamp: TimeInterval) -> RelayVideoGestureAction {
        pressStartTime = timestamp
        pressStartLocation = point
        pressCancelledByMovement = false
        return .none
    }

    /// Evaluates elapsed hold time and finger displacement. Only enters speed boost
    /// once held for `>= 0.35s` with movement `< 14pt` while video is actively playing.
    mutating func updatePress(
        at point: CGPoint,
        timestamp: TimeInterval,
        isPlaying: Bool,
        selectedRate: Float
    ) -> RelayVideoGestureAction {
        guard !isLongPressSpeeding,
              let startTime = pressStartTime,
              let startPoint = pressStartLocation else {
            return .none
        }

        let distance = hypot(point.x - startPoint.x, point.y - startPoint.y)
        if distance >= Self.maxLongPressMovement {
            pressCancelledByMovement = true
            return .none
        }

        guard !pressCancelledByMovement,
              (timestamp - startTime) >= Self.longPressThreshold else {
            return .none
        }

        return activateLongPressBoost(isPlaying: isPlaying, selectedRate: selectedRate)
    }

    /// Directly activates long-press speed boost once UIKit's `UILongPressGestureRecognizer`
    /// reaches `.began` (after `>= 0.35s` and `< 14pt` movement).
    mutating func activateLongPressBoost(isPlaying: Bool, selectedRate: Float) -> RelayVideoGestureAction {
        guard !isLongPressSpeeding, isPlaying else {
            return .none
        }
        let targetRate = Self.boostRate(for: selectedRate)
        savedRateBeforeBoost = selectedRate
        wasPlayingBeforeBoost = true
        isLongPressSpeeding = true
        activeBoostRate = targetRate
        return .startLongPressBoost(rate: targetRate)
    }

    /// Completes a tracked press. Releases speed boost if active; otherwise treats a short,
    /// stationary press as a single tap toggling HUD controls.
    mutating func endPress(at point: CGPoint, timestamp: TimeInterval) -> RelayVideoGestureAction {
        defer { clearPressTracking() }

        if isLongPressSpeeding {
            let restoreRate = savedRateBeforeBoost
            let resume = wasPlayingBeforeBoost
            isLongPressSpeeding = false
            activeBoostRate = nil
            wasPlayingBeforeBoost = false
            return .endLongPressBoost(restoreRate: restoreRate, shouldResumePlaying: resume)
        }

        guard let startTime = pressStartTime,
              let startPoint = pressStartLocation,
              !pressCancelledByMovement else {
            return .none
        }

        let distance = hypot(point.x - startPoint.x, point.y - startPoint.y)
        let elapsed = timestamp - startTime
        if distance < Self.maxLongPressMovement && elapsed < Self.longPressThreshold {
            isControlsVisible.toggle()
            return .toggleControls(visible: isControlsVisible)
        }

        return .none
    }

    /// Cancels any active press or long-press boost (e.g. interruption, gesture cancellation, view disappear).
    mutating func cancelPress() -> RelayVideoGestureAction {
        clearPressTracking()
        guard isLongPressSpeeding else { return .none }
        let restoreRate = savedRateBeforeBoost
        let resume = wasPlayingBeforeBoost
        isLongPressSpeeding = false
        activeBoostRate = nil
        wasPlayingBeforeBoost = false
        return .endLongPressBoost(restoreRate: restoreRate, shouldResumePlaying: resume)
    }

    mutating func handleSingleTap() -> RelayVideoGestureAction {
        guard !isLongPressSpeeding else { return .none }
        isControlsVisible.toggle()
        return .toggleControls(visible: isControlsVisible)
    }

    mutating func handleDoubleTap() -> RelayVideoGestureAction {
        guard !isLongPressSpeeding else { return .none }
        return .togglePlayPause
    }

    private mutating func clearPressTracking() {
        pressStartTime = nil
        pressStartLocation = nil
        pressCancelledByMovement = false
    }
}

/// Native UIKit gesture canvas placed above the video layer and below HUD controls.
/// Strictly separates single tap (HUD toggle), double tap (play/pause), true long press
/// (>= 0.35s, < 14pt movement for 2x/3x boost), horizontal seek pan, and optional swipe-down dismiss,
/// while yielding screen edges to system gestures and never hijacking HUD buttons/sliders.
struct RelayVideoGestureOverlay: UIViewRepresentable {
    var onSingleTap: @MainActor () -> Void
    var onDoubleTap: (@MainActor () -> Void)? = nil
    var onLongPressChanged: @MainActor (Bool) -> Void
    var onHorizontalPanChanged: @MainActor (CGFloat) -> Void
    var onHorizontalPanEnded: @MainActor (CGFloat, Bool) -> Void
    var onVerticalDismissEnded: (@MainActor () -> Void)? = nil
    var excludedTopHeight: CGFloat = 0
    var excludedBottomHeight: CGFloat = 0

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isMultipleTouchEnabled = false
        context.coordinator.installGestures(on: view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.update(parent: self)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.resetOnDismantle()
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private enum PanMode {
            case none
            case horizontal
            case verticalDismiss
        }

        private var parent: RelayVideoGestureOverlay
        private var singleTap: UITapGestureRecognizer?
        private var doubleTap: UITapGestureRecognizer?
        private var longPress: UILongPressGestureRecognizer?
        private var pan: UIPanGestureRecognizer?

        private var isLongPressActive = false
        private var activePanMode: PanMode = .none

        init(parent: RelayVideoGestureOverlay) {
            self.parent = parent
            super.init()
        }

        func installGestures(on view: UIView) {
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap))
            doubleTap.numberOfTapsRequired = 2
            doubleTap.isEnabled = (parent.onDoubleTap != nil)
            doubleTap.delegate = self

            let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
            singleTap.numberOfTapsRequired = 1
            singleTap.delegate = self

            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            longPress.minimumPressDuration = RelayVideoGestureStateMachine.longPressThreshold
            longPress.allowableMovement = RelayVideoGestureStateMachine.maxLongPressMovement
            longPress.delegate = self

            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self

            singleTap.require(toFail: doubleTap)
            singleTap.require(toFail: longPress)
            singleTap.require(toFail: pan)
            doubleTap.require(toFail: longPress)
            doubleTap.require(toFail: pan)

            view.addGestureRecognizer(doubleTap)
            view.addGestureRecognizer(singleTap)
            view.addGestureRecognizer(longPress)
            view.addGestureRecognizer(pan)

            self.doubleTap = doubleTap
            self.singleTap = singleTap
            self.longPress = longPress
            self.pan = pan
        }

        func update(parent: RelayVideoGestureOverlay) {
            self.parent = parent
            doubleTap?.isEnabled = (parent.onDoubleTap != nil)
        }

        func resetOnDismantle() {
            if isLongPressActive {
                isLongPressActive = false
                parent.onLongPressChanged(false)
            }
            if activePanMode == .horizontal {
                activePanMode = .none
                parent.onHorizontalPanEnded(0, false)
            } else {
                activePanMode = .none
            }
        }

        @objc private func handleSingleTap() {
            guard !isLongPressActive else { return }
            parent.onSingleTap()
        }

        @objc private func handleDoubleTap() {
            guard !isLongPressActive else { return }
            parent.onDoubleTap?()
        }

        @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            switch recognizer.state {
            case .began:
                guard !isLongPressActive else { return }
                isLongPressActive = true
                parent.onLongPressChanged(true)
            case .ended, .cancelled, .failed:
                guard isLongPressActive else { return }
                isLongPressActive = false
                parent.onLongPressChanged(false)
            default:
                break
            }
        }

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            let translation = recognizer.translation(in: recognizer.view)
            switch activePanMode {
            case .horizontal:
                switch recognizer.state {
                case .began, .changed:
                    parent.onHorizontalPanChanged(translation.x)
                case .ended:
                    activePanMode = .none
                    parent.onHorizontalPanEnded(translation.x, true)
                case .cancelled, .failed:
                    activePanMode = .none
                    parent.onHorizontalPanEnded(translation.x, false)
                default:
                    break
                }
            case .verticalDismiss:
                switch recognizer.state {
                case .ended:
                    activePanMode = .none
                    if translation.y > 110 && abs(translation.x) < 70 {
                        parent.onVerticalDismissEnded?()
                    }
                case .cancelled, .failed:
                    activePanMode = .none
                default:
                    break
                }
            case .none:
                break
            }
        }

        // MARK: - UIGestureRecognizerDelegate

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if Self.isInsideInteractiveControl(touch.view, stopAt: gestureRecognizer.view) {
                return false
            }

            if let view = gestureRecognizer.view {
                let location = touch.location(in: view)
                if parent.excludedTopHeight > 0 && location.y <= parent.excludedTopHeight {
                    return false
                }
                if parent.excludedBottomHeight > 0 && location.y >= view.bounds.height - parent.excludedBottomHeight {
                    return false
                }
            }

            guard gestureRecognizer === pan || gestureRecognizer === longPress,
                  let view = gestureRecognizer.view else {
                return true
            }
            let location = touch.location(in: view)
            let horizontalEdgeInset: CGFloat = 22
            let verticalEdgeInset: CGFloat = 24
            if view.bounds.width > horizontalEdgeInset * 2,
               (location.x < horizontalEdgeInset || location.x > view.bounds.width - horizontalEdgeInset) {
                return false
            }
            if view.bounds.height > verticalEdgeInset * 2,
               (location.y < verticalEdgeInset || location.y > view.bounds.height - verticalEdgeInset) {
                return false
            }
            return true
        }

        private static func isInsideInteractiveControl(_ touchedView: UIView?, stopAt rootView: UIView?) -> Bool {
            var cursor = touchedView
            while let current = cursor, current !== rootView {
                if current is UIControl {
                    return true
                }
                cursor = current.superview
            }
            return false
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === pan, let pan else {
                return true
            }
            if isLongPressActive {
                return false
            }
            let velocity = pan.velocity(in: pan.view)
            if abs(velocity.x) > abs(velocity.y) * 1.15 {
                activePanMode = .horizontal
                return true
            }
            if parent.onVerticalDismissEnded != nil,
               velocity.y > 0,
               abs(velocity.y) > abs(velocity.x) * 1.35 {
                activePanMode = .verticalDismiss
                return true
            }
            activePanMode = .none
            return false
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }
    }
}

// MARK: - Shared Video Player HUD Pills

/// Top status capsule displayed only while a true long-press speed boost is active.
struct RelayLongPressSpeedBadge: View {
    let rate: Float

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "forward.fill")
                .font(.system(size: 12, weight: .bold))
            Text(String(format: "%.1fx 倍速播放中", locale: Locale(identifier: "en_US_POSIX"), rate))
                .font(.system(size: 13.5, weight: .bold))
                .monospacedDigit()
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Capsule().fill(.black.opacity(0.72)))
        .allowsHitTesting(false)
    }
}

/// Lightweight top speed capsule displayed unobtrusively during network buffering/loading.
struct RelayBufferingSpeedPill: View {
    let speedText: String
    var prefix: String? = nil

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
            if let prefix, !prefix.isEmpty {
                Text("\(prefix) · \(speedText)")
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
            } else {
                Text(speedText)
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .background(Capsule().fill(.black.opacity(0.58)))
        .allowsHitTesting(false)
    }
}
