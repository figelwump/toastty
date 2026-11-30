import CoreState
import Foundation
import Testing

struct TaskTemporaryFilesTests {
    @Test func claudeNamesAProjectFolderAfterItsPathWithEveryOtherCharacterAHyphen() {
        #expect(TaskTemporaryFiles.claudeProjectName(forDirectory: "/home/me/Code/toastty-fix_tabs.2")
            == "-home-me-Code-toastty-fix-tabs-2")
        #expect(TaskTemporaryFiles.claudeProjectName(forDirectory: "/Users/me/Café") == "-Users-me-Caf-")
    }

    @Test func theTaskFolderIsInTheFirstTemporaryDirectory() {
        let id = UUID()
        #expect(TaskTemporaryFiles.taskDirectoryPath(taskID: id, temporaryRoots: ["/var/tmp/T/", "/tmp"])
            == "/var/tmp/T/toastty-task-\(id.uuidString)")
        #expect(TaskTemporaryFiles.taskDirectoryPath(taskID: id, temporaryRoots: []) == nil)
    }

    @Test func aTaskOwnsItsOwnConversationsButNotTheOneItForkedFrom() {
        var record = TaskRecord(createdAt: Date(), text: "x", title: "x", slug: "x", source: .cli)
        record.operation.agentLaunch = .init(sessionID: "launched", at: Date(), forkConversationID: "fork")
        record.operation.worktreeSession = .init(workspaceID: UUID(), panelID: UUID(), forked: true, nativeConversationID: "worktree")
        // The session that moved into the worktree is the one setup launched.
        record.startWork = TaskStartWork(
            branchPrefix: "feat",
            source: .init(sessionID: "launched", panelID: UUID(), agent: "claude", conversationID: "moved"),
            requestedAt: Date()
        )
        #expect(TaskTemporaryFiles.ownConversationIDs(record) == ["fork", "worktree", "moved"])

        // A task created with --fork names its creator's session as the
        // source: that conversation stays the creator's.
        record.forkSource = .init(sessionID: "creator", panelID: UUID(), agent: "claude", conversationID: "creator-conversation")
        record.startWork?.source = record.forkSource
        #expect(TaskTemporaryFiles.ownConversationIDs(record) == ["fork", "worktree"])

        // A name that is not one folder is never used.
        record.operation.worktreeSession?.nativeConversationID = "../escape"
        #expect(TaskTemporaryFiles.ownConversationIDs(record) == ["fork"])
    }

    @Test func aTranscriptRanInTheWorktreeWhenItsWorkingDirectoryIsTheWorktreeOrBelowIt() {
        let worktree = "/home/me/Code/toastty-fix"
        #expect(TaskTemporaryFiles.transcriptRan(in: worktree, transcriptPrefix: #"{"cwd":"/home/me/Code/toastty-fix","x":1}"#))
        #expect(TaskTemporaryFiles.transcriptRan(in: worktree, transcriptPrefix: #"{"cwd":"/home/me/Code/toastty-fix/Sources"}"#))
        // A sibling whose name starts the same is another directory.
        #expect(TaskTemporaryFiles.transcriptRan(in: worktree, transcriptPrefix: #"{"cwd":"/home/me/Code/toastty-fix-2"}"#) == false)
        #expect(TaskTemporaryFiles.transcriptRan(in: worktree, transcriptPrefix: #"{"cwd":"/home/me/Code/toastty"}"#) == false)
        #expect(TaskTemporaryFiles.transcriptRan(in: #"/tmp/a"b"#, transcriptPrefix: #"{"cwd":"/tmp/a\"b"}"#))
    }

    @Test func pathsAreWithinADirectoryOnlyAtAComponentBoundary() {
        #expect(TaskTemporaryFiles.path("/tmp/a", isWithin: "/tmp/a"))
        #expect(TaskTemporaryFiles.path("/tmp/a/b", isWithin: "/tmp/a/"))
        #expect(TaskTemporaryFiles.path("/tmp/ab", isWithin: "/tmp/a") == false)
    }

    @Test func aRecordSavedBeforeTemporaryFilesLoadsAndOneWithThemRoundTrips() throws {
        var record = TaskRecord(createdAt: Date(timeIntervalSince1970: 1_000), text: "x", title: "x", slug: "x", source: .cli)
        let encoder = JSONEncoder()
        var old = try #require(JSONSerialization.jsonObject(with: encoder.encode(record)) as? [String: Any])
        old.removeValue(forKey: "temporaryFiles")
        let decoded = try JSONDecoder().decode(TaskRecord.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(decoded.temporaryFiles == nil)

        record.temporaryFiles = TaskTemporaryFilesCleanup(
            removed: ["/tmp/toastty-task-x"],
            kept: [.init(path: "/tmp/claude-1/p/c", reason: .inUse, detail: "/tmp/claude-1/p/c/out.log")],
            lastPassAt: Date(timeIntervalSince1970: 2_000)
        )
        let again = try JSONDecoder().decode(TaskRecord.self, from: encoder.encode(record))
        #expect(again.temporaryFiles == record.temporaryFiles)
        #expect(again.temporaryFiles?.needsAnotherPass == true)
    }
}
