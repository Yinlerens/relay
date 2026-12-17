import SwiftUI

enum GameModule: String, CaseIterable, Identifiable, Sendable {
    case wuwa
    case zzz
    case silver

    var id: String { rawValue }

    var title: String {
        switch self {
        case .wuwa: return "鸣潮"
        case .zzz: return "绝区零"
        case .silver: return "白银之城"
        }
    }

    var symbol: String {
        switch self {
        case .wuwa: return "waveform.circle.fill"
        case .zzz: return "opticaldisc.fill"
        case .silver: return "magnifyingglass.circle.fill"
        }
    }

    var accent: Color {
        switch self {
        case .wuwa: return Color(hex: 0x2B93CF)
        case .zzz: return ZzzStyle.accent
        case .silver: return SilverStyle.accentRaw
        }
    }
}

struct GameModuleSwitcherPill: View {
    @Binding var selection: GameModule

    var body: some View {
        HStack(spacing: 2) {
            ForEach(GameModule.allCases) { item in
                let active = selection == item
                Button {
                    guard selection != item else { return }
                    Haptics.selection()
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                        selection = item
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 11, weight: .semibold))
                        Text(item.title)
                            .font(.system(size: 12.5, weight: active ? .semibold : .medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(active ? Palette.textPrimary : Palette.textSecondary)
                    .padding(.horizontal, 8.5)
                    .padding(.vertical, 6)
                    .background {
                        if active {
                            Capsule(style: .continuous)
                                .fill(item.accent.opacity(0.22))
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .glassCapsule()
    }
}

struct GamesRootView: View {
    @Binding var showSettings: Bool
    @AppStorage(SettingsKey.selectedGame) private var selectedGame: GameModule = .wuwa

    var body: some View {
        ZStack {
            switch selectedGame {
            case .wuwa:
                WuwaRootView(
                    showSettings: $showSettings,
                    gameSelection: $selectedGame
                )
            case .zzz:
                ZzzRootView(
                    showSettings: $showSettings,
                    gameSelection: $selectedGame
                )
            case .silver:
                SilverRootView(
                    showSettings: $showSettings,
                    gameSelection: $selectedGame
                )
            }
        }
    }
}
