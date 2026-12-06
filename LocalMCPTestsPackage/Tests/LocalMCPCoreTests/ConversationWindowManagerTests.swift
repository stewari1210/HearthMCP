import Testing
@testable import LocalMCPCore

@Suite("ConversationWindowManager")
struct ConversationWindowManagerTests {
    let manager = ConversationWindowManager()

    @Test("4,096-token window reserves at least 1,200 tokens and targets 45% of remaining budget")
    func budget4096() {
        let budget = manager.computeBudget(
            contextWindowTokens: 4096,
            systemPromptTokens: 200,
            toolSchemaTokens: 1200
        )
        #expect(budget.reservedHeadroomTokens == 1200) // max(1200, 1024)
        #expect(budget.availableHistoryTokens == 4096 - 200 - 1200 - 1200) // 1496
        #expect(budget.targetRebuiltHistoryTokens == Int(Double(1496) * 0.45)) // 673
        #expect(budget.proactiveRebuildThresholdTokens == 3072) // 75% of 4096
    }

    @Test("8,192-token window reserves 25% (2,048 tokens) headroom")
    func budget8192() {
        let budget = manager.computeBudget(
            contextWindowTokens: 8192,
            systemPromptTokens: 150,
            toolSchemaTokens: 1200
        )
        #expect(budget.reservedHeadroomTokens == 2048) // max(1200, 2048)
        #expect(budget.availableHistoryTokens == 8192 - 150 - 1200 - 2048) // 4794
        #expect(budget.targetRebuiltHistoryTokens == Int(Double(4794) * 0.45)) // 2157
        #expect(budget.proactiveRebuildThresholdTokens == 6144) // 75% of 8192
    }

    @Test("Oldest turns are dropped first while keeping newest contiguous suffix within 45% budget")
    func prunesOldestTurnsFirstFor4096And8192() {
        // Each turn is ~162 tokens: (300 + 300) / 4 + 12 = 162
        let turns = (1...12).map { idx in
            ConversationTurn(
                userText: "Turn \(idx) " + String(repeating: "u", count: 292),
                assistantText: "Answer \(idx) " + String(repeating: "a", count: 290)
            )
        }

        // 4,096 window -> target ~673 tokens -> fits 4 turns (4 * ~162 = ~648)
        let pruned4k = manager.pruneTurns(
            turns,
            contextWindowTokens: 4096,
            systemPromptTokens: 200,
            toolSchemaTokens: 1200
        )
        #expect(pruned4k.didTrim)
        #expect(pruned4k.keptTurns.count == 4)
        #expect(pruned4k.droppedTurnCount == 8)
        #expect(pruned4k.keptTurns.first?.userText.hasPrefix("Turn 9 ") == true)
        #expect(pruned4k.keptTurns.last?.userText.hasPrefix("Turn 12 ") == true)
        #expect(pruned4k.estimatedHistoryTokens <= pruned4k.budget.targetRebuiltHistoryTokens)

        // 8,192 window -> target ~2,157 tokens -> fits all 12 turns (12 * ~162 = ~1944)
        let pruned8k = manager.pruneTurns(
            turns,
            contextWindowTokens: 8192,
            systemPromptTokens: 150,
            toolSchemaTokens: 1200
        )
        #expect(!pruned8k.didTrim)
        #expect(pruned8k.keptTurns.count == 12)
        #expect(pruned8k.droppedTurnCount == 0)
    }

    @Test("Proactive rebuild triggers strictly above 75% of context window")
    func proactiveThreshold() {
        #expect(!manager.shouldProactivelyRebuild(projectedTokenCount: 6144, contextWindowTokens: 8192))
        #expect(manager.shouldProactivelyRebuild(projectedTokenCount: 6145, contextWindowTokens: 8192))
        #expect(!manager.shouldProactivelyRebuild(projectedTokenCount: 3072, contextWindowTokens: 4096))
        #expect(manager.shouldProactivelyRebuild(projectedTokenCount: 3073, contextWindowTokens: 4096))
    }

    @Test("Reactive retry keeps at most 1 recent turn or falls back to empty history if too large")
    func reactiveRetryPruning() {
        let smallTurns = [
            ConversationTurn(userText: "First", assistantText: "Reply 1"),
            ConversationTurn(userText: "Second", assistantText: "Reply 2"),
        ]
        let retrySmall = manager.pruneForReactiveRetry(
            smallTurns,
            contextWindowTokens: 4096,
            systemPromptTokens: 200,
            toolSchemaTokens: 1200
        )
        #expect(retrySmall.keptTurns == [smallTurns[1]])
        #expect(retrySmall.droppedTurnCount == 1)

        let hugeTurn = ConversationTurn(
            userText: String(repeating: "x", count: 4000),
            assistantText: String(repeating: "y", count: 4000)
        )
        let retryHuge = manager.pruneForReactiveRetry(
            [hugeTurn],
            contextWindowTokens: 4096,
            systemPromptTokens: 200,
            toolSchemaTokens: 1200
        )
        #expect(retryHuge.keptTurns.isEmpty)
        #expect(retryHuge.droppedTurnCount == 1)
    }
}
