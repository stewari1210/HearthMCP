import Foundation
import MCP

/// User decision for a non-read-only tool invocation.
public enum ToolApprovalDecision: Equatable, Sendable {
    case approve
    case deny
}

/// Live or completed record of a single tool invocation for display in Chat UI cards.
public struct ToolCallRecord: Identifiable, Equatable, Sendable {
    public enum Status: String, Equatable, Sendable {
        case pendingApproval = "Awaiting Approval"
        case running = "Running"
        case completed = "Completed"
        case denied = "Denied"
        case failed = "Failed"
    }

    public let id: UUID
    public let step: Int
    public let serverName: String
    public let toolName: String
    public let argumentsJSON: String
    public let safety: ToolSafetyClassification
    public var status: Status
    public var durationMs: Int?
    public var rawOutput: String?
    public var truncatedOutput: String?
    public var wasTruncated: Bool
    public var isError: Bool

    public init(
        id: UUID = UUID(),
        step: Int,
        serverName: String,
        toolName: String,
        argumentsJSON: String,
        safety: ToolSafetyClassification,
        status: Status,
        durationMs: Int? = nil,
        rawOutput: String? = nil,
        truncatedOutput: String? = nil,
        wasTruncated: Bool = false,
        isError: Bool = false
    ) {
        self.id = id
        self.step = step
        self.serverName = serverName
        self.toolName = toolName
        self.argumentsJSON = argumentsJSON
        self.safety = safety
        self.status = status
        self.durationMs = durationMs
        self.rawOutput = rawOutput
        self.truncatedOutput = truncatedOutput
        self.wasTruncated = wasTruncated
        self.isError = isError
    }
}

/// Final outcome of a complete user turn (possibly spanning multiple tool-call steps).
public struct AgentTurnResult: Equatable, Sendable {
    public let finalText: String
    public let toolRecords: [ToolCallRecord]
    public let stepsUsed: Int
    public let stoppedByMaxSteps: Bool
    public let wasCancelled: Bool
    public let didTrimContext: Bool
    public let diagnostics: RuntimeDiagnostics

    public init(
        finalText: String,
        toolRecords: [ToolCallRecord],
        stepsUsed: Int,
        stoppedByMaxSteps: Bool,
        wasCancelled: Bool,
        didTrimContext: Bool = false,
        diagnostics: RuntimeDiagnostics
    ) {
        self.finalText = finalText
        self.toolRecords = toolRecords
        self.stepsUsed = stepsUsed
        self.stoppedByMaxSteps = stoppedByMaxSteps
        self.wasCancelled = wasCancelled
        self.didTrimContext = didTrimContext
        self.diagnostics = diagnostics
    }
}

/// Host-managed multi-step agent loop bridging `LLMRuntimeDriver` and `ToolProvider` (MCP).
public final class AgentLoopController: Sendable {
    private let driver: any LLMRuntimeDriver
    private let toolProvider: any ToolProvider
    private let formatter: ToolSchemaFormatter
    private let parser: ToolCallParser
    private let truncator: ResponseTruncator
    private let windowManager: ConversationWindowManager

    public init(
        driver: any LLMRuntimeDriver,
        toolProvider: any ToolProvider,
        formatter: ToolSchemaFormatter = ToolSchemaFormatter(),
        parser: ToolCallParser = ToolCallParser(),
        truncator: ResponseTruncator = ResponseTruncator(),
        windowManager: ConversationWindowManager = ConversationWindowManager()
    ) {
        self.driver = driver
        self.toolProvider = toolProvider
        self.formatter = formatter
        self.parser = parser
        self.truncator = truncator
        self.windowManager = windowManager
    }

    public func runTurn(
        userMessage: String,
        baseInstructions: String? = nil,
        completedTurns: [ConversationTurn] = [],
        settings: RuntimeSettings = RuntimeSettings(),
        forceResetSession: Bool = false,
        onPartialText: @Sendable (String) async -> Void = { _ in },
        onResetPartialText: @Sendable () async -> Void = {},
        onToolRecordUpdate: @Sendable (ToolCallRecord) async -> Void = { _ in },
        onApprovalNeeded: @Sendable (DiscoveredTool, ParsedToolCall) async -> ToolApprovalDecision = { _, _ in .deny }
    ) async throws -> AgentTurnResult {
        let allTools = await toolProvider.availableTools()
        let enabledTools = allTools.filter(\.isEnabled)
        let systemPrompt = formatter.formatSystemPrompt(
            baseInstructions: baseInstructions,
            tools: enabledTools
        )
        let systemPromptTokens = ConversationWindowManager.estimateTokens(for: systemPrompt)
        var didTrimContext = false

        if forceResetSession {
            let pruned = windowManager.pruneTurns(
                completedTurns,
                contextWindowTokens: settings.maxNumTokens,
                systemPromptTokens: systemPromptTokens,
                toolSchemaTokens: 0
            )
            didTrimContext = pruned.didTrim
            try await driver.resetSession(
                systemPrompt: systemPrompt,
                initialTurns: pruned.keptTurns,
                settings: settings
            )
        } else {
            try await driver.startSessionIfNeeded(systemPrompt: systemPrompt, settings: settings)
            let currentTokens: Int
            if let kvCount = await driver.currentTokenCount() {
                currentTokens = kvCount
            } else {
                currentTokens = systemPromptTokens + completedTurns.reduce(0) {
                    $0 + ConversationWindowManager.estimateTokens(for: $1)
                }
            }
            let projected = currentTokens + ConversationWindowManager.estimateTokens(for: userMessage)
            if !completedTurns.isEmpty,
               windowManager.shouldProactivelyRebuild(
                projectedTokenCount: projected,
                contextWindowTokens: settings.maxNumTokens
               ) {
                let pruned = windowManager.pruneTurns(
                    completedTurns,
                    contextWindowTokens: settings.maxNumTokens,
                    systemPromptTokens: systemPromptTokens,
                    toolSchemaTokens: 0
                )
                didTrimContext = pruned.didTrim || !completedTurns.isEmpty
                try await driver.resetSession(
                    systemPrompt: systemPrompt,
                    initialTurns: pruned.keptTurns,
                    settings: settings
                )
            }
        }

        var toolRecords: [ToolCallRecord] = []
        var currentInput = userMessage
        var stepsUsed = 0
        var lastVisibleText = ""
        var stoppedByMaxSteps = false
        var wasCancelled = false
        var fallbackCharsUsed = systemPrompt.utf8.count + userMessage.utf8.count

        while true {
            if Task.isCancelled {
                await driver.cancelActiveGeneration()
                wasCancelled = true
                break
            }

            let (rawAnswer, detectedCalls, didCancel, recoveredOverflow) = try await streamSingleStepWithOverflowRecovery(
                input: currentInput,
                userMessage: userMessage,
                systemPrompt: systemPrompt,
                settings: settings,
                priorRecords: toolRecords,
                onPartialText: onPartialText,
                onResetPartialText: onResetPartialText
            )
            if recoveredOverflow && !completedTurns.isEmpty {
                didTrimContext = true
            }
            fallbackCharsUsed += rawAnswer.utf8.count

            if didCancel || Task.isCancelled {
                wasCancelled = true
                lastVisibleText = parser.stripToolCallMarkup(from: rawAnswer)
                break
            }

            guard let firstCall = detectedCalls.first else {
                lastVisibleText = parser.stripToolCallMarkup(from: rawAnswer)
                break
            }

            if stepsUsed >= settings.maxToolSteps {
                stoppedByMaxSteps = true
                let prose = parser.stripToolCallMarkup(from: rawAnswer)
                lastVisibleText = prose.isEmpty
                    ? "Stopped after reaching the maximum of \(settings.maxToolSteps) tool steps."
                    : prose
                break
            }

            stepsUsed += 1

            let matchedTool = enabledTools.first(where: { $0.name == firstCall.name })
                ?? allTools.first(where: { $0.name == firstCall.name })
            let safety = matchedTool?.safety ?? .requiresApproval(reason: "Unknown tool '\(firstCall.name)'.")
            let serverName = matchedTool?.serverName ?? "MCP"
            let argsJSON = formatArgumentsJSON(firstCall.arguments)

            var record = ToolCallRecord(
                step: stepsUsed,
                serverName: serverName,
                toolName: firstCall.name,
                argumentsJSON: argsJSON,
                safety: safety,
                status: .running
            )

            // Gate non-readOnly tools behind user approval
            if !safety.isAutoRunnable || !settings.autoRunReadOnlyTools {
                if let matchedTool {
                    record.status = .pendingApproval
                    await onToolRecordUpdate(record)
                    let decision = await onApprovalNeeded(matchedTool, firstCall)
                    if decision == .deny {
                        record.status = .denied
                        record.rawOutput = "User denied execution of '\(firstCall.name)'."
                        record.truncatedOutput = record.rawOutput
                        record.isError = true
                        await onToolRecordUpdate(record)
                        toolRecords.append(record)

                        currentInput = truncator.formatToolResultMessage(
                            toolName: firstCall.name,
                            rawOutput: "Tool execution was denied by the user. Answer without using this tool.",
                            isError: true,
                            maxChars: settings.maxToolResultChars
                        ).formatted
                        continue
                    }
                }
            }

            record.status = .running
            await onToolRecordUpdate(record)

            let toolPayloadText: String
            let toolIsError: Bool
            do {
                let exec = try await toolProvider.executeTool(
                    name: firstCall.name,
                    serverID: matchedTool?.serverID,
                    arguments: firstCall.arguments,
                    timeoutSeconds: settings.toolTimeoutSeconds,
                    maxResultChars: settings.maxToolResultChars
                )
                record.status = exec.isError ? .failed : .completed
                record.durationMs = exec.durationMs
                record.rawOutput = exec.rawText
                record.truncatedOutput = exec.truncatedText
                record.wasTruncated = exec.wasTruncated
                record.isError = exec.isError
                toolPayloadText = exec.truncatedText
                toolIsError = exec.isError
            } catch {
                record.status = .failed
                record.isError = true
                record.rawOutput = error.localizedDescription
                record.truncatedOutput = error.localizedDescription
                toolPayloadText = error.localizedDescription
                toolIsError = true
            }

            await onToolRecordUpdate(record)
            toolRecords.append(record)

            // Safeguard 3: Check KV token count (with char fallback) before sending <tool_result> and rebuild/trim if > 75% or tight.
            var charBudget = settings.maxToolResultChars
            let activeTokenCount: Int
            if let kvCount = await driver.currentTokenCount() {
                activeTokenCount = kvCount
            } else {
                activeTokenCount = max(1, (fallbackCharsUsed + 3) / 4)
            }
            let remaining = settings.maxNumTokens - activeTokenCount
            if windowManager.shouldProactivelyRebuild(
                projectedTokenCount: activeTokenCount,
                contextWindowTokens: settings.maxNumTokens
            ) || remaining < 220 {
                // Tight on context or past 75%: reset session cleanly with a compact carry-over summary (keeping Engine warm).
                if !completedTurns.isEmpty {
                    didTrimContext = true
                }
                try await driver.resetSession(
                    systemPrompt: systemPrompt,
                    initialTurns: [],
                    settings: settings
                )
                let summary = buildCarryOverPrompt(
                    userMessage: userMessage,
                    priorRecords: toolRecords
                )
                fallbackCharsUsed = systemPrompt.utf8.count + summary.utf8.count
                currentInput = summary
                continue
            } else if remaining < 600 {
                charBudget = min(charBudget, max(200, (remaining - 180) * 3))
            }

            let wrapped = truncator.formatToolResultMessage(
                toolName: firstCall.name,
                rawOutput: toolPayloadText,
                isError: toolIsError,
                maxChars: charBudget
            )
            fallbackCharsUsed += wrapped.formatted.utf8.count
            currentInput = wrapped.formatted
        }

        let diag = await driver.currentDiagnostics()
        return AgentTurnResult(
            finalText: lastVisibleText,
            toolRecords: toolRecords,
            stepsUsed: stepsUsed,
            stoppedByMaxSteps: stoppedByMaxSteps,
            wasCancelled: wasCancelled,
            didTrimContext: didTrimContext,
            diagnostics: diag
        )
    }

    // MARK: - Streaming + Early Stop + Context-Overflow Recovery

    private func streamSingleStepWithOverflowRecovery(
        input: String,
        userMessage: String,
        systemPrompt: String,
        settings: RuntimeSettings,
        priorRecords: [ToolCallRecord],
        onPartialText: @Sendable (String) async -> Void,
        onResetPartialText: @Sendable () async -> Void
    ) async throws -> (rawAnswer: String, calls: [ParsedToolCall], didCancel: Bool, recoveredOverflow: Bool) {
        do {
            let result = try await streamSingleStep(
                input: input,
                settings: settings,
                onPartialText: onPartialText
            )
            return (result.rawAnswer, result.calls, result.didCancel, false)
        } catch where driver.isContextOverflowError(error) {
            // Safeguard 3: Reset Conversation cleanly if LiteRT-LM reports context overflow (single retry).
            await onResetPartialText()
            try await driver.resetSession(
                systemPrompt: systemPrompt,
                initialTurns: [],
                settings: settings
            )
            let carryOver = priorRecords.isEmpty
                ? userMessage
                : buildCarryOverPrompt(userMessage: userMessage, priorRecords: priorRecords)
            let retryResult = try await streamSingleStep(
                input: carryOver,
                settings: settings,
                onPartialText: onPartialText
            )
            return (retryResult.rawAnswer, retryResult.calls, retryResult.didCancel, true)
        }
    }

    private func streamSingleStep(
        input: String,
        settings: RuntimeSettings,
        onPartialText: @Sendable (String) async -> Void
    ) async throws -> (rawAnswer: String, calls: [ParsedToolCall], didCancel: Bool) {
        var accumulated = ""
        var detectedCalls: [ParsedToolCall] = []
        var didCancel = false

        let stream = driver.sendMessage(
            input,
            maxOutputTokens: settings.maxOutputTokens,
            settings: settings
        )

        for try await chunk in stream {
            if Task.isCancelled {
                await driver.cancelActiveGeneration()
                didCancel = true
                break
            }

            // Channel hygiene: inspect ONLY final answer text, never channels["thought"].
            let visibleChunk = parser.extractFinalAnswerText(
                contentText: chunk.text,
                channels: chunk.channels
            )
            if visibleChunk.isEmpty { continue }

            accumulated += visibleChunk
            await onPartialText(parser.stripToolCallMarkup(from: accumulated))

            // Safeguard 2: Early stop as soon as a complete tool-call block is parsed.
            let parsed = parser.parse(accumulated)
            if !parsed.isEmpty {
                detectedCalls = parsed
                await driver.cancelActiveGeneration()
                break
            }
        }

        return (accumulated, detectedCalls, didCancel)
    }

    private func buildCarryOverPrompt(
        userMessage: String,
        priorRecords: [ToolCallRecord]
    ) -> String {
        let recSummary = priorRecords.suffix(3).map { rec in
            let body = rec.truncatedOutput ?? ""
            return "<tool_result name=\"\(rec.toolName)\">\n\(body)\n</tool_result>"
        }.joined(separator: "\n\n")
        return """
        User question: \(userMessage)

        Tool results gathered so far:
        \(recSummary)

        Continue answering the user question using these tool results.
        """
    }

    private func formatArgumentsJSON(_ args: [String: MCP.Value]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(args),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }
}
