import Foundation
import MCP
import XCTest
@testable import LocalMCPCore

final class AppleFoundationModelsBridgeTests: XCTestCase {

    // MARK: - 1. JSON Schema Normalization

    func testNormalizedSchemaObjectsRequiredOptionalEnumsArraysAndNested() {
        let schema: MCP.Value = .object([
            "type": .string("object"),
            "description": .string("Search verses"),
            "required": .array([.string("query")]),
            "properties": .object([
                "query": .object([
                    "type": .string("string"),
                    "description": .string("Search query")
                ]),
                "limit": .object([
                    "type": .string("integer")
                ]),
                "minScore": .object([
                    "type": .string("number")
                ]),
                "includeNotes": .object([
                    "type": .string("boolean")
                ]),
                "mode": .object([
                    "type": .string("string"),
                    "enum": .array([.string("exact"), .string("fuzzy")])
                ]),
                "tags": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")])
                ]),
                "filter": .object([
                    "type": .string("object"),
                    "required": .array([.string("book")]),
                    "properties": .object([
                        "book": .object(["type": .string("integer")]),
                        "hymn": .object(["type": .string("integer")])
                    ])
                ])
            ])
        ])

        let normalized = NormalizedToolSchema.from(
            inputSchema: schema,
            toolName: "search_verses",
            description: "Search verses"
        )

        guard case .object(let props, let required) = normalized.root else {
            return XCTFail("Expected root object schema")
        }

        XCTAssertEqual(required, ["query"])
        XCTAssertEqual(props.count, 7)

        let byName = Dictionary(uniqueKeysWithValues: props.map { ($0.name, $0) })
        XCTAssertEqual(byName["query"]?.isRequired, true)
        XCTAssertEqual(byName["query"]?.node, .string(enumValues: nil))

        XCTAssertEqual(byName["limit"]?.isRequired, false)
        XCTAssertEqual(byName["limit"]?.node, .integer)
        XCTAssertEqual(byName["minScore"]?.node, .number)
        XCTAssertEqual(byName["includeNotes"]?.node, .boolean)
        XCTAssertEqual(byName["mode"]?.node, .string(enumValues: ["exact", "fuzzy"]))
        XCTAssertEqual(byName["tags"]?.node, .array(items: .string(enumValues: nil)))

        if case .object(let nestedProps, let nestedReq)? = byName["filter"]?.node {
            XCTAssertEqual(nestedReq, ["book"])
            XCTAssertEqual(nestedProps.count, 2)
        } else {
            XCTFail("Expected nested object for 'filter'")
        }

        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            let compiled = MCPJSONSchemaConverter.generationSchema(from: normalized)
            XCTAssertFalse(compiled.debugDescription.isEmpty)
        }
        #endif
    }

    func testNormalizedSchemaRefsAndUnsupportedKeywordFallback() {
        let schema: MCP.Value = .object([
            "type": .string("object"),
            "$defs": .object([
                "Author": .object([
                    "type": .string("object"),
                    "required": .array([.string("name")]),
                    "properties": .object([
                        "name": .object(["type": .string("string")])
                    ])
                ])
            ]),
            "properties": .object([
                "author": .object(["$ref": .string("#/$defs/Author")]),
                "nullableNote": .object([
                    "anyOf": .array([
                        .object(["type": .string("string")]),
                        .object(["type": .string("null")])
                    ])
                ]),
                "exoticUnion": .object([
                    "oneOf": .array([
                        .object(["type": .string("integer")]),
                        .object(["type": .string("boolean")])
                    ])
                ]),
                "dynamicMap": .object([
                    "type": .string("object"),
                    "patternProperties": .object([
                        "^S_": .object(["type": .string("string")])
                    ])
                ])
            ])
        ])

        let normalized = NormalizedToolSchema.from(inputSchema: schema, toolName: "exotic_tool")
        guard case .object(let props, _) = normalized.root else {
            return XCTFail("Expected root object")
        }
        let byName = Dictionary(uniqueKeysWithValues: props.map { ($0.name, $0) })

        XCTAssertEqual(byName["author"]?.node, .reference(name: "Author"))
        XCTAssertNotNil(normalized.definitions["Author"])
        XCTAssertEqual(byName["nullableNote"]?.node, .string(enumValues: nil))

        if case .fallbackString = byName["exoticUnion"]?.node {
            // Expected graceful fallback
        } else {
            XCTFail("Expected fallbackString for exotic oneOf union")
        }

        XCTAssertEqual(byName["dynamicMap"]?.node, .object(properties: [], required: []))

        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            let compiled = MCPJSONSchemaConverter.generationSchema(from: normalized)
            XCTAssertFalse(compiled.debugDescription.isEmpty)
        }
        #endif
    }

    // MARK: - 2. Snapshot-to-Delta Conversion

    func testSnapshotDeltaTrackerExtractsIncrementalDeltasWithoutDuplication() {
        var tracker = SnapshotDeltaTracker()
        XCTAssertEqual(tracker.delta(for: ""), "")
        XCTAssertEqual(tracker.delta(for: "Hello"), "Hello")
        XCTAssertEqual(tracker.delta(for: "Hello"), "")
        XCTAssertEqual(tracker.delta(for: "Hello, world"), ", world")
        XCTAssertEqual(tracker.delta(for: "Hello, world!"), "!")
        // Non-prefix rewrite falls back cleanly without crashing
        XCTAssertEqual(tracker.delta(for: "Reset text"), "Reset text")
        XCTAssertEqual(tracker.delta(for: "Reset text extended"), " extended")
    }

    // MARK: - 3. Argument Parsing, maxToolSteps & Approval Gating

    func testFoundationArgumentParserHandlesEmptyAndTypedObjects() {
        XCTAssertEqual(FoundationArgumentParser.parseArguments(from: ""), [:])
        XCTAssertEqual(FoundationArgumentParser.parseArguments(from: " { } "), [:])

        let parsed = FoundationArgumentParser.parseArguments(from: #"{"q":"agni","count":3,"flag":true,"items":["a","b"]}"#)
        XCTAssertEqual(parsed["q"]?.stringValue, "agni")
        XCTAssertEqual(parsed["count"]?.intValue, 3)
        XCTAssertEqual(parsed["flag"]?.boolValue, true)
        XCTAssertEqual(parsed["items"]?.arrayValue?.compactMap(\.stringValue), ["a", "b"])
    }

    func testCoordinatorEnforcesMaxToolStepsAndApprovalGating() async {
        let serverID = UUID()
        let readOnlyTool = DiscoveredTool(
            serverID: serverID,
            serverName: "TestMCP",
            tool: MCP.Tool(
                name: "read_data",
                description: "Reads data",
                inputSchema: .object(["type": .string("object")]),
                annotations: .init(readOnlyHint: true)
            )
        )
        let writeTool = DiscoveredTool(
            serverID: serverID,
            serverName: "TestMCP",
            tool: MCP.Tool(
                name: "write_data",
                description: "Mutates data",
                inputSchema: .object(["type": .string("object")]),
                annotations: .init(readOnlyHint: false, destructiveHint: true)
            )
        )

        let provider = StubFoundationToolProvider(tools: [readOnlyTool, writeTool])
        let recordTracker = RecordCollector()
        let approvalCounter = ApprovalCounter(decision: .deny)

        let settings = RuntimeSettings(
            selectedProvider: .appleFoundationModel,
            maxToolSteps: 2,
            maxToolResultChars: 50,
            autoRunReadOnlyTools: true
        )

        let coordinator = FoundationToolExecutionCoordinator(
            toolProvider: provider,
            settings: settings,
            onToolRecordUpdate: { record in
                await recordTracker.append(record)
            },
            onApprovalNeeded: { _, _ in
                await approvalCounter.nextDecision()
            }
        )

        // Step 1: Read-only tool auto-executes and truncates result
        let out1 = await coordinator.execute(tool: readOnlyTool, argumentsJSON: "{}", arguments: [:])
        XCTAssertTrue(out1.contains("truncated"))
        let approvalsAfterStep1 = await approvalCounter.count
        XCTAssertEqual(approvalsAfterStep1, 0)

        // Step 2: Destructive tool prompts user and is denied
        let out2 = await coordinator.execute(tool: writeTool, argumentsJSON: "{}", arguments: [:])
        XCTAssertEqual(out2, "Tool call denied by user.")
        let approvalsAfterStep2 = await approvalCounter.count
        XCTAssertEqual(approvalsAfterStep2, 1)

        // Step 3: Exceeds maxToolSteps (2) -> returns cutoff message without executing
        let out3 = await coordinator.execute(tool: readOnlyTool, argumentsJSON: "{}", arguments: [:])
        XCTAssertTrue(out3.contains("Tool step limit (2) reached"))
        let stopped = await coordinator.stoppedByMaxSteps
        XCTAssertTrue(stopped)

        let statuses = await recordTracker.statuses
        XCTAssertEqual(statuses, [.running, .completed, .pendingApproval, .denied])
    }

    // MARK: - 4. Backward-Compatible RuntimeSettings Decoding

    func testRuntimeSettingsDecodesLegacyJSONWithoutSelectedProvider() throws {
        let legacyJSON = #"{"backendOption":"gpuFP32","maxNumTokens":4096,"temperature":0.0}"#
        let data = try XCTUnwrap(legacyJSON.data(using: .utf8))
        let decoded = try JSONDecoder().decode(RuntimeSettings.self, from: data)
        XCTAssertEqual(decoded.selectedProvider, .litertLM)
        XCTAssertEqual(decoded.backendOption, .gpuFP32)
        XCTAssertEqual(decoded.maxNumTokens, 4096)
    }
}

// MARK: - Test Doubles

private actor StubFoundationToolProvider: ToolProvider {
    let tools: [DiscoveredTool]

    init(tools: [DiscoveredTool]) {
        self.tools = tools
    }

    func availableTools() async -> [DiscoveredTool] {
        tools
    }

    func executeTool(
        name: String,
        serverID: UUID?,
        arguments: [String: MCP.Value],
        timeoutSeconds: TimeInterval,
        maxResultChars: Int
    ) async throws -> ToolExecutionResult {
        let raw = String(repeating: "A", count: 120)
        return ToolExecutionResult(
            toolName: name,
            serverName: "TestMCP",
            rawText: raw,
            truncatedText: String(raw.prefix(maxResultChars)),
            wasTruncated: true,
            originalCharCount: raw.count,
            isError: false,
            durationMs: 12
        )
    }
}

private actor RecordCollector {
    private var records: [ToolCallRecord] = []

    func append(_ record: ToolCallRecord) {
        records.append(record)
    }

    var statuses: [ToolCallRecord.Status] {
        records.map(\.status)
    }
}

private actor ApprovalCounter {
    private(set) var count: Int = 0
    private let decision: ToolApprovalDecision

    init(decision: ToolApprovalDecision) {
        self.decision = decision
    }

    func nextDecision() -> ToolApprovalDecision {
        count += 1
        return decision
    }
}
