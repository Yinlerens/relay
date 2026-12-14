import SwiftUI

struct ZzzRootView: View {
    @Environment(ZzzStore.self) private var zzz
    @Binding var showSettings: Bool
    var gameSelection: Binding<GameModule>? = nil

    @State private var path = NavigationPath()
    @State private var showAccountSheet = false
    @State private var showLoginSheet = false

    var body: some View {
        NavigationStack(path: $path) {
            ZzzRolesView(
                onRequestLogin: { showLoginSheet = true },
                onOpenAccount: { showAccountSheet = true }
            )
            .background(AmbientBackground(tint: ZzzStyle.accent))
            .navigationTitle("绝区零")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showSettings = true
                        Haptics.tap()
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("设置")
                }

                if let gameSelection {
                    ToolbarItem(placement: .principal) {
                        GameModuleSwitcherPill(selection: gameSelection)
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    if zzz.session != nil {
                        Button {
                            Haptics.tap()
                            Task { await zzz.refreshRoster(hydrateDetails: false) }
                        } label: {
                            if zzz.isSyncing {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .disabled(zzz.isSyncing)
                        .accessibilityLabel("同步代理人列表")
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showAccountSheet = true
                        Haptics.tap()
                    } label: {
                        Image(systemName: zzz.session == nil ? "person.crop.circle.badge.exclamationmark" : "person.crop.circle")
                    }
                    .accessibilityLabel("米游社账号")
                }
            }
            .navigationDestination(for: ZzzRoute.self) { route in
                switch route {
                case .agentDetail(let agentId):
                    ZzzAgentDetailView(agentId: agentId)
                        .toolbar(.hidden, for: .tabBar)
                }
            }
        }
        .task {
            await zzz.bootstrapIfNeeded()
        }
        .sheet(isPresented: $showAccountSheet) {
            ZzzAccountSheet(
                onOpenLogin: {
                    showAccountSheet = false
                    showLoginSheet = true
                }
            )
        }
        .sheet(isPresented: $showLoginSheet) {
            ZzzLoginSheet()
        }
    }
}
