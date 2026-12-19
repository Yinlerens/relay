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

private final class MockScrubFrameExtractor: RelayScrubFrameExtractor, Sendable {
    private struct State: Sendable {
        var nextImage: CGImage?
        var callCount: Int = 0
        var cancelCount: Int = 0
        var requestedTimes: [Double] = []
    }

    let cacheIdentifier: String
    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    init(cacheIdentifier: String, initialImage: CGImage? = nil) {
        self.cacheIdentifier = cacheIdentifier
        self.stateLock.withLock { $0.nextImage = initialImage }
    }

    func setNextImage(_ image: CGImage?) {
        stateLock.withLock { $0.nextImage = image }
    }

    var callCount: Int {
        stateLock.withLock { $0.callCount }
    }

    var cancelCount: Int {
        stateLock.withLock { $0.cancelCount }
    }

    var requestedTimes: [Double] {
        stateLock.withLock { $0.requestedTimes }
    }

    func extractFrame(at seconds: Double, duration: Double) async -> UIImage? {
        _ = duration
        let cg = stateLock.withLock { state -> CGImage? in
            state.callCount += 1
            state.requestedTimes.append(seconds)
            return state.nextImage
        }
        return cg.map { UIImage(cgImage: $0) }
    }

    func cancelPending() {
        stateLock.withLock { $0.cancelCount += 1 }
    }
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

    // MARK: - R4: Unified AetherEngine & Voice Coordinator Anti-Snapback, Generation Fence & Remote Command Cleanup

    @MainActor
    func testAllThreePlayerCoordinatorsResistSnapbackAndCleanUpRemoteCommands() {
        // 1. RelayAetherPlaybackCoordinator (Telegram sparse-range seek & stream switch fence)
        let tgCoord = RelayAetherPlaybackCoordinator()
        defer { tgCoord.stop() }
        tgCoord.beginScrub()
        XCTAssertFalse(tgCoord.processClockTimeUpdate(12.0, now: 10.0))
        tgCoord.endScrubWithoutSeek()
        XCTAssertTrue(tgCoord.processClockTimeUpdate(12.0, now: 10.1))

        let tgGenBefore = tgCoord.streamGeneration
        let t1 = tgCoord.seek(to: 95.0, exact: false)
        let t2 = tgCoord.seek(to: 120.0, exact: false)
        XCTAssertGreaterThan(t2, t1)
        XCTAssertFalse(tgCoord.processClockTimeUpdate(12.0), "Stale pre-seek time must be blocked")
        XCTAssertEqual(tgCoord.seekStabilizer.pendingTargetSeconds, 120.0)

        let nextGen = tgCoord.prepareForStreamSwitch()
        XCTAssertGreaterThan(nextGen, tgGenBefore)
        XCTAssertNil(tgCoord.seekStabilizer.pendingTargetSeconds)
        XCTAssertEqual(tgCoord.adaptiveBufferPolicy.currentForwardBufferDuration, 1.5)

        // 2. RelayAetherPlaybackCoordinator (Park repeated seek anti-snapback & observer settlement)
        let parkCoord = RelayAetherPlaybackCoordinator()
        defer { parkCoord.stop() }
        let parkRecorder = ScrubTestRecorder()
        parkCoord.onTimeUpdate = { sec, _, _ in parkRecorder.parkReportedTimes.append(sec) }

        parkCoord.beginScrub()
        XCTAssertFalse(parkCoord.processClockTimeUpdate(5.0, now: 100.0))
        parkCoord.endScrubWithoutSeek()

        parkCoord.seek(to: 30.0, exact: false, shouldResume: true)
        parkCoord.seek(to: 110.0, exact: false, shouldResume: true)
        parkCoord.seek(to: 65.0, exact: false, shouldResume: true)
        XCTAssertEqual(parkCoord.currentTime, 65.0)
        // Stale periodic observer right after seek must be rejected
        XCTAssertFalse(parkCoord.processClockTimeUpdate(12.0, now: 100.5))
        XCTAssertEqual(parkCoord.currentTime, 65.0)
        XCTAssertTrue(parkRecorder.parkReportedTimes.isEmpty)
        // Observer arriving at target releases stabilizer
        XCTAssertTrue(parkCoord.processClockTimeUpdate(64.7, now: 101.0))
        XCTAssertEqual(parkCoord.currentTime, 64.7, accuracy: 0.01)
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

        // Deterministic vertical lift above 44pt track (prevents popover overlapping track or bottom toolbar)
        XCTAssertEqual(RelayScrubPreviewLayout.defaultTrackHeight, 44.0)
        XCTAssertEqual(RelayScrubPreviewLayout.defaultVerticalGapAboveTrackBounds, 4.0)
        XCTAssertEqual(RelayScrubPreviewLayout.verticalOffset(), -48.0, accuracy: 0.001)
        XCTAssertEqual(RelayScrubPreviewLayout.verticalOffset(trackHeight: 50, gapAboveTrackBounds: 6), -56.0, accuracy: 0.001)
        XCTAssertEqual(RelayScrubPreviewLayout.verticalOffset(trackHeight: .nan, gapAboveTrackBounds: .infinity), -48.0, accuracy: 0.001)
        XCTAssertEqual(RelayScrubPreviewLayout.verticalOffset(trackHeight: -10, gapAboveTrackBounds: -4), 0.0, accuracy: 0.001)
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
        // 1. Pure LRU capacity (default 64, explicit 32) eviction order
        XCTAssertEqual(RelayVideoThumbnailBucketPolicy().maxCapacity, 64)
        XCTAssertEqual(RelayThumbnailLRUStore<Int, String>().capacity, 64)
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

        // 3. HLS (.m3u8) bypasses AVAssetImageGenerator immediately and NEVER falls back to fake static cover poster
        let hlsAsset = AVURLAsset(url: try XCTUnwrap(URL(string: "https://example.com/live/master.m3u8")))
        provider.configure(asset: hlsAsset, enableFramePreview: true, fallbackPoster: poster)
        XCTAssertTrue(provider.isCircuitBroken)
        XCTAssertNil(provider.currentThumbnail, "Static cover poster must never be shown as a fake scrub thumbnail")

        // 4. Consecutive failure circuit breaking (>= 2) on corrupt asset (no fake poster fallback)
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
        XCTAssertNil(provider.currentThumbnail, "Circuit-broken asset must show time/delta pill instead of static poster")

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

        // Startup reduces buffer down to 1.5s for instant TTFF and instant post-seek playback
        XCTAssertEqual(policy.phase, .initial)
        XCTAssertEqual(policy.currentForwardBufferDuration, 1.5)
        XCTAssertEqual(policy.steadyPlaybackThreshold, 2.0)
        XCTAssertTrue(policy.canUseNetworkResourcesForLiveStreamingWhilePaused)

        // Steady playback >= 2.0s ramps up to 30.0s
        _ = policy.notePlaybackProgress(isPlaying: true, isBuffering: false, now: 10.0)
        XCTAssertEqual(policy.phase, .initial)
        _ = policy.notePlaybackProgress(isPlaying: true, isBuffering: false, now: 11.9)
        XCTAssertEqual(policy.phase, .initial)
        let steadyBuffer = policy.notePlaybackProgress(isPlaying: true, isBuffering: false, now: 12.1)
        XCTAssertEqual(policy.phase, .steady)
        XCTAssertEqual(steadyBuffer, 30.0)

        // Stall elevates to 45.0s
        let elevated = policy.noteStall()
        XCTAssertEqual(policy.phase, .elevated)
        XCTAssertEqual(elevated, 45.0)
        XCTAssertEqual(policy.stallCount, 1)

        // Apply onto real AVPlayerItem
        let item = AVPlayerItem(url: URL(string: "https://example.com/video.mp4")!)
        policy.apply(to: item)
        XCTAssertEqual(item.preferredForwardBufferDuration, 45.0)
        XCTAssertTrue(item.canUseNetworkResourcesForLiveStreamingWhilePaused)

        // Seek resets back to instant-TTFF 1.5s
        policy.noteSeek()
        XCTAssertEqual(policy.phase, .initial)
        XCTAssertEqual(policy.currentForwardBufferDuration, 1.5)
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
        let coord = RelayAetherPlaybackCoordinator()
        defer { coord.stop() }
        coord.load(
            url: URL(string: "http://127.0.0.1:1/demo.mp4")!,
            startPosition: nil,
            configuration: .preset(.telegramSparseRange),
            playbackRate: 1.0
        )
        coord.evaluateStallWatchdog()
        XCTAssertTrue(coord.isStallWatchdogActive)
        coord.beginScrub()
        XCTAssertFalse(coord.isStallWatchdogActive, "Watchdog must stop during scrubbing")
        coord.endScrubWithoutSeek()
        XCTAssertTrue(coord.isStallWatchdogActive, "Watchdog must resume after scrub ends while loading")
        coord.shouldPlayWhenReady = false
        XCTAssertFalse(coord.isStallWatchdogActive, "Watchdog must stop when paused")
    }

    @MainActor
    func testTgStorePrewarmVideoEnforces30SecondCooldownDeduplication() async throws {
        let suite = "com.makima.relay.prewarm.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let prewarmRequestCount = OSAllocatedUnfairLock(initialState: 0)
        let storyboardRequestCount = OSAllocatedUnfairLock(initialState: 0)
        MediaTestURLProtocol.setHandler { req in
            let path = req.url?.path ?? ""
            if path.hasPrefix("/api/tg/prewarm/") {
                prewarmRequestCount.withLock { $0 += 1 }
                let resp = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (resp, Data("{\"ok\":true}".utf8))
            }
            if path.hasPrefix("/api/tg/storyboard/") {
                storyboardRequestCount.withLock { $0 += 1 }
                let resp = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 202,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                let body = #"{"status":"generating","cacheKey":"k","duration":60,"thumbWidth":160,"thumbHeight":90,"cols":0,"rows":0,"count":0,"intervalSeconds":0,"sheetUrl":null,"frames":[]}"#
                return (resp, Data(body.utf8))
            }
            // Return 404 for /api/tg/media-ticket so AetherEngine client prewarm stays offline in unit tests.
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 404,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (resp, Data("{\"error\":\"offline-test\"}".utf8))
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

        let firstDeadline = Date().addingTimeInterval(2.0)
        while Date() < firstDeadline && (prewarmRequestCount.withLock { $0 } < 2 || storyboardRequestCount.withLock { $0 } < 2) {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(prewarmRequestCount.withLock { $0 }, 2)
        XCTAssertEqual(storyboardRequestCount.withLock { $0 }, 2)

        // After 30s cooldown expires (and the first in-flight prewarm Task's defer clears inFlightPrewarmKeys),
        // the same video can be prewarmed again.
        let retriggerDeadline = Date().addingTimeInterval(2.0)
        var retriggered = store.triggerPrewarmVideo(chatId: -1001, messageId: 42, now: t0.addingTimeInterval(31))
        while !retriggered && Date() < retriggerDeadline {
            try await Task.sleep(for: .milliseconds(20))
            retriggered = store.triggerPrewarmVideo(chatId: -1001, messageId: 42, now: t0.addingTimeInterval(31))
        }
        XCTAssertTrue(retriggered, "Prewarm must be allowed again once 30s cooldown expires and prior task settles")
        let secondDeadline = Date().addingTimeInterval(2.0)
        while Date() < secondDeadline && (prewarmRequestCount.withLock { $0 } < 3 || storyboardRequestCount.withLock { $0 } < 3) {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(prewarmRequestCount.withLock { $0 }, 3)
        XCTAssertEqual(storyboardRequestCount.withLock { $0 }, 3)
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
        let coord = RelayAetherPlaybackCoordinator()
        weak var weakOwner: CoordinatorCallbackOwner?
        do {
            let owner = CoordinatorCallbackOwner()
            weakOwner = owner
            coord.onTimeUpdate = { _, _, _ in _ = owner.tag }
            coord.onDurationChanged = { _ in _ = owner.tag }
            coord.onBufferedTimeUpdate = { _ in _ = owner.tag }
            coord.onBufferingChanged = { _ in _ = owner.tag }
            coord.onPlaybackStateChanged = { _ in _ = owner.tag }
            coord.onTelemetryUpdate = { _, _ in _ = owner.tag }
            coord.onError = { _, _ in _ = owner.tag }
            coord.onStallTimeout = { _ in _ = owner.tag }
            coord.onPlaybackEnded = { _ = owner.tag }
            coord.onPlaybackPausedExternally = { _ = owner.tag }
            coord.onPlaybackResumedExternally = { _ = owner.tag }
            coord.onPiPStarted = { _ = owner.tag }
            coord.onPiPStopped = { _ = owner.tag }
            coord.onRestoreFromPiP = { _ = owner.tag }
        }
        XCTAssertNotNil(weakOwner, "Callbacks should retain owner before stop()")
        coord.stop()
        XCTAssertNil(weakOwner, "RelayAetherPlaybackCoordinator.stop() must clear all callback closures to break retain cycles")

        // Verify detachForPiP clears view callbacks immediately while preserving PiP restore/stop callbacks until stopActivePiP()
        let pipCoord = RelayAetherPlaybackCoordinator()
        weak var weakViewOwner: CoordinatorCallbackOwner?
        weak var weakPiPHostOwner: CoordinatorCallbackOwner?
        do {
            let viewOwner = CoordinatorCallbackOwner()
            let pipHostOwner = CoordinatorCallbackOwner()
            weakViewOwner = viewOwner
            weakPiPHostOwner = pipHostOwner
            pipCoord.onTimeUpdate = { _, _, _ in _ = viewOwner.tag }
            pipCoord.onError = { _, _ in _ = viewOwner.tag }
            pipCoord.detachForPiP(
                onRestore: { _ = pipHostOwner.tag },
                onStopped: { _ = pipHostOwner.tag }
            )
        }
        XCTAssertNil(weakViewOwner, "detachForPiP() must release view-scoped callbacks immediately")
        XCTAssertNotNil(weakPiPHostOwner, "detachForPiP() should keep PiP host callbacks while PiP is active")
        XCTAssertTrue(RelayAetherPlaybackCoordinator.activePiPCoordinator === pipCoord)
        RelayAetherPlaybackCoordinator.stopActivePiP()
        XCTAssertNil(RelayAetherPlaybackCoordinator.activePiPCoordinator)
        XCTAssertNil(weakPiPHostOwner, "stopActivePiP() must tear down PiP host callbacks")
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

    // MARK: - Storyboard 0ms Sprite Cropping, Retina Scale & Binary Search

    @MainActor
    func testRelayStoryboardManifestDecodingAndPreviewProviderZeroMsCroppingRetinaScaleAndBinarySearch() throws {
        // 1. Decode exact server JSON contract for ready / generating / unavailable manifests
        let readyJSON = """
        {
          "status": "ready",
          "cacheKey": "doc_123456789",
          "duration": 40,
          "thumbWidth": 160,
          "thumbHeight": 90,
          "cols": 2,
          "rows": 2,
          "count": 4,
          "intervalSeconds": 10,
          "sheetUrl": "/api/tg/storyboard/-1001/77/sheet.jpg",
          "frames": [
            { "time": 20, "x": 0, "y": 90, "w": 160, "h": 90 },
            { "time": 0, "x": 0, "y": 0, "w": 160, "h": 90 },
            { "time": 30, "x": 160, "y": 90, "w": 160, "h": 90 },
            { "time": 10, "x": 160, "y": 0, "w": 160, "h": 90 }
          ]
        }
        """
        let readyManifest = try JSONDecoder().decode(RelayStoryboardManifest.self, from: Data(readyJSON.utf8))
        XCTAssertTrue(readyManifest.isReady)
        XCTAssertFalse(readyManifest.isGenerating)
        XCTAssertFalse(readyManifest.isUnavailable)
        XCTAssertEqual(readyManifest.cacheKey, "doc_123456789")
        XCTAssertEqual(readyManifest.cols, 2)
        XCTAssertEqual(readyManifest.rows, 2)
        XCTAssertEqual(readyManifest.count, 4)
        XCTAssertEqual(readyManifest.sheetUrl, "/api/tg/storyboard/-1001/77/sheet.jpg")

        let generatingJSON = #"{"status":"generating","cacheKey":"doc_1","duration":60,"thumbWidth":160,"thumbHeight":90,"cols":0,"rows":0,"count":0,"intervalSeconds":0,"sheetUrl":null,"frames":[]}"#
        let generatingManifest = try JSONDecoder().decode(RelayStoryboardManifest.self, from: Data(generatingJSON.utf8))
        XCTAssertTrue(generatingManifest.isGenerating)
        XCTAssertFalse(generatingManifest.isReady)
        XCTAssertNil(generatingManifest.sheetUrl)

        let unavailableManifest = try JSONDecoder().decode(RelayStoryboardManifest.self, from: Data("{}".utf8))
        XCTAssertTrue(unavailableManifest.isUnavailable)
        XCTAssertFalse(unavailableManifest.isReady)

        // 2. Pure binary search boundary and tie-break checks
        let sortedFrames = readyManifest.frames.sorted { $0.time < $1.time }
        XCTAssertNil(RelayStoryboardPreviewProvider.nearestFrameIndex(for: 5.0, in: []))
        XCTAssertEqual(RelayStoryboardPreviewProvider.nearestFrameIndex(for: -5.0, in: sortedFrames), 0)
        XCTAssertEqual(RelayStoryboardPreviewProvider.nearestFrameIndex(for: .nan, in: sortedFrames), 0)
        XCTAssertEqual(RelayStoryboardPreviewProvider.nearestFrameIndex(for: 0.0, in: sortedFrames), 0)
        XCTAssertEqual(RelayStoryboardPreviewProvider.nearestFrameIndex(for: 4.9, in: sortedFrames), 0)
        XCTAssertEqual(RelayStoryboardPreviewProvider.nearestFrameIndex(for: 5.0, in: sortedFrames), 0)
        XCTAssertEqual(RelayStoryboardPreviewProvider.nearestFrameIndex(for: 5.1, in: sortedFrames), 1)
        XCTAssertEqual(RelayStoryboardPreviewProvider.nearestFrameIndex(for: 14.0, in: sortedFrames), 1)
        XCTAssertEqual(RelayStoryboardPreviewProvider.nearestFrameIndex(for: 22.0, in: sortedFrames), 2)
        XCTAssertEqual(RelayStoryboardPreviewProvider.nearestFrameIndex(for: 999.0, in: sortedFrames), 3)

        // 3. 1x pixel-space sprite sheet slicing + index cache identity
        let sprite1x = makeFourTileSpriteSheet(scale: 1.0)
        let provider = RelayStoryboardPreviewProvider()
        XCTAssertFalse(provider.isReady)
        let revBefore = provider.revision

        provider.load(manifest: readyManifest, spriteSheet: sprite1x)
        XCTAssertTrue(provider.isReady)
        XCTAssertEqual(provider.frameCount, 4)
        XCTAssertEqual(provider.cacheKey, "doc_123456789")
        XCTAssertGreaterThan(provider.revision, revBefore)

        let slice0 = try XCTUnwrap(provider.frame(at: 0.5))
        let slice1 = try XCTUnwrap(provider.frame(at: 10.2))
        let slice2 = try XCTUnwrap(provider.frame(at: 20.1))
        let slice3 = try XCTUnwrap(provider.frame(at: 35.0))
        XCTAssertEqual(provider.cachedSliceCount, 4)
        XCTAssertEqual(slice0.cgImage?.width, 160)
        XCTAssertEqual(slice0.cgImage?.height, 90)
        // Distinct tile colors verify accurate (x, y, w, h) cropping
        let pngs = try [slice0, slice1, slice2, slice3].map { try XCTUnwrap($0.pngData()) }
        XCTAssertEqual(Set(pngs).count, 4)
        // Repeated lookup returns exact cached UIImage instance (0ms cache hit)
        XCTAssertTrue(provider.frame(at: 1.0) === slice0)

        // 4. @2x Retina sprite sheet (point-space rects 320x180 over 640x360 pixels)
        let sprite2x = makeFourTileSpriteSheet(scale: 2.0)
        let retinaProvider = RelayStoryboardPreviewProvider(manifest: readyManifest, spriteSheet: sprite2x)
        let retinaSlice1 = try XCTUnwrap(retinaProvider.frame(at: 10.0))
        XCTAssertEqual(retinaSlice1.scale, 2.0, accuracy: 0.001)
        XCTAssertEqual(retinaSlice1.cgImage?.width, 320)
        XCTAssertEqual(retinaSlice1.cgImage?.height, 180)
        let retinaSlice2 = try XCTUnwrap(retinaProvider.frame(at: 20.0))
        XCTAssertNotEqual(retinaSlice1.pngData(), retinaSlice2.pngData())

        // 5. clear() releases slices and bumps revision
        let revBeforeClear = provider.revision
        provider.clear()
        XCTAssertFalse(provider.isReady)
        XCTAssertEqual(provider.frameCount, 0)
        XCTAssertEqual(provider.cachedSliceCount, 0)
        XCTAssertNil(provider.frame(at: 0))
        XCTAssertGreaterThan(provider.revision, revBeforeClear)
    }

    // MARK: - 3-Tier Video Thumbnail Provider (Storyboard -> Custom Extractor -> Cooldown Recovery -> Cancellation Safety)

    @MainActor
    func testRelayVideoThumbnailProviderThreeTierPrioritySoftCooldownRecoveryAndCancellationSafety() async throws {
        let clock = OSAllocatedUnfairLock<TimeInterval>(initialState: 100.0)
        let provider = RelayVideoThumbnailProvider(
            debounceDuration: .zero,
            maxConsecutiveFailures: 2,
            cacheCapacity: 64,
            extractorCooldownThreshold: 3,
            extractorCooldownBase: 1.0,
            extractorCooldownMax: 4.0,
            nowProvider: { clock.withLock { $0 } }
        )
        defer { provider.invalidate() }

        let extractedCG = try XCTUnwrap(makeSolidTestImage(color: .systemOrange).cgImage)
        let recoveredCG = try XCTUnwrap(makeSolidTestImage(color: .systemPurple).cgImage)
        let extractor = MockScrubFrameExtractor(cacheIdentifier: "stream-a", initialImage: extractedCG)

        // 1. Tier 2: Custom extractor populates 64-frame LRU and serves cache hits synchronously
        provider.configure(asset: nil, enableFramePreview: true, storyboardProvider: nil, frameExtractor: extractor)
        XCTAssertEqual(provider.activeResolutionTier, .customExtractor)

        provider.requestThumbnail(at: 10.0, duration: 120.0)
        await provider.waitForPendingTask()
        XCTAssertEqual(extractor.callCount, 1)
        let firstFrame = try XCTUnwrap(provider.currentThumbnail)
        XCTAssertEqual(provider.cachedBucketCount, 1)

        // Second request on same bucket hits LRU synchronously without calling extractor again
        provider.requestThumbnail(at: 10.0, duration: 120.0)
        XCTAssertEqual(extractor.callCount, 1)
        XCTAssertTrue(provider.currentThumbnail === firstFrame)

        // 2. Soft cooldown after 3 transient `nil` misses — NEVER permanently bricks and recovers after cooldown
        extractor.setNextImage(nil)
        for sec in [20.0, 30.0, 40.0] {
            provider.requestThumbnail(at: sec, duration: 120.0)
            await provider.waitForPendingTask()
        }
        XCTAssertEqual(extractor.callCount, 4)
        XCTAssertTrue(provider.isExtractorInCooldown)
        XCTAssertFalse(provider.isCircuitBroken, "Tier 2 extractor uses soft cooldown and must not permanently trip circuit breaker")

        // Request while still inside 1.0s cooldown window is suppressed without hitting extractor
        clock.withLock { $0 = 100.5 }
        provider.requestThumbnail(at: 50.0, duration: 120.0)
        await provider.waitForPendingTask()
        XCTAssertEqual(extractor.callCount, 4)

        // Advance clock past cooldown and restore frame availability -> auto-recovers
        clock.withLock { $0 = 102.0 }
        extractor.setNextImage(recoveredCG)
        provider.requestThumbnail(at: 50.0, duration: 120.0)
        await provider.waitForPendingTask()
        XCTAssertEqual(extractor.callCount, 5)
        XCTAssertFalse(provider.isExtractorInCooldown)
        XCTAssertEqual(provider.consecutiveFailureCount, 0)
        XCTAssertNotNil(provider.currentThumbnail)

        // 3. Tier 1: Ready storyboard takes 0ms priority over Tier 2 extractor live mid-session
        let storyboard = RelayStoryboardPreviewProvider()
        provider.configure(asset: nil, enableFramePreview: true, storyboardProvider: storyboard, frameExtractor: extractor)
        let manifest = RelayStoryboardManifest(
            status: "ready",
            cacheKey: "sb_tier1",
            duration: 120,
            thumbWidth: 160,
            thumbHeight: 90,
            cols: 2,
            rows: 2,
            count: 4,
            intervalSeconds: 30,
            sheetUrl: "/api/tg/storyboard/-1/1/sheet.jpg",
            frames: [
                RelayStoryboardFrame(time: 0, x: 0, y: 0, w: 160, h: 90),
                RelayStoryboardFrame(time: 30, x: 160, y: 0, w: 160, h: 90),
                RelayStoryboardFrame(time: 60, x: 0, y: 90, w: 160, h: 90),
                RelayStoryboardFrame(time: 90, x: 160, y: 90, w: 160, h: 90),
            ]
        )
        storyboard.load(manifest: manifest, spriteSheet: makeFourTileSpriteSheet(scale: 1.0))

        let callsBeforeStoryboard = extractor.callCount
        provider.requestThumbnail(at: 62.0, duration: 120.0)
        XCTAssertEqual(provider.activeResolutionTier, .storyboard)
        XCTAssertEqual(extractor.callCount, callsBeforeStoryboard, "Tier 1 storyboard must resolve in 0ms without invoking Tier 2 extractor")
        XCTAssertNotNil(provider.currentThumbnail)

        // 4. Cancellation/interruption error classification (must not count as decode failures)
        XCTAssertTrue(RelayVideoThumbnailProvider.isCancellationOrInterruptionError(CancellationError()))
        XCTAssertTrue(RelayVideoThumbnailProvider.isCancellationOrInterruptionError(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)))
        XCTAssertTrue(RelayVideoThumbnailProvider.isCancellationOrInterruptionError(NSError(domain: AVFoundationErrorDomain, code: AVError.Code.operationInterrupted.rawValue)))
        XCTAssertTrue(RelayVideoThumbnailProvider.isCancellationOrInterruptionError(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)))
        let wrappedCancel = NSError(
            domain: "WrapperDomain",
            code: 99,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)]
        )
        XCTAssertTrue(RelayVideoThumbnailProvider.isCancellationOrInterruptionError(wrappedCancel))
        XCTAssertFalse(RelayVideoThumbnailProvider.isCancellationOrInterruptionError(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)))
    }

    // MARK: - Seek Tolerance Config (Fast Keyframe vs Frame-Exact)

    func testRelayVideoSeekConfigTolerancesAndPreferredHelper() {
        XCTAssertEqual(RelayVideoSeekConfig.fastKeyframe.toleranceBeforeSeconds, 2.0)
        XCTAssertEqual(RelayVideoSeekConfig.fastKeyframe.toleranceAfterSeconds, 2.0)
        XCTAssertFalse(RelayVideoSeekConfig.fastKeyframe.isExact)
        XCTAssertEqual(RelayVideoSeekConfig.fastKeyframe.toleranceBefore, CMTime(seconds: 2.0, preferredTimescale: 600))
        XCTAssertEqual(RelayVideoSeekConfig.fastKeyframe.toleranceAfter, CMTime(seconds: 2.0, preferredTimescale: 600))

        XCTAssertEqual(RelayVideoSeekConfig.exact.toleranceBeforeSeconds, 0.0)
        XCTAssertEqual(RelayVideoSeekConfig.exact.toleranceAfterSeconds, 0.0)
        XCTAssertTrue(RelayVideoSeekConfig.exact.isExact)
        XCTAssertEqual(RelayVideoSeekConfig.exact.toleranceBefore, .zero)
        XCTAssertEqual(RelayVideoSeekConfig.exact.toleranceAfter, .zero)

        XCTAssertEqual(RelayVideoSeekConfig.preferred(exact: false), .fastKeyframe)
        XCTAssertEqual(RelayVideoSeekConfig.preferred(exact: true), .exact)

        let sanitized = RelayVideoSeekConfig(toleranceBeforeSeconds: -5.0, toleranceAfterSeconds: .nan)
        XCTAssertEqual(sanitized.toleranceBeforeSeconds, 0.0)
        XCTAssertEqual(sanitized.toleranceAfterSeconds, 0.0)
        XCTAssertTrue(sanitized.isExact)
    }

    // MARK: - AetherEngine Space-for-Time Configuration Presets, Telemetry Bridge & Coordinator State

    func testRelayAetherLoadConfigurationPresetsAutoDetectAndLoadOptionsMapping() throws {
        // 1. Telegram sparse-range preset (space-for-time full VOD disk prebuffer)
        let tgSparse = RelayAetherLoadConfiguration.preset(
            .telegramSparseRange,
            httpHeaders: ["X-Relay-Test": "1"],
            autoplay: true,
            declaredDurationSeconds: 180.0
        )
        XCTAssertFalse(tgSparse.nativeRemoteHLS)
        XCTAssertFalse(tgSparse.sequentialOrigin)
        XCTAssertEqual(tgSparse.forwardBufferSegments, Int.max)
        XCTAssertEqual(tgSparse.vodSegmentDuration, 2.0)
        XCTAssertTrue(tgSparse.vodStartsPromptly)
        XCTAssertTrue(tgSparse.progressiveSegmentDelivery)
        XCTAssertTrue(tgSparse.retainsSessionCacheAfterStop)
        XCTAssertEqual(tgSparse.probesize, 512 * 1024)
        XCTAssertEqual(tgSparse.maxAnalyzeDuration, 800_000)
        XCTAssertEqual(tgSparse.sourceTailPrefetchBytes, 256 * 1024)

        let tgOpts = tgSparse.makeLoadOptions()
        XCTAssertEqual(tgOpts.httpHeaders, ["X-Relay-Test": "1"])
        XCTAssertFalse(tgOpts.nativeRemoteHLS)
        XCTAssertEqual(tgOpts.forwardBufferSegments, Int.max)
        XCTAssertEqual(tgOpts.vodSegmentDuration, 2.0)
        XCTAssertTrue(tgOpts.vodStartsPromptly)
        XCTAssertTrue(tgOpts.progressiveSegmentDelivery)
        XCTAssertTrue(tgOpts.retainsSessionCacheAfterStop)
        XCTAssertEqual(tgOpts.probesize, 512 * 1024)
        XCTAssertEqual(tgOpts.maxAnalyzeDuration, 800_000)
        XCTAssertEqual(tgOpts.sourceTailPrefetchBytes, 256 * 1024)
        XCTAssertEqual(tgOpts.declaredDurationSeconds, 180.0)
        XCTAssertEqual(tgOpts.softwarePacketCacheStorage, .automatic)
        XCTAssertTrue(tgOpts.autoplay)

        // 2. Telegram remux emergency fallback (sequential forward-only origin)
        let tgRemux = RelayAetherLoadConfiguration.preset(.telegramRemuxFallback)
        XCTAssertTrue(tgRemux.sequentialOrigin)
        XCTAssertFalse(tgRemux.retainsSessionCacheAfterStop)
        XCTAssertNil(tgRemux.sourceTailPrefetchBytes)
        XCTAssertTrue(tgRemux.makeLoadOptions().sequentialOrigin)

        // 3. Park remote HLS preset (`nativeRemoteHLS = true` bypass for ParkHLSCacheProxy / .m3u8)
        let parkHLS = RelayAetherLoadConfiguration.preset(
            .parkRemoteHLS,
            httpHeaders: ["Referer": "https://park.example/"]
        )
        XCTAssertTrue(parkHLS.nativeRemoteHLS)
        XCTAssertEqual(parkHLS.nativeRemoteHLSReadinessBudgetSeconds, 45.0)
        XCTAssertFalse(parkHLS.generatesBackgroundScrubPreviews)
        let hlsOpts = parkHLS.makeLoadOptions()
        XCTAssertTrue(hlsOpts.nativeRemoteHLS)
        XCTAssertEqual(hlsOpts.httpHeaders["Referer"], "https://park.example/")

        // 4. Park direct stream & local file presets
        let parkDirect = RelayAetherLoadConfiguration.preset(.parkDirectStream)
        XCTAssertFalse(parkDirect.nativeRemoteHLS)
        XCTAssertEqual(parkDirect.probesize, 1_024 * 1024)
        XCTAssertEqual(parkDirect.maxAnalyzeDuration, 1_200_000)
        XCTAssertTrue(parkDirect.generatesBackgroundScrubPreviews)

        let local = RelayAetherLoadConfiguration.preset(.localFile)
        XCTAssertTrue(local.httpHeaders.isEmpty)
        XCTAssertNil(local.probesize)
        XCTAssertNil(local.maxAnalyzeDuration)
        XCTAssertFalse(local.retainsSessionCacheAfterStop)

        // 5. Never forward `0` to FFmpeg `maxAnalyzeDuration` / `probesize` or NaN to `declaredDurationSeconds`
        let sanitized = RelayAetherLoadConfiguration(
            probesize: 0,
            maxAnalyzeDuration: 0,
            sourceTailPrefetchBytes: -128,
            declaredDurationSeconds: .nan
        )
        XCTAssertNil(sanitized.probesize)
        XCTAssertNil(sanitized.maxAnalyzeDuration)
        XCTAssertNil(sanitized.sourceTailPrefetchBytes)
        XCTAssertNil(sanitized.declaredDurationSeconds)
        XCTAssertNil(sanitized.makeLoadOptions().maxAnalyzeDuration)

        // 6. Auto-detection routes file URLs, `.m3u8`, and direct streams accurately
        let fileAuto = RelayAetherLoadConfiguration.autoDetect(url: URL(fileURLWithPath: "/tmp/demo.mp4"))
        XCTAssertFalse(fileAuto.nativeRemoteHLS)
        XCTAssertFalse(fileAuto.retainsSessionCacheAfterStop)

        let hlsAuto = RelayAetherLoadConfiguration.autoDetect(
            url: try XCTUnwrap(URL(string: "http://127.0.0.1:45000/s/abc/pl/p0.m3u8"))
        )
        XCTAssertTrue(hlsAuto.nativeRemoteHLS)

        let directAuto = RelayAetherLoadConfiguration.autoDetect(
            url: try XCTUnwrap(URL(string: "https://cdn.example.com/movie.mkv"))
        )
        XCTAssertFalse(directAuto.nativeRemoteHLS)
        XCTAssertTrue(directAuto.retainsSessionCacheAfterStop)
    }

    @MainActor
    func testRelayAetherTelemetryBridgeLiveSpeedTrackerAndCoordinatorControls() {
        // 1. Telemetry unit conversions (Mbps -> B/s and bps) & nil handling
        XCTAssertEqual(RelayAetherTelemetryBridge.bytesPerSecond(fromMbps: 8.0) ?? 0, 1_000_000.0, accuracy: 0.01)
        XCTAssertNil(RelayAetherTelemetryBridge.bytesPerSecond(fromMbps: nil))
        XCTAssertNil(RelayAetherTelemetryBridge.bytesPerSecond(fromMbps: 0))
        XCTAssertNil(RelayAetherTelemetryBridge.bytesPerSecond(fromMbps: -2.0))
        XCTAssertNil(RelayAetherTelemetryBridge.bytesPerSecond(fromMbps: .nan))
        XCTAssertNil(RelayAetherTelemetryBridge.bytesPerSecond(fromMbps: .infinity))

        XCTAssertEqual(RelayAetherTelemetryBridge.bitsPerSecond(fromMbps: 2.5) ?? 0, 2_500_000.0, accuracy: 0.01)
        XCTAssertNil(RelayAetherTelemetryBridge.bitsPerSecond(fromMbps: nil))
        XCTAssertEqual(RelayAetherTelemetryBridge.sample(from: nil, route: .loopback), .idle)
        XCTAssertEqual(RelayAetherTelemetryBridge.sample(from: nil, route: .remoteBypass), .idle)

        // 2. RelayThroughputEstimator.recordInstantRate EMA + stall zeroing
        var estimator = RelayThroughputEstimator(smoothingAlpha: 0.5, stallTimeout: 2.0)
        XCTAssertEqual(estimator.recordInstantRate(2_000_000, at: 10.0), 2_000_000, accuracy: 0.01)
        XCTAssertEqual(estimator.recordInstantRate(4_000_000, at: 10.5), 3_000_000, accuracy: 0.01)
        // Idle past stallTimeout zeros out cleanly
        XCTAssertEqual(estimator.recordInstantRate(0, at: 13.0), 0.0, accuracy: 0.01)

        // 3. RelayLiveSpeedTracker external push & cumulative byte feeds
        let tracker = RelayLiveSpeedTracker()
        tracker.ingestExternalThroughput(bytesPerSecond: 1_572_864, at: 20.0) // 1.5 MB/s
        XCTAssertEqual(tracker.bytesPerSecond, 1_572_864, accuracy: 1.0)
        XCTAssertEqual(tracker.formattedSpeed, "1.5 MB/s")

        tracker.reset()
        XCTAssertEqual(tracker.bytesPerSecond, 0)
        XCTAssertNil(tracker.formattedSpeed)

        tracker.ingestExternalTotalBytes(1_048_576, at: 30.0)
        tracker.ingestExternalTotalBytes(3_145_728, at: 31.0) // +2.0 MB in 1.0s
        XCTAssertEqual(tracker.bytesPerSecond, 2_097_152, accuracy: 1.0)
        XCTAssertEqual(tracker.formattedSpeed, "2.0 MB/s")

        // 4. Coordinator state: gravity, preferredRate, temporary boost, remux offset math & nil telemetry
        let coord = RelayAetherPlaybackCoordinator()
        defer { coord.stop() }
        coord.bindSpeedTracker(tracker)

        XCTAssertEqual(coord.videoGravity, .resizeAspect)
        coord.videoGravity = .resizeAspectFill
        XCTAssertEqual(coord.videoGravity, .resizeAspectFill)

        coord.setPreferredRate(1.5)
        XCTAssertEqual(coord.preferredRate, 1.5, accuracy: 0.001)
        XCTAssertEqual(coord.effectiveRate, 1.5, accuracy: 0.001)

        coord.beginTemporaryBoost(rate: 2.0)
        XCTAssertEqual(coord.temporaryBoostRate ?? 0, 2.0, accuracy: 0.001)
        XCTAssertEqual(coord.effectiveRate, 2.0, accuracy: 0.001)
        coord.endTemporaryBoost(restorePlaying: true)
        XCTAssertNil(coord.temporaryBoostRate)
        XCTAssertEqual(coord.effectiveRate, 1.5, accuracy: 0.001)

        coord.isUsingRemux = true
        coord.remuxBaseOffset = 45.0
        coord.lastKnownDuration = 300.0
        _ = coord.processClockTimeUpdate(12.5, now: 50.0)
        XCTAssertEqual(coord.effectiveCurrentSeconds, 57.5, accuracy: 0.01)
        XCTAssertEqual(coord.effectiveDurationSeconds, 300.0, accuracy: 0.01)

        XCTAssertEqual(coord.ingestLiveTelemetry(nil, route: .loopback, now: 60.0), 0.0, accuracy: 0.01)
        XCTAssertNil(coord.formattedLiveSpeed)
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

    private func makeFourTileSpriteSheet(scale: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 320, height: 180), format: format)
        return renderer.image { ctx in
            UIColor.systemRed.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
            UIColor.systemGreen.setFill()
            ctx.fill(CGRect(x: 160, y: 0, width: 160, height: 90))
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 90, width: 160, height: 90))
            UIColor.systemYellow.setFill()
            ctx.fill(CGRect(x: 160, y: 90, width: 160, height: 90))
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
