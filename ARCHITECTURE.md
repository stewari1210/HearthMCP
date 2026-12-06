# HearthMCP — Architecture & SDK API Audit (Milestone 1)

Standalone native iOS 18+ SwiftUI application running local `.litertlm` models (e.g. `gemma-4-E4B-it.litertlm`) via **LiteRT-LM** and connecting to remote **Model Context Protocol (MCP)** servers over Streamable HTTP (POST + SSE).

---

## 1. Resolved Dependencies (Audited in `DerivedData/SourcePackages/checkouts`)

| Package | Repository | Resolved Version | Product Linked |
| :--- | :--- | :---: | :--- |
| **LiteRT-LM** | `https://github.com/google-ai-edge/LiteRT-LM.git` | **`0.20.1`** | `LiteRTLM` |
| **MCP Swift SDK** | `https://github.com/modelcontextprotocol/swift-sdk.git` | **`0.12.1`** | `MCP` |

Transitive packages: `EventSource` (`1.6.1`), `swift-log` (`1.17.2`), `swift-nio` (`2.105.3`), `swift-collections` (`1.7.7`), `swift-atomics` (`1.3.1`), `swift-system` (`1.9.0`).

---

## 2. Exact Audited SDK APIs

### A. `LiteRTLM 0.20.1` (`swift/{Config,Engine,Conversation,Message,Tool,ToolManager}.swift`)

- **Engine configuration (`Config.swift`):**
  ```swift
  public enum Backend: Equatable, Hashable, Sendable {
      case cpu(threadCount: Int? = nil)
      case gpu
  }
  public enum ActivationDataType: Int32, Equatable, Hashable, Sendable {
      case float32 = 0, float16 = 1, int16 = 2, int8 = 3
  }
  public struct EngineConfig: Hashable, Sendable {
      public init(
          modelPath: String,
          backend: Backend = .cpu(),
          visionBackend: Backend? = nil,
          audioBackend: Backend? = nil,
          maxNumTokens: Int? = nil,
          cacheDir: String? = nil,
          loraRank: Int? = nil,
          audioLoraRank: Int? = nil,
          activationDataType: ActivationDataType? = nil,
          speculativeDecodingConfig: SpeculativeDecodingConfig? = nil
      ) throws
  }
  ```
  - **Default for Gemma 4:** `backend: .gpu`, `activationDataType: .float32`, `maxNumTokens: 4096` (configurable `2048` / `4096` / `4608`), `cacheDir: FileManager.default.temporaryDirectory.path`.
- **Engine lifecycle (`Engine.swift`):**
  - `public actor Engine`
  - `let engine = Engine(engineConfig: config)`
  - `try await engine.initialize()`
  - `try await engine.createConversation(with: ConversationConfig?) -> Conversation`
  - **Sampler caching guardrail:** Tear down (`engine = nil`) and recreate `Engine` whenever `temperature`, `topP`, `topK`, `backend`, `activationDataType`, or `maxNumTokens` changes.
- **Conversation & Streaming (`Conversation.swift`, `Message.swift`):**
  - `SamplerConfig(topK: Int, topP: Float, temperature: Float, seed: Int = 0) throws`
  - `ThinkingConfig(enableThinking: Bool = true, thinkingTokenBudget: Int = -1)`
  - `ConversationConfig(systemMessage: Message? = nil, initialMessages: [Message] = [], tools: [Tool] = [], samplerConfig: SamplerConfig? = nil, ..., thinkingConfig: ThinkingConfig? = nil, automaticToolCalling: Bool = true, ...)`
  - **Streaming method (changed in `0.20.1`):**
    `conversation.sendMessageStream(_ message: Message, extraContext: [String: Any]? = nil, ..., maxOutputTokens: Int? = nil, thinkingConfig: ThinkingConfig? = nil, ...) -> AsyncThrowingStream<Message, Error>`
  - **Cancellation:** `try conversation.cancel()` (`litert_lm_conversation_cancel_process`).
  - **Diagnostics:** `try conversation.getTokenCount() -> Int` (live KV cache token count) and `try conversation.getBenchmarkInfo() -> BenchmarkInfo` (TTFT, prefill/decode tok/s when `ExperimentalFlags.enableBenchmark = true`).
  - **Text extraction:** `chunk.toString` (`Contents.toString`).

### B. `MCP 0.12.1` (`Sources/MCP/{Client/Client,Base/Transports/HTTPClientTransport,Server/Tools,Base/Value,Base/Transport}.swift`)

- **Client (`public actor Client`):**
  - `Client(name: String, version: String, capabilities: Capabilities = Capabilities(), configuration: Configuration = .default)` (`strict: false` default handles lenient servers cleanly).
  - `try await client.connect(transport: any Transport) -> Initialize.Result` (automatically sends `initialize` + `notifications/initialized` and updates `HTTPClientTransport.protocolVersion`).
  - `try await client.listTools(cursor: String? = nil) -> (tools: [MCP.Tool], nextCursor: String?)`
  - `try await client.callTool(name: String, arguments: [String: Value]? = nil, meta: Metadata? = nil) async throws -> (content: [MCP.Tool.Content], isError: Bool?)`
  - `await client.disconnect()`
- **Streamable HTTP Transport (`public actor HTTPClientTransport: Transport`):**
  ```swift
  public init(
      endpoint: URL,
      configuration: URLSessionConfiguration = .default,
      streaming: Bool = true,
      sseInitializationTimeout: TimeInterval = 10,
      protocolVersion: String = Version.latest, // "2025-11-25"
      authorizer: (any HTTPClientAuthorizer)? = nil,
      requestModifier: @escaping (URLRequest) -> URLRequest = { $0 },
      logger: Logger? = nil
  )
  ```
  - Implements MCP `2025-11-25` Streamable HTTP (POST JSON + POST SSE + optional GET SSE).
  - Already handles `405 Method Not Allowed` on GET SSE by cancelling `streamingTask` cleanly while keeping POST working (important for stateless Cloud Run / FastMCP servers).
  - Custom headers / Bearer tokens are injected via `requestModifier` using credentials retrieved from **iOS Keychain**.
- **Tool Schema & Content (`Tools.swift`, `Value.swift`):**
  - `MCP.Tool`: `name`, `title`, `description`, `inputSchema: Value`, `annotations: Tool.Annotations` (`readOnlyHint`, `destructiveHint`, `idempotentHint`, `openWorldHint`).
  - `MCP.Tool.Content`: `.text(text:annotations:_meta:)`, `.image(...)`, `.audio(...)`, `.resource(...)`, `.resourceLink(...)`.
  - Built-in `InMemoryTransport` + `Server` (or custom `actor MockTransport: Transport`) allows fast deterministic XCTests in Milestone 2.

---

## 3. Dynamic Tool-Calling Decision: Host-Managed `AgentLoopController`

**Finding from `LiteRTLM 0.20.1` audit (`Tool.swift`, `ToolManager.swift`):**
- `LiteRTLM`'s `Tool` protocol requires compile-time static types (`static var name`, `static var description`, `init()`, and `@ToolParam` Swift property wrappers reflected via `Mirror`). `ToolManager` keys its registry by `Tool.Type`.
- `LiteRTLM 0.20.1` does **not** expose a dynamic JSON-schema tool registration API.

**Decision:** Pass `tools: []` to `ConversationConfig` and implement a deterministic **host-managed agent loop (`AgentLoopController`)**:

1. **System Prompt Schema Injection (`ToolSchemaFormatter`):**
   - Serialize only user-enabled MCP tools (compact JSON schema + description + server namespace if duplicate names exist across servers) into the system prompt with explicit instructions for Gemma 4's native tool-call syntax (`<|tool_call>call:tool_name{...}<tool_call|>`) plus a fallback fenced JSON format (` ```tool_call\n{"name":..., "arguments":...}\n``` `).
   - Expose estimated prompt token cost (`ceil(chars / 4)`) per server/tool in the MCP Servers UI so users keep the 4k context lean.
2. **Streaming & Parsing (`ToolCallParser`):**
   - Stream chunks from `conversation.sendMessageStream(...)` with `ThinkingConfig(enableThinking: false)` by default.
   - Parse complete tool calls supporting:
     - Gemma 4 native syntax (`<|tool_call>call:name{key:"val"}<tool_call|>` including unquoted keys / `<|"|>` string delimiters).
     - Standard JSON inside `<|tool_call>...</tool_call|>` or fenced ` ```json ` / ` ```tool_call ` blocks.
     - Malformed JSON recovery (trailing commas, single-quoted strings, unescaped newlines).
3. **Approval & Execution Guardrails (`MCPClientManager` + `AgentLoopController`):**
   - Check `tool.annotations.readOnlyHint == true && tool.annotations.destructiveHint != true`:
     - If true and **Auto-run read-only tools** is enabled, dispatch immediately.
     - Otherwise pause the loop and present an interactive **Approve / Deny** sheet showing server, tool name, and formatted JSON arguments.
   - Enforce `maxToolSteps` (default `5`), per-tool timeout (`20s` via `withThrowingTaskGroup`), and response truncation (`ResponseTruncator`, default `1,500` chars with `[truncated — X of Y chars shown]`).
   - Feed the truncated result back as `<|tool_response>{"name": "...", "result": ...}</tool_response|>` and continue generating until the model produces a final assistant answer, is cancelled, or hits `maxToolSteps`.

---

## 4. Planned Module Layout & Dual-Target Testing

```text
LocalMCP/
├── LocalMCP.xcodeproj/           # Classic .pbxproj (iOS 18+, no hardcoded Team ID)
├── ARCHITECTURE.md               # This document
├── LocalMCP/
│   ├── Info.plist                # NSAllowsLocalNetworking + local network usage description
│   ├── LocalMCPApp.swift
│   ├── MCP/                      # Pure Swift (shared with macOS XCTest package)
│   │   ├── ToolProvider.swift    # Protocol abstraction (Remote MCP + future local Swift tools)
│   │   ├── MCPServerConfig.swift # Persisted configs + KeychainSecretStore
│   │   ├── MCPClientManager.swift
│   │   ├── ToolSchemaFormatter.swift
│   │   ├── ToolCallParser.swift
│   │   ├── ResponseTruncator.swift
│   │   └── NormalizedToolSchema.swift
│   ├── Engine/                   # LiteRT-LM & Apple FoundationModels engines
│   │   ├── ModelLocator.swift    # Documents/ scan + Files picker security-scoped bookmark + SHA-256
│   │   ├── LiteRTLEngineManager.swift
│   │   ├── RuntimeSettings.swift
│   │   ├── AgentLoopController.swift
│   │   ├── LaTeXTextSanitizer.swift
│   │   ├── MCPJSONSchemaConverter.swift
│   │   ├── DynamicMCPFoundationTool.swift
│   │   └── AppleFoundationModelManager.swift
│   ├── Assets.xcassets/          # Single-size 1024x1024 AppIcon + warm amber-gold AccentColor
│   └── UI/                       # SwiftUI views
│       ├── LocalMCPViewModel.swift
│       ├── ChatView.swift
│       ├── MarkdownBlockView.swift
│       ├── ToolCallCardView.swift
│       ├── ToolApprovalSheet.swift
│       ├── MCPServersView.swift
│       └── ModelSettingsView.swift
└── LocalMCPTestsPackage/         # Companion macOS SwiftPM package for fast `swift test` XCTests (Milestone 2)
```

---

## 5. Apple FoundationModels Integration (Audited in `iPhoneOS27.2.sdk`)

HearthMCP supports **Apple On-Device Foundation Model** (`FoundationModels`) as a selectable `InferenceProvider` (`.appleFoundationModel`) alongside `LiteRT-LM` (`.litertLM`). All `FoundationModels` imports and types are gated behind `#if canImport(FoundationModels)` and `@available(iOS 26.0, macOS 26.0, *)` so the project retains its iOS 18+ deployment target and `LocalMCPTestsPackage` (macOS 14+) compatibility.

### A. Audited `FoundationModels` APIs (`iPhoneOS27.2.sdk/System/Library/Frameworks/FoundationModels.framework`)

- **On-Device Model (`SystemLanguageModel`):**
  - `SystemLanguageModel.default` (exclusively on-device; `PrivateCloudComputeLanguageModel` is **never** referenced).
  - `availability: SystemLanguageModel.Availability` (`.available` or `.unavailable(.deviceNotEligible | .appleIntelligenceNotEnabled | .modelNotReady)`).
  - `contextSize: Int` (back-deployed to iOS 26.0; returns `4096` on iOS 26 and `_contextSize` on iOS 27+).
  - `supportedLanguages: Set<Locale.Language>`, `supportsLocale(_:) -> Bool`.
  - `tokenCount(for:) async throws -> Int` (`@available(iOS 26.4, ...)`).
- **Session & Streaming (`LanguageModelSession`):**
  - `LanguageModelSession(model: SystemLanguageModel = .default, tools: [any Tool] = [], instructions: String? = nil)`
  - `streamResponse(to prompt: String, options: GenerationOptions = GenerationOptions()) -> sending ResponseStream<String>`
  - `ResponseStream<String>.Snapshot` yields **cumulative** `content: String` (and `rawContent: GeneratedContent`, plus `transcriptEntries` / `usage` on iOS 27.0+). `SnapshotDeltaTracker` converts cumulative snapshots into incremental deltas for `ChatView`.
  - `isResponding: Bool` (requests are serialized inside `actor AppleFoundationModelManager` to prevent concurrent-request errors).
- **Native Dynamic Tool Bridge (`FoundationModels.Tool`, `DynamicGenerationSchema`, `GenerationSchema`):**
  - `DynamicMCPFoundationTool: FoundationModels.Tool` with `Arguments = GeneratedContent` and `Output = String`, `includesSchemaInInstructions = true`, and `@concurrent func call(arguments: GeneratedContent) async throws -> String`.
  - `NormalizedToolSchema` (pure Swift in `LocalMCP/MCP/`) normalizes JSON Schema `object` (`properties`, `required`), `string` (including `enum`), `integer`, `number`, `boolean`, `array` (`items`), `$defs` / `$ref`, and nullable `anyOf`/`oneOf`, with graceful fallback for unsupported keywords.
  - `MCPJSONSchemaConverter` compiles `NormalizedToolSchema` into `DynamicGenerationSchema` → `GenerationSchema(root:dependencies:)`.
- **Sampling (`GenerationOptions`):**
  - `GenerationOptions(samplingMode:temperature:maximumResponseTokens:)` (`sampling` is deprecated in favor of `samplingMode`, which is back-deployed to iOS 26.0).
  - `SamplingMode.greedy`, `.random(top:seed:)`, `.random(probabilityThreshold:seed:)`.
- **Error Mapping across iOS 26 & iOS 27 SDKs:**
  - **iOS 26 (`LanguageModelSession.GenerationError`, deprecated in iOS 27):** `exceededContextWindowSize`, `assetsUnavailable`, `guardrailViolation`, `unsupportedGuide`, `unsupportedLanguageOrLocale`, `decodingFailure`, `rateLimited`, `concurrentRequests`, `refusal`.
  - **iOS 27+ (`LanguageModelError`, `SystemLanguageModel.Error`, `LanguageModelSession.Error`):** `contextSizeExceeded`, `rateLimited`, `guardrailViolation`, `refusal`, `unsupportedCapability`, `unsupportedTranscriptContent`, `unsupportedGenerationGuide`, `unsupportedLanguageOrLocale`, `timeout`, `SystemLanguageModel.Error.assetsUnavailable`, `LanguageModelSession.Error.concurrentRequests`, `transcriptMutationWhileResponding`.
  - **Tool wrapper (`LanguageModelSession.ToolCallError`):** Unwraps `underlyingError` into user-friendly diagnostics.

### B. Dual-Provider Lifecycle & UI
- **Memory handoff:** Switching `RuntimeSettings.selectedProvider` to `.appleFoundationModel` immediately calls `LiteRTLEngineManager.unloadModel()` to release the ~1.2 GB Metal footprint.
- **Session invalidation:** Toggling MCP servers or individual tools invalidates both `LiteRTLEngineManager` conversations and `AppleFoundationModelManager` sessions; `MCPServersView` displays an advisory when >5 tools are enabled under Apple Intelligence.
- **UI & Theme:** Warm amber-gold `AccentColor` (`#E8A038` / `#F2B04C` dark) paired with a `1024×1024` opaque sRGB `AppIcon`, clean nav-bar provider menu pill (`formatModelDisplayName`), capsule input bar, hanging-indent Markdown lists, and hairline-bordered `ToolCallCardView`s.
