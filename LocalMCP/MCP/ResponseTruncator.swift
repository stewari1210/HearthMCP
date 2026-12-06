import Foundation
import MCP

/// Truncates oversized MCP tool outputs so a single payload never blows past the on-device 4k context window,
/// and formats tool results in the tokenizer-safe `<tool_result ...>...</tool_result>` plain-text wrapper.
public struct ResponseTruncator: Sendable {
    public static let defaultMaxChars = 1500

    public init() {}

    /// Truncate `text` to at most `maxChars` characters (including the `[truncated ...]` marker when triggered).
    public func truncate(
        _ text: String,
        maxChars: Int = ResponseTruncator.defaultMaxChars
    ) -> (text: String, wasTruncated: Bool, originalCount: Int) {
        let originalCount = text.count
        let effectiveMax = max(64, maxChars)
        guard originalCount > effectiveMax else {
            return (text, false, originalCount)
        }

        // Reserve space for the truncation footer.
        let footerReserve = 48
        let targetBodyLen = max(16, effectiveMax - footerReserve)
        let cutoffIndex = text.index(text.startIndex, offsetBy: min(targetBodyLen, originalCount))
        var prefix = String(text[..<cutoffIndex])

        // Snap cleanly to the last newline or space if it keeps at least 60% of the allowed budget.
        let minSnapLen = Int(Double(targetBodyLen) * 0.6)
        if let lastNewline = prefix.lastIndex(of: "\n"),
           prefix.distance(from: prefix.startIndex, to: lastNewline) >= minSnapLen {
            prefix = String(prefix[..<lastNewline])
        } else if let lastSpace = prefix.lastIndex(of: " "),
                  prefix.distance(from: prefix.startIndex, to: lastSpace) >= minSnapLen {
            prefix = String(prefix[..<lastSpace])
        }

        let shownCount = prefix.count
        let footer = "\n[truncated — \(shownCount) of \(originalCount) chars shown]"
        return (prefix + footer, true, originalCount)
    }

    /// Flatten `[MCP.Tool.Content]` items into a plain-text string for LLM consumption and UI display.
    public func flattenContent(_ contents: [MCP.Tool.Content]) -> String {
        var parts: [String] = []
        for item in contents {
            switch item {
            case .text(let text, _, _):
                if !text.isEmpty {
                    parts.append(text)
                }
            case .image(_, let mimeType, _, _):
                parts.append("[image: \(mimeType)]")
            case .audio(_, let mimeType, _, _):
                parts.append("[audio: \(mimeType)]")
            case .resource(let resource, _, _):
                if let text = resource.text, !text.isEmpty {
                    parts.append(text)
                } else {
                    parts.append("[resource: \(resource.uri)]")
                }
            case .resourceLink(let uri, let name, let title, _, _, _):
                parts.append("[resourceLink: \(title ?? name) (\(uri))]")
            }
        }
        return parts.joined(separator: "\n")
    }

    /// Wrap a tool output in the tokenizer-safe `<tool_result name="...">...</tool_result>` tag.
    public func formatToolResultMessage(
        toolName: String,
        rawOutput: String,
        isError: Bool,
        maxChars: Int = ResponseTruncator.defaultMaxChars
    ) -> (formatted: String, truncatedBody: String, wasTruncated: Bool, originalCount: Int) {
        let (truncatedBody, wasTruncated, originalCount) = truncate(rawOutput, maxChars: maxChars)
        let escapedName = toolName
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "\n", with: " ")
        let statusAttr = isError ? " status=\"error\"" : ""
        let formatted = "<tool_result name=\"\(escapedName)\"\(statusAttr)>\n\(truncatedBody)\n</tool_result>"
        return (formatted, truncatedBody, wasTruncated, originalCount)
    }
}
