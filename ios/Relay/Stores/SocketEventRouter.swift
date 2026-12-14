import Foundation

/// Typed, Sendable WebSocket event decoded off `@MainActor`.
enum RelaySocketEvent: Sendable {
    case pong
    case sessionCreated(SessionSummary)
    case sessionUpdated(SessionSummary)
    case configUpdated(SessionSummary)
    case sessionDeleted(String)
    case commandsUpdated(sessionId: String, commands: [SlashCommand])
    case usageUpdated(sessionId: String, contextUsed: Int, contextSize: Int)
    case turnStarted(sessionId: String, payload: WSTurnStartedPayload)
    case textDelta(sessionId: String, payload: WSDeltaPayload)
    case thoughtDelta(sessionId: String, payload: WSDeltaPayload)
    case toolActivity(sessionId: String, payload: WSToolActivityPayload)
    case messageAttachments(sessionId: String, payload: WSMessageAttachmentsPayload)
    case turnCompleted(sessionId: String, payload: WSTurnCompletedPayload)
    case turnError(sessionId: String, payload: WSTurnErrorPayload)

    // Primary-server-only global domain events (strictly blocked when `isLocal == true`).
    case swarmCreated(SwarmSummary)
    case swarmUpdated(SwarmSummary)
    case swarmDeleted(String)
    case swarmBoardPost(WSSwarmBoardPostPayload)
    case tavernStatus(TavernStatus)
    case tavernStreamDelta(WSTavernStreamDeltaPayload)
    case tavernMessageFinalized(WSTavernMessageFinalizedPayload, rawVariablesJSON: String?)
    case tavernError(WSTavernErrorPayload)
    case tavernChatUpdated(TavernChatState, rawVariablesJSON: String?)
    case tgStatus(TgStatus)
    case tgNewMessage(TgMessageSummary)
    case tgEditMessage(TgMessageSummary)
    case tgDeleteMessages(chatId: Int?, messageIds: [Int])

    case ignored
}

/// Stateless off-main-thread WebSocket frame decoder with strict node-scope boundary enforcement.
enum SocketEventRouter: Sendable {
    private static func decodePayload<P: Decodable & Sendable>(_ type: P.Type, from data: Data) -> P? {
        (try? JSONDecoder().decode(WSPayload<P>.self, from: data))?.payload
    }

    /// Extracts raw `payload.variables` or `payload.state.variables` JSON string for lossless WebView injection.
    private static func extractRawVariablesJSON(from data: Data, nestedInState: Bool) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["payload"] as? [String: Any] else {
            return nil
        }
        let container: [String: Any]? = nestedInState ? (payload["state"] as? [String: Any]) : payload
        guard let vars = container?["variables"],
              JSONSerialization.isValidJSONObject(vars),
              let encoded = try? JSONSerialization.data(withJSONObject: vars, options: [.sortedKeys]),
              let str = String(data: encoded, encoding: .utf8) else {
            return nil
        }
        return str
    }

    /// Decodes a raw WebSocket frame off the main thread.
    /// Security boundary: when `isLocal == true`, primary-only events (`swarm_*`, `tavern_*`, `tg_*`)
    /// are strictly dropped and returned as `.ignored`.
    nonisolated static func decode(_ data: Data, isLocal: Bool) -> RelaySocketEvent {
        guard let header = try? JSONDecoder().decode(WSHeader.self, from: data) else {
            return .ignored
        }
        let sid = header.sessionId ?? ""

        switch header.type {
        case "pong":
            return .pong

        case "session_created":
            guard let s = decodePayload(WSSessionPayload.self, from: data)?.session else { return .ignored }
            return .sessionCreated(s)

        case "session_updated":
            guard let s = decodePayload(WSSessionPayload.self, from: data)?.session else { return .ignored }
            return .sessionUpdated(s)

        case "config_updated":
            guard let s = decodePayload(WSSessionPayload.self, from: data)?.session else { return .ignored }
            return .configUpdated(s)

        case "session_deleted":
            let target = decodePayload(WSDeletedPayload.self, from: data)?.sessionId ?? sid
            guard !target.isEmpty else { return .ignored }
            return .sessionDeleted(target)

        case "commands_updated":
            guard let commands = decodePayload(WSCommandsPayload.self, from: data)?.commands else { return .ignored }
            return .commandsUpdated(sessionId: sid, commands: commands)

        case "usage_updated":
            guard let usage = decodePayload(WSUsagePayload.self, from: data) else { return .ignored }
            return .usageUpdated(sessionId: sid, contextUsed: usage.contextUsed, contextSize: usage.contextSize)

        case "turn_started":
            guard let p = decodePayload(WSTurnStartedPayload.self, from: data) else { return .ignored }
            return .turnStarted(sessionId: sid, payload: p)

        case "text_delta":
            guard let p = decodePayload(WSDeltaPayload.self, from: data) else { return .ignored }
            return .textDelta(sessionId: sid, payload: p)

        case "thought_delta":
            guard let p = decodePayload(WSDeltaPayload.self, from: data) else { return .ignored }
            return .thoughtDelta(sessionId: sid, payload: p)

        case "tool_activity":
            guard let p = decodePayload(WSToolActivityPayload.self, from: data) else { return .ignored }
            return .toolActivity(sessionId: sid, payload: p)

        case "message_attachments":
            guard let p = decodePayload(WSMessageAttachmentsPayload.self, from: data) else { return .ignored }
            return .messageAttachments(sessionId: sid, payload: p)

        case "turn_completed":
            guard let p = decodePayload(WSTurnCompletedPayload.self, from: data) else { return .ignored }
            return .turnCompleted(sessionId: sid, payload: p)

        case "turn_error":
            guard let p = decodePayload(WSTurnErrorPayload.self, from: data) else { return .ignored }
            return .turnError(sessionId: sid, payload: p)

        // MARK: Primary-server-only events (blocked for LAN PC nodes)

        case "swarm_created":
            guard !isLocal, let sw = decodePayload(WSSwarmPayload.self, from: data)?.swarm else { return .ignored }
            return .swarmCreated(sw)

        case "swarm_updated":
            guard !isLocal, let sw = decodePayload(WSSwarmPayload.self, from: data)?.swarm else { return .ignored }
            return .swarmUpdated(sw)

        case "swarm_deleted":
            guard !isLocal, let target = decodePayload(WSSwarmDeletedPayload.self, from: data)?.swarmId else { return .ignored }
            return .swarmDeleted(target)

        case "swarm_board_post":
            guard !isLocal, let p = decodePayload(WSSwarmBoardPostPayload.self, from: data) else { return .ignored }
            return .swarmBoardPost(p)

        case "tavern_status":
            guard !isLocal, let st = decodePayload(WSTavernStatusPayload.self, from: data)?.status else { return .ignored }
            return .tavernStatus(st)

        case "tavern_stream_delta":
            guard !isLocal, let p = decodePayload(WSTavernStreamDeltaPayload.self, from: data) else { return .ignored }
            return .tavernStreamDelta(p)

        case "tavern_message_finalized":
            guard !isLocal, let p = decodePayload(WSTavernMessageFinalizedPayload.self, from: data) else { return .ignored }
            let rawJSON = extractRawVariablesJSON(from: data, nestedInState: false)
            return .tavernMessageFinalized(p, rawVariablesJSON: rawJSON)

        case "tavern_error":
            guard !isLocal, let p = decodePayload(WSTavernErrorPayload.self, from: data) else { return .ignored }
            return .tavernError(p)

        case "tavern_chat_updated":
            guard !isLocal, let st = decodePayload(WSTavernChatUpdatedPayload.self, from: data)?.state else { return .ignored }
            let rawJSON = extractRawVariablesJSON(from: data, nestedInState: true)
            return .tavernChatUpdated(st, rawVariablesJSON: rawJSON)

        case "tg_status":
            guard !isLocal, let st = decodePayload(WSTgStatusPayload.self, from: data)?.status else { return .ignored }
            return .tgStatus(st)

        case "tg_new_message":
            guard !isLocal, let p = decodePayload(WSTgMessagePayload.self, from: data) else { return .ignored }
            return .tgNewMessage(p.message)

        case "tg_edit_message":
            guard !isLocal, let p = decodePayload(WSTgMessagePayload.self, from: data) else { return .ignored }
            return .tgEditMessage(p.message)

        case "tg_delete_messages":
            guard !isLocal, let p = decodePayload(WSTgDeletePayload.self, from: data) else { return .ignored }
            return .tgDeleteMessages(chatId: p.chatId, messageIds: p.messageIds)

        default:
            return .ignored
        }
    }
}
