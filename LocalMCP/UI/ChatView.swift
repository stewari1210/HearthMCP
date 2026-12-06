import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct ChatView: View {
    @Bindable var viewModel: LocalMCPViewModel
    @Binding var selectedTab: AppTab
    @State private var copiedMessageID: UUID?
    @FocusState private var isInputFocused: Bool

    private func navigate(to tab: AppTab) {
        isInputFocused = false
        selectedTab = tab
    }

    var body: some View {
        NavigationStack {
            Group {
                if viewModel.messages.isEmpty {
                    emptyStateView
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 18) {
                                ForEach(viewModel.messages) { msg in
                                    messageRow(msg)
                                        .id(msg.id)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.top, 16)
                            .padding(.bottom, 16)
                        }
                        .scrollDismissesKeyboard(.interactively)
                        .onTapGesture {
                            isInputFocused = false
                        }
                        .onChange(of: viewModel.messages.last?.text) { _, _ in
                            if let lastID = viewModel.messages.last?.id {
                                withAnimation(.easeOut(duration: 0.15)) {
                                    proxy.scrollTo(lastID, anchor: .bottom)
                                }
                            }
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    if viewModel.isGenerating && viewModel.turnPhase != .idle {
                        phaseBanner
                    }
                    Divider()
                    inputBar
                }
                .background(.bar)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Menu {
                        ForEach(InferenceProvider.allCases) { provider in
                            Button {
                                viewModel.settings.selectedProvider = provider
                            } label: {
                                if viewModel.settings.selectedProvider == provider {
                                    Label(provider.title, systemImage: "checkmark")
                                } else {
                                    Text(provider.title)
                                }
                            }
                        }
                        Divider()
                        Button {
                            navigate(to: .mcpServers)
                        } label: {
                            Label("Manage MCP Servers…", systemImage: "server.rack")
                        }
                    } label: {
                        VStack(alignment: .center, spacing: 1) {
                            HStack(spacing: 4) {
                                Text(viewModel.navModelLabel)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                                Image(systemName: "chevron.down")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            Text(viewModel.navMCPLabel)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(viewModel.isGenerating)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if viewModel.isGenerating {
                        Button("Stop") {
                            viewModel.cancelGeneration()
                        }
                        .tint(.red)
                    } else {
                        Button {
                            isInputFocused = false
                            viewModel.startNewChat()
                        } label: {
                            Image(systemName: "square.and.pencil")
                        }
                        .accessibilityLabel("New Chat")
                        .disabled(viewModel.messages.isEmpty)
                    }
                }
            }
            .sheet(item: $viewModel.pendingApproval) { approval in
                ToolApprovalSheet(approval: approval) { decision in
                    viewModel.resolvePendingApproval(decision)
                }
                .presentationDetents([.medium, .large])
            }
        }
    }

    private var emptyStateView: some View {
        ScrollView {
            VStack(spacing: 14) {
                Image(systemName: "cpu.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.tint)
                    .padding(.top, 44)

                Text("HearthMCP")
                    .font(.title2.bold())

                Text("On-device AI inference (Apple Intelligence or `.litertlm`) connected to remote Streamable HTTP MCP servers.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                VStack(alignment: .leading, spacing: 8) {
                    if viewModel.settings.selectedProvider == .appleFoundationModel {
                        statusRow(
                            icon: viewModel.appleAvailabilityStatus.isAvailable ? "apple.intelligence" : "exclamationmark.circle",
                            color: viewModel.appleAvailabilityStatus.isAvailable ? .accentColor : .orange,
                            text: {
                                switch viewModel.appleAvailabilityStatus {
                                case .available(let ctx):
                                    return "Apple Intelligence Ready · \(ctx.formatted())-token context"
                                case .unavailable(let reason):
                                    return "Apple Intelligence Unavailable: \(reason)"
                                }
                            }()
                        )
                    } else if let model = viewModel.locatedModel {
                        statusRow(
                            icon: "checkmark.circle.fill",
                            color: .green,
                            text: "Model: \(model.fileName) (\(model.formattedSize))"
                        )
                    } else {
                        Button {
                            navigate(to: .settings)
                        } label: {
                            HStack(spacing: 8) {
                                statusRow(
                                    icon: "exclamationmark.circle",
                                    color: .orange,
                                    text: "No .litertlm model selected — pick one in Settings…"
                                )
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    Button {
                        navigate(to: .mcpServers)
                    } label: {
                        HStack(spacing: 8) {
                            statusRow(
                                icon: viewModel.connectedServerCount > 0 ? "network" : "network.slash",
                                color: viewModel.connectedServerCount > 0 ? .green : .secondary,
                                text: viewModel.navMCPLabel
                            )
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 16)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .onTapGesture {
            isInputFocused = false
        }
    }

    private func statusRow(icon: String, color: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(color)
            Text(text)
                .font(.footnote)
                .foregroundStyle(.primary)
        }
    }

    @ViewBuilder
    private func messageRow(_ msg: ChatMessage) -> some View {
        if msg.role == .user {
            HStack {
                Spacer(minLength: 48)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(msg.text)
                        .font(.body)
                        .lineSpacing(3)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color.accentColor)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .textSelection(.enabled)

                    copyButton(for: msg)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if msg.didTrimContext {
                    HStack(spacing: 8) {
                        VStack { Divider() }
                        Text("Earlier messages trimmed to fit context window")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize()
                        VStack { Divider() }
                    }
                    .padding(.vertical, 2)
                }

                ForEach(msg.toolRecords) { record in
                    ToolCallCardView(record: record)
                }

                if !msg.text.isEmpty {
                    MarkdownBlockView(markdown: msg.text)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemBackground))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }

                if let err = msg.errorMessage, !err.isEmpty {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }

                if msg.stoppedByMaxSteps {
                    Text("Stopped after reaching max tool steps (\(viewModel.settings.maxToolSteps)).")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if msg.wasCancelled {
                    Text("Generation stopped.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 12) {
                    if !msg.text.isEmpty {
                        copyButton(for: msg)
                    }
                    if viewModel.settings.showDiagnostics, let diag = msg.diagnostics {
                        diagnosticsLine(diag)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func copyButton(for msg: ChatMessage) -> some View {
        Button {
            #if canImport(UIKit)
            UIPasteboard.general.string = msg.text
            #endif
            copiedMessageID = msg.id
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                if copiedMessageID == msg.id {
                    copiedMessageID = nil
                }
            }
        } label: {
            Label(
                copiedMessageID == msg.id ? "Copied" : "Copy",
                systemImage: copiedMessageID == msg.id ? "checkmark" : "doc.on.doc"
            )
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
    }

    private func diagnosticsLine(_ diag: RuntimeDiagnostics) -> some View {
        var parts: [String] = []
        if let ttft = diag.ttftSeconds {
            parts.append(String(format: "TTFT %.2fs", ttft))
        }
        if let total = diag.totalDurationSeconds {
            parts.append(String(format: "Total %.2fs", total))
        }
        if let tps = diag.decodeTokensPerSec {
            parts.append(String(format: "%.1f tok/s", tps))
        }
        if let kv = diag.kvTokenCount {
            parts.append("KV \(kv)")
        } else if let ctx = diag.contextSize {
            parts.append("Ctx \(ctx)")
        }
        if let mem = diag.availableMemoryMB {
            parts.append(String(format: "%.0f MB free", mem))
        }
        return Text(parts.joined(separator: " · "))
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
    }

    private var phaseBanner: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(viewModel.turnPhase.label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Stop") {
                viewModel.cancelGeneration()
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.red)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemGroupedBackground))
    }

    private var inputBar: some View {
        let canSend = !viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && viewModel.canSendMessages

        return HStack(alignment: .bottom, spacing: 10) {
            if isInputFocused {
                Button {
                    isInputFocused = false
                } label: {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 36)
                        .background(Color(.secondarySystemBackground))
                        .overlay(
                            Circle()
                                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                        )
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss keyboard")
                .transition(.opacity.combined(with: .scale(scale: 0.85)))
            }

            TextField("Ask a question…", text: $viewModel.inputText, axis: .vertical)
                .lineLimit(1...5)
                .textFieldStyle(.plain)
                .focused($isInputFocused)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color(.secondarySystemBackground))
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .disabled(viewModel.isGenerating)

            if viewModel.isGenerating {
                Button {
                    viewModel.cancelGeneration()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.red)
                        .clipShape(Circle())
                }
                .accessibilityLabel("Stop Generation")
            } else {
                Button {
                    viewModel.sendCurrentMessage()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(canSend ? Color.accentColor : Color.secondary.opacity(0.28))
                        .clipShape(Circle())
                }
                .disabled(!canSend)
                .accessibilityLabel("Send")
            }
        }
        .animation(.snappy(duration: 0.2), value: isInputFocused)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}
