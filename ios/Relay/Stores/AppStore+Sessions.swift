import SwiftUI

extension AppStore {
    // MARK: - Sessions

    func createSession(agentId: String, cwd: String? = nil) async -> SessionSummary? {
        guard let targetApi = api(forAgent: agentId) else { return nil }
        let local = isLocalAgent(agentId)
        let rawAgent = rawAgentId(for: agentId)
        creatingAgentIds.insert(agentId)
        defer { creatingAgentIds.remove(agentId) }
        do {
            let created = try await targetApi.createSession(agentId: rawAgent, cwd: cwd)
            withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                upsertSession(created, isLocal: local)
            }
            let routeId = routingTable.routeSessionId(forRaw: created.id, isLocal: local)
            if messages[routeId] == nil { messages[routeId] = [] }
            Haptics.success()
            return session(routeId) ?? created
        } catch {
            Haptics.error()
            showBanner("新建会话失败：\(error.localizedDescription)")
            return nil
        }
    }

    func loadSession(_ id: String) async {
        guard api(forSession: id) != nil else { return }
        let scope = nodeScope(forSession: id)
        let sk = cacheServerKey(forScope: scope)
        let rawId = rawSessionId(for: id)
        if messages[id] == nil {
            if let cached = await RelayDiskCache.shared.loadAgentSession(id: rawId, scope: scope, serverKey: sk) {
                let normalized = cached.messages
                    .map { msg -> Message in
                        var copy = msg
                        copy.sessionId = id
                        return copy
                    }
                    .sorted { $0.createdAt < $1.createdAt }
                messages[id] = normalized
            } else {
                loadingSessions.insert(id)
            }
        }
        await reloadMessages(id)
        loadingSessions.remove(id)
    }

    func reloadMessages(_ id: String) async {
        guard let targetApi = api(forSession: id) else { return }
        let local = isLocalSession(id)
        let scope: RelayNodeScope = local ? .local : .primary
        let sk = cacheServerKey(forScope: scope)
        let rawId = rawSessionId(for: id)
        do {
            let detail = try await targetApi.session(id: rawId)
            flushDeltas()
            upsertSession(detail.session, isLocal: local)
            let routeId = routingTable.routeSessionId(forRaw: detail.session.id, isLocal: local)
            let sorted = detail.messages
                .map { msg -> Message in
                    var copy = msg
                    copy.sessionId = routeId
                    return copy
                }
                .sorted { $0.createdAt < $1.createdAt }
            if messages[routeId] != sorted {
                messages[routeId] = sorted
            }
            let snapshot = CachedAgentSession(
                session: detail.session,
                messages: sorted,
                updatedAt: Date().timeIntervalSince1970 * 1000
            )
            trackTask {
                await RelayDiskCache.shared.saveAgentSession(snapshot, scope: scope, serverKey: sk)
            }
        } catch {
            if let apiError = error as? RelayAPIError, case .server(let status, _) = apiError, status == 404 {
                removeSessionLocally(id, expectedScope: scope)
            } else if messages[id] == nil {
                showBanner(error.localizedDescription)
            }
        }
    }

    func rename(_ id: String, to title: String) async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let targetApi = api(forSession: id), !trimmed.isEmpty else { return }
        let local = isLocalSession(id)
        let rawId = rawSessionId(for: id)
        let previous = rawSessionSnapshot(routeId: id, isLocal: local)
        if var s = previous {
            s.title = trimmed
            replaceSessionInPlace(s, isLocal: local)
        }
        do {
            let updated = try await targetApi.renameSession(id: rawId, title: trimmed)
            replaceSessionInPlace(updated, isLocal: local)
            Haptics.success()
        } catch {
            if let previous { replaceSessionInPlace(previous, isLocal: local) }
            showBanner("重命名失败：\(error.localizedDescription)")
        }
    }

    func setPinned(_ id: String, pinned: Bool) async {
        guard let targetApi = api(forSession: id) else { return }
        let local = isLocalSession(id)
        let rawId = rawSessionId(for: id)
        let previous = rawSessionSnapshot(routeId: id, isLocal: local)
        if var s = previous {
            s.pinned = pinned
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                upsertSession(s, isLocal: local)
            }
        }
        Haptics.selection()
        do {
            let updated = try await targetApi.setSessionPinned(id: rawId, pinned: pinned)
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                upsertSession(updated, isLocal: local)
            }
        } catch {
            if let previous {
                withAnimation { upsertSession(previous, isLocal: local) }
            }
            Haptics.error()
            showBanner("\(pinned ? "置顶" : "取消置顶")失败：\(error.localizedDescription)")
        }
    }

    func delete(_ id: String) async {
        guard let targetApi = api(forSession: id) else { return }
        let local = isLocalSession(id)
        let scope: RelayNodeScope = local ? .local : .primary
        let sk = cacheServerKey(forScope: scope)
        let rawId = rawSessionId(for: id)
        let snapshot = rawSessionSnapshot(routeId: id, isLocal: local)
        withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) {
            if local {
                localSessions.removeAll { $0.id == rawId }
            } else {
                primarySessions.removeAll { $0.id == rawId }
            }
            rebuildMergedAgentsAndSessions()
        }
        Haptics.tap(.medium)
        do {
            try await targetApi.deleteSession(id: rawId)
            messages[id] = nil
            removeAgentDraft(for: id)
            trackTask {
                await RelayDiskCache.shared.deleteAgentSession(id: rawId, scope: scope, serverKey: sk)
            }
        } catch {
            if let snapshot {
                withAnimation { upsertSession(snapshot, isLocal: local) }
            }
            showBanner("删除失败：\(error.localizedDescription)")
        }
    }

    func fetchWorkspaces(forAgent agentId: String? = nil) async -> [String] {
        let targetApi: RelayAPI?
        if let agentId {
            targetApi = api(forAgent: agentId)
        } else {
            targetApi = api
        }
        guard let targetApi else { return [] }
        return (try? await targetApi.workspaces()) ?? []
    }

    // MARK: - Quotas

    /// Loads Antigravity limits + CodeBuddy credit usage. `refresh` bypasses the server's 30s cache.
    func loadQuotas(refresh: Bool = false) async {
        guard let api, !isLoadingQuotas else { return }
        isLoadingQuotas = true
        defer { isLoadingQuotas = false }
        do {
            let overview = try await api.fetchQuotas(refresh: refresh)
            withAnimation(.spring(response: 0.5, dampingFraction: 0.86)) {
                quotas = overview
                quotaError = nil
            }
        } catch {
            quotaError = error.localizedDescription
        }
    }

    // MARK: - Config switching

    func setConfig(sessionId: String, kind: ConfigKind, configId: String? = nil, value: ConfigValue) async {
        guard let targetApi = api(forSession: sessionId) else { return }
        let local = isLocalSession(sessionId)
        let rawId = rawSessionId(for: sessionId)
        guard let previous = rawSessionSnapshot(routeId: sessionId, isLocal: local) else { return }
        let key = configKey(sessionId, kind, configId)
        guard !pendingConfigKeys.contains(key) else { return }

        var optimistic = previous
        switch kind {
        case .model:
            optimistic.currentModelId = value.stringValue
            if let idx = optimistic.configOptions.firstIndex(where: { $0.id == "model" }) {
                optimistic.configOptions[idx].currentValue = value
            }
        case .mode:
            optimistic.currentModeId = value.stringValue
        case .config:
            if let idx = optimistic.configOptions.firstIndex(where: { $0.id == configId }) {
                optimistic.configOptions[idx].currentValue = value
            }
            if configId == "model" {
                optimistic.currentModelId = value.stringValue
            }
        }
        withAnimation(.snappy(duration: 0.25)) {
            replaceSessionInPlace(optimistic, isLocal: local)
        }
        Haptics.selection()

        pendingConfigKeys.insert(key)
        defer { pendingConfigKeys.remove(key) }
        do {
            let updated = try await targetApi.setConfig(sessionId: rawId, kind: kind, configId: configId, value: value)
            withAnimation(.snappy(duration: 0.25)) {
                replaceSessionInPlace(updated, isLocal: local)
            }
        } catch {
            withAnimation { replaceSessionInPlace(previous, isLocal: local) }
            Haptics.error()
            showBanner("切换失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Prompting

    @discardableResult
    func send(sessionId: String, text: String, attachments: [Attachment]) async -> Bool {
        guard let targetApi = api(forSession: sessionId) else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return false }
        let rawId = rawSessionId(for: sessionId)

        let localId = "local-\(UUID().uuidString)"
        let local = Message(
            id: localId,
            sessionId: sessionId,
            role: .user,
            content: trimmed.isEmpty ? "[附件]" : trimmed,
            attachments: attachments,
            status: "completed"
        )
        withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
            appendLocal(local)
            setRunning(sessionId, true)
        }
        Haptics.tap(.soft)

        do {
            let result = try await targetApi.prompt(sessionId: rawId, text: trimmed, attachmentIds: attachments.map(\.id))
            if var list = messages[sessionId] {
                list.removeAll { $0.id == localId }
                messages[sessionId] = list
            }
            var userMsg = result.userMessage
            userMsg.sessionId = sessionId
            var assistantMsg = result.assistantMessage
            assistantMsg.sessionId = sessionId
            insertIfAbsent(userMsg)
            insertIfAbsent(assistantMsg)
            return true
        } catch {
            withAnimation {
                if var list = messages[sessionId] {
                    list.removeAll { $0.id == localId }
                    messages[sessionId] = list
                }
                setRunning(sessionId, false)
            }
            Haptics.error()
            showBanner("发送失败：\(error.localizedDescription)")
            return false
        }
    }

    func cancel(sessionId: String) async {
        guard let targetApi = api(forSession: sessionId) else { return }
        let rawId = rawSessionId(for: sessionId)
        Haptics.tap(.rigid)
        do {
            _ = try await targetApi.cancel(sessionId: rawId)
        } catch {
            showBanner("停止失败：\(error.localizedDescription)")
        }
    }

    func upload(sessionId: String? = nil, data: Data, filename: String, mimeType: String) async throws -> Attachment {
        let targetApi: RelayAPI?
        if let sessionId {
            targetApi = api(forSession: sessionId)
        } else {
            targetApi = api
        }
        guard let targetApi else { throw RelayAPIError.invalidURL }
        return try await targetApi.upload(data: data, filename: filename, mimeType: mimeType)
    }

    @discardableResult
    func saveSettings(barkUrl newValue: String, test: Bool) async -> Bool {
        guard let api else { return false }
        do {
            let saved = try await api.updateSettings(barkUrl: newValue.trimmingCharacters(in: .whitespacesAndNewlines), testBark: test)
            barkUrl = saved.barkUrl
            Haptics.success()
            showBanner(test ? "已保存，并发送测试推送" : "已保存推送设置", isError: false)
            return true
        } catch {
            Haptics.error()
            showBanner("保存失败：\(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Local session & message helpers

    private func rawSessionSnapshot(routeId: String, isLocal: Bool) -> SessionSummary? {
        let rawId = rawSessionId(for: routeId)
        if isLocal {
            return localSessions.first(where: { $0.id == rawId })
        }
        return primarySessions.first(where: { $0.id == rawId })
    }

    func upsertSession(_ s: SessionSummary, isLocal: Bool? = nil) {
        let targetLocal = isLocal ?? (isLocalSession(s.id) || (primarySessions.first(where: { $0.id == s.id }) == nil && isLocalAgent(s.agentId)))
        var raw = s
        raw.id = rawSessionId(for: s.id)
        if targetLocal {
            raw.agentId = rawAgentId(for: s.agentId)
            if let idx = localSessions.firstIndex(where: { $0.id == raw.id }) {
                localSessions[idx] = raw
            } else {
                localSessions.append(raw)
            }
        } else {
            if let idx = primarySessions.firstIndex(where: { $0.id == raw.id }) {
                primarySessions[idx] = raw
            } else {
                primarySessions.append(raw)
            }
        }
        rebuildMergedAgentsAndSessions()
    }

    /// Replace without reordering (used for config / rename so rows don't jump).
    func replaceSessionInPlace(_ s: SessionSummary, isLocal: Bool? = nil) {
        let targetLocal = isLocal ?? isLocalSession(s.id)
        var raw = s
        raw.id = rawSessionId(for: s.id)
        if targetLocal {
            raw.agentId = rawAgentId(for: s.agentId)
            if let idx = localSessions.firstIndex(where: { $0.id == raw.id }) {
                localSessions[idx] = raw
            }
        } else {
            if let idx = primarySessions.firstIndex(where: { $0.id == raw.id }) {
                primarySessions[idx] = raw
            }
        }
        let routeId = routingTable.routeSessionId(forRaw: raw.id, isLocal: targetLocal)
        if let idx = sessions.firstIndex(where: { $0.id == routeId }) {
            var routed = raw
            routed.id = routeId
            if targetLocal, let mappedAgent = routingTable.localAgentRouteByRawId[raw.agentId] {
                routed.agentId = mappedAgent
            }
            sessions[idx] = routed
        } else {
            upsertSession(raw, isLocal: targetLocal)
        }
    }

    func removeSessionLocally(_ id: String, expectedScope: RelayNodeScope? = nil) {
        let rawId = rawSessionId(for: id)
        let targetScope = expectedScope ?? nodeScope(forSession: id)
        if let expectedScope, session(id) != nil, nodeScope(forSession: id) != expectedScope {
            // Never allow a delete event from one node to remove another node's session.
            return
        }
        withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) {
            if targetScope == .local {
                localSessions.removeAll { $0.id == rawId }
            } else {
                primarySessions.removeAll { $0.id == rawId }
            }
            rebuildMergedAgentsAndSessions()
        }
        messages[id] = nil
        removeAgentDraft(for: id)
        let sk = cacheServerKey(forScope: targetScope)
        trackTask {
            await RelayDiskCache.shared.deleteAgentSession(id: rawId, scope: targetScope, serverKey: sk)
        }
    }

    func setRunning(_ sessionId: String, _ running: Bool) {
        let local = isLocalSession(sessionId)
        let rawId = rawSessionId(for: sessionId)
        if local {
            if let idx = localSessions.firstIndex(where: { $0.id == rawId }), localSessions[idx].isRunning != running {
                localSessions[idx].isRunning = running
            }
        } else {
            if let idx = primarySessions.firstIndex(where: { $0.id == rawId }), primarySessions[idx].isRunning != running {
                primarySessions[idx].isRunning = running
            }
        }
        guard let idx = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
        if sessions[idx].isRunning != running {
            sessions[idx].isRunning = running
        }
    }

    func updateSessionCommands(_ sessionId: String, _ commands: [SlashCommand]) {
        let local = isLocalSession(sessionId)
        let rawId = rawSessionId(for: sessionId)
        if local {
            if let idx = localSessions.firstIndex(where: { $0.id == rawId }) {
                localSessions[idx].availableCommands = commands
            }
        } else {
            if let idx = primarySessions.firstIndex(where: { $0.id == rawId }) {
                primarySessions[idx].availableCommands = commands
            }
        }
        if let idx = sessions.firstIndex(where: { $0.id == sessionId }) {
            sessions[idx].availableCommands = commands
        }
    }

    func updateSessionUsage(_ sessionId: String, contextUsed: Int, contextSize: Int) {
        let local = isLocalSession(sessionId)
        let rawId = rawSessionId(for: sessionId)
        if local {
            if let idx = localSessions.firstIndex(where: { $0.id == rawId }) {
                if contextSize > 0 { localSessions[idx].contextSize = contextSize }
                localSessions[idx].contextUsed = contextUsed
            }
        } else {
            if let idx = primarySessions.firstIndex(where: { $0.id == rawId }) {
                if contextSize > 0 { primarySessions[idx].contextSize = contextSize }
                primarySessions[idx].contextUsed = contextUsed
            }
        }
        if let idx = sessions.firstIndex(where: { $0.id == sessionId }) {
            if contextSize > 0 { sessions[idx].contextSize = contextSize }
            sessions[idx].contextUsed = contextUsed
        }
    }

    func appendLocal(_ message: Message) {
        var list = messages[message.sessionId] ?? []
        list.append(message)
        messages[message.sessionId] = list
    }

    func insertIfAbsent(_ message: Message) {
        guard var list = messages[message.sessionId] else { return }
        guard !list.contains(where: { $0.id == message.id }) else { return }
        list.append(message)
        list.sort { $0.createdAt < $1.createdAt }
        messages[message.sessionId] = list
    }

    func mutateMessage(sessionId: String, messageId: String, _ body: (inout Message) -> Void) {
        guard var list = messages[sessionId], let idx = list.lastIndex(where: { $0.id == messageId }) else { return }
        body(&list[idx])
        messages[sessionId] = list
    }
}
