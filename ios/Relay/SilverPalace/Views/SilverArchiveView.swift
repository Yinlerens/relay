import SwiftUI

struct SilverArchiveView: View {
    @Environment(SilverStore.self) private var silver
    var onOpenMotive: (String) -> Void

    enum ArchiveTab: String, CaseIterable, Identifiable {
        case motives = "动机"
        case suits = "行装套装"
        var id: String { rawValue }
    }

    @State private var tab: ArchiveTab = .motives
    @State private var searchText = ""
    @State private var selectedRarity: Int? = nil
    @State private var selectedIdentity = "全部"
    @State private var expandedSuitIds: Set<String> = []

    private struct RarityOption: Identifiable {
        let id: String
        let rarity: Int?
        let label: String
    }

    private static let rarityOptions: [RarityOption] = [
        RarityOption(id: "all", rarity: nil, label: "全部"),
        RarityOption(id: "5", rarity: 5, label: "5★"),
        RarityOption(id: "4", rarity: 4, label: "4★"),
        RarityOption(id: "3", rarity: 3, label: "3★"),
    ]

    private let gridColumns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    private var availableIdentities: [String] {
        var seen: Set<String> = []
        var list = ["全部"]
        for m in silver.codex.motives where !m.identityName.isEmpty {
            if seen.insert(m.identityName).inserted {
                list.append(m.identityName)
            }
        }
        return list
    }

    private var filteredMotives: [SilverMotive] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return silver.codex.motives.filter { m in
            if let selectedRarity, m.rarity != selectedRarity { return false }
            if selectedIdentity != "全部", m.identityName != selectedIdentity { return false }
            if !q.isEmpty {
                let hay = [m.name, m.identityName, m.effect?.name ?? "", m.effect?.desc ?? ""]
                    .joined(separator: " ")
                    .lowercased()
                if !hay.contains(q) { return false }
            }
            return true
        }
    }

    private var filteredSuits: [SilverEquipmentSuit] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return silver.codex.equipmentSuits.filter { s in
            guard !q.isEmpty else { return true }
            let bonusText = s.bonuses.flatMap(\.attributes).map(\.name).joined(separator: " ")
            let pieceText = s.pieces.map(\.name).joined(separator: " ")
            let hay = [s.name, s.desc, bonusText, pieceText].joined(separator: " ").lowercased()
            return hay.contains(q)
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                Picker("图鉴分类", selection: $tab) {
                    ForEach(ArchiveTab.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: tab) { _, _ in Haptics.selection() }

                searchBar

                if tab == .motives {
                    motivesSection
                } else {
                    suitsSection
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 2)
            .padding(.bottom, 28)
        }
        .refreshable {
            await silver.refreshCodex(force: true)
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13.5))
                .foregroundStyle(Palette.textTertiary)
            TextField(tab == .motives ? "搜索动机名称、职业或特效关键词" : "搜索行装套装名、词条或效果", text: $searchText)
                .font(.system(size: 14))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(Palette.textTertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.fieldFill))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Palette.hairline, lineWidth: 0.6))
    }

    // MARK: - Motives

    @ViewBuilder
    private var motivesSection: some View {
        if silver.codex.motives.isEmpty {
            emptyArchiveCard(text: silver.isLoadingCodex ? "正在加载动机图鉴…" : "暂无动机图鉴缓存")
        } else {
            VStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(availableIdentities, id: \.self) { idName in
                            let active = selectedIdentity == idName
                            Button {
                                Haptics.selection()
                                selectedIdentity = idName
                            } label: {
                                Text(idName)
                                    .font(.system(size: 12, weight: active ? .semibold : .medium))
                                    .foregroundStyle(active ? .white : Palette.textSecondary)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .background(Capsule().fill(active ? SilverStyle.accent : Palette.surface))
                                    .overlay(Capsule().stroke(Palette.hairline, lineWidth: 0.6))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                HStack(spacing: 7) {
                    ForEach(Self.rarityOptions) { option in
                        let active = selectedRarity == option.rarity
                        let fill: Color = active ? (option.rarity.map(SilverStyle.rarityColor) ?? Palette.textPrimary) : Palette.surface
                        Button {
                            Haptics.selection()
                            selectedRarity = option.rarity
                        } label: {
                            Text(option.label)
                                .font(.system(size: 12, weight: active ? .semibold : .medium))
                                .foregroundStyle(active ? .white : Palette.textSecondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(fill))
                                .overlay(Capsule().stroke(Palette.hairline, lineWidth: 0.6))
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                    Text("\(filteredMotives.count) 件")
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(Palette.textSecondary)
                }
            }

            LazyVGrid(columns: gridColumns, spacing: 12) {
                ForEach(filteredMotives) { motive in
                    Button {
                        Haptics.tap()
                        onOpenMotive(motive.id)
                    } label: {
                        motiveCard(motive)
                    }
                    .buttonStyle(.pressable)
                }
            }
        }
    }

    private func motiveCard(_ motive: SilverMotive) -> some View {
        let rarityColor = SilverStyle.rarityColor(motive.rarity)
        let pulls = silver.pullCount(forMotive: motive)
        let owned = pulls > 0 || silver.ownership.manualMotiveIds.contains(motive.id)

        return VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [rarityColor.opacity(0.22), Palette.surfaceRaised],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(height: 112)

                SilverRemoteImage(
                    urlString: motive.preferredArtworkUrl,
                    fallbackText: motive.name,
                    tint: rarityColor,
                    contentMode: .fit
                )
                .frame(height: 100)
                .frame(maxWidth: .infinity)
                .padding(6)

                HStack(spacing: 4) {
                    if owned {
                        Text(pulls > 0 ? "×\(pulls)" : "已持有")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(Capsule().fill(SilverStyle.gold))
                    }
                    Text(SilverStyle.rarityLabel(motive.rarity))
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill(rarityColor.opacity(0.9)))
                }
                .padding(7)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(motive.name)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    if !motive.identityName.isEmpty {
                        Text(motive.identityName)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(SilverStyle.accent)
                    }
                    if let effectName = motive.effect?.name, !effectName.isEmpty {
                        Text(effectName)
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 2)
        }
        .padding(10)
        .cardSurface(radius: 18)
    }

    // MARK: - Equipment Suits

    @ViewBuilder
    private var suitsSection: some View {
        if silver.codex.equipmentSuits.isEmpty {
            emptyArchiveCard(text: silver.isLoadingCodex ? "正在加载行装套装…" : "暂无行装套装数据")
        } else {
            HStack {
                Text("共 \(filteredSuits.count) 套行装")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Palette.textSecondary)
                Spacer()
                Text("点击卡片展开 5 部位详情")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Palette.textTertiary)
            }
            .padding(.horizontal, 4)

            ForEach(filteredSuits) { suit in
                let expanded = expandedSuitIds.contains(suit.id)
                VStack(alignment: .leading, spacing: 10) {
                    Button {
                        Haptics.selection()
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) {
                            if expanded {
                                expandedSuitIds.remove(suit.id)
                            } else {
                                expandedSuitIds.insert(suit.id)
                            }
                        }
                    } label: {
                        HStack(spacing: 11) {
                            SilverRemoteImage(
                                urlString: suit.iconUrl,
                                fallbackText: suit.name,
                                tint: SilverStyle.accent,
                                contentMode: .fit
                            )
                            .frame(width: 46, height: 46)
                            .padding(4)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.fieldFill))

                            VStack(alignment: .leading, spacing: 4) {
                                Text(suit.name)
                                    .font(.system(size: 15.5, weight: .semibold))
                                    .foregroundStyle(Palette.textPrimary)

                                if !suit.bonuses.isEmpty {
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 6) {
                                            ForEach(suit.bonuses) { bonus in
                                                ForEach(bonus.attributes) { attr in
                                                    Text("\(bonus.pieceCount)件 · \(attr.name) \(attr.formattedValue)")
                                                        .font(.system(size: 11, weight: .medium))
                                                        .foregroundStyle(SilverStyle.accent)
                                                        .padding(.horizontal, 8)
                                                        .padding(.vertical, 3)
                                                        .background(Capsule().fill(SilverStyle.accent.opacity(0.13)))
                                                }
                                            }
                                        }
                                    }
                                }
                            }

                            Spacer(minLength: 4)

                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Palette.textTertiary)
                        }
                    }
                    .buttonStyle(.plain)

                    if !suit.desc.isEmpty {
                        Text(suit.desc)
                            .font(.system(size: 13))
                            .lineSpacing(3.5)
                            .foregroundStyle(Palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if expanded && !suit.pieces.isEmpty {
                        Divider().overlay(Palette.hairline)
                        VStack(spacing: 8) {
                            ForEach(suit.pieces) { piece in
                                HStack(spacing: 10) {
                                    SilverRemoteImage(
                                        urlString: piece.iconUrl,
                                        fallbackText: piece.slotName,
                                        tint: SilverStyle.rarityColor(piece.rarity),
                                        contentMode: .fit
                                    )
                                    .frame(width: 34, height: 34)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.fieldFill))

                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(piece.slotName)
                                                .font(.system(size: 11, weight: .semibold))
                                                .foregroundStyle(SilverStyle.gold)
                                            Text(piece.name)
                                                .font(.system(size: 13, weight: .medium))
                                                .foregroundStyle(Palette.textPrimary)
                                        }
                                    }
                                    Spacer()
                                }
                            }
                        }
                    }
                }
                .padding(14)
                .cardSurface(radius: 18)
            }
        }
    }

    private func emptyArchiveCard(text: String) -> some View {
        VStack(spacing: 10) {
            if silver.isLoadingCodex {
                ProgressView()
            }
            Text(text)
                .font(.system(size: 13.5))
                .foregroundStyle(Palette.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
        .cardSurface()
    }
}

// MARK: - Motive Detail View

struct SilverMotiveDetailView: View {
    @Environment(SilverStore.self) private var silver
    let motiveId: String

    @State private var statLevel: Double = 80
    @State private var refineRank: Int = 1

    private var motive: SilverMotive? {
        silver.codex.motives.first(where: { $0.id == motiveId })
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                if let motive {
                    headerCard(motive)
                    if !motive.stats.isEmpty {
                        statsCard(motive)
                    }
                    if let effect = motive.effect {
                        effectCard(effect)
                    }
                    if !motive.desc.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("动机档案")
                                .font(.system(size: 15, weight: .semibold))
                            Text(motive.desc)
                                .font(.system(size: 13.5))
                                .lineSpacing(4)
                                .foregroundStyle(Palette.textSecondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .cardSurface()
                    }
                } else {
                    Text("未找到该动机详情")
                        .font(.system(size: 14))
                        .foregroundStyle(Palette.textSecondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                        .cardSurface()
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 32)
        }
        .background(AmbientBackground(tint: motive.map { SilverStyle.rarityColor($0.rarity) } ?? SilverStyle.accentRaw))
        .navigationTitle(motive?.name ?? "动机详情")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if let m = motive {
                statLevel = Double(m.maxStatLevel)
            }
        }
    }

    private func headerCard(_ motive: SilverMotive) -> some View {
        let rarityColor = SilverStyle.rarityColor(motive.rarity)
        let pulls = silver.pullCount(forMotive: motive)
        let owned = silver.isOwned(motive: motive)

        return VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [rarityColor.opacity(0.24), Palette.surfaceRaised],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(height: 196)

                SilverRemoteImage(
                    urlString: motive.preferredArtworkUrl,
                    fallbackText: motive.name,
                    tint: rarityColor,
                    contentMode: .fit
                )
                .frame(height: 176)
                .padding(10)
            }

            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(motive.name)
                        .font(RelayFont.display(22, weight: .bold))
                    HStack(spacing: 6) {
                        Text(SilverStyle.rarityLabel(motive.rarity))
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(rarityColor))

                        if !motive.identityName.isEmpty {
                            Text("适配：\(motive.identityName)")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Palette.textSecondary)
                        }
                    }
                }

                Spacer()

                Button {
                    Haptics.selection()
                    silver.toggleManualOwned(motiveId: motive.id)
                } label: {
                    Text(pulls > 0 ? "破幕 ×\(pulls)" : (owned ? "已持有" : "标记持有"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(owned ? .white : SilverStyle.accent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(owned ? SilverStyle.gold : SilverStyle.accent.opacity(0.14)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .cardSurface()
    }

    private func statsCard(_ motive: SilverMotive) -> some View {
        let maxLv = motive.maxStatLevel
        let lv = max(1, min(maxLv, Int(statLevel.rounded())))

        return VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("动机属性")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("Lv.\(lv)")
                    .font(RelayFont.rounded(14, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(SilverStyle.accent)
                    .contentTransition(.numericText())
            }

            HStack(spacing: 10) {
                ForEach(motive.stats) { st in
                    VStack(spacing: 4) {
                        Text(st.name)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Palette.textSecondary)
                        Text(st.value(atLevel: lv))
                            .font(RelayFont.rounded(18, weight: .bold))
                            .monospacedDigit()
                            .contentTransition(.numericText())
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.fieldFill))
                }
            }

            if maxLv > 1 {
                let levelBinding = Binding<Double>(
                    get: { min(Double(maxLv), max(1, statLevel)) },
                    set: { statLevel = $0 }
                )
                Slider(value: levelBinding, in: 1...Double(maxLv), step: 1)
                    .tint(SilverStyle.accent)
            }
        }
        .padding(16)
        .cardSurface()
    }

    private func effectCard(_ effect: SilverMotiveEffect) -> some View {
        let maxRefine = effect.maxRefine
        let activeRefine = max(1, min(maxRefine, refineRank))

        return VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text(effect.name.isEmpty ? "动机特效" : effect.name)
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("精炼 \(activeRefine) 阶")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(SilverStyle.gold)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(SilverStyle.gold.opacity(0.15)))
            }

            if maxRefine > 1 {
                Picker("精炼阶数", selection: $refineRank) {
                    ForEach(1...maxRefine, id: \.self) { rank in
                        Text("\(rank)阶").tag(rank)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: refineRank) { _, _ in Haptics.selection() }
            }

            Text(effect.renderedDescription(refine: activeRefine))
                .font(.system(size: 13.5))
                .lineSpacing(4)
                .foregroundStyle(Palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .cardSurface()
    }
}
