import SwiftUI

struct SilverCharactersView: View {
    @Environment(SilverStore.self) private var silver
    var onOpenCharacter: (String) -> Void

    @State private var searchText = ""
    @State private var selectedElement = "全部"
    @State private var selectedRarity: Int? = nil
    @State private var ownedOnly = false

    private let gridColumns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    private var availableElements: [String] {
        var seen: Set<String> = []
        var list = ["全部"]
        for ch in silver.codex.characters where !ch.elementName.isEmpty {
            if seen.insert(ch.elementName).inserted {
                list.append(ch.elementName)
            }
        }
        return list
    }

    private var filteredCharacters: [SilverCharacterSummary] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return silver.codex.characters.filter { ch in
            if selectedElement != "全部", ch.elementName != selectedElement {
                return false
            }
            if let selectedRarity, ch.rarity != selectedRarity {
                return false
            }
            if ownedOnly, !silver.isOwned(character: ch) {
                return false
            }
            if !q.isEmpty {
                let haystack = [ch.displayName, ch.title, ch.elementName, ch.identityName, ch.tagName]
                    .joined(separator: " ")
                    .lowercased()
                if !haystack.contains(q) {
                    return false
                }
            }
            return true
        }
    }

    private var ownedCount: Int {
        silver.codex.characters.filter { silver.isOwned(character: $0) }.count
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                if silver.codex.characters.isEmpty {
                    emptyOrLoadingCard
                } else {
                    summaryBar
                    searchBar
                    filterBar

                    if filteredCharacters.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 26, weight: .light))
                                .foregroundStyle(Palette.textSecondary)
                            Text("没有匹配的角色")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(Palette.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                        .cardSurface()
                    } else {
                        LazyVGrid(columns: gridColumns, spacing: 12) {
                            ForEach(filteredCharacters) { ch in
                                Button {
                                    Haptics.tap()
                                    onOpenCharacter(ch.id)
                                } label: {
                                    characterCard(ch)
                                }
                                .buttonStyle(.pressable)
                            }
                        }
                    }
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

    private var summaryBar: some View {
        HStack {
            HStack(spacing: 6) {
                Text("共 \(silver.codex.characters.count) 名角色")
                    .font(.system(size: 12.5, weight: .semibold))
                if ownedCount > 0 {
                    Text("· 已持有 \(ownedCount)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(SilverStyle.gold)
                }
            }
            .foregroundStyle(Palette.textSecondary)

            Spacer()

            if !silver.codex.gameVersion.isEmpty {
                Text("v\(silver.codex.gameVersion)")
                    .font(RelayFont.mono(11, weight: .medium))
                    .foregroundStyle(Palette.textTertiary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Palette.fieldFill))
            }
        }
        .padding(.horizontal, 4)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13.5))
                .foregroundStyle(Palette.textTertiary)
            TextField("搜索角色名、代号、职业或定位", text: $searchText)
                .font(.system(size: 14))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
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

    private var filterBar: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(availableElements, id: \.self) { elem in
                        let active = selectedElement == elem
                        let tint = elem == "全部" ? SilverStyle.accent : SilverStyle.elementColor(elem)
                        Button {
                            Haptics.selection()
                            selectedElement = elem
                        } label: {
                            HStack(spacing: 4) {
                                if elem != "全部" {
                                    Image(systemName: SilverStyle.elementSymbol(elem))
                                        .font(.system(size: 10.5, weight: .semibold))
                                }
                                Text(elem)
                            }
                            .font(.system(size: 12, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? .white : Palette.textSecondary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(active ? tint : Palette.surface))
                            .overlay(Capsule().stroke(Palette.hairline, lineWidth: 0.6))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack(spacing: 8) {
                rarityPill(title: "全星级", rarity: nil)
                rarityPill(title: "5★", rarity: 5)
                rarityPill(title: "4★", rarity: 4)
                Spacer()
                Button {
                    Haptics.selection()
                    ownedOnly.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: ownedOnly ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 11.5))
                        Text("仅看已持有")
                    }
                    .font(.system(size: 12, weight: ownedOnly ? .semibold : .medium))
                    .foregroundStyle(ownedOnly ? SilverStyle.gold : Palette.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(ownedOnly ? SilverStyle.gold.opacity(0.16) : Palette.surface))
                    .overlay(Capsule().stroke(ownedOnly ? SilverStyle.gold.opacity(0.38) : Palette.hairline, lineWidth: 0.6))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func rarityPill(title: String, rarity: Int?) -> some View {
        let active = selectedRarity == rarity
        let fill: Color = {
            guard active else { return Palette.surface }
            if let rarity { return SilverStyle.rarityColor(rarity) }
            return Palette.textPrimary
        }()
        return Button {
            Haptics.selection()
            selectedRarity = rarity
        } label: {
            Text(title)
                .font(.system(size: 12, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? .white : Palette.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(fill))
                .overlay(Capsule().stroke(Palette.hairline, lineWidth: 0.6))
        }
        .buttonStyle(.plain)
    }

    private func characterCard(_ ch: SilverCharacterSummary) -> some View {
        let elemColor = SilverStyle.elementColor(ch.elementName)
        let rarityColor = SilverStyle.rarityColor(ch.rarity)
        let pulls = silver.pullCount(forCharacter: ch)
        let owned = pulls > 0 || silver.ownership.manualCharacterIds.contains(ch.id)
        let artUrl = !ch.portraitUrl.isEmpty ? ch.portraitUrl : ch.teamHeadIconUrl

        return VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .top) {
                LinearGradient(
                    colors: [elemColor.opacity(0.24), rarityColor.opacity(0.12), Palette.surfaceRaised],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                SilverRemoteImage(
                    urlString: artUrl,
                    fallbackText: ch.displayName,
                    tint: elemColor,
                    contentMode: .fill
                )
                .frame(height: 158)
                .frame(maxWidth: .infinity)
                .clipped()

                LinearGradient(
                    colors: [.clear, .clear, Color.black.opacity(0.68)],
                    startPoint: .top,
                    endPoint: .bottom
                )

                HStack {
                    if !ch.elementName.isEmpty {
                        HStack(spacing: 3) {
                            Image(systemName: SilverStyle.elementSymbol(ch.elementName))
                                .font(.system(size: 9.5, weight: .bold))
                            Text(ch.elementName)
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(Capsule().fill(elemColor.opacity(0.86)))
                    }

                    Spacer()

                    Text(SilverStyle.rarityLabel(ch.rarity))
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(Capsule().fill(rarityColor.opacity(0.9)))
                }
                .padding(8)

                VStack {
                    Spacer()
                    HStack(alignment: .bottom) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(ch.displayName)
                                .font(RelayFont.display(17, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            if !ch.title.isEmpty && ch.title != ch.displayName {
                                Text(ch.title)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.82))
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        if owned {
                            Text(pulls > 0 ? "×\(pulls)" : "已持有")
                                .font(.system(size: 10, weight: .bold))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(SilverStyle.gold.opacity(0.92)))
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 9)
                }
            }
            .frame(height: 158)
            .clipped()

            HStack(spacing: 6) {
                if !ch.identityName.isEmpty {
                    Text(ch.identityName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                }
                if !ch.tagName.isEmpty {
                    Text(ch.tagName)
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Palette.textTertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background(Palette.surface)
        }
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(owned ? SilverStyle.gold.opacity(0.35) : Palette.hairline, lineWidth: owned ? 1 : 0.6)
        )
    }

    private var emptyOrLoadingCard: some View {
        VStack(spacing: 12) {
            if silver.isLoadingCodex {
                ProgressView()
                Text("正在从白银之城资料库拉取全角色与技能图鉴…")
                    .font(.system(size: 13.5))
                    .foregroundStyle(Palette.textSecondary)
            } else {
                Image(systemName: "person.2.slash")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(Palette.textSecondary)
                Text(silver.codexError ?? "暂无角色图鉴缓存")
                    .font(.system(size: 13.5))
                    .foregroundStyle(Palette.textSecondary)
                    .multilineTextAlignment(.center)
                Button("重新加载图鉴") {
                    Task { await silver.refreshCodex(force: true) }
                }
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .background(Capsule().fill(SilverStyle.accent))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .padding(.horizontal, 20)
        .cardSurface()
    }
}
