import ConversationUI
import Foundation
import RemoteProtocol
import ToasttyMobileDomain

struct CoordinatorPreviewRow: Equatable, Identifiable, Sendable {
    enum Role: String, Codable, Sendable {
        case user
        case assistant
    }

    let id: ToasttyTranscriptRowID
    let role: Role
    let occurredAt: Date
    let text: String
}

struct CoordinatorPreviewPage: Equatable, Sendable {
    static let lifetime: TimeInterval = 24 * 60 * 60
    static let maximumRows = 40
    static let maximumFileBytes = 128 * 1024

    let conversationID: UUID
    let projectionRunID: RemoteProjectionRunID
    let projectionGeneration: UInt64
    let confirmedAt: Date
    let rows: [CoordinatorPreviewRow]

    var expiresAt: Date { confirmedAt.addingTimeInterval(Self.lifetime) }

    func isFresh(at now: Date) -> Bool {
        Self.isValidTimestamp(confirmedAt) && confirmedAt <= now && now < expiresAt
    }

    static func isValidTimestamp(_ date: Date) -> Bool {
        (0...4_102_444_800).contains(date.timeIntervalSince1970)
    }

    static func project(
        conversationID: UUID,
        projectionRunID: RemoteProjectionRunID,
        projectionGeneration: UInt64,
        confirmedAt: Date,
        events: [CompatibleConversationEvent]
    ) -> Self {
        // Inspect turn boundaries cheaply, then format only the bounded tail.
        let privateReplies = privateReplySequences(in: events, conversationID: conversationID)
        var rows: [CoordinatorPreviewRow] = []
        for case .known(let event) in events.reversed() where event.conversationID.rawValue == conversationID {
            guard event.sequence > 0, isValidTimestamp(event.timestamp) else { continue }
            let role: CoordinatorPreviewRow.Role
            let body: String
            switch event.payload {
            case .userMessage(let message):
                guard let text = userBody(message) else { continue }
                role = .user
                body = text
            case .assistantMessage(let message) where message.phase == .final && !privateReplies.contains(event.sequence):
                role = .assistant
                body = message.text
            default:
                continue
            }
            guard !body.contains(CoordinatorOfferGroup.codeLanguage),
                  !body.contains(CoordinatorMessageCardGroup.codeLanguage),
                  !body.contains(RemoteAttachmentDeliveryText.introduction),
                  !body.contains("[Attachment:") else { continue }
            // An oversized newest row may make the page a miss. An older one sets
            // the start of the suffix the page can keep.
            guard body.utf8.count <= maximumFileBytes else { break }
            let text = plainText(body, role: role).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let rowID = ToasttyTranscriptRowID(
                projectionRunID: projectionRunID.rawValue,
                projectionGeneration: projectionGeneration,
                conversationID: conversationID,
                sequence: event.sequence
            )
            rows.append(CoordinatorPreviewRow(id: rowID, role: role, occurredAt: event.timestamp, text: text))
            if rows.count == maximumRows { break }
        }
        return Self(
            conversationID: conversationID,
            projectionRunID: projectionRunID,
            projectionGeneration: projectionGeneration,
            confirmedAt: confirmedAt,
            rows: Array(rows.reversed())
        )
    }

    private static func privateReplySequences(
        in events: [CompatibleConversationEvent], conversationID: UUID
    ) -> Set<UInt64> {
        var privateReplies: Set<UInt64> = []
        // A tail can start in the middle of a private turn. An orphaned
        // assistant row has no ordinary user message to establish its turn.
        var isPrivateTurn = true
        var currentTurnID: String?
        var privateTurns: [String: Bool] = [:]
        for case .known(let event) in events where event.conversationID.rawValue == conversationID {
            switch event.payload {
            case .userMessage(let message):
                let prefix = message.text.drop(while: \.isWhitespace)
                isPrivateTurn = prefix.hasPrefix("[Toastty]") && isPrivateHeader(message.text)
                currentTurnID = event.turnID
                if let currentTurnID {
                    // A steer into a private turn cannot make its outcome public.
                    isPrivateTurn = isPrivateTurn || privateTurns[currentTurnID] == true
                    privateTurns[currentTurnID] = isPrivateTurn
                }
            case .assistantMessage(let message) where message.phase == .final:
                let isUnknownTurn = event.turnID != nil && currentTurnID != nil
                let isPrivate = event.turnID.flatMap { privateTurns[$0] } ?? (isPrivateTurn || isUnknownTurn)
                if isPrivate { privateReplies.insert(event.sequence) }
            default:
                break
            }
        }
        return privateReplies
    }

    private static func isPrivateHeader(_ text: String) -> Bool {
        switch CoordinatorMessageHeader.kind(of: text) {
        case .quickEntry, .reply: false
        case .digest, .fromSender, .answers, .cardAnswerSent, .plain: true
        }
    }

    private static func userBody(_ message: ConversationUserMessagePayload) -> String? {
        let kind = CoordinatorMessageHeader.kind(of: message.text)
        let body: String
        switch kind {
        case .quickEntry(let text, _), .reply(_, _, let text, _):
            body = text
        case .plain:
            guard !message.text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[Toastty]") else {
                return nil
            }
            body = CoordinatorMessageHeader.displayParts(of: message.text).text
        case .digest, .fromSender, .answers, .cardAnswerSent:
            return nil
        }
        // Older gateway events can contain RemoteMessageSendRequest.displayText
        // without separately carrying attachmentPaths.
        let attachmentLineCount = body.components(separatedBy: "\n").reversed().prefix {
            $0.hasPrefix("[Attachment: ") && $0.hasSuffix("]")
        }.count
        return RemoteMessageSendRequest.typedText(ofDisplayText: body, fileCount: attachmentLineCount)
    }

    private static func plainText(_ body: String, role: CoordinatorPreviewRow.Role) -> String {
        var text = body
        if role == .assistant,
           let markdown = try? AttributedString(
               markdown: body,
               options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
           ) {
            text = String(markdown.characters)
        } else {
            for link in ConversationInlineLinks.scan(body).reversed() {
                text.replaceSubrange(link.range, with: link.label)
            }
        }
        // Bare URLs, autolinks, and labels that are URLs become inert text too.
        let withoutSchemes = text.replacingOccurrences(
            of: #"[A-Za-z][A-Za-z0-9+.-]*://[^\s<>\])]+"#,
            with: "Link",
            options: .regularExpression
        )
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return withoutSchemes
        }
        let result = NSMutableString(string: withoutSchemes)
        let matches = detector.matches(in: withoutSchemes, range: NSRange(location: 0, length: result.length))
        for match in matches.reversed() { result.replaceCharacters(in: match.range, with: "Link") }
        return result as String
    }
}
