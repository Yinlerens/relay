import XCTest
@testable import Relay

final class TavernStateMergerTests: XCTestCase {
    private func makeState(
        charId: Int = 1,
        chatFile: String = "Story - 1.jsonl",
        messages: [TavernMessage],
        unchanged: [Int]? = nil,
        total: Int? = nil,
        hasMore: Bool? = nil
    ) -> TavernChatState {
        TavernChatState(
            status: TavernStatus(enabled: true, ready: true, currentCharacterId: charId, currentChatFile: chatFile),
            character: TavernCharacter(id: charId, name: "Seraphina", chat: chatFile),
            chatFile: chatFile,
            userName: "You",
            messages: messages,
            totalMessageCount: total,
            hasMore: hasMore,
            unchangedMesIds: unchanged
        )
    }

    func testPreservesOlderHistoryAndUnchangedMessagesDuringIncrementalUpdate() {
        let old0 = TavernMessage(mesId: 0, name: "Seraphina", rawText: "0楼开场", renderedHash: "h0")
        let old1 = TavernMessage(mesId: 1, name: "You", isUser: true, rawText: "1楼", renderedHash: "h1")
        let old2 = TavernMessage(
            mesId: 2,
            name: "Seraphina",
            rawText: "2楼完整卡片",
            blocks: [TavernRenderBlock(id: "b2", kind: "markdown", markdown: "2楼完整卡片")],
            renderedHash: "h2"
        )
        let cached = CachedTavernConversation(
            characterId: 1,
            chatFile: "Story - 1.jsonl",
            character: TavernCharacter(id: 1, name: "Seraphina", chat: "Story - 1.jsonl"),
            userName: "You",
            messages: [old0, old1, old2],
            variablesJSON: "{}",
            totalMessageCount: 3,
            hasMore: false,
            updatedAt: 1000
        )

        let new3 = TavernMessage(mesId: 3, name: "You", isUser: true, rawText: "3楼新消息", renderedHash: "h3")
        let new4 = TavernMessage(mesId: 4, name: "Seraphina", rawText: "4楼新回复", renderedHash: "h4")
        let incoming = makeState(
            chatFile: "Story - 1",
            messages: [new3, new4],
            unchanged: [1, 2],
            total: 5,
            hasMore: true
        )

        let merged = TavernStateMerger.merge(incoming: incoming, existing: cached, isReset: false)
        XCTAssertNil(merged.unchangedMesIds)
        XCTAssertEqual(merged.messages.map(\.mesId), [0, 1, 2, 3, 4])
        XCTAssertEqual(merged.messages[2].blocks.count, 1)
        XCTAssertEqual(merged.hasMore, false)
    }

    func testDropsTrimmedTrailingMessagesAndRespectsReset() {
        let old0 = TavernMessage(mesId: 0, name: "Seraphina", rawText: "0楼")
        let old1 = TavernMessage(mesId: 1, name: "You", isUser: true, rawText: "被删楼层")
        let cached = CachedTavernConversation(
            characterId: 1,
            chatFile: "Story - 1.jsonl",
            character: TavernCharacter(id: 1, name: "Seraphina"),
            userName: "You",
            messages: [old0, old1],
            variablesJSON: "{}",
            totalMessageCount: 2,
            hasMore: false,
            updatedAt: 1000
        )

        let fresh0 = TavernMessage(mesId: 0, name: "Seraphina", rawText: "0楼")
        let incomingTrimmed = makeState(messages: [fresh0], total: 1, hasMore: false)
        let mergedTrimmed = TavernStateMerger.merge(incoming: incomingTrimmed, existing: cached, isReset: false)
        XCTAssertEqual(mergedTrimmed.messages.map(\.mesId), [0])

        let resetIncoming = makeState(messages: [TavernMessage(mesId: 5, name: "Seraphina", rawText: "窗口")], hasMore: true)
        let mergedReset = TavernStateMerger.merge(incoming: resetIncoming, existing: cached, isReset: true)
        XCTAssertEqual(mergedReset.messages.map(\.mesId), [5])
        XCTAssertEqual(mergedReset.hasMore, true)
    }

    func testTavernStatusEffectiveGeneratingCharacterIdsAndLegacyFallback() throws {
        let multiJSON = """
        {
          "enabled": true,
          "ready": true,
          "needsLogin": false,
          "publicUrl": "https://st.example.com",
          "currentCharacterId": 1,
          "isGenerating": true,
          "generatingCharacterIds": [0, 2]
        }
        """
        let multiStatus = try JSONDecoder().decode(TavernStatus.self, from: Data(multiJSON.utf8))
        XCTAssertEqual(multiStatus.effectiveGeneratingCharacterIds, Set([0, 2]))

        let legacyStatus = TavernStatus(
            enabled: true,
            ready: true,
            currentCharacterId: 3,
            isGenerating: true,
            generatingCharacterIds: []
        )
        XCTAssertEqual(legacyStatus.effectiveGeneratingCharacterIds, Set([3]))
    }

    @MainActor
    func testAppStoreIsolatesConcurrentCharacterStatesAcrossSocketAndMismatchedSelects() {
        let store = AppStore()
        store.resetTavernState()

        let state0 = makeState(
            charId: 0,
            chatFile: "Alice - 1.jsonl",
            messages: [
                TavernMessage(mesId: 0, name: "Alice", rawText: "Hello from Alice", renderedHash: "a0")
            ]
        )
        let state1 = TavernChatState(
            status: TavernStatus(enabled: true, ready: true, currentCharacterId: 1, currentChatFile: "Bob - 1.jsonl"),
            character: TavernCharacter(id: 1, name: "Bob", chat: "Bob - 1.jsonl"),
            chatFile: "Bob - 1.jsonl",
            userName: "You",
            messages: [
                TavernMessage(mesId: 0, name: "Bob", rawText: "Keep Bob message intact", renderedHash: "b0"),
                TavernMessage(mesId: 1, name: "You", isUser: true, rawText: "Hi Bob", renderedHash: "b1"),
            ]
        )

        store.applyTavernState(state0, expectedCharacterId: 0, persist: false)
        store.applyTavernState(state1, expectedCharacterId: 1, persist: false)
        store.activeTavernCharacterId = 1

        // 1. Mismatched select/response for character 0 must NEVER overwrite character 1
        store.applyTavernState(state0, expectedCharacterId: 1, persist: false)
        XCTAssertEqual(store.tavernState(for: 1)?.character?.id, 1)
        XCTAssertEqual(store.tavernState(for: 1)?.messages.map(\.rawText), ["Keep Bob message intact", "Hi Bob"])

        // 2. Streaming delta for character 0 updates only character 0 while leaving character 1 idle & intact
        let deltaJSON = """
        {"type":"tavern_stream_delta","payload":{"characterId":0,"chatFile":"Alice - 1.jsonl","mesId":1,"text":"Alice streaming..."}}
        """
        store.handleSocketData(Data(deltaJSON.utf8))
        XCTAssertTrue(store.isTavernGenerating(characterId: 0))
        XCTAssertFalse(store.isTavernGenerating(characterId: 1))
        XCTAssertEqual(store.tavernState(for: 0)?.messages.last?.rawText, "Alice streaming...")
        XCTAssertEqual(store.tavernState(for: 1)?.messages.count, 2)

        // 3. chat_updated & message_finalized for character 0 never clear character 1
        let finalizedJSON = """
        {"type":"tavern_message_finalized","payload":{"characterId":0,"chatFile":"Alice - 1.jsonl","isGenerating":false,"message":{"mesId":1,"name":"Alice","isUser":false,"isSystem":false,"sendDate":"now","rawText":"Alice finished","reasoning":"","swipeId":0,"swipeCount":1,"blocks":[{"id":"b","kind":"markdown","markdown":"Alice finished"}],"renderedHash":"a1","isStreaming":false}}}
        """
        store.handleSocketData(Data(finalizedJSON.utf8))
        XCTAssertFalse(store.isTavernGenerating(characterId: 0))
        XCTAssertEqual(store.tavernState(for: 0)?.messages.last?.rawText, "Alice finished")
        XCTAssertEqual(store.tavernState(for: 1)?.messages.map(\.rawText), ["Keep Bob message intact", "Hi Bob"])

        // 4. Error on character 0 stays scoped to character 0
        let errJSON = """
        {"type":"tavern_error","payload":{"id":"err-0","characterId":0,"characterName":"Alice","kind":"rate_limit","message":"429 rate limited"}}
        """
        store.handleSocketData(Data(errJSON.utf8))
        XCTAssertEqual(store.tavernGenerationError(for: 0)?.message, "429 rate limited")
        XCTAssertNil(store.tavernGenerationError(for: 1))
        XCTAssertEqual(store.tavernState(for: 1)?.messages.count, 2)
    }

    func testRelayFormatHandlesWindowsAndPosixPaths() {
        XCTAssertEqual(RelayFormat.lastPathComponent("C:\\Users\\dev\\Desktop"), "Desktop")
        XCTAssertEqual(RelayFormat.lastPathComponent("/home/ubuntu/relay"), "relay")
        XCTAssertEqual(RelayFormat.shortPath("C:\\Users\\dev\\Desktop\\project"), "…\\Desktop\\project")
        XCTAssertEqual(RelayFormat.shortPath("/home/ubuntu/work/relay"), "…/work/relay")
    }

    @MainActor
    func testAppStoreMergesAndRoutesPrimaryAndLocalSessionsWithoutCrossOverwrite() {
        let store = AppStore()
        store.primaryAgents = [AgentInfo(id: "agy", name: "Antigravity")]
        store.localAgents = [AgentInfo(id: "local-pc", name: "Local Agent", accent: "amber")]

        let primarySess = SessionSummary(
            id: "p-1",
            agentId: "agy",
            title: "Cloud Task",
            cwd: "/home/ubuntu",
            updatedAt: 100
        )
        let localSess = SessionSummary(
            id: "l-1",
            agentId: "local-pc",
            title: "PC Local Task",
            cwd: "C:\\Users\\dev\\Desktop",
            updatedAt: 200
        )
        store.upsertSession(primarySess, isLocal: false)
        store.upsertSession(localSess, isLocal: true)

        XCTAssertEqual(store.agents.map(\.id), ["agy", "local::local-pc"])
        XCTAssertEqual(store.sessions.map(\.id), ["local::l-1", "p-1"])
        XCTAssertTrue(store.isLocalAgent("local::local-pc"))
        XCTAssertFalse(store.isLocalAgent("agy"))
        XCTAssertTrue(store.isLocalSession("local::l-1"))
        XCTAssertFalse(store.isLocalSession("p-1"))

        store.messages["local::l-1"] = [
            Message(id: "lm-1", sessionId: "local::l-1", role: .user, content: "keep local history")
        ]
        store.messages["p-1"] = [
            Message(id: "pm-1", sessionId: "p-1", role: .user, content: "primary history")
        ]

        // Local WebSocket session_created routes to localSessions cleanly with fixed `local::` prefix
        let wsCreated = """
        {"type":"session_created","sessionId":"l-2","payload":{"session":{"id":"l-2","agentId":"local-pc","title":"New PC Chat","cwd":"C:\\\\Users\\\\dev\\\\Desktop","updatedAt":300}}}
        """
        store.handleSocketData(Data(wsCreated.utf8), isLocal: true)
        XCTAssertTrue(store.isLocalSession("local::l-2"))
        XCTAssertEqual(store.sessions.first?.id, "local::l-2")
        XCTAssertNotNil(store.messages["local::l-2"])

        // Disconnecting primary preserves local sessions and local messages while clearing primary state
        store.signOut()
        XCTAssertTrue(store.isLocalSession("local::l-1"))
        XCTAssertEqual(store.messages["local::l-1"]?.first?.content, "keep local history")
        XCTAssertNil(store.messages["p-1"])
    }

    @MainActor
    func testTavernFinalizedIgnoresStaleChatFileAndMultiCharErrorsDoNotLoopNotify() {
        let store = AppStore()
        store.resetTavernState()

        let current = makeState(
            charId: 5,
            chatFile: "ChapterTwo.jsonl",
            messages: [TavernMessage(mesId: 0, name: "Seraphina", rawText: "第二章开场", renderedHash: "c2")]
        )
        store.applyTavernState(current, expectedCharacterId: 5, persist: false)

        // Late finalized event belonging to ChapterOne must NOT overwrite ChapterTwo
        let staleFinalized = """
        {"type":"tavern_message_finalized","payload":{"characterId":5,"chatFile":"ChapterOne.jsonl","isGenerating":false,"message":{"mesId":0,"name":"Seraphina","rawText":"第一章旧终态","renderedHash":"c1","isStreaming":false}}}
        """
        store.handleSocketData(Data(staleFinalized.utf8), isLocal: false)
        XCTAssertEqual(store.tavernState(for: 5)?.messages.first?.rawText, "第二章开场")

        // Multiple characters failing simultaneously should record each error ID once without repeating
        let errA = TavernGenerationError(id: "err-a", characterId: 1, characterName: "Alice", kind: "rate_limit", message: "429 A")
        let errB = TavernGenerationError(id: "err-b", characterId: 2, characterName: "Bob", kind: "server", message: "500 B")
        let status = TavernStatus(
            enabled: true,
            ready: true,
            generationErrorsByCharacter: ["1": errA, "2": errB]
        )
        store.syncTavernStatus(status, notifyErrors: true)
        XCTAssertTrue(store.notifiedTavernErrorIds.contains("err-a"))
        XCTAssertTrue(store.notifiedTavernErrorIds.contains("err-b"))
        let countAfterFirst = store.notifiedTavernErrorIds.count

        // Re-receiving the same multi-character error status must not duplicate entries or re-trigger
        store.syncTavernStatus(status, notifyErrors: true)
        XCTAssertEqual(store.notifiedTavernErrorIds.count, countAfterFirst)
    }

    func testTavernEngineDisplayStateDistinguishesStartingFromStartupError() {
        XCTAssertEqual(
            TavernEngineDisplayState.classify(TavernStatus(enabled: false, ready: false)),
            .disabled
        )
        XCTAssertEqual(
            TavernEngineDisplayState.classify(
                TavernStatus(enabled: true, ready: false, needsLogin: true, lastError: "密码错误")
            ),
            .needsLogin
        )
        XCTAssertEqual(
            TavernEngineDisplayState.classify(TavernStatus(enabled: true, ready: true)),
            .ready
        )
        XCTAssertEqual(
            TavernEngineDisplayState.classify(TavernStatus(enabled: true, ready: false, lastError: nil)),
            .starting
        )
        XCTAssertEqual(
            TavernEngineDisplayState.classify(TavernStatus(enabled: true, ready: false, lastError: "   \n ")),
            .starting
        )
        XCTAssertEqual(
            TavernEngineDisplayState.classify(
                TavernStatus(enabled: true, ready: false, lastError: "  无头浏览器可执行文件缺失  ")
            ),
            .startupFailed("无头浏览器可执行文件缺失")
        )
    }
}
