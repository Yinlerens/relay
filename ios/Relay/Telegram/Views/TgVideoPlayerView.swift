import AVFoundation
import AVKit
import Observation
import os
import Photos
import SwiftUI
import UIKit

private struct RelaySendableObserverToken: @unchecked Sendable {
    let token: NSObjectProtocol
}

private final class RelayNotificationTokenBag: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<[RelaySendableObserverToken]>(initialState: [])

    func add(_ token: NSObjectProtocol) {
        let wrapped = RelaySendableObserverToken(token: token)
        lock.withLock { $0.append(wrapped) }
    }

    func removeAll() {
        let tokens = lock.withLock { current -> [RelaySendableObserverToken] in
            let copy = current
            current.removeAll()
            return copy
        }
        for entry in tokens {
            NotificationCenter.default.removeObserver(entry.token)
        }
    }

    deinit {
        removeAll()
    }
}

/// Thread-safe holder so `TgVideoPlayerCoordinator.deinit` can always detach its periodic time observer under Swift 6.
private final class RelayTimeObserverBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var player: AVPlayer?
    private var observer: Any?

    func set(player: AVPlayer, observer: Any) {
        let previous: (AVPlayer?, Any?)
        lock.lock()
        previous = (self.player, self.observer)
        self.player = player
        self.observer = observer
        lock.unlock()
        if let prevPlayer = previous.0, let prevObserver = previous.1 {
            prevPlayer.removeTimeObserver(prevObserver)
        }
    }

    func remove() {
        let previous: (AVPlayer?, Any?)
        lock.lock()
        previous = (self.player, self.observer)
        self.player = nil
        self.observer = nil
        lock.unlock()
        if let prevPlayer = previous.0, let prevObserver = previous.1 {
            prevPlayer.removeTimeObserver(prevObserver)
        }
    }

    deinit {
        remove()
    }
}

// MARK: - Player Coordinator + Native PiP Controller

@MainActor
final class TgVideoPlayerCoordinator: NSObject, AVPictureInPictureControllerDelegate {
    let player = AVPlayer()
    var pipController: AVPictureInPictureController?
    var desiredRate: Float = 1.0
    var shouldPlayWhenReady = true {
        didSet {
            evaluateStallWatchdog()
        }
    }
    private(set) var isPiPActive = false
    private(set) var isRestoringFromPiP = false
    private(set) var streamGeneration: UInt64 = 0
    private(set) var seekStabilizer = RelaySeekStabilizer()
    private(set) var adaptiveBufferPolicy = RelayAdaptiveBufferPolicy()
    var recoveryPolicy = RelayStreamRecoveryPolicy()
    private(set) var bufferedAheadSeconds: Double = 0
    private(set) var isStallWatchdogActive: Bool = false

    // Snapshot metadata preserved while hosted in TgStore during PiP.
    var isUsingRemux: Bool = false
    var remuxBaseOffset: Double = 0
    var lastKnownDuration: Double = 0
    var lastKnownPlayerItemSeconds: Double = 0
    var lastKnownBufferedTime: Double = 0

    var effectiveCurrentSeconds: Double {
        let raw = player.currentTime().seconds
        let itemSeconds = (raw.isFinite && raw >= 0) ? raw : lastKnownPlayerItemSeconds
        return isUsingRemux ? (remuxBaseOffset + itemSeconds) : itemSeconds
    }

    var effectiveDurationSeconds: Double {
        let itemDur = player.currentItem?.duration.seconds ?? 0
        let validItemDur = (itemDur.isFinite && itemDur > 0) ? itemDur : 0
        return max(lastKnownDuration, validItemDur)
    }

    private var preparedForLoadGeneration: UInt64?
    private var hasUserSeekedSinceLoad = false
    private var audioSessionActivated = false
    private var hasAudioSessionObservers = false
    private var wasPlayingBeforeInterruption = false
    private weak var activePlayerLayer: AVPlayerLayer?
    private let timeObserverBox = RelayTimeObserverBox()
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var bufferEmptyObservation: NSKeyValueObservation?
    private var likelyToKeepUpObservation: NSKeyValueObservation?
    private var lastReportedBuffering: Bool?
    private let notificationBag = RelayNotificationTokenBag()
    private let audioSessionNotificationBag = RelayNotificationTokenBag()
    private let stallWatchdogLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    var onTimeUpdate: ((Double, Double, Double) -> Void)?
    var onBufferingChanged: ((Bool) -> Void)?
    var onError: ((String) -> Void)?
    var onStallTimeout: (() -> Void)?
    var onPlaybackEnded: (() -> Void)?
    var onPlaybackPausedExternally: (() -> Void)?
    var onPlaybackResumedExternally: (() -> Void)?
    var onPiPStopped: (() -> Void)?
    var onRestoreFromPiP: (() -> Void)?

    override init() {
        super.init()
        player.automaticallyWaitsToMinimizeStalling = true
        configureAudioSession()
    }

    deinit {
        let task = stallWatchdogLock.withLock { current -> Task<Void, Never>? in
            let existing = current
            current = nil
            return existing
        }
        task?.cancel()
        timeObserverBox.remove()
        notificationBag.removeAll()
        audioSessionNotificationBag.removeAll()
    }

    func clearRestoringFromPiPFlag() {
        isRestoringFromPiP = false
    }

    func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
        try? session.setActive(true)
        audioSessionActivated = true
        registerAudioSessionObserversIfNeeded()
    }

    private func registerAudioSessionObserversIfNeeded() {
        guard !hasAudioSessionObservers else { return }
        hasAudioSessionObservers = true

        let interruptionToken = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsValue = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            MainActor.assumeIsolated {
                self?.handleAudioSessionInterruption(typeValue: typeValue, optionsValue: optionsValue)
            }
        }
        audioSessionNotificationBag.add(interruptionToken)

        let routeChangeToken = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            MainActor.assumeIsolated {
                self?.handleAudioSessionRouteChange(reasonValue: reasonValue)
            }
        }
        audioSessionNotificationBag.add(routeChangeToken)
    }

    private func handleAudioSessionInterruption(typeValue: UInt?, optionsValue: UInt?) {
        guard let typeValue, let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            return
        }
        switch type {
        case .began:
            wasPlayingBeforeInterruption = shouldPlayWhenReady || player.timeControlStatus == .playing
            shouldPlayWhenReady = false
            player.pause()
            refreshBufferingState(force: true)
            onPlaybackPausedExternally?()
        case .ended:
            let shouldResume = optionsValue
                .map { AVAudioSession.InterruptionOptions(rawValue: $0).contains(.shouldResume) } ?? false
            let resume = wasPlayingBeforeInterruption && shouldResume
            wasPlayingBeforeInterruption = false
            if resume && player.currentItem != nil {
                configureAudioSession()
                shouldPlayWhenReady = true
                player.playImmediately(atRate: desiredRate)
                refreshBufferingState(force: true)
                onPlaybackResumedExternally?()
            }
        @unknown default:
            break
        }
    }

    private func handleAudioSessionRouteChange(reasonValue: UInt?) {
        guard let reasonValue, let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else {
            return
        }
        if reason == .oldDeviceUnavailable {
            wasPlayingBeforeInterruption = false
            shouldPlayWhenReady = false
            player.pause()
            refreshBufferingState(force: true)
            onPlaybackPausedExternally?()
        }
    }

    func attachLayer(_ layer: AVPlayerLayer) {
        activePlayerLayer = layer
        layer.player = player
        layer.videoGravity = .resizeAspect
        if !isPiPActive && pipController?.playerLayer !== layer {
            pipController?.delegate = nil
            pipController = nil
        }
        if pipController == nil && AVPictureInPictureController.isPictureInPictureSupported() {
            pipController = AVPictureInPictureController(playerLayer: layer)
            pipController?.delegate = self
            pipController?.canStartPictureInPictureAutomaticallyFromInline = true
        }
    }

    private func rebindPiPControllerIfNeeded() {
        guard !isPiPActive, let layer = activePlayerLayer else { return }
        if pipController?.playerLayer !== layer {
            pipController?.delegate = nil
            pipController = nil
            if AVPictureInPictureController.isPictureInPictureSupported() {
                pipController = AVPictureInPictureController(playerLayer: layer)
                pipController?.delegate = self
                pipController?.canStartPictureInPictureAutomaticallyFromInline = true
            }
        }
    }

    /// Immediately pauses any previous stream, detaches all observers, advances `streamGeneration`,
    /// and resets seek/buffer state BEFORE entering async ticket resolution so stale callbacks
    /// cannot pollute `remuxBaseOffset` or `currentTime`.
    @discardableResult
    func prepareForStreamSwitch() -> UInt64 {
        streamGeneration &+= 1
        if streamGeneration == 0 {
            streamGeneration = 1
        }
        preparedForLoadGeneration = streamGeneration
        hasUserSeekedSinceLoad = false
        stopStallWatchdog()
        cleanupItemObservers()
        player.currentItem?.cancelPendingSeeks()
        player.pause()
        player.replaceCurrentItem(with: nil)
        seekStabilizer.reset()
        adaptiveBufferPolicy.resetForNewStream()
        bufferedAheadSeconds = 0
        return streamGeneration
    }

    func beginScrub() {
        seekStabilizer.beginScrub()
        evaluateStallWatchdog()
    }

    func endScrubWithoutSeek() {
        seekStabilizer.endScrubWithoutSeek()
        evaluateStallWatchdog()
    }

    func evaluateTimeUpdate(
        _ reportedSeconds: Double,
        now: TimeInterval = Date().timeIntervalSinceReferenceDate
    ) -> Bool {
        seekStabilizer.shouldAcceptTimeUpdate(reportedSeconds, now: now)
    }

    @discardableResult
    func seek(
        to seconds: Double,
        rate: Float? = nil,
        shouldResume: Bool? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) -> UInt64 {
        let clamped = max(0, seconds.isFinite ? seconds : 0)
        hasUserSeekedSinceLoad = true
        player.currentItem?.cancelPendingSeeks()
        let token = seekStabilizer.commitSeek(target: clamped)
        adaptiveBufferPolicy.noteSeek()
        if let item = player.currentItem {
            adaptiveBufferPolicy.apply(to: item)
        }

        if let rate {
            desiredRate = rate
        }
        let targetRate = rate ?? desiredRate
        let resumePlaying = shouldResume ?? shouldPlayWhenReady
        let loadGen = streamGeneration
        let cm = CMTime(seconds: clamped, preferredTimescale: 600)

        evaluateStallWatchdog()

        player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.streamGeneration == loadGen else { return }
                let isCurrentToken = (self.seekStabilizer.activeToken == token)
                self.seekStabilizer.markSeekCompletion(token: token, finished: finished)
                guard isCurrentToken else { return }
                if finished && resumePlaying && self.shouldPlayWhenReady {
                    self.player.rate = targetRate
                }
                self.refreshBufferingState(force: true)
                completion?(finished)
            }
        }
        return token
    }

    func load(
        url: URL,
        initialSeekSeconds: Double,
        isDirectRange: Bool,
        playbackRate: Float,
        autoPlay: Bool = true
    ) {
        if preparedForLoadGeneration != streamGeneration {
            streamGeneration &+= 1
            if streamGeneration == 0 {
                streamGeneration = 1
            }
        }
        preparedForLoadGeneration = nil
        hasUserSeekedSinceLoad = false
        wasPlayingBeforeInterruption = false
        let loadGen = streamGeneration

        configureAudioSession()
        desiredRate = playbackRate
        stopStallWatchdog()
        shouldPlayWhenReady = autoPlay
        stopStallWatchdog()
        cleanupItemObservers()
        player.currentItem?.cancelPendingSeeks()
        if !autoPlay {
            player.pause()
        }
        seekStabilizer.reset()
        adaptiveBufferPolicy.resetForNewStream()
        bufferedAheadSeconds = 0

        let clampedInitialSeek = max(0, initialSeekSeconds.isFinite ? initialSeekSeconds : 0)
        if isDirectRange && clampedInitialSeek > 1.5 {
            _ = seekStabilizer.commitSeek(target: clampedInitialSeek)
        }

        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        adaptiveBufferPolicy.apply(to: item)
        player.replaceCurrentItem(with: item)

        statusObservation = item.observe(\.status, options: [.new, .initial]) { [weak self] observed, _ in
            let currentStatus = observed.status
            let errText = observed.error?.localizedDescription
            Task { @MainActor in
                guard let self, self.streamGeneration == loadGen else { return }
                switch currentStatus {
                case .readyToPlay:
                    if isDirectRange && clampedInitialSeek > 1.5 && !self.hasUserSeekedSinceLoad {
                        self.player.currentItem?.cancelPendingSeeks()
                        let token = self.seekStabilizer.commitSeek(target: clampedInitialSeek)
                        let target = CMTime(seconds: clampedInitialSeek, preferredTimescale: 600)
                        self.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                            Task { @MainActor in
                                guard let self, self.streamGeneration == loadGen else { return }
                                let isCurrentToken = (self.seekStabilizer.activeToken == token)
                                self.seekStabilizer.markSeekCompletion(token: token, finished: finished)
                                guard isCurrentToken else { return }
                                if finished && self.shouldPlayWhenReady {
                                    self.player.playImmediately(atRate: self.desiredRate)
                                }
                                self.refreshBufferingState(force: true)
                            }
                        }
                    } else {
                        if self.shouldPlayWhenReady {
                            self.player.playImmediately(atRate: self.desiredRate)
                        }
                        self.refreshBufferingState(force: true)
                    }
                case .failed:
                    self.stopStallWatchdog()
                    self.lastReportedBuffering = false
                    self.onBufferingChanged?(false)
                    self.onError?(errText ?? "视频流加载失败")
                default:
                    self.refreshBufferingState()
                }
            }
        }

        timeControlObservation = player.observe(\.timeControlStatus, options: [.new, .initial]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.streamGeneration == loadGen else { return }
                self.refreshBufferingState()
            }
        }

        bufferEmptyObservation = item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.streamGeneration == loadGen else { return }
                self.refreshBufferingState()
            }
        }

        likelyToKeepUpObservation = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.streamGeneration == loadGen else { return }
                self.refreshBufferingState()
            }
        }

        let stallToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.streamGeneration == loadGen else { return }
                self.handlePlaybackStall()
            }
        }
        notificationBag.add(stallToken)

        let failedToEndToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let err = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            let message = err?.localizedDescription ?? "视频流播放中断"
            MainActor.assumeIsolated {
                guard let self, self.streamGeneration == loadGen else { return }
                self.stopStallWatchdog()
                self.lastReportedBuffering = false
                self.onBufferingChanged?(false)
                self.onError?(message)
            }
        }
        notificationBag.add(failedToEndToken)

        let didPlayToEndToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.streamGeneration == loadGen else { return }
                self.wasPlayingBeforeInterruption = false
                self.shouldPlayWhenReady = false
                self.stopStallWatchdog()
                self.player.pause()
                self.lastReportedBuffering = false
                self.onBufferingChanged?(false)
                self.onPlaybackEnded?()
            }
        }
        notificationBag.add(didPlayToEndToken)

        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        let observerToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self,
                      self.streamGeneration == loadGen,
                      let currentItem = self.player.currentItem else { return }
                let cur = time.seconds.isFinite ? max(0, time.seconds) : 0
                let durRaw = currentItem.duration.seconds
                let dur = (durRaw.isFinite && durRaw > 0) ? durRaw : 0
                var bufferedEnd: Double = 0
                if let lastRange = currentItem.loadedTimeRanges.last?.timeRangeValue {
                    let end = CMTimeGetSeconds(lastRange.start) + CMTimeGetSeconds(lastRange.duration)
                    if end.isFinite { bufferedEnd = end }
                }
                self.lastKnownPlayerItemSeconds = cur
                if dur > 0 && !self.isUsingRemux {
                    self.lastKnownDuration = dur
                }
                self.lastKnownBufferedTime = self.isUsingRemux ? (self.remuxBaseOffset + bufferedEnd) : bufferedEnd
                self.bufferedAheadSeconds = max(0, bufferedEnd - cur)

                let isActivelyPlaying = self.shouldPlayWhenReady && self.player.timeControlStatus == .playing
                let buffering = self.computeIsBuffering()
                self.adaptiveBufferPolicy.notePlaybackProgress(
                    isPlaying: isActivelyPlaying,
                    isBuffering: buffering
                )
                self.adaptiveBufferPolicy.apply(to: currentItem)
                if self.adaptiveBufferPolicy.phase == .steady {
                    self.recoveryPolicy.resetReconnectAttempts()
                }

                guard self.evaluateTimeUpdate(cur) else { return }
                self.onTimeUpdate?(cur, dur, bufferedEnd)
            }
        }
        timeObserverBox.set(player: player, observer: observerToken)
        evaluateStallWatchdog()
    }

    func handlePlaybackStall() {
        adaptiveBufferPolicy.noteStall()
        if let item = player.currentItem {
            adaptiveBufferPolicy.apply(to: item)
        }
        if shouldPlayWhenReady {
            lastReportedBuffering = true
            onBufferingChanged?(true)
        }
        evaluateStallWatchdog()
    }

    func evaluateStallWatchdog() {
        let buffering = lastReportedBuffering ?? computeIsBuffering()
        let shouldRun = recoveryPolicy.shouldRunStallWatchdog(
            shouldPlayWhenReady: shouldPlayWhenReady,
            isBuffering: buffering,
            isScrubbing: seekStabilizer.isScrubbing
        )
        guard shouldRun else {
            stopStallWatchdog()
            return
        }
        guard player.currentItem != nil, !isStallWatchdogActive else {
            return
        }

        let watchdogGen = streamGeneration
        let timeout = recoveryPolicy.stallWatchdogTimeout
        isStallWatchdogActive = true
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled,
                  let self,
                  self.streamGeneration == watchdogGen else { return }
            self.stallWatchdogLock.withLock { $0 = nil }
            self.isStallWatchdogActive = false
            let stillBuffering = self.lastReportedBuffering ?? self.computeIsBuffering()
            guard self.recoveryPolicy.shouldRunStallWatchdog(
                shouldPlayWhenReady: self.shouldPlayWhenReady,
                isBuffering: stillBuffering,
                isScrubbing: self.seekStabilizer.isScrubbing
            ) else {
                return
            }
            self.adaptiveBufferPolicy.noteStall()
            if let item = self.player.currentItem {
                self.adaptiveBufferPolicy.apply(to: item)
            }
            self.onStallTimeout?()
        }
        stallWatchdogLock.withLock { $0 = task }
    }

    func stopStallWatchdog() {
        let existing = stallWatchdogLock.withLock { current -> Task<Void, Never>? in
            let t = current
            current = nil
            return t
        }
        existing?.cancel()
        isStallWatchdogActive = false
    }

    func refreshBufferingState(force: Bool = false) {
        let buffering = computeIsBuffering()
        if force || lastReportedBuffering != buffering {
            lastReportedBuffering = buffering
            onBufferingChanged?(buffering)
        }
        evaluateStallWatchdog()
    }

    private func computeIsBuffering() -> Bool {
        guard let item = player.currentItem else { return false }
        if item.status == .failed { return false }
        if item.status == .unknown {
            return shouldPlayWhenReady
        }
        switch player.timeControlStatus {
        case .paused:
            return false
        case .waitingToPlayAtSpecifiedRate:
            return true
        case .playing:
            return item.isPlaybackBufferEmpty && !item.isPlaybackLikelyToKeepUp
        @unknown default:
            return false
        }
    }

    func togglePiP() {
        guard let pip = pipController else { return }
        if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        } else {
            pip.startPictureInPicture()
        }
    }

    func cleanupItemObservers() {
        statusObservation?.invalidate()
        statusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        bufferEmptyObservation?.invalidate()
        bufferEmptyObservation = nil
        likelyToKeepUpObservation?.invalidate()
        likelyToKeepUpObservation = nil
        notificationBag.removeAll()
        lastReportedBuffering = nil
        timeObserverBox.remove()
    }

    func stop() {
        if isPiPActive {
            pipController?.stopPictureInPicture()
            isPiPActive = false
        }
        isRestoringFromPiP = false
        wasPlayingBeforeInterruption = false
        shouldPlayWhenReady = false
        stopStallWatchdog()
        cleanupItemObservers()
        audioSessionNotificationBag.removeAll()
        hasAudioSessionObservers = false
        seekStabilizer.reset()
        adaptiveBufferPolicy.resetForNewStream()
        bufferedAheadSeconds = 0
        onTimeUpdate = nil
        onBufferingChanged = nil
        onError = nil
        onStallTimeout = nil
        onPlaybackEnded = nil
        onPlaybackPausedExternally = nil
        onPlaybackResumedExternally = nil
        onPiPStopped = nil
        onRestoreFromPiP = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        if audioSessionActivated {
            audioSessionActivated = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    // MARK: - AVPictureInPictureControllerDelegate

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        MainActor.assumeIsolated {
            self.isPiPActive = true
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        MainActor.assumeIsolated {
            self.isPiPActive = false
            self.rebindPiPControllerIfNeeded()
            self.onPiPStopped?()
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        MainActor.assumeIsolated {
            self.isPiPActive = false
            self.isRestoringFromPiP = false
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping @Sendable (Bool) -> Void
    ) {
        MainActor.assumeIsolated {
            self.isRestoringFromPiP = true
            self.onRestoreFromPiP?()
        }
        completionHandler(true)
    }
}

/// Sendable `@MainActor` progress holder so background download progress updates cleanly under Swift 6.
@MainActor
@Observable
private final class TgVideoDownloadState {
    var isDownloading = false
    var progress: Double = 0
    var bytesPerSecond: Double = 0

    var formattedSpeed: String? {
        RelayNetworkSpeedFormatter.formatOptional(bytesPerSecond: bytesPerSecond)
    }
}

// MARK: - Silky-Smooth Fullscreen Telegram Hardware Player

struct TgVideoPlayerView: View {
    let target: TgPlayingVideoTarget

    @Environment(TgStore.self) private var tg
    @Environment(\.dismiss) private var dismiss

    @State private var coordinator: TgVideoPlayerCoordinator? = nil
    @State private var orientationLeaseId: UUID? = nil
    @State private var downloadState = TgVideoDownloadState()
    @State private var speedTracker = RelayAVPlayerSpeedTracker()
    @State private var gestureState = RelayVideoGestureStateMachine(isControlsVisible: true)

    @State private var isPlaying = true
    @State private var hasReachedPlaybackEnd = false
    @State private var isBuffering = true
    @State private var isPreparingStream = false
    @State private var showControls = true
    @State private var fillScreen = false
    @State private var isViewVisible = false

    /// Dynamically tracks whether the active stream is using FFmpeg remux (including mid-playback fallback).
    @State private var usingRemux = false

    @State private var currentTime: Double = 0
    @State private var knownDuration: Double = 0
    @State private var bufferedTime: Double = 0
    /// For live zero-copy FFmpeg remux streams (`?start=offset`), tracks the base offset in seconds.
    @State private var remuxBaseOffset: Double = 0

    @State private var isScrubbing = false
    @State private var scrubTarget: Double = 0
    @State private var gestureSeekPreview: Double? = nil
    @State private var panSeekOriginTime: Double? = nil

    @State private var selectedRate: Float = 1.0
    @State private var errorMessage: String? = nil

    @State private var controlsHideTask: Task<Void, Never>? = nil
    @State private var streamLoadTask: Task<Void, Never>? = nil
    @State private var remuxSeekDebounceTask: Task<Void, Never>? = nil
    @State private var streamGeneration: UInt64 = 0
    @State private var downloadTask: Task<Void, Never>? = nil
    @State private var activeVideoAsset: AVAsset? = nil
    @State private var topBarHeight: CGFloat = 0
    @State private var bottomControlsHeight: CGFloat = 0
    @State private var stallGraceUsedForCurrentStream = false

    private var effectiveDuration: Double {
        max(knownDuration, target.media.duration ?? 0)
    }

    private var scrubMaxDuration: Double {
        effectiveDuration
    }

    private var displayedCurrentTime: Double {
        if isScrubbing { return scrubTarget }
        if let preview = gestureSeekPreview { return preview }
        return usingRemux ? (remuxBaseOffset + currentTime) : currentTime
    }

    private var scrubBufferedTime: Double? {
        let ahead = coordinator?.bufferedAheadSeconds ?? 0
        let candidate = bufferedTime > 0
            ? bufferedTime
            : (ahead > 0 ? displayedCurrentTime + ahead : 0)
        return candidate > 0 ? candidate : nil
    }

    private var cachedPosterImage: UIImage? {
        guard let thumbPath = target.media.thumbUrl, !thumbPath.isEmpty else {
            return nil
        }
        return TgImageCache.shared.cachedImage(relativePath: thumbPath, api: tg.api)
    }

    private var canSwitchToRemuxFallback: Bool {
        !usingRemux && (tg.status?.ffmpegAvailable != false)
    }

    private var bufferingStatusText: String {
        if let speedText = speedTracker.formattedSpeed {
            if usingRemux {
                return "重封装拉流中 · \(speedText)"
            }
            return displayedCurrentTime <= 0.1
                ? "正在加载 · \(speedText)"
                : "缓冲中 · \(speedText)"
        }
        if usingRemux {
            return "正在重封装…"
        }
        if isPreparingStream {
            return (coordinator?.recoveryPolicy.reconnectAttempts ?? 0) > 0 ? "正在重连…" : "正在连接…"
        }
        return displayedCurrentTime <= 0.1 ? "正在加载…" : "缓冲中…"
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()

                if let coordinator {
                    RelayPlayerLayerView(
                        player: coordinator.player,
                        videoGravity: fillScreen ? .resizeAspectFill : .resizeAspect,
                        onLayerReady: { layer in
                            coordinator.attachLayer(layer)
                        }
                    )
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                }

                RelayVideoGestureOverlay(
                    onSingleTap: {
                        handleSingleTap()
                    },
                    onDoubleTap: {
                        handleDoubleTap()
                    },
                    onLongPressChanged: { active in
                        handleLongPressChanged(active)
                    },
                    onHorizontalPanChanged: { translationX in
                        handleHorizontalPanChanged(translationX)
                    },
                    onHorizontalPanEnded: { translationX, committed in
                        handleHorizontalPanEnded(translationX, committed: committed)
                    },
                    onVerticalDismissEnded: {
                        closePlayer()
                    },
                    excludedTopHeight: (showControls || errorMessage != nil) ? (geo.safeAreaInsets.top + topBarHeight) : 0,
                    excludedBottomHeight: (showControls || errorMessage != nil) ? (geo.safeAreaInsets.bottom + bottomControlsHeight) : 0
                )
                .ignoresSafeArea()

                topStatusOverlay

                if showControls || errorMessage != nil {
                    controlsOverlay
                        .transition(.opacity)
                }

                // Center gesture seek / error / buffering indicator (rendered above controlsOverlay so errors are never occluded)
                if let preview = gestureSeekPreview {
                    Text("\(TgFormatters.formatDuration(preview)) / \(TgFormatters.formatDuration(effectiveDuration))")
                        .font(.system(size: 20, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                        .background(RoundedRectangle(cornerRadius: 14).fill(.black.opacity(0.72)))
                        .allowsHitTesting(false)
                } else if let err = errorMessage {
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 32))
                            .foregroundStyle(.yellow)
                        Text(err)
                            .font(.system(size: 14))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 12)

                        HStack(spacing: 10) {
                            Button("重试") {
                                errorMessage = nil
                                coordinator?.recoveryPolicy.resetAll()
                                startStream(
                                    forceRemux: usingRemux,
                                    startAt: displayedCurrentTime,
                                    refreshTicket: true,
                                    autoPlay: true
                                )
                            }
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(Capsule().fill(TgTheme.tint))

                            if canSwitchToRemuxFallback {
                                Button("切换重封装流") {
                                    errorMessage = nil
                                    coordinator?.recoveryPolicy.resetAll()
                                    startStream(
                                        forceRemux: true,
                                        startAt: displayedCurrentTime,
                                        refreshTicket: true,
                                        autoPlay: true
                                    )
                                }
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 9)
                                .background(Capsule().fill(.white.opacity(0.22)))
                            }
                        }
                    }
                    .padding(.horizontal, 22)
                    .padding(.vertical, 20)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(.black.opacity(0.78))
                    )
                    .padding(.horizontal, 28)
                } else if isBuffering || isPreparingStream {
                    VStack(spacing: 8) {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(1.25)
                        Text(bufferingStatusText)
                            .font(.system(size: 12.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.92))
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .background(RoundedRectangle(cornerRadius: 14).fill(.black.opacity(0.62)))
                    .allowsHitTesting(false)
                }
            }
        }
        .statusBarHidden(!(showControls || errorMessage != nil))
        .onAppear {
            isViewVisible = true
            if orientationLeaseId == nil {
                orientationLeaseId = RelayOrientationLock.unlockForPlayer()
            }

            if let existing = coordinator {
                speedTracker.attach(player: existing.player)
                bindCoordinatorCallbacks(existing)
                return
            }

            if let hosted = tg.takeHostedPiPCoordinator(for: target) {
                coordinator = hosted
                usingRemux = hosted.isUsingRemux
                remuxBaseOffset = hosted.remuxBaseOffset
                knownDuration = max(hosted.lastKnownDuration, target.media.duration ?? 0)
                selectedRate = hosted.desiredRate
                streamGeneration = hosted.streamGeneration
                activeVideoAsset = hosted.player.currentItem?.asset
                let rawSec = hosted.player.currentTime().seconds
                currentTime = (rawSec.isFinite && rawSec >= 0) ? rawSec : hosted.lastKnownPlayerItemSeconds
                bufferedTime = hosted.lastKnownBufferedTime
                isPlaying = hosted.shouldPlayWhenReady || hosted.player.timeControlStatus == .playing
                isBuffering = hosted.player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                isPreparingStream = false
                errorMessage = nil
                hasReachedPlaybackEnd = false
                gestureState.setControlsVisible(showControls)
                speedTracker.attach(player: hosted.player)
                bindCoordinatorCallbacks(hosted)
                if hosted.isPiPActive && !hosted.isRestoringFromPiP {
                    hosted.pipController?.stopPictureInPicture()
                }
                hosted.clearRestoringFromPiPFlag()
                syncSpeedTrackerState()
                scheduleAutoHideControls()
                return
            }

            // Stop any mismatched PiP player before starting a different video to prevent dual audio tracks.
            tg.stopHostedPiPPlayer()

            let fresh = TgVideoPlayerCoordinator()
            coordinator = fresh
            knownDuration = target.media.duration ?? 0
            usingRemux = target.media.needsRemux
            fresh.isUsingRemux = usingRemux
            fresh.lastKnownDuration = knownDuration
            gestureState.setControlsVisible(showControls)
            speedTracker.attach(player: fresh.player)
            bindCoordinatorCallbacks(fresh)

            let saved = tg.savedPosition(chatId: target.chatId, messageId: target.messageId)
            fresh.recoveryPolicy.resetAll()
            startStream(forceRemux: target.media.needsRemux, startAt: saved, refreshTicket: false, autoPlay: true)
            scheduleAutoHideControls()
        }
        .onDisappear {
            isViewVisible = false
            controlsHideTask?.cancel()
            remuxSeekDebounceTask?.cancel()
            streamLoadTask?.cancel()
            downloadTask?.cancel()
            cancelLongPressBoostIfNeeded()
            speedTracker.stop()
            tg.savePlaybackPosition(
                chatId: target.chatId,
                messageId: target.messageId,
                seconds: displayedCurrentTime,
                duration: effectiveDuration
            )
            if let activeCoordinator = coordinator {
                activeCoordinator.isUsingRemux = usingRemux
                activeCoordinator.remuxBaseOffset = remuxBaseOffset
                activeCoordinator.lastKnownDuration = effectiveDuration
                activeCoordinator.lastKnownPlayerItemSeconds = currentTime
                activeCoordinator.lastKnownBufferedTime = bufferedTime
                if activeCoordinator.isPiPActive {
                    hostCoordinatorInStoreForPiP(activeCoordinator)
                } else {
                    activeVideoAsset = nil
                    activeCoordinator.stop()
                    coordinator = nil
                }
            }
            if let leaseId = orientationLeaseId {
                RelayOrientationLock.restorePortrait(leaseId: leaseId)
                orientationLeaseId = nil
            }
        }
    }

    private func bindCoordinatorCallbacks(_ activeCoordinator: TgVideoPlayerCoordinator) {
        activeCoordinator.onTimeUpdate = { [weak activeCoordinator] cur, dur, buf in
            guard let activeCoordinator,
                  activeCoordinator.streamGeneration == streamGeneration,
                  !isPreparingStream else { return }
            currentTime = cur
            if dur > 0 && !usingRemux {
                knownDuration = dur
            }
            bufferedTime = usingRemux ? (remuxBaseOffset + buf) : buf
        }
        activeCoordinator.onBufferingChanged = { waiting in
            isBuffering = waiting
            syncSpeedTrackerState()
        }
        activeCoordinator.onError = { msg in
            attemptStreamRecovery(reason: msg)
        }
        activeCoordinator.onStallTimeout = { [weak activeCoordinator] in
            guard isViewVisible, !isScrubbing, !isPreparingStream else { return }
            if speedTracker.isTracking,
               speedTracker.bytesPerSecond > 64 * 1024,
               !stallGraceUsedForCurrentStream {
                stallGraceUsedForCurrentStream = true
                activeCoordinator?.evaluateStallWatchdog()
                return
            }
            attemptStreamRecovery(reason: "视频流缓冲超时")
        }
        activeCoordinator.onPlaybackEnded = {
            hasReachedPlaybackEnd = true
            isPlaying = false
            isBuffering = false
            cancelLongPressBoostIfNeeded()
            controlsHideTask?.cancel()
            gestureState.setControlsVisible(true)
            withAnimation(.easeInOut(duration: 0.2)) {
                showControls = true
            }
            syncSpeedTrackerState()
            tg.savePlaybackPosition(
                chatId: target.chatId,
                messageId: target.messageId,
                seconds: effectiveDuration > 0 ? effectiveDuration : displayedCurrentTime,
                duration: effectiveDuration
            )
        }
        activeCoordinator.onPlaybackPausedExternally = {
            isPlaying = false
            cancelLongPressBoostIfNeeded()
            controlsHideTask?.cancel()
        }
        activeCoordinator.onPlaybackResumedExternally = {
            isPlaying = true
            if showControls {
                scheduleAutoHideControls()
            }
        }
        activeCoordinator.onRestoreFromPiP = {
            if tg.activeVideo?.id != target.id {
                tg.activeVideo = target
            }
        }
        activeCoordinator.onPiPStopped = { [weak activeCoordinator] in
            activeCoordinator?.clearRestoringFromPiPFlag()
            if !isViewVisible {
                tg.savePlaybackPosition(
                    chatId: target.chatId,
                    messageId: target.messageId,
                    seconds: displayedCurrentTime,
                    duration: effectiveDuration
                )
                activeCoordinator?.stop()
            }
        }
    }

    private func hostCoordinatorInStoreForPiP(_ activeCoordinator: TgVideoPlayerCoordinator) {
        let store = tg
        let hostedTarget = target
        activeCoordinator.onTimeUpdate = nil
        activeCoordinator.onBufferingChanged = nil
        activeCoordinator.onError = nil
        activeCoordinator.onStallTimeout = nil
        activeCoordinator.onPlaybackEnded = nil
        activeCoordinator.onPlaybackPausedExternally = nil
        activeCoordinator.onPlaybackResumedExternally = nil
        activeCoordinator.onRestoreFromPiP = { [weak store] in
            guard let store else { return }
            if store.activeVideo?.id != hostedTarget.id {
                store.activeVideo = hostedTarget
            }
        }
        activeCoordinator.onPiPStopped = { [weak store, weak activeCoordinator] in
            guard let store, let activeCoordinator else { return }
            guard store.activePiPCoordinator === activeCoordinator else { return }
            if activeCoordinator.isRestoringFromPiP || store.activeVideo?.id == hostedTarget.id {
                return
            }
            store.savePlaybackPosition(
                chatId: hostedTarget.chatId,
                messageId: hostedTarget.messageId,
                seconds: activeCoordinator.effectiveCurrentSeconds,
                duration: activeCoordinator.effectiveDurationSeconds
            )
            store.stopHostedPiPPlayer()
        }
        store.hostPiPPlayer(activeCoordinator, target: hostedTarget)
    }

    @ViewBuilder
    private var topStatusOverlay: some View {
        VStack {
            if gestureState.isLongPressSpeeding {
                RelayLongPressSpeedBadge(
                    rate: gestureState.activeBoostRate ?? RelayVideoGestureStateMachine.boostRate(for: selectedRate)
                )
                .padding(.top, showControls ? 64 : 18)
                .transition(.opacity)
            } else if downloadState.isDownloading && !showControls {
                let pct = Int(downloadState.progress * 100)
                if let dlSpeed = downloadState.formattedSpeed {
                    RelayBufferingSpeedPill(speedText: dlSpeed, prefix: "存相册 \(pct)%")
                        .padding(.top, 18)
                        .transition(.opacity)
                } else {
                    RelayBufferingSpeedPill(speedText: "存相册 \(pct)%")
                        .padding(.top, 18)
                        .transition(.opacity)
                }
            } else if (isBuffering || isPreparingStream),
                      errorMessage == nil,
                      let speedText = speedTracker.formattedSpeed {
                RelayBufferingSpeedPill(speedText: speedText)
                    .padding(.top, showControls ? 64 : 18)
                    .transition(.opacity)
            }
            Spacer()
        }
        .allowsHitTesting(false)
    }

    // MARK: - Controls Overlay

    private var controlsOverlay: some View {
        VStack {
            // Top bar
            HStack(spacing: 12) {
                Button {
                    closePlayer()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(Circle().fill(.black.opacity(0.52)))
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(target.title.isEmpty ? (target.media.fileName ?? "Telegram 视频") : target.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text("\(target.senderName) · \(target.media.videoBadgeText)")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                }

                Spacer()

                if AVPictureInPictureController.isPictureInPictureSupported() {
                    Button {
                        coordinator?.togglePiP()
                    } label: {
                        Image(systemName: "pip.enter")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(.black.opacity(0.52)))
                    }
                    .disabled(coordinator == nil || errorMessage != nil)
                }

                Button {
                    fillScreen.toggle()
                    Haptics.selection()
                } label: {
                    Image(systemName: fillScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(.black.opacity(0.52)))
                }

                Button {
                    Haptics.tap()
                    RelayOrientationLock.toggleLandscape()
                } label: {
                    Image(systemName: "rotate.right")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(.black.opacity(0.52)))
                }
                .accessibilityLabel("横竖屏切换")
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .background {
                Color.black.opacity(0.001)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        scheduleAutoHideControls()
                    }
            }
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { topBarHeight = proxy.size.height }
                        .onChange(of: proxy.size.height) { _, newVal in topBarHeight = newVal }
                }
            )

            Spacer()

            // Center transport buttons (hidden when error overlay is displayed so controls never occlude error actions)
            if errorMessage == nil {
                HStack(spacing: 46) {
                    Button {
                        Haptics.selection()
                        seek(to: max(0, displayedCurrentTime - 10))
                    } label: {
                        Image(systemName: "gobackward.10")
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(12)
                    }

                    Button {
                        togglePlayPause()
                    } label: {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 36, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 68, height: 68)
                            .background(Circle().fill(.black.opacity(0.48)))
                    }

                    Button {
                        Haptics.selection()
                        let cap = effectiveDuration > 0 ? effectiveDuration : (displayedCurrentTime + 3600)
                        seek(to: min(cap, displayedCurrentTime + 10))
                    } label: {
                        Image(systemName: "goforward.10")
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(12)
                    }
                }
            }

            Spacer()

            // Bottom scrub bar & tools
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    Text(TgFormatters.formatDuration(displayedCurrentTime))
                        .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white)

                    RelayMediaScrubBar(
                        currentTime: displayedCurrentTime,
                        duration: scrubMaxDuration,
                        bufferedTime: scrubBufferedTime,
                        tintColor: TgTheme.tint,
                        videoAsset: activeVideoAsset ?? coordinator?.player.currentItem?.asset,
                        enableFramePreview: !usingRemux,
                        fallbackPoster: cachedPosterImage,
                        onScrubStateChanged: { active in
                            if active {
                                scrubTarget = displayedCurrentTime
                                isScrubbing = true
                                controlsHideTask?.cancel()
                                coordinator?.beginScrub()
                            } else {
                                isScrubbing = false
                                coordinator?.endScrubWithoutSeek()
                                scheduleAutoHideControls()
                            }
                        },
                        onScrubPositionChanged: { seconds in
                            scrubTarget = seconds
                        },
                        onSeekCommitted: { committedSeconds in
                            seek(to: committedSeconds)
                        }
                    )

                    Text(TgFormatters.formatDuration(effectiveDuration))
                        .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.82))
                }

                HStack {
                    let aheadSeconds = max(bufferedTime - displayedCurrentTime, coordinator?.bufferedAheadSeconds ?? 0)
                    if aheadSeconds > 1 {
                        Text("已超前缓冲 +\(Int(aheadSeconds))s")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.68))
                    } else {
                        Text("长按画面可 2x 倍速 · 左右滑快进")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.white.opacity(0.55))
                    }

                    Spacer()

                    Menu {
                        ForEach([Float(0.75), 1.0, 1.25, 1.5, 2.0, 3.0], id: \.self) { rate in
                            Button {
                                selectedRate = rate
                                coordinator?.desiredRate = rate
                                gestureState.updateSelectedRate(rate)
                                if isPlaying && !gestureState.isLongPressSpeeding {
                                    coordinator?.player.rate = rate
                                }
                                scheduleAutoHideControls()
                            } label: {
                                HStack {
                                    Text(String(format: "%.2gx", rate))
                                    if selectedRate == rate { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    } label: {
                        Text(String(format: "%.2gx", selectedRate))
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(.white.opacity(0.18)))
                    }

                    Button {
                        if downloadState.isDownloading {
                            downloadTask?.cancel()
                        } else {
                            downloadTask = Task { await saveVideoToPhotoLibrary() }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if downloadState.isDownloading {
                                ProgressView().tint(.white).controlSize(.mini)
                                if let dlSpeed = downloadState.formattedSpeed {
                                    Text("\(Int(downloadState.progress * 100))% · \(dlSpeed)")
                                        .monospacedDigit()
                                } else {
                                    Text("\(Int(downloadState.progress * 100))%")
                                        .monospacedDigit()
                                }
                            } else {
                                Image(systemName: "arrow.down.to.line")
                                Text("存相册")
                            }
                        }
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(.white.opacity(0.18)))
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 18)
            .background {
                ZStack {
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.75)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    Color.black.opacity(0.001)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            scheduleAutoHideControls()
                        }
                }
            }
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { bottomControlsHeight = proxy.size.height }
                        .onChange(of: proxy.size.height) { _, newVal in bottomControlsHeight = newVal }
                }
            )
        }
    }

    // MARK: - Gesture Handlers

    private func handleSingleTap() {
        guard !isScrubbing, errorMessage == nil else { return }
        let action = gestureState.handleSingleTap()
        if case .toggleControls(let visible) = action {
            withAnimation(.easeInOut(duration: 0.2)) {
                showControls = visible
            }
            if visible {
                scheduleAutoHideControls()
            } else {
                controlsHideTask?.cancel()
            }
        }
    }

    private func handleDoubleTap() {
        guard errorMessage == nil else { return }
        let action = gestureState.handleDoubleTap()
        if case .togglePlayPause = action {
            togglePlayPause()
        }
    }

    private func handleLongPressChanged(_ active: Bool) {
        guard let coordinator, errorMessage == nil else {
            cancelLongPressBoostIfNeeded()
            return
        }
        if active {
            let action = gestureState.activateLongPressBoost(isPlaying: isPlaying, selectedRate: selectedRate)
            if case .startLongPressBoost(let boostRate) = action {
                Haptics.tap(.light)
                coordinator.player.rate = boostRate
            }
        } else {
            cancelLongPressBoostIfNeeded()
        }
    }

    private func cancelLongPressBoostIfNeeded() {
        let action = gestureState.cancelPress()
        if case .endLongPressBoost(let restoreRate, _) = action {
            if isPlaying {
                coordinator?.player.rate = restoreRate
            } else {
                coordinator?.player.pause()
            }
        }
    }

    private func handleHorizontalPanChanged(_ translationX: CGFloat) {
        guard !gestureState.isLongPressSpeeding, !isScrubbing, errorMessage == nil else { return }
        if panSeekOriginTime == nil {
            panSeekOriginTime = usingRemux ? (remuxBaseOffset + currentTime) : currentTime
            controlsHideTask?.cancel()
            coordinator?.beginScrub()
        }
        let dur = max(effectiveDuration, 60)
        let delta = Double(translationX / 320.0) * min(180.0, dur * 0.25)
        let base = panSeekOriginTime ?? displayedCurrentTime
        gestureSeekPreview = min(max(0, base + delta), dur)
    }

    private func handleHorizontalPanEnded(_ translationX: CGFloat, committed: Bool) {
        let didBeginPanScrub = (panSeekOriginTime != nil)
        let dest = gestureSeekPreview
        gestureSeekPreview = nil
        panSeekOriginTime = nil
        if committed, let dest {
            seek(to: dest)
        } else if didBeginPanScrub {
            coordinator?.endScrubWithoutSeek()
        }
        if showControls {
            scheduleAutoHideControls()
        }
    }

    private func syncSpeedTrackerState() {
        let shouldTrack = isBuffering && !isPreparingStream && errorMessage == nil
        speedTracker.setActive(shouldTrack)
    }

    private func enterTerminalErrorState(_ message: String) {
        isPreparingStream = false
        isBuffering = false
        isPlaying = false
        coordinator?.shouldPlayWhenReady = false
        coordinator?.player.pause()
        errorMessage = message
        controlsHideTask?.cancel()
        gestureState.setControlsVisible(true)
        showControls = true
        syncSpeedTrackerState()
    }

    // MARK: - Playback & Seek Actions

    private func startStream(
        forceRemux: Bool,
        startAt: Double,
        refreshTicket: Bool = false,
        autoPlay: Bool = true
    ) {
        guard let coordinator else { return }
        remuxSeekDebounceTask?.cancel()
        remuxSeekDebounceTask = nil
        streamLoadTask?.cancel()

        let gen = coordinator.prepareForStreamSwitch()
        streamGeneration = gen
        activeVideoAsset = nil
        stallGraceUsedForCurrentStream = false
        hasReachedPlaybackEnd = false

        cancelLongPressBoostIfNeeded()
        usingRemux = forceRemux
        coordinator.isUsingRemux = forceRemux
        isPreparingStream = true
        isBuffering = autoPlay
        errorMessage = nil

        let clampedStart = max(0, startAt.isFinite ? startAt : 0)
        remuxBaseOffset = forceRemux ? clampedStart : 0
        coordinator.remuxBaseOffset = remuxBaseOffset
        currentTime = forceRemux ? 0 : (clampedStart > 1.5 ? clampedStart : 0)
        bufferedTime = forceRemux ? clampedStart : 0
        speedTracker.reset()
        syncSpeedTrackerState()

        // Concurrent prewarm (30s per-video cooldown & concurrency window protected in TgStore)
        tg.prewarmVideo(chatId: target.chatId, messageId: target.messageId)

        let rate = selectedRate
        streamLoadTask = Task {
            do {
                let url = try await tg.resolvedStreamURL(
                    chatId: target.chatId,
                    messageId: target.messageId,
                    forceRemux: forceRemux,
                    startSeconds: forceRemux ? clampedStart : 0,
                    forceRefreshTicket: refreshTicket
                )
                guard !Task.isCancelled, gen == coordinator.streamGeneration else { return }
                isPreparingStream = false
                coordinator.load(
                    url: url,
                    initialSeekSeconds: forceRemux ? 0 : clampedStart,
                    isDirectRange: !forceRemux,
                    playbackRate: rate,
                    autoPlay: autoPlay
                )
                activeVideoAsset = coordinator.player.currentItem?.asset
                isPlaying = autoPlay
                if !autoPlay {
                    isBuffering = false
                }
                syncSpeedTrackerState()
            } catch is CancellationError {
                return
            } catch {
                guard gen == coordinator.streamGeneration else { return }
                if Self.isNonTransientError(error) {
                    enterTerminalErrorState(error.localizedDescription)
                } else {
                    attemptStreamRecovery(reason: error.localizedDescription)
                }
            }
        }
    }

    private static func isNonTransientError(_ error: Error) -> Bool {
        guard let apiError = error as? RelayAPIError else { return false }
        switch apiError {
        case .invalidURL, .unauthorized:
            return true
        case .server(let status, _):
            return [400, 401, 403, 404].contains(status)
        case .decoding, .transport:
            return false
        }
    }

    private func attemptStreamRecovery(reason: String) {
        guard isViewVisible, let coordinator else { return }
        let resumeAt = displayedCurrentTime
        if let delay = coordinator.recoveryPolicy.nextReconnectDelay() {
            remuxSeekDebounceTask?.cancel()
            remuxSeekDebounceTask = nil
            streamLoadTask?.cancel()

            let gen = coordinator.prepareForStreamSwitch()
            streamGeneration = gen
            activeVideoAsset = nil
            stallGraceUsedForCurrentStream = false
            hasReachedPlaybackEnd = false

            isPreparingStream = true
            isBuffering = true
            errorMessage = nil

            let clampedResume = max(0, resumeAt.isFinite ? resumeAt : 0)
            let forceRemux = usingRemux
            remuxBaseOffset = forceRemux ? clampedResume : 0
            coordinator.remuxBaseOffset = remuxBaseOffset
            currentTime = forceRemux ? 0 : (clampedResume > 1.5 ? clampedResume : 0)
            bufferedTime = forceRemux ? clampedResume : 0
            speedTracker.reset()
            syncSpeedTrackerState()

            let rate = selectedRate
            streamLoadTask = Task {
                do {
                    try await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled, gen == coordinator.streamGeneration else { return }
                    let url = try await tg.resolvedStreamURL(
                        chatId: target.chatId,
                        messageId: target.messageId,
                        forceRemux: forceRemux,
                        startSeconds: forceRemux ? clampedResume : 0,
                        forceRefreshTicket: true
                    )
                    guard !Task.isCancelled, gen == coordinator.streamGeneration else { return }
                    isPreparingStream = false
                    coordinator.load(
                        url: url,
                        initialSeekSeconds: forceRemux ? 0 : clampedResume,
                        isDirectRange: !forceRemux,
                        playbackRate: rate,
                        autoPlay: true
                    )
                    activeVideoAsset = coordinator.player.currentItem?.asset
                    isPlaying = true
                    syncSpeedTrackerState()
                } catch is CancellationError {
                    return
                } catch {
                    guard gen == coordinator.streamGeneration else { return }
                    if Self.isNonTransientError(error) {
                        enterTerminalErrorState(error.localizedDescription)
                    } else {
                        attemptStreamRecovery(reason: error.localizedDescription)
                    }
                }
            }
        } else if canSwitchToRemuxFallback {
            coordinator.recoveryPolicy.resetReconnectAttempts()
            startStream(forceRemux: true, startAt: resumeAt, refreshTicket: true, autoPlay: true)
        } else {
            enterTerminalErrorState(reason)
        }
    }

    private func togglePlayPause() {
        guard let coordinator, errorMessage == nil else { return }
        Haptics.tap()
        if isPlaying {
            coordinator.shouldPlayWhenReady = false
            cancelLongPressBoostIfNeeded()
            coordinator.player.pause()
            isPlaying = false
            coordinator.refreshBufferingState(force: true)
            controlsHideTask?.cancel()
        } else {
            let atEnd = hasReachedPlaybackEnd
                || (effectiveDuration > 1 && displayedCurrentTime >= effectiveDuration - 0.5)
            hasReachedPlaybackEnd = false
            coordinator.configureAudioSession()
            coordinator.shouldPlayWhenReady = true
            coordinator.desiredRate = selectedRate
            isPlaying = true
            if atEnd {
                if usingRemux {
                    startStream(forceRemux: true, startAt: 0, refreshTicket: false, autoPlay: true)
                } else {
                    currentTime = 0
                    _ = coordinator.seek(to: 0, rate: selectedRate, shouldResume: true)
                }
            } else {
                coordinator.player.playImmediately(atRate: selectedRate)
                coordinator.refreshBufferingState(force: true)
            }
            if showControls {
                scheduleAutoHideControls()
            }
        }
    }

    private func seek(to seconds: Double) {
        guard let coordinator else { return }
        let clamped = max(0, seconds.isFinite ? seconds : 0)
        hasReachedPlaybackEnd = false
        speedTracker.reset()
        if usingRemux {
            // Debounce Remux seeks (150ms) and immediately fence off old stream callbacks to prevent FFmpeg storms
            remuxSeekDebounceTask?.cancel()
            streamLoadTask?.cancel()
            let gen = coordinator.prepareForStreamSwitch()
            streamGeneration = gen
            activeVideoAsset = nil
            stallGraceUsedForCurrentStream = false
            remuxBaseOffset = clamped
            coordinator.remuxBaseOffset = clamped
            currentTime = 0
            bufferedTime = clamped
            isPreparingStream = true
            isBuffering = isPlaying
            errorMessage = nil
            syncSpeedTrackerState()

            remuxSeekDebounceTask = Task {
                do {
                    try await Task.sleep(for: .milliseconds(150))
                } catch {
                    return
                }
                guard !Task.isCancelled, gen == coordinator.streamGeneration else { return }
                startStream(forceRemux: true, startAt: clamped, refreshTicket: false, autoPlay: isPlaying)
            }
        } else {
            currentTime = clamped
            if isPlaying {
                isBuffering = true
                syncSpeedTrackerState()
            }
            let rate = gestureState.activeBoostRate ?? selectedRate
            let shouldResume = isPlaying
            coordinator.desiredRate = selectedRate
            _ = coordinator.seek(to: clamped, rate: rate, shouldResume: shouldResume)
        }
        if showControls {
            scheduleAutoHideControls()
        }
    }

    private func scheduleAutoHideControls() {
        controlsHideTask?.cancel()
        guard showControls, isPlaying, !isScrubbing, errorMessage == nil else { return }
        controlsHideTask = Task {
            try? await Task.sleep(for: .seconds(3.8))
            guard !Task.isCancelled, isPlaying, !isScrubbing, errorMessage == nil else { return }
            gestureState.setControlsVisible(false)
            withAnimation(.easeOut(duration: 0.25)) {
                showControls = false
            }
        }
    }

    private func closePlayer() {
        Haptics.tap()
        dismiss()
    }

    private func saveVideoToPhotoLibrary() async {
        guard let request = tg.authorizedMediaDownloadRequest(
            chatId: target.chatId,
            messageId: target.messageId,
            forceRemux: usingRemux,
            startSeconds: 0
        ) else {
            tg.onBanner("未配置服务端地址", true)
            return
        }

        let authStatus = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard authStatus == .authorized || authStatus == .limited else {
            tg.onBanner("请在系统设置中允许 Relay 保存视频到相册", true)
            return
        }

        let box = downloadState
        box.isDownloading = true
        box.progress = 0.02
        box.bytesPerSecond = 0
        defer {
            box.isDownloading = false
            box.progress = 0
            box.bytesPerSecond = 0
            downloadTask = nil
        }

        do {
            let session = tg.api?.session ?? .shared
            let localFileURL = try await TgMediaFileCache.shared.downloadTemporaryMedia(
                request: request,
                session: session,
                expectedBytes: target.media.fileSize ?? 0,
                fileExtension: "mp4",
                onProgressUpdate: { update in
                    Task { @MainActor in
                        box.progress = update.fraction
                        box.bytesPerSecond = update.bytesPerSecond
                    }
                }
            )
            defer {
                try? FileManager.default.removeItem(at: localFileURL)
                Task { await TgMediaFileCache.shared.releaseLease(for: localFileURL) }
            }

            try Task.checkCancellation()
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: localFileURL)
            }
            Haptics.success()
            tg.onBanner("原画视频已保存到系统相册", false)
        } catch is CancellationError {
            return
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            return
        } catch {
            tg.onBanner("保存失败：\(error.localizedDescription)", true)
        }
    }
}
