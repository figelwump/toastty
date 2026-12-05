import ConversationUI
import RemoteProtocol
import SwiftUI
import ToasttyMobileDomain
import UIKit

extension RemoteCoordinatorCardMessages: ToasttyMacRevisioned {}

/// The coordinator's messages with cards that can still wait for the user, as
/// the Mac last answered: also those that the phone has not loaded. Empty with
/// an older Mac, which does not share them, and before the Mac's first answer.
struct ToasttyCoordinatorCardMessages: Equatable {
    /// The revision of the Mac's answer, `nil` without one.
    let revision: String?
    private let conversationID: UUID?
    private let messages: [ToasttyCardMessage]

    @MainActor
    init(_ answer: RemoteCoordinatorCardMessages? = nil) {
        revision = answer?.revision
        conversationID = answer?.conversationID.rawValue
        messages = answer.map { answer in
            answer.messages.compactMap { message in
                ToasttyCardMessage(
                    rowID: ToasttyTranscriptRowID(
                        projectionRunID: answer.projectionRunID.rawValue,
                        projectionGeneration: answer.projectionGeneration,
                        conversationID: answer.conversationID.rawValue,
                        sequence: message.sequence
                    ),
                    timestamp: message.timestamp,
                    text: message.text,
                    repliedCardIDs: Set(message.repliedCardIDs ?? [])
                )
            }
        } ?? []
    }

    /// The messages of this conversation. After the coordinator started a new
    /// one, the cards of the old one are no longer in its chat.
    func messages(in conversationID: UUID) -> [ToasttyCardMessage] {
        conversationID == self.conversationID ? messages : []
    }
}

/// The rows of cards that wait for the user, between the coordinator's chat and
/// its message field, as on the Mac. They take room from the chat, as the
/// message field does, so the chat keeps its end or the reader's place.
struct ToasttyCoordinatorWaitingCards: ViewModifier {
    let controller: HomeScreenController
    let conversationID: UUID
    /// The messages with cards that the chat has loaded.
    let loadedMessages: [ToasttyCardMessage]
    /// The user's replies in the loaded chat and among this phone's sends: a
    /// card that got one waits no more. The Mac's list names those that
    /// the phone has not loaded, and those that wait on the Mac.
    let cardReplies: ToasttyCardReplies
    let reply: @MainActor (ToasttyMessageReplyRequest) -> Void
    /// Scrolls the chat to a card, or `nil` for a message that it cannot show.
    let showInChat: @MainActor (_ message: ToasttyCardMessage, _ cardID: String) -> (@MainActor () -> Void)?
    let dismissKeyboard: @MainActor () -> Void

    /// As the keyboard itself moves.
    private static let keyboardMotion = Animation.interpolatingSpring(
        mass: 3, stiffness: 1000, damping: 500, initialVelocity: 0
    )
    private enum KeyboardPhase {
        case hidden, visible, dismissing
    }

    static let heightPreferenceKey = "toastty.mobile.coordinator.waitingCardsHeight"
    /// The height that the user dragged the rows to; 0 is automatic.
    @AppStorage(Self.heightPreferenceKey) private var savedHeight = 0.0
    @State private var rows = ToasttyWaitingCardRowsState()
    @State private var chatHeight: CGFloat = 0
    @State private var keyboardPhase = KeyboardPhase.hidden
    private var isKeyboardUp: Bool { keyboardPhase != .hidden }

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ToasttyWaitingCardRowsView(
                    state: rows,
                    messages: cardReplies.marking(ToasttyCardMessage.merging(
                        listed: controller.coordinatorCardMessages.messages(in: conversationID), loaded: loadedMessages
                    )),
                    // A task's permission request is answered on the Mac.
                    requests: [],
                    requestEnding: { _ in nil },
                    chatHeight: chatHeight,
                    savedHeight: savedHeight > 0 ? savedHeight : nil,
                    saveHeight: { savedHeight = $0.map(Double.init) ?? 0 },
                    hasOneLine: isKeyboardUp,
                    makeRoom: dismissKeyboard,
                    maximumContentWidth: .infinity,
                    showsQuestions: false,
                    reply: reply,
                    showInChat: showInChat
                ) { _ in
                    EmptyView()
                }
                // As the task bar's, the rows' text stops growing at the first
                // accessibility size. A card grows in full at its own place.
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                guard height < chatHeight else { return chatHeight = height }
                // The rows keep their height below the keyboard's one line. The
                // chat gets lower before the keyboard's notification comes.
                Task { if isKeyboardUp == false { chatHeight = height } }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                withAnimation(Self.keyboardMotion) { keyboardPhase = .visible }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                guard keyboardPhase == .visible else { return }
                if rows.rowCount > 1 {
                    // Keep the multi-card summary while UIKit changes the safe
                    // area. Expanding the inset now would also resize the
                    // transcript during the keyboard animation.
                    keyboardPhase = .dismissing
                } else {
                    // A lone row can open directly as the keyboard moves.
                    withAnimation(Self.keyboardMotion) { keyboardPhase = .hidden }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
                guard keyboardPhase == .dismissing else { return }
                withAnimation(Self.keyboardMotion) { keyboardPhase = .hidden }
            }
    }
}
