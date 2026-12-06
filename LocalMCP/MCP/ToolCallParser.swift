import Foundation
import MCP

/// A parsed tool invocation extracted from model output.
public struct ParsedToolCall: Equatable, Sendable {
    public enum SyntaxTier: String, Equatable, Sendable {
        /// Tier 1: Tokenizer-safe fenced ```tool_call (or ```json) JSON block.
        case fencedJSON
        /// Tier 2: Gemma 4 native `call:name{...}` / `<|tool_call>call:name{...}<tool_call|>`.
        case gemma4Native
    }

    public let name: String
    public let arguments: [String: MCP.Value]
    public let rawBlock: String
    public let tier: SyntaxTier

    public init(
        name: String,
        arguments: [String: MCP.Value],
        rawBlock: String,
        tier: SyntaxTier
    ) {
        self.name = name
        self.arguments = arguments
        self.rawBlock = rawBlock
        self.tier = tier
    }
}

/// Tiered parser for extracting tool calls from model output.
///
/// - Tier 1 (Primary): Fenced ```` ```tool_call ```` (or ```` ```json ```` containing `"name"`) JSON blocks,
///   with lenient recovery for trailing commas, single-quoted strings, and unquoted keys.
/// - Tier 2 (Fallback): Gemma 4 native `call:name{key:<|"|>val<|"|>}` or
///   `<|tool_call>call:name{...}<tool_call|>`.
/// - Channel Hygiene: Never inspects `channels["thought"]`; only inspects final answer text.
public struct ToolCallParser: Sendable {
    public init() {}

    /// Extract only the final answer text, explicitly ignoring `channels["thought"]`.
    public func extractFinalAnswerText(
        contentText: String,
        channels: [String: String] = [:]
    ) -> String {
        _ = channels["thought"] // Explicitly ignored by design (channel hygiene).
        return contentText
    }

    /// Parse tool calls from final answer text (never pass `channels["thought"]`).
    public func parse(_ responseText: String) -> [ParsedToolCall] {
        let tier1 = parseTier1FencedJSON(responseText)
        if !tier1.isEmpty {
            return tier1
        }
        return parseTier2Gemma4Native(responseText)
    }

    /// Remove recognized tool-call blocks from `responseText` to leave any surrounding prose.
    public func stripToolCallMarkup(from responseText: String) -> String {
        var result = responseText
        let calls = parse(responseText)
        for call in calls {
            result = result.replacingOccurrences(of: call.rawBlock, with: "")
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Tier 1: Fenced JSON (`tool_call` / `json`)

    private func parseTier1FencedJSON(_ text: String) -> [ParsedToolCall] {
        // Match ```tool_call ... ``` or ```json ... ```
        let pattern = #"```(?:tool_call|json)\s*\n?([\s\S]*?)```"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))

        var results: [ParsedToolCall] = []
        for match in matches {
            guard match.numberOfRanges >= 2 else { continue }
            let rawBlock = nsText.substring(with: match.range(at: 0))
            let inner = nsText.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = decodeToolCallJSON(inner, rawBlock: rawBlock, tier: .fencedJSON) {
                results.append(parsed)
            }
        }
        return results
    }

    private func decodeToolCallJSON(
        _ rawJSON: String,
        rawBlock: String,
        tier: ParsedToolCall.SyntaxTier
    ) -> ParsedToolCall? {
        // Attempt 1: strict JSON
        if let obj = decodeJSONDict(rawJSON),
           let call = toolCall(from: obj, rawBlock: rawBlock, tier: tier) {
            return call
        }

        // Attempt 2: lenient repair (trailing commas, smart quotes, single quotes, unquoted keys)
        let repaired = repairMalformedJSON(rawJSON)
        if let obj = decodeJSONDict(repaired),
           let call = toolCall(from: obj, rawBlock: rawBlock, tier: tier) {
            return call
        }

        return nil
    }

    /// Strip accidental trailing `[server: ...]` annotations and surrounding whitespace from a parsed tool name.
    public static func normalizeToolName(_ rawName: String) -> String {
        var cleaned = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        while let range = cleaned.range(
            of: #"\s*\[server\s*:[^\]]*\]\s*$"#,
            options: [.regularExpression, .caseInsensitive]
        ) {
            cleaned.removeSubrange(range)
            cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return cleaned
    }

    private func toolCall(
        from dict: [String: Any],
        rawBlock: String,
        tier: ParsedToolCall.SyntaxTier
    ) -> ParsedToolCall? {
        guard let rawName = dict["name"] as? String else {
            return nil
        }
        let name = Self.normalizeToolName(rawName)
        guard !name.isEmpty else {
            return nil
        }

        var argsDict: [String: MCP.Value] = [:]
        if let rawArgs = dict["arguments"] as? [String: Any] {
            for (k, v) in rawArgs {
                argsDict[k] = mcpValue(from: v)
            }
        } else if let argsStr = dict["arguments"] as? String,
                  let decoded = decodeJSONDict(repairMalformedJSON(argsStr)) {
            for (k, v) in decoded {
                argsDict[k] = mcpValue(from: v)
            }
        }

        return ParsedToolCall(name: name, arguments: argsDict, rawBlock: rawBlock, tier: tier)
    }

    private func decodeJSONDict(_ json: String) -> [String: Any]? {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any] else {
            return nil
        }
        return obj
    }

    // MARK: - Tier 2: Gemma 4 Native Fallback (`call:name{...}`)

    private func parseTier2Gemma4Native(_ text: String) -> [ParsedToolCall] {
        // Handles `<|tool_call>call:name ... {...}` (with optional `[server: ...]` / whitespace / `<tool_call|>`)
        // as well as bare `call:name ... {...}`.
        let headerPattern = #"(?:<\|tool_call>\s*call:([A-Za-z0-9_.:-]+)(?:\s*\[[^\]\n]*\]|[^\n{])*?\s*\{|(?<![A-Za-z0-9_])call:([A-Za-z0-9_.:-]+)(?:\s*\[[^\]\n]*\])*\s*\{)"#
        guard let regex = try? NSRegularExpression(pattern: headerPattern, options: []) else {
            return []
        }

        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        var results: [ParsedToolCall] = []
        var searchFloor = 0

        for match in matches {
            let fullRange = match.range(at: 0)
            if fullRange.location < searchFloor { continue }

            let nameRange: NSRange
            if match.numberOfRanges > 1 && match.range(at: 1).location != NSNotFound {
                nameRange = match.range(at: 1)
            } else if match.numberOfRanges > 2 && match.range(at: 2).location != NSNotFound {
                nameRange = match.range(at: 2)
            } else {
                continue
            }

            let toolName = Self.normalizeToolName(nsText.substring(with: nameRange))
            guard !toolName.isEmpty else { continue }

            let braceOpenUTF16 = fullRange.location + fullRange.length - 1
            guard let braceCloseUTF16 = findMatchingBraceUTF16(in: nsText, openBraceIndex: braceOpenUTF16) else {
                continue
            }

            let bodyRange = NSRange(location: braceOpenUTF16, length: braceCloseUTF16 - braceOpenUTF16 + 1)
            let rawArgsObject = nsText.substring(with: bodyRange)

            var blockEnd = braceCloseUTF16 + 1
            let remainingRange = NSRange(location: blockEnd, length: nsText.length - blockEnd)
            let suffix = nsText.substring(with: remainingRange)
            if let tagRange = suffix.range(of: #"^\s*<tool_call\|>"#, options: .regularExpression) {
                blockEnd += suffix[tagRange].utf16.count
            }
            let rawBlock = nsText.substring(with: NSRange(location: fullRange.location, length: blockEnd - fullRange.location))
            searchFloor = blockEnd

            let normalizedJSON = normalizeGemma4ObjectToJSON(rawArgsObject)
            if let dict = decodeJSONDict(normalizedJSON) ?? decodeJSONDict(repairMalformedJSON(normalizedJSON)) {
                var args: [String: MCP.Value] = [:]
                for (k, v) in dict {
                    args[k] = mcpValue(from: v)
                }
                results.append(ParsedToolCall(
                    name: toolName,
                    arguments: args,
                    rawBlock: rawBlock,
                    tier: .gemma4Native
                ))
            }
        }

        return results
    }

    /// Walk UTF-16 code units from `{` to its matching `}`, respecting `"..."` and `<|"|>...<|"|>` strings.
    private func findMatchingBraceUTF16(in nsText: NSString, openBraceIndex: Int) -> Int? {
        let length = nsText.length
        var idx = openBraceIndex
        var depth = 0
        var inDoubleQuote = false
        var inGemmaQuote = false
        let gemmaQuote = "<|\"|>"

        while idx < length {
            if !inDoubleQuote && idx + gemmaQuote.utf16.count <= length {
                let slice = nsText.substring(with: NSRange(location: idx, length: gemmaQuote.utf16.count))
                if slice == gemmaQuote {
                    inGemmaQuote.toggle()
                    idx += gemmaQuote.utf16.count
                    continue
                }
            }

            let ch = nsText.character(at: idx)
            if !inGemmaQuote && ch == 0x22 { // '"'
                // Count preceding consecutive backslashes to handle `\"` vs `\\"` properly.
                var backslashCount = 0
                var backIdx = idx - 1
                while backIdx >= openBraceIndex && nsText.character(at: backIdx) == 0x5C {
                    backslashCount += 1
                    backIdx -= 1
                }
                if backslashCount % 2 == 0 {
                    inDoubleQuote.toggle()
                }
            } else if !inDoubleQuote && !inGemmaQuote {
                if ch == 0x7B { // '{'
                    depth += 1
                } else if ch == 0x7D { // '}'
                    depth -= 1
                    if depth == 0 {
                        return idx
                    }
                }
            }
            idx += 1
        }
        return nil
    }

    /// Convert Gemma 4's `{key:<|"|>val<|"|>, n:5}` into standard JSON.
    private func normalizeGemma4ObjectToJSON(_ raw: String) -> String {
        var out = ""
        let token = "<|\"|>"
        var i = raw.startIndex
        var inGemmaString = false

        while i < raw.endIndex {
            if raw[i...].hasPrefix(token) {
                out.append("\"")
                inGemmaString.toggle()
                i = raw.index(i, offsetBy: token.count)
                continue
            }
            let ch = raw[i]
            if inGemmaString {
                if ch == "\"" {
                    out.append("\\\"")
                } else if ch == "\\" {
                    out.append("\\\\")
                } else if ch == "\n" {
                    out.append("\\n")
                } else if ch == "\r" {
                    out.append("\\r")
                } else {
                    out.append(ch)
                }
            } else {
                out.append(ch)
            }
            i = raw.index(after: i)
        }
        return quoteUnquotedKeys(in: out)
    }

    // MARK: - Malformed JSON Recovery Helpers

    func repairMalformedJSON(_ input: String) -> String {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // Normalize smart quotes
        s = s.replacingOccurrences(of: "\u{201C}", with: "\"")
            .replacingOccurrences(of: "\u{201D}", with: "\"")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{2019}", with: "'")
        // Convert single-quoted tokens outside double-quoted strings to double-quoted
        s = convertSingleQuotedStrings(in: s)
        // Quote unquoted object keys: `{foo: "bar", baz_1: 2}` -> `{"foo": "bar", "baz_1": 2}`
        s = quoteUnquotedKeys(in: s)
        // Remove trailing commas before `}` or `]`
        s = removeTrailingCommas(in: s)
        return s
    }

    private func convertSingleQuotedStrings(in input: String) -> String {
        var out = ""
        var inDouble = false
        var inSingle = false
        var escaped = false

        for ch in input {
            if escaped {
                out.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" {
                out.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                out.append(ch)
            } else if ch == "'" && !inDouble {
                inSingle.toggle()
                out.append("\"")
            } else if ch == "\"" && inSingle {
                out.append("\\\"")
            } else {
                out.append(ch)
            }
        }
        return out
    }

    private func quoteUnquotedKeys(in input: String) -> String {
        let pattern = #"([\{\,]\s*)([A-Za-z_][A-Za-z0-9_-]*)(\s*:)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return input
        }
        // Only apply outside double-quoted strings by walking segments
        var out = ""
        var buffer = ""
        var inString = false
        var escaped = false

        func flushBuffer() {
            guard !buffer.isEmpty else { return }
            let ns = buffer as NSString
            let replaced = regex.stringByReplacingMatches(
                in: buffer,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "$1\"$2\"$3"
            )
            out.append(replaced)
            buffer.removeAll(keepingCapacity: true)
        }

        for ch in input {
            if inString {
                out.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    flushBuffer()
                    inString = true
                    out.append(ch)
                } else {
                    buffer.append(ch)
                }
            }
        }
        flushBuffer()
        return out
    }

    private func removeTrailingCommas(in input: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #",\s*([\}\]])"#, options: []) else {
            return input
        }
        let ns = input as NSString
        return regex.stringByReplacingMatches(
            in: input,
            range: NSRange(location: 0, length: ns.length),
            withTemplate: "$1"
        )
    }

    private func mcpValue(from any: Any) -> MCP.Value {
        switch any {
        case is NSNull:
            return .null
        case let b as Bool:
            return .bool(b)
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return .bool(n.boolValue)
            }
            if CFNumberIsFloatType(n) {
                return .double(n.doubleValue)
            }
            return .int(n.intValue)
        case let i as Int:
            return .int(i)
        case let d as Double:
            return .double(d)
        case let s as String:
            return .string(s)
        case let arr as [Any]:
            return .array(arr.map { mcpValue(from: $0) })
        case let dict as [String: Any]:
            var out: [String: MCP.Value] = [:]
            for (k, v) in dict {
                out[k] = mcpValue(from: v)
            }
            return .object(out)
        default:
            return .string(String(describing: any))
        }
    }
}
