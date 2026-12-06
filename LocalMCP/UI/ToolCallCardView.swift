import SwiftUI

struct ToolCallCardView: View {
    let record: ToolCallRecord
    @State private var isExpanded = false
    @State private var showFullRawOutput = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    statusIcon
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(record.toolName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text("· \(record.serverName)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        HStack(spacing: 6) {
                            safetyPill
                            Text(record.status.rawValue)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(statusColor)
                            if let ms = record.durationMs {
                                Text("\(ms) ms")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Spacer()
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("Arguments")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(record.argumentsJSON)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.tertiarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 6))

                    if let shownOutput = displayOutput, !shownOutput.isEmpty {
                        HStack {
                            Text(record.wasTruncated && !showFullRawOutput ? "Result (truncated for context)" : "Result")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if record.wasTruncated, record.rawOutput != nil {
                                Button(showFullRawOutput ? "Show Truncated" : "Show Raw") {
                                    showFullRawOutput.toggle()
                                }
                                .font(.caption2)
                            }
                        }
                        ScrollView(.vertical, showsIndicators: true) {
                            Text(shownOutput)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 180)
                        .padding(8)
                        .background(Color(.tertiarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
        }
        .padding(11)
        .background(Color(.secondarySystemGroupedBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(0.10), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var displayOutput: String? {
        if showFullRawOutput {
            return record.rawOutput ?? record.truncatedOutput
        }
        return record.truncatedOutput ?? record.rawOutput
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch record.status {
        case .pendingApproval:
            Image(systemName: "hand.raised.fill")
                .foregroundStyle(.orange)
        case .running:
            ProgressView()
                .controlSize(.small)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .denied:
            Image(systemName: "xmark.shield.fill")
                .foregroundStyle(.orange)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        }
    }

    private var statusColor: Color {
        switch record.status {
        case .pendingApproval, .denied: return .orange
        case .running: return .blue
        case .completed: return .green
        case .failed: return .red
        }
    }

    private var safetyPill: some View {
        let color: Color = {
            switch record.safety {
            case .readOnly: return .green
            case .requiresApproval: return .orange
            case .destructive: return .red
            }
        }()
        return Text(record.safety.badgeLabel)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.14))
            .foregroundStyle(color)
            .clipShape(Capsule(style: .continuous))
    }
}
