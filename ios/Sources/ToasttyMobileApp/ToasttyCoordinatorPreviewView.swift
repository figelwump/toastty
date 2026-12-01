import ConversationUI
import SwiftUI

/// A saved display copy, independent of the conversation and its actions.
struct ToasttyCoordinatorPreviewView: View {
    let page: CoordinatorPreviewPage
    let isOffline: Bool
    let onViewportChange: (ToasttyTranscriptHandoff) -> Void
    let onExit: () -> Void
    let onRetry: () async -> Void

    @State private var hasScrolled = false
    @State private var followsLatest = true
    @State private var isRetrying = false

    private static let transcriptPadding: CGFloat = 14

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(ToasttyDesignTokens.border)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(page.rows) { row in
                        message(row)
                            .background {
                                GeometryReader { geometry in
                                    Color.clear.preference(
                                        key: PreviewGeometryKey.self,
                                        value: .init(rows: [row.id: geometry.frame(in: .global)])
                                    )
                                }
                            }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, Self.transcriptPadding)
                .frame(maxWidth: 720)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(followsLatest ? .bottom : nil, for: .sizeChanges)
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: PreviewGeometryKey.self,
                        value: .init(viewport: geometry.frame(in: .global))
                    )
                }
            }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting || phase == .animating { hasScrolled = true }
            }
            .onPreferenceChange(PreviewGeometryKey.self, perform: reportViewport)
            .accessibilityIdentifier("toastty-mobile-coordinator-preview-transcript")
            Divider().overlay(ToasttyDesignTokens.border)
            footer
        }
        .background(ToasttyDesignTokens.background.ignoresSafeArea())
        .accessibilityIdentifier("toastty-mobile-coordinator-preview")
    }

    private var header: some View {
        ZStack(alignment: .leading) {
            VStack(spacing: 3) {
                Text("Coordinator")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ToasttyDesignTokens.primaryText)
                    .accessibilityAddTraits(.isHeader)
                TimelineView(.everyMinute) { context in
                    Text("\(isOffline ? "Mac unreachable" : "Reconnecting") · \(savedTime(on: context.date))")
                        .font(.caption)
                        .foregroundStyle(ToasttyDesignTokens.secondaryText)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("toastty-mobile-coordinator-preview-status")
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 52)
            .padding(.vertical, 10)

            Button(action: onExit) {
                Image(systemName: "chevron.backward")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(ToasttyDesignTokens.amber)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Exit saved Coordinator")
            .accessibilityIdentifier("toastty-mobile-coordinator-preview-exit")
        }
        .background(ToasttyDesignTokens.elevatedSurface)
    }

    private func savedTime(on date: Date) -> String {
        if Calendar.current.isDate(page.confirmedAt, inSameDayAs: date) {
            return "Saved at \(page.confirmedAt.formatted(date: .omitted, time: .shortened))"
        }
        return "Saved \(page.confirmedAt.formatted(date: .abbreviated, time: .shortened))"
    }

    private func message(_ row: CoordinatorPreviewRow) -> some View {
        let isUser = row.role == .user
        return VStack(alignment: .leading, spacing: 4) {
            let sender = isUser ? "You" : "Coordinator"
            Text("\(sender) · \(row.occurredAt.formatted(date: .omitted, time: .shortened))")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(ToasttyDesignTokens.secondaryText)
            Text(verbatim: row.text)
                .font(.body)
                .foregroundStyle(ToasttyDesignTokens.primaryText)
                .textSelection(.disabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(isUser ? 10 : 0)
        .background {
            if isUser {
                ConversationDesignTokens.userBubbleSurface
                    .clipShape(ConversationDesignTokens.userBubbleShape)
            }
        }
        .padding(.leading, isUser ? 28 : 0)
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("toastty-mobile-coordinator-preview-row-\(row.id.accessibilitySuffix)")
    }

    private var footer: some View {
        VStack(spacing: 2) {
            Text("Read-only until your Mac confirms this chat")
                .font(.caption)
                .foregroundStyle(ToasttyDesignTokens.secondaryText)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("toastty-mobile-coordinator-preview-read-only")
            if isOffline {
                Button {
                    isRetrying = true
                    Task {
                        await onRetry()
                        isRetrying = false
                    }
                } label: {
                    Text("Retry connection")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ToasttyDesignTokens.amber)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .disabled(isRetrying)
                .accessibilityIdentifier("toastty-mobile-coordinator-preview-retry")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(ToasttyDesignTokens.elevatedSurface)
    }

    private func reportViewport(_ geometry: PreviewGeometry) {
        guard hasScrolled, let viewport = geometry.viewport,
              let lastRow = page.rows.last.flatMap({ geometry.rows[$0.id] })
        else { return }
        if lastRow.maxY + Self.transcriptPadding <= viewport.maxY + 1 {
            followsLatest = true
            onViewportChange(.liveEdge)
            return
        }
        let anchors = page.rows.compactMap { row -> ToasttyTranscriptHandoff.Anchor? in
            guard let frame = geometry.rows[row.id],
                  frame.maxY > viewport.minY, frame.minY < viewport.maxY
            else { return nil }
            return .init(rowID: row.id, offsetFromViewportTop: frame.minY - viewport.minY)
        }
        if !anchors.isEmpty {
            followsLatest = false
            onViewportChange(.reading(anchors))
        }
    }
}

private struct PreviewGeometry: Equatable {
    var viewport: CGRect?
    var rows: [ToasttyTranscriptRowID: CGRect] = [:]
}

private enum PreviewGeometryKey: PreferenceKey {
    static let defaultValue = PreviewGeometry()

    static func reduce(value: inout PreviewGeometry, nextValue: () -> PreviewGeometry) {
        let next = nextValue()
        value.viewport = next.viewport ?? value.viewport
        value.rows.merge(next.rows, uniquingKeysWith: { _, next in next })
    }
}
