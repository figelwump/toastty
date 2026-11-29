import Foundation
import RemoteProtocol
import SwiftUI

/// The red bar at the top of the coordinator's chat, on the Mac and the
/// iPhone, while any task is critical: one line for each critical task,
/// with a button that opens the task. It stays until the task's
/// production-down mark clears.
public struct CoordinatorCriticalBar: View {
    public let tasks: [CriticalTaskItem]
    public let open: (UUID) -> Void

    public init(tasks: [CriticalTaskItem], open: @escaping (UUID) -> Void) {
        self.tasks = tasks
        self.open = open
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(tasks) { task in
                row(task)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Opaque under the tint: on the iPhone the chat scrolls under the
        // bar.
        .background(ConversationDesignTokens.red.opacity(0.16))
        .background(ConversationDesignTokens.background)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(ConversationDesignTokens.red.opacity(0.55))
                .frame(height: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("toastty-coordinator-critical-bar")
    }

    private func row(_ task: CriticalTaskItem) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .conversationFont(.subheadline)
                .foregroundStyle(ConversationDesignTokens.red)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                // The service keeps the first line; the task's title gives
                // way on the second.
                Text(task.critical.headline)
                    .conversationFont(.subheadline, weight: .semibold)
                    .foregroundStyle(ConversationDesignTokens.red)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 0) {
                    Text(task.title)
                        .foregroundStyle(ConversationDesignTokens.primaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(" · \(task.state) · since \(task.critical.sinceText())")
                        .foregroundStyle(ConversationDesignTokens.secondaryText)
                        .lineLimit(1)
                        .fixedSize()
                }
                .conversationFont(.caption)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            Button {
                open(task.id)
            } label: {
                Text("Open task")
                    .conversationFont(.caption, weight: .semibold)
                    .foregroundStyle(ConversationDesignTokens.primaryText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        ConversationDesignTokens.red.opacity(0.28),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open task \(task.title)")
            .accessibilityIdentifier("toastty-coordinator-critical-open-\(task.id.uuidString)")
        }
    }
}
