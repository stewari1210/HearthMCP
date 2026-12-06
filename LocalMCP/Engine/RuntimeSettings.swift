import Foundation

/// Selectable on-device inference provider.
public enum InferenceProvider: String, CaseIterable, Identifiable, Codable, Sendable {
    case litertLM
    case appleFoundationModel

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .litertLM:             return "Local Model (.litertlm)"
        case .appleFoundationModel: return "Apple Intelligence (On-Device)"
        }
    }

    public var shortTitle: String {
        switch self {
        case .litertLM:             return "Local Model"
        case .appleFoundationModel: return "Apple Intelligence"
        }
    }
}

/// Compute backend + activation precision options for LiteRT-LM.
public enum ComputeBackendOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case gpuFP32
    case gpuFP16
    case cpu

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .gpuFP32: return "GPU (FP32) — Recommended"
        case .gpuFP16: return "GPU (FP16)"
        case .cpu:     return "CPU"
        }
    }

    public var subtitle: String {
        switch self {
        case .gpuFP32: return "Best precision for tool-call JSON and IDs"
        case .gpuFP16: return "Faster, but may corrupt digits/JSON past 2k tokens"
        case .cpu:     return "Fallback CPU execution"
        }
    }
}

/// Sampling presets for tool-calling reliability vs. creativity.
public enum SamplingPreset: String, CaseIterable, Identifiable, Sendable {
    case strict
    case balanced
    case expressive

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .strict:     return "Strict (Greedy)"
        case .balanced:   return "Balanced"
        case .expressive: return "Expressive"
        }
    }

    public var temperature: Double {
        switch self {
        case .strict:     return 0.0
        case .balanced:   return 0.3
        case .expressive: return 0.8
        }
    }

    public var topP: Double {
        switch self {
        case .strict:     return 1.0
        case .balanced:   return 0.95
        case .expressive: return 0.95
        }
    }

    public var topK: Int {
        switch self {
        case .strict:     return 1
        case .balanced:   return 40
        case .expressive: return 64
        }
    }
}

/// Signature of engine/sampler parameters that require tearing down and recreating the LiteRT-LM `Engine`.
public struct EngineRebuildSignature: Equatable, Hashable, Sendable {
    public let modelPath: String
    public let backendOption: ComputeBackendOption
    public let maxNumTokens: Int
    public let temperature: Double
    public let topP: Double
    public let topK: Int

    public init(
        modelPath: String,
        backendOption: ComputeBackendOption,
        maxNumTokens: Int,
        temperature: Double,
        topP: Double,
        topK: Int
    ) {
        self.modelPath = modelPath
        self.backendOption = backendOption
        self.maxNumTokens = maxNumTokens
        self.temperature = (temperature * 1000).rounded() / 1000
        self.topP = (topP * 1000).rounded() / 1000
        self.topK = topK
    }
}

/// Runtime settings controlling LiteRT-LM engine configuration and agent tool-loop guardrails.
public struct RuntimeSettings: Codable, Equatable, Sendable {
    public static let allowedContextSizes = [2048, 4096, 4608]

    public var selectedProvider: InferenceProvider = .litertLM
    public var backendOption: ComputeBackendOption = .gpuFP32
    public var maxNumTokens: Int = 4096
    public var maxOutputTokens: Int = 1024
    public var temperature: Double = 0.0
    public var topP: Double = 1.0
    public var topK: Int = 1
    public var enableThinking: Bool = false
    public var maxToolSteps: Int = 5
    public var maxToolResultChars: Int = 1500
    public var toolTimeoutSeconds: TimeInterval = 20
    public var autoRunReadOnlyTools: Bool = true
    public var showDiagnostics: Bool = false

    public init(
        selectedProvider: InferenceProvider = .litertLM,
        backendOption: ComputeBackendOption = .gpuFP32,
        maxNumTokens: Int = 4096,
        maxOutputTokens: Int = 1024,
        temperature: Double = 0.0,
        topP: Double = 1.0,
        topK: Int = 1,
        enableThinking: Bool = false,
        maxToolSteps: Int = 5,
        maxToolResultChars: Int = 1500,
        toolTimeoutSeconds: TimeInterval = 20,
        autoRunReadOnlyTools: Bool = true,
        showDiagnostics: Bool = false
    ) {
        self.selectedProvider = selectedProvider
        self.backendOption = backendOption
        self.maxNumTokens = maxNumTokens
        self.maxOutputTokens = maxOutputTokens
        self.temperature = temperature
        self.topP = topP
        self.topK = topK
        self.enableThinking = enableThinking
        self.maxToolSteps = maxToolSteps
        self.maxToolResultChars = maxToolResultChars
        self.toolTimeoutSeconds = toolTimeoutSeconds
        self.autoRunReadOnlyTools = autoRunReadOnlyTools
        self.showDiagnostics = showDiagnostics
    }

    private enum CodingKeys: String, CodingKey {
        case selectedProvider
        case backendOption
        case maxNumTokens
        case maxOutputTokens
        case temperature
        case topP
        case topK
        case enableThinking
        case maxToolSteps
        case maxToolResultChars
        case toolTimeoutSeconds
        case autoRunReadOnlyTools
        case showDiagnostics
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = RuntimeSettings()
        self.selectedProvider = try container.decodeIfPresent(InferenceProvider.self, forKey: .selectedProvider) ?? defaults.selectedProvider
        self.backendOption = try container.decodeIfPresent(ComputeBackendOption.self, forKey: .backendOption) ?? defaults.backendOption
        self.maxNumTokens = try container.decodeIfPresent(Int.self, forKey: .maxNumTokens) ?? defaults.maxNumTokens
        self.maxOutputTokens = try container.decodeIfPresent(Int.self, forKey: .maxOutputTokens) ?? defaults.maxOutputTokens
        self.temperature = try container.decodeIfPresent(Double.self, forKey: .temperature) ?? defaults.temperature
        self.topP = try container.decodeIfPresent(Double.self, forKey: .topP) ?? defaults.topP
        self.topK = try container.decodeIfPresent(Int.self, forKey: .topK) ?? defaults.topK
        self.enableThinking = try container.decodeIfPresent(Bool.self, forKey: .enableThinking) ?? defaults.enableThinking
        self.maxToolSteps = try container.decodeIfPresent(Int.self, forKey: .maxToolSteps) ?? defaults.maxToolSteps
        self.maxToolResultChars = try container.decodeIfPresent(Int.self, forKey: .maxToolResultChars) ?? defaults.maxToolResultChars
        self.toolTimeoutSeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .toolTimeoutSeconds) ?? defaults.toolTimeoutSeconds
        self.autoRunReadOnlyTools = try container.decodeIfPresent(Bool.self, forKey: .autoRunReadOnlyTools) ?? defaults.autoRunReadOnlyTools
        self.showDiagnostics = try container.decodeIfPresent(Bool.self, forKey: .showDiagnostics) ?? defaults.showDiagnostics
    }

    public func engineSignature(forModelPath modelPath: String) -> EngineRebuildSignature {
        EngineRebuildSignature(
            modelPath: modelPath,
            backendOption: backendOption,
            maxNumTokens: maxNumTokens,
            temperature: temperature,
            topP: topP,
            topK: topK
        )
    }

    public var activePreset: SamplingPreset? {
        SamplingPreset.allCases.first {
            abs(temperature - $0.temperature) < 0.001
                && abs(topP - $0.topP) < 0.001
                && topK == $0.topK
        }
    }
}

/// Optional runtime diagnostics captured after generation.
public struct RuntimeDiagnostics: Equatable, Sendable {
    public var ttftSeconds: Double?
    public var totalDurationSeconds: Double?
    public var decodeTokensPerSec: Double?
    public var prefillTokensPerSec: Double?
    public var kvTokenCount: Int?
    public var contextSize: Int?
    public var availableMemoryMB: Double?

    public init(
        ttftSeconds: Double? = nil,
        totalDurationSeconds: Double? = nil,
        decodeTokensPerSec: Double? = nil,
        prefillTokensPerSec: Double? = nil,
        kvTokenCount: Int? = nil,
        contextSize: Int? = nil,
        availableMemoryMB: Double? = nil
    ) {
        self.ttftSeconds = ttftSeconds
        self.totalDurationSeconds = totalDurationSeconds
        self.decodeTokensPerSec = decodeTokensPerSec
        self.prefillTokensPerSec = prefillTokensPerSec
        self.kvTokenCount = kvTokenCount
        self.contextSize = contextSize
        self.availableMemoryMB = availableMemoryMB
    }
}

/// A single streamed chunk emitted by an `LLMRuntimeDriver`.
public struct LLMStreamChunk: Equatable, Sendable {
    public let text: String
    public let channels: [String: String]

    public init(text: String, channels: [String: String] = [:]) {
        self.text = text
        self.channels = channels
    }
}

/// Abstraction over `LiteRTLEngineManager` so `AgentLoopController` is unit-testable with a mock LLM.
public protocol LLMRuntimeDriver: Sendable {
    func startSessionIfNeeded(systemPrompt: String, settings: RuntimeSettings) async throws
    func resetSession(systemPrompt: String, settings: RuntimeSettings) async throws
    func resetSession(
        systemPrompt: String,
        initialTurns: [ConversationTurn],
        settings: RuntimeSettings
    ) async throws
    func invalidateConversation() async
    func sendMessage(
        _ text: String,
        maxOutputTokens: Int?,
        settings: RuntimeSettings
    ) -> AsyncThrowingStream<LLMStreamChunk, Error>
    func cancelActiveGeneration() async
    func currentTokenCount() async -> Int?
    func currentDiagnostics() async -> RuntimeDiagnostics
    func unloadModel() async
    nonisolated func isContextOverflowError(_ error: Error) -> Bool
}

public extension LLMRuntimeDriver {
    func resetSession(
        systemPrompt: String,
        initialTurns: [ConversationTurn],
        settings: RuntimeSettings
    ) async throws {
        try await resetSession(systemPrompt: systemPrompt, settings: settings)
    }
}
