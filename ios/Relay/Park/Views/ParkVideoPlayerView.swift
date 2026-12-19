import AVFoundation
import AVKit
import os
import SwiftUI
import UIKit

private struct ParkVideoNotificationTokenBox: @unchecked Sendable {
    let token: NSObjectProtocol
}

@MainActor
final class ParkAVPlayerCoordinator: NSObject, AVPictureInPictureControllerDelegate {
    private static var activePiPCoordinator: ParkAVPlayerCoordinator?

    let player = AVPlayer()
    var pipController: AVPictureInPictureController?
    var isPiPActive = false
    private var isDetachedForPiP = false
    var preferredRate: Float = 1.0
    var shouldPlayWhenReady = true

    private(set) var seekStabilizer = RelaySeekStabilizer()
    private(set) var bufferPolicy = RelayAdaptiveBufferPolicy()
    private(set) var recoveryPolicy = RelayStreamRecoveryPolicy(
        maxReconnectAttempts: 1,
        reconnectDelays: [0.6],
        stallWatchdogTimeout: 10.0
    )
    private(set) var currentPlaybackSeconds: Double = 0
    private(set) var lastKnownDuration: Double = 0
    private(set) var bufferedSeconds: Double = 0

    var isStallWatchdogActive: Bool {
        stallWatchdogLock.withLock { $0 != nil }
    }

    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var bufferEmptyObservation: NSKeyValueObservation?
    private var likelyToKeepUpObservation: NSKeyValueObservation?
    private var stalledObserver: NSObjectProtocol?
    private var failedToEndObserver: NSObjectProtocol?
    private let notificationTokensLock = OSAllocatedUnfairLock<[ParkVideoNotificationTokenBox]>(initialState: [])
    private let stallWatchdogLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    private var lastReportedBuffering: Bool?
    private var streamGeneration: UInt64 = 0
    private var didReportFailureForGeneration = false

    var onTimeUpdate: ((Double, Double) -> Void)?
    var onDurationChanged: ((Double) -> Void)?
    var onBufferedTimeUpdate: ((Double) -> Void)?
    var onBufferingChanged: ((Bool) -> Void)?
    var onStreamFailed: ((String) -> Void)?
    var onStreamStallTimeout: ((String) -> Void)?

    override init() {
        super.init()
        player.automaticallyWaitsToMinimizeStalling = true
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    deinit {
        let task = stallWatchdogLock.withLock { current -> Task<Void, Never>? in
            let existing = current
            current = nil
            return existing
        }
        task?.cancel()

        let tokens = notificationTokensLock.withLock { current -> [ParkVideoNotificationTokenBox] in
            let existing = current
            current.removeAll()
            return existing
        }
        for box in tokens {
            NotificationCenter.default.removeObserver(box.token)
        }
    }

    func attach(layer: AVPlayerLayer) {
        layer.player = player
        layer.videoGravity = .resizeAspect
        if pipController == nil && AVPictureInPictureController.isPictureInPictureSupported() {
            pipController = AVPictureInPictureController(playerLayer: layer)
            pipController?.delegate = self
            pipController?.canStartPictureInPictureAutomaticallyFromInline = true
        }
    }

    func loadStream(url: URL, headers: [String: String], resumeSeconds: Double) {
        if let existingPiP = Self.activePiPCoordinator, existingPiP !== self {
            existingPiP.stop()
        }
        isDetachedForPiP = false
        shouldPlayWhenReady = true
        streamGeneration &+= 1
        let generation = streamGeneration
        didReportFailureForGeneration = false

        cleanupObservers()
        seekStabilizer.reset()
        bufferPolicy.resetForNewStream()
        bufferedSeconds = 0

        let options: [String: Any] = headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": headers]
        let asset = AVURLAsset(url: url, options: options)
        let item = AVPlayerItem(asset: asset)
        bufferPolicy.apply(to: item)
        player.replaceCurrentItem(with: item)

        statusObservation = item.observe(\.status, options: [.new, .initial]) { [weak self] observed, _ in
            let st = observed.status
            let errDesc = observed.error?.localizedDescription
            let durRaw = observed.duration.seconds
            Task { @MainActor in
                guard let self, self.streamGeneration == generation else { return }
                switch st {
                case .readyToPlay:
                    let dur = (durRaw.isFinite && durRaw > 0) ? durRaw : 0
                    if dur > 0 {
                        self.lastKnownDuration = dur
                        self.onDurationChanged?(dur)
                    }
                    if resumeSeconds > 3 {
                        let clampedResume = max(0, resumeSeconds)
                        let token = self.seekStabilizer.commitSeek(target: clampedResume)
                        self.currentPlaybackSeconds = clampedResume
                        self.player.currentItem?.cancelPendingSeeks()
                        let target = CMTime(seconds: clampedResume, preferredTimescale: 600)
                        self.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                            Task { @MainActor in
                                guard let self, self.streamGeneration == generation else { return }
                                self.seekStabilizer.markSeekCompletion(token: token, finished: finished)
                                guard token == self.seekStabilizer.activeToken else { return }
                                if self.shouldPlayWhenReady {
                                    self.player.playImmediately(atRate: self.preferredRate)
                                }
                                self.refreshBufferingState(force: true)
                            }
                        }
                    } else {
                        if self.shouldPlayWhenReady {
                            self.player.playImmediately(atRate: self.preferredRate)
                        }
                        self.refreshBufferingState(force: true)
                    }
                case .failed:
                    self.notifyStreamFailure(
                        message: errDesc ?? "视频流加载失败",
                        generation: generation
                    )
                default:
                    self.refreshBufferingState()
                }
            }
        }

        timeControlObservation = player.observe(\.timeControlStatus, options: [.new, .initial]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.streamGeneration == generation else { return }
                self.refreshBufferingState()
            }
        }

        bufferEmptyObservation = item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.streamGeneration == generation else { return }
                self.refreshBufferingState()
            }
        }

        likelyToKeepUpObservation = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.streamGeneration == generation else { return }
                self.refreshBufferingState()
            }
        }

        let stalledToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.streamGeneration == generation else { return }
                self.handlePlaybackStalled()
            }
        }
        stalledObserver = stalledToken

        let failedToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let errDesc = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            Task { @MainActor in
                guard let self, self.streamGeneration == generation else { return }
                self.notifyStreamFailure(
                    message: errDesc ?? "视频播放中断",
                    generation: generation
                )
            }
        }
        failedToEndObserver = failedToken

        let tokenBoxes = [
            ParkVideoNotificationTokenBox(token: stalledToken),
            ParkVideoNotificationTokenBox(token: failedToken),
        ]
        notificationTokensLock.withLock { tokens in
            tokens = tokenBoxes
        }

        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self, self.streamGeneration == generation else { return }
                let cur = time.seconds.isFinite ? max(0, time.seconds) : 0
                let currentItem = self.player.currentItem
                let durRaw = currentItem?.duration.seconds ?? 0
                let dur = (durRaw.isFinite && durRaw > 0) ? durRaw : 0
                var bufferedEnd: Double = 0
                if let lastRange = currentItem?.loadedTimeRanges.last?.timeRangeValue {
                    let end = CMTimeGetSeconds(lastRange.start) + CMTimeGetSeconds(lastRange.duration)
                    if end.isFinite && end > 0 {
                        bufferedEnd = end
                    }
                }
                self.bufferedSeconds = bufferedEnd
                self.onBufferedTimeUpdate?(bufferedEnd)
                _ = self.processTimeUpdate(seconds: cur, duration: dur)
            }
        }

        evaluateStallWatchdog()
    }

    func beginScrub() {
        seekStabilizer.beginScrub()
        evaluateStallWatchdog()
    }

    func endScrubWithoutSeek() {
        seekStabilizer.endScrubWithoutSeek()
        evaluateStallWatchdog()
    }

    func seek(to seconds: Double, resumeRate: Float? = nil, shouldResume: Bool) {
        let clamped = (seconds.isFinite && seconds > 0) ? seconds : 0
        currentPlaybackSeconds = clamped
        let token = seekStabilizer.commitSeek(target: clamped)
        bufferPolicy.noteSeek()

        if let item = player.currentItem {
            item.cancelPendingSeeks()
            bufferPolicy.apply(to: item)
        }

        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        let targetRate = resumeRate ?? preferredRate
        let generation = streamGeneration

        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.streamGeneration == generation else { return }
                self.seekStabilizer.markSeekCompletion(token: token, finished: finished)
                guard token == self.seekStabilizer.activeToken else { return }
                if shouldResume && self.shouldPlayWhenReady {
                    self.player.rate = targetRate
                }
                self.refreshBufferingState(force: true)
            }
        }

        evaluateStallWatchdog()
    }

    @discardableResult
    func processTimeUpdate(
        seconds cur: Double,
        duration dur: Double,
        now: TimeInterval = Date().timeIntervalSinceReferenceDate
    ) -> Bool {
        let safeDur = (dur.isFinite && dur > 0) ? dur : 0
        if safeDur > 0 {
            lastKnownDuration = safeDur
            onDurationChanged?(safeDur)
        }

        let buffering = computeIsBuffering()
        let activelyPlaying = shouldPlayWhenReady && player.timeControlStatus == .playing && !buffering
        bufferPolicy.notePlaybackProgress(isPlaying: activelyPlaying, isBuffering: buffering, now: now)
        if let item = player.currentItem {
            bufferPolicy.apply(to: item)
        }
        if bufferPolicy.phase == .steady {
            recoveryPolicy.resetReconnectAttempts()
        }

        let safeCur = (cur.isFinite && cur > 0) ? cur : 0
        guard seekStabilizer.shouldAcceptTimeUpdate(safeCur, now: now) else {
            return false
        }

        currentPlaybackSeconds = safeCur
        onTimeUpdate?(safeCur, safeDur > 0 ? safeDur : lastKnownDuration)
        return true
    }

    func refreshBufferingState(force: Bool = false) {
        let buffering = computeIsBuffering()
        if force || lastReportedBuffering != buffering {
            lastReportedBuffering = buffering
            onBufferingChanged?(buffering)
        }
        evaluateStallWatchdog()
    }

    func evaluateStallWatchdog() {
        let buffering = computeIsBuffering()
        let shouldRun = recoveryPolicy.shouldRunStallWatchdog(
            shouldPlayWhenReady: shouldPlayWhenReady,
            isBuffering: buffering,
            isScrubbing: seekStabilizer.isScrubbing
        )
        guard shouldRun, player.currentItem != nil else {
            cancelStallWatchdog()
            return
        }
        guard !isStallWatchdogActive else { return }

        let timeout = recoveryPolicy.stallWatchdogTimeout
        let generation = streamGeneration
        let task = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(timeout))
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.streamGeneration == generation else { return }
            let stillBuffering = self.computeIsBuffering()
            guard self.recoveryPolicy.shouldRunStallWatchdog(
                shouldPlayWhenReady: self.shouldPlayWhenReady,
                isBuffering: stillBuffering,
                isScrubbing: self.seekStabilizer.isScrubbing
            ) else {
                self.stallWatchdogLock.withLock { $0 = nil }
                return
            }
            self.stallWatchdogLock.withLock { $0 = nil }
            self.bufferPolicy.noteStall()
            if let item = self.player.currentItem {
                self.bufferPolicy.apply(to: item)
            }
            self.onStreamStallTimeout?("视频流缓冲超时，正在尝试切换线路…")
        }
        stallWatchdogLock.withLock { $0 = task }
    }

    func resetRecoveryState() {
        recoveryPolicy.resetAll()
    }

    func markStreamTried(_ index: Int) {
        recoveryPolicy.markStreamTried(index)
    }

    func consumeNextReconnectDelay() -> TimeInterval? {
        recoveryPolicy.nextReconnectDelay()
    }

    func selectNextUntriedStream(currentIndex: Int, totalCount: Int) -> Int? {
        recoveryPolicy.selectNextUntriedStream(currentIndex: currentIndex, totalCount: totalCount)
    }

    func resetReconnectAttempts() {
        recoveryPolicy.resetReconnectAttempts()
    }

    private func handlePlaybackStalled() {
        bufferPolicy.noteStall()
        if let item = player.currentItem {
            bufferPolicy.apply(to: item)
        }
        refreshBufferingState(force: true)
    }

    private func notifyStreamFailure(message: String, generation: UInt64) {
        guard streamGeneration == generation, !didReportFailureForGeneration else { return }
        didReportFailureForGeneration = true
        cancelStallWatchdog()
        lastReportedBuffering = false
        onBufferingChanged?(false)
        onStreamFailed?(message)
    }

    private func cancelStallWatchdog() {
        let existing = stallWatchdogLock.withLock { current -> Task<Void, Never>? in
            let task = current
            current = nil
            return task
        }
        existing?.cancel()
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
        if pip.isPictureInPictureActive { pip.stopPictureInPicture() }
        else { pip.startPictureInPicture() }
    }

    func detachForPiP() {
        isDetachedForPiP = true
        onTimeUpdate = nil
        onDurationChanged = nil
        onBufferedTimeUpdate = nil
        onBufferingChanged = nil
        onStreamFailed = nil
        onStreamStallTimeout = nil
        Self.activePiPCoordinator = self
    }

    func stop() {
        isDetachedForPiP = false
        if Self.activePiPCoordinator === self {
            Self.activePiPCoordinator = nil
        }
        if let pip = pipController, pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        }
        pipController?.delegate = nil
        pipController = nil
        isPiPActive = false
        shouldPlayWhenReady = false
        streamGeneration &+= 1
        player.pause()
        cleanupObservers()
        seekStabilizer.reset()
        bufferPolicy.resetForNewStream()
        bufferedSeconds = 0
        onTimeUpdate = nil
        onDurationChanged = nil
        onBufferedTimeUpdate = nil
        onBufferingChanged = nil
        onStreamFailed = nil
        onStreamStallTimeout = nil
        player.replaceCurrentItem(with: nil)
    }

    private func cleanupObservers() {
        cancelStallWatchdog()
        statusObservation?.invalidate()
        statusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        bufferEmptyObservation?.invalidate()
        bufferEmptyObservation = nil
        likelyToKeepUpObservation?.invalidate()
        likelyToKeepUpObservation = nil
        if let stalledObserver {
            NotificationCenter.default.removeObserver(stalledObserver)
            self.stalledObserver = nil
        }
        if let failedToEndObserver {
            NotificationCenter.default.removeObserver(failedToEndObserver)
            self.failedToEndObserver = nil
        }
        notificationTokensLock.withLock { $0.removeAll() }
        lastReportedBuffering = nil
        if let obs = timeObserver {
            player.removeTimeObserver(obs)
            timeObserver = nil
        }
    }

    // MARK: - AVPictureInPictureControllerDelegate

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isPiPActive = true
            Self.activePiPCoordinator = self
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isPiPActive = false
            if Self.activePiPCoordinator === self {
                Self.activePiPCoordinator = nil
            }
            if self.isDetachedForPiP {
                self.stop()
            }
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isPiPActive = false
            if Self.activePiPCoordinator === self {
                Self.activePiPCoordinator = nil
            }
            if self.isDetachedForPiP {
                self.stop()
            }
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping @Sendable (Bool) -> Void
    ) {
        completionHandler(true)
    }
}

struct ParkVideoPlayerView: View {
    let workItem: ParkWorkItem
    let episodeId: String
    let episodeTitle: String

    @Environment(\.dismiss) private var dismiss
    @Environment(ParkStore.self) private var parkStore

    @State private var coordinator = ParkAVPlayerCoordinator()
    @State private var speedTracker = RelayAVPlayerSpeedTracker()
    @State private var gestureState = RelayVideoGestureStateMachine(isControlsVisible: true)
    @State private var streams: [ParkVideoStream] = []
    @State private var activeStreamIndex: Int = 0
    @State private var webVideoFallback: ParkWebVideoTarget?
    @State private var isResolving = true
    @State private var errorMessage: String?

    @State private var isPlaying = true
    @State private var isBuffering = true
    @State private var currentSeconds: Double = 0
    @State private var durationSeconds: Double = 0
    @State private var bufferedSeconds: Double = 0
    @State private var isScrubbing = false
    @State private var scrubPreviewSeconds: Double = 0
    @State private var gestureSeekPreview: Double?
    @State private var panSeekOriginSeconds: Double?
    @State private var playbackRate: Float = 1.0
    @State private var showControls = true
    @State private var topControlsHeight: CGFloat = 72
    @State private var bottomControlsHeight: CGFloat = 112
    @State private var controlsHideTask: Task<Void, Never>?
    @State private var streamSwitchTask: Task<Void, Never>?
    @State private var recoveryTask: Task<Void, Never>?
    @State private var isDismissed = false

    private var isCurrentStreamHLS: Bool {
        if streams.indices.contains(activeStreamIndex) {
            let st = streams[activeStreamIndex]
            if st.format.lowercased() == "hls" || st.url.lowercased().contains(".m3u8") {
                return true
            }
        }
        if let urlAsset = coordinator.player.currentItem?.asset as? AVURLAsset {
            return RelayVideoThumbnailProvider.isHLSAsset(urlAsset)
        }
        return false
    }

    private var cachedFallbackPoster: UIImage? {
        guard !(parkStore.coverBlurEnabled || workItem.coverBlurred),
              !workItem.effectiveCover.isEmpty else {
            return nil
        }
        return ParkImageLoader.shared.cachedImage(
            urlString: workItem.effectiveCover,
            sourceKey: workItem.sourceKey,
            decrypt: parkStore.imageDecrypt(for: workItem.sourceKey)
        )
    }

    private var bufferingStatusText: String {
        if isResolving {
            return "正在解析高清片源…"
        }
        if let speedText = speedTracker.formattedSpeed {
            return currentSeconds <= 0.1
                ? "正在加载 · \(speedText)"
                : "缓冲中 · \(speedText)"
        }
        return currentSeconds <= 0.1 ? "正在连接…" : "缓冲中…"
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let webTarget = webVideoFallback {
                ParkSiteWebSheet(
                    request: ParkWebSheetRequest(
                        title: workItem.title,
                        urlString: webTarget.url,
                        sourceKey: workItem.sourceKey,
                        domains: webTarget.navigationDomains
                    ),
                    onFinished: { dismiss() }
                )
            } else {
                nativePlayerBody
            }
        }
        .statusBarHidden(!showControls && webVideoFallback == nil)
        .onAppear {
            isDismissed = false
            RelayOrientationLock.unlockForPlayer()
            gestureState.setControlsVisible(showControls)
            speedTracker.attach(player: coordinator.player)
            wireCoordinatorCallbacks()
            syncSpeedTrackerState()
            scheduleAutoHideControls()
        }
        .onDisappear {
            isDismissed = true
            controlsHideTask?.cancel()
            controlsHideTask = nil
            streamSwitchTask?.cancel()
            streamSwitchTask = nil
            recoveryTask?.cancel()
            recoveryTask = nil
            cancelLongPressBoostIfNeeded()
            speedTracker.stop()
            savePlaybackProgress()
            parkStore.flushPendingLibrarySaves()
            if coordinator.isPiPActive {
                coordinator.detachForPiP()
            } else {
                coordinator.stop()
            }
            RelayOrientationLock.restorePortrait()
        }
        .task {
            await resolveAndStart()
        }
    }

    private var nativePlayerBody: some View {
        GeometryReader { geo in
            ZStack {
                RelayPlayerLayerView(
                    player: coordinator.player,
                    videoGravity: .resizeAspect,
                    onLayerReady: { layer in
                        coordinator.attach(layer: layer)
                    }
                )
                .ignoresSafeArea()
                .allowsHitTesting(false)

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
                        dismissPlayer()
                    },
                    excludedTopHeight: showControls ? (geo.safeAreaInsets.top + topControlsHeight) : 0,
                    excludedBottomHeight: showControls ? (geo.safeAreaInsets.bottom + bottomControlsHeight) : 0
                )
                .ignoresSafeArea()

                topStatusOverlay

                if let preview = gestureSeekPreview, durationSeconds > 0 {
                    Text("\(ParkWorkItem.formatDuration(Int(preview))) / \(ParkWorkItem.formatDuration(Int(durationSeconds)))")
                        .font(RelayFont.mono(20, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                        .background(RoundedRectangle(cornerRadius: 14).fill(.black.opacity(0.72)))
                        .allowsHitTesting(false)
                } else if let errorMessage {
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 30))
                            .foregroundStyle(ParkTheme.tint)
                        Text(errorMessage)
                            .font(.system(size: 14))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)

                        HStack(spacing: 12) {
                            Button("重试解析") {
                                Task { await resolveAndStart() }
                            }
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(ParkTheme.tint, in: Capsule())

                            if let hp = ParkJSRuntime.shared.cachedManifest(for: workItem.sourceKey)?.homepage {
                                Button("改用内置网页播放") {
                                    controlsHideTask?.cancel()
                                    streamSwitchTask?.cancel()
                                    streamSwitchTask = nil
                                    recoveryTask?.cancel()
                                    recoveryTask = nil
                                    cancelLongPressBoostIfNeeded()
                                    speedTracker.stop()
                                    coordinator.stop()
                                    webVideoFallback = ParkWebVideoTarget(dict: ["url": hp])
                                }
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .background(.white.opacity(0.18), in: Capsule())
                            }
                        }
                    }
                } else if isResolving || isBuffering {
                    VStack(spacing: 8) {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(1.2)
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

                if showControls {
                    VStack {
                        topControls
                        Spacer()
                        bottomControls
                    }
                    .transition(.opacity)
                }
            }
        }
    }

    @ViewBuilder
    private var topStatusOverlay: some View {
        VStack {
            if gestureState.isLongPressSpeeding {
                RelayLongPressSpeedBadge(
                    rate: gestureState.activeBoostRate ?? RelayVideoGestureStateMachine.boostRate(for: playbackRate)
                )
                .padding(.top, showControls ? 64 : 18)
                .transition(.opacity)
            } else if isBuffering,
                      !isResolving,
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

    private var topControls: some View {
        HStack(spacing: 12) {
            Button {
                dismissPlayer()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.black.opacity(0.55), in: Circle())
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(workItem.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text("\(workItem.sourceName) · \(episodeTitle)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(1)
            }

            Spacer()

            // Quality / Line Selector
            if streams.count > 1 {
                Menu {
                    ForEach(Array(streams.enumerated()), id: \.element.id) { idx, st in
                        Button {
                            switchToStream(index: idx, keepPosition: true)
                        } label: {
                            HStack {
                                Text("\(st.label) (\(st.format.uppercased()))")
                                if idx == activeStreamIndex {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    let currentLabel = streams.indices.contains(activeStreamIndex) ? streams[activeStreamIndex].label : "画质"
                    Text(currentLabel)
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.6), in: Capsule())
                }
            }

            // Playback Rate
            Menu {
                ForEach([Float(0.75), 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                    Button {
                        playbackRate = rate
                        coordinator.preferredRate = rate
                        gestureState.updateSelectedRate(rate)
                        if isPlaying && !gestureState.isLongPressSpeeding {
                            coordinator.player.rate = rate
                        }
                        scheduleAutoHideControls()
                    } label: {
                        HStack {
                            Text(String(format: "%.2gx", rate))
                            if playbackRate == rate { Image(systemName: "checkmark") }
                        }
                    }
                }
            } label: {
                Text(String(format: "%.2gx", playbackRate))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.6), in: Capsule())
            }

            Button {
                coordinator.togglePiP()
            } label: {
                Image(systemName: "pip.enter")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.black.opacity(0.55), in: Circle())
            }

            Button {
                RelayOrientationLock.toggleLandscape()
            } label: {
                Image(systemName: "rotate.right")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.black.opacity(0.55), in: Circle())
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .background(
            GeometryReader { proxy in
                Color.black.opacity(0.001)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        scheduleAutoHideControls()
                    }
                    .onAppear {
                        topControlsHeight = proxy.size.height
                    }
                    .onChange(of: proxy.size.height) { _, newHeight in
                        topControlsHeight = newHeight
                    }
            }
        )
    }

    private var bottomControls: some View {
        let displayTime: Double = {
            if isScrubbing { return scrubPreviewSeconds }
            if let preview = gestureSeekPreview { return preview }
            return currentSeconds
        }()

        return VStack(spacing: 8) {
            RelayMediaScrubBar(
                currentTime: gestureSeekPreview ?? currentSeconds,
                duration: durationSeconds,
                bufferedTime: bufferedSeconds > 0 ? bufferedSeconds : nil,
                tintColor: ParkTheme.tint,
                videoAsset: coordinator.player.currentItem?.asset,
                enableFramePreview: !isCurrentStreamHLS,
                fallbackPoster: cachedFallbackPoster,
                onScrubStateChanged: { active in
                    if active {
                        isScrubbing = true
                        scrubPreviewSeconds = currentSeconds
                        controlsHideTask?.cancel()
                        recoveryTask?.cancel()
                        recoveryTask = nil
                        coordinator.beginScrub()
                    } else {
                        isScrubbing = false
                        coordinator.endScrubWithoutSeek()
                        if showControls {
                            scheduleAutoHideControls()
                        }
                    }
                },
                onScrubPositionChanged: { previewSec in
                    scrubPreviewSeconds = previewSec
                },
                onSeekCommitted: { committedSec in
                    isScrubbing = false
                    scrubPreviewSeconds = committedSec
                    performSeek(to: committedSec)
                }
            )

            HStack(spacing: 18) {
                Button {
                    togglePlayPause()
                } label: {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 20, weight: .bold))
                }

                Button {
                    Haptics.selection()
                    performSeek(to: max(0, currentSeconds - 10))
                } label: {
                    Image(systemName: "gobackward.10")
                        .font(.system(size: 17))
                }

                Button {
                    Haptics.selection()
                    let target = durationSeconds > 0 ? min(durationSeconds, currentSeconds + 15) : (currentSeconds + 15)
                    performSeek(to: target)
                } label: {
                    Image(systemName: "goforward.15")
                        .font(.system(size: 17))
                }

                Spacer()

                Text("\(ParkWorkItem.formatDuration(Int(displayTime))) / \(durationSeconds > 0 ? ParkWorkItem.formatDuration(Int(durationSeconds)) : "直播/未知")")
                    .font(RelayFont.mono(12.5, weight: .medium))
            }
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(
            GeometryReader { proxy in
                ZStack {
                    Color.black.opacity(0.001)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            scheduleAutoHideControls()
                        }
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.82)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
                .onAppear {
                    bottomControlsHeight = proxy.size.height
                }
                .onChange(of: proxy.size.height) { _, newHeight in
                    bottomControlsHeight = proxy.size.height
                }
            }
        )
    }

    // MARK: - Gesture Handlers & Playback Helpers

    private func handleSingleTap() {
        guard !isScrubbing else { return }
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
        let action = gestureState.handleDoubleTap()
        if case .togglePlayPause = action {
            togglePlayPause()
        }
    }

    private func handleLongPressChanged(_ active: Bool) {
        if active {
            let action = gestureState.activateLongPressBoost(isPlaying: isPlaying, selectedRate: playbackRate)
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
                coordinator.player.rate = restoreRate
            } else {
                coordinator.player.pause()
            }
        }
    }

    private func handleHorizontalPanChanged(_ translationX: CGFloat) {
        guard !gestureState.isLongPressSpeeding, durationSeconds > 0 else { return }
        if panSeekOriginSeconds == nil {
            panSeekOriginSeconds = currentSeconds
            controlsHideTask?.cancel()
            coordinator.beginScrub()
        }
        let base = panSeekOriginSeconds ?? currentSeconds
        let delta = Double(translationX / 3.0)
        gestureSeekPreview = min(max(0, base + delta), durationSeconds)
    }

    private func handleHorizontalPanEnded(_ translationX: CGFloat, committed: Bool) {
        let dest = gestureSeekPreview
        gestureSeekPreview = nil
        panSeekOriginSeconds = nil
        if committed, let dest {
            performSeek(to: dest)
        } else {
            coordinator.endScrubWithoutSeek()
            if showControls {
                scheduleAutoHideControls()
            }
        }
    }

    private func togglePlayPause() {
        Haptics.tap()
        if isPlaying {
            recoveryTask?.cancel()
            recoveryTask = nil
            coordinator.shouldPlayWhenReady = false
            cancelLongPressBoostIfNeeded()
            coordinator.player.pause()
            isPlaying = false
            coordinator.refreshBufferingState(force: true)
            controlsHideTask?.cancel()
        } else {
            coordinator.shouldPlayWhenReady = true
            coordinator.preferredRate = playbackRate
            coordinator.player.playImmediately(atRate: playbackRate)
            isPlaying = true
            coordinator.refreshBufferingState(force: true)
            if showControls {
                scheduleAutoHideControls()
            }
        }
    }

    private func performSeek(to seconds: Double) {
        let raw = (seconds.isFinite && seconds > 0) ? seconds : 0
        let clamped = durationSeconds > 0 ? min(raw, durationSeconds) : raw
        speedTracker.reset()
        currentSeconds = clamped
        if isPlaying {
            isBuffering = true
            syncSpeedTrackerState()
        }
        coordinator.seek(
            to: clamped,
            resumeRate: gestureState.activeBoostRate ?? playbackRate,
            shouldResume: isPlaying
        )
        if showControls {
            scheduleAutoHideControls()
        }
    }

    private func scheduleAutoHideControls() {
        controlsHideTask?.cancel()
        guard showControls, isPlaying, !isScrubbing else { return }
        controlsHideTask = Task {
            try? await Task.sleep(for: .seconds(3.8))
            guard !Task.isCancelled, isPlaying, !isScrubbing else { return }
            gestureState.setControlsVisible(false)
            withAnimation(.easeOut(duration: 0.25)) {
                showControls = false
            }
        }
    }

    private func dismissPlayer() {
        Haptics.tap()
        dismiss()
    }

    private func syncSpeedTrackerState() {
        let shouldTrack = isBuffering && !isResolving && errorMessage == nil && webVideoFallback == nil
        speedTracker.setActive(shouldTrack)
    }

    // MARK: - Stream Resolution & Header Injection

    private func wireCoordinatorCallbacks() {
        coordinator.onTimeUpdate = { cur, dur in
            if !isScrubbing && gestureSeekPreview == nil {
                currentSeconds = cur
            }
            if dur > 0 {
                durationSeconds = dur
            }
        }
        coordinator.onDurationChanged = { dur in
            if dur > 0 {
                durationSeconds = dur
            }
        }
        coordinator.onBufferedTimeUpdate = { buffered in
            bufferedSeconds = buffered
        }
        coordinator.onBufferingChanged = { waiting in
            isBuffering = waiting
            syncSpeedTrackerState()
        }
        coordinator.onStreamFailed = { msg in
            handleStreamRecovery(reason: msg)
        }
        coordinator.onStreamStallTimeout = { msg in
            handleStreamRecovery(reason: msg)
        }
    }

    private func handleStreamRecovery(reason: String) {
        guard !isDismissed, !isResolving, webVideoFallback == nil else { return }
        guard !streams.isEmpty else {
            isBuffering = false
            errorMessage = reason
            syncSpeedTrackerState()
            return
        }

        recoveryTask?.cancel()
        recoveryTask = nil

        if let delay = coordinator.consumeNextReconnectDelay(),
           streams.indices.contains(activeStreamIndex) {
            isBuffering = true
            errorMessage = nil
            syncSpeedTrackerState()
            let targetIndex = activeStreamIndex
            recoveryTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, !isDismissed else { return }
                switchToStream(index: targetIndex, keepPosition: true, resetReconnectAttempts: false)
            }
            return
        }

        while let nextIdx = coordinator.selectNextUntriedStream(
            currentIndex: activeStreamIndex,
            totalCount: streams.count
        ) {
            if switchToStream(index: nextIdx, keepPosition: true, resetReconnectAttempts: false) {
                return
            }
        }

        isBuffering = false
        errorMessage = reason
        syncSpeedTrackerState()
    }

    private func resolveAndStart() async {
        isResolving = true
        errorMessage = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        coordinator.resetRecoveryState()
        speedTracker.reset()
        syncSpeedTrackerState()
        do {
            let (resolvedStreams, webTarget) = try await parkStore.loadVideoStreams(
                sourceKey: workItem.sourceKey,
                workId: workItem.workId,
                episodeId: episodeId
            )
            isResolving = false
            if let webTarget, resolvedStreams.isEmpty {
                controlsHideTask?.cancel()
                cancelLongPressBoostIfNeeded()
                speedTracker.stop()
                webVideoFallback = webTarget
                return
            }
            streams = resolvedStreams
            let preferredIdx = resolvedStreams.firstIndex(where: { $0.preferred }) ?? 0
            if !switchToStream(index: preferredIdx, keepPosition: false) {
                handleStreamRecovery(reason: errorMessage ?? "视频流地址无效")
            }
        } catch {
            isResolving = false
            isBuffering = false
            errorMessage = error.localizedDescription
            syncSpeedTrackerState()
        }
    }

    @discardableResult
    private func switchToStream(
        index: Int,
        keepPosition: Bool,
        resetReconnectAttempts: Bool = true
    ) -> Bool {
        guard !isDismissed,
              streams.indices.contains(index),
              let streamURL = URL(string: streams[index].url) else { return false }

        coordinator.markStreamTried(index)
        if resetReconnectAttempts {
            coordinator.resetReconnectAttempts()
        }

        do {
            try ParkNetworkSecurity.validatePublicURL(streamURL, sourceKey: workItem.sourceKey)
        } catch {
            isBuffering = false
            errorMessage = error.localizedDescription
            syncSpeedTrackerState()
            return false
        }

        recoveryTask?.cancel()
        recoveryTask = nil
        cancelLongPressBoostIfNeeded()
        activeStreamIndex = index
        errorMessage = nil
        isBuffering = true
        bufferedSeconds = 0
        speedTracker.reset()
        syncSpeedTrackerState()

        let savedResume: Double = {
            if keepPosition && currentSeconds > 2 { return currentSeconds }
            if let saved = parkStore.savedRecord(for: workItem), saved.lastChapterId == episodeId {
                return saved.progressValue
            }
            return 0
        }()

        let selectedStream = streams[index]
        let desiredRate = playbackRate
        streamSwitchTask?.cancel()
        streamSwitchTask = Task { @MainActor in
            let headers = await buildPlaybackHeaders(for: selectedStream, url: streamURL)
            guard !Task.isCancelled, !isDismissed else { return }
            coordinator.preferredRate = desiredRate
            coordinator.loadStream(url: streamURL, headers: headers, resumeSeconds: savedResume)
            isPlaying = true
            syncSpeedTrackerState()
            if showControls {
                scheduleAutoHideControls()
            }
        }
        return true
    }

    private func buildPlaybackHeaders(for stream: ParkVideoStream, url: URL) async -> [String: String] {
        var headers: [String: String] = [:]
        let mf = ParkJSRuntime.shared.cachedManifest(for: workItem.sourceKey)
        if let hp = mf?.homepage, !hp.isEmpty {
            headers["Referer"] = hp.hasSuffix("/") ? hp : (hp + "/")
            if let hpURL = URL(string: hp), let scheme = hpURL.scheme, let host = hpURL.host {
                headers["Origin"] = "\(scheme)://\(host)"
            }
        }
        for (k, v) in mf?.imageHeaders ?? [:] where headers[k] == nil {
            headers[k] = v
        }
        for (k, v) in stream.headers {
            headers[k] = v
        }
        if !headers.keys.contains(where: { $0.caseInsensitiveCompare("user-agent") == .orderedSame }) {
            headers["User-Agent"] = await ParkNetwork.shared.effectiveUserAgent(for: workItem.sourceKey)
        }
        if !headers.keys.contains(where: { $0.caseInsensitiveCompare("cookie") == .orderedSame }),
           let cookie = await ParkNetwork.shared.cookieHeaderString(for: workItem.sourceKey, url: url) {
            headers["Cookie"] = cookie
        }
        return headers
    }

    private func savePlaybackProgress() {
        guard currentSeconds > 3 else { return }
        parkStore.recordProgress(
            item: workItem,
            chapterId: episodeId,
            chapterTitle: episodeTitle,
            progressValue: currentSeconds,
            progressLabel: "\(episodeTitle) · \(ParkWorkItem.formatDuration(Int(currentSeconds)))"
        )
    }
}
