import AVFoundation
import Foundation

// MARK: - Seek Stabilizer (Anti-Snapback State Machine)

/// Pure, deterministic state machine that prevents periodic `AVPlayer` time observers
/// from overwriting UI scrub/seek state with stale pre-seek timestamps while an
/// asynchronous `seek(to:)` is in flight.
struct RelaySeekStabilizer: Equatable, Sendable {
    let arrivalTolerance: Double
    let settleTimeout: TimeInterval

    private(set) var isScrubbing: Bool = false
    private(set) var pendingTargetSeconds: Double? = nil
    private(set) var activeToken: UInt64 = 0
    private(set) var pendingStartedAt: TimeInterval? = nil

    init(
        arrivalTolerance: Double = 0.75,
        settleTimeout: TimeInterval = 3.0
    ) {
        self.arrivalTolerance = max(0.05, arrivalTolerance.isFinite ? arrivalTolerance : 0.75)
        self.settleTimeout = max(0.25, settleTimeout.isFinite ? settleTimeout : 3.0)
    }

    var isAwaitingSeekSettle: Bool {
        pendingTargetSeconds != nil
    }

    /// Marks the start of an interactive scrub session, immediately freezing external
    /// periodic time updates from resetting the UI position.
    mutating func beginScrub() {
        isScrubbing = true
    }

    /// Ends an interactive scrub session without committing a seek (e.g., cancelled touch).
    mutating func endScrubWithoutSeek() {
        isScrubbing = false
    }

    /// Commits a seek target and issues a monotonically increasing `seekToken` used to
    /// discard stale/preempted completion callbacks.
    @discardableResult
    mutating func commitSeek(
        target: Double,
        now: TimeInterval = Date().timeIntervalSinceReferenceDate
    ) -> UInt64 {
        let sanitizedTarget = (target.isFinite && target > 0) ? target : 0
        isScrubbing = false
        activeToken &+= 1
        if activeToken == 0 {
            activeToken = 1
        }
        pendingTargetSeconds = sanitizedTarget
        pendingStartedAt = now
        return activeToken
    }

    /// Records completion of an `AVPlayer.seek(to:completionHandler:)` call.
    /// Preempted tokens (`token != activeToken`) are always ignored.
    mutating func markSeekCompletion(
        token: UInt64,
        finished: Bool,
        now: TimeInterval = Date().timeIntervalSinceReferenceDate
    ) {
        guard pendingTargetSeconds != nil, token == activeToken else {
            return
        }
        if finished {
            pendingTargetSeconds = nil
            pendingStartedAt = nil
        } else if let startedAt = pendingStartedAt, (now - startedAt) >= settleTimeout {
            pendingTargetSeconds = nil
            pendingStartedAt = nil
        }
    }

    /// Evaluates whether an incoming periodic time observer sample should update UI state.
    /// Releases the pending lock once the player arrives within `±arrivalTolerance` or
    /// exceeds `settleTimeout`.
    mutating func shouldAcceptTimeUpdate(
        _ reportedSeconds: Double,
        now: TimeInterval = Date().timeIntervalSinceReferenceDate
    ) -> Bool {
        if isScrubbing {
            return false
        }

        guard let target = pendingTargetSeconds else {
            return true
        }

        if let startedAt = pendingStartedAt, (now - startedAt) >= settleTimeout {
            pendingTargetSeconds = nil
            pendingStartedAt = nil
            return true
        }

        if reportedSeconds.isFinite, abs(reportedSeconds - target) <= arrivalTolerance {
            pendingTargetSeconds = nil
            pendingStartedAt = nil
            return true
        }

        return false
    }

    /// Clears all scrubbing and pending seek locks (e.g., on stream switch or stop).
    /// `activeToken` remains monotonic so any in-flight completion callbacks from the
    /// previous stream are automatically rejected.
    mutating func reset() {
        isScrubbing = false
        pendingTargetSeconds = nil
        pendingStartedAt = nil
        activeToken &+= 1
        if activeToken == 0 {
            activeToken = 1
        }
    }
}

// MARK: - Seek Tolerance Configuration (Fast Keyframe vs. Frame-Exact)

/// Shared seek tolerance policy governing instant keyframe-snapping seeks (`±2.0s` for
/// scrubbing / skip jumps) versus frame-exact seeks (`.zero` when explicitly requested).
struct RelayVideoSeekConfig: Equatable, Sendable {
    let toleranceBeforeSeconds: Double
    let toleranceAfterSeconds: Double
    let isExact: Bool

    /// Fast keyframe-snapping seek (`±2.0s` tolerance) for instant post-scrub and skip resume.
    static let fastKeyframe = RelayVideoSeekConfig(
        toleranceBeforeSeconds: 2.0,
        toleranceAfterSeconds: 2.0,
        isExact: false
    )

    /// Frame-exact seek (`.zero` tolerance) when exact frame accuracy is explicitly required.
    static let exact = RelayVideoSeekConfig(
        toleranceBeforeSeconds: 0,
        toleranceAfterSeconds: 0,
        isExact: true
    )

    init(
        toleranceBeforeSeconds: Double,
        toleranceAfterSeconds: Double,
        isExact: Bool? = nil
    ) {
        let safeBefore = (toleranceBeforeSeconds.isFinite && toleranceBeforeSeconds > 0) ? toleranceBeforeSeconds : 0
        let safeAfter = (toleranceAfterSeconds.isFinite && toleranceAfterSeconds > 0) ? toleranceAfterSeconds : 0
        self.toleranceBeforeSeconds = safeBefore
        self.toleranceAfterSeconds = safeAfter
        self.isExact = isExact ?? (safeBefore == 0 && safeAfter == 0)
    }

    var toleranceBefore: CMTime {
        isExact ? .zero : CMTime(seconds: toleranceBeforeSeconds, preferredTimescale: 600)
    }

    var toleranceAfter: CMTime {
        isExact ? .zero : CMTime(seconds: toleranceAfterSeconds, preferredTimescale: 600)
    }

    static func preferred(exact: Bool = false) -> RelayVideoSeekConfig {
        exact ? .exact : .fastKeyframe
    }

    @MainActor
    func seek(
        player: AVPlayer,
        to seconds: Double,
        completionHandler: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        let safeSeconds = (seconds.isFinite && seconds > 0) ? seconds : 0
        let target = CMTime(seconds: safeSeconds, preferredTimescale: 600)
        if let completionHandler {
            player.seek(
                to: target,
                toleranceBefore: toleranceBefore,
                toleranceAfter: toleranceAfter
            ) { finished in
                Task { @MainActor in
                    completionHandler(finished)
                }
            }
        } else {
            player.seek(
                to: target,
                toleranceBefore: toleranceBefore,
                toleranceAfter: toleranceAfter
            )
        }
    }
}

// MARK: - Adaptive Forward Buffer Policy (Instant-TTFF Startup + Stall Escalation)

/// Pure adaptive buffering policy for `AVPlayerItem`.
/// Starts with a tight `1.5s` forward buffer for instant first-frame startup and instant
/// post-seek playback, ramps up to `30.0s` once steady playback holds for `>= 2.0s`,
/// and elevates to `45.0s` after stalls while keeping paused background buffering enabled.
struct RelayAdaptiveBufferPolicy: Equatable, Sendable {
    enum Phase: String, Equatable, Sendable {
        case initial
        case steady
        case elevated
    }

    let initialForwardBufferDuration: TimeInterval
    let steadyForwardBufferDuration: TimeInterval
    let stalledForwardBufferDuration: TimeInterval
    let steadyPlaybackThreshold: TimeInterval
    let canUseNetworkResourcesForLiveStreamingWhilePaused: Bool = true

    private(set) var phase: Phase = .initial
    private(set) var currentForwardBufferDuration: TimeInterval
    private(set) var stallCount: Int = 0
    private var steadyPlayStartedAt: TimeInterval? = nil

    init(
        initialForwardBufferDuration: TimeInterval = 1.5,
        steadyForwardBufferDuration: TimeInterval = 30.0,
        stalledForwardBufferDuration: TimeInterval = 45.0,
        steadyPlaybackThreshold: TimeInterval = 2.0
    ) {
        let safeInitial = (initialForwardBufferDuration.isFinite && initialForwardBufferDuration > 0)
            ? initialForwardBufferDuration
            : 1.5
        let safeSteady = (steadyForwardBufferDuration.isFinite && steadyForwardBufferDuration > 0)
            ? min(max(steadyForwardBufferDuration, 25.0), 30.0)
            : 30.0
        let safeStalled = (stalledForwardBufferDuration.isFinite && stalledForwardBufferDuration > 0)
            ? min(max(stalledForwardBufferDuration, 35.0), 45.0)
            : 45.0
        let safeThreshold = (steadyPlaybackThreshold.isFinite && steadyPlaybackThreshold > 0)
            ? steadyPlaybackThreshold
            : 2.0

        self.initialForwardBufferDuration = safeInitial
        self.steadyForwardBufferDuration = safeSteady
        self.stalledForwardBufferDuration = safeStalled
        self.steadyPlaybackThreshold = safeThreshold
        self.currentForwardBufferDuration = safeInitial
    }

    /// Resets buffering state for a newly loaded stream back to low-TTFF initial window.
    mutating func resetForNewStream() {
        phase = .initial
        currentForwardBufferDuration = initialForwardBufferDuration
        stallCount = 0
        steadyPlayStartedAt = nil
    }

    /// Drops buffer target back to `initialForwardBufferDuration` right after a seek
    /// so `AVPlayer` resumes rapidly without waiting to fill 30s+ ahead.
    mutating func noteSeek() {
        phase = .initial
        currentForwardBufferDuration = initialForwardBufferDuration
        steadyPlayStartedAt = nil
    }

    /// Updates steady-playback window tracking and returns the recommended
    /// `preferredForwardBufferDuration`.
    @discardableResult
    mutating func notePlaybackProgress(
        isPlaying: Bool,
        isBuffering: Bool,
        now: TimeInterval = Date().timeIntervalSinceReferenceDate
    ) -> TimeInterval {
        guard isPlaying, !isBuffering else {
            steadyPlayStartedAt = nil
            return currentForwardBufferDuration
        }

        switch phase {
        case .initial:
            if let startedAt = steadyPlayStartedAt {
                if (now - startedAt) >= steadyPlaybackThreshold {
                    phase = .steady
                    currentForwardBufferDuration = steadyForwardBufferDuration
                }
            } else {
                steadyPlayStartedAt = now
            }
        case .steady, .elevated:
            break
        }

        return currentForwardBufferDuration
    }

    /// Escalates forward buffer target to `35.0s–45.0s` when playback stalls.
    @discardableResult
    mutating func noteStall() -> TimeInterval {
        stallCount += 1
        steadyPlayStartedAt = nil
        phase = .elevated
        currentForwardBufferDuration = stalledForwardBufferDuration
        return currentForwardBufferDuration
    }

    @MainActor
    func apply(to item: AVPlayerItem) {
        if item.preferredForwardBufferDuration != currentForwardBufferDuration {
            item.preferredForwardBufferDuration = currentForwardBufferDuration
        }
        if item.canUseNetworkResourcesForLiveStreamingWhilePaused != canUseNetworkResourcesForLiveStreamingWhilePaused {
            item.canUseNetworkResourcesForLiveStreamingWhilePaused = canUseNetworkResourcesForLiveStreamingWhilePaused
        }
    }
}

// MARK: - Stream Recovery & Multi-Line Failover Policy

/// Pure resilience policy governing gated stall watchdog eligibility,
/// bounded exponential-backoff reconnects (`0.6s`, `1.8s`), and full-coverage
/// multi-stream failover that never skips indices below `activeStreamIndex`.
struct RelayStreamRecoveryPolicy: Equatable, Sendable {
    let maxReconnectAttempts: Int
    let reconnectDelays: [TimeInterval]
    let stallWatchdogTimeout: TimeInterval

    private(set) var reconnectAttempts: Int = 0
    private(set) var triedStreamIndices: Set<Int> = []

    init(
        maxReconnectAttempts: Int = 2,
        reconnectDelays: [TimeInterval] = [0.6, 1.8],
        stallWatchdogTimeout: TimeInterval = 8.0
    ) {
        self.maxReconnectAttempts = max(0, maxReconnectAttempts)
        self.reconnectDelays = reconnectDelays.isEmpty ? [0.6, 1.8] : reconnectDelays
        self.stallWatchdogTimeout = max(1.0, stallWatchdogTimeout.isFinite ? stallWatchdogTimeout : 8.0)
    }

    /// Stall watchdog timer is strictly gated: it must NEVER run while paused or scrubbing.
    static func shouldRunStallWatchdog(
        shouldPlayWhenReady: Bool,
        isBuffering: Bool,
        isScrubbing: Bool
    ) -> Bool {
        shouldPlayWhenReady && isBuffering && !isScrubbing
    }

    func shouldRunStallWatchdog(
        shouldPlayWhenReady: Bool,
        isBuffering: Bool,
        isScrubbing: Bool
    ) -> Bool {
        Self.shouldRunStallWatchdog(
            shouldPlayWhenReady: shouldPlayWhenReady,
            isBuffering: isBuffering,
            isScrubbing: isScrubbing
        )
    }

    /// Returns the backoff delay for a 0-based attempt index (`0.6s`, `1.8s`),
    /// or `nil` once `maxReconnectAttempts` is reached.
    func delayForAttempt(_ attemptIndex: Int) -> TimeInterval? {
        guard attemptIndex >= 0, attemptIndex < maxReconnectAttempts else {
            return nil
        }
        if reconnectDelays.indices.contains(attemptIndex) {
            return reconnectDelays[attemptIndex]
        }
        return reconnectDelays.last
    }

    /// Consumes the next reconnect attempt and returns its backoff delay, or `nil` if exhausted.
    mutating func nextReconnectDelay() -> TimeInterval? {
        guard let delay = delayForAttempt(reconnectAttempts) else {
            return nil
        }
        reconnectAttempts += 1
        return delay
    }

    mutating func resetReconnectAttempts() {
        reconnectAttempts = 0
    }

    mutating func markStreamTried(_ index: Int) {
        guard index >= 0 else { return }
        triedStreamIndices.insert(index)
    }

    /// Pure stream selector that guarantees 100% traversal over all untried indices in `0..<totalCount`,
    /// including `index < currentIndex`.
    static func nextStreamIndex(
        currentIndex: Int,
        totalCount: Int,
        triedIndices: Set<Int>
    ) -> Int? {
        guard totalCount > 0 else { return nil }
        for idx in 0..<totalCount where idx != currentIndex && !triedIndices.contains(idx) {
            return idx
        }
        return nil
    }

    /// Marks `currentIndex` as tried and picks the next untried stream index (if any).
    mutating func selectNextUntriedStream(currentIndex: Int, totalCount: Int) -> Int? {
        if currentIndex >= 0 && currentIndex < totalCount {
            triedStreamIndices.insert(currentIndex)
        }
        guard let next = Self.nextStreamIndex(
            currentIndex: currentIndex,
            totalCount: totalCount,
            triedIndices: triedStreamIndices
        ) else {
            return nil
        }
        triedStreamIndices.insert(next)
        return next
    }

    mutating func resetAll() {
        reconnectAttempts = 0
        triedStreamIndices.removeAll()
    }
}
