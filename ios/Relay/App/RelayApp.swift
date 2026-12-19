import SwiftUI
import UIKit

final class RelayAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Register UNUserNotificationCenter delegate at launch so cold-start notification taps are never dropped.
        NotificationManager.shared.configure()
        return true
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        RelayOrientationLock.supportedInterfaceOrientations(for: window)
    }
}

@main
struct RelayApp: App {
    @UIApplicationDelegateAdaptor(RelayAppDelegate.self) private var appDelegate
    @State private var store: AppStore
    @State private var wuwaStore: WuwaStore
    @State private var zzzStore: ZzzStore
    @State private var silverStore: SilverStore
    @State private var tgStore: TgStore
    @State private var parkStore: ParkStore
    @AppStorage(SettingsKey.appearance) private var appearance: AppearanceMode = .system

    init() {
        UserDefaults.standard.register(defaults: [
            SettingsKey.haptics: true,
            SettingsKey.errorNotifications: true,
        ])
        // Editorial serif large titles (New York) for a calm, premium navigation feel.
        let large = UIFont.systemFont(ofSize: 34, weight: .bold)
        if let serif = large.fontDescriptor.withDesign(.serif) {
            UINavigationBar.appearance().largeTitleTextAttributes = [.font: UIFont(descriptor: serif, size: 34)]
        }

        // Synchronous composition root: wire all store dependencies before any `.task` runs (eliminates startup races).
        let appStore = AppStore()
        let wuwa = WuwaStore()
        let zzz = ZzzStore()
        let silver = SilverStore()
        let tg = TgStore()
        let park = ParkStore()

        appStore.tgStore = tg
        wuwa.relayAPIProvider = { [weak appStore] in appStore?.api }
        wuwa.onBanner = { [weak appStore] message, isError in
            appStore?.showBanner(message, isError: isError)
        }
        zzz.relayAPIProvider = { [weak appStore] in appStore?.api }
        zzz.onBanner = { [weak appStore] message, isError in
            appStore?.showBanner(message, isError: isError)
        }
        silver.relayAPIProvider = { [weak appStore] in appStore?.api }
        silver.localAPIProvider = { [weak appStore] in appStore?.localApi }
        silver.onBanner = { [weak appStore] message, isError in
            appStore?.showBanner(message, isError: isError)
        }
        tg.relayAPIProvider = { [weak appStore] in appStore?.api }
        tg.onBanner = { [weak appStore] message, isError in
            appStore?.showBanner(message, isError: isError)
        }
        park.onBanner = { [weak appStore] message, isError in
            appStore?.showBanner(message, isError: isError)
        }

        // Register external module caches into the shared cache coordinator for unified Settings stats & clearing.
        SharedCacheCoordinator.shared.register(
            id: "wuwa.images",
            usageBytes: { await SharedCacheCoordinator.cachesSubdirectoryBytes(named: "WuwaArtCache") },
            clear: { await WuwaImageCache.shared.clear() }
        )
        SharedCacheCoordinator.shared.register(
            id: "zzz.images",
            usageBytes: { await SharedCacheCoordinator.cachesSubdirectoryBytes(named: "ZzzArtCache") },
            clear: { await ZzzImageCache.shared.clear() }
        )
        SharedCacheCoordinator.shared.register(
            id: "silver.images",
            usageBytes: { await SharedCacheCoordinator.cachesSubdirectoryBytes(named: "SilverArtCache") },
            clear: { await SilverImageCache.shared.clear() }
        )
        TgImageCache.registerWithSharedCoordinator()
        ParkImageLoader.registerWithCacheCoordinator()
        ParkHLSCacheProxy.registerWithCacheCoordinator()
        SharedCacheCoordinator.shared.register(
            id: "core.previews",
            usageBytes: { await AttachmentFileCache.shared.diskUsageBytes() },
            clear: { await AttachmentFileCache.shared.clearAndWait() }
        )

        _store = State(initialValue: appStore)
        _wuwaStore = State(initialValue: wuwa)
        _zzzStore = State(initialValue: zzz)
        _silverStore = State(initialValue: silver)
        _tgStore = State(initialValue: tg)
        _parkStore = State(initialValue: park)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
                .environment(wuwaStore)
                .environment(zzzStore)
                .environment(silverStore)
                .environment(tgStore)
                .environment(parkStore)
                .onAppear {
                    appearance.applyToWindows()
                }
                .onChange(of: appearance) { _, mode in
                    mode.applyToWindows()
                }
                .onOpenURL { url in
                    store.handleDeepLink(url)
                }
        }
    }
}

struct RootView: View {
    @Environment(AppStore.self) private var store
    @Environment(WuwaStore.self) private var wuwaStore
    @Environment(ZzzStore.self) private var zzzStore
    @Environment(SilverStore.self) private var silverStore
    @Environment(ParkStore.self) private var parkStore
    @Environment(\.scenePhase) private var scenePhase

    private var pairingAlertTitle: String {
        guard let req = store.pendingPairing else { return "" }
        return req.isLocal ? "连接到新的局域网电脑节点？" : "连接到新的 Relay 服务端？"
    }

    var body: some View {
        // Super-app shell is always accessible so local modules (Games / Park) work without requiring server pairing.
        SessionListView()
            .relayBannerOverlay()
            .task(id: "\(store.isPaired)|\(store.serverURLString)|\(store.isLocalNodeConfigured)|\(store.localServerURLString)") {
                await store.start()
                if store.isPaired {
                    if wuwaStore.hasBootstrapped {
                        await wuwaStore.syncFromRelayServer()
                    }
                    if zzzStore.hasBootstrapped {
                        await zzzStore.syncFromRelayServer()
                    }
                    if silverStore.hasBootstrapped {
                        await silverStore.syncFromRelayServer()
                    }
                }
                if store.isLocalNodeConfigured, silverStore.hasBootstrapped {
                    await silverStore.refreshLocalNodeStatus()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                store.scenePhaseChanged(phase)
                parkStore.handleScenePhase(phase)
            }
            .overlay {
                if parkStore.shouldShowBackgroundShield(scenePhase: scenePhase, activeHomeSection: store.homeSection) {
                    ZStack {
                        Rectangle()
                            .fill(.ultraThinMaterial)
                            .ignoresSafeArea()
                        VStack(spacing: 12) {
                            Image(systemName: "lock.shield.fill")
                                .font(.system(size: 36, weight: .semibold))
                                .foregroundStyle(ParkTheme.tint)
                            Text("Relay 隐私防窥保护中")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Palette.textSecondary)
                        }
                    }
                    .transition(.opacity)
                }
            }
            .alert(
                pairingAlertTitle,
                isPresented: Binding(
                    get: { store.pendingPairing != nil },
                    set: { presented in
                        if !presented { store.pendingPairing = nil }
                    }
                ),
                presenting: store.pendingPairing
            ) { request in
                Button("连接") {
                    Task { await store.confirmPairing(request) }
                }
                Button("取消", role: .cancel) {}
            } message: { request in
                if request.isLocal {
                    if request.isPrivateLANHost {
                        Text("\(request.serverURL)\n该节点仅用于局域网 Agent 会话，访问令牌将保存在系统钥匙串中。")
                    } else {
                        Text("\(request.serverURL)\n警告：该地址不是局域网/私有网络地址，请确认来源完全可信后再连接。令牌将保存在系统钥匙串中。")
                    }
                } else {
                    Text("\(request.serverURL)\n令牌将安全保存在系统钥匙串中。")
                }
            }
    }
}

struct BannerOverlayModifier: ViewModifier {
    @Environment(AppStore.self) private var store

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            if let banner = store.banner {
                BannerView(banner: banner)
                    .padding(.top, 4)
                    .padding(.horizontal, 20)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .onTapGesture {
                        if let cid = banner.tavernCharacterId {
                            store.pendingOpenTavernCharacterId = cid
                        } else if let sid = banner.sessionId {
                            store.requestOpenSession(sid)
                        }
                        withAnimation(.easeOut(duration: 0.2)) { store.banner = nil }
                    }
            }
        }
    }
}

extension View {
    /// Mounts the shared top toast/error banner inside root views and modal sheets so errors are never obscured.
    func relayBannerOverlay() -> some View {
        modifier(BannerOverlayModifier())
    }
}

struct BannerView: View {
    var banner: Banner

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(banner.isError ? Palette.danger : Palette.success)
                .font(.system(size: 15, weight: .semibold))
            Text(banner.message)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .glassCapsule()
        .overlay(
            Capsule()
                .stroke(banner.isError ? Palette.danger.opacity(0.45) : Color.clear, lineWidth: 0.9)
        )
        .shadow(color: banner.isError ? Palette.danger.opacity(0.18) : .clear, radius: 12, y: 4)
        .accessibilityElement(children: .combine)
    }
}
