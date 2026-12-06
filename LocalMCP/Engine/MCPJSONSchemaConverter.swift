import Foundation
import MCP

#if canImport(FoundationModels)
import FoundationModels

/// Converts an MCP `Tool`'s JSON Schema (`MCP.Value`) into a `FoundationModels.GenerationSchema`
/// via `NormalizedToolSchema` and `DynamicGenerationSchema`.
@available(iOS 26.0, macOS 26.0, *)
public enum MCPJSONSchemaConverter {

    /// Convert an `MCP.Value` input schema into a compiled `GenerationSchema`.
    /// Falls back gracefully to an empty object schema if compilation fails on exotic schemas.
    public static func generationSchema(
        from inputSchema: MCP.Value,
        toolName: String,
        description: String? = nil
    ) -> GenerationSchema {
        let normalized = NormalizedToolSchema.from(
            inputSchema: inputSchema,
            toolName: toolName,
            description: description
        )
        return generationSchema(from: normalized)
    }

    /// Convert a `NormalizedToolSchema` into a compiled `GenerationSchema`.
    public static func generationSchema(from normalized: NormalizedToolSchema) -> GenerationSchema {
        var usedTypeNames: Set<String> = []
        var dependencies: [DynamicGenerationSchema] = []
        var addedDependencyRefs: Set<String> = []

        let rootTypeName = uniqueName(sanitize(normalized.rootName), used: &usedTypeNames)
        let rootDynamic = convertNode(
            normalized.root,
            suggestedName: rootTypeName,
            description: normalized.description,
            definitions: normalized.definitions,
            usedTypeNames: &usedTypeNames,
            dependencies: &dependencies,
            addedDependencyRefs: &addedDependencyRefs,
            isRootObject: true
        )

        do {
            return try GenerationSchema(root: rootDynamic, dependencies: dependencies)
        } catch {
            // Guaranteed-safe fallback so an exotic MCP tool never crashes tool registration
            let emptyRoot = DynamicGenerationSchema(
                name: rootTypeName,
                description: normalized.description,
                properties: []
            )
            return (try? GenerationSchema(root: emptyRoot, dependencies: []))
                ?? GeneratedContent.generationSchema
        }
    }

    // MARK: - Recursive Node Conversion

    private static func convertNode(
        _ node: NormalizedSchemaNode,
        suggestedName: String,
        description: String?,
        definitions: [String: NormalizedSchemaNode],
        usedTypeNames: inout Set<String>,
        dependencies: inout [DynamicGenerationSchema],
        addedDependencyRefs: inout Set<String>,
        isRootObject: Bool = false
    ) -> DynamicGenerationSchema {
        switch node {
        case .object(let properties, _):
            let schemaName = isRootObject ? suggestedName : uniqueName(suggestedName, used: &usedTypeNames)
            let dynamicProps = properties.map { prop in
                let childName = sanitize("\(schemaName)_\(prop.name)")
                let childSchema = convertNode(
                    prop.node,
                    suggestedName: childName,
                    description: prop.description,
                    definitions: definitions,
                    usedTypeNames: &usedTypeNames,
                    dependencies: &dependencies,
                    addedDependencyRefs: &addedDependencyRefs
                )
                return DynamicGenerationSchema.Property(
                    name: prop.name,
                    description: prop.description,
                    schema: childSchema,
                    isOptional: !prop.isRequired
                )
            }
            return DynamicGenerationSchema(
                name: schemaName,
                description: description,
                properties: dynamicProps
            )

        case .string(let enumValues):
            if let choices = enumValues, !choices.isEmpty {
                let enumName = uniqueName(suggestedName, used: &usedTypeNames)
                return DynamicGenerationSchema(
                    name: enumName,
                    description: description,
                    anyOf: choices
                )
            }
            return DynamicGenerationSchema(type: String.self)

        case .integer:
            return DynamicGenerationSchema(type: Int.self)

        case .number:
            return DynamicGenerationSchema(type: Double.self)

        case .boolean:
            return DynamicGenerationSchema(type: Bool.self)

        case .array(let items):
            let itemSchema = convertNode(
                items,
                suggestedName: "\(suggestedName)_item",
                description: nil,
                definitions: definitions,
                usedTypeNames: &usedTypeNames,
                dependencies: &dependencies,
                addedDependencyRefs: &addedDependencyRefs
            )
            return DynamicGenerationSchema(arrayOf: itemSchema)

        case .reference(let refName):
            guard let targetNode = definitions[refName] else {
                return DynamicGenerationSchema(type: String.self)
            }
            // Only named schemas (object / enum) can be referenced via `referenceTo:`;
            // inline primitive definitions directly.
            switch targetNode {
            case .object, .string(.some):
                let safeRefName = sanitize("def_\(refName)")
                if !addedDependencyRefs.contains(safeRefName) {
                    addedDependencyRefs.insert(safeRefName)
                    usedTypeNames.insert(safeRefName)
                    let depSchema = convertNode(
                        targetNode,
                        suggestedName: safeRefName,
                        description: nil,
                        definitions: definitions,
                        usedTypeNames: &usedTypeNames,
                        dependencies: &dependencies,
                        addedDependencyRefs: &addedDependencyRefs,
                        isRootObject: true
                    )
                    dependencies.append(depSchema)
                }
                return DynamicGenerationSchema(referenceTo: safeRefName)
            default:
                return convertNode(
                    targetNode,
                    suggestedName: suggestedName,
                    description: description,
                    definitions: definitions,
                    usedTypeNames: &usedTypeNames,
                    dependencies: &dependencies,
                    addedDependencyRefs: &addedDependencyRefs
                )
            }

        case .fallbackString:
            return DynamicGenerationSchema(type: String.self)
        }
    }

    private static func sanitize(_ raw: String) -> String {
        let mapped = raw.map { ch -> Character in
            (ch.isLetter || ch.isNumber || ch == "_") ? ch : "_"
        }
        let result = String(mapped)
        return result.isEmpty ? "Schema" : result
    }

    private static func uniqueName(_ base: String, used: inout Set<String>) -> String {
        if !used.contains(base) {
            used.insert(base)
            return base
        }
        var idx = 2
        while used.contains("\(base)_\(idx)") {
            idx += 1
        }
        let candidate = "\(base)_\(idx)"
        used.insert(candidate)
        return candidate
    }
}
#endif
