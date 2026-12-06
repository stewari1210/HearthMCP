# HearthMCP

**HearthMCP** is a standalone native iOS 18+ SwiftUI application that runs on-device language models and connects them to remote **Model Context Protocol (MCP)** servers over Streamable HTTP (POST + SSE).

## Why HearthMCP?

- **True phone-only on-device inference:** Everything runs directly on your iPhone — no desktop Ollama proxy, no cloud LLM API keys, and no paid $99 Apple Developer account or `increased-memory-limit` entitlement required.
- **Built for iOS sandboxing:** Because iOS apps cannot spawn arbitrary local subprocesses (`stdio`), HearthMCP connects to remote MCP servers over **Streamable HTTP** (LAN, Tailscale, or public HTTPS).

## Features

- **Dual On-Device Inference Providers**
  - **LiteRT-LM (`0.20.1`)**: Run local `.litertlm` models (such as Gemma 4) via GPU (FP32 default) or CPU, with configurable context window (`2048` / `4096` / `4608` tokens), sampling presets (`Strict`, `Balanced`, `Expressive`), and SHA-256 file verification.
  - **Apple On-Device Foundation Model (`FoundationModels`)**: Optional iOS 26+ on-device `SystemLanguageModel.default` integration with zero extra RAM footprint and native dynamic tool bridging.
- **Remote MCP Client (`MCP 0.12.1`)**
  - Connects to remote Streamable HTTP MCP servers (`https://your-mcp-server.example.com/mcp`) over LAN, Tailscale, or public HTTPS.
  - Stores Bearer tokens securely in the iOS Keychain and supports custom HTTP headers.
  - Per-server and per-tool enable/disable toggles with live system-prompt token budget estimation.
- **Sustainable Sliding-Window Context Management**
  - Deterministically prunes historical tool outputs and older turns once projected usage exceeds 75% of the active context window (4,096 tokens for LiteRT-LM or 8,192 tokens for Apple Intelligence), keeping compact `(user, assistant)` pairs without expensive LLM summarization passes.
  - Automatically performs a single-retry recovery if a context-overflow error still occurs mid-turn, and shows a quiet indicator in the chat thread when earlier messages are trimmed.
- **Host-Managed Agent Loop & Guardrails**
  - Interactive **Approve / Deny** sheet for tools without `readOnlyHint = true` or marked `destructiveHint = true`.
  - Configurable max tool steps, per-tool execution timeouts, and response truncation to keep the context window lean.
  - Streaming Markdown rendering with code block copy support and LaTeX-to-Unicode prose cleanup.

## Downloading Models (`.litertlm`)

All models below are ungated (Apache 2.0) and run locally on-device:

| Model | Size | Download | Filename |
| --- | --- | --- | --- |
| **Gemma 4 E4B** (Recommended) | ~3.66 GB | [litert-community/gemma-4-E4B-it-litert-lm](https://huggingface.co/litert-community/gemma-4-E4B-it-litert-lm) | `gemma-4-E4B-it.litertlm` |
| **Gemma 4 E2B** (Lighter / Faster) | ~2.58 GB | [litert-community/gemma-4-E2B-it-litert-lm](https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm) | `gemma-4-E2B-it.litertlm` |
| **Apple Intelligence** | 0 GB (Built into iOS 26+) | Built-in (`SystemLanguageModel.default`) | — |

## Screenshots

<!-- Add screenshots under screenshots/ and link them here -->
*Screenshots coming soon in `screenshots/`.*

## Requirements

- Xcode 16+ (Xcode 26+ SDK for `FoundationModels` support)
- iOS 18.0+ device (physical device recommended for on-device `.litertlm` GPU inference)
- Swift 5.0 / macOS 14+ (for running the companion unit test package)

## Getting Started (Free Personal Team Apple ID)

You do **not** need a paid $99 Apple Developer account to sideload HearthMCP onto your own iPhone:

1. Clone the repository and open `LocalMCP.xcodeproj` in Xcode (the project file keeps its internal `LocalMCP.xcodeproj` name for Xcode/SwiftPM compatibility while building the **HearthMCP** app).
2. Select the **`HearthMCP`** scheme, open **Signing & Capabilities**, choose your **Personal Team** (free Apple ID), and change **Bundle Identifier** to something unique (e.g. `com.yourname.hearthmcp`).
3. Connect your iPhone via USB/Wi-Fi and build & run (`⌘R`).
4. On your iPhone, trust your developer profile under **Settings → General → VPN & Device Management** before launching the app. *(Note: free Personal Team profiles expire every 7 days — simply re-run from Xcode to refresh.)*
5. Add a `.litertlm` model via Finder File Sharing (`On My iPhone → HearthMCP`) or the in-app Files picker, or select **Apple Intelligence** on supported iOS 26+ devices.
6. In the **MCP Servers** tab, tap **+** to add a Streamable HTTP MCP endpoint, test the connection, and enable the tools you want to expose.

## Build & Test

### iOS App (Unsigned CLI Build Check)

```bash
xcodebuild -project LocalMCP.xcodeproj -scheme HearthMCP -destination generic/platform=iOS CODE_SIGNING_ALLOWED=NO build
```

### Unit Tests (macOS SwiftPM Companion Package)

Pure-Swift modules (`Engine/` and `MCP/`) are symlinked into `LocalMCPTestsPackage` for fast local testing:

```bash
swift test --package-path LocalMCPTestsPackage
```

## Architecture

See [ARCHITECTURE.md](./ARCHITECTURE.md) for the audited SDK APIs (`LiteRTLM 0.20.1`, `MCP 0.12.1`, and `FoundationModels`), the host-managed `AgentLoopController` design, and the module layout.

## License

MIT — see [LICENSE](./LICENSE).
