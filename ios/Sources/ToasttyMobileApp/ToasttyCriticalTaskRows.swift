import RemoteProtocol
import SwiftUI

/// The critical tasks, in red, at the top of Home: above the project cards
/// in both segments, as the Mac sidebar lists them. Each row says
/// "Critical · <what the task does now>", the service that is down, and the
/// task. A tap shows the task. The task keeps its own row in its card too.
struct ToasttyCriticalTaskRows: View {
    let tasks: [CriticalTaskItem]
    let open: (UUID) -> Void

    var body: some View {
        VStack(spacing: 6) {
            ForEach(tasks) { task in
                row(task)
            }
        }
    }

    private func row(_ task: CriticalTaskItem) -> some View {
        Button {
            open(task.id)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(ToasttyDesignTokens.red)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("Critical · \(task.state)".uppercased())
                            .font(.caption2.monospaced().weight(.semibold))
                            .tracking(0.8)
                            .foregroundStyle(ToasttyDesignTokens.red)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text("since \(task.critical.sinceText())")
                            .font(.caption2.monospaced())
                            .foregroundStyle(ToasttyDesignTokens.secondaryText)
                            .lineLimit(1)
                    }
                    Text("\(task.critical.service) down")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ToasttyDesignTokens.primaryText)
                        .lineLimit(2)
                    Text(task.title)
                        .font(.footnote)
                        .foregroundStyle(ToasttyDesignTokens.secondaryText)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(
                ToasttyDesignTokens.red.opacity(0.16),
                in: RoundedRectangle(cornerRadius: ToasttyDesignTokens.controlCornerRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: ToasttyDesignTokens.controlCornerRadius, style: .continuous)
                    .strokeBorder(ToasttyDesignTokens.red.opacity(0.55), lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: ToasttyDesignTokens.controlCornerRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(task.critical.headline), \(task.state), since \(task.critical.sinceText()), \(task.title)"
        )
        .accessibilityHint("Shows the task")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("toastty-critical-task-\(task.id.uuidString)")
    }
}
