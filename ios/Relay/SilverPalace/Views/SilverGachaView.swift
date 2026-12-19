import SwiftUI

struct SilverGachaView: View {
    @Environment(SilverStore.self) private var silver
    var onOpenImport: () -> Void
    var onOpenCharacter: (String) -> Void
    var onOpenMotive: (String) -> Void

    enum TabMode: String, CaseIterable, Identifiable {
        case history = "破幕记录"
        case planner = "抽数规划"
        var id: String { rawValue }
    }

    enum RecordFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case five = "五星"
        case fourPlus = "四星+"
        var id: String { rawValue }
    }

    @State private var mode: TabMode = .history
    @State private var recordFilter: RecordFilter = .all
    @State private var visibleRecordLimit = 50

    // Planner state
    @State private var currentTickets: Int = 20
    @State private var currentCrystals: Int = 4800
    @State private var targetCharacters: Int = 1
    @State private var targetMotives: Int = 1
    @State private var plannerCharPity: Int = 0
    @State private var plannerMotivePity: Int = 0
    @State private var hasSeededPlannerPity = false

    private var activePool: SilverPoolSummary? {
        silver.poolSummaries.first(where: { $0.poolId == silver.selectedPoolId })
            ?? silver.poolSummaries.first
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                Picker("破幕功能", selection: $mode) {
                    ForEach(TabMode.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: mode) { _, _ in Haptics.selection() }

                if mode == .history {
                    historySection
                } else {
                    plannerSection
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 2)
            .padding(.bottom, 28)
        }
        .onAppear {
            seedPlannerPityFromPools()
        }
        .onChange(of: silver.pulls.count) { _, _ in
            seedPlannerPityFromPools(force: true)
        }
        .refreshable {
            if silver.localAPIProvider?() != nil {
                await silver.scanFromLocalNode()
            } else {
                await silver.syncFromRelayServer(showToast: true)
            }
        }
    }

    private func seedPlannerPityFromPools(force: Bool = false) {
        guard force || !hasSeededPlannerPity else { return }
        if let limitedChar = silver.poolSummaries.first(where: { $0.poolId == 2001 }) {
            plannerCharPity = limitedChar.currentUpPity
            hasSeededPlannerPity = true
        }
        if let limitedMotive = silver.poolSummaries.first(where: { $0.poolId == 3001 }) {
            plannerMotivePity = limitedMotive.currentPity
            hasSeededPlannerPity = true
        }
    }

    private func maskedRoleId(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 4 else { return trimmed }
        return "\(trimmed.prefix(3))***\(trimmed.suffix(3))"
    }

    // MARK: - History Section

    @ViewBuilder
    private var historySection: some View {
        if let active = activePool {
            let roleId = silver.pulls.first?.roleId ?? ""

            HStack(spacing: 10) {
                Text(roleId.isEmpty ? "全池累计 \(silver.pulls.count) 抽" : "UID \(maskedRoleId(roleId)) · 共 \(silver.pulls.count) 抽")
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(Palette.textSecondary)

                Spacer()

                if silver.localAPIProvider?() != nil {
                    Button {
                        Haptics.tap()
                        Task { await silver.scanFromLocalNode() }
                    } label: {
                        if silver.isScanningLocal {
                            ProgressView().controlSize(.mini)
                        } else {
                            Label("电脑抓取", systemImage: "desktopcomputer.and.arrow.down")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                    }
                    .foregroundStyle(SilverStyle.accent)
                    .disabled(silver.isScanningLocal)
                }

                if silver.relayAPIProvider?() != nil {
                    Button {
                        Haptics.tap()
                        Task { await silver.syncFromRelayServer(showToast: true) }
                    } label: {
                        if silver.isSyncingCloud {
                            ProgressView().controlSize(.mini)
                        } else {
                            Label("云同步", systemImage: "arrow.triangle.2.circlepath")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                    }
                    .foregroundStyle(Palette.textSecondary)
                    .disabled(silver.isSyncingCloud)
                }
            }
            .padding(.horizontal, 4)

            // Pool pills
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(silver.poolSummaries) { pool in
                        let selected = pool.poolId == active.poolId
                        Button {
                            Haptics.selection()
                            silver.selectedPoolId = pool.poolId
                            visibleRecordLimit = 50
                        } label: {
                            HStack(spacing: 5) {
                                Text(pool.rule.shortName)
                                Text("\(pool.totalPulls)")
                                    .monospacedDigit()
                                    .opacity(0.75)
                            }
                            .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                            .foregroundStyle(selected ? .white : Palette.textSecondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(selected ? Palette.textPrimary : Palette.surface))
                            .overlay(Capsule().stroke(Palette.hairline, lineWidth: 0.6))
                        }
                        .buttonStyle(.pressable)
                    }
                }
            }

            pitySummaryCard(pool: active)
            fiveStarTimelineCard(pool: active)
            allPullsCard(pool: active)
        } else {
            emptyGachaCard
        }
    }

    private var emptyGachaCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "sparkles")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(SilverStyle.accent)
            Text("还没有破幕记录")
                .font(RelayFont.display(20))
            Text("支持局域网 Windows 电脑节点自动读取 cef3*.log 一键同步、手动粘贴官方破幕链接，或导入 JSON 永久备份。")
                .font(.system(size: 13))
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)

            VStack(spacing: 9) {
                if silver.localAPIProvider?() != nil {
                    Button {
                        Haptics.tap()
                        Task { await silver.scanFromLocalNode() }
                    } label: {
                        HStack(spacing: 6) {
                            if silver.isScanningLocal {
                                ProgressView().tint(.white).controlSize(.small)
                            } else {
                                Image(systemName: "desktopcomputer.and.arrow.down")
                            }
                            Text("从电脑节点一键扫描日志")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(SilverStyle.accent))
                    }
                    .disabled(silver.isScanningLocal)
                }

                HStack(spacing: 10) {
                    Button("粘贴链接 / 导入备份") {
                        Haptics.tap()
                        onOpenImport()
                    }
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(silver.localAPIProvider?() == nil ? .white : Palette.textPrimary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(Capsule().fill(silver.localAPIProvider?() == nil ? SilverStyle.accent : Palette.fieldFill))

                    if silver.relayAPIProvider?() != nil {
                        Button("从主服同步") {
                            Haptics.tap()
                            Task { await silver.syncFromRelayServer(showToast: true) }
                        }
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Palette.textPrimary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(Palette.fieldFill))
                    }
                }
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
        .padding(.horizontal, 20)
        .cardSurface()
    }

    private func pitySummaryCard(pool: SilverPoolSummary) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(pool.rule.title)
                        .font(RelayFont.display(20, weight: .bold))
                    Text(
                        pool.rule.resetsUpOnly
                            ? "100 抽必出当期 UP · 歪常驻五星不重置 UP 计数"
                            : "\(pool.rule.hardPity) 抽硬保底\(pool.rule.poolId == 3001 ? " · 限定动机不歪" : "")"
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(Palette.textSecondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 1) {
                    Text("\(pool.primaryPityCurrent) / \(pool.rule.hardPity)")
                        .font(RelayFont.rounded(22, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(pityColor(pool.primaryPityCurrent, hardPity: pool.rule.hardPity))
                    Text("距保底还差 \(pool.primaryPityRemaining) 抽")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(Palette.textSecondary)
                }
            }

            // Main pity bar
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Palette.fieldFill)
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [SilverStyle.accent, pityColor(pool.primaryPityCurrent, hardPity: pool.rule.hardPity)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(6, geo.size.width * pool.primaryPityFraction))
                }
            }
            .frame(height: 9)

            // KPI row
            HStack(spacing: 8) {
                if pool.rule.resetsUpOnly {
                    metricBox(title: "距上次出金", value: "\(pool.currentPity) 抽")
                    metricBox(
                        title: "UP 均抽",
                        value: pool.averageUpPity.map { String(format: "%.1f", $0) } ?? "—",
                        accent: SilverStyle.gold
                    )
                    metricBox(
                        title: "五星均抽",
                        value: pool.averageFiveStarPity.map { String(format: "%.1f", $0) } ?? "—"
                    )
                    metricBox(
                        title: "UP / 歪",
                        value: "\(pool.upFiveStarCount) / \(pool.offBannerFiveStarCount)"
                    )
                } else {
                    metricBox(title: "总抽数", value: "\(pool.totalPulls)")
                    metricBox(title: "五星数", value: "\(pool.fiveStarCount)", accent: SilverStyle.gold)
                    metricBox(
                        title: "五星均抽",
                        value: pool.averageFiveStarPity.map { String(format: "%.1f", $0) } ?? "—"
                    )
                    metricBox(title: "四星数", value: "\(pool.fourStarCount)", accent: SilverStyle.purple)
                }
            }
        }
        .padding(16)
        .cardSurface()
    }

    private func metricBox(title: String, value: String, accent: Color = Palette.textPrimary) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(1)
            Text(value)
                .font(RelayFont.rounded(14.5, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(accent)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.fieldFill))
    }

    // MARK: - 5★ Timeline

    private func fiveStarTimelineCard(pool: SilverPoolSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("五星出货记录")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("\(pool.fiveStarEvents.count) 金")
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(SilverStyle.gold)
            }

            if pool.fiveStarEvents.isEmpty {
                Text("当前卡池暂未出金")
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 16)
            } else {
                LazyVStack(spacing: 6) {
                    ForEach(pool.fiveStarEvents) { ev in
                        let matchedChar = silver.character(matchingName: ev.itemName)
                        let matchedMotive = silver.motive(matchingName: ev.itemName)
                        let iconURL: String = {
                            if let ch = matchedChar {
                                return !ch.teamHeadIconUrl.isEmpty ? ch.teamHeadIconUrl : ch.portraitUrl
                            }
                            if let mv = matchedMotive {
                                return !mv.iconUrl.isEmpty ? mv.iconUrl : mv.preferredArtworkUrl
                            }
                            return ""
                        }()
                        let displayedPity = (pool.rule.resetsUpOnly && ev.isUp) ? ev.pitySinceUp : ev.pitySinceAnyFive
                        let barColor = pityColor(displayedPity, hardPity: pool.rule.hardPity)

                        Button {
                            if let ch = matchedChar {
                                Haptics.tap()
                                onOpenCharacter(ch.id)
                            } else if let mv = matchedMotive {
                                Haptics.tap()
                                onOpenMotive(mv.id)
                            }
                        } label: {
                            HStack(spacing: 10) {
                                SilverRemoteImage(
                                    urlString: iconURL,
                                    fallbackText: ev.itemName,
                                    tint: ev.isUp ? SilverStyle.gold : SilverStyle.purple,
                                    contentMode: .fill
                                )
                                .frame(width: 40, height: 40)
                                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))

                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(ev.itemName)
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(Palette.textPrimary)
                                        if pool.rule.resetsUpOnly {
                                            Text(ev.isUp ? "UP" : "常驻 · 不重置")
                                                .font(.system(size: 10, weight: .bold))
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 6.5)
                                                .padding(.vertical, 2)
                                                .background(Capsule().fill(ev.isUp ? SilverStyle.gold : SilverStyle.purple))
                                        }
                                        Spacer()
                                        Text("\(displayedPity) 抽")
                                            .font(RelayFont.rounded(14, weight: .bold))
                                            .monospacedDigit()
                                            .foregroundStyle(barColor)
                                    }

                                    GeometryReader { geo in
                                        let frac = min(1.0, max(0.06, Double(displayedPity) / Double(max(1, pool.rule.hardPity))))
                                        ZStack(alignment: .leading) {
                                            Capsule().fill(Palette.fieldFill)
                                            Capsule().fill(barColor.opacity(0.85))
                                                .frame(width: geo.size.width * frac)
                                        }
                                    }
                                    .frame(height: 5)

                                    HStack {
                                        Text(ev.pulledAt)
                                            .font(.system(size: 11))
                                            .monospacedDigit()
                                            .foregroundStyle(Palette.textTertiary)
                                        Spacer()
                                        if pool.rule.resetsUpOnly && ev.isUp && ev.pitySinceUp != ev.pitySinceAnyFive {
                                            Text("距上金 \(ev.pitySinceAnyFive) 抽")
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(Palette.textTertiary)
                                        }
                                    }
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(16)
        .cardSurface()
    }

    // MARK: - All Pulls Detail List

    private func allPullsCard(pool: SilverPoolSummary) -> some View {
        let filtered = pool.pulls.filter { rec in
            switch recordFilter {
            case .all: return true
            case .five: return rec.isFiveStar
            case .fourPlus: return rec.starRank >= 4
            }
        }
        let shown = Array(filtered.prefix(visibleRecordLimit))

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("破幕明细")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Picker("筛选", selection: $recordFilter) {
                    ForEach(RecordFilter.allCases) { f in
                        Text(f.rawValue).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 180)
            }

            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(shown) { rec in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(SilverStyle.rarityColor(rec.starRank))
                            .frame(width: 7, height: 7)
                        Text(rec.itemName)
                            .font(.system(size: 13, weight: rec.isFiveStar ? .semibold : .regular))
                            .foregroundStyle(rec.isFiveStar ? SilverStyle.gold : (rec.isFourStar ? SilverStyle.purple : Palette.textPrimary))
                        if !rec.itemTypeName.isEmpty {
                            Text(rec.itemTypeName)
                                .font(.system(size: 10.5))
                                .foregroundStyle(Palette.textTertiary)
                        }
                        Spacer()
                        Text(rec.pulledAt)
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(Palette.textTertiary)
                    }
                    .padding(.vertical, 2)
                }
            }

            if filtered.count > shown.count {
                Button {
                    visibleRecordLimit += 50
                } label: {
                    Text("加载更多（剩余 \(filtered.count - shown.count) 条）")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(SilverStyle.accent)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.fieldFill))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .cardSurface()
    }

    // MARK: - Planner Section

    private var plannerSection: some View {
        let totalAvailable = currentTickets + currentCrystals / 160
        let charHardNeed = targetCharacters > 0 ? max(0, targetCharacters * 100 - plannerCharPity) : 0
        let motiveHardNeed = targetMotives > 0 ? max(0, targetMotives * 80 - plannerMotivePity) : 0
        let totalHardNeed = charHardNeed + motiveHardNeed

        // Expected average pulls (approx ~72 per UP character under 100-pull rule, ~66 per UP motive under 80-pull rule)
        let charExpected = targetCharacters > 0 ? max(0, targetCharacters * 72 - plannerCharPity) : 0
        let motiveExpected = targetMotives > 0 ? max(0, targetMotives * 66 - plannerMotivePity) : 0
        let totalExpected = charExpected + motiveExpected
        let hardGap = totalHardNeed - totalAvailable

        return VStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 12) {
                Text("资源与保底测算")
                    .font(RelayFont.display(19, weight: .bold))

                HStack(spacing: 10) {
                    metricBox(title: "当前可用", value: "\(totalAvailable) 抽", accent: SilverStyle.accent)
                    metricBox(title: "稳拿硬保底", value: "\(totalHardNeed) 抽", accent: SilverStyle.gold)
                    metricBox(title: "期望消耗", value: "~\(totalExpected) 抽")
                }

                HStack(spacing: 8) {
                    Image(systemName: hardGap <= 0 ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(hardGap <= 0 ? Palette.success : Palette.warning)
                    if hardGap <= 0 {
                        Text("当前资源已足够硬吃满保底，预计结余 \(-hardGap) 抽。")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Palette.success)
                    } else {
                        Text("距离最坏硬保底还差 \(hardGap) 抽（约 \(hardGap * 160) 晶体）；距离期望抽数\(totalExpected - totalAvailable <= 0 ? "已达标" : "差 \(totalExpected - totalAvailable) 抽")。")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Palette.textPrimary)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill((hardGap <= 0 ? Palette.success : Palette.warning).opacity(0.12))
                )
            }
            .padding(16)
            .cardSurface()

            VStack(alignment: .leading, spacing: 12) {
                Text("参数配置")
                    .font(.system(size: 15, weight: .semibold))

                Stepper("已有破幕弹：\(currentTickets) 抽", value: $currentTickets, in: 0...1000, step: 5)
                    .font(.system(size: 13.5))
                Stepper("已有晶体：\(currentCrystals)（折 \(currentCrystals / 160) 抽）", value: $currentCrystals, in: 0...200_000, step: 800)
                    .font(.system(size: 13.5))

                Divider().overlay(Palette.hairline)

                Stepper("目标 UP 角色：\(targetCharacters) 个（100抽硬井）", value: $targetCharacters, in: 0...7)
                    .font(.system(size: 13.5))
                Stepper("目标 UP 动机：\(targetMotives) 把（80抽不歪）", value: $targetMotives, in: 0...5)
                    .font(.system(size: 13.5))

                Divider().overlay(Palette.hairline)

                Stepper("限时剧目已垫 UP：\(plannerCharPity) / 100", value: $plannerCharPity, in: 0...99)
                    .font(.system(size: 13.5))
                Stepper("限时独白已垫：\(plannerMotivePity) / 80", value: $plannerMotivePity, in: 0...79)
                    .font(.system(size: 13.5))
            }
            .padding(16)
            .cardSurface()
        }
    }

    private func pityColor(_ current: Int, hardPity: Int) -> Color {
        let ratio = Double(current) / Double(max(1, hardPity))
        if ratio <= 0.45 { return Palette.success }
        if ratio <= 0.78 { return SilverStyle.gold }
        return Palette.danger
    }
}
