import Foundation
import MCP

/// Pure-Swift intermediate representation of a JSON Schema for an MCP tool.
///
/// Keeping schema parsing/normalization in pure Swift allows `LocalMCPTestsPackage`
/// to unit-test all JSON Schema edge cases on macOS without requiring `FoundationModels`.
public indirect enum NormalizedSchemaNode: Equatable, Sendable {
    case object(properties: [NormalizedSchemaProperty], required: Set<String>)
    case string(enumValues: [String]?)
    case integer
    case number
    case boolean
    case array(items: NormalizedSchemaNode)
    case reference(name: String)
    case fallbackString(reason: String)
}

/// A normalized property within an object schema.
public struct NormalizedSchemaProperty: Equatable, Sendable {
    public let name: String
    public let description: String?
    public let node: NormalizedSchemaNode
    public let isRequired: Bool

    public init(
        name: String,
        description: String? = nil,
        node: NormalizedSchemaNode,
        isRequired: Bool = false
    ) {
        self.name = name
        self.description = description
        self.node = node
        self.isRequired = isRequired
    }
}

/// Normalized root schema plus resolved `$defs` / `definitions` table for an MCP tool.
public struct NormalizedToolSchema: Equatable, Sendable {
    public let rootName: String
    public let description: String?
    public let root: NormalizedSchemaNode
    public let definitions: [String: NormalizedSchemaNode]

    public init(
        rootName: String,
        description: String? = nil,
        root: NormalizedSchemaNode,
        definitions: [String: NormalizedSchemaNode] = [:]
    ) {
        self.rootName = rootName
        self.description = description
        self.root = root
        self.definitions = definitions
    }

    /// Normalize an `MCP.Tool`'s `inputSchema: MCP.Value` into a `NormalizedToolSchema`.
    public static func from(
        inputSchema: MCP.Value,
        toolName: String,
        description: String? = nil
    ) -> NormalizedToolSchema {
        guard case .object(let rootObj) = inputSchema else {
            return NormalizedToolSchema(
                rootName: toolName,
                description: description,
                root: .object(properties: [], required: [])
            )
        }

        // Collect $defs or definitions from the root schema.
        var rawDefs: [String: MCP.Value] = [:]
        if case .object(let defs)? = rootObj["$defs"] {
            for (k, v) in defs { rawDefs[k] = v }
        }
        if case .object(let defs)? = rootObj["definitions"] {
            for (k, v) in defs where rawDefs[k] == nil { rawDefs[k] = v }
        }

        var normalizedDefs: [String: NormalizedSchemaNode] = [:]
        for defName in rawDefs.keys.sorted() {
            if let defValue = rawDefs[defName] {
                normalizedDefs[defName] = parseNode(
                    defValue,
                    rawDefs: rawDefs,
                    activeRefs: [defName]
                )
            }
        }

        let rootNode = parseRootObject(rootObj, rawDefs: rawDefs)
        return NormalizedToolSchema(
            rootName: toolName,
            description: description ?? rootObj["description"]?.stringValue,
            root: rootNode,
            definitions: normalizedDefs
        )
    }

    // MARK: - Internal JSON Schema Parsing

    private static func parseRootObject(
        _ obj: [String: MCP.Value],
        rawDefs: [String: MCP.Value]
    ) -> NormalizedSchemaNode {
        let node = parseNode(.object(obj), rawDefs: rawDefs, activeRefs: [])
        switch node {
        case .object:
            return node
        default:
            // Top-level tool input schemas must be object schemas; fall back to empty object if exotic.
            return .object(properties: [], required: [])
        }
    }

    private static func parseNode(
        _ value: MCP.Value,
        rawDefs: [String: MCP.Value],
        activeRefs: Set<String>
    ) -> NormalizedSchemaNode {
        guard case .object(let obj) = value else {
            return .fallbackString(reason: "Non-object schema value")
        }

        // 1. $ref resolution (e.g. "#/$defs/Filter" or "#/definitions/Filter")
        if let refString = obj["$ref"]?.stringValue {
            if let refName = extractRefName(refString), rawDefs[refName] != nil {
                if activeRefs.contains(refName) {
                    // Break recursive cycles gracefully
                    return .fallbackString(reason: "Recursive $ref '\(refName)'")
                }
                return .reference(name: refName)
            }
            return .fallbackString(reason: "Unresolved $ref '\(refString)'")
        }

        // 2. Enum choices (string enum or primitive enum coerced to string)
        if case .array(let enumArray)? = obj["enum"] {
            let stringChoices = enumArray.compactMap { item -> String? in
                switch item {
                case .string(let s): return s
                case .int(let i): return String(i)
                case .double(let d): return String(d)
                case .bool(let b): return String(b)
                default: return nil
                }
            }
            if !stringChoices.isEmpty {
                return .string(enumValues: stringChoices)
            }
            return .fallbackString(reason: "Empty or non-primitive enum")
        }

        // 3. anyOf / oneOf handling (nullable wrapper or string choices, else graceful fallback)
        if case .array(let branches)? = obj["anyOf"] ?? obj["oneOf"] {
            let nonNullBranches = branches.filter { !isNullSchema($0) }
            if nonNullBranches.count == 1, let single = nonNullBranches.first {
                return parseNode(single, rawDefs: rawDefs, activeRefs: activeRefs)
            }
            let constChoices = nonNullBranches.compactMap { extractStringConstant($0) }
            if !constChoices.isEmpty && constChoices.count == nonNullBranches.count {
                return .string(enumValues: constChoices)
            }
            return .fallbackString(reason: "Unsupported anyOf/oneOf union")
        }

        // 4. Determine primary type (supporting type: ["string", "null"] nullable arrays)
        let primaryType = extractPrimaryType(from: obj["type"])

        switch primaryType {
        case "object":
            return parseObjectProperties(obj, rawDefs: rawDefs, activeRefs: activeRefs)
        case "string":
            return .string(enumValues: nil)
        case "integer":
            return .integer
        case "number":
            return .number
        case "boolean":
            return .boolean
        case "array":
            if let itemsValue = obj["items"] {
                let itemNode = parseNode(itemsValue, rawDefs: rawDefs, activeRefs: activeRefs)
                return .array(items: itemNode)
            }
            return .array(items: .fallbackString(reason: "Missing array items schema"))
        case "null":
            return .fallbackString(reason: "Null type")
        case nil:
            // Implicit object if `properties` is present without `type`
            if obj["properties"] != nil {
                return parseObjectProperties(obj, rawDefs: rawDefs, activeRefs: activeRefs)
            }
            if obj["patternProperties"] != nil {
                return .object(properties: [], required: [])
            }
            return .fallbackString(reason: "Missing or unsupported schema type")
        default:
            return .fallbackString(reason: "Unsupported type '\(primaryType ?? "")'")
        }
    }

    private static func parseObjectProperties(
        _ obj: [String: MCP.Value],
        rawDefs: [String: MCP.Value],
        activeRefs: Set<String>
    ) -> NormalizedSchemaNode {
        var requiredSet: Set<String> = []
        if case .array(let reqArray)? = obj["required"] {
            for item in reqArray {
                if let name = item.stringValue {
                    requiredSet.insert(name)
                }
            }
        }

        guard case .object(let propsDict)? = obj["properties"] else {
            // Supports empty objects and patternProperties-only objects gracefully
            return .object(properties: [], required: requiredSet)
        }

        var properties: [NormalizedSchemaProperty] = []
        for propName in propsDict.keys.sorted() {
            guard let propSchema = propsDict[propName] else { continue }
            var propDesc: String?
            if case .object(let propObj) = propSchema {
                propDesc = propObj["description"]?.stringValue
            }
            let propNode = parseNode(propSchema, rawDefs: rawDefs, activeRefs: activeRefs)
            properties.append(
                NormalizedSchemaProperty(
                    name: propName,
                    description: propDesc,
                    node: propNode,
                    isRequired: requiredSet.contains(propName)
                )
            )
        }
        return .object(properties: properties, required: requiredSet)
    }

    private static func extractRefName(_ ref: String) -> String? {
        if ref.hasPrefix("#/$defs/") {
            return String(ref.dropFirst("#/$defs/".count))
        }
        if ref.hasPrefix("#/definitions/") {
            return String(ref.dropFirst("#/definitions/".count))
        }
        return nil
    }

    private static func extractPrimaryType(from typeValue: MCP.Value?) -> String? {
        guard let typeValue else { return nil }
        if let str = typeValue.stringValue {
            return str
        }
        if case .array(let types) = typeValue {
            return types.compactMap(\.stringValue).first { $0 != "null" } ?? types.first?.stringValue
        }
        return nil
    }

    private static func isNullSchema(_ value: MCP.Value) -> Bool {
        guard case .object(let obj) = value else { return false }
        return obj["type"]?.stringValue == "null"
    }

    private static func extractStringConstant(_ value: MCP.Value) -> String? {
        guard case .object(let obj) = value else { return nil }
        if let constVal = obj["const"]?.stringValue {
            return constVal
        }
        if case .array(let enumArr)? = obj["enum"], enumArr.count == 1 {
            return enumArr[0].stringValue
        }
        return nil
    }
}
