import SwiftUI

struct MCPServersView: View {
    @Bindable var viewModel: LocalMCPViewModel
    @State private var editingServer: MCPServerConfig?
    @State private var serverPendingDelete: MCPServerConfig?
    @State private var showingNewServerSheet = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Label("Enabled Tool Schema Budget", systemImage: "gauge.with.needle")
                            .font(.subheadline)
                        Spacer()
                        Text("~\(viewModel.estimatedToolPromptTokens) tok")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(viewModel.estimatedToolPromptTokens > 1200 ? .orange : .secondary)
                    }
                    Text("Only enabled tools are injected into the system prompt. Toggle unused tools off to keep the 4k context lean.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if viewModel.settings.selectedProvider == .appleFoundationModel && viewModel.enabledTools.count > 5 {
                        Label(
                            "Apple Intelligence works best with 3–5 enabled tools at a time (\(viewModel.enabledTools.count) currently enabled).",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }
                }

                if viewModel.servers.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("No MCP Servers Configured")
                                .font(.headline)
                            Text("Tap + to add a remote Streamable HTTP MCP server (such as Cloud Run or a LAN/Tailscale endpoint).")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 8)
                    }
                } else {
                    ForEach(viewModel.servers) { server in
                        serverSection(server)
                    }
                }
            }
            .navigationTitle("MCP Servers")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingNewServerSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add MCP Server")
                }
            }
            .sheet(isPresented: $showingNewServerSheet) {
                MCPServerEditorSheet(
                    existing: nil,
                    hasExistingToken: false,
                    onSave: { config, token in
                        viewModel.addOrUpdateServer(config, bearerToken: token)
                    },
                    onDelete: nil
                )
            }
            .sheet(item: $editingServer) { server in
                let hasToken = server.hasBearerToken
                    || (viewModel.secretStore.loadSecret(forAccount: server.id.uuidString)?.isEmpty == false)
                MCPServerEditorSheet(
                    existing: server,
                    hasExistingToken: hasToken,
                    onSave: { config, token in
                        viewModel.addOrUpdateServer(config, bearerToken: token)
                    },
                    onDelete: { serverToDelete in
                        viewModel.deleteServer(serverToDelete)
                    }
                )
            }
            .confirmationDialog(
                "Delete \(serverPendingDelete?.name ?? "Server")?",
                isPresented: Binding(
                    get: { serverPendingDelete != nil },
                    set: { if !$0 { serverPendingDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Delete Server", role: .destructive) {
                    if let target = serverPendingDelete {
                        viewModel.deleteServer(target)
                    }
                    serverPendingDelete = nil
                }
                Button("Cancel", role: .cancel) {
                    serverPendingDelete = nil
                }
            } message: {
                Text("This removes the server configuration and its saved Keychain token.")
            }
        }
    }

    @ViewBuilder
    private func serverSection(_ server: MCPServerConfig) -> some View {
        let tools = viewModel.discoveredToolsByServer[server.id] ?? []
        let enabledToolCount = tools.filter(\.isEnabled).count
        let isTesting = viewModel.testingServerIDs.contains(server.id)
        let latency = viewModel.serverLatencyMs[server.id]
        let errorMsg = viewModel.serverErrors[server.id]
        let status = connectionStatus(server: server, isTesting: isTesting, latency: latency, errorMsg: errorMsg, hasDiscovered: viewModel.discoveredToolsByServer[server.id] != nil)

        Section {
            Toggle(
                isOn: Binding(
                    get: { server.isEnabled },
                    set: { viewModel.setServerEnabled(server, enabled: $0) }
                )
            ) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(server.name)
                            .font(.headline)
                        Text(status.label)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(status.color.opacity(0.14))
                            .foregroundStyle(status.color)
                            .clipShape(Capsule())
                    }
                    Text(server.endpointURL)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)

                    HStack(spacing: 6) {
                        if let latency, errorMsg == nil {
                            Text("\(latency) ms")
                                .foregroundStyle(.green)
                        }
                        if !tools.isEmpty {
                            Text("\(enabledToolCount)/\(tools.count) tools enabled")
                                .foregroundStyle(.secondary)
                        } else if server.hasBearerToken {
                            Text("Keychain token")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption.monospacedDigit())
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(role: .destructive) {
                    serverPendingDelete = server
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }

            HStack(spacing: 16) {
                Button {
                    Task { await viewModel.testConnection(for: server) }
                } label: {
                    if isTesting {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Testing…")
                        }
                    } else {
                        Label("Test", systemImage: "bolt.horizontal.circle")
                    }
                }
                .disabled(isTesting)

                Spacer()

                Button {
                    editingServer = server
                } label: {
                    Label("Edit", systemImage: "pencil")
                }
            }
            .font(.subheadline)
            .buttonStyle(.borderless)

            if let errorMsg {
                Text(errorMsg)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if server.isEnabled && !tools.isEmpty {
                ForEach(tools) { tool in
                    Toggle(
                        isOn: Binding(
                            get: { tool.isEnabled },
                            set: { viewModel.toggleTool(serverID: server.id, toolName: tool.name, enabled: $0) }
                        )
                    ) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(tool.name)
                                    .font(.subheadline.weight(.medium))
                                Text(tool.safety.badgeLabel)
                                    .font(.caption2)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(safetyColor(tool.safety).opacity(0.14))
                                    .foregroundStyle(safetyColor(tool.safety))
                                    .clipShape(Capsule())
                            }
                            if let desc = tool.description, !desc.isEmpty {
                                Text(desc)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                }
            }
        }
    }

    private func connectionStatus(
        server: MCPServerConfig,
        isTesting: Bool,
        latency: Int?,
        errorMsg: String?,
        hasDiscovered: Bool
    ) -> (label: String, color: Color) {
        if !server.isEnabled {
            return ("Disabled", .secondary)
        }
        if isTesting {
            return ("Testing", .blue)
        }
        if errorMsg != nil {
            return ("Error", .red)
        }
        if latency != nil || hasDiscovered {
            return ("Connected", .green)
        }
        return ("Not Tested", .orange)
    }

    private func safetyColor(_ safety: ToolSafetyClassification) -> Color {
        switch safety {
        case .readOnly: return .green
        case .requiresApproval: return .orange
        case .destructive: return .red
        }
    }
}

private struct MCPServerEditorSheet: View {
    private enum TokenMode {
        case keepExisting
        case replace
        case clear
    }

    @Environment(\.dismiss) private var dismiss

    let existing: MCPServerConfig?
    let hasExistingToken: Bool
    let onSave: (MCPServerConfig, String?) -> Void
    let onDelete: ((MCPServerConfig) -> Void)?

    @State private var name: String
    @State private var endpointURL: String
    @State private var bearerToken: String
    @State private var tokenMode: TokenMode
    @State private var headerKey: String
    @State private var headerValue: String
    @State private var customHeaders: [String: String]
    @State private var showingDeleteConfirmation = false

    init(
        existing: MCPServerConfig?,
        hasExistingToken: Bool,
        onSave: @escaping (MCPServerConfig, String?) -> Void,
        onDelete: ((MCPServerConfig) -> Void)?
    ) {
        self.existing = existing
        self.hasExistingToken = hasExistingToken
        self.onSave = onSave
        self.onDelete = onDelete
        _name = State(initialValue: existing?.name ?? "")
        _endpointURL = State(initialValue: existing?.endpointURL ?? "https://")
        _bearerToken = State(initialValue: "")
        _tokenMode = State(initialValue: hasExistingToken ? .keepExisting : .replace)
        _headerKey = State(initialValue: "")
        _headerValue = State(initialValue: "")
        _customHeaders = State(initialValue: existing?.customHeaders ?? [:])
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Server") {
                    TextField("Name (e.g. Vedic MCP)", text: $name)
                    TextField("Endpoint URL (https://.../mcp)", text: $endpointURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section {
                    if hasExistingToken && tokenMode == .keepExisting {
                        HStack {
                            Label("Saved in Keychain", systemImage: "key.fill")
                                .font(.subheadline)
                                .foregroundStyle(.green)
                            Spacer()
                            Button("Replace") {
                                bearerToken = ""
                                tokenMode = .replace
                            }
                            .buttonStyle(.borderless)
                            Button("Clear", role: .destructive) {
                                bearerToken = ""
                                tokenMode = .clear
                            }
                            .buttonStyle(.borderless)
                        }
                    } else if hasExistingToken && tokenMode == .clear {
                        HStack {
                            Text("Token will be cleared on Save.")
                                .font(.subheadline)
                                .foregroundStyle(.orange)
                            Spacer()
                            Button("Keep Existing") {
                                bearerToken = ""
                                tokenMode = .keepExisting
                            }
                            .buttonStyle(.borderless)
                        }
                    } else {
                        SecureField("Bearer Token (stored in Keychain)", text: $bearerToken)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if hasExistingToken {
                            Button("Keep Existing Token") {
                                bearerToken = ""
                                tokenMode = .keepExisting
                            }
                            .font(.caption)
                        }
                    }
                } header: {
                    Text("Authentication (Optional)")
                } footer: {
                    Text("Stored securely in the iOS Keychain and injected via Authorization header.")
                }

                Section("Custom Headers (Optional)") {
                    ForEach(customHeaders.keys.sorted(), id: \.self) { key in
                        HStack(spacing: 8) {
                            Text(key)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            TextField(
                                "Value",
                                text: Binding(
                                    get: { customHeaders[key] ?? "" },
                                    set: { customHeaders[key] = $0 }
                                )
                            )
                            .font(.caption)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        }
                    }
                    .onDelete { offsets in
                        let keys = customHeaders.keys.sorted()
                        for idx in offsets {
                            customHeaders.removeValue(forKey: keys[idx])
                        }
                    }

                    HStack {
                        TextField("Header Name", text: $headerKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("Value", text: $headerValue)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("Add") {
                            let k = headerKey.trimmingCharacters(in: .whitespacesAndNewlines)
                            let v = headerValue.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !k.isEmpty, !v.isEmpty else { return }
                            customHeaders[k] = v
                            headerKey = ""
                            headerValue = ""
                        }
                        .disabled(headerKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                if let existing, let onDelete {
                    Section {
                        Button("Delete Server", role: .destructive) {
                            showingDeleteConfirmation = true
                        }
                    }
                    .confirmationDialog(
                        "Delete \(existing.name)?",
                        isPresented: $showingDeleteConfirmation,
                        titleVisibility: .visible
                    ) {
                        Button("Delete Server", role: .destructive) {
                            onDelete(existing)
                            dismiss()
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This removes the server configuration and its saved Keychain token.")
                    }
                }
            }
            .navigationTitle(existing == nil ? "Add MCP Server" : "Edit MCP Server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let resolvedToken: String?
                        let hasBearer: Bool
                        switch tokenMode {
                        case .keepExisting:
                            resolvedToken = nil
                            hasBearer = true
                        case .clear:
                            resolvedToken = ""
                            hasBearer = false
                        case .replace:
                            let trimmed = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
                            resolvedToken = trimmed
                            hasBearer = !trimmed.isEmpty
                        }

                        let cleanedHeaders = customHeaders.filter {
                            !$0.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                && !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        }

                        let config = MCPServerConfig(
                            id: existing?.id ?? UUID(),
                            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                            endpointURL: endpointURL.trimmingCharacters(in: .whitespacesAndNewlines),
                            isEnabled: existing?.isEnabled ?? true,
                            customHeaders: cleanedHeaders,
                            disabledToolNames: existing?.disabledToolNames ?? [],
                            hasBearerToken: hasBearer
                        )
                        onSave(config, resolvedToken)
                        dismiss()
                    }
                    .disabled(
                        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || URL(string: endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)) == nil
                    )
                }
            }
        }
    }
}
