import CoreState
import Foundation
import RemoteProtocol
import Testing
@testable import ToasttyApp

/// What the Mac sends to a paired device while a direct session's agent
/// writes: the whole text so far at a limited pace, and at once the frames
/// that the device must not miss.
@MainActor
struct RemoteLiveTextBroadcasterTests {
    private static let conversationID = RemoteConversationID(
        rawValue: UUID(uuidString: "5C1D5C1D-0000-4000-8000-00000000C330")!
    )

    @MainActor
    private final class Wire {
        var sent: [RemoteConversationLiveText] = []
        lazy var broadcaster = RemoteLiveTextBroadcaster { [unowned self] liveText in
            self.sent.append(liveText)
            return liveText.text?.text.utf8.count ?? 1
        }

        var texts: [String?] { sent.map(\.text?.text) }
    }

    private static func partial(
        _ text: String, serial: Int = 1, session: String = "process-1", fingerprints: [String] = []
    ) -> ClaudeStreamSession.PartialText {
        .init(provider: .claude, id: .init(session: session, serial: serial), text: text, transcriptFingerprints: fingerprints)
    }

    @Test func aFastStreamSendsTheWholeTextAFewTimesEachSecond() async throws {
        let wire = Wire()
        wire.broadcaster.noteNativeClients(connected: true, newClient: true)
        let started = ContinuousClock.now
        var text = ""
        // 600 pieces in bursts of 20, as Claude Code writes them.
        for piece in 0 ..< 600 {
            text += "word\(piece) "
            wire.broadcaster.note(Self.partial(text), for: Self.conversationID)
            if piece % 20 == 19 { try await Task.sleep(for: .milliseconds(20)) }
        }
        let elapsed = ContinuousClock.now - started
        let interval = RemoteLiveTextBroadcaster.sendInterval(textBytes: 0)
        // One frame at the start, then at most one for each interval.
        #expect(wire.sent.count <= Int(elapsed / interval) + 2, "\(wire.sent.count) frames in \(elapsed)")
        #expect(wire.sent.count >= 2)
        #expect(wire.texts.first == "word0 ")
        // The last pieces go out too, after the interval.
        try await Task.sleep(for: RemoteLiveTextBroadcaster.sendInterval(textBytes: text.utf8.count) + .milliseconds(200))
        #expect(wire.texts.last == text)
        // The pace slows as the text grows, so that a long answer costs
        // less on the wire, and never stops.
        #expect(RemoteLiveTextBroadcaster.sendInterval(textBytes: 0) == .milliseconds(150))
        #expect(RemoteLiveTextBroadcaster.sendInterval(textBytes: 8_192) == .milliseconds(390))
        #expect(RemoteLiveTextBroadcaster.sendInterval(textBytes: 48 * 1_024) == .milliseconds(500))
        #expect(RemoteLiveTextBroadcaster.sendInterval(textBytes: 0) > RemoteConversationLiveText.updateInterval(textBytes: 0))
        // Each frame is the start of the next one: latest wins.
        for (earlier, later) in zip(wire.sent, wire.sent.dropFirst()) {
            #expect(later.text?.text.hasPrefix(earlier.text?.text ?? "") == true)
        }
    }

    @Test func theFramesThatADeviceMustNotMissGoOutAtOnce() async throws {
        let wire = Wire()
        wire.broadcaster.noteNativeClients(connected: true, newClient: true)

        wire.broadcaster.note(Self.partial("I will list"), for: Self.conversationID)
        #expect(wire.texts == ["I will list"])
        // The text went to the conversation: its rows' IDs go out at
        // once, though the last frame was a moment ago.
        wire.broadcaster.note(Self.partial("I will list the files.", fingerprints: ["note-1"]), for: Self.conversationID)
        #expect(wire.sent.count == 2)
        #expect(wire.sent.last?.text?.text == "I will list the files.")
        #expect(wire.sent.last?.text?.rowEventIDs == [ConversationProjector.eventID(provider: .claude, fingerprint: "note-1")])
        // The same state once more sends nothing.
        wire.broadcaster.note(Self.partial("I will list the files.", fingerprints: ["note-1"]), for: Self.conversationID)
        #expect(wire.sent.count == 2)
        // The session ends right after: the device has the rows' IDs and
        // waits for the row. No frame takes the text away.
        wire.broadcaster.note(nil, for: Self.conversationID)
        #expect(wire.sent.count == 2)

        // The next text is a new one: at once.
        wire.broadcaster.note(Self.partial("Two", serial: 2), for: Self.conversationID)
        #expect(wire.sent.last?.text?.id == .init(session: "process-1", serial: 2))
        // It ends with no message, as at the end of the process: the
        // ended form goes out at once.
        wire.broadcaster.note(nil, for: Self.conversationID)
        #expect(wire.sent.last == RemoteConversationLiveText(conversationID: Self.conversationID, text: nil))
        let count = wire.sent.count
        // No timer sends more for a text that ended.
        try await Task.sleep(for: .milliseconds(400))
        wire.broadcaster.note(nil, for: Self.conversationID)
        #expect(wire.sent.count == count)

        // A new process of the same conversation counts from 1 again
        // under another session.
        wire.broadcaster.note(Self.partial("Again", session: "process-2"), for: Self.conversationID)
        #expect(wire.sent.last?.text?.id == .init(session: "process-2", serial: 1))
    }

    @Test func nothingIsSentWithoutAPhoneAndANewPhoneGetsTheTextOfNow() async throws {
        let wire = Wire()
        wire.broadcaster.note(Self.partial("The sky"), for: Self.conversationID)
        wire.broadcaster.note(Self.partial("The sky is"), for: Self.conversationID)
        try await Task.sleep(for: .milliseconds(250))
        #expect(wire.sent.isEmpty)

        wire.broadcaster.noteNativeClients(connected: true, newClient: true)
        #expect(wire.texts == ["The sky is"])
        // A second phone connects: both get the text once more.
        wire.broadcaster.noteNativeClients(connected: true, newClient: true)
        #expect(wire.texts == ["The sky is", "The sky is"])
        // A phone leaves and one stays: nothing is sent for that.
        wire.broadcaster.noteNativeClients(connected: true, newClient: false)
        #expect(wire.sent.count == 2)

        // The last phone leaves during the text. The text ends meanwhile.
        wire.broadcaster.noteNativeClients(connected: false, newClient: false)
        wire.broadcaster.note(Self.partial("The sky is blue."), for: Self.conversationID)
        wire.broadcaster.note(Self.partial("The sky is blue.", fingerprints: ["answer-1"]), for: Self.conversationID)
        #expect(wire.sent.count == 2)
        // The phone that connects next gets no text: the answer is in the
        // events that it reads.
        wire.broadcaster.noteNativeClients(connected: true, newClient: true)
        #expect(wire.sent.count == 2)
    }

    @Test func aTextOverTheFrameLimitSendsItsStartOnce() async throws {
        let wire = Wire()
        wire.broadcaster.noteNativeClients(connected: true, newClient: true)
        // "é" is two bytes: the cut must not split a character.
        let long = String(repeating: "é", count: RemoteConversationLiveText.maximumTextBytes)
        wire.broadcaster.note(Self.partial(long), for: Self.conversationID)
        let first = try #require(wire.sent.last?.text)
        #expect(first.isTruncated)
        #expect(first.text.utf8.count <= RemoteConversationLiveText.maximumTextBytes)
        #expect(long.hasPrefix(first.text))
        #expect(first.text.isEmpty == false)

        try await Task.sleep(for: .milliseconds(700))
        wire.broadcaster.note(Self.partial(long + " and more"), for: Self.conversationID)
        try await Task.sleep(for: .milliseconds(700))
        #expect(wire.sent.count == 1)
        // The frame that names the row still goes out.
        wire.broadcaster.note(Self.partial(long + " and more", fingerprints: ["long-1"]), for: Self.conversationID)
        #expect(wire.sent.count == 2)
        #expect(wire.sent.last?.text?.isInConversation == true)

        // A text of exactly the limit is whole. One more byte sends the
        // same start once more, now marked as cut.
        let exact = String(repeating: "a", count: RemoteConversationLiveText.maximumTextBytes)
        wire.broadcaster.note(Self.partial(exact, serial: 2), for: Self.conversationID)
        #expect(wire.sent.last?.text?.isTruncated == false)
        try await Task.sleep(for: .milliseconds(700))
        wire.broadcaster.note(Self.partial(exact + "b", serial: 2), for: Self.conversationID)
        #expect(wire.sent.count == 4)
        #expect(wire.sent.last?.text?.isTruncated == true)
        #expect(wire.sent.last?.text?.text == exact)

        let short = RemoteConversationLiveText.wireText(of: "short")
        #expect(short.text == "short")
        #expect(short.isTruncated == false)
    }
}
