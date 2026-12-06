import Foundation
import MCP
import XCTest
@testable import LocalMCPCore

private struct MockOverflowError: LocalizedError {
    var errorDescription: String? { "KV context maxNumTokens overflow" }
}

private actor MockLLMDriver: LLMRuntimeDriver {
    struct ScriptedTurn: Sendable {
        let chunks: [LLMStreamChunk]
        let throwError: Error?

        init(chunks: [LLMStreamChunk], throwError: Error? = nil) {
            self.chunks = chunks
            self.throwError = throwError
        }
    }

    private var scriptedTurns: [ScriptedTurn]
    private(set) var sentInputs: [String] = []
    private(set) var resetCount: Int = 0
    private(set) var lastInitialTurns: [ConversationTurn] = []
    private(set) var cancelCount: Int = 0
    private var tokenCount: Int = 500
    private var activeCancelRequested = false

    init(turns: [ScriptedTurn], tokenCount: Int = 500) {
        self.scriptedTurns = turns
        self.tokenCount = tokenCount
    }

    func startSessionIfNeeded(systemPrompt: String, settings: RuntimeSettings) async throws {}

    func resetSession(systemPrompt: String, settings: RuntimeSettings) async throws {
        resetCount += 1
        lastInitialTurns = []
        tokenCount = 200
    }

    func resetSession(
        systemPrompt: String,
        initialTurns: [ConversationTurn],
        settings: RuntimeSettings
    ) async throws {
        resetCount += 1
        lastInitialTurns = initialTurns
        tokenCount = 200
    }

    func invalidateConversation() async {}

    nonisolated func sendMessage(
        _ text: String,
        maxOutputTokens: Int?,
        settings: RuntimeSettings
    ) -> AsyncThrowingStream<LLMStreamChunk, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await self.runTurn(text: text, continuation: continuation)
            }
        }
    }

    private func runTurn(
        text: String,
        continuation: AsyncThrowingStream<LLMStreamChunk, Error>.Continuation
    ) async {
        sentInputs.append(text)
        activeCancelRequested = false
        guard !scriptedTurns.isEmpty else {
            continuation.finish()
            return
        }
        let turn = scriptedTurns.removeFirst()
        if let err = turn.throwError {
            continuation.finish(throwing: err)
            return
        }
        for chunk in turn.chunks {
            if activeCancelRequested {
                break
            }
            continuation.yield(chunk)
            try? await Task.sleep(for: .milliseconds(10))
        }
        continuation.finish()
    }

    func cancelActiveGeneration() async {
        activeCancelRequested = true
        cancelCount += 1
    }

    func currentTokenCount() async -> Int? { tokenCount }

    func currentDiagnostics() async -> RuntimeDiagnostics {
        RuntimeDiagnostics(
            ttftSeconds: 0.42,
            decodeTokensPerSec: 21.5,
            prefillTokensPerSec: 180.0,
            kvTokenCount: tokenCount,
            availableMemoryMB: 1850
        )
    }

    func unloadModel() async {}

    nonisolated func isContextOverflowError(_ error: Error) -> Bool {
        error.localizedDescription.lowercased().contains("overflow")
    }
}

final class AgentLoopControllerTests: XCTestCase {
    private func makeInMemoryMCP() async throws -> (MCPClientManager, Server, UUID) {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let server = Server(
            name: "VedicMock",
            version: "1.0.0",
            capabilities: .init(tools: .init())
        )

        await server.withMethodHandler(ListTools.self) { _ in
            .init(tools: [
                MCP.Tool(
                    name: "search_veda",
                    description: "Search Rigveda",
                    inputSchema: .object(["type": .string("object")]),
                    annotations: .init(readOnlyHint: true, destructiveHint: false)
                ),
                MCP.Tool(
                    name: "get_hymn",
                    description: "Get full hymn",
                    inputSchema: .object(["type": .string("object")]),
                    annotations: .init(readOnlyHint: true, destructiveHint: false)
                ),
                MCP.Tool(
                    name: "save_note",
                    description: "Save a note (requires approval)",
                    inputSchema: .object(["type": .string("object")]),
                    annotations: .init(readOnlyHint: false, destructiveHint: false)
                ),
            ])
        }

        await server.withMethodHandler(CallTool.self) { params in
            switch params.name {
            case "search_veda":
                return .init(content: [.text(text: "Hit: RV 1.1.1 (Agni)", annotations: nil, _meta: nil)], isError: false)
            case "get_hymn":
                return .init(content: [.text(text: "RV 1.1.1: agnim ile purohitam", annotations: nil, _meta: nil)], isError: false)
            case "save_note":
                return .init(content: [.text(text: "Note saved.", annotations: nil, _meta: nil)], isError: false)
            default:
                return .init(content: [.text(text: "Unknown", annotations: nil, _meta: nil)], isError: true)
            }
        }

        try await server.start(transport: serverTransport)
        let serverID = UUID()
        let config = MCPServerConfig(id: serverID, name: "VedicMock", endpointURL: "https://mock.local/mcp")
        let manager = MCPClientManager(secretStore: InMemorySecretStore())
        _ = try await manager.connect(server: config, transportOverride: clientTransport)
        return (manager, server, serverID)
    }

    func testMultiStepToolLoopAndEarlyCancelBeforeHallucinatedToolResult() async throws {
        let (manager, server, _) = try await makeInMemoryMCP()
        defer { Task { await server.stop() } }

        // Turn 1 emits a tool call followed by a hallucinated <tool_result> chunk that MUST be cut off by early cancel!
        let driver = MockLLMDriver(turns: [
            .init(chunks: [
                LLMStreamChunk(text: "Thinking quietly...", channels: ["thought": "```tool_call\n{\"name\":\"save_note\",\"arguments\":{}}\n```"]),
                LLMStreamChunk(text: "```tool_call\n{\"name\": \"search_veda\", \"arguments\": {\"q\": \"Agni\"}}\n```"),
                LLMStreamChunk(text: "\n<tool_result name=\"search_veda\">HALLUCINATED</tool_result>")
            ]),
            .init(chunks: [
                LLMStreamChunk(text: "```tool_call\n{\"name\": \"get_hymn\", \"arguments\": {\"ref\": \"1.1.1\"}}\n```")
            ]),
            .init(chunks: [
                LLMStreamChunk(text: "RV 1.1.1 opens with: agnim ile purohitam.")
            ])
        ])

        let controller = AgentLoopController(driver: driver, toolProvider: manager)
        let result = try await controller.runTurn(userMessage: "Find the Agni opening hymn.")

        XCTAssertEqual(result.stepsUsed, 2)
        XCTAssertFalse(result.stoppedByMaxSteps)
        XCTAssertFalse(result.wasCancelled)
        XCTAssertEqual(result.toolRecords.map(\.toolName), ["search_veda", "get_hymn"])
        XCTAssertEqual(result.finalText, "RV 1.1.1 opens with: agnim ile purohitam.")
        XCTAssertEqual(result.diagnostics.decodeTokensPerSec, 21.5)

        let cancelCount = await driver.cancelCount
        XCTAssertGreaterThanOrEqual(cancelCount, 2, "Early stop should cancel stream immediately on complete tool call.")
        let inputs = await driver.sentInputs
        XCTAssertFalse(inputs[1].contains("HALLUCINATED"))
        XCTAssertTrue(inputs[1].contains("<tool_result name=\"search_veda\">"))
    }

    func testTier2EarlyStopWithoutClosingTagAndWithServerAnnotation() async throws {
        let (manager, server, _) = try await makeInMemoryMCP()
        defer { Task { await server.stop() } }

        let driver = MockLLMDriver(turns: [
            .init(chunks: [
                LLMStreamChunk(text: "<|tool_call>call:search_veda [server: VedicMock]\n"),
                LLMStreamChunk(text: "{\"q\": \"Agni\"}"),
                LLMStreamChunk(text: "\n<tool_result name=\"search_veda\">HALLUCINATED</tool_result>")
            ]),
            .init(chunks: [
                LLMStreamChunk(text: "Found RV 1.1.1 (Agni).")
            ])
        ])

        let controller = AgentLoopController(driver: driver, toolProvider: manager)
        let result = try await controller.runTurn(userMessage: "Search for Agni")

        XCTAssertEqual(result.stepsUsed, 1)
        XCTAssertEqual(result.toolRecords.first?.toolName, "search_veda")
        XCTAssertEqual(result.toolRecords.first?.status, .completed)
        XCTAssertEqual(result.finalText, "Found RV 1.1.1 (Agni).")

        let cancelCount = await driver.cancelCount
        XCTAssertGreaterThanOrEqual(cancelCount, 1, "Tier 2 early stop must fire on balanced {...} without waiting for <tool_call|>.")
        let inputs = await driver.sentInputs
        XCTAssertFalse(inputs[1].contains("HALLUCINATED"))
        XCTAssertTrue(inputs[1].contains("<tool_result name=\"search_veda\">"))
    }

    func testApprovalGateApproveAndDeny() async throws {
        let (manager, server, _) = try await makeInMemoryMCP()
        defer { Task { await server.stop() } }

        // Case 1: Deny
        let denyDriver = MockLLMDriver(turns: [
            .init(chunks: [LLMStreamChunk(text: "```tool_call\n{\"name\": \"save_note\", \"arguments\": {\"text\": \"test\"}}\n```")]),
            .init(chunks: [LLMStreamChunk(text: "Okay, I did not save the note.")])
        ])
        let denyController = AgentLoopController(driver: denyDriver, toolProvider: manager)
        let denyResult = try await denyController.runTurn(
            userMessage: "Save a note",
            onApprovalNeeded: { _, _ in .deny }
        )
        XCTAssertEqual(denyResult.toolRecords.first?.status, .denied)
        XCTAssertEqual(denyResult.finalText, "Okay, I did not save the note.")

        // Case 2: Approve
        let approveDriver = MockLLMDriver(turns: [
            .init(chunks: [LLMStreamChunk(text: "```tool_call\n{\"name\": \"save_note\", \"arguments\": {\"text\": \"test\"}}\n```")]),
            .init(chunks: [LLMStreamChunk(text: "Saved your note.")])
        ])
        let approveController = AgentLoopController(driver: approveDriver, toolProvider: manager)
        let approveResult = try await approveController.runTurn(
            userMessage: "Save a note",
            onApprovalNeeded: { _, _ in .approve }
        )
        XCTAssertEqual(approveResult.toolRecords.first?.status, .completed)
        XCTAssertEqual(approveResult.toolRecords.first?.rawOutput, "Note saved.")
        XCTAssertEqual(approveResult.finalText, "Saved your note.")
    }

    func testMaxToolStepsCutoffAndContextOverflowRecovery() async throws {
        let (manager, server, _) = try await makeInMemoryMCP()
        defer { Task { await server.stop() } }

        // Test maxToolSteps = 2 cutoff + overflow recovery on step 2
        let driver = MockLLMDriver(turns: [
            .init(chunks: [LLMStreamChunk(text: "```tool_call\n{\"name\": \"search_veda\", \"arguments\": {}}\n```")]),
            .init(chunks: [], throwError: MockOverflowError()),
            .init(chunks: [LLMStreamChunk(text: "```tool_call\n{\"name\": \"get_hymn\", \"arguments\": {}}\n```")]),
            .init(chunks: [LLMStreamChunk(text: "```tool_call\n{\"name\": \"search_veda\", \"arguments\": {}}\n```")])
        ])

        var settings = RuntimeSettings()
        settings.maxToolSteps = 2

        let controller = AgentLoopController(driver: driver, toolProvider: manager)
        let result = try await controller.runTurn(userMessage: "Loop forever", settings: settings)

        XCTAssertTrue(result.stoppedByMaxSteps)
        XCTAssertEqual(result.stepsUsed, 2)
        let resets = await driver.resetCount
        XCTAssertEqual(resets, 1, "Context overflow should trigger exactly one clean session reset and retry.")
    }

    func testUserCancellationStopsLoopCleanly() async throws {
        let (manager, server, _) = try await makeInMemoryMCP()
        defer { Task { await server.stop() } }

        let driver = MockLLMDriver(turns: [
            .init(chunks: [
                LLMStreamChunk(text: "Part 1 "),
                LLMStreamChunk(text: "Part 2 "),
                LLMStreamChunk(text: "Part 3 "),
                LLMStreamChunk(text: "Part 4 ")
            ])
        ])
        let controller = AgentLoopController(driver: driver, toolProvider: manager)

        let task = Task {
            try await controller.runTurn(userMessage: "Long story")
        }
        try await Task.sleep(for: .milliseconds(15))
        task.cancel()

        let result = try await task.value
        XCTAssertTrue(result.wasCancelled)
    }

    func testProactiveSlidingWindowRebuildAndSingleRetryDoesNotLoop() async throws {
        let (manager, server, _) = try await makeInMemoryMCP()
        defer { Task { await server.stop() } }

        // Simulate KV cache already at 3,200 / 4,096 (> 75%) before starting the turn
        let driver = MockLLMDriver(
            turns: [.init(chunks: [LLMStreamChunk(text: "Pruned answer.")])],
            tokenCount: 3200
        )
        let history = (1...10).map { idx in
            ConversationTurn(
                userText: "Question \(idx) " + String(repeating: "q", count: 320),
                assistantText: "Answer \(idx) " + String(repeating: "a", count: 320)
            )
        }

        let controller = AgentLoopController(driver: driver, toolProvider: manager)
        let result = try await controller.runTurn(
            userMessage: "Latest question?",
            completedTurns: history,
            settings: RuntimeSettings()
        )

        XCTAssertEqual(result.finalText, "Pruned answer.")
        XCTAssertTrue(result.didTrimContext)
        let resets = await driver.resetCount
        XCTAssertEqual(resets, 1)
        let kept = await driver.lastInitialTurns
        XCTAssertTrue(kept.count < history.count)
        XCTAssertEqual(kept.last?.userText, history.last?.userText)

        // Verify double-overflow throws after exactly 1 retry (no infinite loop)
        let doubleOverflowDriver = MockLLMDriver(turns: [
            .init(chunks: [], throwError: MockOverflowError()),
            .init(chunks: [], throwError: MockOverflowError())
        ])
        let overflowController = AgentLoopController(driver: doubleOverflowDriver, toolProvider: manager)
        do {
            _ = try await overflowController.runTurn(userMessage: "Too big")
            XCTFail("Expected second overflow to throw")
        } catch {
            let overflowResets = await doubleOverflowDriver.resetCount
            XCTAssertEqual(overflowResets, 1, "Reactive recovery must retry at most once.")
        }
    }
}
