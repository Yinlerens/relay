import AVFoundation
import SwiftUI
import UIKit

/// Global runtime orientation policy consulted by `RelayAppDelegate` so fullscreen video players
/// (e.g. Telegram and Park video views) can unlock iPhone landscape without cross-module coupling.
@MainActor
enum RelayOrientationLock {
    static var allowLandscape = false

    static var isLandscape: Bool {
        activeWindowScene()?.effectiveGeometry.interfaceOrientation.isLandscape ?? false
    }

    static func supportedInterfaceOrientations(for window: UIWindow?) -> UIInterfaceOrientationMask {
        if UIDevice.current.userInterfaceIdiom == .pad {
            return .all
        }
        return allowLandscape ? .allButUpsideDown : .portrait
    }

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
        let isCurrentlyLandscape = scene.effectiveGeometry.interfaceOrientation.isLandscape
        requestOrientation(isCurrentlyLandscape ? .portrait : .landscapeRight)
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

/// Bare-metal `AVPlayerLayer` host view shared across video player modules.
final class RelayPlayerLayerUIView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer {
        layer as! AVPlayerLayer
    }
}

/// SwiftUI `UIViewRepresentable` wrapper around `RelayPlayerLayerUIView`.
struct RelayPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    var videoGravity: AVLayerVideoGravity = .resizeAspect
    var onLayerReady: (@MainActor (AVPlayerLayer) -> Void)? = nil

    func makeUIView(context: Context) -> RelayPlayerLayerUIView {
        let view = RelayPlayerLayerUIView()
        view.backgroundColor = .black
        view.playerLayer.player = player
        view.playerLayer.videoGravity = videoGravity
        onLayerReady?(view.playerLayer)
        return view
    }

    func updateUIView(_ uiView: RelayPlayerLayerUIView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
        if uiView.playerLayer.videoGravity != videoGravity {
            uiView.playerLayer.videoGravity = videoGravity
        }
    }
}
