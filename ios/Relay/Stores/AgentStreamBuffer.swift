import Foundation

/// Batches high-frequency streaming deltas on a 40ms cadence:
/// - Agent (`text_delta`/`thought_delta`): coalesced every 40ms.
/// - Tavern (`tavern_stream_delta`): leading-edge immediate apply + 40ms trailing throttle per character
///   so first-token latency stays 0ms while high-frequency chunks never thrash `@Observable` state.
@MainActor
final class StreamDeltaBuffer {
    struct AgentDelta: Sendable {
        var sessionId: String
        var text: String = ""
        var thought: String = ""
    }

    struct TavernDelta: Sendable {
        var characterId: Int
        var chatFile: String?
        var mesId: Int
        var text: String
        var reasoning: String
    }

    private let throttleInterval: Duration = .milliseconds(40)

    private var pendingAgent: [String: AgentDelta] = [:]
    private var agentFlushTask: Task<Void, Never>?

    private var pendingTavern: [Int: TavernDelta] = [:]
    private var lastTavernApplyByChar: [Int: ContinuousClock.Instant] = [:]
    private var tavernFlushTask: Task<Void, Never>?

    var onFlushAgent: (([String: AgentDelta]) -> Void)?
    var onFlushTavern: (([Int: TavernDelta]) -> Void)?

    func enqueueAgent(sessionId: String, messageId: String, text: String, thought: String) {
        var entry = pendingAgent[messageId] ?? AgentDelta(sessionId: sessionId)
        entry.text += text
        entry.thought += thought
        pendingAgent[messageId] = entry

        guard agentFlushTask == nil else { return }
        let interval = throttleInterval
        agentFlushTask = Task { [weak self] in
            try? await Task.sleep(for: interval)
            guard let self, !Task.isCancelled else { return }
            self.flushAgentNow()
        }
    }

    func flushAgentNow() {
        agentFlushTask?.cancel()
        agentFlushTask = nil
        guard !pendingAgent.isEmpty else { return }
        let batch = pendingAgent
        pendingAgent.removeAll(keepingCapacity: true)
        onFlushAgent?(batch)
    }

    func enqueueTavern(_ delta: TavernDelta) {
        let now = ContinuousClock.Instant.now
        let canApplyImmediately: Bool
        if let last = lastTavernApplyByChar[delta.characterId] {
            canApplyImmediately = last.duration(to: now) >= throttleInterval && pendingTavern[delta.characterId] == nil
        } else {
            canApplyImmediately = true
        }

        if canApplyImmediately {
            lastTavernApplyByChar[delta.characterId] = now
            onFlushTavern?([delta.characterId: delta])
            return
        }

        if let existing = pendingTavern[delta.characterId], existing.mesId == delta.mesId {
            var merged = delta
            if merged.reasoning.isEmpty && !existing.reasoning.isEmpty {
                merged.reasoning = existing.reasoning
            }
            pendingTavern[delta.characterId] = merged
        } else {
            pendingTavern[delta.characterId] = delta
        }

        guard tavernFlushTask == nil else { return }
        let interval = throttleInterval
        tavernFlushTask = Task { [weak self] in
            try? await Task.sleep(for: interval)
            guard let self, !Task.isCancelled else { return }
            self.flushTavernNow()
        }
    }

    func flushTavernNow() {
        tavernFlushTask?.cancel()
        tavernFlushTask = nil
        guard !pendingTavern.isEmpty else { return }
        let batch = pendingTavern
        pendingTavern.removeAll(keepingCapacity: true)
        let now = ContinuousClock.Instant.now
        for cid in batch.keys {
            lastTavernApplyByChar[cid] = now
        }
        onFlushTavern?(batch)
    }

    func dropTavern(characterId: Int) {
        pendingTavern.removeValue(forKey: characterId)
        lastTavernApplyByChar.removeValue(forKey: characterId)
    }

    func cancelAll() {
        agentFlushTask?.cancel()
        agentFlushTask = nil
        pendingAgent.removeAll()
        tavernFlushTask?.cancel()
        tavernFlushTask = nil
        pendingTavern.removeAll()
        lastTavernApplyByChar.removeAll()
    }
}
