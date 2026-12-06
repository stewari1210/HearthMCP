import SwiftUI

struct ToolApprovalSheet: View {
    let approval: PendingToolApproval
    let onDecision: (ToolApprovalDecision) -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 10) {
                        Image(systemName: isDestructive ? "exclamationmark.shield.fill" : "hand.raised.fill")
                            .font(.title2)
                            .foregroundStyle(isDestructive ? .red : .orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(approval.tool.name)
                                .font(.headline)
                            Text("Server: \(approval.tool.serverName)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(approval.tool.safety.badgeLabel)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background((isDestructive ? Color.red : Color.orange).opacity(0.15))
                            .foregroundStyle(isDestructive ? .red : .orange)
                            .clipShape(Capsule())
                    }

                    if let desc = approval.tool.description, !desc.isEmpty {
                        Text(desc)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Arguments")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(approval.argumentsJSON)
                                .font(.system(.footnote, design: .monospaced))
                                .textSelection(.enabled)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }

                    Text("Approve only if you trust this server and want to execute this tool with the arguments above.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding()
            }
            .navigationTitle("Approve Tool Call")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 12) {
                    Button(role: .cancel) {
                        onDecision(.deny)
                    } label: {
                        Text("Deny")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button(role: isDestructive ? .destructive : nil) {
                        onDecision(.approve)
                    } label: {
                        Text("Approve")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding()
                .background(.bar)
            }
        }
        .onDisappear {
            // Guarantee the pending CheckedContinuation never hangs if the sheet is swiped away.
            onDecision(.deny)
        }
    }

    private var isDestructive: Bool {
        if case .destructive = approval.tool.safety { return true }
        return false
    }
}
