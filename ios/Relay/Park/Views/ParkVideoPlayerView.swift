import AetherEngine
import AVFoundation
import AVKit
import Foundation
import SwiftUI
import UIKit

/// Short-lived snapshot of pre-resolved Park video streams passed from `ParkWorkDetailView`
/// so opening the player skips redundant JS/network resolution and adopts prewarmed bytes.
struct ParkPreResolvedVideoStreams: Sendable {
    let episodeId: String
    let streams: [ParkVideoStream]
    let webTarget: ParkWebVideoTarget?
    let resolvedAt: Date

    func isFresh(now: Date = Date(), maxAge: TimeInterval = 90) -> Bool {
        now.timeIntervalSince(resolvedAt) < maxAge
    }
}

/// Shared Park playback header builder & direct-stream prewarm helper so `ParkWorkDetailView`
/// and `ParkVideoPlayerView` supply identical HTTP headers (required by `AetherEngine.prewarm`).
enum ParkVideoStreamHeaders {
    nonisolated static func isHLSStream(_ stream: ParkVideoStream, url: URL) -> Bool {
        stream.format.lowercased() == "hls" || ParkHLSPlaylistRewriter.looksLikeHLSURL(url)
    }

    @MainActor
    static func build(
        for stream: ParkVideoStream,
        url: URL,
        sourceKey: String
    ) async -> [String: String] {
        var headers: [String: String] = [:]
        let mf = ParkJSRuntime.shared.cachedManifest(for: sourceKey)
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
            headers["User-Agent"] = await ParkNetwork.shared.effectiveUserAgent(for: sourceKey)
        }
        if !headers.keys.contains(where: { $0.caseInsensitiveCompare("cookie") == .orderedSame }),
           let cookie = await ParkNetwork.shared.cookieHeaderString(for: sourceKey, url: url) {
            headers["Cookie"] = cookie
        }
        return headers
    }

    /// Lightweight non-blocking head prewarm for a known direct (non-HLS) Park stream.
    /// Validates public URL security first and never touches `ParkHLSCacheProxy`.
    @MainActor
    static func prewarmDirectStreamIfEligible(
        _ stream: ParkVideoStream,
        sourceKey: String
    ) async {
        guard let streamURL = URL(string: stream.url) else { return }
        guard !isHLSStream(stream, url: streamURL) else { return }
        guard (try? ParkNetworkSecurity.validatePublicURL(streamURL, sourceKey: sourceKey)) != nil else {
            return
        }
        guard !RelayAetherPlaybackCoordinator.isPrewarmed(url: streamURL) else { return }
        let headers = await build(for: stream, url: streamURL, sourceKey: sourceKey)
        guard !Task.isCancelled else { return }
        _ = await RelayAetherPlaybackCoordinator.prewarm(
            url: streamURL,
            httpHeaders: headers,
            byteBudget: RelayAetherLoadConfiguration.defaultPrewarmByteBudget
        )
    }
}

/// Tracks ownership of the single active `ParkHLSCacheProxy` session so PiP handoffs and
/// player switches never let a retiring player tear down a newly registered proxy session.
@MainActor
private enum ParkHLSProxySessionLease {
    private static var currentOwnerToken: UUID? = nil

    static var hasActiveLease: Bool {
        currentOwnerToken != nil
    }

    static func claim() -> UUID {
        let token = UUID()
        currentOwnerToken = token
        return token
    }

    static func releaseIfOwned(_ token: UUID?) {
        guard let token, currentOwnerToken == token else { return }
        currentOwnerToken = nil
        Task { await ParkHLSCacheProxy.shared.stopSession() }
    }

    static func stopSessionNow() {
        currentOwnerToken = nil
        Task { await ParkHLSCacheProxy.shared.stopSession() }
    }
}

struct ParkVideoPlayerView: View {
    private static let playbackRates: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]

    let workItem: ParkWorkItem
    let episodeId: String
    let episodeTitle: String
    var preResolvedStreams: ParkPreResolvedVideoStreams? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(ParkStore.self) private var parkStore

    @State private var coordinator: RelayAetherPlaybackCoordinator? = nil
    @State private var speedTracker = RelayLiveSpeedTracker()
    @State private var gestureState = RelayVideoGestureStateMachine(isControlsVisible: true)
    @State private var orientationLeaseId: UUID? = nil
    @State private var fillScreen = false
    @State private var frameExtractor: RelayAetherFrameExtractorAdapter? = nil
    @State private var proxyLeaseToken: UUID? = nil
    @State private var isCurrentStreamProxied = false

    @State private var streams: [ParkVideoStream] = []
    @State private var activeStreamIndex: Int = 0
    @State private var webVideoFallback: ParkWebVideoTarget?
    @State private var isResolving = true
    @State private var errorMessage: String?
    @State private var usedPreResolvedStreams = false
    @State private var hasRetriedFreshAfterPreResolve = false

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

    private var activeVideoGravity: AVLayerVideoGravity {
        fillScreen ? .resizeAspectFill : .resizeAspect
    }

    private var activeFormattedSpeed: String? {
        speedTracker.formattedSpeed ?? coordinator?.formattedLiveSpeed
    }

    private var displayedBoostRate: Float {
        let rawBoost = gestureState.activeBoostRate ?? RelayVideoGestureStateMachine.boostRate(for: playbackRate)
        return min(rawBoost, coordinator?.maxSupportedRate ?? rawBoost)
    }

    private var currentStreamLabel: String {
        streams.indices.contains(activeStreamIndex) ? streams[activeStreamIndex].label : "画质"
    }

    private var displayedBottomTime: Double {
        if isScrubbing { return scrubPreviewSeconds }
        if let preview = gestureSeekPreview { return preview }
        return currentSeconds
    }

    private var formattedDurationLabel: String {
        let currentLabel = ParkWorkItem.formatDuration(Int(displayedBottomTime))
        let totalLabel = durationSeconds > 0 ? ParkWorkItem.formatDuration(Int(durationSeconds)) : "直播/未知"
        return "\(currentLabel) / \(totalLabel)"
    }

    private var bufferingStatusText: String {
        if isResolving {
            return "正在解析高清片源…"
        }
        if let speedText = activeFormattedSpeed {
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
        .statusBarHidden(!(showControls || errorMessage != nil) && webVideoFallback == nil)
        .onAppear {
            handleOnAppear()
        }
        .onChange(of: scenePhase) { _, newPhase in
            handleScenePhaseChange(newPhase)
        }
        .onDisappear {
            handleOnDisappear()
        }
        .task {
            await resolveAndStart(forceFresh: false)
        }
    }

    // MARK: - Lifecycle Handlers

    private func handleOnAppear() {
        isDismissed = false
        if orientationLeaseId == nil {
            orientationLeaseId = RelayOrientationLock.unlockForPlayer()
        }
        gestureState.setControlsVisible(showControls)
        let activeCoordinator = ensureCoordinator()
        activeCoordinator.bindSpeedTracker(speedTracker)
        wireCoordinatorCallbacks(activeCoordinator)
        syncSpeedTrackerState()
        scheduleAutoHideControls()
    }

    private func handleScenePhaseChange(_ newPhase: ScenePhase) {
        if newPhase == .active, !isDismissed, webVideoFallback == nil {
            coordinator?.restoreForegroundVideoIfNeeded()
        }
    }

    private func handleOnDisappear() {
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

        let extractorToShutdown = frameExtractor
        frameExtractor = nil
        if let extractorToShutdown {
            Task { await extractorToShutdown.shutdown() }
        }

        if let activeCoordinator = coordinator {
            if activeCoordinator.isPiPActive {
                let detachedLease = proxyLeaseToken
                let wasProxied = isCurrentStreamProxied
                proxyLeaseToken = nil
                let onPiPStopped: (@MainActor () -> Void)?
                if wasProxied {
                    onPiPStopped = {
                        ParkHLSProxySessionLease.releaseIfOwned(detachedLease)
                    }
                } else {
                    onPiPStopped = nil
                }
                activeCoordinator.detachForPiP(onStopped: onPiPStopped)
            } else {
                let ownedLease = proxyLeaseToken
                activeCoordinator.stop()
                coordinator = nil
                proxyLeaseToken = nil
                isCurrentStreamProxied = false
                ParkHLSProxySessionLease.releaseIfOwned(ownedLease)
            }
        } else {
            let ownedLease = proxyLeaseToken
            proxyLeaseToken = nil
            isCurrentStreamProxied = false
            ParkHLSProxySessionLease.releaseIfOwned(ownedLease)
        }

        if let leaseId = orientationLeaseId {
            RelayOrientationLock.restorePortrait(leaseId: leaseId)
            orientationLeaseId = nil
        }
    }

    @discardableResult
    private func ensureCoordinator() -> RelayAetherPlaybackCoordinator {
        if let existing = coordinator {
            return existing
        }
        let fresh = RelayAetherPlaybackCoordinator(
            recoveryPolicy: RelayStreamRecoveryPolicy(
                maxReconnectAttempts: 1,
                reconnectDelays: [0.6],
                stallWatchdogTimeout: 10.0
            )
        )
        coordinator = fresh
        return fresh
    }

    // MARK: - Player Body & Overlays

    private var nativePlayerBody: some View {
        GeometryReader { geo in
            ZStack {
                if let coordinator {
                    RelayAetherPlayerSurface(
                        coordinator: coordinator,
                        videoGravity: activeVideoGravity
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
                        dismissPlayer()
                    },
                    excludedTopHeight: (showControls || errorMessage != nil) ? (geo.safeAreaInsets.top + topControlsHeight) : 0,
                    excludedBottomHeight: (showControls || errorMessage != nil) ? (geo.safeAreaInsets.bottom + bottomControlsHeight) : 0
                )
                .ignoresSafeArea()

                topStatusOverlay
                centerStatusOverlay

                if showControls || errorMessage != nil {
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
    private var centerStatusOverlay: some View {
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
                        retryResolve()
                    }
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(ParkTheme.tint, in: Capsule())

                    if let hp = ParkJSRuntime.shared.cachedManifest(for: workItem.sourceKey)?.homepage {
                        Button("改用内置网页播放") {
                            switchToWebFallback(ParkWebVideoTarget(dict: ["url": hp]))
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
    }

    private var topStatusOverlay: some View {
        VStack {
            if gestureState.isLongPressSpeeding {
                RelayLongPressSpeedBadge(rate: displayedBoostRate)
                    .padding(.top, showControls ? 64 : 18)
                    .transition(.opacity)
            } else if isBuffering,
                      !isResolving,
                      errorMessage == nil,
                      let speedText = activeFormattedSpeed {
                RelayBufferingSpeedPill(speedText: speedText)
                    .padding(.top, showControls ? 64 : 18)
                    .transition(.opacity)
            }
            Spacer()
        }
        .allowsHitTesting(false)
    }

    private var topControls: some View {
        HStack(spacing: 8) {
            Button {
                dismissPlayer()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.black.opacity(0.55), in: Circle())
            }
            .accessibilityLabel("关闭播放器")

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

            Spacer(minLength: 4)

            // Quality / Line Selector
            if streams.count > 1 {
                Menu {
                    ForEach(Array(streams.enumerated()), id: \.element.id) { idx, st in
                        Button {
                            _ = switchToStream(index: idx, keepPosition: true)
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
                    Text(currentStreamLabel)
                        .font(.system(size: 12.5, weight: .bold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.6), in: Capsule())
                }
            }

            // Playback Rate
            Menu {
                ForEach(Self.playbackRates, id: \.self) { rate in
                    Button {
                        selectPlaybackRate(rate)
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
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.6), in: Capsule())
            }

            if AVPictureInPictureController.isPictureInPictureSupported() {
                Button {
                    coordinator?.togglePiP()
                } label: {
                    Image(systemName: "pip.enter")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(.black.opacity(0.55), in: Circle())
                }
                .disabled(coordinator == nil || errorMessage != nil || isResolving)
                .accessibilityLabel("画中画")
            }

            Button {
                toggleFillScreen()
            } label: {
                Image(systemName: fillScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.black.opacity(0.55), in: Circle())
            }
            .accessibilityLabel(fillScreen ? "适应画面" : "铺满屏幕")

            Button {
                Haptics.tap()
                RelayOrientationLock.toggleLandscape()
            } label: {
                Image(systemName: "rotate.right")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.black.opacity(0.55), in: Circle())
            }
            .accessibilityLabel("横竖屏切换")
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
        VStack(spacing: 8) {
            RelayMediaScrubBar(
                currentTime: gestureSeekPreview ?? currentSeconds,
                duration: durationSeconds,
                bufferedTime: bufferedSeconds > 0 ? bufferedSeconds : nil,
                tintColor: ParkTheme.tint,
                videoAsset: nil,
                enableFramePreview: true,
                frameExtractor: frameExtractor,
                onScrubStateChanged: { active in
                    handleScrubStateChanged(active)
                },
                onScrubPositionChanged: { previewSec in
                    scrubPreviewSeconds = previewSec
                },
                onSeekCommitted: { committedSec in
                    handleSeekCommitted(committedSec)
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

                Text(formattedDurationLabel)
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
                    bottomControlsHeight = newHeight
                }
            }
        )
    }

    // MARK: - Control Actions & Gesture Handlers

    private func retryResolve() {
        Task { @MainActor in
            await resolveAndStart(forceFresh: true)
        }
    }

    private func selectPlaybackRate(_ rate: Float) {
        playbackRate = rate
        coordinator?.setPreferredRate(rate)
        gestureState.updateSelectedRate(rate)
        scheduleAutoHideControls()
    }

    private func toggleFillScreen() {
        fillScreen.toggle()
        coordinator?.videoGravity = activeVideoGravity
        Haptics.selection()
        scheduleAutoHideControls()
    }

    private func handleScrubStateChanged(_ active: Bool) {
        if active {
            isScrubbing = true
            scrubPreviewSeconds = currentSeconds
            controlsHideTask?.cancel()
            recoveryTask?.cancel()
            recoveryTask = nil
            coordinator?.beginScrub()
        } else {
            isScrubbing = false
            coordinator?.endScrubWithoutSeek()
            coordinator?.releaseScrubPreviewDecoders()
            if showControls {
                scheduleAutoHideControls()
            }
        }
    }

    private func handleSeekCommitted(_ committedSec: Double) {
        isScrubbing = false
        scrubPreviewSeconds = committedSec
        coordinator?.releaseScrubPreviewDecoders()
        performSeek(to: committedSec)
    }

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
        if active {
            let action = gestureState.activateLongPressBoost(isPlaying: isPlaying, selectedRate: playbackRate)
            if case .startLongPressBoost(let boostRate) = action {
                Haptics.tap(.light)
                coordinator?.beginTemporaryBoost(rate: boostRate)
            }
        } else {
            cancelLongPressBoostIfNeeded()
        }
    }

    private func cancelLongPressBoostIfNeeded() {
        let action = gestureState.cancelPress()
        if case .endLongPressBoost(let restoreRate, _) = action {
            coordinator?.setPreferredRate(restoreRate)
            coordinator?.endTemporaryBoost(restorePlaying: isPlaying)
        }
    }

    private func handleHorizontalPanChanged(_ translationX: CGFloat) {
        guard !gestureState.isLongPressSpeeding, durationSeconds > 0 else { return }
        if panSeekOriginSeconds == nil {
            panSeekOriginSeconds = currentSeconds
            controlsHideTask?.cancel()
            recoveryTask?.cancel()
            recoveryTask = nil
            coordinator?.beginScrub()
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
            coordinator?.endScrubWithoutSeek()
            if showControls {
                scheduleAutoHideControls()
            }
        }
    }

    private func togglePlayPause() {
        Haptics.tap()
        guard let coordinator else { return }
        if isPlaying {
            recoveryTask?.cancel()
            recoveryTask = nil
            cancelLongPressBoostIfNeeded()
            coordinator.pause()
            isPlaying = false
            controlsHideTask?.cancel()
        } else {
            coordinator.setPreferredRate(playbackRate)
            coordinator.play()
            isPlaying = true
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
        _ = coordinator?.seek(
            to: clamped,
            exact: false,
            shouldResume: isPlaying
        )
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

    private func dismissPlayer() {
        Haptics.tap()
        dismiss()
    }

    private func syncSpeedTrackerState() {
        let shouldTrack = isBuffering && !isResolving && errorMessage == nil && webVideoFallback == nil
        speedTracker.setActive(shouldTrack)
    }

    private func switchToWebFallback(_ target: ParkWebVideoTarget?) {
        guard let target else { return }
        controlsHideTask?.cancel()
        controlsHideTask = nil
        streamSwitchTask?.cancel()
        streamSwitchTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        cancelLongPressBoostIfNeeded()
        speedTracker.stop()
        let extractorToShutdown = frameExtractor
        frameExtractor = nil
        if let extractorToShutdown {
            Task { await extractorToShutdown.shutdown() }
        }
        coordinator?.stop()
        RelayAetherPlaybackCoordinator.stopActivePiP()
        proxyLeaseToken = nil
        isCurrentStreamProxied = false
        ParkHLSProxySessionLease.stopSessionNow()
        webVideoFallback = target
    }

    // MARK: - Coordinator Wiring & Stream Resolution

    private func wireCoordinatorCallbacks(_ activeCoordinator: RelayAetherPlaybackCoordinator) {
        activeCoordinator.onTimeUpdate = { cur, dur, buffered in
            if !isScrubbing && gestureSeekPreview == nil {
                currentSeconds = cur
            }
            if dur > 0 {
                durationSeconds = dur
            }
            if buffered > 0 {
                bufferedSeconds = buffered
            }
        }
        activeCoordinator.onDurationChanged = { dur in
            if dur > 0 {
                durationSeconds = dur
            }
        }
        activeCoordinator.onBufferedTimeUpdate = { buffered in
            bufferedSeconds = buffered
        }
        activeCoordinator.onBufferingChanged = { waiting in
            isBuffering = waiting
            syncSpeedTrackerState()
        }
        activeCoordinator.onError = { msg, _ in
            handleStreamRecovery(reason: msg)
        }
        activeCoordinator.onStallTimeout = { _ in
            handleStreamRecovery(reason: "视频流缓冲超时，正在尝试切换线路…")
        }
        activeCoordinator.onPlaybackEnded = {
            isPlaying = false
            isBuffering = false
            cancelLongPressBoostIfNeeded()
            controlsHideTask?.cancel()
            gestureState.setControlsVisible(true)
            withAnimation(.easeInOut(duration: 0.2)) {
                showControls = true
            }
            syncSpeedTrackerState()
            savePlaybackProgress()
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
    }

    private func handleStreamRecovery(reason: String) {
        guard !isDismissed, !isResolving, webVideoFallback == nil else { return }
        let activeCoordinator = ensureCoordinator()
        guard !streams.isEmpty else {
            presentTerminalError(reason)
            return
        }

        recoveryTask?.cancel()
        recoveryTask = nil

        if let delay = activeCoordinator.consumeNextReconnectDelay(),
           streams.indices.contains(activeStreamIndex) {
            isBuffering = true
            errorMessage = nil
            syncSpeedTrackerState()
            let targetIndex = activeStreamIndex
            recoveryTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, !isDismissed else { return }
                _ = switchToStream(index: targetIndex, keepPosition: true, resetReconnectAttempts: false)
            }
            return
        }

        while let nextIdx = activeCoordinator.selectNextUntriedStream(
            currentIndex: activeStreamIndex,
            totalCount: streams.count
        ) {
            if switchToStream(index: nextIdx, keepPosition: true, resetReconnectAttempts: false) {
                return
            }
        }

        // If all pre-resolved streams failed (e.g. short-lived signed URL expired), re-resolve fresh once.
        if usedPreResolvedStreams && !hasRetriedFreshAfterPreResolve {
            hasRetriedFreshAfterPreResolve = true
            recoveryTask = Task { @MainActor in
                await resolveAndStart(forceFresh: true)
            }
            return
        }

        presentTerminalError(reason)
    }

    private func presentTerminalError(_ reason: String) {
        isBuffering = false
        errorMessage = reason
        controlsHideTask?.cancel()
        gestureState.setControlsVisible(true)
        withAnimation(.easeInOut(duration: 0.2)) {
            showControls = true
        }
        syncSpeedTrackerState()
    }

    private func resolveAndStart(forceFresh: Bool) async {
        let activeCoordinator = ensureCoordinator()
        activeCoordinator.bindSpeedTracker(speedTracker)
        wireCoordinatorCallbacks(activeCoordinator)

        isResolving = true
        errorMessage = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        activeCoordinator.resetRecoveryState()
        speedTracker.reset()
        syncSpeedTrackerState()

        do {
            let resolvedStreams: [ParkVideoStream]
            let webTarget: ParkWebVideoTarget?

            if !forceFresh,
               !usedPreResolvedStreams,
               let pre = preResolvedStreams,
               pre.episodeId == episodeId,
               pre.isFresh() {
                usedPreResolvedStreams = true
                resolvedStreams = pre.streams
                webTarget = pre.webTarget
            } else {
                usedPreResolvedStreams = false
                let fetched = try await parkStore.loadVideoStreams(
                    sourceKey: workItem.sourceKey,
                    workId: workItem.workId,
                    episodeId: episodeId
                )
                resolvedStreams = fetched.0
                webTarget = fetched.1
            }

            guard !Task.isCancelled, !isDismissed else { return }
            isResolving = false
            if let webTarget, resolvedStreams.isEmpty {
                switchToWebFallback(webTarget)
                return
            }
            streams = resolvedStreams
            let preferredIdx = resolvedStreams.firstIndex(where: { $0.preferred }) ?? 0
            if !switchToStream(index: preferredIdx, keepPosition: false) {
                handleStreamRecovery(reason: errorMessage ?? "视频流地址无效")
            }
        } catch {
            guard !Task.isCancelled, !isDismissed else { return }
            isResolving = false
            presentTerminalError(error.localizedDescription)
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

        let activeCoordinator = ensureCoordinator()
        activeCoordinator.markStreamTried(index)
        if resetReconnectAttempts {
            activeCoordinator.resetReconnectAttempts()
        }

        do {
            try ParkNetworkSecurity.validatePublicURL(streamURL, sourceKey: workItem.sourceKey)
        } catch {
            presentTerminalError(error.localizedDescription)
            return false
        }

        recoveryTask?.cancel()
        recoveryTask = nil
        cancelLongPressBoostIfNeeded()
        RelayAetherPlaybackCoordinator.stopActivePiPIfDifferent(from: activeCoordinator)
        _ = activeCoordinator.prepareForStreamSwitch()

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
        let resumeTarget: Double? = keepPosition
            ? (savedResume > 2 ? savedResume : nil)
            : (savedResume > 3 ? savedResume : nil)

        let selectedStream = streams[index]
        let desiredRate = playbackRate
        let sourceKey = workItem.sourceKey

        streamSwitchTask?.cancel()
        streamSwitchTask = Task { @MainActor in
            let headers = await ParkVideoStreamHeaders.build(
                for: selectedStream,
                url: streamURL,
                sourceKey: sourceKey
            )
            guard !Task.isCancelled, !isDismissed else { return }

            let isHLSStream = ParkVideoStreamHeaders.isHLSStream(selectedStream, url: streamURL)
            let leaseToken: UUID?
            if isHLSStream {
                leaseToken = ParkHLSProxySessionLease.claim()
                proxyLeaseToken = leaseToken
            } else {
                proxyLeaseToken = nil
                if ParkHLSProxySessionLease.hasActiveLease {
                    ParkHLSProxySessionLease.stopSessionNow()
                }
                leaseToken = nil
            }

            let isHLSHint: Bool? = isHLSStream ? true : nil
            let playbackURL = await ParkHLSCacheProxy.shared.registerStream(
                url: streamURL,
                headers: headers,
                sourceKey: sourceKey,
                isHLS: isHLSHint
            )
            guard !Task.isCancelled, !isDismissed else {
                ParkHLSProxySessionLease.releaseIfOwned(leaseToken)
                return
            }

            let isProxied = ParkHLSCacheProxy.isProxiedURL(playbackURL)
            if !isProxied {
                ParkHLSProxySessionLease.releaseIfOwned(leaseToken)
                if proxyLeaseToken == leaseToken {
                    proxyLeaseToken = nil
                }
            }
            isCurrentStreamProxied = isProxied

            let effectiveHeaders: [String: String] = isProxied ? [:] : headers
            let loadConfiguration: RelayAetherLoadConfiguration
            if isHLSStream || isProxied {
                loadConfiguration = .preset(.parkRemoteHLS, httpHeaders: effectiveHeaders, autoplay: true)
            } else {
                loadConfiguration = .preset(.parkDirectStream, httpHeaders: effectiveHeaders, autoplay: true)
            }

            let previousExtractor = frameExtractor
            let segmentResolver: RelayAetherFrameExtractorAdapter.LocalSegmentResolver?
            if isProxied {
                segmentResolver = { @Sendable (seconds: Double) async -> (url: URL, localOffset: Double)? in
                    ParkHLSCacheProxy.shared.cachedSegmentFileURL(atSeconds: seconds)
                }
            } else {
                segmentResolver = nil
            }
            let newExtractor = activeCoordinator.makeScrubFrameExtractor(
                cacheIdentifier: streamURL.absoluteString,
                localSegmentResolver: segmentResolver
            )
            frameExtractor = newExtractor
            if let previousExtractor {
                Task { await previousExtractor.shutdown() }
            }

            activeCoordinator.videoGravity = activeVideoGravity
            _ = activeCoordinator.load(
                url: playbackURL,
                startPosition: resumeTarget,
                configuration: loadConfiguration,
                playbackRate: desiredRate
            )
            isPlaying = true
            syncSpeedTrackerState()
            if showControls {
                scheduleAutoHideControls()
            }
        }
        return true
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
