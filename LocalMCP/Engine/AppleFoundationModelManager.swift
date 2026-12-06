import Darwin
import Foundation

/// Structured availability status for Apple's on-device Foundation Model (`SystemLanguageModel.default`).
public enum FoundationModelAvailabilityStatus: Equatable, Sendable {
    case available(contextSize: Int)
    case unavailable(reason: String)

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    public var statusLabel: String {
        switch self {
        case .available:
            return "Ready"
        case .unavailable(let reason):
            return reason
        }
    }
}

/// User-facing errors produced by `AppleFoundationModelManager`.
public enum AppleFoundationModelError: LocalizedError, Equatable, Sendable {
    case unavailable(String)
    case contextWindowExceeded(String)
    case unsupportedLanguage(String)
    case guardrailOrRefusal(String)
    case rateLimited(String)
    case concurrentRequests
    case generationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let reason):
            return "Apple Intelligence is unavailable: \(reason)"
        case .contextWindowExceeded(let detail):
            return detail
        case .unsupportedLanguage(let detail):
            return detail
        case .guardrailOrRefusal(let detail):
            return detail
        case .rateLimited(let detail):
            return detail
        case .concurrentRequests:
            return "Apple Intelligence is already processing a request. Please wait or tap Stop."
        case .generationFailed(let detail):
            return detail
        }
    }
}

/// Converts cumulative `ResponseStream.Snapshot.content` strings into incremental delta strings
/// so streaming UI never duplicates previously emitted text.
public struct SnapshotDeltaTracker: Sendable {
    public private(set) var previousText: String = ""

    public init() {}

    /// Returns only the newly appended suffix relative to the previous cumulative snapshot.
    public mutating func delta(for cumulativeText: String) -> String {
        guard !cumulativeText.isEmpty else {
            return ""
        }
        if cumulativeText.count >= previousText.count && cumulativeText.hasPrefix(previousText) {
            let suffix = String(cumulativeText.dropFirst(previousText.count))
            previousText = cumulativeText
            return suffix
        }
        // Fallback if the underlying stream rewrote an earlier prefix
        previousText = cumulativeText
        return cumulativeText
    }
}

#if canImport(FoundationModels)
import FoundationModels

/// Actor managing `SystemLanguageModel.default` and `LanguageModelSession` for on-device
/// Apple Intelligence inference with native constrained-decoded MCP tool calling.
@available(iOS 26.0, macOS 26.0, *)
public actor AppleFoundationModelManager {
    private let model = SystemLanguageModel.default
    private let windowManager = ConversationWindowManager()
    private let schemaFormatter = ToolSchemaFormatter()

    private var session: LanguageModelSession?
    private var activeToolSignature: [String] = []
    private var activeInstructions: String?
    private var completedTurns: [ConversationTurn] = []
    private var activeTask: Task<AgentTurnResult, Error>?
    private var isGenerating: Bool = false

    private var lastDiagnostics = RuntimeDiagnostics()

    public init() {}

    /// Current availability and detected context window size for `SystemLanguageModel.default`.
    public func availabilityStatus() -> FoundationModelAvailabilityStatus {
        switch model.availability {
        case .available:
            return .available(contextSize: model.contextSize)
        case .unavailable(.deviceNotEligible):
            return .unavailable(reason: "Device is not eligible for Apple Intelligence.")
        case .unavailable(.appleIntelligenceNotEnabled):
            return .unavailable(reason: "Apple Intelligence is turned off in Settings.")
        case .unavailable(.modelNotReady):
            return .unavailable(reason: "Apple Intelligence model assets are still downloading or preparing.")
        case .unavailable:
            return .unavailable(reason: "Apple Intelligence is currently unavailable on this device.")
        }
    }

    public func currentDiagnostics() -> RuntimeDiagnostics {
        lastDiagnostics
    }

    /// Tear down the active session and clear turn history (e.g. when starting a new chat).
    public func resetSession() async {
        await cancelActiveGeneration()
        session = nil
        activeToolSignature = []
        activeInstructions = nil
        completedTurns.removeAll()
    }

    /// Invalidate the active session when enabled MCP tools change (preserving compact turn history).
    public func invalidateSession() async {
        await cancelActiveGeneration()
        session = nil
        activeToolSignature = []
        activeInstructions = nil
    }

    /// Cancel any in-flight generation task cleanly.
    public func cancelActiveGeneration() async {
        activeTask?.cancel()
        activeTask = nil
    }

    /// Run a complete user turn (with native `FoundationModels.Tool` calls) and stream deltas.
    public func runTurn(
        userMessage: String,
        baseInstructions: String? = nil,
        tools: [DiscoveredTool],
        toolProvider: any ToolProvider,
        settings: RuntimeSettings,
        forceResetSession: Bool = false,
        onPartialText: @escaping @Sendable (String) async -> Void = { _ in },
        onResetPartialText: @escaping @Sendable () async -> Void = {},
        onToolRecordUpdate: @escaping @Sendable (ToolCallRecord) async -> Void = { _ in },
        onApprovalNeeded: @escaping @Sendable (DiscoveredTool, ParsedToolCall) async -> ToolApprovalDecision = { _, _ in .deny }
    ) async throws -> AgentTurnResult {
        // Serialize requests: wait for or cancel any prior active task
        if let existingTask = activeTask {
            existingTask.cancel()
            _ = try? await existingTask.value
        }

        let status = availabilityStatus()
        guard case .available(let contextSize) = status else {
            if case .unavailable(let reason) = status {
                throw AppleFoundationModelError.unavailable(reason)
            }
            throw AppleFoundationModelError.unavailable("Unavailable")
        }

        let enabledTools = tools.filter(\.isEnabled)
        let toolSignature = enabledTools.map(\.id).sorted()
        let instructions = buildInstructions(baseInstructions: baseInstructions, hasTools: !enabledTools.isEmpty)
        let instructionsTokens = ConversationWindowManager.estimateTokens(for: instructions)

        let coordinator = FoundationToolExecutionCoordinator(
            toolProvider: toolProvider,
            settings: settings,
            onToolRecordUpdate: onToolRecordUpdate,
            onApprovalNeeded: onApprovalNeeded
        )
        let foundationTools: [any FoundationModels.Tool] = enabledTools.map { tool in
            DynamicMCPFoundationTool(tool: tool, coordinator: coordinator)
        }
        let toolSchemaTokens = await estimateToolSchemaTokens(
            enabledTools: enabledTools,
            foundationTools: foundationTools
        )

        var didTrimContext = false

        let needsFreshSession = forceResetSession
            || session == nil
            || activeToolSignature != toolSignature
            || activeInstructions != instructions
            || session?.isResponding == true

        if needsFreshSession {
            let pruned = windowManager.pruneTurns(
                completedTurns,
                contextWindowTokens: contextSize,
                systemPromptTokens: instructionsTokens,
                toolSchemaTokens: toolSchemaTokens
            )
            didTrimContext = pruned.didTrim
            session = buildSession(
                instructions: instructions,
                existingTranscript: nil,
                keptTurns: pruned.keptTurns,
                foundationTools: foundationTools
            )
            activeToolSignature = toolSignature
            activeInstructions = instructions
        } else if let existingSession = session {
            let projected = await estimateProjectedTokenCount(
                session: existingSession,
                userMessage: userMessage,
                toolSchemaTokens: toolSchemaTokens
            )
            if windowManager.shouldProactivelyRebuild(projectedTokenCount: projected, contextWindowTokens: contextSize) {
                let pruned = windowManager.pruneTurns(
                    completedTurns,
                    contextWindowTokens: contextSize,
                    systemPromptTokens: instructionsTokens,
                    toolSchemaTokens: toolSchemaTokens
                )
                didTrimContext = pruned.didTrim || !completedTurns.isEmpty
                session = buildSession(
                    instructions: instructions,
                    existingTranscript: existingSession.transcript,
                    keptTurns: pruned.keptTurns,
                    foundationTools: foundationTools
                )
            }
        }

        let options = makeGenerationOptions(from: settings)
        let startTime = Date()

        do {
            let result = try await executeStreamAttempt(
                userMessage: userMessage,
                contextSize: contextSize,
                options: options,
                didTrimContext: didTrimContext,
                startTime: startTime,
                coordinator: coordinator,
                onPartialText: onPartialText
            )
            if !result.wasCancelled, !result.finalText.isEmpty {
                completedTurns.append(ConversationTurn(userText: userMessage, assistantText: result.finalText))
            }
            return result
        } catch let error as AppleFoundationModelError {
            guard case .contextWindowExceeded = error else {
                throw error
            }
            // Reactive single-retry: clear partial truncated output, rebuild with <=1 surviving turn, retry once.
            await onResetPartialText()
            let retryPruned = windowManager.pruneForReactiveRetry(
                completedTurns,
                contextWindowTokens: contextSize,
                systemPromptTokens: instructionsTokens,
                toolSchemaTokens: toolSchemaTokens
            )
            let retryCoordinator = FoundationToolExecutionCoordinator(
                toolProvider: toolProvider,
                settings: settings,
                onToolRecordUpdate: onToolRecordUpdate,
                onApprovalNeeded: onApprovalNeeded
            )
            let retryFoundationTools: [any FoundationModels.Tool] = enabledTools.map { tool in
                DynamicMCPFoundationTool(tool: tool, coordinator: retryCoordinator)
            }
            session = buildSession(
                instructions: instructions,
                existingTranscript: session?.transcript,
                keptTurns: retryPruned.keptTurns,
                foundationTools: retryFoundationTools
            )
            activeToolSignature = toolSignature
            activeInstructions = instructions

            do {
                let retryResult = try await executeStreamAttempt(
                    userMessage: userMessage,
                    contextSize: contextSize,
                    options: options,
                    didTrimContext: true,
                    startTime: Date(),
                    coordinator: retryCoordinator,
                    onPartialText: onPartialText
                )
                if !retryResult.wasCancelled, !retryResult.finalText.isEmpty {
                    completedTurns.append(ConversationTurn(userText: userMessage, assistantText: retryResult.finalText))
                }
                return retryResult
            } catch {
                let mappedRetry = mapError(error)
                if case .contextWindowExceeded = mappedRetry {
                    session = nil
                }
                throw mappedRetry
            }
        }
    }

    private func executeStreamAttempt(
        userMessage: String,
        contextSize: Int,
        options: GenerationOptions,
        didTrimContext: Bool,
        startTime: Date,
        coordinator: FoundationToolExecutionCoordinator,
        onPartialText: @escaping @Sendable (String) async -> Void
    ) async throws -> AgentTurnResult {
        guard let activeSession = session else {
            throw AppleFoundationModelError.generationFailed("Failed to create Apple LanguageModelSession.")
        }

        let task = Task<AgentTurnResult, Error> {
            var deltaTracker = SnapshotDeltaTracker()
            var ttftSeconds: Double?
            var finalText = ""

            let stream = activeSession.streamResponse(to: userMessage, options: options)
            for try await snapshot in stream {
                try Task.checkCancellation()
                let delta = deltaTracker.delta(for: snapshot.content)
                if !delta.isEmpty {
                    if ttftSeconds == nil {
                        ttftSeconds = Date().timeIntervalSince(startTime)
                    }
                    finalText += delta
                    await onPartialText(delta)
                }
            }

            let totalDuration = Date().timeIntervalSince(startTime)
            let diagnostics = RuntimeDiagnostics(
                ttftSeconds: ttftSeconds,
                totalDurationSeconds: totalDuration,
                contextSize: contextSize,
                availableMemoryMB: Self.availableMemoryMB()
            )
            let records = await coordinator.recordedToolCalls()
            let steps = await coordinator.stepsUsed()
            let stoppedByMaxSteps = await coordinator.stoppedByMaxSteps

            return AgentTurnResult(
                finalText: finalText,
                toolRecords: records,
                stepsUsed: steps,
                stoppedByMaxSteps: stoppedByMaxSteps,
                wasCancelled: false,
                didTrimContext: didTrimContext,
                diagnostics: diagnostics
            )
        }

        activeTask = task
        isGenerating = true
        defer {
            isGenerating = false
            if activeTask == task {
                activeTask = nil
            }
        }

        do {
            let result = try await task.value
            lastDiagnostics = result.diagnostics
            return result
        } catch is CancellationError {
            let totalDuration = Date().timeIntervalSince(startTime)
            let records = await coordinator.recordedToolCalls()
            let steps = await coordinator.stepsUsed()
            let diagnostics = RuntimeDiagnostics(
                totalDurationSeconds: totalDuration,
                contextSize: contextSize,
                availableMemoryMB: Self.availableMemoryMB()
            )
            lastDiagnostics = diagnostics
            return AgentTurnResult(
                finalText: "",
                toolRecords: records,
                stepsUsed: steps,
                stoppedByMaxSteps: false,
                wasCancelled: true,
                didTrimContext: didTrimContext,
                diagnostics: diagnostics
            )
        } catch {
            let mapped = mapError(error)
            if case .contextWindowExceeded = mapped {
                session = nil
            }
            throw mapped
        }
    }

    private func buildSession(
        instructions: String,
        existingTranscript: Transcript?,
        keptTurns: [ConversationTurn],
        foundationTools: [any FoundationModels.Tool]
    ) -> LanguageModelSession {

        if keptTurns.isEmpty {
            return LanguageModelSession(
                model: model,
                tools: foundationTools,
                instructions: instructions
            )
        }

        var entries: [Transcript.Entry] = []
        if let existingInstructions = existingTranscript?.first(where: {
            if case .instructions = $0 { return true }
            return false
        }) {
            entries.append(existingInstructions)
        } else {
            entries.append(
                .instructions(
                    Transcript.Instructions(
                        segments: [.text(Transcript.TextSegment(content: instructions))],
                        toolDefinitions: []
                    )
                )
            )
        }

        for turn in keptTurns {
            entries.append(
                .prompt(
                    Transcript.Prompt(
                        segments: [.text(Transcript.TextSegment(content: turn.userText))]
                    )
                )
            )
            entries.append(
                .response(
                    Transcript.Response(
                        assetIDs: [],
                        segments: [.text(Transcript.TextSegment(content: turn.assistantText))]
                    )
                )
            )
        }

        return LanguageModelSession(
            model: model,
            tools: foundationTools,
            transcript: Transcript(entries: entries)
        )
    }

    private func estimateToolSchemaTokens(
        enabledTools: [DiscoveredTool],
        foundationTools: [any FoundationModels.Tool]
    ) async -> Int {
        guard !enabledTools.isEmpty else { return 0 }
        if #available(iOS 26.4, macOS 26.4, *) {
            if let exact = try? await model.tokenCount(for: foundationTools) {
                return exact
            }
        }
        return schemaFormatter.estimateTokens(for: enabledTools)
    }

    private func estimateProjectedTokenCount(
        session: LanguageModelSession,
        userMessage: String,
        toolSchemaTokens: Int
    ) async -> Int {
        if #available(iOS 26.4, macOS 26.4, *) {
            let entries = Array(session.transcript)
            if let transcriptTokens = try? await model.tokenCount(for: entries) {
                let promptTokens = (try? await model.tokenCount(for: Prompt(userMessage)))
                    ?? ConversationWindowManager.estimateTokens(for: userMessage)
                return transcriptTokens + promptTokens
            }
        }

        // Conservative char-based fallback over transcript entries + tool schema budget.
        var charTokens = 0
        for entry in session.transcript {
            switch entry {
            case .instructions(let inst):
                charTokens += estimateSegmentTokens(inst.segments)
            case .prompt(let prompt):
                charTokens += estimateSegmentTokens(prompt.segments)
            case .response(let response):
                charTokens += estimateSegmentTokens(response.segments)
            case .toolCalls(let calls):
                charTokens += ConversationWindowManager.estimateTokens(for: String(describing: calls))
            case .toolOutput(let output):
                charTokens += estimateSegmentTokens(output.segments)
            default:
                charTokens += 64
            }
        }
        return charTokens + toolSchemaTokens + ConversationWindowManager.estimateTokens(for: userMessage)
    }

    private func estimateSegmentTokens(_ segments: [Transcript.Segment]) -> Int {
        var total = 0
        for segment in segments {
            switch segment {
            case .text(let textSeg):
                total += ConversationWindowManager.estimateTokens(for: textSeg.content)
            case .structure(let structSeg):
                total += ConversationWindowManager.estimateTokens(for: structSeg.content.jsonString)
            default:
                total += 16
            }
        }
        return total
    }

    // MARK: - Helpers

    private func buildInstructions(baseInstructions: String?, hasTools: Bool) -> String {
        var parts: [String] = []
        if let base = baseInstructions?.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty {
            parts.append(base)
        } else {
            parts.append("You are a helpful, accurate on-device assistant.")
        }
        if hasTools {
            parts.append("Use the provided tools when external data or actions are needed, and cite only verified tool results.")
        }
        return parts.joined(separator: " ")
    }

    private func makeGenerationOptions(from settings: RuntimeSettings) -> GenerationOptions {
        let samplingMode: GenerationOptions.SamplingMode
        let temperature: Double?

        if settings.temperature <= 0.001 || settings.topK <= 1 {
            samplingMode = .greedy
            temperature = nil
        } else if settings.topP < 0.999 {
            samplingMode = .random(probabilityThreshold: settings.topP)
            temperature = settings.temperature
        } else {
            samplingMode = .random(top: max(1, settings.topK))
            temperature = settings.temperature
        }

        let maxTokens = settings.maxOutputTokens > 0 ? settings.maxOutputTokens : nil
        return GenerationOptions(
            samplingMode: samplingMode,
            temperature: temperature,
            maximumResponseTokens: maxTokens
        )
    }

    private func mapError(_ error: Error) -> AppleFoundationModelError {
        if let alreadyMapped = error as? AppleFoundationModelError {
            return alreadyMapped
        }

        if let toolCallError = error as? LanguageModelSession.ToolCallError {
            return .generationFailed("Tool '\(toolCallError.tool.name)' failed: \(toolCallError.underlyingError.localizedDescription)")
        }

        if #available(iOS 27.0, macOS 27.0, *) {
            if let lmError = error as? LanguageModelError {
                switch lmError {
                case .contextSizeExceeded(let info):
                    return .contextWindowExceeded(
                        "Apple Intelligence context window exceeded (\(info.tokenCount)/\(info.contextSize) tokens). Session reset — please retry or shorten your prompt."
                    )
                case .unsupportedLanguageOrLocale:
                    return .unsupportedLanguage(
                        "This language or script is not supported by Apple Intelligence. Switch to Gemma 4 (.litertlm) in Settings for Sanskrit/Devanāgarī or multilingual prompts."
                    )
                case .guardrailViolation, .refusal:
                    return .guardrailOrRefusal(
                        "Apple Intelligence safety guardrails declined this request. You can rephrase or switch to Gemma 4 (.litertlm) in Settings."
                    )
                case .rateLimited:
                    return .rateLimited("Apple Intelligence is temporarily rate-limited. Please wait a moment and try again.")
                case .timeout:
                    return .generationFailed("Apple Intelligence request timed out.")
                case .unsupportedCapability, .unsupportedTranscriptContent, .unsupportedGenerationGuide:
                    return .generationFailed(lmError.localizedDescription)
                @unknown default:
                    return .generationFailed(lmError.localizedDescription)
                }
            }

            if let sysError = error as? SystemLanguageModel.Error {
                switch sysError {
                case .assetsUnavailable(let info):
                    return .unavailable("Model assets unavailable: \(info.debugDescription)")
                @unknown default:
                    return .unavailable(sysError.localizedDescription)
                }
            }

            if let sessionError = error as? LanguageModelSession.Error {
                switch sessionError {
                case .concurrentRequests:
                    return .concurrentRequests
                case .transcriptMutationWhileResponding:
                    return .concurrentRequests
                @unknown default:
                    return .generationFailed(sessionError.localizedDescription)
                }
            }
        }

        // iOS 26.0 GenerationError (deprecated in iOS 27.0, still handled for iOS 26 devices)
        if let genError = error as? LanguageModelSession.GenerationError {
            switch genError {
            case .exceededContextWindowSize:
                return .contextWindowExceeded(
                    "Apple Intelligence context window exceeded. Session reset — please retry or shorten your prompt."
                )
            case .unsupportedLanguageOrLocale:
                return .unsupportedLanguage(
                    "This language or script is not supported by Apple Intelligence. Switch to Gemma 4 (.litertlm) in Settings for Sanskrit/Devanāgarī or multilingual prompts."
                )
            case .guardrailViolation, .refusal:
                return .guardrailOrRefusal(
                    "Apple Intelligence safety guardrails declined this request. You can rephrase or switch to Gemma 4 (.litertlm) in Settings."
                )
            case .assetsUnavailable:
                return .unavailable("Apple Intelligence model assets are not ready yet.")
            case .rateLimited:
                return .rateLimited("Apple Intelligence is temporarily rate-limited. Please wait a moment and try again.")
            case .concurrentRequests:
                return .concurrentRequests
            case .unsupportedGuide, .decodingFailure:
                return .generationFailed(genError.localizedDescription)
            @unknown default:
                return .generationFailed(genError.localizedDescription)
            }
        }

        return .generationFailed(error.localizedDescription)
    }

    private static func availableMemoryMB() -> Double? {
        #if os(iOS)
        let bytes = os_proc_available_memory()
        return bytes > 0 ? Double(bytes) / (1024.0 * 1024.0) : nil
        #else
        return nil
        #endif
    }
}
#endif
