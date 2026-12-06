import Foundation

/// A single completed user/assistant exchange without intermediate tool-call or tool-output payloads.
public struct ConversationTurn: Equatable, Sendable {
    public let userText: String
    public let assistantText: String

    public init(userText: String, assistantText: String) {
        self.userText = userText
        self.assistantText = assistantText
    }
}

/// Computed token budget breakdown for a given context window, system instructions, and tool schemas.
public struct WindowBudget: Equatable, Sendable {
    public let contextWindowTokens: Int
    public let systemPromptTokens: Int
    public let toolSchemaTokens: Int
    public let reservedHeadroomTokens: Int
    public let availableHistoryTokens: Int
    public let targetRebuiltHistoryTokens: Int
    public let proactiveRebuildThresholdTokens: Int

    public init(
        contextWindowTokens: Int,
        systemPromptTokens: Int,
        toolSchemaTokens: Int,
        reservedHeadroomTokens: Int,
        availableHistoryTokens: Int,
        targetRebuiltHistoryTokens: Int,
        proactiveRebuildThresholdTokens: Int
    ) {
        self.contextWindowTokens = contextWindowTokens
        self.systemPromptTokens = systemPromptTokens
        self.toolSchemaTokens = toolSchemaTokens
        self.reservedHeadroomTokens = reservedHeadroomTokens
        self.availableHistoryTokens = availableHistoryTokens
        self.targetRebuiltHistoryTokens = targetRebuiltHistoryTokens
        self.proactiveRebuildThresholdTokens = proactiveRebuildThresholdTokens
    }
}

/// Result of pruning completed conversation turns to fit within the sliding-window history budget.
public struct PrunedHistoryResult: Equatable, Sendable {
    public let keptTurns: [ConversationTurn]
    public let droppedTurnCount: Int
    public let estimatedHistoryTokens: Int
    public let budget: WindowBudget

    public var didTrim: Bool { droppedTurnCount > 0 }
}

/// Deterministic, zero-LLM sliding-window manager that prunes historical tool outputs and
/// older completed turns to keep on-device sessions within their context window.
public struct ConversationWindowManager: Sendable {
    /// Fraction of `contextWindowTokens` reserved for the active turn's tool calls and answer.
    public static let headroomFraction: Double = 0.25
    /// Minimum token headroom reserved for the active turn's prompt, tool calls, and answer.
    public static let minimumHeadroomTokens: Int = 1200
    /// Fraction of remaining available history budget targeted when rebuilding a pruned session.
    public static let rebuiltHistoryFraction: Double = 0.45
    /// Proactive rebuild threshold as a fraction of `contextWindowTokens`.
    public static let proactiveThresholdFraction: Double = 0.75
    /// Per-turn role/framing token overhead when estimating compact `(user, assistant)` pairs.
    public static let perTurnFramingTokens: Int = 12

    public init() {}

    /// Conservative UTF-8 byte-based token estimate (`ceil(utf8Bytes / 4)`).
    public static func estimateTokens(for text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return max(1, (text.utf8.count + 3) / 4)
    }

    /// Estimate tokens for a compact completed turn (excluding any historical tool-call payloads).
    public static func estimateTokens(for turn: ConversationTurn) -> Int {
        estimateTokens(for: turn.userText)
            + estimateTokens(for: turn.assistantText)
            + perTurnFramingTokens
    }

    /// Compute the token budget for history retention and proactive session rebuilds.
    ///
    /// - Parameters:
    ///   - contextWindowTokens: Total context window (`model.contextSize` or `settings.maxNumTokens`).
    ///   - systemPromptTokens: Estimated tokens for instructions/system prompt (excluding `toolSchemaTokens` if passed separately).
    ///   - toolSchemaTokens: Estimated tokens for enabled tool schemas.
    public func computeBudget(
        contextWindowTokens: Int,
        systemPromptTokens: Int,
        toolSchemaTokens: Int
    ) -> WindowBudget {
        let clampedContext = max(0, contextWindowTokens)
        let reserved = max(
            Self.minimumHeadroomTokens,
            Int(Double(clampedContext) * Self.headroomFraction)
        )
        let fixedOverhead = max(0, systemPromptTokens) + max(0, toolSchemaTokens) + reserved
        let available = max(0, clampedContext - fixedOverhead)
        let targetHistory = Int(Double(available) * Self.rebuiltHistoryFraction)
        let proactiveThreshold = Int(Double(clampedContext) * Self.proactiveThresholdFraction)

        return WindowBudget(
            contextWindowTokens: clampedContext,
            systemPromptTokens: max(0, systemPromptTokens),
            toolSchemaTokens: max(0, toolSchemaTokens),
            reservedHeadroomTokens: reserved,
            availableHistoryTokens: available,
            targetRebuiltHistoryTokens: targetHistory,
            proactiveRebuildThresholdTokens: proactiveThreshold
        )
    }

    /// Returns `true` when projected token usage exceeds 75% of `contextWindowTokens`.
    public func shouldProactivelyRebuild(
        projectedTokenCount: Int,
        contextWindowTokens: Int
    ) -> Bool {
        guard contextWindowTokens > 0 else { return false }
        let threshold = Int(Double(contextWindowTokens) * Self.proactiveThresholdFraction)
        return projectedTokenCount > threshold
    }

    /// Select the newest completed turns that fit within ~45% of `availableHistoryTokens`,
    /// dropping oldest turns first.
    public func pruneTurns(
        _ turns: [ConversationTurn],
        contextWindowTokens: Int,
        systemPromptTokens: Int,
        toolSchemaTokens: Int
    ) -> PrunedHistoryResult {
        let budget = computeBudget(
            contextWindowTokens: contextWindowTokens,
            systemPromptTokens: systemPromptTokens,
            toolSchemaTokens: toolSchemaTokens
        )
        return pruneTurns(turns, budget: budget, maxTokensOverride: nil)
    }

    /// Select turns for a reactive single-retry after an unexpected context-overflow error:
    /// keeps at most the single most recent turn if it fits within `targetRebuiltHistoryTokens`,
    /// otherwise returns empty history.
    public func pruneForReactiveRetry(
        _ turns: [ConversationTurn],
        contextWindowTokens: Int,
        systemPromptTokens: Int,
        toolSchemaTokens: Int
    ) -> PrunedHistoryResult {
        let budget = computeBudget(
            contextWindowTokens: contextWindowTokens,
            systemPromptTokens: systemPromptTokens,
            toolSchemaTokens: toolSchemaTokens
        )
        guard let latest = turns.last else {
            return PrunedHistoryResult(
                keptTurns: [],
                droppedTurnCount: 0,
                estimatedHistoryTokens: 0,
                budget: budget
            )
        }
        let latestTokens = Self.estimateTokens(for: latest)
        if latestTokens <= budget.targetRebuiltHistoryTokens {
            return PrunedHistoryResult(
                keptTurns: [latest],
                droppedTurnCount: max(0, turns.count - 1),
                estimatedHistoryTokens: latestTokens,
                budget: budget
            )
        }
        return PrunedHistoryResult(
            keptTurns: [],
            droppedTurnCount: turns.count,
            estimatedHistoryTokens: 0,
            budget: budget
        )
    }

    private func pruneTurns(
        _ turns: [ConversationTurn],
        budget: WindowBudget,
        maxTokensOverride: Int?
    ) -> PrunedHistoryResult {
        let cap = maxTokensOverride ?? budget.targetRebuiltHistoryTokens
        var keptReversed: [ConversationTurn] = []
        var usedTokens = 0

        for turn in turns.reversed() {
            let cost = Self.estimateTokens(for: turn)
            if usedTokens + cost <= cap {
                keptReversed.append(turn)
                usedTokens += cost
            } else {
                // Stop at the first older turn that would exceed the cap so we always keep
                // a contiguous suffix of the most recent turns.
                break
            }
        }

        let kept = Array(keptReversed.reversed())
        return PrunedHistoryResult(
            keptTurns: kept,
            droppedTurnCount: max(0, turns.count - kept.count),
            estimatedHistoryTokens: usedTokens,
            budget: budget
        )
    }
}
