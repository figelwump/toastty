import CoreState
import CryptoKit
import Foundation
import RemoteProtocol
import Testing
@testable import ToasttyApp

@MainActor
struct RemoteTranscriptTailerTests {
    static let conversationID = RemoteConversationID(rawValue: UUID(uuidString: "dddddddd-dddd-dddd-dddd-dddddddddddd")!)

    private final class EventCollector {
        var observationBatches: [[ProviderTranscriptObservation]] = []
        var linkedFileReferences: [String] = []
        var fileReplacedCount = 0
        /// The number of batches delivered before each `initialReadComplete`.
        var caughtUpAfterBatchCounts: [Int] = []

        var allObservations: [ProviderTranscriptObservation] {
            observationBatches.flatMap { $0 }
        }
    }

    private static func makeTemporaryFile() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-tailer-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("rollout.jsonl")
    }

    private static func waitUntil(
        timeoutSeconds: Double = 5,
        _ condition: @MainActor () -> Bool
    ) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeoutSeconds))
        while ContinuousClock.now < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    @Test func cachedPageAcceptsAppendsButRejectsARewrittenPrefix() throws {
        let fileURL = try Self.makeTemporaryFile()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let prefix = Data(CodexRolloutFixtures.basicSession.utf8)
        try prefix.write(to: fileURL)
        let handle = try FileHandle(forUpdating: fileURL)
        defer { try? handle.close() }
        let cache = CoordinatorTranscriptPageCache(
            url: fileURL.deletingLastPathComponent().appendingPathComponent("page.json"),
            nativeSessionID: "session"
        )
        let page = ConversationEventPage(
            conversationID: Self.conversationID, projectionRunID: RemoteProjectionRunID(),
            projectionGeneration: 1, events: [], latestSequence: 0
        )
        let cardMessage = ConversationEvent(
            conversationID: Self.conversationID, sequence: 1, eventID: "card-message",
            timestamp: Date(timeIntervalSince1970: 1_800_000_000), provider: .codex,
            payload: .assistantMessage(ConversationAssistantMessagePayload(text: "Card message", phase: .final))
        )
        var digest = SHA256()
        digest.update(data: prefix)
        cache.save(
            CoordinatorTranscriptPage(events: page, cardMessages: [cardMessage]),
            for: handle, path: fileURL.path, provider: .codex, length: UInt64(prefix.count), digest: digest
        )

        let end = try handle.seekToEnd()
        try handle.write(contentsOf: Data("\n".utf8))
        let cached = try #require(cache.read(from: handle, path: fileURL.path, conversationID: Self.conversationID, provider: .codex))
        #expect(cached.events == page)
        #expect(cached.cardMessages == [cardMessage])
        #expect(try handle.offset() == end + 1)

        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data("!".utf8))
        #expect(cache.read(from: handle, path: fileURL.path, conversationID: Self.conversationID, provider: .codex) == nil)
    }

    @Test(arguments: [0, 1_400])
    func initialReadCompletesAfterEveryBatchAndOnlyOnce(messageCount: Int) async throws {
        let fileURL = try Self.makeTemporaryFile()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        func line(_ index: Int) -> String {
            let text = "Message \(index) " + String(repeating: "text ", count: 80)
            return #"{"timestamp":"2026-08-07T10:00:05.000Z","type":"event_msg","payload":{"type":"user_message","message":"\#(text)"}}"#
        }
        // More than one read chunk and observation batch, ending without a
        // newline. An empty file must report completion too.
        try (0 ..< messageCount).map(line).joined(separator: "\n")
            .write(to: fileURL, atomically: false, encoding: .utf8)
        var received = 0
        var countsAtCompletion: [Int] = []
        let tailer = RemoteTranscriptTailer(
            conversationID: Self.conversationID, fileURL: fileURL, provider: .codex,
            makeParser: { CodexRolloutTranscriptParser() }, pollIntervalNanoseconds: 50_000_000
        ) { _, event in
            switch event {
            case .observations(let observations, _): received += observations.count
            case .initialReadComplete: countsAtCompletion.append(received)
            case .verifiedPageAvailable, .initialReadStarted: break
            case .initialReadUnavailable: Issue.record("The file is readable")
            case .fileReplaced: Issue.record("The file was not replaced")
            }
        }
        #expect(tailer.isReadingInitialContent)
        tailer.start()
        defer { tailer.stop() }
        await Self.waitUntil { countsAtCompletion.isEmpty == false }
        #expect(countsAtCompletion == [messageCount])
        #expect(tailer.isReadingInitialContent == false)
        let handle = try FileHandle(forWritingTo: fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(("\n" + line(messageCount) + "\n").utf8))
        try handle.close()
        await Self.waitUntil { received == messageCount + 1 }
        #expect(received == messageCount + 1)
        #expect(countsAtCompletion == [messageCount])
    }

    @Test func missingFileBecomesReadableUnderANewReadID() async throws {
        let fileURL = try Self.makeTemporaryFile()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        var unavailable = false
        var completed = false
        var received = 0
        let tailer = RemoteTranscriptTailer(
            conversationID: Self.conversationID, fileURL: fileURL, provider: .codex,
            makeParser: { CodexRolloutTranscriptParser() }, pollIntervalNanoseconds: 50_000_000
        ) { _, event in
            switch event {
            case .initialReadUnavailable: unavailable = true
            case .initialReadComplete: completed = true
            case .observations(let observations, _): received += observations.count
            case .verifiedPageAvailable, .initialReadStarted: break
            case .fileReplaced: Issue.record("No file had been read yet")
            }
        }
        tailer.start()
        defer { tailer.stop() }
        await Self.waitUntil { unavailable }
        #expect(unavailable)
        #expect(tailer.isReadingInitialContent == false)
        let unavailableID = tailer.id
        try CodexRolloutFixtures.basicSession.write(to: fileURL, atomically: true, encoding: .utf8)
        await Self.waitUntil { completed }
        #expect(completed)
        #expect(received > 0)
        #expect(tailer.id != unavailableID)
        #expect(tailer.isReadingInitialContent == false)
    }

    @Test func tailsInitialContentAndAppends() async throws {
        let fileURL = try Self.makeTemporaryFile()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        try CodexRolloutFixtures.basicSession.write(to: fileURL, atomically: true, encoding: .utf8)

        let collector = EventCollector()
        let tailer = RemoteTranscriptTailer(
            conversationID: Self.conversationID,
            fileURL: fileURL,
            provider: .codex,
            makeParser: { CodexRolloutTranscriptParser() },
            pollIntervalNanoseconds: 50_000_000
        ) { _, event in
            switch event {
            case .observations(let observations, _):
                collector.observationBatches.append(observations)
            case .initialReadComplete:
                collector.caughtUpAfterBatchCounts.append(collector.observationBatches.count)
            case .verifiedPageAvailable, .initialReadStarted, .initialReadUnavailable:
                break
            case .fileReplaced:
                collector.fileReplacedCount += 1
            }
        }
        tailer.start()
        defer { tailer.stop() }

        await Self.waitUntil {
            collector.allObservations.contains { observation in
                if case .turnEnded = observation.payload { return true }
                return false
            }
        }
        let expected = CodexRolloutTranscriptParser.parseContents(CodexRolloutFixtures.basicSession).observations
        #expect(collector.allObservations == expected)
        // The replay reports catching up once, after every initial batch.
        await Self.waitUntil { collector.caughtUpAfterBatchCounts.isEmpty == false }
        #expect(collector.caughtUpAfterBatchCounts == [collector.observationBatches.count])
        #expect(tailer.isReadingInitialContent == false)

        // Append the resumed continuation; the tailer picks up only the new
        // records with fingerprints consistent with a continuous parse.
        let handle = try FileHandle(forWritingTo: fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(CodexRolloutFixtures.resumeContinuation.utf8))
        try handle.close()

        let fullExpected = CodexRolloutTranscriptParser
            .parseContents(CodexRolloutFixtures.basicSession + CodexRolloutFixtures.resumeContinuation)
            .observations
        await Self.waitUntil { collector.allObservations.count == fullExpected.count }
        #expect(collector.allObservations == fullExpected)
        #expect(collector.fileReplacedCount == 0)
        #expect(collector.caughtUpAfterBatchCounts.count == 1)
    }

    @Test func tailsClaudeTranscriptThroughProviderFactory() async throws {
        let fileURL = try Self.makeTemporaryFile()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        try ClaudeTranscriptFixtures.basicSession.write(to: fileURL, atomically: true, encoding: .utf8)

        let collector = EventCollector()
        let tailer = RemoteTranscriptTailer(
            conversationID: Self.conversationID,
            fileURL: fileURL,
            provider: .claude,
            makeParser: {
                ProviderTranscriptSupport.makeParser(for: .claude) ?? CodexRolloutTranscriptParser()
            },
            pollIntervalNanoseconds: 50_000_000
        ) { _, event in
            if case .observations(let observations, _) = event {
                collector.observationBatches.append(observations)
            }
        }
        tailer.start()
        defer { tailer.stop() }

        let expected = ClaudeTranscriptParser.parseContents(ClaudeTranscriptFixtures.basicSession).observations
        await Self.waitUntil { collector.allObservations.count == expected.count }
        #expect(collector.allObservations == expected)

        // A Claude transcript never carries a completed-turn signal, so the
        // provider-agnostic tailer path stays read-only.
        let sawCompletedTurn = collector.allObservations.contains { observation in
            if case .turnEnded(_, reason: .completed) = observation.payload { return true }
            return false
        }
        #expect(sawCompletedTurn == false)
    }

    @Test func batchesCarryFileReferencesLinkedFromAssistantText() async throws {
        let fileURL = try Self.makeTemporaryFile()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let sessionID = ClaudeTranscriptFixtures.sessionID
        let lines = [
            #"{"type":"user","sessionId":"\#(sessionID)","uuid":"u-0100","parentUuid":null,"isSidechain":false,"timestamp":"2026-08-07T09:02:00.000Z","promptId":"prompt-9","message":{"role":"user","content":"Read [this](/etc/hosts)"}}"#,
            #"{"type":"assistant","sessionId":"\#(sessionID)","uuid":"a-0100","parentUuid":"u-0100","isSidechain":false,"timestamp":"2026-08-07T09:02:05.000Z","message":{"role":"assistant","model":"claude-opus-5","stop_reason":"end_turn","content":[{"type":"text","text":"Wrote [the plan](../other-worktree/plan.md#L3)."}]}}"#,
        ]
        try (lines.joined(separator: "\n") + "\n").write(to: fileURL, atomically: true, encoding: .utf8)

        let collector = EventCollector()
        let tailer = RemoteTranscriptTailer(
            conversationID: Self.conversationID,
            fileURL: fileURL,
            provider: .claude,
            makeParser: { ClaudeTranscriptParser() },
            pollIntervalNanoseconds: 50_000_000
        ) { _, event in
            if case .observations(_, let linkedFileReferences) = event {
                collector.linkedFileReferences.append(contentsOf: linkedFileReferences)
            }
        }
        tailer.start()
        defer { tailer.stop() }

        await Self.waitUntil { collector.linkedFileReferences.isEmpty == false }
        #expect(collector.linkedFileReferences == ["../other-worktree/plan.md#L3"])
    }

    @Test(arguments: [false, true])
    func truncationOrReplacementStopsTailer(replace: Bool) async throws {
        let fileURL = try Self.makeTemporaryFile()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        try CodexRolloutFixtures.basicSession.write(to: fileURL, atomically: true, encoding: .utf8)

        let collector = EventCollector()
        let tailer = RemoteTranscriptTailer(
            conversationID: Self.conversationID,
            fileURL: fileURL,
            provider: .codex,
            makeParser: { CodexRolloutTranscriptParser() },
            pollIntervalNanoseconds: 50_000_000
        ) { _, event in
            switch event {
            case .observations(let observations, _):
                collector.observationBatches.append(observations)
            case .initialReadComplete:
                collector.caughtUpAfterBatchCounts.append(collector.observationBatches.count)
            case .verifiedPageAvailable, .initialReadStarted, .initialReadUnavailable:
                break
            case .fileReplaced:
                collector.fileReplacedCount += 1
            }
        }
        tailer.start()
        defer { tailer.stop() }

        await Self.waitUntil { !collector.caughtUpAfterBatchCounts.isEmpty }
        try #require(!collector.caughtUpAfterBatchCounts.isEmpty)

        if replace {
            // Size alone cannot identify a rotation to an equally long file.
            try Data(CodexRolloutFixtures.basicSession.utf8).write(to: fileURL, options: .atomic)
        } else {
            // Keep the inode so only the shrink can trigger a restart.
            let handle = try FileHandle(forWritingTo: fileURL)
            try handle.truncate(atOffset: 0)
            try handle.close()
        }
        await Self.waitUntil { collector.fileReplacedCount > 0 }
        #expect(collector.fileReplacedCount == 1)
    }

    @Test func partialLinesAreBufferedUntilComplete() async throws {
        let fileURL = try Self.makeTemporaryFile()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let fullLine = #"{"timestamp":"2026-08-07T10:00:05.000Z","type":"event_msg","payload":{"type":"user_message","message":"buffered line","images":[],"local_images":[],"audio":[],"local_audio":[],"text_elements":[]}}"#
        let splitIndex = fullLine.index(fullLine.startIndex, offsetBy: 60)
        try String(fullLine[..<splitIndex]).write(to: fileURL, atomically: false, encoding: .utf8)

        let collector = EventCollector()
        let tailer = RemoteTranscriptTailer(
            conversationID: Self.conversationID,
            fileURL: fileURL,
            provider: .codex,
            makeParser: { CodexRolloutTranscriptParser() },
            pollIntervalNanoseconds: 50_000_000
        ) { _, event in
            if case .observations(let observations, _) = event {
                collector.observationBatches.append(observations)
            }
        }
        tailer.start()
        defer { tailer.stop() }

        // Give the tailer a few polls with only the partial line present.
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(collector.allObservations.isEmpty)

        let handle = try FileHandle(forWritingTo: fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((String(fullLine[splitIndex...]) + "\n").utf8))
        try handle.close()

        await Self.waitUntil { collector.allObservations.count == 1 }
        guard case .transcript(.userMessage(let payload)) = collector.allObservations.first?.payload else {
            Issue.record("Expected the buffered user message")
            return
        }
        #expect(payload.text == "buffered line")
    }

    @Test func completeFinalRecordWithoutNewlineIsFlushed() async throws {
        let fileURL = try Self.makeTemporaryFile()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let line = #"{"timestamp":"2026-08-07T10:00:05.000Z","type":"event_msg","payload":{"type":"user_message","message":"final record","images":[],"local_images":[],"audio":[],"local_audio":[],"text_elements":[]}}"#
        try line.write(to: fileURL, atomically: false, encoding: .utf8)

        let collector = EventCollector()
        let tailer = RemoteTranscriptTailer(
            conversationID: Self.conversationID,
            fileURL: fileURL,
            provider: .codex,
            makeParser: { CodexRolloutTranscriptParser() },
            pollIntervalNanoseconds: 50_000_000
        ) { _, event in
            if case .observations(let observations, _) = event {
                collector.observationBatches.append(observations)
            }
        }
        tailer.start()
        defer { tailer.stop() }

        await Self.waitUntil { collector.allObservations.count == 1 }
        guard case .transcript(.userMessage(let payload)) = collector.allObservations.first?.payload else {
            Issue.record("Expected final user message")
            return
        }
        #expect(payload.text == "final record")

        let handle = try FileHandle(forWritingTo: fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\n".utf8))
        let nextLine =
            #"{"timestamp":"2026-08-07T10:00:06.000Z","type":"event_msg","payload":{"type":"user_message","message":"next record","images":[],"local_images":[],"audio":[],"local_audio":[],"text_elements":[]}}"#
        try handle.write(contentsOf: Data(
            nextLine.utf8
        ))
        try handle.write(contentsOf: Data("\n".utf8))
        try handle.close()

        await Self.waitUntil { collector.allObservations.count == 2 }
        #expect(collector.allObservations.count == 2)
    }

    @Test func routineLogMetadataOmitsTranscriptAndFilesystemDetails() {
        let sensitiveValues = [
            "person@example.com",
            "mac.tailnet.ts.net",
            "/Users/person/Secret Project/rollout.jsonl",
            "Confidential session title",
            "prompt contents",
            "transcript contents",
        ]
        let metadataSets = [
            RemoteTranscriptTailer.readFailureLogMetadata(provider: .codex),
            RemoteTranscriptTailer.oversizedRecordLogMetadata(provider: .claude, byteCount: 9_000_000),
        ]
        let serialized = metadataSets
            .flatMap { $0.flatMap { [$0.key, $0.value] } }
            .joined(separator: " ")

        #expect(metadataSets[0] == ["provider": "codex"])
        #expect(metadataSets[1] == ["provider": "claude", "bytes": "9000000"])
        for sensitiveValue in sensitiveValues {
            #expect(serialized.contains(sensitiveValue) == false)
        }
    }
}
