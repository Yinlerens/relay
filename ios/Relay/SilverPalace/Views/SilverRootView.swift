import SwiftUI

struct SilverRootView: View {
    @Environment(SilverStore.self) private var silver
    @Binding var showSettings: Bool
    var gameSelection: Binding<GameModule>? = nil

    private enum ActiveSheet: Identifiable {
        case data
        case gachaImport

        var id: Int {
            switch self {
            case .data: return 0
            case .gachaImport: return 1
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

                switch silver.section {
                case .characters:
                    SilverCharactersView(onOpenCharacter: { id in
                        path.append(SilverRoute.character(id))
                    })
                case .archive:
                    SilverArchiveView(onOpenMotive: { id in
                        path.append(SilverRoute.motive(id))
                    })
                case .gacha:
                    SilverGachaView(
                        onOpenImport: { activeSheet = .gachaImport },
                        onOpenCharacter: { id in path.append(SilverRoute.character(id)) },
                        onOpenMotive: { id in path.append(SilverRoute.motive(id)) }
                    )
                }
            }
            .background(AmbientBackground(tint: SilverStyle.accentRaw))
            .navigationTitle("白银之城")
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
                    if silver.section == .gacha {
                        Button {
                            activeSheet = .gachaImport
                            Haptics.tap()
                        } label: {
                            Image(systemName: "square.and.arrow.down")
                        }
                        .accessibilityLabel("导入破幕记录")
                    } else {
                        Button {
                            Haptics.tap()
                            Task { await silver.refreshCodex(force: true) }
                        } label: {
                            if silver.isLoadingCodex {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .disabled(silver.isLoadingCodex)
                        .accessibilityLabel("刷新图鉴")
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        activeSheet = .data
                        Haptics.tap()
                    } label: {
                        Image(systemName: "externaldrive.connected.to.line.below")
                    }
                    .accessibilityLabel("白银之城数据与同步")
                }
            }
            .navigationDestination(for: SilverRoute.self) { route in
                switch route {
                case .character(let characterId):
                    SilverCharacterDetailView(characterId: characterId)
                        .toolbar(.hidden, for: .tabBar)
                case .motive(let motiveId):
                    SilverMotiveDetailView(motiveId: motiveId)
                        .toolbar(.hidden, for: .tabBar)
                }
            }
        }
        .task {
            await silver.bootstrapIfNeeded()
        }
        .sheet(item: $activeSheet, onDismiss: {
            if let next = pendingSheet {
                pendingSheet = nil
                activeSheet = next
            }
        }) { sheet in
            switch sheet {
            case .data:
                SilverDataSheet(onOpenGachaImport: {
                    pendingSheet = .gachaImport
                    activeSheet = nil
                })
            case .gachaImport:
                SilverGachaImportSheet()
            }
        }
    }

    private var sectionSwitcher: some View {
        @Bindable var bindable = silver
        return Picker("白银之城模块", selection: $bindable.section) {
            ForEach(SilverSection.allCases) { item in
                Text(item.title).tag(item)
            }
        }
        .pickerStyle(.segmented)
        .onChange(of: silver.section) { _, _ in
            Haptics.selection()
        }
    }
}
