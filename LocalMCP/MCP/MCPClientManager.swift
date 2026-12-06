import Foundation
import MCP

public enum MCPClientError: LocalizedError, Equatable, Sendable {
    case invalidEndpoint(String)
    case serverNotConnected(String)
    case toolNotFound(String)
    case toolTimeout(name: String, seconds: TimeInterval)
    case ambiguousToolName(String)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint(let url):
            return "Invalid MCP server URL: \(url)"
        case .serverNotConnected(let name):
            return "MCP server '\(name)' is not connected."
        case .toolNotFound(let name):
            return "MCP tool '\(name)' was not found on any connected server."
        case .toolTimeout(let name, let seconds):
            return "MCP tool '\(name)' timed out after \(Int(seconds))s."
        case .ambiguousToolName(let name):
            return "Tool '\(name)' exists on multiple servers; qualify it or disable duplicates."
        }
    }
}

public struct ConnectionTestResult: Sendable {
    public let serverName: String
    public let tools: [DiscoveredTool]
    public let latencyMs: Int
    public let errorMessage: String?

    public var succeeded: Bool { errorMessage == nil }
}

/// Manages connections, tool discovery, Keychain-backed request headers, timeouts, and execution
/// across one or more remote Streamable HTTP MCP servers (or injected `InMemoryTransport` in tests).
public actor MCPClientManager: ToolProvider {
    private struct ConnectedServer {
        var config: MCPServerConfig
        var client: Client
        var tools: [DiscoveredTool]
    }

    private let secretStore: any SecretStore
    private let truncator: ResponseTruncator
    private var connections: [UUID: ConnectedServer] = [:]

    public init(
        secretStore: any SecretStore = KeychainSecretStore(),
        truncator: ResponseTruncator = ResponseTruncator()
    ) {
        self.secretStore = secretStore
        self.truncator = truncator
    }

    // MARK: - Transport & Request Modifier

    /// Build the `requestModifier` closure that injects `Authorization: Bearer <token>` from
    /// `secretStore` (if present) and any configured custom headers onto outgoing `URLRequest`s.
    public nonisolated func makeRequestModifier(
        for server: MCPServerConfig
    ) -> @Sendable (URLRequest) -> URLRequest {
        let token = secretStore.loadSecret(forAccount: server.id.uuidString)
        let customHeaders = server.customHeaders
        return { request in
            var modified = request
            for (header, value) in customHeaders where !header.isEmpty {
                modified.setValue(value, forHTTPHeaderField: header)
            }
            if let token, !token.isEmpty {
                modified.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            return modified
        }
    }

    /// Build a Streamable HTTP transport (`streaming: true`, MCP `2025-11-25`) for a remote server.
    public nonisolated func buildHTTPTransport(
        for server: MCPServerConfig,
        streaming: Bool = true,
        timeoutSeconds: TimeInterval = 20
    ) throws -> HTTPClientTransport {
        guard let url = server.url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw MCPClientError.invalidEndpoint(server.endpointURL)
        }
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = max(60, timeoutSeconds * 3)

        return HTTPClientTransport(
            endpoint: url,
            configuration: config,
            streaming: streaming,
            requestModifier: makeRequestModifier(for: server)
        )
    }

    // MARK: - Connection Lifecycle

    /// Connect to `server` (using `transportOverride` in unit tests, or Streamable HTTP in production),
    /// run `listTools()` with pagination, and cache discovered tools.
    @discardableResult
    public func connect(
        server: MCPServerConfig,
        transportOverride: (any Transport)? = nil,
        streaming: Bool = true,
        timeoutSeconds: TimeInterval = 20
    ) async throws -> [DiscoveredTool] {
        await disconnect(serverID: server.id)

        let transport: any Transport
        if let transportOverride {
            transport = transportOverride
        } else {
            transport = try buildHTTPTransport(
                for: server,
                streaming: streaming,
                timeoutSeconds: timeoutSeconds
            )
        }

        let client = Client(name: "HearthMCP", version: "1.0.0")
        try await withTimeout(seconds: timeoutSeconds, operationName: "connect(\(server.name))") {
            _ = try await client.connect(transport: transport)
        }

        let discovered = try await fetchAllTools(client: client, server: server, timeoutSeconds: timeoutSeconds)
        connections[server.id] = ConnectedServer(config: server, client: client, tools: discovered)
        return discovered
    }

    public func disconnect(serverID: UUID) async {
        guard let existing = connections.removeValue(forKey: serverID) else { return }
        await existing.client.disconnect()
    }

    public func disconnectAll() async {
        let existing = connections
        connections.removeAll()
        for (_, entry) in existing {
            await entry.client.disconnect()
        }
    }

    public func isConnected(serverID: UUID) -> Bool {
        connections[serverID] != nil
    }

    /// Test connecting to a server, measure round-trip latency, and return discovered tools.
    public func testConnection(
        server: MCPServerConfig,
        transportOverride: (any Transport)? = nil,
        timeoutSeconds: TimeInterval = 20
    ) async -> ConnectionTestResult {
        let start = DispatchTime.now().uptimeNanoseconds
        do {
            let tools = try await connect(
                server: server,
                transportOverride: transportOverride,
                timeoutSeconds: timeoutSeconds
            )
            let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
            return ConnectionTestResult(
                serverName: server.name,
                tools: tools,
                latencyMs: elapsedMs,
                errorMessage: nil
            )
        } catch {
            let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
            return ConnectionTestResult(
                serverName: server.name,
                tools: [],
                latencyMs: elapsedMs,
                errorMessage: error.localizedDescription
            )
        }
    }

    /// Update per-tool enabled/disabled state without reconnecting.
    public func updateConfig(_ server: MCPServerConfig) {
        guard var entry = connections[server.id] else { return }
        entry.config = server
        entry.tools = entry.tools.map { tool in
            var copy = tool
            copy.isEnabled = !server.disabledToolNames.contains(tool.name)
            return copy
        }
        connections[server.id] = entry
    }

    // MARK: - Tool Discovery & Execution

    public func availableTools() async -> [DiscoveredTool] {
        connections.values
            .sorted { $0.config.name.localizedCaseInsensitiveCompare($1.config.name) == .orderedAscending }
            .flatMap(\.tools)
    }

    public func tools(for serverID: UUID) -> [DiscoveredTool] {
        connections[serverID]?.tools ?? []
    }

    public func findTool(named name: String, serverID: UUID? = nil) -> DiscoveredTool? {
        if let serverID {
            return connections[serverID]?.tools.first { $0.name == name }
        }
        return connections.values.flatMap(\.tools).first { $0.name == name }
    }

    public func executeTool(
        name: String,
        serverID: UUID? = nil,
        arguments: [String: MCP.Value] = [:],
        timeoutSeconds: TimeInterval = 20,
        maxResultChars: Int = ResponseTruncator.defaultMaxChars
    ) async throws -> ToolExecutionResult {
        let targetEntry: ConnectedServer
        if let serverID {
            guard let entry = connections[serverID] else {
                throw MCPClientError.serverNotConnected(serverID.uuidString)
            }
            guard entry.tools.contains(where: { $0.name == name }) else {
                throw MCPClientError.toolNotFound(name)
            }
            targetEntry = entry
        } else {
            let matches = connections.values.filter { entry in
                entry.tools.contains(where: { $0.name == name && $0.isEnabled })
            }
            if let first = matches.first {
                targetEntry = first
            } else if let anyMatch = connections.values.first(where: { entry in
                entry.tools.contains(where: { $0.name == name })
            }) {
                targetEntry = anyMatch
            } else {
                throw MCPClientError.toolNotFound(name)
            }
        }

        let start = DispatchTime.now().uptimeNanoseconds
        let (contents, isError) = try await withTimeout(
            seconds: timeoutSeconds,
            operationName: name,
            isToolCall: true
        ) {
            try await targetEntry.client.callTool(
                name: name,
                arguments: arguments.isEmpty ? nil : arguments
            )
        }
        let durationMs = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)

        let rawText = truncator.flattenContent(contents)
        let (truncatedText, wasTruncated, originalCount) = truncator.truncate(
            rawText,
            maxChars: maxResultChars
        )

        return ToolExecutionResult(
            toolName: name,
            serverName: targetEntry.config.name,
            rawText: rawText,
            truncatedText: truncatedText,
            wasTruncated: wasTruncated,
            originalCharCount: originalCount,
            isError: isError ?? false,
            durationMs: durationMs
        )
    }

    // MARK: - Helpers

    private func fetchAllTools(
        client: Client,
        server: MCPServerConfig,
        timeoutSeconds: TimeInterval
    ) async throws -> [DiscoveredTool] {
        var collected: [DiscoveredTool] = []
        var cursor: String? = nil

        repeat {
            let currentCursor = cursor
            let (page, nextCursor) = try await withTimeout(
                seconds: timeoutSeconds,
                operationName: "listTools(\(server.name))"
            ) {
                try await client.listTools(cursor: currentCursor)
            }
            for tool in page {
                let enabled = !server.disabledToolNames.contains(tool.name)
                collected.append(
                    DiscoveredTool(
                        serverID: server.id,
                        serverName: server.name,
                        tool: tool,
                        isEnabled: enabled
                    )
                )
            }
            cursor = nextCursor
        } while cursor != nil

        return collected
    }

    private func withTimeout<T: Sendable>(
        seconds: TimeInterval,
        operationName: String,
        isToolCall: Bool = false,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                if isToolCall {
                    throw MCPClientError.toolTimeout(name: operationName, seconds: seconds)
                } else {
                    throw MCPClientError.toolTimeout(name: operationName, seconds: seconds)
                }
            }
            guard let first = try await group.next() else {
                throw CancellationError()
            }
            group.cancelAll()
            return first
        }
    }
}
