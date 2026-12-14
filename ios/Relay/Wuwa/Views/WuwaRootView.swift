import SwiftUI

struct WuwaRootView: View {
    @Environment(WuwaStore.self) private var wuwa
    @Binding var showSettings: Bool
    var gameSelection: Binding<GameModule>? = nil

    private enum ActiveSheet: Identifiable {
        case account
        case login
        case gachaImport

        var id: Int {
            switch self {
            case .account: return 0
            case .login: return 1
            case .gachaImport: return 2
            }
        }
    }

    @State private var path = NavigationPath()
    @State private var activeSheet: ActiveSheet? = nil
    @State private var pendingSheet: ActiveSheet? = nil

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                sectionSwitcher
                    .padding(.horizontal, 16)
                    .padding(.top, 2)
                    .padding(.bottom, 10)

                switch wuwa.section {
                case .roles:
                    WuwaRolesView(onRequestLogin: { activeSheet = .login })
                case .gacha:
                    WuwaGachaView(onOpenImport: { activeSheet = .gachaImport })
                case .calc:
                    WuwaCalcLabView(
                        onOpenResonator: { roleId in path.append(WuwaRoute.resonator(roleId)) },
                        onRequestLogin: { activeSheet = .login }
                    )
                }
            }
            .background(AmbientBackground(tint: Color(hex: 0x2B93CF)))
            .navigationTitle("鸣潮")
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
                    if wuwa.section == .gacha {
                        Button {
                            activeSheet = .gachaImport
                            Haptics.tap()
                        } label: {
                            Image(systemName: "square.and.arrow.down")
                        }
                        .accessibilityLabel("导入唤取记录")
                    } else if wuwa.session != nil {
                        Button {
                            Haptics.tap()
                            Task { await wuwa.refreshCommunity(forceDetails: true) }
                        } label: {
                            if wuwa.isSyncing {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .disabled(wuwa.isSyncing)
                        .accessibilityLabel("同步面板")
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        activeSheet = .account
                        Haptics.tap()
                    } label: {
                        Image(systemName: wuwa.session == nil ? "person.crop.circle.badge.exclamationmark" : "person.crop.circle")
                    }
                    .accessibilityLabel("库街区账号")
                }
            }
            .navigationDestination(for: WuwaRoute.self) { route in
                switch route {
                case .resonator(let roleId):
                    WuwaResonatorDetailView(roleId: roleId)
                        .toolbar(.hidden, for: .tabBar)
                }
            }
        }
        .task {
            await wuwa.bootstrapIfNeeded()
        }
        .sheet(item: $activeSheet, onDismiss: {
            if let next = pendingSheet {
                pendingSheet = nil
                activeSheet = next
            }
        }) { sheet in
            switch sheet {
            case .account:
                WuwaAccountSheet(
                    onOpenLogin: {
                        pendingSheet = .login
                        activeSheet = nil
                    },
                    onOpenGachaImport: {
                        pendingSheet = .gachaImport
                        activeSheet = nil
                    }
                )
            case .login:
                WuwaLoginSheet()
            case .gachaImport:
                WuwaGachaImportSheet()
            }
        }
    }

    private var sectionSwitcher: some View {
        @Bindable var bindable = wuwa
        return Picker("鸣潮模块", selection: $bindable.section) {
            ForEach(WuwaSection.allCases) { item in
                Text(item.title).tag(item)
            }
        }
        .pickerStyle(.segmented)
        .onChange(of: wuwa.section) { _, _ in
            Haptics.selection()
        }
    }
}
