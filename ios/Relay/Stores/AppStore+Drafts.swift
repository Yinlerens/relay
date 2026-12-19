import Foundation

extension AppStore {
    // MARK: - Persistent Drafts (Agent & Tavern)

    func agentDraft(for sessionId: String) -> String {
        agentDrafts[sessionId] ?? ""
    }

    func hasAgentDraft(for sessionId: String) -> Bool {
        guard let text = agentDrafts[sessionId] else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func setAgentDraft(_ text: String, for sessionId: String) {
        if text.isEmpty {
            if agentDrafts.removeValue(forKey: sessionId) != nil {
                scheduleDraftsPersist()
            }
            return
        }
        if agentDrafts[sessionId] != text {
            agentDrafts[sessionId] = text
            scheduleDraftsPersist()
        }
    }

    func removeAgentDraft(for sessionId: String) {
        if agentDrafts.removeValue(forKey: sessionId) != nil {
            scheduleDraftsPersist()
        }
    }

    func tavernDraft(for characterId: Int) -> String {
        tavernDrafts[characterId] ?? ""
    }

    func hasTavernDraft(for characterId: Int) -> Bool {
        guard let text = tavernDrafts[characterId] else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func setTavernDraft(_ text: String, for characterId: Int) {
        if text.isEmpty {
            if tavernDrafts.removeValue(forKey: characterId) != nil {
                scheduleDraftsPersist()
            }
            return
        }
        if tavernDrafts[characterId] != text {
            tavernDrafts[characterId] = text
            scheduleDraftsPersist()
        }
    }

    func hydrateDraftsIfEmpty() async {
        if isPaired {
            let sk = primaryServerKey
            if let cached = await RelayDiskCache.shared.loadDrafts(serverKey: sk) {
                for (sid, text) in cached.agent where !isLocalSession(sid) && agentDrafts[sid] == nil {
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        agentDrafts[sid] = text
                    }
                }
                if tavernDrafts.isEmpty {
                    tavernDrafts = cached.tavern.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                }
            }
        }
        await hydrateLocalDraftsIfMissing()
    }

    func hydrateLocalDraftsIfMissing() async {
        guard isLocalNodeConfigured else { return }
        let localKey = localServerKey
        guard let cached = await RelayDiskCache.shared.loadDrafts(serverKey: localKey) else { return }
        for (sid, text) in cached.agent where isLocalSession(sid) && agentDrafts[sid] == nil {
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                agentDrafts[sid] = text
            }
        }
    }

    func clearDraftsState() {
        draftsSaveTask?.cancel()
        draftsSaveTask = nil
        agentDrafts = [:]
        tavernDrafts = [:]
    }

    func clearPrimaryDraftsState() {
        draftsSaveTask?.cancel()
        draftsSaveTask = nil
        agentDrafts = agentDrafts.filter { isLocalSession($0.key) }
        tavernDrafts = [:]
    }

    private func scheduleDraftsPersist() {
        draftsSaveTask?.cancel()
        let paired = isPaired
        let primaryKey = primaryServerKey
        let hasLocal = isLocalNodeConfigured
        let localKey = localServerKey
        let nonEmptyAgent = agentDrafts.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let primaryAgent = nonEmptyAgent.filter { !isLocalSession($0.key) }
        let localAgent = nonEmptyAgent.filter { isLocalSession($0.key) }
        let cleanTavern = tavernDrafts.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        draftsSaveTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            if paired && hasLocal && primaryKey == localKey {
                await RelayDiskCache.shared.saveDrafts(
                    CachedDrafts(agent: nonEmptyAgent, tavern: cleanTavern),
                    serverKey: primaryKey
                )
            } else {
                if paired {
                    await RelayDiskCache.shared.saveDrafts(
                        CachedDrafts(agent: primaryAgent, tavern: cleanTavern),
                        serverKey: primaryKey
                    )
                }
                if hasLocal {
                    await RelayDiskCache.shared.saveDrafts(
                        CachedDrafts(agent: localAgent, tavern: [:]),
                        serverKey: localKey
                    )
                }
            }
        }
    }
}
