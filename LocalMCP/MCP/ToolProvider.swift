import Foundation
import MCP

/// Operational safety classification derived from MCP `Tool.Annotations`.
public enum ToolSafetyClassification: Equatable, Hashable, Sendable {
    /// Explicitly annotated as `readOnlyHint == true` and not `destructiveHint == true`.
    case readOnly
    /// Annotated as `destructiveHint == true` (and not `readOnlyHint == true`).
    case destructive
    /// `readOnlyHint` is missing or `false`; requires interactive user approval by default.
    case requiresApproval(reason: String)

    public var isAutoRunnable: Bool {
        if case .readOnly = self { return true }
        return false
    }

    public var badgeLabel: String {
        switch self {
        case .readOnly:
            return "Read-Only"
        case .destructive:
            return "Destructive"
        case .requiresApproval:
            return "Approval Required"
        }
    }

    public static func classify(_ annotations: MCP.Tool.Annotations) -> ToolSafetyClassification {
        if annotations.readOnlyHint == true && annotations.destructiveHint != true {
            return .readOnly
        }
        if annotations.destructiveHint == true && annotations.readOnlyHint != true {
            return .destructive
        }
        if annotations.readOnlyHint == false {
            return .requiresApproval(reason: "Tool declares readOnlyHint = false.")
        }
        return .requiresApproval(reason: "Tool does not declare readOnlyHint = true.")
    }
}

/// A tool discovered from a connected MCP server (or future local provider).
public struct DiscoveredTool: Identifiable, Hashable, Sendable {
    public let id: String
    public let serverID: UUID
    public let serverName: String
    public let name: String
    public let title: String?
    public let description: String?
    public let inputSchema: MCP.Value
    public let annotations: MCP.Tool.Annotations
    public let safety: ToolSafetyClassification
    public var isEnabled: Bool

    public init(
        serverID: UUID,
        serverName: String,
        tool: MCP.Tool,
        isEnabled: Bool = true
    ) {
        self.id = "\(serverID.uuidString)::\(tool.name)"
        self.serverID = serverID
        self.serverName = serverName
        self.name = tool.name
        self.title = tool.title
        self.description = tool.description
        self.inputSchema = tool.inputSchema
        self.annotations = tool.annotations
        self.safety = ToolSafetyClassification.classify(tool.annotations)
        self.isEnabled = isEnabled
    }
}

/// Result of executing a single MCP tool call.
public struct ToolExecutionResult: Equatable, Sendable {
    public let toolName: String
    public let serverName: String
    public let rawText: String
    public let truncatedText: String
    public let wasTruncated: Bool
    public let originalCharCount: Int
    public let isError: Bool
    public let durationMs: Int

    public init(
        toolName: String,
        serverName: String,
        rawText: String,
        truncatedText: String,
        wasTruncated: Bool,
        originalCharCount: Int,
        isError: Bool,
        durationMs: Int
    ) {
        self.toolName = toolName
        self.serverName = serverName
        self.rawText = rawText
        self.truncatedText = truncatedText
        self.wasTruncated = wasTruncated
        self.originalCharCount = originalCharCount
        self.isError = isError
        self.durationMs = durationMs
    }
}

/// Protocol abstraction so remote MCP servers and future in-process Swift tools share one interface.
public protocol ToolProvider: Sendable {
    func availableTools() async -> [DiscoveredTool]
    func executeTool(
        name: String,
        serverID: UUID?,
        arguments: [String: MCP.Value],
        timeoutSeconds: TimeInterval,
        maxResultChars: Int
    ) async throws -> ToolExecutionResult
}
