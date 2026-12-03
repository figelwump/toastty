import RemoteProtocol
import SwiftUI

/// The shortcuts that a card shows: its task's Scratchpads, the newest
/// first, and a control for the rest when there are many.
struct ToasttyMessageCardShortcutList: Equatable {
    /// A card shows this many before its "+N more".
    static let limit = 3

    var shown: [RemoteTaskScratchpad]
    /// How many "+N more" adds. 0 shows no such control.
    var moreCount: Int

    init(_ scratchpads: [RemoteTaskScratchpad], showsAll: Bool) {
        shown = showsAll ? scratchpads : Array(scratchpads.prefix(Self.limit))
        moreCount = scratchpads.count - shown.count
    }
}

/// A card's shortcuts to its task's Scratchpads, such as the verification
/// report. They come from the task's record, so a card that names the task
/// shows them and the coordinator's block cannot add one. A task without a
/// Scratchpad, and a host that opens none, shows no line.
struct ToasttyMessageCardShortcuts: View {
    let card: CoordinatorMessageCard
    let task: RemoteTaskSummary
    let row: ToasttyOfferRow
    @Environment(\.toasttyMessageCards) private var cards
    @Environment(ToasttyOfferSelections.self) private var sharedSelections: ToasttyOfferSelections?
    @State private var ownSelections = ToasttyOfferSelections()

    var body: some View {
        if task.scratchpads.isEmpty == false, let open = cards?.actions.openScratchpad {
            let selections = sharedSelections ?? ownSelections
            let key = ToasttyOfferSelections.CardKey(rowID: row.rowID, cardID: card.id)
            let list = ToasttyMessageCardShortcutList(
                task.scratchpads, showsAll: selections.cardsShowingAllShortcuts.contains(key)
            )
            ToasttyFlowLayout(spacing: 8) {
                ForEach(Array(list.shown.enumerated()), id: \.element.id) { index, scratchpad in
                    ToasttyMessageCardShortcut(title: scratchpad.title, systemImage: "doc.text") {
                        open(scratchpad, task)
                    }
                    .help(scratchpad.title)
                    .accessibilityLabel("Open Scratchpad: \(scratchpad.title)")
                    .accessibilityIdentifier("toastty-card-\(card.id)-scratchpad-\(index)")
                }
                if list.moreCount > 0 {
                    ToasttyMessageCardShortcut(title: "+\(list.moreCount) more", systemImage: nil) {
                        selections.cardsShowingAllShortcuts.insert(key)
                    }
                    .accessibilityLabel("Show \(list.moreCount) more")
                    .accessibilityIdentifier("toastty-card-\(card.id)-scratchpads-more")
                }
            }
        }
    }
}

/// One shortcut: a Scratchpad's title as plain text. A title too long for
/// the card is cut at its end.
private struct ToasttyMessageCardShortcut: View {
    let title: String
    let systemImage: String?
    let action: () -> Void
    #if os(macOS)
    @State private var isHovering = false
    #endif

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .conversationFont(CardMetrics.labelStyle)
                        .foregroundStyle(ConversationDesignTokens.secondaryText)
                        .accessibilityHidden(true)
                }
                Text(verbatim: title)
                    .conversationFont(CardMetrics.detailStyle)
                    .foregroundStyle(systemImage == nil ? ConversationDesignTokens.secondaryText : ConversationDesignTokens.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: CardMetrics.buttonHeight)
            .background(Color.white.opacity(backgroundOpacity), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(ConversationDesignTokens.chipBorder, lineWidth: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .onHover { isHovering = $0 }
        #endif
    }

    private var backgroundOpacity: Double {
        #if os(macOS)
        isHovering ? 0.1 : 0.04
        #else
        0.04
        #endif
    }
}
