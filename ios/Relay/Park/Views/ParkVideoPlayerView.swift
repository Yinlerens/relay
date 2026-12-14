import AVFoundation
import AVKit
import SwiftUI
import UIKit

@MainActor
private final class ParkAVPlayerCoordinator: NSObject, AVPictureInPictureControllerDelegate {
    let player = AVPlayer()
    var pipController: AVPictureInPictureController?
    var isPiPActive = false
    var preferredRate: Float = 1.0
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?

    var onTimeUpdate: ((Double, Double) -> Void)?
    var onBufferingChanged: ((Bool) -> Void)?
    var onStreamFailed: ((String) -> Void)?

    override init() {
        super.init()
        player.automaticallyWaitsToMinimizeStalling = true
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
        try? AVAudioSession.sharedInstance().setActive(true)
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
        cleanupObservers()

        let options: [String: Any] = headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": headers]
        let asset = AVURLAsset(url: url, options: options)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 25
        player.replaceCurrentItem(with: item)

        statusObservation = item.observe(\.status, options: [.new, .initial]) { [weak self] observed, _ in
            let st = observed.status
            let errDesc = observed.error?.localizedDescription
            Task { @MainActor in
                guard let self else { return }
                switch st {
                case .readyToPlay:
                    if resumeSeconds > 3 {
                        let target = CMTime(seconds: resumeSeconds, preferredTimescale: 600)
                        self.player.seek(to: target)
                    }
                    self.player.play()
                    if self.preferredRate != 1.0 {
                        self.player.rate = self.preferredRate
                    }
                case .failed:
                    self.onStreamFailed?(errDesc ?? "视频流加载失败")
                default:
                    break
                }
            }
        }

        timeControlObservation = player.observe(\.timeControlStatus, options: [.new, .initial]) { [weak self] p, _ in
            let waiting = (p.timeControlStatus == .waitingToPlayAtSpecifiedRate)
            Task { @MainActor in
                self?.onBufferingChanged?(waiting)
            }
        }

        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                let cur = time.seconds.isFinite ? max(0, time.seconds) : 0
                let durRaw = self.player.currentItem?.duration.seconds ?? 0
                let dur = (durRaw.isFinite && durRaw > 0) ? durRaw : 0
                self.onTimeUpdate?(cur, dur)
            }
        }
    }

    func seek(to seconds: Double) {
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func togglePiP() {
        guard let pip = pipController else { return }
        if pip.isPictureInPictureActive { pip.stopPictureInPicture() }
        else { pip.startPictureInPicture() }
    }

    func stop() {
        if let pip = pipController, pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        }
        isPiPActive = false
        player.pause()
        cleanupObservers()
        player.replaceCurrentItem(with: nil)
    }

    private func cleanupObservers() {
        statusObservation?.invalidate()
        statusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        if let obs = timeObserver {
            player.removeTimeObserver(obs)
            timeObserver = nil
        }
    }

    // MARK: - AVPictureInPictureControllerDelegate

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            self?.isPiPActive = true
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            self?.isPiPActive = false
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
    @State private var streams: [ParkVideoStream] = []
    @State private var activeStreamIndex: Int = 0
    @State private var webVideoFallback: ParkWebVideoTarget?
    @State private var isResolving = true
    @State private var errorMessage: String?

    @State private var isPlaying = true
    @State private var isBuffering = true
    @State private var currentSeconds: Double = 0
    @State private var durationSeconds: Double = 0
    @State private var isScrubbing = false
    @State private var scrubPreviewSeconds: Double = 0
    @State private var playbackRate: Float = 1.0
    @State private var isHolding2x = false
    @State private var showControls = true
    @State private var streamSwitchTask: Task<Void, Never>?
    @State private var isDismissed = false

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
            wireCoordinatorCallbacks()
        }
        .onDisappear {
            isDismissed = true
            streamSwitchTask?.cancel()
            streamSwitchTask = nil
            savePlaybackProgress()
            parkStore.flushPendingLibrarySaves()
            coordinator.stop()
            RelayOrientationLock.restorePortrait()
        }
        .task {
            await resolveAndStart()
        }
    }

    private var nativePlayerBody: some View {
        ZStack {
            RelayPlayerLayerView(
                player: coordinator.player,
                videoGravity: .resizeAspect,
                onLayerReady: { layer in
                    coordinator.attach(layer: layer)
                }
            )
            .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showControls.toggle()
                    }
                }
                .onLongPressGesture(minimumDuration: 0.35, pressing: { pressing in
                    if pressing {
                        isHolding2x = true
                        coordinator.player.rate = 2.0
                        Haptics.tap(.light)
                    } else if isHolding2x {
                        isHolding2x = false
                        if isPlaying { coordinator.player.rate = playbackRate }
                    }
                }, perform: {})
                .gesture(
                    DragGesture(minimumDistance: 24)
                        .onChanged { value in
                            guard abs(value.translation.width) > abs(value.translation.height), durationSeconds > 0 else { return }
                            if !isScrubbing {
                                isScrubbing = true
                                scrubPreviewSeconds = currentSeconds
                            }
                            let delta = Double(value.translation.width / 3.0)
                            scrubPreviewSeconds = min(max(0, currentSeconds + delta), durationSeconds)
                        }
                        .onEnded { _ in
                            if isScrubbing {
                                coordinator.seek(to: scrubPreviewSeconds)
                                currentSeconds = scrubPreviewSeconds
                                isScrubbing = false
                            }
                        }
                )

            if isHolding2x {
                VStack {
                    Text("2.0x 倍速播放中")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.68), in: Capsule())
                        .padding(.top, 54)
                    Spacer()
                }
            }

            if isResolving || isBuffering {
                VStack(spacing: 10) {
                    ProgressView().tint(.white).scaleEffect(1.2)
                    Text(isResolving ? "正在解析高清片源…" : "正在缓冲…")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.8))
                }
            }

            if let errorMessage {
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

    private var topControls: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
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
                        if isPlaying { coordinator.player.rate = rate }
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
    }

    private var bottomControls: some View {
        let displayTime = isScrubbing ? scrubPreviewSeconds : currentSeconds

        return VStack(spacing: 8) {
            if durationSeconds > 0 {
                Slider(
                    value: Binding(
                        get: { displayTime },
                        set: { newVal in
                            isScrubbing = true
                            scrubPreviewSeconds = newVal
                        }
                    ),
                    in: 0...max(1, durationSeconds),
                    onEditingChanged: { editing in
                        if !editing {
                            coordinator.seek(to: scrubPreviewSeconds)
                            currentSeconds = scrubPreviewSeconds
                            isScrubbing = false
                        }
                    }
                )
                .tint(ParkTheme.tint)
            }

            HStack(spacing: 18) {
                Button {
                    if isPlaying {
                        coordinator.player.pause()
                        isPlaying = false
                    } else {
                        coordinator.player.play()
                        coordinator.player.rate = playbackRate
                        isPlaying = true
                    }
                } label: {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 20, weight: .bold))
                }

                Button {
                    coordinator.seek(to: max(0, currentSeconds - 10))
                } label: {
                    Image(systemName: "gobackward.10")
                        .font(.system(size: 17))
                }

                Button {
                    coordinator.seek(to: currentSeconds + 15)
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
            LinearGradient(
                colors: [.clear, .black.opacity(0.82)],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    // MARK: - Stream Resolution & Header Injection

    private func wireCoordinatorCallbacks() {
        coordinator.onTimeUpdate = { cur, dur in
            if !isScrubbing { currentSeconds = cur }
            durationSeconds = dur
        }
        coordinator.onBufferingChanged = { waiting in
            isBuffering = waiting
        }
        coordinator.onStreamFailed = { msg in
            // Auto-failover to next mirror/quality stream if available (`SOURCE_API.md` line 481)
            if activeStreamIndex + 1 < streams.count {
                switchToStream(index: activeStreamIndex + 1, keepPosition: true)
            } else {
                isBuffering = false
                errorMessage = msg
            }
        }
    }

    private func resolveAndStart() async {
        isResolving = true
        errorMessage = nil
        do {
            let (resolvedStreams, webTarget) = try await parkStore.loadVideoStreams(
                sourceKey: workItem.sourceKey,
                workId: workItem.workId,
                episodeId: episodeId
            )
            isResolving = false
            if let webTarget, resolvedStreams.isEmpty {
                webVideoFallback = webTarget
                return
            }
            streams = resolvedStreams
            let preferredIdx = resolvedStreams.firstIndex(where: { $0.preferred }) ?? 0
            switchToStream(index: preferredIdx, keepPosition: false)
        } catch {
            isResolving = false
            isBuffering = false
            errorMessage = error.localizedDescription
        }
    }

    private func switchToStream(index: Int, keepPosition: Bool) {
        guard !isDismissed,
              streams.indices.contains(index),
              let streamURL = URL(string: streams[index].url) else { return }
        do {
            try ParkNetworkSecurity.validatePublicURL(streamURL, sourceKey: workItem.sourceKey)
        } catch {
            isBuffering = false
            errorMessage = error.localizedDescription
            return
        }

        activeStreamIndex = index
        errorMessage = nil
        isBuffering = true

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
        }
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
        if headers["User-Agent"] == nil && headers["user-agent"] == nil {
            headers["User-Agent"] = await ParkNetwork.shared.effectiveUserAgent(for: workItem.sourceKey)
        }
        if headers["Cookie"] == nil,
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
