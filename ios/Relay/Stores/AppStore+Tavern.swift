import SwiftUI

/// Pure UI state classifier for `TavernStatus`, ensuring fatal startup errors never
/// masquerade as an infinite "engine starting" loading state.
enum TavernEngineDisplayState: Equatable, Sendable {
    case disabled
    case needsLogin
    case startupFailed(String)
    case starting
    case ready

    static func classify(_ status: TavernStatus) -> TavernEngineDisplayState {
        if !status.enabled {
            return .disabled
        }
        if status.needsLogin {
            return .needsLogin
        }
        if status.ready {
            return .ready
        }
        if let err = status.lastError?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty {
            return .startupFailed(err)
        }
        return .starting
    }
}

/// Pure merge logic for incremental/windowed SillyTavern chat state updates.
enum TavernStateMerger {
    /// Merges an incremental/windowed server `TavernChatState` over a cached local conversation,
    /// preserving `unchangedMesIds` and any already-scrolled older history before the server's window.
    static func merge(
        incoming: TavernChatState,
        existing: CachedTavernConversation?,
        isReset: Bool
    ) -> TavernChatState {
        guard !isReset, let existing else {
            var clean = incoming
            clean.unchangedMesIds = nil
            return clean
        }
        let sameChar = incoming.character?.id == existing.characterId
        let incomingNorm = RelayDiskCache.normalizeChatFile(incoming.chatFile)
        let existingNorm = RelayDiskCache.normalizeChatFile(existing.chatFile)
        guard sameChar, !incomingNorm.isEmpty, incomingNorm == existingNorm else {
            var clean = incoming
            clean.unchangedMesIds = nil
            return clean
        }

        let unchangedSet = Set(incoming.unchangedMesIds ?? [])
        let serverIds = incoming.messages.map(\.mesId) + (incoming.unchangedMesIds ?? [])
        let serverWindowMin = serverIds.min()
        let totalCount = incoming.totalMessageCount

        var byId: [Int: TavernMessage] = [:]
        for msg in existing.messages {
            if let totalCount, msg.mesId >= totalCount { continue }
            let isUnchanged = unchangedSet.contains(msg.mesId)
            let isOlderHistory = serverWindowMin != nil && msg.mesId < serverWindowMin!
            if isUnchanged || isOlderHistory {
                byId[msg.mesId] = msg
            }
        }
        for msg in incoming.messages {
            byId[msg.mesId] = msg
        }

        let mergedMessages = byId.values.sorted { $0.mesId < $1.mesId }
        let computedHasMore: Bool
        if let firstId = mergedMessages.first?.mesId {
            computedHasMore = firstId > 0
        } else {
            computedHasMore = incoming.hasMore ?? false
        }

        var merged = incoming
        merged.messages = mergedMessages
        merged.hasMore = computedHasMore
        merged.unchangedMesIds = nil
        return merged
    }
}

extension AppStore {
    // MARK: - Tavern (SillyTavern Bridge)

    func resetTavernState() {
        tavernStatus = nil
        tavernLoginUsers = []
        tavernCharacters = []
        tavernChats = [:]
        tavernStates.removeAll()
        tavernVariablesByCharId.removeAll()
        tavernGeneratingCharIds.removeAll()
        tavernGenerationErrors.removeAll()
        tavernLoadingCharIds.removeAll()
        tavernLoadingOlderCharIds.removeAll()
        tavernMutatingCharIds.removeAll()
        tavernSelectSeqByChar.removeAll()
        notifiedTavernErrorIds.removeAll()
        notifiedTavernErrorOrder.removeAll()
        isLoadingTavern = false
        isLoggingInTavern = false
        isReloadingTavern = false
        tavernError = nil
        activeTavernCharacterId = nil
        tavernConversationMemory.removeAll()
        tavernConversationMemoryOrder.removeAll()
        latestChatByChar.removeAll()
        latestChatHydrated = false
        TavernAssetCache.shared.clear()
    }

    func notifyTavernGenerationError(_ err: TavernGenerationError) {
        guard !notifiedTavernErrorIds.contains(err.id) else { return }
        notifiedTavernErrorIds.insert(err.id)
        notifiedTavernErrorOrder.append(err.id)
        if notifiedTavernErrorOrder.count > 200 {
            let dropCount = notifiedTavernErrorOrder.count - 150
            for evicted in notifiedTavernErrorOrder.prefix(dropCount) {
                notifiedTavernErrorIds.remove(evicted)
            }
            notifiedTavernErrorOrder.removeFirst(dropCount)
        }
        Haptics.error()
        showBanner(err.message, isError: true, tavernCharacterId: err.characterId)
        let charLabel = err.characterName ?? "角色"
        NotificationManager.shared.notifyError(
            title: "酒馆 · \(charLabel) \(err.badgeTitle)",
            body: err.message,
            identifier: "tavern-err-\(err.id)",
            tavernCharacterId: err.characterId
        )
    }

    func syncTavernStatus(_ status: TavernStatus, notifyErrors: Bool) {
        let wasReady = tavernStatus?.ready == true
        tavernStatus = status
        let activeGenIds = status.effectiveGeneratingCharacterIds
        tavernGeneratingCharIds = activeGenIds

        for cid in Array(tavernStates.keys) {
            guard var st = tavernStates[cid] else { continue }
            var changed = false
            if st.status != status {
                st.status = status
                changed = true
            }
            var clearedStreaming = false
            if !activeGenIds.contains(cid) {
                for idx in st.messages.indices where st.messages[idx].isStreaming {
                    st.messages[idx].isStreaming = false
                    clearedStreaming = true
                    changed = true
                }
            }
            if changed {
                tavernStates[cid] = st
                if clearedStreaming {
                    persistTavernConversation(
                        from: st,
                        variablesJSON: tavernVariablesByCharId[cid] ?? "{}"
                    )
                }
            }
        }

        if let errMap = status.generationErrorsByCharacter {
            var nextErrors: [Int: TavernGenerationError] = [:]
            for (key, err) in errMap {
                if let cid = Int(key) ?? err.characterId {
                    nextErrors[cid] = err
                }
            }
            tavernGenerationErrors = nextErrors
            if notifyErrors {
                for err in nextErrors.values where !notifiedTavernErrorIds.contains(err.id) {
                    notifyTavernGenerationError(err)
                }
            }
        } else if let err = status.lastGenerationError {
            if let cid = err.characterId ?? status.currentCharacterId {
                tavernGenerationErrors[cid] = err
            }
            if notifyErrors && !notifiedTavernErrorIds.contains(err.id) {
                notifyTavernGenerationError(err)
            }
        } else {
            tavernGenerationErrors.removeAll()
        }

        if !wasReady && status.enabled && status.ready && !status.needsLogin && tavernCharacters.isEmpty && !isLoadingTavern && api != nil {
            trackTask { [weak self] in
                await self?.loadTavernOverview()
            }
        }
    }

    func applyTavernState(
        _ state: TavernChatState,
        expectedCharacterId: Int? = nil,
        rawVariablesJSON: String? = nil,
        persist: Bool = true
    ) {
        syncTavernStatus(state.status, notifyErrors: false)
        if let expected = expectedCharacterId,
           let actual = state.character?.id,
           actual != expected {
            return
        }
        guard let cid = state.character?.id ?? expectedCharacterId else { return }

        let varsJSON = rawVariablesJSON ?? state.variablesJSON
        tavernStates[cid] = state
        tavernVariablesByCharId[cid] = varsJSON

        if let char = state.character,
           let idx = tavernCharacters.firstIndex(where: { $0.id == char.id }) {
            tavernCharacters[idx] = char
        }
        if persist {
            persistTavernConversation(from: state, variablesJSON: varsJSON)
        }
    }

    func clearTavernGenerationError(characterId: Int) async {
        _ = withAnimation(.easeOut(duration: 0.2)) {
            tavernGenerationErrors.removeValue(forKey: characterId)
        }
        if tavernStatus?.lastGenerationError?.characterId == characterId {
            tavernStatus?.lastGenerationError = nil
        }
        tavernStatus?.generationErrorsByCharacter?.removeValue(forKey: String(characterId))
        tavernStates[characterId]?.status.lastGenerationError = nil
        guard let api else { return }
        if let res = try? await api.tavernClearError(characterId: characterId) {
            syncTavernStatus(res.status, notifyErrors: false)
        }
    }

    func existingConversationForMerge(characterId: Int, chatFile: String?) -> CachedTavernConversation? {
        if let live = tavernStates[characterId] {
            let liveNorm = RelayDiskCache.normalizeChatFile(live.chatFile)
            let targetNorm = RelayDiskCache.normalizeChatFile(chatFile)
            if !liveNorm.isEmpty, targetNorm.isEmpty || liveNorm == targetNorm {
                return CachedTavernConversation(
                    characterId: characterId,
                    chatFile: live.chatFile ?? chatFile ?? "",
                    character: live.character,
                    userName: live.userName,
                    messages: live.messages,
                    variablesJSON: tavernVariablesByCharId[characterId] ?? "{}",
                    totalMessageCount: live.totalMessageCount,
                    hasMore: live.hasMore,
                    updatedAt: Date().timeIntervalSince1970 * 1000
                )
            }
        }
        let key = RelayDiskCache.conversationMemoryKey(characterId: characterId, chatFile: chatFile)
        return tavernConversationMemory[key]
    }

    private static let maxTavernConversationMemoryCount = 8

    func cacheTavernConversationInMemory(_ conversation: CachedTavernConversation, forKey memKey: String) {
        tavernConversationMemory[memKey] = conversation
        tavernConversationMemoryOrder.removeAll { $0 == memKey }
        tavernConversationMemoryOrder.append(memKey)
        while tavernConversationMemoryOrder.count > Self.maxTavernConversationMemoryCount {
            let evicted = tavernConversationMemoryOrder.removeFirst()
            tavernConversationMemory.removeValue(forKey: evicted)
        }
    }

    func cachedTavernConversation(characterId: Int, chatFile: String?) async -> CachedTavernConversation? {
        let sk = primaryServerKey
        if !latestChatHydrated {
            latestChatByChar = await RelayDiskCache.shared.loadLatestChatByChar(serverKey: sk)
            latestChatHydrated = true
        }
        let targetChat = chatFile ?? latestChatByChar[characterId] ?? tavernCharacter(id: characterId)?.chat
        guard let targetChat, !RelayDiskCache.normalizeChatFile(targetChat).isEmpty else { return nil }
        let memKey = RelayDiskCache.conversationMemoryKey(characterId: characterId, chatFile: targetChat)
        if let hit = tavernConversationMemory[memKey] {
            tavernConversationMemoryOrder.removeAll { $0 == memKey }
            tavernConversationMemoryOrder.append(memKey)
            return hit
        }
        if let disk = await RelayDiskCache.shared.loadTavernConversation(characterId: characterId, chatFile: targetChat, serverKey: sk) {
            cacheTavernConversationInMemory(disk, forKey: memKey)
            return disk
        }
        return nil
    }

    func persistTavernConversation(from state: TavernChatState, variablesJSON: String) {
        guard let charId = state.character?.id,
              let chatFile = state.chatFile,
              !RelayDiskCache.normalizeChatFile(chatFile).isEmpty else { return }

        let sanitizedMessages: [TavernMessage] = state.messages.map { msg in
            var copy = msg
            copy.isStreaming = false
            return copy
        }
        let cached = CachedTavernConversation(
            characterId: charId,
            chatFile: chatFile,
            character: state.character,
            userName: state.userName,
            messages: sanitizedMessages,
            variablesJSON: variablesJSON,
            totalMessageCount: state.totalMessageCount,
            hasMore: state.hasMore,
            updatedAt: Date().timeIntervalSince1970 * 1000
        )
        let memKey = RelayDiskCache.conversationMemoryKey(characterId: charId, chatFile: chatFile)
        cacheTavernConversationInMemory(cached, forKey: memKey)
        latestChatByChar[charId] = chatFile
        let latestMap = latestChatByChar
        let sk = primaryServerKey
        trackTask {
            await RelayDiskCache.shared.saveTavernConversation(cached, serverKey: sk)
            await RelayDiskCache.shared.saveLatestChatByChar(latestMap, serverKey: sk)
        }
    }

    func mergeTavernState(
        incoming: TavernChatState,
        existing: CachedTavernConversation?,
        isReset: Bool
    ) -> TavernChatState {
        TavernStateMerger.merge(incoming: incoming, existing: existing, isReset: isReset)
    }

    func loadTavernOverview() async {
        guard let api, !isLoadingTavern else { return }
        let sk = primaryServerKey
        if tavernCharacters.isEmpty, let cached = await RelayDiskCache.shared.loadTavernOverview(serverKey: sk) {
            var st = cached.status
            st.isGenerating = false
            st.generatingCharacterIds = []
            if tavernStatus == nil { tavernStatus = st }
            tavernCharacters = cached.characters
        }
        isLoadingTavern = true
        defer { isLoadingTavern = false }
        do {
            let statusRes = try await api.tavernStatus()
            syncTavernStatus(statusRes.status, notifyErrors: false)
            if let users = statusRes.loginUsers {
                tavernLoginUsers = users
            }
            tavernError = nil
            if statusRes.status.enabled && statusRes.status.ready && !statusRes.status.needsLogin {
                let charsRes = try await api.tavernCharacters()
                syncTavernStatus(charsRes.status, notifyErrors: false)
                withAnimation(.easeOut(duration: 0.22)) {
                    tavernCharacters = charsRes.characters
                }
                let snapshot = CachedTavernOverview(
                    status: charsRes.status,
                    characters: charsRes.characters,
                    updatedAt: Date().timeIntervalSince1970 * 1000
                )
                trackTask { await RelayDiskCache.shared.saveTavernOverview(snapshot, serverKey: sk) }
            }
        } catch {
            tavernError = error.localizedDescription
            if tavernStatus?.ready == false {
                showBanner("检查酒馆状态失败：\(error.localizedDescription)")
            }
        }
    }

    @discardableResult
    func loginTavern(handle: String, password: String) async -> Bool {
        guard let api, !isLoggingInTavern else { return false }
        let cleanHandle = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHandle.isEmpty else {
            showBanner("请输入酒馆用户名")
            return false
        }
        isLoggingInTavern = true
        defer { isLoggingInTavern = false }
        do {
            let res = try await api.tavernLogin(handle: cleanHandle, password: password)
            syncTavernStatus(res.status, notifyErrors: false)
            if let users = res.loginUsers { tavernLoginUsers = users }
            if res.status.needsLogin {
                Haptics.error()
                showBanner(res.status.lastError ?? "酒馆登录失败，请检查账号密码")
                return false
            }
            Haptics.success()
            showBanner("已登录酒馆", isError: false)
            await loadTavernOverview()
            return true
        } catch {
            Haptics.error()
            showBanner("酒馆登录失败：\(error.localizedDescription)")
            return false
        }
    }

    func reloadTavern() async {
        guard let api, !isReloadingTavern else { return }
        let sk = primaryServerKey
        isReloadingTavern = true
        defer { isReloadingTavern = false }
        do {
            let res = try await api.tavernReload()
            syncTavernStatus(res.status, notifyErrors: false)
            tavernCharacters = res.characters
            TavernAssetCache.shared.clear()
            tavernConversationMemory.removeAll()
            tavernConversationMemoryOrder.removeAll()
            let overview = CachedTavernOverview(
                status: res.status,
                characters: res.characters,
                updatedAt: Date().timeIntervalSince1970 * 1000
            )
            trackTask { await RelayDiskCache.shared.saveTavernOverview(overview, serverKey: sk) }
            Haptics.success()
            showBanner("已同步原版酒馆配置", isError: false)
            if let activeCharId = activeTavernCharacterId {
                await selectTavernCharacter(id: activeCharId, forceFull: true)
            }
        } catch {
            Haptics.error()
            showBanner("同步失败：\(error.localizedDescription)")
        }
    }

    func loadTavernChats(characterId: Int) async {
        guard let api else { return }
        let sk = primaryServerKey
        if tavernChats[characterId] == nil,
           let cached = await RelayDiskCache.shared.loadTavernChats(characterId: characterId, serverKey: sk) {
            tavernChats[characterId] = cached
        }
        do {
            let res = try await api.tavernCharacterChats(characterId: characterId)
            tavernChats[characterId] = res.chats
            let snapshot = res.chats
            trackTask { await RelayDiskCache.shared.saveTavernChats(snapshot, characterId: characterId, serverKey: sk) }
        } catch {
            if tavernChats[characterId] == nil {
                showBanner("读取历史聊天失败：\(error.localizedDescription)")
            }
        }
    }

    @discardableResult
    func selectTavernCharacter(
        id: Int,
        chatFile: String? = nil,
        createNew: Bool = false,
        forceFull: Bool = false
    ) async -> Bool {
        guard let api else { return false }
        let seq = (tavernSelectSeqByChar[id] ?? 0) + 1
        tavernSelectSeqByChar[id] = seq
        if createNew || forceFull {
            tavernGenerationErrors.removeValue(forKey: id)
        }

        let targetChatNorm = RelayDiskCache.normalizeChatFile(chatFile)
        let liveInMem = (!createNew && !forceFull) ? tavernStates[id] : nil
        let liveMatchesChat = liveInMem.map { st in
            targetChatNorm.isEmpty || RelayDiskCache.normalizeChatFile(st.chatFile) == targetChatNorm
        } ?? false

        var cached: CachedTavernConversation? = nil
        if !createNew && !forceFull && !liveMatchesChat {
            cached = await cachedTavernConversation(characterId: id, chatFile: chatFile)
        }
        guard tavernSelectSeqByChar[id] == seq else { return true }

        let baselineForMerge: CachedTavernConversation?
        if liveMatchesChat {
            baselineForMerge = existingConversationForMerge(characterId: id, chatFile: chatFile ?? liveInMem?.chatFile)
            tavernLoadingCharIds.remove(id)
        } else if let cached {
            var baseStatus = tavernStatus ?? TavernStatus(enabled: true, ready: true)
            baseStatus.currentCharacterId = id
            baseStatus.currentCharacterName = cached.character?.name ?? tavernCharacter(id: id)?.name
            baseStatus.currentChatFile = cached.chatFile
            let hydrated = TavernChatState(
                status: baseStatus,
                character: cached.character ?? tavernCharacter(id: id),
                chatFile: cached.chatFile,
                userName: cached.userName,
                messages: cached.messages,
                variables: [:],
                totalMessageCount: cached.totalMessageCount,
                hasMore: cached.hasMore ?? ((cached.messages.first?.mesId ?? 0) > 0)
            )
            // Instant 0ms render from local cache with no spinner.
            tavernStates[id] = hydrated
            tavernVariablesByCharId[id] = cached.variablesJSON
            baselineForMerge = cached
            tavernLoadingCharIds.remove(id)
        } else {
            baselineForMerge = nil
            tavernLoadingCharIds.insert(id)
        }
        defer {
            if tavernSelectSeqByChar[id] == seq {
                tavernLoadingCharIds.remove(id)
            }
        }

        var knownChatFile: String? = nil
        var knownHashes: [String: String]? = nil
        if !createNew && !forceFull, let baselineForMerge, !baselineForMerge.messages.isEmpty {
            let recent = baselineForMerge.messages
                .filter { !$0.isStreaming && !$0.renderedHash.isEmpty }
                .suffix(45)
            if !recent.isEmpty {
                var hashes: [String: String] = [:]
                hashes.reserveCapacity(recent.count)
                for m in recent {
                    hashes[String(m.mesId)] = m.renderedHash
                }
                knownChatFile = baselineForMerge.chatFile
                knownHashes = hashes
            }
        }

        do {
            let res = try await api.tavernSelect(
                characterId: id,
                chatFile: chatFile,
                createNew: createNew,
                knownChatFile: knownChatFile,
                knownHashes: knownHashes
            )
            guard tavernSelectSeqByChar[id] == seq else { return true }
            let merged = mergeTavernState(
                incoming: res.state,
                existing: baselineForMerge,
                isReset: createNew || forceFull
            )
            applyTavernState(merged, expectedCharacterId: id, persist: true)
            if createNew {
                Haptics.success()
                trackTask { await self.loadTavernChats(characterId: id) }
            }
            return true
        } catch {
            guard tavernSelectSeqByChar[id] == seq else { return false }
            Haptics.error()
            if baselineForMerge == nil || createNew || forceFull || tavernStatus?.ready == false {
                showBanner("切换角色聊天失败：\(error.localizedDescription)")
            }
            return false
        }
    }

    func loadTavernCurrent(characterId: Int) async {
        guard let api else { return }
        do {
            let res = try await api.tavernCurrent(characterId: characterId)
            let resolvedId = res.state.character?.id ?? characterId
            guard resolvedId == characterId else { return }
            var existing = existingConversationForMerge(characterId: characterId, chatFile: res.state.chatFile)
            if existing == nil {
                existing = await cachedTavernConversation(characterId: characterId, chatFile: res.state.chatFile)
            }
            let merged = mergeTavernState(incoming: res.state, existing: existing, isReset: false)
            applyTavernState(merged, expectedCharacterId: characterId, persist: true)
        } catch {
            if tavernStates[characterId] == nil {
                showBanner("读取当前酒馆会话失败：\(error.localizedDescription)")
            }
        }
    }

    func loadOlderTavernMessages(characterId: Int) async {
        guard let api,
              !tavernLoadingOlderCharIds.contains(characterId),
              let current = tavernStates[characterId],
              current.hasMore == true,
              let oldestMesId = current.messages.map(\.mesId).min(),
              oldestMesId > 0 else { return }

        let anchorChatFile = current.chatFile
        tavernLoadingOlderCharIds.insert(characterId)
        defer { tavernLoadingOlderCharIds.remove(characterId) }

        do {
            let res = try await api.tavernCurrent(characterId: characterId, limit: 25, before: oldestMesId)
            guard var latest = tavernStates[characterId],
                  latest.character?.id == characterId,
                  latest.chatFile == anchorChatFile else { return }

            var byId: [Int: TavernMessage] = [:]
            for m in res.state.messages {
                byId[m.mesId] = m
            }
            for m in latest.messages {
                byId[m.mesId] = m
            }
            latest.messages = byId.values.sorted { $0.mesId < $1.mesId }
            latest.hasMore = (latest.messages.first?.mesId ?? 0) > 0
            if let total = res.state.totalMessageCount {
                latest.totalMessageCount = total
            }
            tavernStates[characterId] = latest
            persistTavernConversation(
                from: latest,
                variablesJSON: tavernVariablesByCharId[characterId] ?? "{}"
            )
            Haptics.selection()
        } catch {
            showBanner("加载更早消息失败：\(error.localizedDescription)")
        }
    }

    func mergeAndApplyTavernState(
        _ incoming: TavernChatState,
        expectedCharacterId: Int? = nil,
        rawVariablesJSON: String? = nil
    ) {
        if let expected = expectedCharacterId,
           let actual = incoming.character?.id,
           actual != expected {
            return
        }
        guard let cid = incoming.character?.id ?? expectedCharacterId else { return }
        let existing = existingConversationForMerge(characterId: cid, chatFile: incoming.chatFile)
        let merged = mergeTavernState(incoming: incoming, existing: existing, isReset: false)
        applyTavernState(merged, expectedCharacterId: cid, rawVariablesJSON: rawVariablesJSON, persist: true)
    }

    @discardableResult
    func sendTavernMessage(text: String, characterId: Int) async -> Bool {
        guard let api else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        tavernGenerationErrors.removeValue(forKey: characterId)
        tavernGeneratingCharIds.insert(characterId)
        Haptics.tap(.soft)
        do {
            let res = try await api.tavernSend(text: trimmed, characterId: characterId)
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                mergeAndApplyTavernState(res.state, expectedCharacterId: characterId)
            }
            return true
        } catch {
            tavernGeneratingCharIds.remove(characterId)
            Haptics.error()
            showBanner("发送失败：\(error.localizedDescription)")
            return false
        }
    }

    func stopTavernGeneration(characterId: Int) async {
        guard let api else { return }
        Haptics.tap(.rigid)
        do {
            _ = try await api.tavernStop(characterId: characterId)
            streamBuffer.dropTavern(characterId: characterId)
            tavernGeneratingCharIds.remove(characterId)
            if var cur = tavernStates[characterId] {
                for idx in cur.messages.indices where cur.messages[idx].isStreaming {
                    cur.messages[idx].isStreaming = false
                }
                tavernStates[characterId] = cur
            }
        } catch {
            showBanner("停止生成失败：\(error.localizedDescription)")
        }
    }

    func regenerateTavern(characterId: Int) async {
        guard let api else { return }
        tavernGenerationErrors.removeValue(forKey: characterId)
        tavernGeneratingCharIds.insert(characterId)
        Haptics.tap(.soft)
        do {
            _ = try await api.tavernRegenerate(characterId: characterId)
        } catch {
            tavernGeneratingCharIds.remove(characterId)
            Haptics.error()
            showBanner("重新生成失败：\(error.localizedDescription)")
        }
    }

    func continueTavern(characterId: Int) async {
        guard let api else { return }
        tavernGenerationErrors.removeValue(forKey: characterId)
        tavernGeneratingCharIds.insert(characterId)
        Haptics.tap(.soft)
        do {
            _ = try await api.tavernContinue(characterId: characterId)
        } catch {
            tavernGeneratingCharIds.remove(characterId)
            Haptics.error()
            showBanner("继续生成失败：\(error.localizedDescription)")
        }
    }

    func swipeTavern(mesId: Int, direction: TavernSwipeDirection, characterId: Int) async {
        guard let api, !tavernMutatingCharIds.contains(characterId) else { return }
        tavernMutatingCharIds.insert(characterId)
        defer { tavernMutatingCharIds.remove(characterId) }
        Haptics.selection()
        do {
            let res = try await api.tavernSwipe(mesId: mesId, direction: direction, characterId: characterId)
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                mergeAndApplyTavernState(res.state, expectedCharacterId: characterId)
            }
        } catch {
            Haptics.error()
            showBanner("切换回复失败：\(error.localizedDescription)")
        }
    }

    @discardableResult
    func editTavernMessage(mesId: Int, text: String, characterId: Int) async -> Bool {
        guard let api else { return false }
        tavernMutatingCharIds.insert(characterId)
        defer { tavernMutatingCharIds.remove(characterId) }
        do {
            let res = try await api.tavernEditMessage(mesId: mesId, text: text, characterId: characterId)
            mergeAndApplyTavernState(res.state, expectedCharacterId: characterId)
            Haptics.success()
            return true
        } catch {
            Haptics.error()
            showBanner("编辑消息失败：\(error.localizedDescription)")
            return false
        }
    }

    func deleteTavernMessage(mesId: Int, characterId: Int) async {
        guard let api else { return }
        tavernMutatingCharIds.insert(characterId)
        defer { tavernMutatingCharIds.remove(characterId) }
        let priorState = tavernStates[characterId]
        do {
            let res = try await api.tavernDeleteMessage(mesId: mesId, characterId: characterId)
            // Deleting mesId shifts all subsequent mesIds down; discard cached entries >= mesId
            // while preserving any earlier scrolled history strictly below both mesId and server window.
            var nextState = res.state
            if let prior = priorState,
               prior.character?.id == res.state.character?.id,
               RelayDiskCache.normalizeChatFile(prior.chatFile) == RelayDiskCache.normalizeChatFile(res.state.chatFile),
               let serverMin = res.state.messages.map(\.mesId).min() {
                if mesId >= serverMin {
                    let keptOlder = prior.messages.filter { $0.mesId < serverMin }
                    if !keptOlder.isEmpty {
                        nextState.messages = (keptOlder + res.state.messages).sorted { $0.mesId < $1.mesId }
                        nextState.hasMore = (nextState.messages.first?.mesId ?? 0) > 0
                    }
                } else {
                    nextState.hasMore = serverMin > 0
                }
            }
            withAnimation(.spring(response: 0.36, dampingFraction: 0.88)) {
                applyTavernState(nextState, expectedCharacterId: characterId, persist: true)
            }
            Haptics.tap(.medium)
        } catch {
            Haptics.error()
            showBanner("删除楼层失败：\(error.localizedDescription)")
        }
    }

    @discardableResult
    func runTavernSlash(_ command: String, characterId: Int) async -> String? {
        guard let api else { return nil }
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        do {
            let res = try await api.tavernSlash(command: trimmed, characterId: characterId)
            mergeAndApplyTavernState(res.state, expectedCharacterId: characterId)
            if let result = res.result, !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                showBanner(result, isError: false)
            }
            return res.result
        } catch {
            Haptics.error()
            showBanner("指令执行失败：\(error.localizedDescription)")
            return nil
        }
    }
}
