import Foundation
import MCP

/// Pure-Swift JSON argument parser & pretty-printer for `GeneratedContent.jsonString`.
public enum FoundationArgumentParser {

    /// Parse a JSON string (e.g. `GeneratedContent.jsonString`) into `[String: MCP.Value]`.
    /// Empty strings or `{}` return `[:]`.
    public static func parseArguments(from jsonString: String) -> [String: MCP.Value] {
        let trimmed = jsonString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "{}", let data = trimmed.data(using: .utf8) else {
            return [:]
        }
        guard let jsonObject = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = jsonObject as? [String: Any] else {
            return [:]
        }
        var result: [String: MCP.Value] = [:]
        for (key, value) in dict {
            result[key] = convertToMCPValue(value)
        }
        return result
    }

    /// Format `[String: MCP.Value]` as pretty-printed JSON for `ToolCallRecord`.
    public static func formatArgumentsJSON(_ arguments: [String: MCP.Value]) -> String {
        guard !arguments.isEmpty else { return "{}" }
        let rawDict = arguments.mapValues { convertFromMCPValue($0) }
        guard JSONSerialization.isValidJSONObject(rawDict),
              let data = try? JSONSerialization.data(withJSONObject: rawDict, options: [.prettyPrinted, .sortedKeys]),
              let string = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return string
    }

    private static func convertToMCPValue(_ any: Any) -> MCP.Value {
        if any is NSNull { return .null }
        if let num = any as? NSNumber {
            // Distinguish Bool from NSNumber numeric types via CFBooleanGetTypeID
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            if floor(num.doubleValue) == num.doubleValue,
               num.doubleValue >= Double(Int.min),
               num.doubleValue <= Double(Int.max),
               !String(describing: num).contains(".") {
                return .int(num.intValue)
            }
            return .double(num.doubleValue)
        }
        if let str = any as? String { return .string(str) }
        if let arr = any as? [Any] { return .array(arr.map(convertToMCPValue)) }
        if let dict = any as? [String: Any] {
            return .object(dict.mapValues(convertToMCPValue))
        }
        return .string(String(describing: any))
    }

    private static func convertFromMCPValue(_ value: MCP.Value) -> Any {
        switch value {
        case .null: return NSNull()
        case .bool(let b): return b
        case .int(let i): return i
        case .double(let d): return d
        case .string(let s): return s
        case .data(let mime, let data):
            return ["mimeType": mime ?? "application/octet-stream", "bytes": data.count]
        case .array(let arr): return arr.map(convertFromMCPValue)
        case .object(let obj): return obj.mapValues(convertFromMCPValue)
        }
    }
}

/// Shared per-turn coordinator enforcing `maxToolSteps`, safety/approval gating,
/// `ToolCallCardView` lifecycle events, and `ResponseTruncator` capping.
public actor FoundationToolExecutionCoordinator {
    private let toolProvider: any ToolProvider
    private let settings: RuntimeSettings
    private let truncator: ResponseTruncator
    private let onToolRecordUpdate: @Sendable (ToolCallRecord) async -> Void
    private let onApprovalNeeded: @Sendable (DiscoveredTool, ParsedToolCall) async -> ToolApprovalDecision

    private var currentStep: Int = 0
    private var records: [ToolCallRecord] = []
    private(set) public var stoppedByMaxSteps: Bool = false

    public init(
        toolProvider: any ToolProvider,
        settings: RuntimeSettings,
        truncator: ResponseTruncator = ResponseTruncator(),
        onToolRecordUpdate: @escaping @Sendable (ToolCallRecord) async -> Void = { _ in },
        onApprovalNeeded: @escaping @Sendable (DiscoveredTool, ParsedToolCall) async -> ToolApprovalDecision = { _, _ in .deny }
    ) {
        self.toolProvider = toolProvider
        self.settings = settings
        self.truncator = truncator
        self.onToolRecordUpdate = onToolRecordUpdate
        self.onApprovalNeeded = onApprovalNeeded
    }

    public func execute(
        tool: DiscoveredTool,
        argumentsJSON: String,
        arguments: [String: MCP.Value]
    ) async -> String {
        if currentStep >= settings.maxToolSteps {
            stoppedByMaxSteps = true
            return "Tool step limit (\(settings.maxToolSteps)) reached. Stop calling tools and answer the user now with the data gathered so far."
        }

        currentStep += 1
        let stepNumber = currentStep
        let formattedArgs = FoundationArgumentParser.formatArgumentsJSON(arguments)

        var record = ToolCallRecord(
            step: stepNumber,
            serverName: tool.serverName,
            toolName: tool.name,
            argumentsJSON: formattedArgs,
            safety: tool.safety,
            status: .running
        )

        // Check safety & approval gating
        if !tool.safety.isAutoRunnable || !settings.autoRunReadOnlyTools {
            record.status = .pendingApproval
            await onToolRecordUpdate(record)

            let parsedCall = ParsedToolCall(
                name: tool.name,
                arguments: arguments,
                rawBlock: argumentsJSON,
                tier: .fencedJSON
            )
            let decision = await onApprovalNeeded(tool, parsedCall)
            if decision == .deny {
                record.status = .denied
                record.rawOutput = "Tool call denied by user."
                record.truncatedOutput = "Tool call denied by user."
                record.isError = true
                await onToolRecordUpdate(record)
                records.append(record)
                return "Tool call denied by user."
            }
        }

        record.status = .running
        await onToolRecordUpdate(record)

        do {
            let exec = try await toolProvider.executeTool(
                name: tool.name,
                serverID: tool.serverID,
                arguments: arguments,
                timeoutSeconds: settings.toolTimeoutSeconds,
                maxResultChars: settings.maxToolResultChars
            )
            let capped = truncator.truncate(exec.rawText, maxChars: settings.maxToolResultChars)
            record.status = exec.isError ? .failed : .completed
            record.durationMs = exec.durationMs
            record.rawOutput = exec.rawText
            record.truncatedOutput = capped.text
            record.wasTruncated = capped.wasTruncated || exec.wasTruncated
            record.isError = exec.isError
            await onToolRecordUpdate(record)
            records.append(record)
            return capped.text
        } catch {
            let errText = error.localizedDescription
            record.status = .failed
            record.isError = true
            record.rawOutput = errText
            record.truncatedOutput = errText
            await onToolRecordUpdate(record)
            records.append(record)
            return "Tool execution failed: \(errText)"
        }
    }

    public func recordedToolCalls() -> [ToolCallRecord] {
        records
    }

    public func stepsUsed() -> Int {
        currentStep
    }
}

#if canImport(FoundationModels)
import FoundationModels

/// Dynamic `FoundationModels.Tool` wrapper bridging an MCP `DiscoveredTool` into
/// Apple's constrained-decoding native tool calling pipeline.
@available(iOS 26.0, macOS 26.0, *)
public struct DynamicMCPFoundationTool: FoundationModels.Tool, Sendable {
    public typealias Arguments = GeneratedContent
    public typealias Output = String

    public let name: String
    public let description: String
    public let parameters: GenerationSchema
    public let includesSchemaInInstructions: Bool = true

    private let discoveredTool: DiscoveredTool
    private let coordinator: FoundationToolExecutionCoordinator

    public init(
        tool: DiscoveredTool,
        coordinator: FoundationToolExecutionCoordinator
    ) {
        self.discoveredTool = tool
        self.coordinator = coordinator
        self.name = tool.name
        let desc = tool.description?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.description = (desc?.isEmpty == false ? desc! : tool.name)
        self.parameters = MCPJSONSchemaConverter.generationSchema(
            from: tool.inputSchema,
            toolName: tool.name,
            description: tool.description
        )
    }

    @concurrent
    public func call(arguments: GeneratedContent) async throws -> String {
        let parsed = FoundationArgumentParser.parseArguments(from: arguments.jsonString)
        return await coordinator.execute(
            tool: discoveredTool,
            argumentsJSON: arguments.jsonString,
            arguments: parsed
        )
    }
}
#endif
