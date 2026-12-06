import Foundation
import MCP

/// Formats enabled MCP tool schemas into a compact, tokenizer-safe system prompt and estimates token cost.
public struct ToolSchemaFormatter: Sendable {
    public init() {}

    /// Build the complete system prompt instructing the model to emit fenced ```tool_call JSON blocks.
    public func formatSystemPrompt(
        baseInstructions: String? = nil,
        tools: [DiscoveredTool]
    ) -> String {
        let enabledTools = tools.filter(\.isEnabled)
        let base = (baseInstructions?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? "You are a helpful on-device assistant connected to Model Context Protocol (MCP) tools."

        guard !enabledTools.isEmpty else {
            return base
        }

        let toolBlocks = formatToolBlocks(enabledTools)
        let exampleBlock = formatConcreteExample(for: enabledTools[0])

        return """
        \(base)

        ## Available Tools
        When you need external information or actions, call one of the tools below by outputting ONLY a fenced `tool_call` JSON block:
        ```tool_call
        {"name": "<tool_name>", "arguments": {<json_arguments>}}
        ```
        Wait for the host to execute the tool and return a `<tool_result name="...">...</tool_result>` message before answering.
        If no tool is needed, answer the user directly in plain text/Markdown.

        \(toolBlocks)

        \(exampleBlock)
        """
    }

    /// Format a single `DiscoveredTool` compactly to preserve the 4k context budget.
    /// Never appends inline `[server: ...]` metadata so models do not copy it into tool names.
    public func formatTool(_ tool: DiscoveredTool) -> String {
        var lines: [String] = []
        lines.append("### \(tool.name)")
        if let desc = tool.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
            lines.append(desc)
        }
        if let schemaJSON = compactJSONString(from: tool.inputSchema) {
            lines.append("Parameters JSON Schema: \(schemaJSON)")
        }
        return lines.joined(separator: "\n")
    }

    /// Format enabled tools, omitting server labels for a single server and grouping under
    /// `## Server: <name>` headers only when multiple servers are active.
    private func formatToolBlocks(_ enabledTools: [DiscoveredTool]) -> String {
        var orderedServerIDs: [UUID] = []
        var serverNames: [UUID: String] = [:]
        var groupedTools: [UUID: [DiscoveredTool]] = [:]

        for tool in enabledTools {
            if groupedTools[tool.serverID] == nil {
                orderedServerIDs.append(tool.serverID)
                serverNames[tool.serverID] = tool.serverName
                groupedTools[tool.serverID] = []
            }
            groupedTools[tool.serverID]?.append(tool)
        }

        if orderedServerIDs.count <= 1 {
            return enabledTools.map { formatTool($0) }.joined(separator: "\n\n")
        }

        return orderedServerIDs.compactMap { serverID in
            guard let serverTools = groupedTools[serverID], !serverTools.isEmpty else {
                return nil
            }
            let serverName = serverNames[serverID] ?? "MCP"
            let body = serverTools.map { formatTool($0) }.joined(separator: "\n\n")
            return "## Server: \(serverName)\n\n\(body)"
        }.joined(separator: "\n\n")
    }

    private func formatConcreteExample(for tool: DiscoveredTool) -> String {
        let sampleArgs = sampleArgumentsJSON(from: tool.inputSchema)
        return """
        Example:
        ```tool_call
        {"name": "\(tool.name)", "arguments": \(sampleArgs)}
        ```
        """
    }

    private func sampleArgumentsJSON(from schema: MCP.Value) -> String {
        guard case .object(let root) = schema,
              case .object(let props) = root["properties"],
              let firstKey = props.keys.sorted().first else {
            return "{}"
        }
        let sampleValue: String
        if case .object(let propSchema) = props[firstKey],
           case .string(let typeName) = propSchema["type"] {
            switch typeName {
            case "integer", "number":
                sampleValue = "1"
            case "boolean":
                sampleValue = "true"
            case "array":
                sampleValue = "[]"
            case "object":
                sampleValue = "{}"
            default:
                sampleValue = "\"...\""
            }
        } else {
            sampleValue = "\"...\""
        }
        guard let keyData = try? JSONEncoder().encode(firstKey),
              let encodedKey = String(data: keyData, encoding: .utf8) else {
            return "{}"
        }
        return "{\(encodedKey): \(sampleValue)}"
    }

    /// Rough character-to-token estimate (`ceil(utf8Bytes / 4)`) for displaying prompt budget impact in UI.
    public func estimateTokens(for text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return max(1, (text.utf8.count + 3) / 4)
    }

    /// Estimate the system-prompt token cost added by the given enabled tools.
    public func estimateTokens(for tools: [DiscoveredTool]) -> Int {
        let enabled = tools.filter(\.isEnabled)
        guard !enabled.isEmpty else { return 0 }
        let headerOverhead = 90
        return headerOverhead + estimateTokens(for: formatToolBlocks(enabled))
    }

    /// Serialize `MCP.Value` to compact single-line JSON (omitting noisy `$schema` keys).
    public func compactJSONString(from value: MCP.Value) -> String? {
        let cleaned = stripNoiseKeys(from: value)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(cleaned),
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        return str
    }

    private func stripNoiseKeys(from value: MCP.Value) -> MCP.Value {
        switch value {
        case .object(var dict):
            dict.removeValue(forKey: "$schema")
            dict.removeValue(forKey: "additionalProperties")
            for (k, v) in dict {
                dict[k] = stripNoiseKeys(from: v)
            }
            return .object(dict)
        case .array(let arr):
            return .array(arr.map { stripNoiseKeys(from: $0) })
        default:
            return value
        }
    }
}
