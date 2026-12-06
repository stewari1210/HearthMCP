import Foundation
import MCP
import XCTest
@testable import LocalMCPCore

final class ToolCallParserTests: XCTestCase {
    private let parser = ToolCallParser()

    func testTier1FencedToolCallJSON() {
        let output = """
        Let me look up that verse for you.
        ```tool_call
        {"name": "search_veda", "arguments": {"query": "Indra", "limit": 5}}
        ```
        """
        let calls = parser.parse(output)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].tier, .fencedJSON)
        XCTAssertEqual(calls[0].name, "search_veda")
        XCTAssertEqual(calls[0].arguments["query"], .string("Indra"))
        XCTAssertEqual(calls[0].arguments["limit"], .int(5))

        let stripped = parser.stripToolCallMarkup(from: output)
        XCTAssertEqual(stripped, "Let me look up that verse for you.")
    }

    func testTier1MalformedJSONRecovery() {
        let output = """
        ```tool_call
        {
          name: 'get_haplogroup_mutations',
          arguments: {
            'haplogroup': “R-FT361710”,
            include_private: true,
          },
        }
        ```
        """
        let calls = parser.parse(output)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].tier, .fencedJSON)
        XCTAssertEqual(calls[0].name, "get_haplogroup_mutations")
        XCTAssertEqual(calls[0].arguments["haplogroup"], .string("R-FT361710"))
        XCTAssertEqual(calls[0].arguments["include_private"], .bool(true))
    }

    func testTier1NormalizesAccidentalServerAnnotationInName() {
        let output = """
        ```tool_call
        {"name": "search_docs [server: DocsServer] ", "arguments": {"query": "swift"}}
        ```
        """
        let calls = parser.parse(output)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].tier, .fencedJSON)
        XCTAssertEqual(calls[0].name, "search_docs")
        XCTAssertEqual(calls[0].arguments["query"], .string("swift"))
    }

    func testTier2Gemma4NativeFallback() {
        let output = #"""
        <|tool_call>call:search_docs{query:<|"|>SwiftUI streaming architecture<|"|>, max_results:3, strict:true}<tool_call|>
        """#
        let calls = parser.parse(output)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].tier, .gemma4Native)
        XCTAssertEqual(calls[0].name, "search_docs")
        XCTAssertEqual(calls[0].arguments["query"], .string("SwiftUI streaming architecture"))
        XCTAssertEqual(calls[0].arguments["max_results"], .int(3))
        XCTAssertEqual(calls[0].arguments["strict"], .bool(true))
    }

    func testTier2BareGemma4CallSyntaxWithNestedObject() {
        let output = #"""
        call:resolve_snp{snp:<|"|>FT361710<|"|>, options:{build:<|"|>hg38<|"|>}}
        """#
        let calls = parser.parse(output)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].tier, .gemma4Native)
        XCTAssertEqual(calls[0].name, "resolve_snp")
        XCTAssertEqual(calls[0].arguments["snp"], .string("FT361710"))
        XCTAssertEqual(calls[0].arguments["options"], .object(["build": .string("hg38")]))
    }

    func testTier2Gemma4WithServerAnnotationNewlineAndOmittedClosingTag() {
        let searchOutput = "<|tool_call>call:search_docs [server: DocsServer]\n{\"query\": \"concurrency\"}"
        let searchCalls = parser.parse(searchOutput)
        XCTAssertEqual(searchCalls.count, 1)
        XCTAssertEqual(searchCalls[0].tier, .gemma4Native)
        XCTAssertEqual(searchCalls[0].name, "search_docs")
        XCTAssertEqual(searchCalls[0].arguments["query"], .string("concurrency"))
        XCTAssertEqual(parser.stripToolCallMarkup(from: searchOutput), "")

        let kbOutput = "<|tool_call>call:query_kb [server: DocsServer]\n{\"entity\": \"SwiftPM\"}"
        let kbCalls = parser.parse(kbOutput)
        XCTAssertEqual(kbCalls.count, 1)
        XCTAssertEqual(kbCalls[0].tier, .gemma4Native)
        XCTAssertEqual(kbCalls[0].name, "query_kb")
        XCTAssertEqual(kbCalls[0].arguments["entity"], .string("SwiftPM"))
        XCTAssertEqual(parser.stripToolCallMarkup(from: kbOutput), "")
    }

    func testTier2BareCallWithNewlineGemmaQuotesAndUnquotedKeys() {
        let output = #"""
        call:search_docs [server: DocsServer]
        {query: <|"|>concurrency<|"|>}
        """#
        let calls = parser.parse(output)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].tier, .gemma4Native)
        XCTAssertEqual(calls[0].name, "search_docs")
        XCTAssertEqual(calls[0].arguments["query"], .string("concurrency"))
    }

    func testChannelHygieneIgnoresThoughtChannel() {
        let channels = [
            "thought": """
            Maybe I should call:
            ```tool_call
            {"name": "dangerous_tool", "arguments": {"confirm": true}}
            ```
            """
        ]
        let finalAnswer = parser.extractFinalAnswerText(
            contentText: "I can answer this directly without calling any tools.",
            channels: channels
        )
        let calls = parser.parse(finalAnswer)
        XCTAssertTrue(calls.isEmpty, "ToolCallParser must never execute tool calls found only in channels[\"thought\"].")
    }
}

final class ToolSchemaFormatterAndTruncatorTests: XCTestCase {
    func testSchemaFormatterFiltersDisabledToolsOmitsInlineServerAndIncludesExample() {
        let serverID = UUID()
        let enabledTool = DiscoveredTool(
            serverID: serverID,
            serverName: "DocsMCP",
            tool: MCP.Tool(
                name: "search_docs",
                description: "Search documentation",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "query": .object(["type": .string("string")])
                    ])
                ])
            ),
            isEnabled: true
        )
        let disabledTool = DiscoveredTool(
            serverID: serverID,
            serverName: "DocsMCP",
            tool: MCP.Tool(
                name: "unused_tool",
                description: "Should be excluded",
                inputSchema: .object(["type": .string("object")])
            ),
            isEnabled: false
        )

        let formatter = ToolSchemaFormatter()
        let prompt = formatter.formatSystemPrompt(tools: [enabledTool, disabledTool])

        XCTAssertTrue(prompt.contains("```tool_call"))
        XCTAssertTrue(prompt.contains("<tool_result name=\"...\">...</tool_result>"))
        XCTAssertTrue(prompt.contains("### search_docs"))
        XCTAssertFalse(prompt.contains("[server:"), "Formatter must never emit inline [server: ...] next to tool names.")
        XCTAssertFalse(prompt.contains("## Server:"), "Single-server prompt should omit server grouping headers.")
        XCTAssertTrue(prompt.contains(#"{"name": "search_docs", "arguments": {"query": "..."}}"#))
        XCTAssertFalse(prompt.contains("unused_tool"))
        XCTAssertGreaterThan(formatter.estimateTokens(for: [enabledTool, disabledTool]), 50)
    }

    func testSchemaFormatterGroupsMultipleServersUnderSeparateHeaders() {
        let serverA = UUID()
        let serverB = UUID()
        let toolA = DiscoveredTool(
            serverID: serverA,
            serverName: "DocsServer",
            tool: MCP.Tool(
                name: "search_docs",
                description: "Search docs",
                inputSchema: .object(["type": .string("object")])
            ),
            isEnabled: true
        )
        let toolB = DiscoveredTool(
            serverID: serverB,
            serverName: "Weather",
            tool: MCP.Tool(
                name: "get_weather",
                description: "Lookup weather forecast",
                inputSchema: .object(["type": .string("object")])
            ),
            isEnabled: true
        )

        let formatter = ToolSchemaFormatter()
        let prompt = formatter.formatSystemPrompt(tools: [toolA, toolB])

        XCTAssertFalse(prompt.contains("[server:"))
        XCTAssertTrue(prompt.contains("## Server: DocsServer"))
        XCTAssertTrue(prompt.contains("## Server: Weather"))
        XCTAssertTrue(prompt.contains("### search_docs"))
        XCTAssertTrue(prompt.contains("### get_weather"))
    }

    func testResponseTruncatorUnderAndOverLimit() {
        let truncator = ResponseTruncator()

        let short = "Short response."
        let shortRes = truncator.truncate(short, maxChars: 1500)
        XCTAssertFalse(shortRes.wasTruncated)
        XCTAssertEqual(shortRes.text, short)

        let long = String(repeating: "word ", count: 500) // 2500 chars
        let longRes = truncator.truncate(long, maxChars: 1500)
        XCTAssertTrue(longRes.wasTruncated)
        XCTAssertEqual(longRes.originalCount, 2500)
        XCTAssertLessThanOrEqual(longRes.text.count, 1500)
        XCTAssertTrue(longRes.text.contains("[truncated —"))
        XCTAssertTrue(longRes.text.contains("of 2500 chars shown]"))

        let wrapped = truncator.formatToolResultMessage(
            toolName: "search_docs",
            rawOutput: long,
            isError: false,
            maxChars: 1500
        )
        XCTAssertTrue(wrapped.formatted.hasPrefix("<tool_result name=\"search_docs\">"))
        XCTAssertTrue(wrapped.formatted.hasSuffix("</tool_result>"))
    }
}

final class MCPClientManagerTests: XCTestCase {
    func testInMemoryMCPDiscoverySafetyCallTruncationTimeoutAndHeaders() async throws {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()

        let server = Server(
            name: "MockMCPServer",
            version: "1.0.0",
            capabilities: .init(tools: .init())
        )

        await server.withMethodHandler(ListTools.self) { _ in
            let readOnlyTool = MCP.Tool(
                name: "fetch_article",
                description: "Fetch a documentation article",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object(["ref": .object(["type": .string("string")])])
                ]),
                annotations: .init(readOnlyHint: true, destructiveHint: false)
            )
            let destructiveTool = MCP.Tool(
                name: "delete_note",
                description: "Delete a saved note",
                inputSchema: .object(["type": .string("object")]),
                annotations: .init(readOnlyHint: false, destructiveHint: true)
            )
            let slowTool = MCP.Tool(
                name: "slow_tool",
                description: "Sleeps past timeout",
                inputSchema: .object(["type": .string("object")]),
                annotations: .init(readOnlyHint: true)
            )
            let unmarkedTool = MCP.Tool(
                name: "unmarked_tool",
                description: "No annotations",
                inputSchema: .object(["type": .string("object")])
            )
            return .init(tools: [readOnlyTool, destructiveTool, slowTool, unmarkedTool])
        }

        await server.withMethodHandler(CallTool.self) { params in
            switch params.name {
            case "fetch_article":
                let ref = params.arguments?["ref"]?.stringValue ?? "unknown"
                let bigBody = "Article \(ref): " + String(repeating: "lorem ipsum dolor sit amet ", count: 120)
                return .init(content: [.text(bigBody)], isError: false)
            case "slow_tool":
                try await Task.sleep(for: .seconds(2))
                return .init(content: [.text("finished late")], isError: false)
            default:
                return .init(content: [.text("unknown tool")], isError: true)
            }
        }

        try await server.start(transport: serverTransport)

        let serverID = UUID()
        let secretStore = InMemorySecretStore()
        try secretStore.saveSecret("secret-bearer-123", forAccount: serverID.uuidString)

        let config = MCPServerConfig(
            id: serverID,
            name: "MockServer",
            endpointURL: "https://your-mcp-server.example.com/mcp",
            customHeaders: ["X-Custom-Client": "HearthMCP-iOS"],
            hasBearerToken: true
        )

        let manager = MCPClientManager(secretStore: secretStore)

        // 1. Verify Keychain-backed requestModifier header injection
        let modifier = manager.makeRequestModifier(for: config)
        let baseRequest = URLRequest(url: config.url!)
        let signedRequest = modifier(baseRequest)
        XCTAssertEqual(signedRequest.value(forHTTPHeaderField: "Authorization"), "Bearer secret-bearer-123")
        XCTAssertEqual(signedRequest.value(forHTTPHeaderField: "X-Custom-Client"), "HearthMCP-iOS")

        // 2. Connect & listTools() over InMemoryTransport
        let connResult = await manager.testConnection(server: config, transportOverride: clientTransport)
        XCTAssertTrue(connResult.succeeded, "Connection failed: \(connResult.errorMessage ?? "")")
        XCTAssertEqual(connResult.tools.count, 4)

        // 3. Verify readOnlyHint / destructiveHint / missing-annotation classification
        let byName = Dictionary(uniqueKeysWithValues: connResult.tools.map { ($0.name, $0) })
        XCTAssertEqual(byName["fetch_article"]?.safety, .readOnly)
        XCTAssertEqual(byName["delete_note"]?.safety, .destructive)
        if case .requiresApproval = byName["unmarked_tool"]?.safety {
            // Expected
        } else {
            XCTFail("Expected unmarked_tool to require approval")
        }

        // 4. Verify callTool() + ResponseTruncator
        let execResult = try await manager.executeTool(
            name: "fetch_article",
            serverID: serverID,
            arguments: ["ref": .string("1.1.1")],
            timeoutSeconds: 5,
            maxResultChars: 1500
        )
        XCTAssertFalse(execResult.isError)
        XCTAssertTrue(execResult.rawText.contains("Article 1.1.1:"))
        XCTAssertTrue(execResult.wasTruncated)
        XCTAssertLessThanOrEqual(execResult.truncatedText.count, 1500)

        // 5. Verify per-tool timeout enforcement
        do {
            _ = try await manager.executeTool(
                name: "slow_tool",
                serverID: serverID,
                arguments: [:],
                timeoutSeconds: 0.25,
                maxResultChars: 1500
            )
            XCTFail("Expected timeout error")
        } catch let error as MCPClientError {
            if case .toolTimeout(let name, _) = error {
                XCTAssertEqual(name, "slow_tool")
            } else {
                XCTFail("Unexpected MCPClientError: \(error)")
            }
        }

        await manager.disconnectAll()
        await server.stop()
    }
}
