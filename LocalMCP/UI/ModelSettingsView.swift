import SwiftUI
import UniformTypeIdentifiers

struct ModelSettingsView: View {
    @Bindable var viewModel: LocalMCPViewModel
    @State private var showingFilePicker = false
    @State private var showModelDetails = false

    var body: some View {
        NavigationStack {
            Form {
                providerSection
                if viewModel.settings.selectedProvider == .appleFoundationModel {
                    appleIntelligenceSection
                } else {
                    modelSection
                    runtimeSection
                }
                samplingSection
                agentSection
                diagnosticsSection
            }
            .navigationTitle("Settings")
            .fileImporter(
                isPresented: $showingFilePicker,
                allowedContentTypes: [
                    UTType(filenameExtension: "litertlm") ?? .data,
                    .data,
                ],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let first = urls.first {
                    viewModel.selectFilesPickerModel(first)
                }
            }
        }
    }

    // MARK: - Provider Selection

    private var providerSection: some View {
        Section {
            Picker("Model Provider", selection: $viewModel.settings.selectedProvider) {
                ForEach(InferenceProvider.allCases) { provider in
                    Text(provider.shortTitle).tag(provider)
                }
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Model Provider")
        }
    }

    private var appleIntelligenceSection: some View {
        Section {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: viewModel.appleAvailabilityStatus.isAvailable ? "apple.intelligence" : "exclamationmark.triangle.fill")
                    .foregroundStyle(viewModel.appleAvailabilityStatus.isAvailable ? Color.accentColor : Color.orange)
                    .font(.title3)

                VStack(alignment: .leading, spacing: 4) {
                    Text(viewModel.appleAvailabilityStatus.isAvailable ? "Apple Intelligence Ready" : "Apple Intelligence Unavailable")
                        .font(.headline)

                    switch viewModel.appleAvailabilityStatus {
                    case .available(let contextSize):
                        Text("On-device Foundation Model · Context window: \(contextSize.formatted()) tokens")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    case .unavailable(let reason):
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 4)

            Button("Refresh Availability") {
                viewModel.refreshAppleAvailability()
            }
        } header: {
            Text("Apple Intelligence (On-Device)")
        } footer: {
            Text("Fast on-device English & tool routing with zero extra RAM. Switch to Gemma 4 (.litertlm) for multilingual text or heavier synthesis.")
        }
    }

    // MARK: - Model Selection

    private var modelSection: some View {
        Section {
            if let model = viewModel.locatedModel {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.fileName)
                            .font(.headline)
                        Text("\(model.formattedSize) · \(model.source.rawValue)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if viewModel.isModelLoaded {
                        Text("Loaded")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.green.opacity(0.15))
                            .foregroundStyle(.green)
                            .clipShape(Capsule())
                    }
                }

                DisclosureGroup("Model Details", isExpanded: $showModelDetails) {
                    LabeledContent("Path", value: model.url.path)
                        .font(.caption)
                    LabeledContent("Size", value: "\(model.sizeBytes) bytes")
                        .font(.caption)
                    Button {
                        viewModel.verifyModelSHA256()
                    } label: {
                        HStack {
                            Text("Verify SHA-256")
                            Spacer()
                            if viewModel.isVerifyingSHA {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(viewModel.isVerifyingSHA)

                    if let sha = viewModel.sha256Status {
                        Text(sha)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                    }
                }
            } else {
                Text("No `.litertlm` model file detected. Place one in Finder File Sharing (Documents) or choose a file below.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Button("Choose .litertlm from Files…") {
                showingFilePicker = true
            }

            Button("Scan Documents Folder") {
                viewModel.refreshModels()
            }

            if viewModel.locatedModel != nil {
                Button("Unload Model from Memory") {
                    viewModel.unloadModel()
                }
                .disabled(!viewModel.isModelLoaded)

                if viewModel.locatedModel?.isSecurityScoped == true {
                    Button("Forget Files Picker Selection", role: .destructive) {
                        viewModel.forgetSelectedModel()
                    }
                }
            }
        } header: {
            Text("Model")
        }
    }

    // MARK: - Backend & Context

    private var runtimeSection: some View {
        Section {
            Picker("Backend & Precision", selection: $viewModel.settings.backendOption) {
                ForEach(ComputeBackendOption.allCases) { option in
                    Text(option.title).tag(option)
                }
            }

            Text(viewModel.settings.backendOption.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("Context Window", selection: $viewModel.settings.maxNumTokens) {
                ForEach(RuntimeSettings.allowedContextSizes, id: \.self) { size in
                    Text("\(size) tokens").tag(size)
                }
            }
        } header: {
            Text("Runtime")
        } footer: {
            Text("GPU (FP32) is recommended for reliable tool-call JSON and exact identifiers.")
        }
    }

    // MARK: - Sampling

    private var samplingSection: some View {
        Section {
            Picker(
                "Preset",
                selection: Binding<SamplingPreset?>(
                    get: { viewModel.settings.activePreset },
                    set: { preset in
                        guard let preset else { return }
                        viewModel.settings.temperature = preset.temperature
                        viewModel.settings.topP = preset.topP
                        viewModel.settings.topK = preset.topK
                    }
                )
            ) {
                Text("Custom").tag(Optional<SamplingPreset>.none)
                ForEach(SamplingPreset.allCases) { preset in
                    Text(preset.title).tag(Optional(preset))
                }
            }

            VStack(alignment: .leading) {
                HStack {
                    Text("Temperature")
                    Spacer()
                    Text(String(format: "%.2f", viewModel.settings.temperature))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Slider(value: $viewModel.settings.temperature, in: 0.0...1.5, step: 0.05)
            }

            VStack(alignment: .leading) {
                HStack {
                    Text("Top-P")
                    Spacer()
                    Text(String(format: "%.2f", viewModel.settings.topP))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Slider(value: $viewModel.settings.topP, in: 0.1...1.0, step: 0.05)
            }

            Stepper(
                "Top-K: \(viewModel.settings.topK)",
                value: $viewModel.settings.topK,
                in: 1...100
            )

            if viewModel.settings.selectedProvider == .litertLM {
                Toggle("Enable Thinking Channel", isOn: $viewModel.settings.enableThinking)
            }
        } header: {
            Text("Sampling")
        } footer: {
            if viewModel.settings.selectedProvider == .appleFoundationModel {
                Text("Apple Intelligence uses Preset / Temperature and Top-P (or Top-K when Top-P is 1.0). Strict mode maps to greedy sampling.")
            } else {
                Text("Strict greedy decoding (Temperature 0.0, Top-K 1) gives the most reliable MCP tool-call formatting. Changing sampling or backend automatically rebuilds the engine before the next turn.")
            }
        }
    }

    // MARK: - Agent & Tool Safety

    private var agentSection: some View {
        Section {
            Stepper(
                "Max Tool Steps per Turn: \(viewModel.settings.maxToolSteps)",
                value: $viewModel.settings.maxToolSteps,
                in: 1...10
            )
            Stepper(
                "Max Tool Output: \(viewModel.settings.maxToolResultChars) chars",
                value: $viewModel.settings.maxToolResultChars,
                in: 500...4000,
                step: 250
            )
            Toggle("Auto-Run Read-Only Tools", isOn: $viewModel.settings.autoRunReadOnlyTools)
        } header: {
            Text("Agent Guardrails")
        } footer: {
            Text("Tools without readOnlyHint = true or marked destructiveHint = true always require interactive approval.")
        }
    }

    // MARK: - Diagnostics

    private var diagnosticsSection: some View {
        Section {
            Toggle("Show Diagnostics", isOn: $viewModel.settings.showDiagnostics)

            if viewModel.settings.showDiagnostics {
                let d = viewModel.lastDiagnostics
                if let ttft = d.ttftSeconds {
                    LabeledContent("Last TTFT", value: String(format: "%.2f s", ttft))
                }
                if let total = d.totalDurationSeconds {
                    LabeledContent("Total Duration", value: String(format: "%.2f s", total))
                }
                if let tps = d.decodeTokensPerSec {
                    LabeledContent("Decode Speed", value: String(format: "%.1f tok/s", tps))
                }
                if let kv = d.kvTokenCount {
                    LabeledContent("KV Cache Tokens", value: "\(kv) / \(viewModel.settings.maxNumTokens)")
                } else if let ctx = d.contextSize {
                    LabeledContent("Context Window", value: "\(ctx.formatted()) tokens")
                }
                if let mem = d.availableMemoryMB {
                    LabeledContent("Available Memory", value: String(format: "%.0f MB", mem))
                }
            }
        } header: {
            Text("Diagnostics")
        }
    }
}
