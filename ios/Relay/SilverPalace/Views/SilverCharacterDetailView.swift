import SwiftUI

struct SilverCharacterDetailView: View {
    @Environment(SilverStore.self) private var silver
    let characterId: String

    @State private var statLevel: Double = 80
    @State private var selectedAbilityIdx = 0
    @State private var skillLevel: Double = 10
    @State private var showFullSkillDesc = true
    @State private var showBreakthroughMaterials = false
    @State private var showBioSection = false

    private var summary: SilverCharacterSummary? {
        silver.detailsByCharacterId[characterId]?.summary
            ?? silver.codex.characters.first(where: { $0.id == characterId })
    }

    private var detail: SilverCharacterDetail? {
        silver.detailsByCharacterId[characterId]
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                if let summary {
                    heroHeader(summary: summary, detail: detail)
                }

                if let detail {
                    if !detail.stats.isEmpty {
                        statsCard(detail: detail)
                    }
                    if !detail.abilities.isEmpty {
                        abilitiesCard(detail: detail)
                    }
                    if !detail.personas.isEmpty {
                        personasCard(personas: detail.personas)
                    }
                    if !detail.breakthroughs.isEmpty {
                        breakthroughCard(stages: detail.breakthroughs)
                    }
                    if detail.bio != nil || !detail.preferrableGifts.isEmpty {
                        bioAndGiftsCard(detail: detail)
                    }
                } else if silver.loadingDetailIds.contains(characterId) {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在加载角色技能倍率、潜能与突破数据…")
                            .font(.system(size: 13))
                            .foregroundStyle(Palette.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
                    .cardSurface()
                } else if let err = silver.detailErrors[characterId] {
                    VStack(spacing: 10) {
                        Text(err)
                            .font(.system(size: 13))
                            .foregroundStyle(Palette.danger)
                            .multilineTextAlignment(.center)
                        Button("重试加载") {
                            Task { await silver.ensureCharacterDetail(id: characterId, force: true) }
                        }
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(SilverStyle.accent))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 30)
                    .padding(.horizontal, 16)
                    .cardSurface()
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 32)
        }
        .background(AmbientBackground(tint: summary.map { SilverStyle.elementColor($0.elementName) } ?? SilverStyle.accentRaw))
        .navigationTitle(summary?.displayName ?? "角色详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Haptics.tap()
                    Task { await silver.ensureCharacterDetail(id: characterId, force: true) }
                } label: {
                    if silver.loadingDetailIds.contains(characterId) {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(silver.loadingDetailIds.contains(characterId))
            }
        }
        .task(id: characterId) {
            await silver.ensureCharacterDetail(id: characterId)
            if let d = silver.detailsByCharacterId[characterId] {
                statLevel = Double(d.maxStatLevel)
                if let first = d.abilities.first {
                    skillLevel = Double(min(10, first.maxSkillLevel))
                }
            }
        }
    }

    // MARK: - Hero Header

    private func heroHeader(summary: SilverCharacterSummary, detail: SilverCharacterDetail?) -> some View {
        let elemColor = SilverStyle.elementColor(summary.elementName)
        let rarityColor = SilverStyle.rarityColor(summary.rarity)
        let pullCount = silver.pullCount(forCharacter: summary)
        let isOwned = silver.isOwned(character: summary)
        let isManual = silver.ownership.manualCharacterIds.contains(summary.id)

        return VStack(spacing: 0) {
            ZStack(alignment: .bottomLeading) {
                LinearGradient(
                    colors: [elemColor.opacity(0.32), rarityColor.opacity(0.18), Palette.surface],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                SilverRemoteImage(
                    urlString: !summary.portraitUrl.isEmpty ? summary.portraitUrl : summary.teamHeadIconUrl,
                    fallbackText: summary.displayName,
                    tint: elemColor,
                    contentMode: .fill
                )
                .frame(height: 240)
                .frame(maxWidth: .infinity)
                .clipped()

                LinearGradient(
                    colors: [.clear, .clear, Color.black.opacity(0.75)],
                    startPoint: .top,
                    endPoint: .bottom
                )

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        badgePill(SilverStyle.rarityLabel(summary.rarity), bg: rarityColor)
                        if !summary.elementName.isEmpty {
                            badgePill(
                                summary.elementName,
                                icon: SilverStyle.elementSymbol(summary.elementName),
                                bg: elemColor
                            )
                        }
                        if !summary.identityName.isEmpty {
                            badgePill(summary.identityName, bg: Color.white.opacity(0.22))
                        }
                        if !summary.tagName.isEmpty {
                            badgePill(summary.tagName, bg: Color.white.opacity(0.18))
                        }
                    }

                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(summary.displayName)
                            .font(RelayFont.display(28, weight: .bold))
                            .foregroundStyle(.white)
                        if !summary.title.isEmpty && summary.title != summary.displayName {
                            Text(summary.title)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.white.opacity(0.82))
                        }
                        Spacer()
                    }
                }
                .padding(16)
            }
            .frame(height: 240)
            .clipped()

            HStack(spacing: 10) {
                if let bday = detail?.birthday, !bday.isEmpty {
                    Label(bday, systemImage: "gift")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Palette.textSecondary)
                } else {
                    Text("图鉴静态资料 · 不含实时面板")
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.textSecondary)
                }

                Spacer()

                if pullCount > 0 {
                    Text("破幕获得 ×\(pullCount)")
                        .font(.system(size: 11.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(SilverStyle.gold)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(SilverStyle.gold.opacity(0.15)))
                }

                Button {
                    Haptics.selection()
                    silver.toggleManualOwned(characterId: summary.id)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isOwned ? "checkmark.seal.fill" : "plus.circle")
                            .font(.system(size: 12))
                        Text(isManual ? "已手动标记" : (isOwned ? "已持有" : "标记持有"))
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isOwned ? .white : SilverStyle.accent)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5.5)
                    .background(Capsule().fill(isOwned ? SilverStyle.gold : SilverStyle.accent.opacity(0.14)))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(Palette.surface)
        }
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(Palette.hairline, lineWidth: 0.6)
        )
    }

    private func badgePill(_ text: String, icon: String? = nil, bg: Color) -> some View {
        HStack(spacing: 3) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .bold))
            }
            Text(text)
                .font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(bg))
    }

    // MARK: - Base Stat Curve Card (Lv.1 - Lv.80)

    private func statsCard(detail: SilverCharacterDetail) -> some View {
        let maxLv = detail.maxStatLevel
        let currentLv = max(1, min(maxLv, Int(statLevel.rounded())))

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("基础属性曲线")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("Lv.\(currentLv)")
                    .font(RelayFont.rounded(14, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(SilverStyle.accent)
                    .contentTransition(.numericText())
            }

            HStack(spacing: 10) {
                ForEach(detail.stats) { stat in
                    VStack(spacing: 4) {
                        Text(stat.name)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Palette.textSecondary)
                        Text(stat.value(atLevel: currentLv))
                            .font(RelayFont.rounded(19, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(Palette.textPrimary)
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
                HStack(spacing: 10) {
                    Text("Lv.1")
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.textTertiary)
                    Slider(value: levelBinding, in: 1...Double(maxLv), step: 1)
                        .tint(SilverStyle.accent)
                    Text("Lv.\(maxLv)")
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.textTertiary)
                }
            }
        }
        .padding(16)
        .cardSurface()
    }

    // MARK: - Skills & Lv.1-20 Multipliers Card

    private func abilitiesCard(detail: SilverCharacterDetail) -> some View {
        let safeIdx = max(0, min(detail.abilities.count - 1, selectedAbilityIdx))
        let ability = detail.abilities[safeIdx]
        let maxSkillLv = ability.maxSkillLevel
        let currentSkillLv = max(1, min(maxSkillLv, Int(skillLevel.rounded())))
        let elemColor = SilverStyle.elementColor(detail.summary.elementName)

        return VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("技能与倍率")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                if !ability.briefIntro.isEmpty && !ability.intro.isEmpty {
                    Button {
                        Haptics.selection()
                        showFullSkillDesc.toggle()
                    } label: {
                        Text(showFullSkillDesc ? "切至简述" : "展开详述")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(SilverStyle.accent)
                    }
                    .buttonStyle(.plain)
                }
            }

            // Skill tab strip
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(detail.abilities.enumerated()), id: \.offset) { idx, ab in
                        let selected = idx == safeIdx
                        Button {
                            Haptics.selection()
                            selectedAbilityIdx = idx
                            let nextMax = ab.maxSkillLevel
                            if Int(skillLevel.rounded()) > nextMax {
                                skillLevel = Double(nextMax)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                if !ab.iconUrl.isEmpty {
                                    SilverRemoteImage(
                                        urlString: ab.iconUrl,
                                        fallbackText: ab.typeName,
                                        tint: elemColor,
                                        contentMode: .fit
                                    )
                                    .frame(width: 22, height: 22)
                                    .clipShape(Circle())
                                    .background(Circle().fill(Color.black.opacity(0.25)))
                                }
                                Text(ab.typeName)
                                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                            }
                            .foregroundStyle(selected ? .white : Palette.textSecondary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(selected ? elemColor : Palette.fieldFill))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Active skill header
            HStack(spacing: 11) {
                if !ability.iconUrl.isEmpty {
                    SilverRemoteImage(
                        urlString: ability.iconUrl,
                        fallbackText: ability.name,
                        tint: elemColor,
                        contentMode: .fit
                    )
                    .frame(width: 42, height: 42)
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(hex: 0x161822)))
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(ability.name.isEmpty ? ability.typeName : ability.name)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Palette.textPrimary)
                    Text(ability.typeName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(elemColor)
                }
                Spacer()
            }

            // Description body
            let descText = (showFullSkillDesc && !ability.intro.isEmpty) ? ability.intro : (ability.briefIntro.isEmpty ? ability.intro : ability.briefIntro)
            if !descText.isEmpty {
                Text(descText)
                    .font(.system(size: 13.5))
                    .lineSpacing(4)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Multiplier table with level slider
            if !ability.stats.isEmpty {
                Divider().overlay(Palette.hairline)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("技能倍率")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Palette.textPrimary)
                        Spacer()
                        Text("Lv.\(currentSkillLv) / \(maxSkillLv)")
                            .font(RelayFont.rounded(13, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(elemColor)
                            .contentTransition(.numericText())
                    }

                    if maxSkillLv > 1 {
                        let skillBinding = Binding<Double>(
                            get: { min(Double(maxSkillLv), max(1, skillLevel)) },
                            set: { skillLevel = $0 }
                        )
                        Slider(value: skillBinding, in: 1...Double(maxSkillLv), step: 1)
                            .tint(elemColor)
                    }

                    VStack(spacing: 6) {
                        ForEach(Array(ability.stats.enumerated()), id: \.offset) { _, st in
                            HStack(alignment: .firstTextBaseline) {
                                Text(st.name)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(Palette.textSecondary)
                                Spacer(minLength: 8)
                                Text(st.value(atLevel: currentSkillLv))
                                    .font(RelayFont.mono(12.5, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(Palette.textPrimary)
                                    .multilineTextAlignment(.trailing)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.fieldFill))
                        }
                    }
                }
            }

            // Skill branch nodes
            if !ability.nodes.isEmpty {
                Divider().overlay(Palette.hairline)
                VStack(alignment: .leading, spacing: 7) {
                    Text("技能分支天赋")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Palette.textSecondary)
                    ForEach(Array(ability.nodes.enumerated()), id: \.offset) { _, node in
                        HStack(spacing: 8) {
                            Image(systemName: "sparkle")
                                .font(.system(size: 10.5))
                                .foregroundStyle(SilverStyle.gold)
                            Text(node.name)
                                .font(.system(size: 12.5))
                                .foregroundStyle(Palette.textPrimary)
                            Spacer()
                            if let val = node.formattedValue {
                                Text(val)
                                    .font(RelayFont.mono(12, weight: .semibold))
                                    .foregroundStyle(SilverStyle.gold)
                            }
                        }
                    }
                }
            }

            // Upgrade materials for next level if available
            if let stage = ability.materials.first(where: { $0.level == String(currentSkillLv) }) ?? ability.materials.first {
                Divider().overlay(Palette.hairline)
                VStack(alignment: .leading, spacing: 7) {
                    Text(stage.level.allSatisfy(\.isNumber) ? "升级材料（Lv.\(stage.level)）" : "升级材料（\(stage.level)）")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Palette.textSecondary)
                    materialStrip(items: stage.items)
                }
            }
        }
        .padding(16)
        .cardSurface()
    }

    // MARK: - Personas (Constellations 1-6)

    private func personasCard(personas: [SilverPersona]) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("潜能 / 共鸣链")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("\(personas.count) 阶")
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.textSecondary)
            }

            ForEach(personas) { p in
                HStack(alignment: .top, spacing: 10) {
                    ZStack {
                        if !p.iconUrl.isEmpty {
                            SilverRemoteImage(
                                urlString: p.iconUrl,
                                fallbackText: "\(p.stage)",
                                tint: SilverStyle.gold,
                                contentMode: .fit
                            )
                            .frame(width: 34, height: 34)
                            .padding(3)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(hex: 0x161822)))
                        } else {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(SilverStyle.gold.opacity(0.16))
                                .frame(width: 40, height: 40)
                            Text("\(p.stage)")
                                .font(RelayFont.rounded(15, weight: .bold))
                                .foregroundStyle(SilverStyle.gold)
                        }
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text("潜能 \(p.stage)")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(SilverStyle.gold)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(SilverStyle.gold.opacity(0.14)))
                            Text(p.name)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(Palette.textPrimary)
                        }
                        if !p.desc.isEmpty {
                            Text(p.desc)
                                .font(.system(size: 12.5))
                                .lineSpacing(3)
                                .foregroundStyle(Palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.vertical, 4)

                if p.id != personas.last?.id {
                    Divider().overlay(Palette.hairline)
                }
            }
        }
        .padding(16)
        .cardSurface()
    }

    // MARK: - Breakthrough Materials

    private func breakthroughCard(stages: [SilverStageMaterials]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                Haptics.selection()
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    showBreakthroughMaterials.toggle()
                }
            } label: {
                HStack {
                    Text("角色突破材料")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Palette.textPrimary)
                    Spacer()
                    Text("\(stages.count) 阶段")
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.textSecondary)
                    Image(systemName: showBreakthroughMaterials ? "chevron.up" : "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.textTertiary)
                }
            }
            .buttonStyle(.plain)

            if showBreakthroughMaterials {
                ForEach(stages) { stage in
                    VStack(alignment: .leading, spacing: 6) {
                        Text("突破阶段 \(stage.level)")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Palette.textSecondary)
                        materialStrip(items: stage.items)
                    }
                    .padding(.top, 4)
                }
            }
        }
        .padding(16)
        .cardSurface()
    }

    // MARK: - Bio & Gifts

    private func bioAndGiftsCard(detail: SilverCharacterDetail) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                Haptics.selection()
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    showBioSection.toggle()
                }
            } label: {
                HStack {
                    Text("角色档案与好感礼物")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Palette.textPrimary)
                    Spacer()
                    Image(systemName: showBioSection ? "chevron.up" : "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.textTertiary)
                }
            }
            .buttonStyle(.plain)

            if showBioSection {
                if let bio = detail.bio {
                    if !bio.description.isEmpty {
                        Text(bio.description)
                            .font(.system(size: 13))
                            .lineSpacing(3.5)
                            .foregroundStyle(Palette.textSecondary)
                    }
                    if !bio.likes.isEmpty {
                        LabeledContent("喜好", value: bio.likes)
                            .font(.system(size: 12.5))
                    }
                    if !bio.dislikes.isEmpty {
                        LabeledContent("厌恶", value: bio.dislikes)
                            .font(.system(size: 12.5))
                    }
                    if !bio.impressions.isEmpty {
                        LabeledContent("印象", value: bio.impressions)
                            .font(.system(size: 12.5))
                    }
                }
                if !detail.preferrableGifts.isEmpty {
                    Text("偏好礼物")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.textSecondary)
                        .padding(.top, 4)
                    materialStrip(items: detail.preferrableGifts)
                }
            }
        }
        .padding(16)
        .cardSurface()
    }

    private func materialStrip(items: [SilverMaterialItem]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(spacing: 6) {
                        if !item.iconUrl.isEmpty {
                            SilverRemoteImage(
                                urlString: item.iconUrl,
                                fallbackText: item.name,
                                tint: SilverStyle.rarityColor(item.rarity),
                                contentMode: .fit
                            )
                            .frame(width: 24, height: 24)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        Text(item.name)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Palette.textPrimary)
                        if item.amount > 1 {
                            Text("×\(item.amount)")
                                .font(RelayFont.mono(11, weight: .semibold))
                                .foregroundStyle(SilverStyle.rarityColor(item.rarity))
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.fieldFill))
                }
            }
        }
    }
}
