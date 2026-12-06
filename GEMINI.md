# GEMINI.md — LocalMCP

Standalone native iOS 18+ SwiftUI application running local `.litertlm` models (e.g. `gemma-4-E4B-it.litertlm`) via **LiteRT-LM (`0.20.1`)** and connecting to remote **Model Context Protocol (MCP)** servers over Streamable HTTP (POST + SSE) using **MCP Swift SDK (`0.12.1`)**.

## Session Memory & Reference Docs

- **Read [memory.md](./memory.md) before any non-trivial change** (private, gitignored — contains durable decisions, rationale, gotchas, and open threads).
- See [ARCHITECTURE.md](./ARCHITECTURE.md) for the SDK API audit (`LiteRTLM 0.20.1`, `MCP 0.12.1`) and host-managed agent-loop design.

## Security — Non-Negotiable

- Never commit secrets, bearer tokens, server URLs with credentials, or `.litertlm` / `.gguf` / `.bin` model files.
- Remote MCP credentials are stored in iOS Keychain (`MCPServerConfig.swift`), never in `UserDefaults`, logs, or docs.

## Build & Test

### iOS App Build Check
```bash
xcodebuild -project LocalMCP.xcodeproj -scheme LocalMCP -destination generic/platform=iOS CODE_SIGNING_ALLOWED=NO build
```

### Unit Tests (macOS SwiftPM Companion Package)
`LocalMCPTestsPackage` symlinks pure-Swift `Engine/` and `MCP/` files into `Sources/LocalMCPCore`:
```bash
swift test --package-path LocalMCPTestsPackage
```
Whenever you add a pure-Swift file under `LocalMCP/Engine/` or `LocalMCP/MCP/` that should be unit-tested, symlink it into `LocalMCPTestsPackage/Sources/LocalMCPCore/` and add tests in `LocalMCPTestsPackage/Tests/LocalMCPCoreTests/`.

`LocalMCP.xcodeproj` uses Xcode `fileSystemSynchronizedGroups`, so new `.swift` files under `LocalMCP/` are automatically included in the iOS target.

## Architecture (Where to Look)

- **App & Tabs:** [LocalMCP/LocalMCPApp.swift](./LocalMCP/LocalMCPApp.swift) (`ChatView`, `MCPServersView`, `ModelSettingsView`).
- **Engine & Agent Loop (`LocalMCP/Engine/`):**
  - `LiteRTLEngineManager.swift` — `LiteRTLM` engine lifecycle; default Gemma 4 config is `.gpu` + `.float32` (`ComputeBackendOption.gpuFP32`) to prevent digit/JSON corruption past 2k tokens. Tears down and recreates `Engine` when sampler/backend/token-limit settings change.
  - `AgentLoopController.swift` — host-managed multi-step tool loop (`tools: []` passed to `ConversationConfig` because `LiteRTLM 0.20.1` has no dynamic JSON-schema tool API).
  - `ModelLocator.swift` — scans `Documents/` + Files picker security-scoped bookmark + SHA-256.
  - `RuntimeSettings.swift` — backend, sampling presets (`strict` / `balanced` / `expressive`), context/step limits.
  - `LaTeXTextSanitizer.swift` — cleans Gemma-emitted LaTeX wrappers (`$\sqrt{...}$`, `$\text{...}$`, bare `$...$`) into plain Unicode/Markdown while preserving real math (`^`, `_`, `=`, etc.) and inline code spans.
- **MCP Layer (`LocalMCP/MCP/`):**
  - `MCPClientManager.swift`, `MCPServerConfig.swift`, `ToolProvider.swift`
  - `ToolSchemaFormatter.swift` — injects enabled tool schemas into the system prompt and estimates token cost.
  - `ToolCallParser.swift` — parses Gemma 4 native `<|tool_call>...<tool_call|>` and fenced ` ```tool_call ` / ` ```json ` blocks with malformed-JSON recovery.
  - `ResponseTruncator.swift` — truncates tool outputs to keep the 4k context lean.
- **UI (`LocalMCP/UI/`):**
  - `ChatView.swift` — chat stream, tool cards, approval sheet, diagnostics, copy button.
  - `MarkdownBlockView.swift` — block-level Markdown renderer (headings, fenced code blocks, lists, blockquotes, paragraphs) using `LaTeXTextSanitizer.clean` before `AttributedString(markdown:)`.
  - `ToolCallCardView.swift`, `ToolApprovalSheet.swift`, `MCPServersView.swift`, `ModelSettingsView.swift`.
