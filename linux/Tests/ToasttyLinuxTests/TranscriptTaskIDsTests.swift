import Foundation
import Testing
@testable import ToasttyLinuxUI

/// The coordinator chat draws a block again only when the chips or cards of
/// the tasks that block names change, so the scan must find every task a
/// block names and nothing that only looks like one.
@Suite("Transcript task IDs")
struct TranscriptTaskIDsTests {
    private let first = UUID(uuidString: "07EFD7AC-7EDC-490D-B7C4-F2170545308A")!
    private let second = UUID(uuidString: "78048fb2-eae9-495f-a520-30d788a19a4a")!

    @Test func findsLinksAndCardIDsOnceInOrder() {
        let text = """
        See [Stutter](toastty://task/\(first.uuidString)) and \
        ```toastty-cards
        {"taskID":"\(second.uuidString.lowercased())"}
        ```
        and [again](toastty://task/\(first.uuidString)).
        """
        #expect(TranscriptTaskIDs.scan(text) == [first, second])
    }

    @Test func findsIDsInAReflectedBlock() {
        let reflected = String(reflecting: ["text": "[t](toastty://task/\(first.uuidString))"])
        #expect(TranscriptTaskIDs.scan(reflected) == [first])
    }

    @Test func ignoresLongerHexRunsAndBrokenShapes() {
        let id = first.uuidString
        #expect(TranscriptTaskIDs.scan("a" + id).isEmpty)
        #expect(TranscriptTaskIDs.scan(id + "0").isEmpty)
        #expect(TranscriptTaskIDs.scan(id + "-x").isEmpty)
        #expect(TranscriptTaskIDs.scan(String(id.dropLast())).isEmpty)
        #expect(TranscriptTaskIDs.scan(id.replacingOccurrences(of: "-", with: "_")).isEmpty)
        #expect(TranscriptTaskIDs.scan("").isEmpty)
        #expect(TranscriptTaskIDs.scan("(\(id))") == [first])
    }

    @Test func readsNonASCIIText() {
        #expect(TranscriptTaskIDs.scan("Tâche « \(first.uuidString) » ✓") == [first])
    }
}
