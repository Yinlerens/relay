import SwiftUI

extension AppStore {
    // MARK: - WebSocket events

    /// Synchronous entry point (also used directly in unit tests) that decodes and routes a raw WS frame.
    func handleSocketData(_ data: Data, isLocal: Bool = false) {
        let event = SocketEventRouter.decode(data, isLocal: isLocal)
        applySocketEvent(event, isLocal: isLocal)
    }

    func applySocketEvent(_ event: RelaySocketEvent, isLocal: Bool) {
        switch event {
        case .pong, .ignored:
            return

        case .sessionCreated(let s):
            withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                upsertSession(s, isLocal: isLocal)
            }
            let routeId = routingTable.routeSessionId(forRaw: s.id, isLocal: isLocal)
            if messages[routeId] == nil {
                messages[routeId] = []
            }

        case .sessionUpdated(let s):
            upsertSession(s, isLocal: isLocal)

        case .configUpdated(let s):
            replaceSessionInPlace(s, isLocal: isLocal)

        case .sessionDeleted(let rawTarget):
            let routeId = routingTable.routeSessionId(forRaw: rawTarget, isLocal: isLocal)
            removeSessionLocally(routeId, expectedScope: isLocal ? .local : .primary)

        case .commandsUpdated(let rawSid, let commands):
            let sid = routingTable.routeSessionId(forRaw: rawSid, isLocal: isLocal)
            guard isLocalSession(sid) == isLocal else { return }
            updateSessionCommands(sid, commands)

        case .usageUpdated(let rawSid, let contextUsed, let contextSize):
            let sid = routingTable.routeSessionId(forRaw: rawSid, isLocal: isLocal)
            guard isLocalSession(sid) == isLocal else { return }
            updateSessionUsage(sid, contextUsed: contextUsed, contextSize: contextSize)

        case .turnStarted(let rawSid, let p):
            if let s = p.session { upsertSession(s, isLocal: isLocal) }
            let sid = routingTable.routeSessionId(forRaw: rawSid, isLocal: isLocal)
            guard session(sid) == nil || isLocalSession(sid) == isLocal else { return }
            setRunning(sid, true)
            if var user = p.userMessage {
                user.sessionId = sid
                if var list = messages[sid], let localIdx = list.lastIndex(where: { $0.id.hasPrefix("local-") && $0.role == .user }) {
                    list.remove(at: localIdx)
                    messages[sid] = list
                }
                insertIfAbsent(user)
            }
            if var assistant = p.assistantMessage {
                assistant.sessionId = sid
                insertIfAbsent(assistant)
            }

        case .textDelta(let rawSid, let p):
            let sid = routingTable.routeSessionId(forRaw: rawSid, isLocal: isLocal)
            guard session(sid) == nil || isLocalSession(sid) == isLocal else { return }
            streamBuffer.enqueueAgent(sessionId: sid, messageId: p.messageId, text: p.delta, thought: "")

        case .thoughtDelta(let rawSid, let p):
            let sid = routingTable.routeSessionId(forRaw: rawSid, isLocal: isLocal)
            guard session(sid) == nil || isLocalSession(sid) == isLocal else { return }
            streamBuffer.enqueueAgent(sessionId: sid, messageId: p.messageId, text: "", thought: p.delta)

        case .toolActivity(let rawSid, let p):
            let sid = routingTable.routeSessionId(forRaw: rawSid, isLocal: isLocal)
            guard session(sid) == nil || isLocalSession(sid) == isLocal else { return }
            flushDeltas()
            ensureAssistantPlaceholder(sessionId: sid, messageId: p.messageId)
            mutateMessage(sessionId: sid, messageId: p.messageId) { $0.toolCalls = p.toolCalls }

        case .messageAttachments(let rawSid, let p):
            let sid = routingTable.routeSessionId(forRaw: rawSid, isLocal: isLocal)
            guard session(sid) == nil || isLocalSession(sid) == isLocal else { return }
            flushDeltas()
            ensureAssistantPlaceholder(sessionId: sid, messageId: p.messageId)
            mutateMessage(sessionId: sid, messageId: p.messageId) { $0.attachments = p.attachments }

        case .turnCompleted(let rawSid, let p):
            let sid = routingTable.routeSessionId(forRaw: rawSid, isLocal: isLocal)
            guard session(sid) == nil || isLocalSession(sid) == isLocal else { return }
            flushDeltas()
            let hadMessageLocally = messages[sid]?.contains(where: { $0.id == p.messageId }) ?? false
            mutateMessage(sessionId: sid, messageId: p.messageId) { m in
                m.status = p.status ?? "completed"
                if let attachments = p.attachments, !attachments.isEmpty {
                    m.attachments = attachments
                }
                if let usage = p.usage { m.usage = usage }
            }
            if let s = p.session { upsertSession(s, isLocal: isLocal) }
            setRunning(sid, false)
            if activeSessionId == sid { Haptics.success() }

            if let list = messages[sid], let sess = session(sid) {
                if hadMessageLocally {
                    // Persist once directly from the finalized in-memory state instead of double-fetching & double-writing.
                    let scope: RelayNodeScope = isLocal ? .local : .primary
                    let sk = cacheServerKey(forScope: scope)
                    var rawSess = sess
                    rawSess.id = rawSessionId(for: sid)
                    let snapshot = CachedAgentSession(
                        session: rawSess,
                        messages: list,
                        updatedAt: Date().timeIntervalSince1970 * 1000
                    )
                    trackTask {
                        await RelayDiskCache.shared.saveAgentSession(snapshot, scope: scope, serverKey: sk)
                    }
                } else {
                    // Only reload from network when the client missed the streaming placeholder (e.g. mid-turn reconnect).
                    trackTask { await self.reloadMessages(sid) }
                }
            }
            if !isLocal && quotas != nil {
                trackTask { await self.loadQuotas(refresh: true) }
            }
            if !isTavernGenerating && !sessions.contains(where: \.isRunning) {
                endBackgroundTaskIfNeeded()
            }

        case .turnError(let rawSid, let p):
            let sid = routingTable.routeSessionId(forRaw: rawSid, isLocal: isLocal)
            guard session(sid) == nil || isLocalSession(sid) == isLocal else { return }
            flushDeltas()
            mutateMessage(sessionId: sid, messageId: p.messageId) { m in
                m.status = "error"
                if let err = p.error, !err.isEmpty, !m.content.contains(err) {
                    m.content += m.content.isEmpty ? "请求出错: \(err)" : "\n\n> 请求出错: \(err)"
                }
            }
            if let s = p.session { upsertSession(s, isLocal: isLocal) }
            setRunning(sid, false)
            if activeSessionId == sid { Haptics.error() }
            if let err = p.error?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty {
                let title = session(sid)?.title ?? "会话"
                showBanner("Agent 出错：\(err)", isError: true, sessionId: sid)
                NotificationManager.shared.notifyError(
                    title: "Agent · \(title) 出错",
                    body: err,
                    identifier: "agent-err-\(p.messageId)",
                    sessionId: sid
                )
            }
            if messages[sid] != nil {
                trackTask { await self.reloadMessages(sid) }
            }
            if !isTavernGenerating && !sessions.contains(where: \.isRunning) {
                endBackgroundTaskIfNeeded()
            }

        // MARK: Primary-only global events (double-guarded against `isLocal`)

        case .swarmCreated(let sw):
            guard !isLocal else { return }
            withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                upsertSwarm(sw)
            }

        case .swarmUpdated(let sw):
            guard !isLocal else { return }
            upsertSwarm(sw)

        case .swarmDeleted(let target):
            guard !isLocal else { return }
            removeSwarmLocally(target)

        case .swarmBoardPost(let p):
            guard !isLocal else { return }
            if let sw = p.swarm { upsertSwarm(sw) }
            if let msg = p.message {
                let targetId = p.swarmId ?? msg.swarmId
                if !targetId.isEmpty {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.86)) {
                        insertBoardMessage(msg, swarmId: targetId)
                    }
                    if let sw = p.swarm ?? swarm(id: targetId), let list = swarmBoardMessages[targetId] {
                        let sk = primaryServerKey
                        let snapshot = CachedSwarmDetail(
                            swarm: sw,
                            messages: list,
                            updatedAt: Date().timeIntervalSince1970 * 1000
                        )
                        trackTask { await RelayDiskCache.shared.saveSwarmDetail(snapshot, serverKey: sk) }
                    }
                }
            }

        case .tavernStatus(let st):
            guard !isLocal else { return }
            syncTavernStatus(st, notifyErrors: true)

        case .tavernStreamDelta(let p):
            guard !isLocal, let cid = p.characterId ?? activeTavernCharacterId else { return }
            tavernGenerationErrors.removeValue(forKey: cid)
            tavernGeneratingCharIds.insert(cid)
            streamBuffer.enqueueTavern(
                StreamDeltaBuffer.TavernDelta(
                    characterId: cid,
                    chatFile: p.chatFile,
                    mesId: p.mesId,
                    text: p.text,
                    reasoning: p.reasoning
                )
            )

        case .tavernMessageFinalized(let p, let rawJSON):
            guard !isLocal else { return }
            let stillGenerating = p.isGenerating ?? false
            guard let cid = p.characterId ?? p.message.flatMap({ _ in activeTavernCharacterId }) else { return }
            streamBuffer.dropTavern(characterId: cid)
            if stillGenerating {
                tavernGeneratingCharIds.insert(cid)
            } else {
                tavernGeneratingCharIds.remove(cid)
            }
            if !stillGenerating && p.message?.isUser != true {
                tavernGenerationErrors.removeValue(forKey: cid)
                if tavernStatus?.lastGenerationError?.characterId == cid {
                    tavernStatus?.lastGenerationError = nil
                }
                tavernStatus?.generationErrorsByCharacter?.removeValue(forKey: String(cid))
            }
            if var state = tavernStates[cid] {
                // Guard against late finalized events from a previously active chat file overwriting a newly opened chat.
                let incomingNorm = RelayDiskCache.normalizeChatFile(p.chatFile)
                let currentNorm = RelayDiskCache.normalizeChatFile(state.chatFile)
                let chatFileMatches = incomingNorm.isEmpty || currentNorm.isEmpty || incomingNorm == currentNorm
                guard chatFileMatches else {
                    if !isTavernGenerating && !sessions.contains(where: \.isRunning) {
                        endBackgroundTaskIfNeeded()
                    }
                    return
                }

                state.status.isGenerating = stillGenerating || !tavernGeneratingCharIds.isEmpty
                if let msg = p.message {
                    if !msg.isUser {
                        state.status.lastGenerationError = nil
                    }
                    if let idx = state.messages.lastIndex(where: { $0.mesId == msg.mesId }) {
                        state.messages[idx] = msg
                    } else {
                        state.messages.append(msg)
                        state.messages.sort { $0.mesId < $1.mesId }
                    }
                }
                if let vars = p.variables {
                    state.variables = vars
                }
                applyTavernState(
                    state,
                    expectedCharacterId: cid,
                    rawVariablesJSON: rawJSON ?? (p.variables != nil ? state.variablesJSON : tavernVariablesJSON(for: cid))
                )
                if activeTavernCharacterId == cid && !stillGenerating && p.message?.isUser != true {
                    Haptics.success()
                }
            }
            if !isTavernGenerating && !sessions.contains(where: \.isRunning) {
                endBackgroundTaskIfNeeded()
            }

        case .tavernError(let p):
            guard !isLocal, !p.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let err = p.toGenerationError()
            if let cid = err.characterId ?? activeTavernCharacterId {
                streamBuffer.dropTavern(characterId: cid)
                tavernGeneratingCharIds.remove(cid)
                tavernGenerationErrors[cid] = err
                tavernStatus?.lastGenerationError = err
                if var state = tavernStates[cid] {
                    state.status.lastGenerationError = err
                    for idx in state.messages.indices where state.messages[idx].isStreaming {
                        state.messages[idx].isStreaming = false
                    }
                    tavernStates[cid] = state
                }
            }
            notifyTavernGenerationError(err)
            if !isTavernGenerating && !sessions.contains(where: \.isRunning) {
                endBackgroundTaskIfNeeded()
            }

        case .tavernChatUpdated(let st, let rawJSON):
            guard !isLocal, let cid = st.character?.id else { return }
            streamBuffer.dropTavern(characterId: cid)
            let existing = existingConversationForMerge(characterId: cid, chatFile: st.chatFile)
            let merged = mergeTavernState(incoming: st, existing: existing, isReset: false)
            applyTavernState(merged, expectedCharacterId: cid, rawVariablesJSON: rawJSON, persist: true)

        case .tgStatus(let st):
            guard !isLocal else { return }
            tgStore?.applyLiveStatus(st)

        case .tgNewMessage(let msg):
            guard !isLocal else { return }
            tgStore?.upsertIncomingMessage(msg)

        case .tgEditMessage(let msg):
            guard !isLocal else { return }
            tgStore?.replaceMessageInPlace(msg)

        case .tgDeleteMessages(let chatId, let messageIds):
            guard !isLocal else { return }
            tgStore?.removeMessagesLocally(chatId: chatId, messageIds: messageIds)
        }
    }

    // MARK: - Stream flush callbacks

    func flushDeltas() {
        streamBuffer.flushAgentNow()
    }

    func applyFlushedAgentDeltas(_ batch: [String: StreamDeltaBuffer.AgentDelta]) {
        guard !batch.isEmpty else { return }
        var touchedSessions = Set<String>()
        for (messageId, delta) in batch {
            guard messages[delta.sessionId] != nil else { continue }
            if let idx = messages[delta.sessionId]?.lastIndex(where: { $0.id == messageId }) {
                messages[delta.sessionId]?[idx].content += delta.text
                messages[delta.sessionId]?[idx].thinking += delta.thought
            } else {
                messages[delta.sessionId]?.append(Message(
                    id: messageId,
                    sessionId: delta.sessionId,
                    role: .assistant,
                    content: delta.text,
                    thinking: delta.thought,
                    status: "streaming"
                ))
            }
            touchedSessions.insert(delta.sessionId)
        }
        for sid in touchedSessions { setRunning(sid, true) }
    }

    func applyFlushedTavernDeltas(_ batch: [Int: StreamDeltaBuffer.TavernDelta]) {
        for (cid, delta) in batch {
            guard var state = tavernStates[cid] else { continue }
            let incomingNorm = RelayDiskCache.normalizeChatFile(delta.chatFile)
            let currentNorm = RelayDiskCache.normalizeChatFile(state.chatFile)
            if !incomingNorm.isEmpty && !currentNorm.isEmpty && incomingNorm != currentNorm {
                continue
            }
            if let idx = state.messages.lastIndex(where: { $0.mesId == delta.mesId }) {
                let existing = state.messages[idx]
                // Never overwrite a finalized rendered message when a stale identical delta arrives.
                if !existing.blocks.isEmpty && delta.text == existing.rawText {
                    continue
                }
                state.status.isGenerating = true
                state.messages[idx].rawText = delta.text
                if !delta.reasoning.isEmpty {
                    state.messages[idx].reasoning = delta.reasoning
                }
                state.messages[idx].isStreaming = true
            } else {
                state.status.isGenerating = true
                let placeholder = TavernMessage(
                    mesId: delta.mesId,
                    name: state.character?.name ?? tavernCharacter(id: cid)?.name ?? "角色",
                    avatarUrl: state.character?.avatarUrl ?? tavernCharacter(id: cid)?.avatarUrl,
                    isUser: false,
                    isSystem: false,
                    sendDate: "",
                    rawText: delta.text,
                    reasoning: delta.reasoning,
                    swipeId: 0,
                    swipeCount: 1,
                    blocks: [],
                    renderedHash: "stream-\(delta.mesId)",
                    isStreaming: true
                )
                state.messages.append(placeholder)
                state.messages.sort { $0.mesId < $1.mesId }
            }
            tavernStates[cid] = state
        }
    }

    private func ensureAssistantPlaceholder(sessionId: String, messageId: String) {
        guard var list = messages[sessionId], !list.contains(where: { $0.id == messageId }) else { return }
        list.append(Message(id: messageId, sessionId: sessionId, role: .assistant, content: "", status: "streaming"))
        messages[sessionId] = list
    }
}
