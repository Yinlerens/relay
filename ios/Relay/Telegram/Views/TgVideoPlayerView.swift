import AVFoundation
import AVKit
import Observation
import Photos
import SwiftUI
import UIKit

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

// MARK: - Silky-Smooth Fullscreen Telegram AetherEngine Player

struct TgVideoPlayerView: View {
    let target: TgPlayingVideoTarget

    @Environment(TgStore.self) private var tg
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var coordinator: RelayAetherPlaybackCoordinator? = nil
    @State private var orientationLeaseId: UUID? = nil
    @State private var downloadState = TgVideoDownloadState()
    @State private var speedTracker = RelayLiveSpeedTracker()
    @State private var storyboardProvider = RelayStoryboardPreviewProvider()
    @State private var scrubFrameExtractor: RelayAetherFrameExtractorAdapter? = nil
    @State private var gestureState = RelayVideoGestureStateMachine(isControlsVisible: true)

    @State private var isPlaying = true
    @State private var hasReachedPlaybackEnd = false
    @State private var isBuffering = true
    @State private var isPreparingStream = false
    @State private var showControls = true
    @State private var fillScreen = false
    @State private var isViewVisible = false

    /// Tracks whether the active stream fell back to server-side FFmpeg remux (`/api/tg/remux`).
    /// Always starts `false` so `AetherEngine` natively demuxes & hardware-decodes direct `/api/tg/stream`.
    @State private var usingRemux = false

    @State private var currentTime: Double = 0
    @State private var knownDuration: Double = 0
    @State private var bufferedTime: Double = 0
    /// For emergency FFmpeg remux fallback streams (`?start=offset`), tracks the base offset in seconds.
    @State private var remuxBaseOffset: Double = 0

    @State private var isScrubbing = false
    @State private var scrubTarget: Double = 0
    @State private var gestureSeekPreview: Double? = nil
    @State private var panSeekOriginTime: Double? = nil

    @State private var selectedRate: Float = 1.0
    @State private var errorMessage: String? = nil

    @State private var controlsHideTask: Task<Void, Never>? = nil
    @State private var streamLoadTask: Task<Void, Never>? = nil
    @State private var storyboardTask: Task<Void, Never>? = nil
    @State private var remuxSeekDebounceTask: Task<Void, Never>? = nil
    @State private var streamGeneration: UInt64 = 0
    @State private var downloadTask: Task<Void, Never>? = nil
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

    private var canSwitchToRemuxFallback: Bool {
        !usingRemux && (tg.status?.ffmpegAvailable != false)
    }

    private var activeSpeedText: String? {
        speedTracker.formattedSpeed ?? coordinator?.formattedLiveSpeed
    }

    private var bufferingStatusText: String {
        if let speedText = activeSpeedText {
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
                    RelayAetherPlayerSurface(
                        coordinator: coordinator,
                        videoGravity: fillScreen ? .resizeAspectFill : .resizeAspect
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
                                coordinator?.resetRecoveryState()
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
                                    coordinator?.resetRecoveryState()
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
        .onChange(of: fillScreen) { _, newValue in
            coordinator?.videoGravity = newValue ? .resizeAspectFill : .resizeAspect
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active, isViewVisible {
                coordinator?.restoreForegroundVideoIfNeeded()
            }
        }
        .onAppear {
            isViewVisible = true
            if orientationLeaseId == nil {
                orientationLeaseId = RelayOrientationLock.unlockForPlayer()
            }

            if let existing = coordinator {
                if tg.activePiPCoordinator === existing {
                    _ = tg.takeHostedPiPCoordinator(for: target)
                    existing.reattachFromPiP()
                }
                existing.videoGravity = fillScreen ? .resizeAspectFill : .resizeAspect
                existing.bindSpeedTracker(speedTracker)
                bindCoordinatorCallbacks(existing)
                if scrubFrameExtractor == nil {
                    rebuildScrubFrameExtractor(for: existing)
                }
                startStoryboardLoadingIfNeeded()
                syncSpeedTrackerState()
                return
            }

            if let hosted = tg.takeHostedPiPCoordinator(for: target) {
                coordinator = hosted
                usingRemux = hosted.isUsingRemux
                remuxBaseOffset = hosted.remuxBaseOffset
                knownDuration = max(hosted.effectiveDurationSeconds, target.media.duration ?? 0)
                selectedRate = hosted.preferredRate
                streamGeneration = hosted.streamGeneration
                currentTime = hosted.currentTime
                bufferedTime = hosted.isUsingRemux
                    ? (hosted.remuxBaseOffset + hosted.bufferedTime)
                    : hosted.bufferedTime
                isPlaying = hosted.isPlaying || hosted.shouldPlayWhenReady
                isBuffering = hosted.isBuffering
                isPreparingStream = false
                errorMessage = nil
                hasReachedPlaybackEnd = hosted.hasReachedPlaybackEnd
                fillScreen = (hosted.videoGravity == .resizeAspectFill)
                gestureState.setControlsVisible(showControls)
                gestureState.updateSelectedRate(selectedRate)
                hosted.bindSpeedTracker(speedTracker)
                bindCoordinatorCallbacks(hosted)
                hosted.reattachFromPiP()
                rebuildScrubFrameExtractor(for: hosted)
                startStoryboardLoadingIfNeeded()
                syncSpeedTrackerState()
                scheduleAutoHideControls()
                return
            }

            // Stop any mismatched PiP player before starting a different video to prevent dual audio tracks.
            tg.stopHostedPiPPlayer()
            RelayAetherPlaybackCoordinator.stopActivePiP()

            let fresh = RelayAetherPlaybackCoordinator()
            coordinator = fresh
            knownDuration = target.media.duration ?? 0
            usingRemux = false
            fresh.isUsingRemux = false
            fresh.lastKnownDuration = knownDuration
            fresh.videoGravity = fillScreen ? .resizeAspectFill : .resizeAspect
            gestureState.setControlsVisible(showControls)
            fresh.bindSpeedTracker(speedTracker)
            bindCoordinatorCallbacks(fresh)

            let saved = tg.savedPosition(chatId: target.chatId, messageId: target.messageId)
            fresh.resetRecoveryState()
            startStream(forceRemux: false, startAt: saved, refreshTicket: false, autoPlay: true)
            startStoryboardLoadingIfNeeded()
            scheduleAutoHideControls()
        }
        .onDisappear {
            isViewVisible = false
            controlsHideTask?.cancel()
            remuxSeekDebounceTask?.cancel()
            streamLoadTask?.cancel()
            storyboardTask?.cancel()
            downloadTask?.cancel()
            cancelLongPressBoostIfNeeded()
            speedTracker.stop()
            scrubFrameExtractor?.cancelPending()
            scrubFrameExtractor = nil
            storyboardProvider.clear()
            tg.savePlaybackPosition(
                chatId: target.chatId,
                messageId: target.messageId,
                seconds: displayedCurrentTime,
                duration: effectiveDuration
            )
            if let activeCoordinator = coordinator {
                activeCoordinator.releaseScrubPreviewDecoders()
                activeCoordinator.isUsingRemux = usingRemux
                activeCoordinator.remuxBaseOffset = remuxBaseOffset
                activeCoordinator.lastKnownDuration = effectiveDuration
                if activeCoordinator.isPiPActive {
                    hostCoordinatorInStoreForPiP(activeCoordinator)
                } else {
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

    // MARK: - Storyboard Loading & Scrub Frame Extractor

    private func startStoryboardLoadingIfNeeded() {
        guard !storyboardProvider.isReady else { return }
        storyboardTask?.cancel()
        let chatId = target.chatId
        let messageId = target.messageId
        let store = tg
        let provider = storyboardProvider

        storyboardTask = Task { @MainActor in
            let pollDelays: [Duration] = [
                .milliseconds(1500),
                .milliseconds(2500),
                .milliseconds(3500),
                .seconds(4),
                .seconds(4),
                .seconds(5),
                .seconds(5),
            ]
            let maxAttempts = pollDelays.count + 1

            for attempt in 0..<maxAttempts {
                guard !Task.isCancelled else { return }
                guard let manifest = await store.fetchStoryboardManifest(
                    chatId: chatId,
                    messageId: messageId
                ) else {
                    return
                }
                guard !Task.isCancelled else { return }

                if manifest.isReady {
                    if let sheet = await store.fetchStoryboardSheetImage(
                        chatId: chatId,
                        messageId: messageId,
                        sheetPath: manifest.sheetUrl
                    ) {
                        guard !Task.isCancelled else { return }
                        provider.load(manifest: manifest, spriteSheet: sheet)
                    }
                    return
                }

                if manifest.isUnavailable {
                    return
                }

                guard manifest.isGenerating, attempt < pollDelays.count else {
                    return
                }
                do {
                    try await Task.sleep(for: pollDelays[attempt])
                } catch {
                    return
                }
            }
        }
    }

    private func rebuildScrubFrameExtractor(for activeCoordinator: RelayAetherPlaybackCoordinator) {
        scrubFrameExtractor?.cancelPending()
        let chatId = target.chatId
        let messageId = target.messageId
        let store = tg
        let modeTag = usingRemux ? "remux" : "direct"
        let cacheId = "tg:\(chatId):\(messageId):\(modeTag):\(activeCoordinator.streamGeneration)"
        let fallbackFetcher: RelayAetherFrameExtractorAdapter.FallbackFrameFetcher = { seconds, _ in
            await store.fetchVideoPreviewFrame(
                chatId: chatId,
                messageId: messageId,
                seconds: seconds
            )
        }

        if usingRemux {
            // Remux fallback streams start at offset 0 on the server; query true timeline frames directly.
            scrubFrameExtractor = RelayAetherFrameExtractorAdapter(
                coordinator: nil,
                cacheIdentifier: cacheId,
                maxWidth: 320,
                refined: false,
                localSegmentResolver: nil,
                fallbackFrameFetcher: fallbackFetcher
            )
        } else {
            scrubFrameExtractor = activeCoordinator.makeScrubFrameExtractor(
                cacheIdentifier: cacheId,
                maxWidth: 320,
                refined: false,
                localSegmentResolver: nil,
                fallbackFrameFetcher: fallbackFetcher
            )
        }
    }

    // MARK: - Coordinator Callback Binding & PiP Hosting

    private func bindCoordinatorCallbacks(_ activeCoordinator: RelayAetherPlaybackCoordinator) {
        activeCoordinator.onTimeUpdate = { [weak activeCoordinator] cur, dur, buf in
            guard let activeCoordinator,
                  !isPreparingStream,
                  activeCoordinator.streamGeneration == streamGeneration else { return }
            currentTime = cur
            if dur > 0 && !usingRemux {
                knownDuration = max(knownDuration, dur)
            }
            bufferedTime = usingRemux ? (remuxBaseOffset + buf) : buf
        }
        activeCoordinator.onDurationChanged = { [weak activeCoordinator] dur in
            guard let activeCoordinator,
                  !isPreparingStream,
                  activeCoordinator.streamGeneration == streamGeneration,
                  dur > 0,
                  !usingRemux else { return }
            knownDuration = max(knownDuration, dur)
        }
        activeCoordinator.onBufferedTimeUpdate = { [weak activeCoordinator] buf in
            guard let activeCoordinator,
                  !isPreparingStream,
                  activeCoordinator.streamGeneration == streamGeneration else { return }
            bufferedTime = usingRemux ? (remuxBaseOffset + buf) : buf
        }
        activeCoordinator.onPlaybackStateChanged = { [weak activeCoordinator] _ in
            guard let activeCoordinator, !isPreparingStream else { return }
            streamGeneration = activeCoordinator.streamGeneration
        }
        activeCoordinator.onBufferingChanged = { waiting in
            isBuffering = waiting
            syncSpeedTrackerState()
        }
        activeCoordinator.onError = { [weak activeCoordinator] msg, _ in
            guard let activeCoordinator,
                  activeCoordinator.streamGeneration == streamGeneration else { return }
            attemptStreamRecovery(reason: msg)
        }
        activeCoordinator.onStallTimeout = { [weak activeCoordinator] reason in
            guard isViewVisible, !isScrubbing, !isPreparingStream else { return }
            let activeThroughput = max(
                speedTracker.bytesPerSecond,
                activeCoordinator?.liveThroughputBytesPerSecond ?? 0
            )
            if activeThroughput > 64 * 1024,
               !stallGraceUsedForCurrentStream {
                stallGraceUsedForCurrentStream = true
                activeCoordinator?.evaluateStallWatchdog()
                return
            }
            attemptStreamRecovery(reason: reason)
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

    private func hostCoordinatorInStoreForPiP(_ activeCoordinator: RelayAetherPlaybackCoordinator) {
        let store = tg
        let hostedTarget = target
        activeCoordinator.detachForPiP(
            onRestore: { [weak store] in
                guard let store else { return }
                if store.activeVideo?.id != hostedTarget.id {
                    store.activeVideo = hostedTarget
                }
            },
            onStopped: { [weak store, weak activeCoordinator] in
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
        )
        store.hostPiPPlayer(activeCoordinator, target: hostedTarget)
    }

    @ViewBuilder
    private var topStatusOverlay: some View {
        VStack {
            if gestureState.isLongPressSpeeding {
                let rawBoost = gestureState.activeBoostRate ?? RelayVideoGestureStateMachine.boostRate(for: selectedRate)
                let displayedBoost = min(rawBoost, coordinator?.maxSupportedRate ?? 2.0)
                RelayLongPressSpeedBadge(rate: displayedBoost)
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
                      let speedText = activeSpeedText {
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
                    coordinator?.videoGravity = fillScreen ? .resizeAspectFill : .resizeAspect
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
                        videoAsset: nil,
                        enableFramePreview: true,
                        storyboardProvider: storyboardProvider,
                        frameExtractor: scrubFrameExtractor,
                        onScrubStateChanged: { active in
                            if active {
                                scrubTarget = displayedCurrentTime
                                isScrubbing = true
                                controlsHideTask?.cancel()
                                coordinator?.beginScrub()
                            } else {
                                isScrubbing = false
                                coordinator?.endScrubWithoutSeek()
                                coordinator?.releaseScrubPreviewDecoders()
                                scheduleAutoHideControls()
                            }
                        },
                        onScrubPositionChanged: { seconds in
                            scrubTarget = seconds
                        },
                        onSeekCommitted: { committedSeconds in
                            coordinator?.releaseScrubPreviewDecoders()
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
                        ForEach([Float(0.75), 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                            Button {
                                selectedRate = rate
                                coordinator?.setPreferredRate(rate)
                                gestureState.updateSelectedRate(rate)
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
                let clampedBoost = min(boostRate, coordinator.maxSupportedRate)
                Haptics.tap(.light)
                coordinator.beginTemporaryBoost(rate: clampedBoost)
            }
        } else {
            cancelLongPressBoostIfNeeded()
        }
    }

    private func cancelLongPressBoostIfNeeded() {
        let action = gestureState.cancelPress()
        if case .endLongPressBoost(_, let shouldResumePlaying) = action {
            coordinator?.endTemporaryBoost(restorePlaying: isPlaying && shouldResumePlaying)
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
        coordinator?.pause()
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

        // Concurrent server + client AetherEngine + storyboard prewarm (30s cooldown protected in TgStore)
        tg.prewarmVideo(chatId: target.chatId, messageId: target.messageId)

        let rate = selectedRate
        let profile: RelayAetherStreamProfile = forceRemux ? .telegramRemuxFallback : .telegramSparseRange
        let declaredDuration: Double? = forceRemux ? nil : target.media.duration
        let loadConfig = RelayAetherLoadConfiguration.preset(
            profile,
            httpHeaders: [:],
            autoplay: autoPlay,
            declaredDurationSeconds: declaredDuration
        )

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
                let loadedGen = coordinator.load(
                    url: url,
                    startPosition: forceRemux ? nil : (clampedStart > 1.5 ? clampedStart : nil),
                    configuration: loadConfig,
                    playbackRate: rate
                )
                streamGeneration = loadedGen
                rebuildScrubFrameExtractor(for: coordinator)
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
        if let delay = coordinator.consumeNextReconnectDelay() {
            remuxSeekDebounceTask?.cancel()
            remuxSeekDebounceTask = nil
            streamLoadTask?.cancel()

            let gen = coordinator.prepareForStreamSwitch()
            streamGeneration = gen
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
            let profile: RelayAetherStreamProfile = forceRemux ? .telegramRemuxFallback : .telegramSparseRange
            let declaredDuration: Double? = forceRemux ? nil : target.media.duration
            let loadConfig = RelayAetherLoadConfiguration.preset(
                profile,
                httpHeaders: [:],
                autoplay: true,
                declaredDurationSeconds: declaredDuration
            )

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
                    let loadedGen = coordinator.load(
                        url: url,
                        startPosition: forceRemux ? nil : (clampedResume > 1.5 ? clampedResume : nil),
                        configuration: loadConfig,
                        playbackRate: rate
                    )
                    streamGeneration = loadedGen
                    rebuildScrubFrameExtractor(for: coordinator)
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
            coordinator.resetReconnectAttempts()
            startStream(forceRemux: true, startAt: resumeAt, refreshTicket: true, autoPlay: true)
        } else {
            enterTerminalErrorState(reason)
        }
    }

    private func togglePlayPause() {
        guard let coordinator, errorMessage == nil else { return }
        Haptics.tap()
        if isPlaying {
            cancelLongPressBoostIfNeeded()
            coordinator.pause()
            isPlaying = false
            controlsHideTask?.cancel()
        } else {
            let atEnd = hasReachedPlaybackEnd
                || coordinator.hasReachedPlaybackEnd
                || (effectiveDuration > 1 && displayedCurrentTime >= effectiveDuration - 0.5)
            hasReachedPlaybackEnd = false
            coordinator.setPreferredRate(selectedRate)
            isPlaying = true
            if atEnd {
                if usingRemux {
                    startStream(forceRemux: true, startAt: 0, refreshTicket: false, autoPlay: true)
                } else {
                    currentTime = 0
                    _ = coordinator.seek(to: 0, exact: false, shouldResume: true)
                    streamGeneration = coordinator.streamGeneration
                }
            } else {
                coordinator.play()
                streamGeneration = coordinator.streamGeneration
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
            // Debounce emergency Remux fallback seeks (150ms) and fence off old stream callbacks to prevent FFmpeg storms
            remuxSeekDebounceTask?.cancel()
            streamLoadTask?.cancel()
            let gen = coordinator.prepareForStreamSwitch()
            streamGeneration = gen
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
            coordinator.setPreferredRate(selectedRate)
            _ = coordinator.seek(to: clamped, exact: false, shouldResume: isPlaying)
            streamGeneration = coordinator.streamGeneration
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
        // Apple Photos requires MP4/MOV; use remux export only when the original container needs remuxing and FFmpeg is available.
        let needsRemuxForPhotos = usingRemux || (target.media.needsRemux && tg.status?.ffmpegAvailable != false)
        guard let request = tg.authorizedMediaDownloadRequest(
            chatId: target.chatId,
            messageId: target.messageId,
            forceRemux: needsRemuxForPhotos,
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
