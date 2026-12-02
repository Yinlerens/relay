import Charts
import SwiftUI

struct ZzzAgentDetailView: View {
    @Environment(ZzzStore.self) private var zzz
    var agentId: Int

    @State private var selectedSkillType: Int? = nil
    @State private var selectedMindscapePos: Int? = nil
    @State private var expandedHistoryId: Int? = nil
    @State private var showAllHistory = false
    @State private var showSetDetails = false

    private var detail: ZzzAgentDetail? { zzz.detailsByAgentId[agentId] }
    private var basic: ZzzAgentBasic? { zzz.agentBasic(for: agentId) }
    private var scoreObj: ZzzDiscLoadoutScore? { zzz.scoresByAgentId[agentId] }
    private var timeline: [ZzzComputedTimelineItem] { zzz.timelineByAgentId[agentId] ?? [] }
    private var historyEntries: [ZzzAgentHistoryEntry] { zzz.historyByAgentId[agentId] ?? [] }
    private var isLoading: Bool { zzz.loadingDetailIds.contains(agentId) }
    private var errorText: String? { zzz.detailErrors[agentId] }

    private var activeTint: Color {
        if let d = detail {
            return ZzzStyle.elementColor(elementType: d.elementType, subElementType: d.subElementType)
        }
        if let b = basic {
            return ZzzStyle.elementColor(elementType: b.elementType, subElementType: b.subElementType)
        }
        return ZzzStyle.accent
    }

    var body: some View {
        ScrollView {
            if let detail {
                let tint = activeTint
                LazyVStack(spacing: 14) {
                    heroCard(detail: detail, tint: tint)
                    propertiesCard(detail: detail)
                    weaponCard(detail: detail, tint: tint)
                    discsCard(detail: detail, tint: tint)
                    discHistoryCard(detail: detail, tint: tint)
                    skillsCard(detail: detail, tint: tint)
                    mindscapesCard(detail: detail, tint: tint)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 32)
            } else if isLoading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在读取代理人完整面板与驱动盘…")
                        .font(.system(size: 13.5))
                        .foregroundStyle(Palette.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 60)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 28))
                        .foregroundStyle(Palette.warning)
                    Text(errorText ?? "没有获取到代理人详情")
                        .font(.system(size: 14))
                        .foregroundStyle(Palette.textSecondary)
                        .multilineTextAlignment(.center)
                    Button("重新读取") {
                        Task { await zzz.loadAgentDetail(agentId, forceRefresh: true) }
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(ZzzStyle.accent)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 50)
                .padding(.horizontal, 20)
                .cardSurface()
                .padding(16)
            }
        }
        .background(AmbientBackground(tint: activeTint))
        .navigationTitle(detail?.name ?? basic?.name ?? "代理人详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await zzz.loadAgentDetail(agentId, forceRefresh: true) }
                } label: {
                    if isLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(isLoading)
                .accessibilityLabel("刷新代理人详情")
            }
        }
        .task(id: agentId) {
            await zzz.loadAgentDetail(agentId)
        }
    }

    // MARK: - Hero Card

    private func heroCard(detail: ZzzAgentDetail, tint: Color) -> some View {
        let artUrl = detail.portraitUrl.isEmpty ? (basic?.avatarUrl ?? "") : detail.portraitUrl
        let elName = ZzzStyle.elementName(elementType: detail.elementType, subElementType: detail.subElementType)
        let proName = ZzzStyle.professionName(detail.profession)
        let rarColor = ZzzStyle.rarityColor(detail.rarity)

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Color.clear
                    .frame(width: 86, height: 106)
                    .background(tint.opacity(0.12))
                    .overlay {
                        ZzzRemoteImage(urlString: artUrl, fallbackText: detail.name, tint: tint, contentMode: .fill)
                    }
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(tint.opacity(0.38), lineWidth: 1)
                    )

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(detail.rarity.uppercased())
                            .font(.system(size: 10.5, weight: .heavy))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(rarColor))

                        if !detail.campName.isEmpty {
                            Text(detail.campName)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Palette.textSecondary)
                                .lineLimit(1)
                        }
                    }

                    Text(detail.name)
                        .font(RelayFont.display(24))
                        .foregroundStyle(Palette.textPrimary)

                    HStack(spacing: 6) {
                        Circle().fill(tint).frame(width: 7, height: 7)
                        Text("\(elName) · \(proName)")
                            .font(.system(size: 13))
                            .foregroundStyle(Palette.textSecondary)
                    }

                    HStack(spacing: 16) {
                        quickFact(label: "等级", value: "Lv.\(detail.level)")
                        quickFact(label: "影画", value: "\(detail.rank)/6")
                        quickFact(label: "驱动盘", value: "\(detail.discs.count)/6")
                    }
                    .padding(.top, 2)
                }
                Spacer(minLength: 0)
            }

            if let scoreObj, !detail.discs.isEmpty {
                let gColor = ZzzStyle.gradeColor(scoreObj.grade)
                let sourceTag: String = {
                    switch scoreObj.source {
                    case .official: return "米游社官方方案"
                    case .cachedRule: return "缓存方案估算"
                    case .fallback: return "职业通用估算"
                    }
                }()
                HStack(spacing: 10) {
                    Text(scoreObj.grade.uppercased())
                        .font(.system(size: 13, weight: .heavy))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(gColor))

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text("\(scoreObj.totalValidHits)")
                                .font(.system(size: 18, weight: .bold))
                                .monospacedDigit()
                            Text("条有效词条")
                                .font(.system(size: 12))
                                .foregroundStyle(Palette.textSecondary)
                        }
                        Text("驱动盘总评 · \(sourceTag)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Palette.textSecondary)
                    }
                    Spacer()
                }
                .padding(11)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(gColor.opacity(0.11))
                )
            }
        }
        .padding(16)
        .cardSurface()
    }

    private func quickFact(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(Palette.textTertiary)
            Text(value)
                .font(.system(size: 13.5, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(Palette.textPrimary)
        }
    }

    // MARK: - Panel Stats

    private func propertiesCard(detail: ZzzAgentDetail) -> some View {
        let cols = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
        let visible = detail.properties.filter { !$0.final.isEmpty }
        return VStack(alignment: .leading, spacing: 12) {
            Text("基础面板")
                .font(.system(size: 15, weight: .semibold))

            if visible.isEmpty {
                Text("暂无属性面板数据")
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.textSecondary)
            } else {
                LazyVGrid(columns: cols, alignment: .leading, spacing: 12) {
                    ForEach(Array(visible.enumerated()), id: \.offset) { _, prop in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(prop.propertyName)
                                .font(.system(size: 11.5))
                                .foregroundStyle(Palette.textSecondary)
                                .lineLimit(1)
                            HStack(alignment: .firstTextBaseline, spacing: 5) {
                                Text(prop.final)
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(Palette.textPrimary)
                                if !prop.add.isEmpty && prop.add != "0" && prop.add != "0%" && !prop.base.isEmpty {
                                    Text("(\(prop.base)+\(prop.add))")
                                        .font(.system(size: 10.5))
                                        .monospacedDigit()
                                        .foregroundStyle(Palette.textTertiary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(16)
        .cardSurface()
    }

    // MARK: - W-Engine (音擎)

    private func weaponCard(detail: ZzzAgentDetail, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("装备音擎")
                .font(.system(size: 15, weight: .semibold))

            if let w = detail.weapon {
                let rarColor = ZzzStyle.rarityColor(w.rarity)
                HStack(spacing: 12) {
                    ZzzRemoteImage(urlString: w.icon, fallbackText: w.name, tint: tint, contentMode: .fit)
                        .frame(width: 54, height: 54)
                        .background(Palette.fieldFill)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(w.name)
                                .font(.system(size: 15, weight: .semibold))
                            Text(w.rarity.uppercased())
                                .font(.system(size: 10, weight: .heavy))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(rarColor))
                        }
                        Text("Lv.\(w.level) · 音擎 \(max(1, w.star))★")
                            .font(.system(size: 12.5))
                            .monospacedDigit()
                            .foregroundStyle(Palette.textSecondary)

                        let stats = w.mainProperties + w.subProperties
                        if !stats.isEmpty {
                            HStack(spacing: 10) {
                                ForEach(Array(stats.enumerated()), id: \.offset) { _, p in
                                    Text("\(p.propertyName) \(p.base)")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .monospacedDigit()
                                        .foregroundStyle(Palette.textPrimary)
                                }
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }

                let cleanedTitle = ZzzStyle.stripGameTags(w.talentTitle)
                let cleanedContent = ZzzStyle.stripGameTags(w.talentContent)
                if !cleanedContent.isEmpty {
                    DisclosureGroup(cleanedTitle.isEmpty ? "音擎效果说明" : cleanedTitle) {
                        Text(cleanedContent)
                            .font(.system(size: 12.5))
                            .lineSpacing(3)
                            .foregroundStyle(Palette.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 6)
                    }
                    .font(.system(size: 12.5, weight: .medium))
                    .tint(Palette.textSecondary)
                }
            } else {
                Text("当前未装备音擎")
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.textSecondary)
            }
        }
        .padding(16)
        .cardSurface()
    }

    // MARK: - Drive Discs (驱动盘)

    private func discsCard(detail: ZzzAgentDetail, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("当前驱动盘")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                if let scoreObj {
                    Text("\(scoreObj.totalValidHits) 有效词条")
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Palette.textSecondary)
                }
            }

            if let scoreObj, !scoreObj.sets.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ZzzFlowChipRow(
                        items: scoreObj.sets.map { "\($0.name) \($0.activeBonus)件套" },
                        accent: tint
                    )
                    DisclosureGroup("查看套装效果详情", isExpanded: $showSetDetails) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(scoreObj.sets) { s in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("\(s.name)（已装备 \(s.pieces) 件）")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(Palette.textPrimary)
                                    if !s.desc1.isEmpty {
                                        Text("2件套：\(ZzzStyle.stripGameTags(s.desc1))")
                                            .font(.system(size: 11.5))
                                            .lineSpacing(3)
                                            .foregroundStyle(Palette.textSecondary)
                                    }
                                    if s.activeBonus >= 4 && !s.desc2.isEmpty {
                                        Text("4件套：\(ZzzStyle.stripGameTags(s.desc2))")
                                            .font(.system(size: 11.5))
                                            .lineSpacing(3)
                                            .foregroundStyle(Palette.textSecondary)
                                    }
                                }
                            }
                        }
                        .padding(.top, 6)
                    }
                    .font(.system(size: 12, weight: .medium))
                    .tint(Palette.textSecondary)
                }
            }

            if let scoreObj, !scoreObj.effectiveNames.isEmpty {
                HStack(spacing: 6) {
                    Text("有效词条：")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Palette.textTertiary)
                    Text(scoreObj.effectiveNames.joined(separator: " · "))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(ZzzStyle.accent)
                        .lineLimit(2)
                }
            }

            if let scoreObj, !scoreObj.discs.isEmpty {
                ForEach(Array(scoreObj.discs.enumerated()), id: \.element.id) { idx, item in
                    if idx > 0 { Divider().overlay(Palette.hairline) }
                    discItemBlock(item: item, tint: tint)
                }
            } else {
                Text("该代理人当前未装备驱动盘。")
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.textSecondary)
            }
        }
        .padding(16)
        .cardSurface()
    }

    private func discItemBlock(item: ZzzDiscScoreItem, tint: Color) -> some View {
        let d = item.disc
        let gradeCol = ZzzStyle.gradeColor(item.grade)
        let rarColor = ZzzStyle.rarityColor(d.rarity)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ZzzRemoteImage(urlString: d.icon, fallbackText: "\(d.slot)", tint: rarColor, contentMode: .fit)
                    .frame(width: 40, height: 40)
                    .background(Palette.fieldFill)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text("[\(d.slot)号位]")
                            .font(.system(size: 11.5, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(tint)
                        Text(d.suit?.name.isEmpty == false ? d.suit!.name : d.name)
                            .font(.system(size: 13.5, weight: .semibold))
                            .lineLimit(1)
                    }
                    Text("\(d.rarity.uppercased()) 级 · +\(d.level)")
                        .font(.system(size: 11.5))
                        .monospacedDigit()
                        .foregroundStyle(Palette.textSecondary)
                }
                Spacer()
                HStack(spacing: 5) {
                    if item.allHit {
                        Text("全有效")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Palette.success)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Palette.success.opacity(0.14)))
                    }
                    Text(item.grade)
                        .font(.system(size: 10.5, weight: .heavy))
                        .foregroundStyle(gradeCol)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(gradeCol.opacity(0.14)))
                    Text("\(item.validHits)条")
                        .font(.system(size: 13, weight: .bold))
                        .monospacedDigit()
                }
            }

            if !d.mainProperties.isEmpty {
                VStack(spacing: 3) {
                    ForEach(Array(d.mainProperties.enumerated()), id: \.offset) { _, mp in
                        HStack {
                            Text(mp.propertyName)
                                .font(.system(size: 12, weight: .medium))
                            Spacer()
                            Text(mp.base)
                                .font(.system(size: 12.5, weight: .semibold))
                                .monospacedDigit()
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.fieldFill))
            }

            VStack(spacing: 4) {
                ForEach(Array(item.subProperties.enumerated()), id: \.offset) { _, sp in
                    let p = sp.property
                    let textCol: Color = sp.isValid ? Palette.textPrimary : Palette.textTertiary
                    HStack(spacing: 6) {
                        Circle()
                            .fill(sp.isValid ? ZzzStyle.accent : Palette.textTertiary.opacity(0.45))
                            .frame(width: 5, height: 5)
                        Text(p.propertyName)
                            .foregroundStyle(textCol)
                        if p.add > 0 {
                            Text("+\(p.add)")
                                .font(.system(size: 10, weight: .bold))
                                .monospacedDigit()
                                .foregroundStyle(sp.isValid ? tint : Palette.textTertiary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    Capsule().fill((sp.isValid ? tint : Palette.textTertiary).opacity(0.14))
                                )
                        }
                        Spacer()
                        Text(p.base)
                            .monospacedDigit()
                            .foregroundStyle(sp.isValid ? textCol : Palette.textTertiary)
                    }
                    .font(.system(size: 12, weight: sp.isValid ? .semibold : .regular))
                }
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Drive Disc History & Progression Timeline

    private func discHistoryCard(detail: ZzzAgentDetail, tint: Color) -> some View {
        let netGain: Int? = timeline.count >= 2 ? (timeline.first!.validHits - timeline.last!.validHits) : nil
        let visible = showAllHistory ? timeline : Array(timeline.prefix(6))
        let chronoPoints = Array(timeline.reversed())

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("驱动盘历史与练度轨迹")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                if let netGain, netGain != 0 {
                    let up = netGain > 0
                    Text("累计 \(up ? "+" : "")\(netGain) 词条")
                        .font(.system(size: 11.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(up ? Palette.success : Palette.danger)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill((up ? Palette.success : Palette.danger).opacity(0.14)))
                }
                Text("\(timeline.count) 次快照")
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(Palette.textSecondary)
            }

            if chronoPoints.count >= 2 {
                Chart {
                    ForEach(Array(chronoPoints.enumerated()), id: \.offset) { idx, pt in
                        AreaMark(
                            x: .value("次序", idx + 1),
                            y: .value("有效词条", pt.validHits)
                        )
                        .foregroundStyle(
                            LinearGradient(
                                colors: [tint.opacity(0.28), tint.opacity(0.02)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        LineMark(
                            x: .value("次序", idx + 1),
                            y: .value("有效词条", pt.validHits)
                        )
                        .foregroundStyle(tint)
                        .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round))
                        PointMark(
                            x: .value("次序", idx + 1),
                            y: .value("有效词条", pt.validHits)
                        )
                        .foregroundStyle(tint)
                        .symbolSize(34)
                    }
                }
                .chartXAxis(.hidden)
                .chartYScale(domain: .automatic(includesZero: false))
                .frame(height: 115)
            }

            ForEach(Array(visible.enumerated()), id: \.element.id) { idx, item in
                if idx > 0 { Divider().overlay(Palette.hairline) }
                timelineItemRow(item: item, index: idx, tint: tint)
            }

            if timeline.count > 6 {
                Button(showAllHistory ? "收起较早记录" : "展开全部 \(timeline.count) 条快照") {
                    withAnimation(.snappy(duration: 0.25)) {
                        showAllHistory.toggle()
                    }
                }
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(tint)
            }

            if timeline.count <= 1 {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 13))
                    Text("已记录当前驱动盘基线，后续换装并同步时会自动保存每次变动快照。")
                        .font(.system(size: 12))
                }
                .foregroundStyle(Palette.textSecondary)
            }
        }
        .padding(16)
        .cardSurface()
    }

    private func timelineItemRow(item: ZzzComputedTimelineItem, index: Int, tint: Color) -> some View {
        let matchedIdx = historyEntries.firstIndex(where: { $0.id == item.id }) ?? index
        let entry = historyEntries[safe: matchedIdx]
        let prevEntry = historyEntries[safe: matchedIdx + 1]
        let isExpanded = expandedHistoryId == item.id
        let weaponLabel: String = {
            guard !item.weaponName.isEmpty else { return "" }
            let starStr = item.weaponStar > 0 ? " \(item.weaponStar)★" : ""
            return " · \(item.weaponName) Lv.\(item.weaponLevel)\(starStr)"
        }()

        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Circle()
                    .fill(index == 0 ? tint : Palette.textTertiary)
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.recordedAtLabel)
                        .font(.system(size: 12.5, weight: .semibold))
                        .monospacedDigit()
                    Text("Lv.\(item.level) · \(item.rank)影\(weaponLabel)")
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(1)
                }
                Spacer()
                if item.discCount > 0 {
                    Text(item.grade)
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(ZzzStyle.gradeColor(item.grade))
                    Text("\(item.validHits)条")
                        .font(.system(size: 13, weight: .bold))
                        .monospacedDigit()
                } else {
                    Text("未装驱动盘")
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.textTertiary)
                }
                if let delta = item.hitsDelta {
                    if delta != 0 {
                        let up = delta > 0
                        Text("\(up ? "+" : "")\(delta)")
                            .font(.system(size: 11, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(up ? Palette.success : Palette.danger)
                    } else {
                        Text("±0")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(Palette.textTertiary)
                    }
                } else if item.isBaseline {
                    Text(timeline.count == 1 ? "当前基线" : "初始基线")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Palette.textTertiary)
                }
            }

            if !item.milestones.isEmpty {
                ZzzFlowChipRow(items: item.milestones, accent: tint)
            }

            if !item.stats.isEmpty {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 6) {
                    ForEach(item.stats) { st in
                        HStack(spacing: 4) {
                            Text(st.label)
                                .foregroundStyle(Palette.textSecondary)
                            Text(st.valueText)
                                .fontWeight(.semibold)
                            if let diff = st.diffText {
                                Text(diff)
                                    .foregroundStyle(st.diffDir == "up" ? Palette.success : (st.diffDir == "down" ? Palette.danger : Palette.textSecondary))
                            }
                        }
                        .font(.system(size: 11.5))
                        .monospacedDigit()
                        .lineLimit(1)
                    }
                }
            } else if !item.isBaseline {
                Text("面板属性无数值变化")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Palette.textTertiary)
            }

            if let entry, !entry.discs.isEmpty {
                let sortedDiscs = entry.discs.sorted { ($0.slot, $0.id) < ($1.slot, $1.id) }
                let prevBySlot = Dictionary(uniqueKeysWithValues: (prevEntry?.discs ?? []).map { ($0.slot, $0) })
                let changedCount = prevEntry == nil ? 0 : sortedDiscs.reduce(0) { acc, d in
                    acc + (prevBySlot[d.slot] != d ? 1 : 0)
                }

                Button {
                    withAnimation(.snappy(duration: 0.22)) {
                        expandedHistoryId = isExpanded ? nil : item.id
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(isExpanded ? "收起当期驱动盘" : "查看当期 \(sortedDiscs.count) 枚驱动盘")
                        if changedCount > 0 {
                            Text("(\(changedCount) 处更换)")
                                .foregroundStyle(Palette.warning)
                        }
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(tint)
                }
                .padding(.top, 2)

                if isExpanded {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(sortedDiscs.enumerated()), id: \.offset) { discIdx, disc in
                            let prevDisc = prevBySlot[disc.slot]
                            let changed = prevEntry != nil && prevDisc != disc
                            HStack(alignment: .top, spacing: 8) {
                                ZzzRemoteImage(
                                    urlString: disc.icon,
                                    fallbackText: "\(disc.slot)",
                                    tint: changed ? Palette.warning : tint,
                                    contentMode: .fit
                                )
                                .frame(width: 30, height: 30)
                                .background(Palette.surface)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 5) {
                                        Text("[\(disc.slot)号位] \(disc.suit?.name ?? disc.name)")
                                            .font(.system(size: 12, weight: .semibold))
                                        Text("+\(disc.level)")
                                            .font(.system(size: 10.5))
                                            .monospacedDigit()
                                            .foregroundStyle(Palette.textTertiary)
                                        if let main = disc.mainProperties.first {
                                            Text("\(main.propertyName) \(main.base)")
                                                .font(.system(size: 11))
                                                .foregroundStyle(Palette.textSecondary)
                                        }
                                        if changed {
                                            Text("已更换")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(Palette.warning)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Capsule().fill(Palette.warning.opacity(0.16)))
                                        }
                                    }
                                    Text(disc.subProperties.map { "\($0.propertyName) \($0.base)" }.joined(separator: " · "))
                                        .font(.system(size: 11))
                                        .monospacedDigit()
                                        .foregroundStyle(Palette.textSecondary)
                                }
                            }
                            .padding(.vertical, 4)
                            if discIdx < sortedDiscs.count - 1 {
                                Divider().overlay(Palette.hairline)
                            }
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.fieldFill))
                }
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Skills & Mindscapes

    private func skillsCard(detail: ZzzAgentDetail, tint: Color) -> some View {
        let ordered = ZzzStyle.skillDisplayOrder.compactMap { typeId in
            detail.skills.first(where: { $0.skillType == typeId })
        }
        let displaySkills = ordered.isEmpty ? detail.skills : ordered
        let cols = Array(repeating: GridItem(.flexible(), spacing: 10), count: 3)

        return VStack(alignment: .leading, spacing: 10) {
            Text("技能等级")
                .font(.system(size: 15, weight: .semibold))

            LazyVGrid(columns: cols, spacing: 10) {
                ForEach(Array(displaySkills.enumerated()), id: \.offset) { _, sk in
                    let selected = selectedSkillType == sk.skillType
                    Button {
                        selectedSkillType = selected ? nil : sk.skillType
                    } label: {
                        VStack(spacing: 4) {
                            Text(ZzzStyle.skillTitle(skillType: sk.skillType))
                                .font(.system(size: 11.5))
                                .foregroundStyle(Palette.textSecondary)
                            Text(ZzzStyle.formatSkillLevel(sk))
                                .font(.system(size: 15, weight: .bold))
                                .monospacedDigit()
                                .foregroundStyle(selected ? tint : Palette.textPrimary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(selected ? tint.opacity(0.18) : Palette.fieldFill)
                        )
                    }
                    .buttonStyle(.pressable)
                }
            }

            if let st = selectedSkillType,
               let sk = displaySkills.first(where: { $0.skillType == st }),
               !sk.items.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(sk.items.enumerated()), id: \.offset) { _, item in
                        VStack(alignment: .leading, spacing: 2) {
                            let cleanTitle = ZzzStyle.stripGameTags(item.title)
                            if !cleanTitle.isEmpty {
                                Text(cleanTitle)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(Palette.textPrimary)
                            }
                            Text(ZzzStyle.stripGameTags(item.text))
                                .font(.system(size: 12))
                                .lineSpacing(3)
                                .foregroundStyle(Palette.textSecondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.fieldFill))
            }
        }
        .padding(16)
        .cardSurface()
    }

    private func mindscapesCard(detail: ZzzAgentDetail, tint: Color) -> some View {
        let sortedRanks = detail.ranks.sorted { $0.pos < $1.pos }
        let unlocked = sortedRanks.filter(\.isUnlocked).count

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("影画")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("已解锁 \(max(detail.rank, unlocked))/\(max(6, sortedRanks.count))")
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(Palette.textSecondary)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(sortedRanks) { ms in
                        let selected = selectedMindscapePos == ms.pos
                        Button {
                            selectedMindscapePos = selected ? nil : ms.pos
                        } label: {
                            VStack(spacing: 3) {
                                Text("\(ms.pos)影")
                                    .font(.system(size: 12, weight: .bold))
                                    .monospacedDigit()
                                Text(ms.name)
                                    .font(.system(size: 10.5))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(ms.isUnlocked ? tint : Palette.textTertiary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(selected ? tint.opacity(0.22) : (ms.isUnlocked ? tint.opacity(0.10) : Palette.fieldFill))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(ms.isUnlocked ? tint.opacity(0.38) : Color.clear, lineWidth: 0.8)
                            )
                        }
                        .buttonStyle(.pressable)
                    }
                }
            }

            if let pos = selectedMindscapePos,
               let ms = sortedRanks.first(where: { $0.pos == pos }) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(ms.pos)影 · \(ZzzStyle.stripGameTags(ms.name))（\(ms.isUnlocked ? "已解锁" : "未解锁")）")
                        .font(.system(size: 13, weight: .semibold))
                    Text(ZzzStyle.stripGameTags(ms.desc))
                        .font(.system(size: 12))
                        .lineSpacing(3)
                        .foregroundStyle(Palette.textSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.fieldFill))
            }
        }
        .padding(16)
        .cardSurface()
    }
}

private struct ZzzFlowChipRow: View {
    var items: [String]
    var accent: Color = Palette.textSecondary

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, txt in
                    Text(txt)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Palette.fieldFill))
                }
            }
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
