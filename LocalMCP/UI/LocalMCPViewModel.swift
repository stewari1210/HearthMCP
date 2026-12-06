import Foundation
import MCP
import Observation
import SwiftUI

struct ChatMessage: Identifiable, Equatable {
    enum Role: Equatable {
        case user
        case assistant
    }

    let id: UUID
    let role: Role
    var text: String
    var toolRecords: [ToolCallRecord]
    var diagnostics: RuntimeDiagnostics?
    var stoppedByMaxSteps: Bool = false
    var wasCancelled: Bool = false
    var didTrimContext: Bool = false
    var errorMessage: String?

    init(
        id: UUID = UUID(),
        role: Role,
        text: String,
        toolRecords: [ToolCallRecord] = [],
        diagnostics: RuntimeDiagnostics? = nil,
        stoppedByMaxSteps: Bool = false,
        wasCancelled: Bool = false,
        didTrimContext: Bool = false,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.toolRecords = toolRecords
        self.diagnostics = diagnostics
        self.stoppedByMaxSteps = stoppedByMaxSteps
        self.wasCancelled = wasCancelled
        self.didTrimContext = didTrimContext
        self.errorMessage = errorMessage
    }
}

enum TurnPhase: Equatable {
    case idle
    case loadingModel
    case readingPrompt
    case streaming
    case callingTool(String)
    case awaitingApproval(String)

    var label: String {
        switch self {
        case .idle: return ""
        case .loadingModel: return "Loading model…"
        case .readingPrompt: return "Reading prompt…"
        case .streaming: return "Generating…"
        case .callingTool(let name): return "Calling \(name)…"
        case .awaitingApproval(let name): return "Awaiting approval for \(name)…"
        }
    }
}

struct PendingToolApproval: Identifiable {
    let id = UUID()
    let tool: DiscoveredTool
    let call: ParsedToolCall
    let argumentsJSON: String
    private var continuation: CheckedContinuation<ToolApprovalDecision, Never>?

    init(
        tool: DiscoveredTool,
        call: ParsedToolCall,
        argumentsJSON: String,
        continuation: CheckedContinuation<ToolApprovalDecision, Never>
    ) {
        self.tool = tool
        self.call = call
        self.argumentsJSON = argumentsJSON
        self.continuation = continuation
    }

    mutating func resolve(_ decision: ToolApprovalDecision) {
        guard let cont = continuation else { return }
        continuation = nil
        cont.resume(returning: decision)
    }
}

@MainActor
@Observable
final class LocalMCPViewModel {
    private enum StorageKeys {
        static let servers = "hearthmcp.servers.v1"
        static let settings = "hearthmcp.runtimeSettings.v1"
    }

    // MARK: - Core Services
    let secretStore = KeychainSecretStore()
    let clientManager: MCPClientManager
    let formatter = ToolSchemaFormatter()

    #if canImport(LiteRTLM)
    let engineManager = LiteRTLEngineManager()
    #endif

    private var _appleManager: (any Sendable)?

    #if canImport(FoundationModels)
    @available(iOS 26.0, macOS 26.0, *)
    private var appleManager: AppleFoundationModelManager {
        if let existing = _appleManager as? AppleFoundationModelManager {
            return existing
        }
        let created = AppleFoundationModelManager()
        _appleManager = created
        return created
    }
    #endif

    // MARK: - Persisted State
    var servers: [MCPServerConfig] = [] {
        didSet { saveServers() }
    }
    var settings: RuntimeSettings {
        didSet {
            saveSettings()
            if oldValue.selectedProvider != settings.selectedProvider {
                handleProviderSwitch(from: oldValue.selectedProvider, to: settings.selectedProvider)
            }
        }
    }

    // MARK: - Runtime & Model State
    var locatedModel: ModelLocator.LocatedModel?
    var availableDocumentsModels: [ModelLocator.LocatedModel] = []
    var isModelLoaded: Bool = false
    var appleAvailabilityStatus: FoundationModelAvailabilityStatus = .unavailable(
        reason: "Requires iOS 26 or later with Apple Intelligence."
    )
    var sha256Status: String?
    var isVerifyingSHA: Bool = false

    // MARK: - MCP Discovery State
    var discoveredToolsByServer: [UUID: [DiscoveredTool]] = [:]
    var serverLatencyMs: [UUID: Int] = [:]
    var serverErrors: [UUID: String] = [:]
    var testingServerIDs: Set<UUID> = []

    // MARK: - Chat State
    var messages: [ChatMessage] = []
    var inputText: String = ""
    var turnPhase: TurnPhase = .idle
    var isGenerating: Bool = false
    var pendingApproval: PendingToolApproval?
    var lastDiagnostics: RuntimeDiagnostics = RuntimeDiagnostics()

    private var activeGenerationTask: Task<Void, Never>?
    private var needsConversationReset: Bool = true

    init() {
        self.clientManager = MCPClientManager(secretStore: secretStore)

        if let data = UserDefaults.standard.data(forKey: StorageKeys.settings),
           let decoded = try? JSONDecoder().decode(RuntimeSettings.self, from: data) {
            self.settings = decoded
        } else {
            self.settings = RuntimeSettings()
        }

        if let data = UserDefaults.standard.data(forKey: StorageKeys.servers),
           let decoded = try? JSONDecoder().decode([MCPServerConfig].self, from: data) {
            self.servers = decoded
        } else {
            self.servers = []
        }

        refreshModels()
        refreshAppleAvailability()
    }

    // MARK: - Derived Summaries

    var connectedServerCount: Int {
        servers.filter { $0.isEnabled && serverErrors[$0.id] == nil && discoveredToolsByServer[$0.id] != nil }.count
    }

    var allDiscoveredTools: [DiscoveredTool] {
        servers
            .filter(\.isEnabled)
            .flatMap { discoveredToolsByServer[$0.id] ?? [] }
    }

    var enabledTools: [DiscoveredTool] {
        allDiscoveredTools.filter(\.isEnabled)
    }

    var estimatedToolPromptTokens: Int {
        formatter.estimateTokens(for: enabledTools)
    }

    var canSendMessages: Bool {
        switch settings.selectedProvider {
        case .litertLM:
            return locatedModel != nil
        case .appleFoundationModel:
            return appleAvailabilityStatus.isAvailable
        }
    }

    var navModelLabel: String {
        switch settings.selectedProvider {
        case .litertLM:
            guard let fileName = locatedModel?.fileName else {
                return "No Model Selected"
            }
            return Self.formatModelDisplayName(fileName)
        case .appleFoundationModel:
            return "Apple Intelligence"
        }
    }

    var navMCPLabel: String {
        let enabledCount = enabledTools.count
        let srvCount = connectedServerCount
        if srvCount == 0 {
            return "No MCP servers"
        }
        let tokens = estimatedToolPromptTokens
        let tokenLabel: String
        if tokens >= 1000 {
            tokenLabel = String(format: "~%.1fk tok", Double(tokens) / 1000.0)
        } else {
            tokenLabel = "~\(tokens) tok"
        }
        return "\(srvCount) MCP · \(enabledCount) tool\(enabledCount == 1 ? "" : "s") · \(tokenLabel)"
    }

    private static func formatModelDisplayName(_ fileName: String) -> String {
        var base = fileName
        for ext in [".litertlm", ".gguf", ".bin"] {
            if base.lowercased().hasSuffix(ext) {
                base = String(base.dropLast(ext.count))
                break
            }
        }
        // Strip common "-it" / "_it" suffix at the end
        if base.lowercased().hasSuffix("-it") || base.lowercased().hasSuffix("_it") {
            base = String(base.dropLast(3))
        }
        let tokens = base.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)
        let formatted = tokens.map { token -> String in
            let upper = token.uppercased()
            // Preserve size/quant identifiers like E4B, E2B, 4B, 27B, FP32, IT
            if upper.range(of: #"^E?\d+B$"#, options: .regularExpression) != nil || upper == "FP32" || upper == "FP16" {
                return upper
            }
            if token.allSatisfy(\.isNumber) {
                return token
            }
            return token.prefix(1).uppercased() + token.dropFirst().lowercased()
        }
        let joined = formatted.joined(separator: " ")
        return joined.isEmpty ? fileName : joined
    }

    // MARK: - Model Management

    func refreshAppleAvailability() {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            let manager = appleManager
            Task {
                let status = await manager.availabilityStatus()
                await MainActor.run {
                    self.appleAvailabilityStatus = status
                }
            }
            return
        }
        #endif
        appleAvailabilityStatus = .unavailable(reason: "Requires iOS 26 or later with Apple Intelligence.")
    }

    private func handleProviderSwitch(from oldProvider: InferenceProvider, to newProvider: InferenceProvider) {
        needsConversationReset = true
        if newProvider == .appleFoundationModel {
            // Immediately free ~1.2 GB Metal footprint when switching away from LiteRT-LM
            unloadModel()
            refreshAppleAvailability()
        } else {
            #if canImport(FoundationModels)
            if #available(iOS 26.0, macOS 26.0, *) {
                let manager = appleManager
                Task {
                    await manager.invalidateSession()
                }
            }
            #endif
        }
    }

    func refreshModels() {
        availableDocumentsModels = ModelLocator.discoverInDocuments()
        locatedModel = ModelLocator.locateActiveModel()
        #if canImport(LiteRTLM)
        Task {
            await engineManager.setModel(locatedModel)
            isModelLoaded = await engineManager.isModelLoaded()
        }
        #endif
    }

    func selectFilesPickerModel(_ url: URL) {
        do {
            let saved = try ModelLocator.saveBookmark(for: url)
            locatedModel = saved
            sha256Status = nil
            needsConversationReset = true
            #if canImport(LiteRTLM)
            Task {
                await engineManager.setModel(saved)
                isModelLoaded = await engineManager.isModelLoaded()
            }
            #endif
        } catch {
            sha256Status = "Could not bookmark file: \(error.localizedDescription)"
        }
    }

    func forgetSelectedModel() {
        ModelLocator.clearBookmark()
        sha256Status = nil
        needsConversationReset = true
        refreshModels()
        refreshAppleAvailability()
    }

    func unloadModel() {
        cancelGeneration()
        #if canImport(LiteRTLM)
        Task {
            await engineManager.unloadModel()
            isModelLoaded = false
            lastDiagnostics = await engineManager.currentDiagnostics()
        }
        #endif
    }

    func verifyModelSHA256() {
        guard let model = locatedModel, !isVerifyingSHA else { return }
        isVerifyingSHA = true
        sha256Status = "Computing SHA-256…"
        Task {
            let result = await Task.detached(priority: .utility) { () -> String in
                do {
                    let digest = try ModelLocator.sha256(of: model.url, isSecurityScoped: model.isSecurityScoped)
                    return "SHA-256: \(digest)"
                } catch {
                    return "Verification failed: \(error.localizedDescription)"
                }
            }.value
            self.sha256Status = result
            self.isVerifyingSHA = false
        }
    }

    // MARK: - MCP Server Management

    func addOrUpdateServer(_ server: MCPServerConfig, bearerToken: String?) {
        var updated = server
        if let token = bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if token.isEmpty {
                secretStore.deleteSecret(forAccount: server.id.uuidString)
                updated.hasBearerToken = false
            } else {
                try? secretStore.saveSecret(token, forAccount: server.id.uuidString)
                updated.hasBearerToken = true
            }
        }

        if let idx = servers.firstIndex(where: { $0.id == updated.id }) {
            servers[idx] = updated
        } else {
            servers.append(updated)
        }

        Task {
            await clientManager.updateConfig(updated)
            if updated.isEnabled {
                await testConnection(for: updated)
            } else {
                await clientManager.disconnect(serverID: updated.id)
                discoveredToolsByServer.removeValue(forKey: updated.id)
            }
            await invalidateConversationOnly()
        }
    }

    func deleteServer(_ server: MCPServerConfig) {
        secretStore.deleteSecret(forAccount: server.id.uuidString)
        servers.removeAll { $0.id == server.id }
        discoveredToolsByServer.removeValue(forKey: server.id)
        serverLatencyMs.removeValue(forKey: server.id)
        serverErrors.removeValue(forKey: server.id)
        Task {
            await clientManager.disconnect(serverID: server.id)
            await invalidateConversationOnly()
        }
    }

    func setServerEnabled(_ server: MCPServerConfig, enabled: Bool) {
        guard let idx = servers.firstIndex(where: { $0.id == server.id }) else { return }
        servers[idx].isEnabled = enabled
        let updated = servers[idx]
        Task {
            if enabled {
                await testConnection(for: updated)
            } else {
                await clientManager.disconnect(serverID: updated.id)
                serverErrors.removeValue(forKey: updated.id)
            }
            await invalidateConversationOnly()
        }
    }

    func toggleTool(serverID: UUID, toolName: String, enabled: Bool) {
        guard let idx = servers.firstIndex(where: { $0.id == serverID }) else { return }
        if enabled {
            servers[idx].disabledToolNames.remove(toolName)
        } else {
            servers[idx].disabledToolNames.insert(toolName)
        }
        let updated = servers[idx]

        if var tools = discoveredToolsByServer[serverID],
           let tIdx = tools.firstIndex(where: { $0.name == toolName }) {
            tools[tIdx].isEnabled = enabled
            discoveredToolsByServer[serverID] = tools
        }

        Task {
            await clientManager.updateConfig(updated)
            await invalidateConversationOnly()
        }
    }

    func testConnection(for server: MCPServerConfig) async {
        testingServerIDs.insert(server.id)
        defer { testingServerIDs.remove(server.id) }

        let result = await clientManager.testConnection(
            server: server,
            timeoutSeconds: settings.toolTimeoutSeconds
        )
        serverLatencyMs[server.id] = result.latencyMs
        if let err = result.errorMessage {
            serverErrors[server.id] = err
        } else {
            serverErrors.removeValue(forKey: server.id)
            discoveredToolsByServer[server.id] = result.tools
        }
        await invalidateConversationOnly()
    }

    func connectEnabledServersOnLaunch() async {
        for server in servers where server.isEnabled {
            await testConnection(for: server)
        }
    }

    private func invalidateConversationOnly() async {
        needsConversationReset = true
        #if canImport(LiteRTLM)
        await engineManager.invalidateConversation()
        #endif
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            await appleManager.invalidateSession()
        }
        #endif
    }

    // MARK: - Chat & Agent Loop Execution

    func sendCurrentMessage() {
        let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isGenerating, canSendMessages else { return }

        inputText = ""
        messages.append(ChatMessage(role: .user, text: trimmed))
        let assistantID = UUID()
        messages.append(ChatMessage(id: assistantID, role: .assistant, text: ""))

        isGenerating = true
        switch settings.selectedProvider {
        case .litertLM:
            turnPhase = isModelLoaded ? .readingPrompt : .loadingModel
        case .appleFoundationModel:
            turnPhase = .readingPrompt
        }

        let forceReset = needsConversationReset
        needsConversationReset = false

        activeGenerationTask = Task { [weak self] in
            guard let self else { return }
            await self.runAgentTurn(
                prompt: trimmed,
                assistantMessageID: assistantID,
                forceReset: forceReset
            )
        }
    }

    func cancelGeneration() {
        resolvePendingApproval(.deny)
        activeGenerationTask?.cancel()
        #if canImport(LiteRTLM)
        Task {
            await engineManager.cancelActiveGeneration()
        }
        #endif
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            let manager = appleManager
            Task {
                await manager.cancelActiveGeneration()
            }
        }
        #endif
    }

    func startNewChat() {
        cancelGeneration()
        messages.removeAll()
        needsConversationReset = true
        #if canImport(LiteRTLM)
        Task {
            await engineManager.invalidateConversation()
        }
        #endif
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            let manager = appleManager
            Task {
                await manager.resetSession()
            }
        }
        #endif
    }

    func resolvePendingApproval(_ decision: ToolApprovalDecision) {
        guard var pending = pendingApproval else { return }
        pendingApproval = nil
        pending.resolve(decision)
    }

    private func runAgentTurn(
        prompt: String,
        assistantMessageID: UUID,
        forceReset: Bool
    ) async {
        defer {
            resolvePendingApproval(.deny)
            isGenerating = false
            turnPhase = .idle
            activeGenerationTask = nil
        }

        if settings.selectedProvider == .appleFoundationModel {
            await runAppleFoundationTurn(
                prompt: prompt,
                assistantMessageID: assistantMessageID,
                forceReset: forceReset
            )
            return
        }

        #if canImport(LiteRTLM)
        do {
            await engineManager.setModel(locatedModel)
            let controller = AgentLoopController(
                driver: engineManager,
                toolProvider: clientManager
            )

            let historyTurns = completedTurns(beforeAssistantID: assistantMessageID)
            let result = try await controller.runTurn(
                userMessage: prompt,
                completedTurns: historyTurns,
                settings: settings,
                forceResetSession: forceReset,
                onPartialText: { [weak self] partial in
                    await MainActor.run {
                        guard let self else { return }
                        self.isModelLoaded = true
                        self.turnPhase = .streaming
                        self.updateAssistantMessage(id: assistantMessageID) { msg in
                            msg.text = partial
                        }
                    }
                },
                onResetPartialText: { [weak self] in
                    await MainActor.run {
                        guard let self else { return }
                        self.turnPhase = .readingPrompt
                        self.updateAssistantMessage(id: assistantMessageID) { msg in
                            msg.text = ""
                        }
                    }
                },
                onToolRecordUpdate: { [weak self] record in
                    await MainActor.run {
                        guard let self else { return }
                        switch record.status {
                        case .pendingApproval:
                            self.turnPhase = .awaitingApproval(record.toolName)
                        case .running:
                            self.turnPhase = .callingTool(record.toolName)
                        default:
                            self.turnPhase = .readingPrompt
                        }
                        self.upsertToolRecord(record, for: assistantMessageID)
                    }
                },
                onApprovalNeeded: { [weak self] tool, call in
                    guard let self else { return .deny }
                    return await self.requestApprovalOnMainActor(tool: tool, call: call)
                }
            )

            isModelLoaded = await engineManager.isModelLoaded()
            lastDiagnostics = result.diagnostics
            updateAssistantMessage(id: assistantMessageID) { msg in
                if !result.finalText.isEmpty {
                    msg.text = result.finalText
                }
                msg.toolRecords = result.toolRecords
                msg.diagnostics = result.diagnostics
                msg.stoppedByMaxSteps = result.stoppedByMaxSteps
                msg.wasCancelled = result.wasCancelled
                msg.didTrimContext = result.didTrimContext
            }
        } catch {
            isModelLoaded = await engineManager.isModelLoaded()
            updateAssistantMessage(id: assistantMessageID) { msg in
                msg.errorMessage = error.localizedDescription
            }
        }
        #else
        updateAssistantMessage(id: assistantMessageID) { msg in
            msg.errorMessage = "LiteRTLM is only available on iOS arm64 devices."
        }
        #endif
    }

    private func runAppleFoundationTurn(
        prompt: String,
        assistantMessageID: UUID,
        forceReset: Bool
    ) async {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            do {
                let result = try await appleManager.runTurn(
                    userMessage: prompt,
                    tools: allDiscoveredTools,
                    toolProvider: clientManager,
                    settings: settings,
                    forceResetSession: forceReset,
                    onPartialText: { [weak self] delta in
                        await MainActor.run {
                            guard let self else { return }
                            self.turnPhase = .streaming
                            self.updateAssistantMessage(id: assistantMessageID) { msg in
                                msg.text += delta
                            }
                        }
                    },
                    onResetPartialText: { [weak self] in
                        await MainActor.run {
                            guard let self else { return }
                            self.turnPhase = .readingPrompt
                            self.updateAssistantMessage(id: assistantMessageID) { msg in
                                msg.text = ""
                            }
                        }
                    },
                    onToolRecordUpdate: { [weak self] record in
                        await MainActor.run {
                            guard let self else { return }
                            switch record.status {
                            case .pendingApproval:
                                self.turnPhase = .awaitingApproval(record.toolName)
                            case .running:
                                self.turnPhase = .callingTool(record.toolName)
                            default:
                                self.turnPhase = .readingPrompt
                            }
                            self.upsertToolRecord(record, for: assistantMessageID)
                        }
                    },
                    onApprovalNeeded: { [weak self] tool, call in
                        guard let self else { return .deny }
                        return await self.requestApprovalOnMainActor(tool: tool, call: call)
                    }
                )

                lastDiagnostics = result.diagnostics
                updateAssistantMessage(id: assistantMessageID) { msg in
                    if !result.finalText.isEmpty {
                        msg.text = result.finalText
                    }
                    msg.toolRecords = result.toolRecords
                    msg.diagnostics = result.diagnostics
                    msg.stoppedByMaxSteps = result.stoppedByMaxSteps
                    msg.wasCancelled = result.wasCancelled
                    msg.didTrimContext = result.didTrimContext
                }
            } catch {
                updateAssistantMessage(id: assistantMessageID) { msg in
                    msg.errorMessage = error.localizedDescription
                }
            }
            return
        }
        #endif

        updateAssistantMessage(id: assistantMessageID) { msg in
            msg.errorMessage = "Apple Intelligence requires iOS 26 or later on a supported device."
        }
    }

    private func requestApprovalOnMainActor(
        tool: DiscoveredTool,
        call: ParsedToolCall
    ) async -> ToolApprovalDecision {
        if Task.isCancelled { return .deny }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let argsJSON = (try? encoder.encode(call.arguments))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"

        return await withCheckedContinuation { continuation in
            self.pendingApproval = PendingToolApproval(
                tool: tool,
                call: call,
                argumentsJSON: argsJSON,
                continuation: continuation
            )
        }
    }

    private func completedTurns(beforeAssistantID assistantID: UUID) -> [ConversationTurn] {
        guard let targetIdx = messages.firstIndex(where: { $0.id == assistantID }) else {
            return []
        }
        // Exclude the current user message immediately preceding assistantID, if present.
        let cutoff = targetIdx > 0 && messages[targetIdx - 1].role == .user ? targetIdx - 1 : targetIdx
        var turns: [ConversationTurn] = []
        var pendingUser: String?
        for msg in messages[..<cutoff] {
            switch msg.role {
            case .user:
                pendingUser = msg.text
            case .assistant:
                if let userText = pendingUser,
                   !msg.text.isEmpty,
                   msg.errorMessage == nil,
                   !msg.wasCancelled {
                    turns.append(ConversationTurn(userText: userText, assistantText: msg.text))
                }
                pendingUser = nil
            }
        }
        return turns
    }

    private func updateAssistantMessage(id: UUID, mutate: (inout ChatMessage) -> Void) {
        guard let idx = messages.firstIndex(where: { $0.id == id }) else { return }
        mutate(&messages[idx])
    }

    private func upsertToolRecord(_ record: ToolCallRecord, for messageID: UUID) {
        guard let idx = messages.firstIndex(where: { $0.id == messageID }) else { return }
        if let rIdx = messages[idx].toolRecords.firstIndex(where: { $0.id == record.id }) {
            messages[idx].toolRecords[rIdx] = record
        } else {
            messages[idx].toolRecords.append(record)
        }
    }

    // MARK: - Persistence

    private func saveServers() {
        if let data = try? JSONEncoder().encode(servers) {
            UserDefaults.standard.set(data, forKey: StorageKeys.servers)
        }
    }

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: StorageKeys.settings)
        }
    }
}
