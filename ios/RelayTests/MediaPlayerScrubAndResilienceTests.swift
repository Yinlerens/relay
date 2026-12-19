import AVFoundation
import CoreVideo
import Foundation
import MediaPlayer
import os
import SwiftUI
import UIKit
import XCTest
@testable import Relay

// MARK: - Swift 6 Sendable URLProtocol Test Double

private final class MediaTestURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let handlerLock = OSAllocatedUnfairLock<Handler?>(initialState: nil)
    private let stoppedLock = OSAllocatedUnfairLock(initialState: false)

    static func setHandler(_ handler: Handler?) {
        handlerLock.withLock { $0 = handler }
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MediaTestURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handlerLock.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            guard !stoppedLock.withLock({ $0 }) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            guard !stoppedLock.withLock({ $0 }) else { return }
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        stoppedLock.withLock { $0 = true }
    }
}

// MARK: - @MainActor Test Helpers (Swift 6 Strict Concurrency Safe)

@MainActor
private final class ScrubTestRecorder {
    var states: [Bool] = []
    var positions: [Double] = []
    var commits: [Double] = []
    var snapshots: [RelayScrubPreviewSnapshot] = []
    var parkReportedTimes: [Double] = []
}

@MainActor
@Observable
private final class ScrubBarDynamicModel {
    var currentTime: Double = 20
    var duration: Double = 120
}

private struct ScrubBarDynamicHostView: View {
    let model: ScrubBarDynamicModel
    let recorder: ScrubTestRecorder

    var body: some View {
        RelayMediaScrubBar(
            currentTime: model.currentTime,
            duration: model.duration,
            bufferedTime: 60,
            tintColor: .blue,
            videoAsset: nil,
            enableFramePreview: false,
            fallbackPoster: nil,
            onScrubStateChanged: { recorder.states.append($0) },
            onScrubPositionChanged: { recorder.positions.append($0) },
            onSeekCommitted: { recorder.commits.append($0) },
            onPreviewSnapshotChanged: { recorder.snapshots.append($0) }
        )
        .padding(.horizontal, 16)
        .frame(width: 390, height: 120, alignment: .bottom)
    }
}

@MainActor
private final class CoordinatorCallbackOwner {
    var tag: String = "retained"
}

// MARK: - Media Player Scrub, Preview & Resilience Unit Tests (R1-R4)

final class MediaPlayerScrubAndResilienceTests: XCTestCase {
    override func tearDown() {
        MediaTestURLProtocol.setHandler(nil)
        super.tearDown()
    }

    // MARK: - R4: Scrub Bar State Machine

    func testRelayScrubBarStateMachineTapDragClampingInvalidDurationAndLockInvariants() {
        var machine = RelayScrubBarStateMachine()

        // 1. Zero / negative / NaN / Infinity duration must be safely rejected
        XCTAssertNil(machine.begin(atFraction: 0.5, currentTime: 0, duration: 0))
        XCTAssertFalse(machine.isScrubbing)
        XCTAssertNil(machine.begin(atFraction: 0.5, currentTime: 0, duration: -10))
        XCTAssertNil(machine.begin(atFraction: 0.5, currentTime: 0, duration: .nan))
        XCTAssertNil(machine.begin(atFraction: 0.5, currentTime: 0, duration: .infinity))

        // 2. Tap-to-jump / drag-from-anywhere at 50% of 120s while playing at 15s
        let startSec = machine.begin(atFraction: 0.5, currentTime: 15, duration: 120)
        XCTAssertEqual(startSec, 60.0)
        XCTAssertTrue(machine.isScrubbing)
        XCTAssertEqual(machine.lockedDuration, 120.0)
        XCTAssertEqual(machine.originalSeconds, 15.0)
        XCTAssertEqual(machine.progress, 0.5)

        // 3. External playback updates while scrubbing must NOT mutate lockedDuration or scrubSeconds
        machine.updateExternalPlayback(currentTime: 22, duration: 40)
        XCTAssertEqual(machine.lockedDuration, 120.0)
        XCTAssertEqual(machine.scrubSeconds, 60.0)

        // 4. Out-of-bounds and non-finite fractions clamp strictly to [0, lockedDuration]
        XCTAssertEqual(machine.update(atFraction: -0.35), 0.0)
        XCTAssertEqual(machine.progress, 0.0)
        XCTAssertEqual(machine.update(atFraction: 1.75), 120.0)
        XCTAssertEqual(machine.progress, 1.0)
        XCTAssertEqual(machine.update(atFraction: .nan), 0.0)

        let committed = machine.commit(atFraction: 0.25)
        XCTAssertEqual(committed, 30.0)
        XCTAssertFalse(machine.isScrubbing)

        // 5. Cancel restores originalSeconds
        XCTAssertEqual(machine.begin(atFraction: 0.8, currentTime: 42, duration: 120), 96.0)
        let restored = machine.cancel()
        XCTAssertEqual(restored, 42.0)
        XCTAssertFalse(machine.isScrubbing)
        XCTAssertEqual(machine.scrubSeconds, 42.0)

        // 6. VoiceOver / adjustable stepping (±5%, capped at ±10s)
        XCTAssertEqual(RelayScrubBarStateMachine.steppedTime(currentTime: 50, duration: 100, forward: true), 55.0)
        XCTAssertEqual(RelayScrubBarStateMachine.steppedTime(currentTime: 50, duration: 600, forward: true), 60.0)
        XCTAssertEqual(RelayScrubBarStateMachine.steppedTime(currentTime: 3, duration: 600, forward: false), 0.0)
        XCTAssertNil(RelayScrubBarStateMachine.steppedTime(currentTime: 0, duration: 0, forward: true))
    }

    // MARK: - R4: Seek Stabilizer (Anti-Snapback & Preemption)

    func testRelaySeekStabilizerBlocksStaleObserverPreemptsTokensAndReleasesOnArrivalOrTimeout() {
        var stabilizer = RelaySeekStabilizer(arrivalTolerance: 0.75, settleTimeout: 3.0)

        // Scrubbing freezes external updates
        stabilizer.beginScrub()
        XCTAssertFalse(stabilizer.shouldAcceptTimeUpdate(10.0, now: 100.0))
        stabilizer.endScrubWithoutSeek()
        XCTAssertTrue(stabilizer.shouldAcceptTimeUpdate(10.0, now: 100.1))

        // Commit seek -> monotonic tokens and stale timestamp rejection
        let token1 = stabilizer.commitSeek(target: 80.0, now: 101.0)
        let token2 = stabilizer.commitSeek(target: 140.0, now: 101.1)
        XCTAssertGreaterThan(token2, token1)
        XCTAssertTrue(stabilizer.isAwaitingSeekSettle)
        XCTAssertEqual(stabilizer.pendingTargetSeconds, 140.0)

        // Preempted token1 completion must NOT release token2's lock
        stabilizer.markSeekCompletion(token: token1, finished: true, now: 101.2)
        XCTAssertTrue(stabilizer.isAwaitingSeekSettle)
        XCTAssertFalse(stabilizer.shouldAcceptTimeUpdate(10.0, now: 101.3))
        XCTAssertFalse(stabilizer.shouldAcceptTimeUpdate(80.0, now: 101.4))

        // Arrival within ±0.75s releases the lock
        XCTAssertTrue(stabilizer.shouldAcceptTimeUpdate(139.4, now: 101.6))
        XCTAssertFalse(stabilizer.isAwaitingSeekSettle)
        XCTAssertNil(stabilizer.pendingTargetSeconds)

        // Safety timeout (3.0s) releases even if completion(false) or observer stalls
        let token3 = stabilizer.commitSeek(target: 200.0, now: 200.0)
        stabilizer.markSeekCompletion(token: token3, finished: false, now: 201.0)
        XCTAssertTrue(stabilizer.isAwaitingSeekSettle)
        XCTAssertFalse(stabilizer.shouldAcceptTimeUpdate(20.0, now: 202.5))
        XCTAssertTrue(stabilizer.shouldAcceptTimeUpdate(20.0, now: 203.05))
        XCTAssertFalse(stabilizer.isAwaitingSeekSettle)

        // Reset keeps token monotonic
        let token4 = stabilizer.commitSeek(target: 60.0, now: 210.0)
        stabilizer.reset()
        XCTAssertFalse(stabilizer.isAwaitingSeekSettle)
        XCTAssertGreaterThan(stabilizer.activeToken, token4)
    }

    // MARK: - R4: UIKit Scrub Control Touch, Repeated Multi-Position Drags & Accessibility

    @MainActor
    func testRelayScrubUIControlSupportsRepeatedMultiPositionDragsTapToJumpCancelAndAccessibility() {
        let control = RelayScrubUIControl(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        control.duration = 200
        control.currentTime = 20
        control.layoutIfNeeded()

        XCTAssertEqual(control.intrinsicContentSize.height, 44)
        XCTAssertTrue(control.isExclusiveTouch)
        XCTAssertTrue(control.accessibilityTraits.contains(.adjustable))

        // Gesture isolation: allow own recognizer, reject ancestor pan/sheet recognizers
        let ownPan = UIPanGestureRecognizer()
        control.addGestureRecognizer(ownPan)
        XCTAssertTrue(control.gestureRecognizerShouldBegin(ownPan))
        let parentView = UIView()
        let ancestorPan = UIPanGestureRecognizer()
        parentView.addGestureRecognizer(ancestorPan)
        XCTAssertFalse(control.gestureRecognizerShouldBegin(ancestorPan))

        let recorder = ScrubTestRecorder()

        control.onScrubStateChanged = { recorder.states.append($0) }
        control.onScrubPositionChanged = { sec, _ in recorder.positions.append(sec) }
        control.onSeekCommitted = { recorder.commits.append($0) }

        // 1. Tap-to-jump + continuous drag including out-of-bounds clamping
        XCTAssertTrue(control.beginScrub(atX: 80))       // 0.25 * 200 = 50
        XCTAssertTrue(control.continueScrub(atX: 240))   // 0.75 * 200 = 150
        XCTAssertTrue(control.continueScrub(atX: -50))   // clamped -> 0
        XCTAssertTrue(control.continueScrub(atX: 500))   // clamped -> 200
        control.endScrub(atX: 256)                       // 0.80 * 200 = 160

        XCTAssertEqual(recorder.states, [true, false])
        XCTAssertEqual(recorder.commits, [160.0])
        XCTAssertEqual(recorder.positions.first ?? -1, 50.0, accuracy: 0.01)
        XCTAssertTrue(recorder.positions.contains(0.0))
        XCTAssertTrue(recorder.positions.contains(200.0))

        // 2. Repeated consecutive scrubs across multiple positions (20%, 85%, 10%, 60%)
        let targets: [CGFloat] = [64, 272, 32, 192]
        for x in targets {
            XCTAssertTrue(control.beginScrub(atX: x))
            XCTAssertTrue(control.continueScrub(atX: x + 8))
            control.endScrub(atX: x)
        }
        XCTAssertEqual(recorder.commits.count, 5)
        XCTAssertEqual(recorder.commits[1], 40.0, accuracy: 0.01)
        XCTAssertEqual(recorder.commits[2], 170.0, accuracy: 0.01)
        XCTAssertEqual(recorder.commits[3], 20.0, accuracy: 0.01)
        XCTAssertEqual(recorder.commits[4], 120.0, accuracy: 0.01)

        // 3. Cancel restores pre-scrub time without committing seek
        control.currentTime = 35
        XCTAssertTrue(control.beginScrub(atX: 160))
        XCTAssertTrue(control.continueScrub(atX: 280))
        control.cancelScrub()
        XCTAssertFalse(control.isScrubbingActive)
        XCTAssertEqual(recorder.commits.count, 5)
        XCTAssertEqual(recorder.positions.last ?? -1, 35.0, accuracy: 0.01)

        // 4. VoiceOver increment / decrement
        control.currentTime = 100
        control.accessibilityIncrement()
        XCTAssertEqual(recorder.commits.last ?? -1, 110.0, accuracy: 0.01)
        control.accessibilityDecrement()
        XCTAssertEqual(recorder.commits.last ?? -1, 100.0, accuracy: 0.01)
    }

    // MARK: - R4: Three-Coordinator Anti-Snapback, Generation Fence & Remote Command Cleanup

    @MainActor
    func testAllThreePlayerCoordinatorsResistSnapbackAndCleanUpRemoteCommands() {
        // 1. TgVideoPlayerCoordinator
        let tgCoord = TgVideoPlayerCoordinator()
        defer { tgCoord.stop() }
        tgCoord.beginScrub()
        XCTAssertFalse(tgCoord.evaluateTimeUpdate(12.0, now: 10.0))
        tgCoord.endScrubWithoutSeek()
        XCTAssertTrue(tgCoord.evaluateTimeUpdate(12.0, now: 10.1))

        let tgGenBefore = tgCoord.streamGeneration
        let t1 = tgCoord.seek(to: 95.0)
        let t2 = tgCoord.seek(to: 120.0)
        XCTAssertGreaterThan(t2, t1)
        XCTAssertFalse(tgCoord.evaluateTimeUpdate(12.0), "Stale pre-seek time must be blocked")
        XCTAssertEqual(tgCoord.seekStabilizer.pendingTargetSeconds, 120.0)

        let nextGen = tgCoord.prepareForStreamSwitch()
        XCTAssertGreaterThan(nextGen, tgGenBefore)
        XCTAssertNil(tgCoord.seekStabilizer.pendingTargetSeconds)
        XCTAssertEqual(tgCoord.adaptiveBufferPolicy.currentForwardBufferDuration, 8.0)

        // 2. ParkAVPlayerCoordinator
        let parkCoord = ParkAVPlayerCoordinator()
        defer { parkCoord.stop() }
        let parkRecorder = ScrubTestRecorder()
        parkCoord.onTimeUpdate = { sec, _ in parkRecorder.parkReportedTimes.append(sec) }

        parkCoord.beginScrub()
        XCTAssertFalse(parkCoord.processTimeUpdate(seconds: 5.0, duration: 180.0, now: 100.0))
        parkCoord.endScrubWithoutSeek()

        parkCoord.seek(to: 30.0, shouldResume: true)
        parkCoord.seek(to: 110.0, shouldResume: true)
        parkCoord.seek(to: 65.0, shouldResume: true)
        XCTAssertEqual(parkCoord.currentPlaybackSeconds, 65.0)
        // Stale periodic observer right after seek must be rejected
        XCTAssertFalse(parkCoord.processTimeUpdate(seconds: 12.0, duration: 180.0, now: 100.5))
        XCTAssertEqual(parkCoord.currentPlaybackSeconds, 65.0)
        XCTAssertTrue(parkRecorder.parkReportedTimes.isEmpty)
        // Observer arriving at target releases stabilizer
        XCTAssertTrue(parkCoord.processTimeUpdate(seconds: 64.7, duration: 180.0, now: 101.0))
        XCTAssertEqual(parkCoord.currentPlaybackSeconds, 64.7, accuracy: 0.01)
        XCTAssertEqual(parkRecorder.parkReportedTimes.last ?? -1, 64.7, accuracy: 0.01)

        // 3. ParkVoiceAudioEngine (scrub, subtitle tap seek, remote command, teardown cleanup)
        let voiceEngine = ParkVoiceAudioEngine()
        defer { voiceEngine.stopAll() }
        XCTAssertTrue(voiceEngine.isRemoteChangePlaybackPositionRegistered)
        XCTAssertEqual(voiceEngine.registeredRemoteCommandCount, 5)

        _ = voiceEngine.processTimeUpdate(seconds: 10.0, duration: 200.0, now: 300.0)
        XCTAssertEqual(voiceEngine.durationSeconds, 200.0)

        voiceEngine.cues = [
            ParkSubtitleCue(id: 1, startTime: 20.0, endTime: 25.0, text: "第一句字幕"),
            ParkSubtitleCue(id: 2, startTime: 74.0, endTime: 80.0, text: "目标跳转字幕"),
        ]

        // Subtitle tap seek -> anti-snapback
        voiceEngine.seek(to: 75.0)
        XCTAssertEqual(voiceEngine.currentSeconds, 75.0)
        XCTAssertEqual(voiceEngine.activeCueId, 2)
        XCTAssertFalse(voiceEngine.processTimeUpdate(seconds: 10.0, duration: 200.0, now: 300.2))
        XCTAssertEqual(voiceEngine.currentSeconds, 75.0)

        // Lock-screen / Dynamic Island scrub command
        voiceEngine.handleRemotePlaybackPositionChange(.nan)
        XCTAssertEqual(voiceEngine.currentSeconds, 75.0)
        voiceEngine.handleRemotePlaybackPositionChange(135.0)
        XCTAssertEqual(voiceEngine.currentSeconds, 135.0)
        XCTAssertFalse(voiceEngine.processTimeUpdate(seconds: 75.0, duration: 200.0, now: 300.4))
        XCTAssertEqual(voiceEngine.currentSeconds, 135.0)

        // Teardown removes all MPRemoteCommandCenter targets
        voiceEngine.stopAll()
        XCTAssertFalse(voiceEngine.isRemoteChangePlaybackPositionRegistered)
        XCTAssertEqual(voiceEngine.registeredRemoteCommandCount, 0)
    }

    // MARK: - R3: Preview Bubble Edge-Clamping & Live UIHostingController Integration

    func testRelayScrubPreviewLayoutClampsPortraitAndLandscapeSafely() {
        // Portrait 320pt track, 160pt bubble, 8pt edge padding
        let leftEdge = RelayScrubPreviewLayout.compute(progress: 0.0, trackWidth: 320, bubbleWidth: 160, edgePadding: 8)
        XCTAssertEqual(leftEdge.pointerX, 0.0, accuracy: 0.01)
        XCTAssertEqual(leftEdge.clampedCenterX, 88.0, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(leftEdge.clampedCenterX - 80, 8.0)
        XCTAssertEqual(leftEdge.arrowOffsetX, -68.0, accuracy: 0.01)

        let rightEdge = RelayScrubPreviewLayout.compute(progress: 1.0, trackWidth: 320, bubbleWidth: 160, edgePadding: 8)
        XCTAssertEqual(rightEdge.pointerX, 320.0, accuracy: 0.01)
        XCTAssertEqual(rightEdge.clampedCenterX, 232.0, accuracy: 0.01)
        XCTAssertLessThanOrEqual(rightEdge.clampedCenterX + 80, 312.0)
        XCTAssertEqual(rightEdge.arrowOffsetX, 68.0, accuracy: 0.01)

        let center = RelayScrubPreviewLayout.compute(progress: 0.5, trackWidth: 320, bubbleWidth: 160, edgePadding: 8)
        XCTAssertEqual(center.clampedCenterX, 160.0, accuracy: 0.01)
        XCTAssertEqual(center.arrowOffsetX, 0.0, accuracy: 0.01)

        // Landscape 740pt track
        let landscapeLeft = RelayScrubPreviewLayout.compute(progress: 0.02, trackWidth: 740, bubbleWidth: 160, edgePadding: 8)
        XCTAssertEqual(landscapeLeft.clampedCenterX, 88.0, accuracy: 0.01)
        let landscapeMid = RelayScrubPreviewLayout.compute(progress: 0.5, trackWidth: 740, bubbleWidth: 160, edgePadding: 8)
        XCTAssertEqual(landscapeMid.clampedCenterX, 370.0, accuracy: 0.01)
        XCTAssertEqual(landscapeMid.arrowOffsetX, 0.0, accuracy: 0.01)
    }

    @MainActor
    func testRelayMediaScrubBarShowsUpdatesAndHidesFloatingPreviewInHostingContainer() async throws {
        let recorder = ScrubTestRecorder()

        let scrubBar = RelayMediaScrubBar(
            currentTime: 20,
            duration: 120,
            bufferedTime: 60,
            tintColor: .blue,
            videoAsset: nil,
            enableFramePreview: false,
            fallbackPoster: nil,
            subtitlePreviewProvider: { sec in
                sec >= 50 ? "高潮对白预览" : "开场旁白"
            },
            onScrubStateChanged: { recorder.states.append($0) },
            onScrubPositionChanged: { recorder.positions.append($0) },
            onSeekCommitted: { recorder.commits.append($0) },
            onPreviewSnapshotChanged: { recorder.snapshots.append($0) }
        )
        .padding(.horizontal, 16)
        .frame(width: 390, height: 120, alignment: .bottom)

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 160))
        let host = UIHostingController(rootView: scrubBar)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        // Allow SwiftUI GeometryReader + UIViewRepresentable layout pass to settle
        try await Task.sleep(for: .milliseconds(80))
        host.view.layoutIfNeeded()

        let control = try XCTUnwrap(findFirstSubview(ofType: RelayScrubUIControl.self, in: host.view))
        XCTAssertGreaterThan(control.bounds.width, 100)

        let w = control.bounds.width
        XCTAssertTrue(control.beginScrub(atX: w * 0.25))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(control.continueScrub(atX: w * 0.75))
        try await Task.sleep(for: .milliseconds(30))
        control.endScrub(atX: w * 0.75)
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(recorder.states, [true, false])
        XCTAssertEqual(recorder.commits.count, 1)
        XCTAssertEqual(recorder.commits[0], 90.0, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(recorder.positions.count, 2)

        // Verify floating preview popover appeared, updated target/subtitle/centerX, and hid on release
        let visibleSnapshots = recorder.snapshots.filter(\.isVisible)
        XCTAssertGreaterThanOrEqual(visibleSnapshots.count, 2)
        XCTAssertTrue(
            visibleSnapshots.contains(where: {
                abs($0.targetSeconds - 30.0) <= 0.5 && $0.subtitleText == "开场旁白"
            })
        )
        XCTAssertEqual(visibleSnapshots.last?.targetSeconds ?? -1, 90.0, accuracy: 0.5)
        XCTAssertEqual(visibleSnapshots.last?.subtitleText, "高潮对白预览")
        XCTAssertEqual(visibleSnapshots.last?.deltaSeconds ?? 0, 70.0, accuracy: 0.5)
        XCTAssertEqual(recorder.snapshots.last?.isVisible, false)

        // Verify RelayScrubPreviewPopover renders cleanly in both video-frame and audio-subtitle modes
        let videoPopoverHost = UIHostingController(
            rootView: RelayScrubPreviewPopover(
                targetSeconds: 45,
                deltaSeconds: 15,
                thumbnailImage: makeSolidTestImage(color: .systemTeal),
                isVideoMode: true,
                subtitleText: nil,
                bubbleWidth: 160,
                arrowOffsetX: -12
            )
        )
        videoPopoverHost.view.frame = CGRect(x: 0, y: 0, width: 200, height: 140)
        videoPopoverHost.view.layoutIfNeeded()
        XCTAssertGreaterThan(videoPopoverHost.view.bounds.height, 0)

        let audioPopoverHost = UIHostingController(
            rootView: RelayScrubPreviewPopover(
                targetSeconds: 45,
                deltaSeconds: -10,
                thumbnailImage: nil,
                isVideoMode: false,
                subtitleText: "同期字幕预览",
                bubbleWidth: 180,
                arrowOffsetX: 16
            )
        )
        audioPopoverHost.view.frame = CGRect(x: 0, y: 0, width: 220, height: 100)
        audioPopoverHost.view.layoutIfNeeded()
        XCTAssertGreaterThan(audioPopoverHost.view.bounds.height, 0)
    }

    // MARK: - R3: Real Synthesized MP4 Frame Extraction, Bucket LRU & Circuit Breaker

    @MainActor
    func testRelayVideoThumbnailProviderExtractsFramesFromSynthesizedMP4CachesLRUAndTripsCircuitBreaker() async throws {
        // 1. Pure LRU capacity (32) eviction order
        var lru = RelayThumbnailLRUStore<Int, String>(capacity: 32)
        for i in 0..<35 {
            lru.set(i, value: "frame-\(i)")
        }
        XCTAssertEqual(lru.count, 32)
        XCTAssertFalse(lru.contains(0))
        XCTAssertFalse(lru.contains(1))
        XCTAssertFalse(lru.contains(2))
        XCTAssertEqual(lru.get(3), "frame-3") // promotes 3 to MRU
        lru.set(35, value: "frame-35")        // should evict 4, NOT 3
        XCTAssertTrue(lru.contains(3))
        XCTAssertFalse(lru.contains(4))

        // 2. Synthesize real multi-frame MP4 via AVAssetWriter
        let tmpMP4 = FileManager.default.temporaryDirectory
            .appendingPathComponent("relay_thumb_test_\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: tmpMP4) }
        try await synthesizeTestMP4(at: tmpMP4, durationSeconds: 3.0, fps: 10)

        let poster = makeSolidTestImage(color: .systemGray)
        let provider = RelayVideoThumbnailProvider(
            debounceDuration: .milliseconds(20),
            maxConsecutiveFailures: 2,
            cacheCapacity: 32
        )
        defer { provider.invalidate() }

        let mp4Asset = AVURLAsset(url: tmpMP4)
        provider.configure(asset: mp4Asset, enableFramePreview: true, fallbackPoster: poster)
        XCTAssertFalse(provider.isCircuitBroken)

        provider.requestThumbnail(at: 0.2, duration: 3.0)
        await provider.waitForPendingTask()
        let firstThumb = try XCTUnwrap(provider.currentThumbnail)
        XCTAssertNotEqual(firstThumb.pngData(), poster.pngData())
        XCTAssertEqual(provider.cachedBucketCount, 1)
        XCTAssertFalse(provider.isCircuitBroken)

        provider.requestThumbnail(at: 2.2, duration: 3.0)
        await provider.waitForPendingTask()
        XCTAssertNotNil(provider.currentThumbnail)
        XCTAssertEqual(provider.cachedBucketCount, 2)

        // Cache hit renders synchronously without starting async task
        provider.requestThumbnail(at: 0.2, duration: 3.0)
        XCTAssertFalse(provider.isGenerating)
        XCTAssertEqual(provider.currentThumbnail?.pngData(), firstThumb.pngData())

        // 3. HLS (.m3u8) bypasses AVAssetImageGenerator immediately
        let hlsAsset = AVURLAsset(url: try XCTUnwrap(URL(string: "https://example.com/live/master.m3u8")))
        provider.configure(asset: hlsAsset, enableFramePreview: true, fallbackPoster: poster)
        XCTAssertTrue(provider.isCircuitBroken)
        XCTAssertTrue(provider.currentThumbnail === poster)

        // 4. Consecutive failure circuit breaking (>= 2) on corrupt asset
        let badURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("relay_corrupt_\(UUID().uuidString).mp4")
        try Data("not-a-valid-mp4".utf8).write(to: badURL)
        defer { try? FileManager.default.removeItem(at: badURL) }

        let badAsset = AVURLAsset(url: badURL)
        provider.configure(asset: badAsset, enableFramePreview: true, fallbackPoster: poster)
        XCTAssertFalse(provider.isCircuitBroken)

        provider.requestThumbnail(at: 0.5, duration: 10.0)
        await provider.waitForPendingTask()
        XCTAssertEqual(provider.consecutiveFailureCount, 1)
        XCTAssertFalse(provider.isCircuitBroken)

        provider.requestThumbnail(at: 4.5, duration: 10.0)
        await provider.waitForPendingTask()
        XCTAssertEqual(provider.consecutiveFailureCount, 2)
        XCTAssertTrue(provider.isCircuitBroken)
        XCTAssertTrue(provider.currentThumbnail === poster)

        // 5. Invalidate clears cache and resets state cleanly
        provider.invalidate()
        XCTAssertEqual(provider.cachedBucketCount, 0)
        XCTAssertNil(provider.currentThumbnail)
    }

    func testParkVoiceAudioEngineMatchingCueExactBoundaries() {
        let cues = [
            ParkSubtitleCue(id: 0, startTime: 2.0, endTime: 5.0, text: "早安"),
            ParkSubtitleCue(id: 1, startTime: 10.0, endTime: 14.0, text: "晚安"),
        ]
        XCTAssertNil(ParkVoiceAudioEngine.matchingCue(in: cues, at: 1.5))
        XCTAssertEqual(ParkVoiceAudioEngine.matchingCue(in: cues, at: 2.0)?.text, "早安")
        XCTAssertEqual(ParkVoiceAudioEngine.matchingCue(in: cues, at: 5.4)?.text, "早安")
        XCTAssertNil(ParkVoiceAudioEngine.matchingCue(in: cues, at: 6.0))
        XCTAssertEqual(ParkVoiceAudioEngine.matchingCue(in: cues, at: 12.0)?.text, "晚安")
    }

    // MARK: - R2: Adaptive Buffer Policy, Stream Recovery Policy & Prewarm Cooldown

    @MainActor
    func testRelayAdaptiveBufferPolicyStartupSteadyEscalationAndPlayerItemBinding() {
        var policy = RelayAdaptiveBufferPolicy()

        // Startup reduces buffer from legacy 25s/30s down to 8s for faster TTFF
        XCTAssertEqual(policy.phase, .initial)
        XCTAssertEqual(policy.currentForwardBufferDuration, 8.0)
        XCTAssertTrue(policy.canUseNetworkResourcesForLiveStreamingWhilePaused)

        // Steady playback >= 3.0s ramps up to 28s (within 25s-30s)
        _ = policy.notePlaybackProgress(isPlaying: true, isBuffering: false, now: 10.0)
        XCTAssertEqual(policy.phase, .initial)
        _ = policy.notePlaybackProgress(isPlaying: true, isBuffering: false, now: 12.9)
        XCTAssertEqual(policy.phase, .initial)
        let steadyBuffer = policy.notePlaybackProgress(isPlaying: true, isBuffering: false, now: 13.1)
        XCTAssertEqual(policy.phase, .steady)
        XCTAssertEqual(steadyBuffer, 28.0)

        // Stall elevates to 40s (within 35s-45s)
        let elevated = policy.noteStall()
        XCTAssertEqual(policy.phase, .elevated)
        XCTAssertEqual(elevated, 40.0)
        XCTAssertEqual(policy.stallCount, 1)

        // Apply onto real AVPlayerItem
        let item = AVPlayerItem(url: URL(string: "https://example.com/video.mp4")!)
        policy.apply(to: item)
        XCTAssertEqual(item.preferredForwardBufferDuration, 40.0)
        XCTAssertTrue(item.canUseNetworkResourcesForLiveStreamingWhilePaused)

        // Seek resets back to low-TTFF 8s
        policy.noteSeek()
        XCTAssertEqual(policy.phase, .initial)
        XCTAssertEqual(policy.currentForwardBufferDuration, 8.0)
    }

    @MainActor
    func testRelayStreamRecoveryPolicyBackoffFullLineTraversalAndWatchdogGating() {
        var policy = RelayStreamRecoveryPolicy(
            maxReconnectAttempts: 2,
            reconnectDelays: [0.6, 1.8],
            stallWatchdogTimeout: 8.0
        )

        // 1. Exponential backoff cap (2 attempts: 0.6s, 1.8s, then nil)
        XCTAssertEqual(policy.nextReconnectDelay(), 0.6)
        XCTAssertEqual(policy.nextReconnectDelay(), 1.8)
        XCTAssertNil(policy.nextReconnectDelay())
        policy.resetReconnectAttempts()
        XCTAssertEqual(policy.nextReconnectDelay(), 0.6)

        // 2. Full-coverage failover starting from non-zero index (2 of 4 lines -> visits 0, 1, 3 = 100%)
        var visited = [2]
        var current = 2
        while let next = policy.selectNextUntriedStream(currentIndex: current, totalCount: 4) {
            visited.append(next)
            current = next
        }
        XCTAssertEqual(Set(visited), Set([0, 1, 2, 3]), "Must cover all indices including < initial index")
        XCTAssertEqual(visited.count, 4)
        XCTAssertNil(policy.selectNextUntriedStream(currentIndex: current, totalCount: 4))

        // 3. Watchdog gating: immune when paused or scrubbing
        XCTAssertTrue(RelayStreamRecoveryPolicy.shouldRunStallWatchdog(shouldPlayWhenReady: true, isBuffering: true, isScrubbing: false))
        XCTAssertFalse(RelayStreamRecoveryPolicy.shouldRunStallWatchdog(shouldPlayWhenReady: false, isBuffering: true, isScrubbing: false))
        XCTAssertFalse(RelayStreamRecoveryPolicy.shouldRunStallWatchdog(shouldPlayWhenReady: true, isBuffering: true, isScrubbing: true))
        XCTAssertFalse(RelayStreamRecoveryPolicy.shouldRunStallWatchdog(shouldPlayWhenReady: true, isBuffering: false, isScrubbing: false))

        // Verify coordinator-level watchdog stops when paused or scrubbing
        let tgCoord = TgVideoPlayerCoordinator()
        defer { tgCoord.stop() }
        tgCoord.load(url: URL(string: "https://example.com/demo.mp4")!, initialSeekSeconds: 0, isDirectRange: true, playbackRate: 1.0)
        XCTAssertTrue(tgCoord.isStallWatchdogActive)
        tgCoord.beginScrub()
        XCTAssertFalse(tgCoord.isStallWatchdogActive, "Watchdog must stop during scrubbing")
        tgCoord.endScrubWithoutSeek()
        tgCoord.shouldPlayWhenReady = false
        XCTAssertFalse(tgCoord.isStallWatchdogActive, "Watchdog must stop when paused")
    }

    @MainActor
    func testTgStorePrewarmVideoEnforces30SecondCooldownDeduplication() async throws {
        let suite = "com.makima.relay.prewarm.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let requestCount = OSAllocatedUnfairLock(initialState: 0)
        MediaTestURLProtocol.setHandler { req in
            requestCount.withLock { $0 += 1 }
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (resp, Data("{\"ok\":true}".utf8))
        }

        let api = RelayAPI(
            baseURL: try XCTUnwrap(URL(string: "https://relay.example.com")),
            token: "prewarm-secret",
            session: MediaTestURLProtocol.makeSession()
        )
        let store = TgStore(userDefaults: defaults, registerCacheCoordinator: false)
        store.relayAPIProvider = { api }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertTrue(store.triggerPrewarmVideo(chatId: -1001, messageId: 42, now: t0))
        XCTAssertFalse(store.triggerPrewarmVideo(chatId: -1001, messageId: 42, now: t0.addingTimeInterval(10)))
        XCTAssertTrue(store.triggerPrewarmVideo(chatId: -1001, messageId: 43, now: t0.addingTimeInterval(10)))

        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(requestCount.withLock { $0 }, 2)

        // After 30s cooldown expires, same video can be prewarmed again
        XCTAssertTrue(store.triggerPrewarmVideo(chatId: -1001, messageId: 42, now: t0.addingTimeInterval(31)))
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(requestCount.withLock { $0 }, 3)
    }

    // MARK: - Gate 2 Regression Guards (Duration Drop Reset & Coordinator Closure Release)

    @MainActor
    func testRelayMediaScrubBarResetsActiveScrubWhenDurationDropsToZero() async throws {
        let model = ScrubBarDynamicModel()
        let recorder = ScrubTestRecorder()

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 160))
        let host = UIHostingController(rootView: ScrubBarDynamicHostView(model: model, recorder: recorder))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        try await Task.sleep(for: .milliseconds(80))
        host.view.layoutIfNeeded()

        let control = try XCTUnwrap(findFirstSubview(ofType: RelayScrubUIControl.self, in: host.view))
        XCTAssertTrue(control.beginScrub(atX: control.bounds.width * 0.5))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(recorder.states, [true])
        XCTAssertEqual(recorder.snapshots.last?.isVisible, true)

        // Suddenly drop duration to 0 while actively scrubbing (e.g. stream reset / invalidation)
        model.duration = 0
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        host.view.layoutIfNeeded()

        XCTAssertEqual(recorder.states, [true, false], "Scrubbing must reset cleanly when duration becomes invalid")
        XCTAssertEqual(recorder.snapshots.last?.isVisible, false, "Floating popover must hide when duration drops to 0")
    }

    @MainActor
    func testVideoPlayerCoordinatorsReleaseExternalClosureReferencesOnStop() {
        let tgCoord = TgVideoPlayerCoordinator()
        weak var weakTgOwner: CoordinatorCallbackOwner?
        do {
            let owner = CoordinatorCallbackOwner()
            weakTgOwner = owner
            tgCoord.onTimeUpdate = { _, _, _ in _ = owner.tag }
            tgCoord.onBufferingChanged = { _ in _ = owner.tag }
            tgCoord.onError = { _ in _ = owner.tag }
            tgCoord.onStallTimeout = { _ = owner.tag }
            tgCoord.onPiPStopped = { _ = owner.tag }
            tgCoord.onRestoreFromPiP = { _ = owner.tag }
        }
        XCTAssertNotNil(weakTgOwner, "Callbacks should retain owner before stop()")
        tgCoord.stop()
        XCTAssertNil(weakTgOwner, "TgVideoPlayerCoordinator.stop() must clear callback closures to break retain cycles")

        let parkCoord = ParkAVPlayerCoordinator()
        weak var weakParkOwner: CoordinatorCallbackOwner?
        do {
            let owner = CoordinatorCallbackOwner()
            weakParkOwner = owner
            parkCoord.onTimeUpdate = { _, _ in _ = owner.tag }
            parkCoord.onDurationChanged = { _ in _ = owner.tag }
            parkCoord.onBufferedTimeUpdate = { _ in _ = owner.tag }
            parkCoord.onBufferingChanged = { _ in _ = owner.tag }
            parkCoord.onStreamFailed = { _ in _ = owner.tag }
            parkCoord.onStreamStallTimeout = { _ in _ = owner.tag }
        }
        XCTAssertNotNil(weakParkOwner, "Callbacks should retain owner before stop()")
        parkCoord.stop()
        XCTAssertNil(weakParkOwner, "ParkAVPlayerCoordinator.stop() must clear callback closures to break retain cycles")
    }

    @MainActor
    func testScrubThumbnailCancelPendingGenerationPreservesWarmLRU() async throws {
        let tmpMP4 = FileManager.default.temporaryDirectory
            .appendingPathComponent("RelayScrubPreserveLRU-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: tmpMP4) }
        try await synthesizeTestMP4(at: tmpMP4, durationSeconds: 4.0, fps: 4)

        let asset = AVURLAsset(url: tmpMP4)
        let provider = RelayVideoThumbnailProvider(debounceDuration: .zero)
        provider.configure(asset: asset, enableFramePreview: true, fallbackPoster: nil)
        provider.requestThumbnail(at: 1.0, duration: 4.0)
        await provider.waitForPendingTask()
        XCTAssertNotNil(provider.currentThumbnail)
        XCTAssertEqual(provider.cachedBucketCount, 1)

        // Ending a scrub cancels pending work WITHOUT discarding cached thumbnails
        provider.cancelPendingGeneration()
        XCTAssertNotNil(provider.currentThumbnail)
        XCTAssertEqual(provider.cachedBucketCount, 1)
        provider.requestThumbnail(at: 1.0, duration: 4.0)
        XCTAssertFalse(provider.isGenerating, "Second scrub at same bucket must hit warm LRU immediately")

        // Full teardown clears everything
        provider.invalidate()
        XCTAssertNil(provider.currentThumbnail)
        XCTAssertEqual(provider.cachedBucketCount, 0)
    }

    @MainActor
    func testRelayOrientationLockLeasePreventsOverlappingPlayerReset() {
        RelayOrientationLock.resetAllLeasesForTesting()
        XCTAssertFalse(RelayOrientationLock.allowLandscape)

        let leaseA = RelayOrientationLock.unlockForPlayer()
        let leaseB = RelayOrientationLock.unlockForPlayer()
        XCTAssertTrue(RelayOrientationLock.allowLandscape)

        // Old player disappears after new player appeared: landscape must remain unlocked
        RelayOrientationLock.restorePortrait(leaseId: leaseA)
        XCTAssertTrue(RelayOrientationLock.allowLandscape)

        // Final player disappears: restores portrait
        RelayOrientationLock.restorePortrait(leaseId: leaseB)
        XCTAssertFalse(RelayOrientationLock.allowLandscape)
    }

    // MARK: - Helpers

    @MainActor
    private func makeTestWindow(frame: CGRect) -> UIWindow {
        if let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first {
            let window = UIWindow(windowScene: scene)
            window.frame = frame
            return window
        }
        return UIWindow(frame: frame)
    }

    @MainActor
    private func findFirstSubview<T: UIView>(ofType type: T.Type, in root: UIView) -> T? {
        if let match = root as? T {
            return match
        }
        for child in root.subviews {
            if let found = findFirstSubview(ofType: type, in: child) {
                return found
            }
        }
        return nil
    }

    private func makeSolidTestImage(color: UIColor) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16))
        return renderer.image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
    }

    @MainActor
    private func synthesizeTestMP4(at url: URL, durationSeconds: Double, fps: Int) async throws {
        let width = 160
        let height = 90
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: attrs
        )

        XCTAssertTrue(writer.canAdd(input))
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let totalFrames = max(1, Int((durationSeconds * Double(fps)).rounded()))
        for frame in 0..<totalFrames {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(2))
            }
            var pixelBuffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_32BGRA,
                attrs as CFDictionary,
                &pixelBuffer
            )
            guard status == kCVReturnSuccess, let pb = pixelBuffer else {
                throw NSError(domain: "MediaTest", code: Int(status))
            }
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
                let ptr = base.assumingMemoryBound(to: UInt8.self)
                let phase = frame % 3
                let b: UInt8 = phase == 2 ? 255 : 20
                let g: UInt8 = phase == 1 ? 255 : 20
                let r: UInt8 = phase == 0 ? 255 : 20
                for y in 0..<height {
                    let row = ptr + y * bytesPerRow
                    for x in 0..<width {
                        let px = row + x * 4
                        px[0] = b
                        px[1] = g
                        px[2] = r
                        px[3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])

            let pts = CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps))
            XCTAssertTrue(adaptor.append(pb, withPresentationTime: pts))
        }

        input.markAsFinished()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            writer.finishWriting {
                cont.resume()
            }
        }
        if writer.status == .failed {
            throw writer.error ?? NSError(domain: "MediaTest", code: -1)
        }
    }
}
