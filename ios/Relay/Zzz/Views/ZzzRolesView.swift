import SwiftUI

/// Minimalist 4-column agent roster in reverse order (newest agents first):
/// avatar + top-right Mindscape badge + subtle grade tag when cached, pushing directly to `ZzzAgentDetailView`.
struct ZzzRolesView: View {
    @Environment(ZzzStore.self) private var zzz
    var onRequestLogin: () -> Void
    var onOpenAccount: () -> Void

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 4)

    private var displayedAgents: [ZzzAgentBasic] {
        zzz.snapshot.agents
    }

    var body: some View {
        ScrollView {
            if !zzz.snapshot.loggedIn {
                loggedOutState
                    .padding(20)
            } else if displayedAgents.isEmpty {
                emptyState
                    .padding(20)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    accountHeaderBar

                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(displayedAgents) { agent in
                            NavigationLink(value: ZzzRoute.agentDetail(agent.id)) {
                                AgentAvatarTile(
                                    agent: agent,
                                    cachedScore: zzz.scoresByAgentId[agent.id]
                                )
                            }
                            .buttonStyle(.pressable)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 28)
            }
        }
        .refreshable {
            await zzz.refreshRoster(hydrateDetails: false)
        }
    }

    private var accountHeaderBar: some View {
        Button {
            Haptics.tap()
            onOpenAccount()
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(ZzzStyle.accent)
                    .frame(width: 7, height: 7)
                if let role = zzz.activeGameRole {
                    Text("\(role.nickname) · UID \(role.gameUid) · Lv.\(role.level)")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(1)
                } else {
                    Text("已绑定绝区零账号")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Palette.textSecondary)
                }
                Spacer()
                if let prog = zzz.hydrationProgressText {
                    Text("同步中 \(prog)")
                        .font(.system(size: 11.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(ZzzStyle.accent)
                } else {
                    Text("\(displayedAgents.count) 位代理人")
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(Palette.textTertiary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Palette.fieldFill)
            )
        }
        .buttonStyle(.pressable)
    }

    private var loggedOutState: some View {
        VStack(spacing: 14) {
            Image(systemName: "opticaldisc")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(ZzzStyle.accent)
            Text("登录米游社查看代理人")
                .font(RelayFont.display(20))
                .foregroundStyle(Palette.textPrimary)
            Text("同步国服 / 国际服代理人面板、音擎与驱动盘官方评分，并自动追踪每次换装历史。")
                .font(.system(size: 13.5))
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
            Button {
                Haptics.tap(.medium)
                onRequestLogin()
            } label: {
                Text("登录米游社账号")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(ZzzStyle.accentInk)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(ZzzStyle.accent))
            }
            .buttonStyle(.pressable)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .padding(.horizontal, 20)
        .cardSurface()
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            if zzz.isSyncing {
                ProgressView()
                Text("正在读取米游社代理人图鉴…")
                    .font(.system(size: 13.5))
                    .foregroundStyle(Palette.textSecondary)
            } else {
                Text("尚未同步到代理人数据")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Palette.textPrimary)
                Button("立即同步") {
                    Task { await zzz.refreshRoster(hydrateDetails: false) }
                }
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(ZzzStyle.accent)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .cardSurface()
    }
}

private struct AgentAvatarTile: View {
    var agent: ZzzAgentBasic
    var cachedScore: ZzzDiscLoadoutScore?

    var body: some View {
        let elColor = ZzzStyle.elementColor(elementType: agent.elementType, subElementType: agent.subElementType)
        let rarColor = ZzzStyle.rarityColor(agent.rarity)

        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .background(
                LinearGradient(
                    colors: [elColor.opacity(0.24), Palette.surfaceRaised],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .overlay {
                ZzzRemoteImage(
                    urlString: agent.avatarUrl,
                    fallbackText: agent.name,
                    tint: elColor,
                    contentMode: .fill
                )
            }
            .clipped()
            .overlay(alignment: .bottom) {
                LinearGradient(
                    colors: [.clear, Color.black.opacity(0.68)],
                    startPoint: .center,
                    endPoint: .bottom
                )
                .frame(height: 36)
            }
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 3) {
                    Text(agent.name)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if let cachedScore, cachedScore.totalValidHits > 0 {
                        Text(cachedScore.grade)
                            .font(.system(size: 9.5, weight: .heavy))
                            .foregroundStyle(ZzzStyle.gradeColor(cachedScore.grade))
                    } else {
                        Text("\(agent.level)")
                            .font(.system(size: 9.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 5)
            }
            .overlay(alignment: .topTrailing) {
                Text("\(agent.rank)影")
                    .font(.system(size: 10, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(rankBadgeColor(rank: agent.rank, elColor: elColor))
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(Color.white.opacity(0.32), lineWidth: 0.5)
                    )
                    .padding(4.5)
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(agent.rarity.uppercased() == "S" ? rarColor.opacity(0.55) : Palette.hairline, lineWidth: 0.9)
            )
            .accessibilityLabel("\(agent.name)，\(agent.rank)影，\(agent.level)级")
    }

    private func rankBadgeColor(rank: Int, elColor: Color) -> Color {
        if rank >= 6 { return Color(hex: 0xC27C12).opacity(0.94) }
        if rank >= 1 { return elColor.opacity(0.88) }
        return Color.black.opacity(0.62)
    }
}
