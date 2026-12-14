import SwiftUI

struct ZzzRootView: View {
    @Environment(ZzzStore.self) private var zzz
    @Binding var showSettings: Bool
    var gameSelection: Binding<GameModule>? = nil

    private enum ActiveSheet: Identifiable {
        case account
        case login

        var id: Int {
            switch self {
            case .account: return 0
            case .login: return 1
            }
        }
    }

    @State private var path = NavigationPath()
    @State private var activeSheet: ActiveSheet? = nil
    @State private var pendingSheet: ActiveSheet? = nil

    var body: some View {
        NavigationStack(path: $path) {
            ZzzRolesView(
                onRequestLogin: { activeSheet = .login },
                onOpenAccount: { activeSheet = .account }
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
                        activeSheet = .account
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
        .sheet(item: $activeSheet, onDismiss: {
            if let next = pendingSheet {
                pendingSheet = nil
                activeSheet = next
            }
        }) { sheet in
            switch sheet {
            case .account:
                ZzzAccountSheet(
                    onOpenLogin: {
                        pendingSheet = .login
                        activeSheet = nil
                    }
                )
            case .login:
                ZzzLoginSheet()
            }
        }
    }
}
