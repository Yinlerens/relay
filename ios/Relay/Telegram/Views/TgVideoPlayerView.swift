import AVFoundation
import AVKit
import Photos
import SwiftUI
import UIKit

/// Global runtime flag consulted by `RelayAppDelegate` so only the fullscreen TG video player unlocks iPhone landscape.
@MainActor
enum TgOrientationLock {
    static var allowLandscape = false

    static func unlockForPlayer() {
        allowLandscape = true
        notifySystemRotation()
    }

    static func restorePortrait() {
        allowLandscape = false
        requestOrientation(.portrait)
        notifySystemRotation()
    }

    static func toggleLandscape() {
        guard let scene = activeWindowScene() else { return }
        let isLandscape = scene.interfaceOrientation.isLandscape
        requestOrientation(isLandscape ? .portrait : .landscapeRight)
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

// MARK: - Bare Metal AVPlayerLayer Host + Native PiP Controller

final class TgPlayerLayerUIView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

@MainActor
final class TgVideoPlayerCoordinator: NSObject, AVPictureInPictureControllerDelegate {
    let player = AVPlayer()
    var pipController: AVPictureInPictureController?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var bufferObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?

    var onTimeUpdate: ((Double, Double, Double) -> Void)?
    var onBufferingChanged: ((Bool) -> Void)?
    var onError: ((String) -> Void)?

    override init() {
        super.init()
        player.automaticallyWaitsToMinimizeStalling = true
        configureAudioSession()
    }

    private func configureAudioSession() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    func attachLayer(_ layer: AVPlayerLayer) {
        layer.player = player
        layer.videoGravity = .resizeAspect
        if pipController == nil && AVPictureInPictureController.isPictureInPictureSupported() {
            pipController = AVPictureInPictureController(playerLayer: layer)
            pipController?.delegate = self
            pipController?.canStartPictureInPictureAutomaticallyFromInline = true
        }
    }

    func load(url: URL, initialSeekSeconds: Double, isDirectRange: Bool) {
        cleanupItemObservers()

        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        // Buffer 30s smoothly on phone side while 140 server maintains +32MB 8-connection sliding window
        item.preferredForwardBufferDuration = 30
        player.replaceCurrentItem(with: item)

        statusObservation = item.observe(\.status, options: [.new, .initial]) { [weak self] observed, _ in
            let currentStatus = observed.status
            let errText = observed.error?.localizedDescription
            Task { @MainActor in
                guard let self else { return }
                switch currentStatus {
                case .readyToPlay:
                    if isDirectRange && initialSeekSeconds > 1.5 {
                        let target = CMTime(seconds: initialSeekSeconds, preferredTimescale: 600)
                        self.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                    }
                    self.player.play()
                case .failed:
                    self.onError?(errText ?? "视频流加载失败")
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

        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self, let currentItem = self.player.currentItem else { return }
                let cur = time.seconds.isFinite ? max(0, time.seconds) : 0
                let durRaw = currentItem.duration.seconds
                let dur = (durRaw.isFinite && durRaw > 0) ? durRaw : 0
                var bufferedEnd: Double = 0
                if let firstRange = currentItem.loadedTimeRanges.last?.timeRangeValue {
                    let end = CMTimeGetSeconds(firstRange.start) + CMTimeGetSeconds(firstRange.duration)
                    if end.isFinite { bufferedEnd = end }
                }
                self.onTimeUpdate?(cur, dur, bufferedEnd)
            }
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
        bufferObservation?.invalidate()
        bufferObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
    }

    func stop() {
        cleanupItemObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
}

private struct TgPlayerSurfaceRepresentable: UIViewRepresentable {
    let coordinator: TgVideoPlayerCoordinator
    let fillScreen: Bool

    func makeUIView(context: Context) -> TgPlayerLayerUIView {
        let view = TgPlayerLayerUIView()
        view.backgroundColor = .black
        coordinator.attachLayer(view.playerLayer)
        return view
    }

    func updateUIView(_ uiView: TgPlayerLayerUIView, context: Context) {
        uiView.playerLayer.videoGravity = fillScreen ? .resizeAspectFill : .resizeAspect
    }
}

// MARK: - Silky-Smooth Fullscreen Telegram Hardware Player

struct TgVideoPlayerView: View {
    let target: TgPlayingVideoTarget

    @Environment(TgStore.self) private var tg
    @Environment(\.dismiss) private var dismiss

    @State private var coordinator = TgVideoPlayerCoordinator()
    @State private var isPlaying = true
    @State private var isBuffering = true
    @State private var showControls = true
    @State private var fillScreen = false

    @State private var currentTime: Double = 0
    @State private var knownDuration: Double = 0
    @State private var bufferedTime: Double = 0
    /// For live zero-copy FFmpeg remux streams (`?start=offset`), tracks the base offset in seconds.
    @State private var remuxBaseOffset: Double = 0

    @State private var isScrubbing = false
    @State private var scrubTarget: Double = 0
    @State private var gestureSeekPreview: Double? = nil

    @State private var selectedRate: Float = 1.0
    @State private var isHoldFastForwarding = false
    @State private var errorMessage: String? = nil

    @State private var isDownloadingToPhotos = false
    @State private var downloadProgress: Double = 0
    @State private var controlsHideTask: Task<Void, Never>? = nil

    private var effectiveDuration: Double {
        max(knownDuration, target.media.duration ?? 0)
    }

    private var displayedCurrentTime: Double {
        if isScrubbing { return scrubTarget }
        if let preview = gestureSeekPreview { return preview }
        return target.media.needsRemux ? (remuxBaseOffset + currentTime) : currentTime
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TgPlayerSurfaceRepresentable(coordinator: coordinator, fillScreen: fillScreen)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    togglePlayPause()
                }
                .onTapGesture(count: 1) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showControls.toggle()
                    }
                    scheduleAutoHideControls()
                }
                .onLongPressGesture(minimumDuration: 0.32, pressing: { pressing in
                    if pressing {
                        if !isHoldFastForwarding && isPlaying {
                            isHoldFastForwarding = true
                            Haptics.selection()
                            coordinator.player.rate = 2.0
                        }
                    } else if isHoldFastForwarding {
                        isHoldFastForwarding = false
                        if isPlaying {
                            coordinator.player.rate = selectedRate
                        }
                    }
                }, perform: {})
                .gesture(
                    DragGesture(minimumDistance: 24)
                        .onChanged { value in
                            guard abs(value.translation.width) > abs(value.translation.height) else { return }
                            let dur = max(effectiveDuration, 60)
                            let delta = Double(value.translation.width / 320.0) * min(180.0, dur * 0.25)
                            let base = target.media.needsRemux ? (remuxBaseOffset + currentTime) : currentTime
                            gestureSeekPreview = min(max(0, base + delta), dur)
                        }
                        .onEnded { value in
                            if let dest = gestureSeekPreview {
                                gestureSeekPreview = nil
                                seek(to: dest)
                            } else if value.translation.height > 110 && abs(value.translation.width) < 60 {
                                closePlayer()
                            }
                        }
                )

            // Hold 2x speed pill
            if isHoldFastForwarding {
                VStack {
                    HStack(spacing: 6) {
                        Image(systemName: "forward.fill")
                        Text("2.0x 倍速播放中")
                    }
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(.black.opacity(0.68)))
                    .padding(.top, 52)
                    Spacer()
                }
                .transition(.opacity)
            }

            // Center buffering / gesture seek / error indicator
            if let preview = gestureSeekPreview {
                Text("\(TgFormatters.formatDuration(preview)) / \(TgFormatters.formatDuration(effectiveDuration))")
                    .font(.system(size: 20, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 14).fill(.black.opacity(0.72)))
            } else if let err = errorMessage {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(.yellow)
                    Text(err)
                        .font(.system(size: 14))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Button("重试（切换重封装流）") {
                        errorMessage = nil
                        startStream(forceRemux: true, startAt: displayedCurrentTime)
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(Capsule().fill(TgTheme.tint))
                }
            } else if isBuffering {
                VStack(spacing: 8) {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(1.25)
                    Text("140 多通道加速拉流中…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                }
                .padding(16)
                .background(RoundedRectangle(cornerRadius: 14).fill(.black.opacity(0.55)))
            }

            if showControls {
                controlsOverlay
                    .transition(.opacity)
            }
        }
        .statusBarHidden(!showControls)
        .onAppear {
            TgOrientationLock.unlockForPlayer()
            knownDuration = target.media.duration ?? 0
            coordinator.onTimeUpdate = { cur, dur, buf in
                currentTime = cur
                if dur > 0 && !target.media.needsRemux {
                    knownDuration = dur
                }
                bufferedTime = target.media.needsRemux ? (remuxBaseOffset + buf) : buf
            }
            coordinator.onBufferingChanged = { waiting in
                isBuffering = waiting
            }
            coordinator.onError = { msg in
                isBuffering = false
                errorMessage = msg
            }
            let saved = tg.savedPosition(chatId: target.chatId, messageId: target.messageId)
            startStream(forceRemux: target.media.needsRemux, startAt: saved)
            scheduleAutoHideControls()
        }
        .onDisappear {
            controlsHideTask?.cancel()
            tg.savePlaybackPosition(
                chatId: target.chatId,
                messageId: target.messageId,
                seconds: displayedCurrentTime,
                duration: effectiveDuration
            )
            coordinator.stop()
            TgOrientationLock.restorePortrait()
        }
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
                        coordinator.togglePiP()
                    } label: {
                        Image(systemName: "pip.enter")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(.black.opacity(0.52)))
                    }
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
                    TgOrientationLock.toggleLandscape()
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

            Spacer()

            // Center transport buttons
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

            Spacer()

            // Bottom scrub bar & tools
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    Text(TgFormatters.formatDuration(displayedCurrentTime))
                        .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white)

                    Slider(
                        value: Binding(
                            get: { min(displayedCurrentTime, max(effectiveDuration, 1)) },
                            set: { newVal in
                                isScrubbing = true
                                scrubTarget = newVal
                            }
                        ),
                        in: 0...max(effectiveDuration, max(displayedCurrentTime + 1, 1)),
                        onEditingChanged: { editing in
                            if editing {
                                controlsHideTask?.cancel()
                            } else {
                                let dest = scrubTarget
                                isScrubbing = false
                                seek(to: dest)
                                scheduleAutoHideControls()
                            }
                        }
                    )
                    .tint(TgTheme.tint)

                    Text(TgFormatters.formatDuration(effectiveDuration))
                        .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.82))
                }

                HStack {
                    if bufferedTime > displayedCurrentTime + 1 {
                        Text("已超前缓冲 +\(Int(bufferedTime - displayedCurrentTime))s")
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
                                if isPlaying { coordinator.player.rate = rate }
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
                        Task { await saveVideoToPhotoLibrary() }
                    } label: {
                        HStack(spacing: 5) {
                            if isDownloadingToPhotos {
                                ProgressView().tint(.white).controlSize(.mini)
                                Text("\(Int(downloadProgress * 100))%")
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
                    .disabled(isDownloadingToPhotos)
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 18)
            .background(
                LinearGradient(
                    colors: [.clear, .black.opacity(0.75)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
    }

    // MARK: - Playback & Seek Actions

    private func startStream(forceRemux: Bool, startAt: Double) {
        isBuffering = true
        errorMessage = nil
        if forceRemux {
            remuxBaseOffset = max(0, startAt)
            guard let url = tg.remuxStreamURL(
                chatId: target.chatId,
                messageId: target.messageId,
                startSeconds: remuxBaseOffset
            ) else {
                errorMessage = "未配置服务端地址"
                return
            }
            coordinator.load(url: url, initialSeekSeconds: 0, isDirectRange: false)
        } else {
            remuxBaseOffset = 0
            guard let url = tg.directStreamURL(chatId: target.chatId, messageId: target.messageId) else {
                errorMessage = "未配置服务端地址"
                return
            }
            coordinator.load(url: url, initialSeekSeconds: startAt, isDirectRange: true)
        }
        isPlaying = true
    }

    private func togglePlayPause() {
        Haptics.tap()
        if isPlaying {
            coordinator.player.pause()
            isPlaying = false
        } else {
            coordinator.player.playImmediately(atRate: selectedRate)
            isPlaying = true
        }
        scheduleAutoHideControls()
    }

    private func seek(to seconds: Double) {
        let clamped = max(0, seconds)
        if target.media.needsRemux {
            // Instant FFmpeg -ss Range jump on 140 server
            startStream(forceRemux: true, startAt: clamped)
        } else {
            isBuffering = true
            let cm = CMTime(seconds: clamped, preferredTimescale: 600)
            coordinator.player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                Task { @MainActor in
                    if isPlaying {
                        coordinator.player.rate = selectedRate
                    }
                }
            }
        }
    }

    private func scheduleAutoHideControls() {
        controlsHideTask?.cancel()
        guard isPlaying else { return }
        controlsHideTask = Task {
            try? await Task.sleep(for: .seconds(3.8))
            guard !Task.isCancelled, isPlaying, !isScrubbing else { return }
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
        guard let url = target.media.needsRemux
            ? tg.remuxStreamURL(chatId: target.chatId, messageId: target.messageId, startSeconds: 0)
            : tg.directStreamURL(chatId: target.chatId, messageId: target.messageId) else { return }

        isDownloadingToPhotos = true
        downloadProgress = 0.05
        defer { isDownloadingToPhotos = false }

        do {
            let (asyncBytes, response) = try await URLSession.shared.bytes(from: url)
            let expected = max(Double(response.expectedContentLength), target.media.fileSize ?? 0)
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("relay_tg_\(target.chatId)_\(target.messageId).mp4")
            try? FileManager.default.removeItem(at: tempURL)
            FileManager.default.createFile(atPath: tempURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: tempURL)

            var received: Double = 0
            var chunkBuffer = Data()
            chunkBuffer.reserveCapacity(256 * 1024)

            for try await byte in asyncBytes {
                chunkBuffer.append(byte)
                if chunkBuffer.count >= 256 * 1024 {
                    try handle.write(contentsOf: chunkBuffer)
                    received += Double(chunkBuffer.count)
                    chunkBuffer.removeAll(keepingCapacity: true)
                    if expected > 0 {
                        downloadProgress = min(0.98, received / expected)
                    }
                }
            }
            if !chunkBuffer.isEmpty {
                try handle.write(contentsOf: chunkBuffer)
            }
            try handle.close()

            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                try? FileManager.default.removeItem(at: tempURL)
                tg.onBanner("请在系统设置中允许 Relay 保存视频到相册", true)
                return
            }

            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: tempURL)
            }
            try? FileManager.default.removeItem(at: tempURL)
            Haptics.success()
            tg.onBanner("原画视频已保存到系统相册", false)
        } catch {
            tg.onBanner("保存失败：\(error.localizedDescription)", true)
        }
    }
}
