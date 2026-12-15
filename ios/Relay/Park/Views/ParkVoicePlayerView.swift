import AVFoundation
import MediaPlayer
import Observation
import os
import SwiftUI

private final class ParkVoiceRedirectGuardDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url,
              (try? ParkNetworkSecurity.validatePublicURL(nextURL)) != nil else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

private struct ParkRemoteCommandRegistration: @unchecked Sendable {
    let kind: String
    let command: MPRemoteCommand
    let token: Any
}

@MainActor
@Observable
final class ParkVoiceAudioEngine {
    var isPlaying = false
    var isBuffering = false
    var currentSeconds: Double = 0
    var durationSeconds: Double = 0
    var currentTrack: ParkVoiceNode?
    var cues: [ParkSubtitleCue] = []
    var activeCueId: Int?
    var errorMessage: String?

    private(set) var seekStabilizer = RelaySeekStabilizer()

    private let player = AVPlayer()
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var playlist: [ParkVoiceNode] = []
    private var onNextTrackCallback: ((ParkVoiceNode) -> Void)?
    private var currentWorkTitle: String = ""
    private var currentTrackTitle: String = ""
    @ObservationIgnored private let remoteCommandRegistrations = OSAllocatedUnfairLock(initialState: [ParkRemoteCommandRegistration]())

    var isRemoteChangePlaybackPositionRegistered: Bool {
        remoteCommandRegistrations.withLock { regs in
            regs.contains(where: { $0.kind == "changePlaybackPosition" })
        }
    }

    var registeredRemoteCommandCount: Int {
        remoteCommandRegistrations.withLock { $0.count }
    }

    init() {
        configureAudioSessionAndRemoteCommands()
    }

    deinit {
        let remaining = remoteCommandRegistrations.withLock { regs -> [ParkRemoteCommandRegistration] in
            let snapshot = regs
            regs.removeAll()
            return snapshot
        }
        if !remaining.isEmpty {
            Task { @MainActor in
                for reg in remaining {
                    reg.command.removeTarget(reg.token)
                }
            }
        }
    }

    private func configureAudioSessionAndRemoteCommands() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.allowAirPlay, .allowBluetoothA2DP])
        try? AVAudioSession.sharedInstance().setActive(true)

        guard remoteCommandRegistrations.withLock({ $0.isEmpty }) else { return }

        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        center.changePlaybackPositionCommand.isEnabled = true

        let playToken = center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }
        let pauseToken = center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        let nextToken = center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skipTrack(delta: 1) }
            return .success
        }
        let prevToken = center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skipTrack(delta: -1) }
            return .success
        }
        let scrubToken = center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let targetPosition = positionEvent.positionTime
            Task { @MainActor in
                self?.handleRemotePlaybackPositionChange(targetPosition)
            }
            return .success
        }

        let registrations = [
            ParkRemoteCommandRegistration(kind: "play", command: center.playCommand, token: playToken),
            ParkRemoteCommandRegistration(kind: "pause", command: center.pauseCommand, token: pauseToken),
            ParkRemoteCommandRegistration(kind: "next", command: center.nextTrackCommand, token: nextToken),
            ParkRemoteCommandRegistration(kind: "previous", command: center.previousTrackCommand, token: prevToken),
            ParkRemoteCommandRegistration(kind: "changePlaybackPosition", command: center.changePlaybackPositionCommand, token: scrubToken),
        ]
        remoteCommandRegistrations.withLock { $0 = registrations }
    }

    private func teardownRemoteCommands() {
        let existing = remoteCommandRegistrations.withLock { regs -> [ParkRemoteCommandRegistration] in
            let snapshot = regs
            regs.removeAll()
            return snapshot
        }
        for reg in existing {
            reg.command.removeTarget(reg.token)
        }
    }

    nonisolated static func matchingCue(in cues: [ParkSubtitleCue], at seconds: Double) -> ParkSubtitleCue? {
        let safe = seconds.isFinite ? max(0, seconds) : 0
        return cues.last(where: { safe >= $0.startTime && safe <= $0.endTime + 0.5 })
    }

    func subtitleText(at seconds: Double) -> String? {
        Self.matchingCue(in: cues, at: seconds)?.text
    }

    func play(
        track: ParkVoiceNode,
        streamURL: URL,
        headers: [String: String],
        workTitle: String,
        siblings: [ParkVoiceNode],
        subtitleCues: [ParkSubtitleCue],
        onSwitchTrack: @escaping (ParkVoiceNode) -> Void
    ) {
        cleanup()
        seekStabilizer.reset()
        configureAudioSessionAndRemoteCommands()
        currentTrack = track
        currentWorkTitle = workTitle
        currentTrackTitle = track.name
        playlist = siblings.filter(\.isPlayable)
        cues = subtitleCues
        activeCueId = nil
        currentSeconds = 0
        durationSeconds = 0
        errorMessage = nil
        isBuffering = true
        onNextTrackCallback = onSwitchTrack

        let options: [String: Any] = headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": headers]
        let asset = AVURLAsset(url: streamURL, options: options)
        let item = AVPlayerItem(asset: asset)
        player.replaceCurrentItem(with: item)
        player.play()
        isPlaying = true

        updateNowPlaying(workTitle: workTitle, trackTitle: track.name)

        let interval = CMTime(seconds: 0.3, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                let cur = time.seconds.isFinite ? max(0, time.seconds) : 0
                let durRaw = self.player.currentItem?.duration.seconds ?? 0
                let dur = (durRaw.isFinite && durRaw > 0) ? durRaw : 0
                self.processTimeUpdate(seconds: cur, duration: dur)
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.skipTrack(delta: 1)
            }
        }
    }

    func resume() {
        player.play()
        isPlaying = true
        refreshNowPlayingElapsedIfActive()
    }

    func pause() {
        player.pause()
        isPlaying = false
        refreshNowPlayingElapsedIfActive()
    }

    func beginScrub() {
        seekStabilizer.beginScrub()
    }

    func endScrubWithoutSeek() {
        seekStabilizer.endScrubWithoutSeek()
    }

    func seek(to seconds: Double) {
        let raw = (seconds.isFinite && seconds > 0) ? seconds : 0
        let clamped = durationSeconds > 0 ? min(raw, durationSeconds) : raw
        let token = seekStabilizer.commitSeek(target: clamped)
        currentSeconds = clamped
        activeCueId = Self.matchingCue(in: cues, at: clamped)?.id
        refreshNowPlayingElapsedIfActive()

        player.currentItem?.cancelPendingSeeks()
        let targetTime = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self else { return }
                self.seekStabilizer.markSeekCompletion(token: token, finished: finished)
            }
        }
    }

    func handleRemotePlaybackPositionChange(_ positionTime: TimeInterval) {
        guard positionTime.isFinite else { return }
        seek(to: max(0, positionTime))
    }

    @discardableResult
    func processTimeUpdate(
        seconds cur: Double,
        duration dur: Double,
        now: TimeInterval = Date().timeIntervalSinceReferenceDate
    ) -> Bool {
        let safeDur = (dur.isFinite && dur > 0) ? dur : 0
        if safeDur > 0 {
            durationSeconds = safeDur
        }
        isBuffering = (player.timeControlStatus == .waitingToPlayAtSpecifiedRate)

        let safeCur = (cur.isFinite && cur > 0) ? cur : 0
        guard seekStabilizer.shouldAcceptTimeUpdate(safeCur, now: now) else {
            return false
        }

        currentSeconds = safeCur
        activeCueId = Self.matchingCue(in: cues, at: safeCur)?.id
        refreshNowPlayingElapsedIfActive()
        return true
    }

    func skipTrack(delta: Int) {
        guard let cur = currentTrack,
              let idx = playlist.firstIndex(where: { $0.id == cur.id }) else { return }
        let nextIdx = idx + delta
        guard playlist.indices.contains(nextIdx) else { return }
        onNextTrackCallback?(playlist[nextIdx])
    }

    func stopAll() {
        player.pause()
        isPlaying = false
        cleanup()
        seekStabilizer.reset()
        teardownRemoteCommands()
        onNextTrackCallback = nil
        currentWorkTitle = ""
        currentTrackTitle = ""
        player.replaceCurrentItem(with: nil)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func cleanup() {
        if let obs = timeObserver {
            player.removeTimeObserver(obs)
            timeObserver = nil
        }
        if let endObs = endObserver {
            NotificationCenter.default.removeObserver(endObs)
            endObserver = nil
        }
    }

    private func updateNowPlaying(workTitle: String, trackTitle: String) {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: trackTitle,
            MPMediaItemPropertyAlbumTitle: workTitle,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
    }

    private func refreshNowPlayingElapsedIfActive() {
        guard !currentTrackTitle.isEmpty || !currentWorkTitle.isEmpty else { return }
        refreshNowPlayingElapsed(workTitle: currentWorkTitle, trackTitle: currentTrackTitle)
    }

    private func refreshNowPlayingElapsed(workTitle: String, trackTitle: String) {
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyTitle] = trackTitle
        info[MPMediaItemPropertyAlbumTitle] = workTitle
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentSeconds
        if durationSeconds > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = durationSeconds
        }
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

struct ParkVoicePlayerView: View {
    let workDetail: ParkWorkDetail

    @Environment(\.dismiss) private var dismiss
    @Environment(ParkStore.self) private var parkStore

    @State private var engine = ParkVoiceAudioEngine()
    @State private var folderStack: [(id: String, name: String)] = []
    @State private var nodes: [ParkVoiceNode] = []
    @State private var isLoadingFolder = true
    @State private var folderError: String?
    @State private var scriptPreviewText: String?
    @State private var scriptPreviewTitle: String = ""
    @State private var videoNodeLaunch: ParkVideoLaunchContext?
    @State private var isScrubbing = false
    @State private var scrubSeconds: Double = 0
    @State private var audioLoadTask: Task<Void, Never>?

    private static let textFetchSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.timeoutIntervalForRequest = 18
        return URLSession(configuration: cfg, delegate: ParkVoiceRedirectGuardDelegate(), delegateQueue: nil)
    }()

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if engine.currentTrack != nil {
                    activePlayerHeader
                        .zIndex(2)
                    Divider().overlay(Palette.hairline)
                }

                // Breadcrumb Bar
                if folderStack.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(folderStack.enumerated()), id: \.offset) { idx, crumb in
                                let isCurrent = idx == folderStack.count - 1
                                if idx > 0 {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Palette.textTertiary)
                                        .fixedSize()
                                }
                                Button {
                                    navigateToCrumb(index: idx)
                                } label: {
                                    Text(crumb.name)
                                        .font(.system(size: 12.5, weight: isCurrent ? .semibold : .medium))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundStyle(isCurrent ? ParkTheme.tint : Palette.textSecondary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(isCurrent ? ParkTheme.wash : Palette.fieldFill, in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                    }
                    Divider().overlay(Palette.hairline)
                }

                // Directory & Subtitles Content
                if isLoadingFolder {
                    Spacer()
                    ProgressView("正在读取音声目录…")
                    Spacer()
                } else if let folderError {
                    Spacer()
                    VStack(spacing: 12) {
                        Text(folderError)
                            .font(.system(size: 13.5))
                            .foregroundStyle(Palette.textSecondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 24)
                        Button {
                            if let cur = folderStack.last {
                                Task { await loadFolder(id: cur.id) }
                            }
                        } label: {
                            Text("重试")
                                .font(.system(size: 13.5, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(ParkTheme.tint)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 8)
                                .background(ParkTheme.wash, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                } else {
                    List {
                        if !engine.cues.isEmpty {
                            Section("同步字幕 (\(engine.cues.count) 行 · 点击跳转)") {
                                ScrollViewReader { proxy in
                                    ScrollView {
                                        VStack(alignment: .leading, spacing: 8) {
                                            ForEach(engine.cues) { cue in
                                                let active = (engine.activeCueId == cue.id)
                                                Button {
                                                    engine.seek(to: cue.startTime)
                                                } label: {
                                                    Text(cue.text)
                                                        .font(.system(size: active ? 15 : 13.5, weight: active ? .bold : .regular))
                                                        .lineSpacing(2.5)
                                                        .foregroundStyle(active ? ParkTheme.tint : Palette.textSecondary)
                                                        .multilineTextAlignment(.leading)
                                                        .fixedSize(horizontal: false, vertical: true)
                                                        .frame(maxWidth: .infinity, alignment: .leading)
                                                        .padding(.horizontal, 10)
                                                        .padding(.vertical, 6)
                                                        .background(
                                                            active ? ParkTheme.wash : Color.clear,
                                                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                        )
                                                }
                                                .buttonStyle(.plain)
                                                .id(cue.id)
                                            }
                                        }
                                        .padding(.vertical, 6)
                                    }
                                    .frame(height: 180)
                                    .onChange(of: engine.activeCueId) { _, newId in
                                        if let newId {
                                            withAnimation(.easeOut(duration: 0.25)) {
                                                proxy.scrollTo(newId, anchor: .center)
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        Section("文件列表 (\(nodes.count))") {
                            ForEach(nodes) { node in
                                let isCurrent = engine.currentTrack?.id == node.id
                                Button {
                                    handleTap(node: node)
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: icon(for: node, isCurrent: isCurrent))
                                            .font(.system(size: 17, weight: .medium))
                                            .foregroundStyle(isCurrent ? ParkTheme.tint : nodeTint(for: node))
                                            .frame(width: 24)
                                            .fixedSize()

                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(node.name)
                                                .font(.system(size: 14, weight: isCurrent ? .bold : .regular))
                                                .foregroundStyle(isCurrent ? ParkTheme.tint : Palette.textPrimary)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)

                                            if !(node.duration ?? "").isEmpty || !(node.size ?? "").isEmpty {
                                                HStack(spacing: 8) {
                                                    if let dur = node.duration, !dur.isEmpty {
                                                        Text(dur)
                                                            .font(RelayFont.mono(11.5))
                                                            .foregroundStyle(Palette.textTertiary)
                                                            .lineLimit(1)
                                                            .fixedSize(horizontal: true, vertical: false)
                                                    }
                                                    if let sz = node.size, !sz.isEmpty {
                                                        Text(sz)
                                                            .font(RelayFont.mono(11.5))
                                                            .foregroundStyle(Palette.textTertiary)
                                                            .lineLimit(1)
                                                            .fixedSize(horizontal: true, vertical: false)
                                                    }
                                                }
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)

                                        if node.isDirectory {
                                            Image(systemName: "chevron.right")
                                                .font(.system(size: 12, weight: .semibold))
                                                .foregroundStyle(Palette.textTertiary)
                                                .fixedSize()
                                        }
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(workDetail.item.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("收起") {
                        dismiss()
                    }
                }
            }
            .sheet(
                isPresented: Binding(
                    get: { scriptPreviewText != nil },
                    set: { if !$0 { scriptPreviewText = nil } }
                )
            ) {
                NavigationStack {
                    ScrollView {
                        Text(scriptPreviewText ?? "")
                            .font(.system(size: 14.5))
                            .lineSpacing(6)
                            .padding(18)
                            .textSelection(.enabled)
                    }
                    .navigationTitle(scriptPreviewTitle)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("关闭") { scriptPreviewText = nil }
                        }
                    }
                }
            }
            .fullScreenCover(item: $videoNodeLaunch) { ctx in
                ParkVideoPlayerView(workItem: workDetail.item, episodeId: ctx.episodeId, episodeTitle: ctx.title)
            }
            .task {
                if folderStack.isEmpty {
                    let rootId = workDetail.voiceRoot?.id ?? "_"
                    let rootName = workDetail.voiceRoot?.name ?? "根目录"
                    folderStack = [(rootId, rootName)]
                    await loadFolder(id: rootId)
                }
            }
            .onDisappear {
                isScrubbing = false
                audioLoadTask?.cancel()
                audioLoadTask = nil
                engine.stopAll()
                parkStore.flushPendingLibrarySaves()
            }
        }
        .interactiveDismissDisabled(isScrubbing)
    }

    private var activePlayerHeader: some View {
        let displaySeconds = isScrubbing ? scrubSeconds : engine.currentSeconds

        return VStack(spacing: 12) {
            // Track artwork + title + status
            HStack(spacing: 12) {
                ParkBoundedCoverView(
                    urlString: workDetail.item.effectiveCover,
                    sourceKey: workDetail.item.sourceKey,
                    headers: parkStore.imageHeaders(for: workDetail.item.sourceKey),
                    decrypt: parkStore.imageDecrypt(for: workDetail.item.sourceKey),
                    blurred: parkStore.coverBlurEnabled || workDetail.item.coverBlurred,
                    fallbackSymbol: "headphones",
                    cornerRadius: 10
                )
                .frame(width: 48, height: 48)

                VStack(alignment: .leading, spacing: 3) {
                    Text(engine.currentTrack?.name ?? "")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(engine.isBuffering ? "正在缓冲音轨…" : "支持后台锁屏与灵动岛播控")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if engine.isBuffering {
                    ProgressView()
                        .controlSize(.small)
                        .fixedSize()
                }
            }

            // Progress bar + separated time labels (never squeezed against transport controls)
            VStack(spacing: 4) {
                RelayMediaScrubBar(
                    currentTime: engine.currentSeconds,
                    duration: engine.durationSeconds,
                    bufferedTime: nil,
                    tintColor: ParkTheme.tint,
                    videoAsset: nil,
                    enableFramePreview: false,
                    fallbackPoster: nil,
                    subtitlePreviewProvider: { previewSeconds in
                        engine.subtitleText(at: previewSeconds)
                    },
                    onScrubStateChanged: { active in
                        if active {
                            isScrubbing = true
                            scrubSeconds = engine.currentSeconds
                            engine.beginScrub()
                        } else {
                            isScrubbing = false
                            engine.endScrubWithoutSeek()
                        }
                    },
                    onScrubPositionChanged: { previewSec in
                        scrubSeconds = previewSec
                    },
                    onSeekCommitted: { committedSec in
                        isScrubbing = false
                        scrubSeconds = committedSec
                        engine.seek(to: committedSec)
                    }
                )

                HStack {
                    Text(ParkWorkItem.formatDuration(Int(displaySeconds)))
                        .font(RelayFont.mono(11.5))
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(Palette.textSecondary)
                    Spacer()
                    Text(ParkWorkItem.formatDuration(Int(engine.durationSeconds)))
                        .font(RelayFont.mono(11.5))
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(Palette.textSecondary)
                }
            }

            // Dedicated centered transport controls with generous touch targets
            HStack(spacing: 22) {
                Button { engine.skipTrack(delta: -1) } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("上一轨")

                Button { engine.seek(to: max(0, engine.currentSeconds - 15)) } label: {
                    Image(systemName: "gobackward.15")
                        .font(.system(size: 19, weight: .medium))
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("后退 15 秒")

                Button {
                    if engine.isPlaying { engine.pause() } else { engine.resume() }
                } label: {
                    Image(systemName: engine.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 42))
                        .foregroundStyle(ParkTheme.tint)
                        .frame(width: 48, height: 48)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(engine.isPlaying ? "暂停" : "播放")

                Button {
                    let target = engine.durationSeconds > 0
                        ? min(engine.durationSeconds, engine.currentSeconds + 15)
                        : engine.currentSeconds + 15
                    engine.seek(to: target)
                } label: {
                    Image(systemName: "goforward.15")
                        .font(.system(size: 19, weight: .medium))
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("前进 15 秒")

                Button { engine.skipTrack(delta: 1) } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("下一轨")
            }
            .foregroundStyle(Palette.textPrimary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(Palette.surface)
    }

    private func icon(for node: ParkVoiceNode, isCurrent: Bool) -> String {
        if isCurrent { return "waveform" }
        switch node.type {
        case "directory": return "folder.fill"
        case "audio": return "music.note"
        case "video": return "film"
        case "subtitle": return "captions.bubble"
        case "script": return "doc.text"
        case "image": return "photo"
        default: return "doc"
        }
    }

    private func nodeTint(for node: ParkVoiceNode) -> Color {
        switch node.type {
        case "directory": return ParkTheme.accentGold
        case "audio", "video": return ParkTheme.tint
        default: return Palette.textSecondary
        }
    }

    private func navigateToCrumb(index: Int) {
        guard folderStack.indices.contains(index) else { return }
        folderStack = Array(folderStack.prefix(index + 1))
        let target = folderStack[index]
        Task { await loadFolder(id: target.id) }
    }

    private func loadFolder(id: String) async {
        isLoadingFolder = true
        folderError = nil
        do {
            let res = try await parkStore.loadVoiceDirectory(
                sourceKey: workDetail.item.sourceKey,
                workId: workDetail.item.workId,
                directoryId: id,
                page: 1
            )
            nodes = res.items
        } catch {
            folderError = error.localizedDescription
        }
        isLoadingFolder = false
    }

    private func handleTap(node: ParkVoiceNode) {
        Haptics.selection()
        switch node.type {
        case "directory":
            folderStack.append((node.id, node.name))
            Task { await loadFolder(id: node.id) }
        case "audio":
            audioLoadTask?.cancel()
            audioLoadTask = Task { await startAudioTrack(node: node) }
        case "video":
            engine.pause()
            videoNodeLaunch = ParkVideoLaunchContext(episodeId: node.id, title: node.name)
        case "script", "subtitle":
            Task { await previewTextAttachment(node: node) }
        default:
            break
        }
    }

    private func startAudioTrack(node: ParkVoiceNode) async {
        do {
            let (streams, _) = try await parkStore.loadVideoStreams(
                sourceKey: workDetail.item.sourceKey,
                workId: workDetail.item.workId,
                episodeId: node.id
            )
            let streamURLString: String
            var headers: [String: String] = [:]
            if let first = streams.first {
                streamURLString = first.url
                headers = first.headers
            } else {
                streamURLString = try await parkStore.loadVoiceResourceURL(
                    sourceKey: workDetail.item.sourceKey,
                    workId: workDetail.item.workId,
                    nodeId: node.id
                )
            }
            guard let url = URL(string: streamURLString) else { return }
            try ParkNetworkSecurity.validatePublicURL(url, sourceKey: workDetail.item.sourceKey)
            if let hp = ParkJSRuntime.shared.cachedManifest(for: workDetail.item.sourceKey)?.homepage {
                if headers["Referer"] == nil { headers["Referer"] = hp }
            }
            headers["User-Agent"] = await ParkNetwork.shared.effectiveUserAgent(for: workDetail.item.sourceKey)

            // Auto-discover matching sibling LRC / VTT / SRT subtitle
            let cues = await loadMatchingSubtitleCues(for: node)
            guard !Task.isCancelled else { return }
            let currentSiblings = nodes

            engine.play(
                track: node,
                streamURL: url,
                headers: headers,
                workTitle: workDetail.item.title,
                siblings: currentSiblings,
                subtitleCues: cues
            ) { nextNode in
                audioLoadTask?.cancel()
                audioLoadTask = Task { await startAudioTrack(node: nextNode) }
            }

            parkStore.recordProgress(
                item: workDetail.item,
                chapterId: node.id,
                chapterTitle: node.name,
                progressValue: 0,
                progressLabel: node.name
            )
        } catch {
            parkStore.onBanner?("音轨加载失败：\(error.localizedDescription)", true)
        }
    }

    private func loadMatchingSubtitleCues(for track: ParkVoiceNode) async -> [ParkSubtitleCue] {
        // 1. Explicit `subtitleIds` or `voiceSubtitles`
        var candidateSubIds = track.subtitleIds
        if let extra = workDetail.voiceSubtitles[track.id] {
            candidateSubIds.append(contentsOf: extra)
        }

        // 2. Sibling file with matching stem (e.g. `track01.mp3` -> `track01.lrc` / `track01.mp3.vtt`)
        let trackStem = (track.name as NSString).deletingPathExtension.lowercased()
        for sibling in nodes where sibling.type == "subtitle" {
            let sibLower = sibling.name.lowercased()
            let sibStem = (sibling.name as NSString).deletingPathExtension.lowercased()
            if sibStem == trackStem || sibLower.hasPrefix(track.name.lowercased() + ".") || sibStem.hasPrefix(trackStem) {
                if !candidateSubIds.contains(sibling.id) {
                    candidateSubIds.append(sibling.id)
                }
            }
        }

        guard let firstSubId = candidateSubIds.first,
              let subURLStr = try? await parkStore.loadVoiceResourceURL(
                  sourceKey: workDetail.item.sourceKey,
                  workId: workDetail.item.workId,
                  nodeId: firstSubId
              ),
              let subURL = URL(string: subURLStr),
              (try? ParkNetworkSecurity.validatePublicURL(subURL, sourceKey: workDetail.item.sourceKey)) != nil else {
            return []
        }

        if let (data, _) = try? await Self.textFetchSession.data(from: subURL) {
            let text = ParkNetwork.decodeHTTPText(data: data, response: nil)
            return ParkSubtitleParser.parse(text)
        }
        return []
    }

    private func previewTextAttachment(node: ParkVoiceNode) async {
        guard let urlStr = try? await parkStore.loadVoiceResourceURL(
            sourceKey: workDetail.item.sourceKey,
            workId: workDetail.item.workId,
            nodeId: node.id
        ),
        let url = URL(string: urlStr),
        (try? ParkNetworkSecurity.validatePublicURL(url, sourceKey: workDetail.item.sourceKey)) != nil,
        let (data, _) = try? await Self.textFetchSession.data(from: url) else {
            parkStore.onBanner?("读取台本失败", true)
            return
        }
        scriptPreviewTitle = node.name
        scriptPreviewText = ParkNetwork.decodeHTTPText(data: data, response: nil)
    }
}
