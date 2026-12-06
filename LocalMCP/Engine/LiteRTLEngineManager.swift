import Darwin
import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(LiteRTLM)
import LiteRTLM

public enum LiteRTLEngineError: LocalizedError, Sendable {
    case modelNotSelected
    case modelFileMissing(String)

    public var errorDescription: String? {
        switch self {
        case .modelNotSelected:
            return "No .litertlm model file selected. Add one to Files / Documents or pick it in Settings."
        case .modelFileMissing(let path):
            return "Model file not found at: \(path)"
        }
    }
}

/// Actor isolating LiteRT-LM `Engine` and `Conversation` to prevent concurrent session collisions
/// (`FAILED_PRECONDITION: A session already exists`), enforce sampler-change engine rebuilds,
/// handle memory warnings, and safely drain streams on cancellation.
public actor LiteRTLEngineManager: LLMRuntimeDriver {
    private var modelURL: URL?
    private var modelIsSecurityScoped: Bool = false
    private var securityScopeActive: Bool = false

    private var engine: Engine?
    private var engineSignature: EngineRebuildSignature?
    private var activeConversation: Conversation?
    private var activeSystemPrompt: String?

    private var activeStreamContinuation: AsyncThrowingStream<LLMStreamChunk, Error>.Continuation?
    private var activeStreamDoneWaiters: [CheckedContinuation<Void, Never>] = []
    private var isStreaming: Bool = false

    private var memoryWarningObserver: NSObjectProtocol?

    public init() {
        #if canImport(UIKit)
        Task { @MainActor [weak self] in
            let observer = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task {
                    await self?.unloadModel()
                }
            }
            await self?.storeMemoryWarningObserver(observer)
        }
        #endif
    }

    private func storeMemoryWarningObserver(_ observer: NSObjectProtocol) {
        self.memoryWarningObserver = observer
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    /// Point the manager at a `.litertlm` model file (automatically unloads if the path changed).
    public func setModel(_ located: ModelLocator.LocatedModel?) async {
        if located?.url == modelURL { return }
        await unloadModel()
        modelURL = located?.url
        modelIsSecurityScoped = located?.isSecurityScoped ?? false
    }

    public func isModelLoaded() -> Bool {
        engine != nil
    }

    // MARK: - LLMRuntimeDriver

    public func startSessionIfNeeded(systemPrompt: String, settings: RuntimeSettings) async throws {
        try await ensureEngineReady(settings: settings)
        if activeConversation == nil || activeSystemPrompt != systemPrompt {
            try await resetSession(systemPrompt: systemPrompt, settings: settings)
        }
    }

    /// Release only the active `Conversation` (e.g. when enabled MCP tools change) without tearing down the `Engine`.
    public func invalidateConversation() async {
        await cancelActiveGeneration()
        activeConversation = nil
        activeSystemPrompt = nil
    }

    public func resetSession(systemPrompt: String, settings: RuntimeSettings) async throws {
        try await resetSession(systemPrompt: systemPrompt, initialTurns: [], settings: settings)
    }

    public func resetSession(
        systemPrompt: String,
        initialTurns: [ConversationTurn],
        settings: RuntimeSettings
    ) async throws {
        // Safeguard 1: Cancel + drain any active stream and release old Conversation before creating a new one.
        await cancelActiveGeneration()
        activeConversation = nil
        activeSystemPrompt = nil

        try await ensureEngineReady(settings: settings)
        guard let engine else {
            throw LiteRTLEngineError.modelNotSelected
        }

        let sampler = try SamplerConfig(
            topK: settings.topK,
            topP: Float(settings.topP),
            temperature: Float(settings.temperature),
            seed: 42
        )
        let thinking = ThinkingConfig(
            enableThinking: settings.enableThinking,
            thinkingTokenBudget: settings.enableThinking ? 512 : 0
        )
        let sysMsg = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil
            : Message(systemPrompt, role: .system)

        var historyMessages: [Message] = []
        historyMessages.reserveCapacity(initialTurns.count * 2)
        for turn in initialTurns {
            historyMessages.append(Message(turn.userText, role: .user))
            historyMessages.append(Message(turn.assistantText, role: .model))
        }

        let convConfig = ConversationConfig(
            systemMessage: sysMsg,
            initialMessages: historyMessages,
            tools: [],
            samplerConfig: sampler,
            enableToolCallStreaming: false,
            thinkingConfig: thinking,
            automaticToolCalling: false,
            speculativeDecodingConfig: SpeculativeDecodingConfig(mode: .off)
        )
        activeConversation = try await engine.createConversation(with: convConfig)
        activeSystemPrompt = systemPrompt
    }

    public nonisolated func sendMessage(
        _ text: String,
        maxOutputTokens: Int?,
        settings: RuntimeSettings
    ) -> AsyncThrowingStream<LLMStreamChunk, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.executeStream(
                    text: text,
                    maxOutputTokens: maxOutputTokens,
                    settings: settings,
                    continuation: continuation
                )
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }

    private func executeStream(
        text: String,
        maxOutputTokens: Int?,
        settings: RuntimeSettings,
        continuation: AsyncThrowingStream<LLMStreamChunk, Error>.Continuation
    ) async {
        // Ensure any previous stream has completely drained before starting a new message.
        if isStreaming {
            await cancelActiveGeneration()
        }

        guard let conversation = activeConversation else {
            continuation.finish(throwing: LiteRTLMError.conversation(.notAlive))
            return
        }

        isStreaming = true
        activeStreamContinuation = continuation

        let thinking = ThinkingConfig(
            enableThinking: settings.enableThinking,
            thinkingTokenBudget: settings.enableThinking ? 512 : 0
        )

        #if canImport(UIKit)
        await MainActor.run { UIApplication.shared.isIdleTimerDisabled = true }
        #endif

        defer {
            #if canImport(UIKit)
            Task { @MainActor in UIApplication.shared.isIdleTimerDisabled = false }
            #endif
            isStreaming = false
            activeStreamContinuation = nil
            let waiters = activeStreamDoneWaiters
            activeStreamDoneWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }

        do {
            let stream = conversation.sendMessageStream(
                Message(text, role: .user),
                maxOutputTokens: maxOutputTokens,
                thinkingConfig: thinking
            )
            for try await chunk in stream {
                if Task.isCancelled {
                    try? conversation.cancel()
                    break
                }
                let mapped = LLMStreamChunk(text: chunk.toString, channels: chunk.channels)
                continuation.yield(mapped)
            }
            continuation.finish()
        } catch is CancellationError {
            try? conversation.cancel()
            continuation.finish()
        } catch {
            continuation.finish(throwing: error)
        }
    }

    public func cancelActiveGeneration() async {
        if let conversation = activeConversation, isStreaming {
            try? conversation.cancel()
        }
        if isStreaming {
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                if !isStreaming {
                    waiter.resume()
                } else {
                    activeStreamDoneWaiters.append(waiter)
                }
            }
        }
    }

    public func currentTokenCount() async -> Int? {
        guard let conversation = activeConversation else { return nil }
        return try? conversation.getTokenCount()
    }

    public func currentDiagnostics() async -> RuntimeDiagnostics {
        let memMB = Self.availableMemoryMB()
        guard let conversation = activeConversation else {
            return RuntimeDiagnostics(availableMemoryMB: memMB)
        }
        let kvCount = try? conversation.getTokenCount()
        let bench = try? conversation.getBenchmarkInfo()
        return RuntimeDiagnostics(
            ttftSeconds: bench?.timeToFirstTokenInSecond,
            decodeTokensPerSec: bench?.lastDecodeTokensPerSecond,
            prefillTokensPerSec: bench?.lastPrefillTokensPerSecond,
            kvTokenCount: kvCount,
            availableMemoryMB: memMB
        )
    }

    public func unloadModel() async {
        await cancelActiveGeneration()
        activeConversation = nil
        activeSystemPrompt = nil
        engine = nil
        engineSignature = nil
        if securityScopeActive, let url = modelURL {
            url.stopAccessingSecurityScopedResource()
            securityScopeActive = false
        }
    }

    public nonisolated func isContextOverflowError(_ error: Error) -> Bool {
        let msg = error.localizedDescription.lowercased()
        return msg.contains("max_num_tokens")
            || msg.contains("maxnumtokens")
            || msg.contains("kv")
            || msg.contains("context")
            || msg.contains("token limit")
            || msg.contains("overflow")
            || msg.contains("exceeded")
    }

    // MARK: - Engine Initialization & Sampler-Change Rebuild

    private func ensureEngineReady(settings: RuntimeSettings) async throws {
        guard let url = modelURL else {
            throw LiteRTLEngineError.modelNotSelected
        }

        if modelIsSecurityScoped && !securityScopeActive {
            securityScopeActive = url.startAccessingSecurityScopedResource()
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw LiteRTLEngineError.modelFileMissing(url.path)
        }

        let targetSig = settings.engineSignature(forModelPath: url.path)
        if engine != nil && engineSignature == targetSig {
            return
        }

        // Rebuild Engine cleanly whenever sampler, backend, precision, or context size changes.
        await cancelActiveGeneration()
        activeConversation = nil
        activeSystemPrompt = nil
        engine = nil
        engineSignature = nil

        ExperimentalFlags.enableBenchmark = settings.showDiagnostics

        let backend: Backend
        let activation: ActivationDataType
        switch settings.backendOption {
        case .gpuFP32:
            backend = .gpu
            activation = .float32
        case .gpuFP16:
            backend = .gpu
            activation = .float16
        case .cpu:
            backend = .cpu()
            activation = .float32
        }

        let cachePath = FileManager.default.temporaryDirectory.path
        let config = try EngineConfig(
            modelPath: url.path,
            backend: backend,
            maxNumTokens: settings.maxNumTokens,
            cacheDir: cachePath,
            activationDataType: activation,
            speculativeDecodingConfig: SpeculativeDecodingConfig(mode: .off)
        )
        let newEngine = Engine(engineConfig: config)
        try await newEngine.initialize()
        self.engine = newEngine
        self.engineSignature = targetSig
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
