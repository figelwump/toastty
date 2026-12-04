import CoreState
import Foundation
import Testing
@testable import ToasttyApp

/// Removing finished tasks' temporary folders, on disposable folders in each
/// test's own directory: never the real temporary directory.
@MainActor
struct TaskTemporaryFilesTests {
    /// The paths a test says are open; the pass reads them off the main actor.
    final class OpenPaths: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String]? = []
        func set(_ value: [String]?) {
            lock.lock()
            defer { lock.unlock() }
            paths = value
        }

        func get() -> [String]? {
            lock.lock()
            defer { lock.unlock() }
            return paths
        }
    }

    @MainActor
    final class Folders {
        let fixture: TaskCoordinatorTests.Fixture
        let temporary: URL
        let claudeProjects: URL
        let scratchpads: URL
        let open = OpenPaths()

        init() throws {
            fixture = try TaskCoordinatorTests.Fixture()
            temporary = fixture.root.appendingPathComponent("tmp", isDirectory: true)
            claudeProjects = fixture.root.appendingPathComponent("claude-config/projects", isDirectory: true)
            scratchpads = fixture.root.appendingPathComponent("scratchpad-documents", isDirectory: true)
            for directory in [temporary, claudeProjects, scratchpads] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            let open = open
            fixture.coordinator.temporaryFileLocations = TaskTemporaryFileLocations(
                roots: [.init(path: temporary.path, resolvedPath: temporary.path)],
                userID: getuid(),
                claudeProjectsDirectory: claudeProjects.path,
                evidenceDirectories: [scratchpads.path],
                openPaths: { open.get() }
            )
        }

        var claudeRoot: URL { temporary.appendingPathComponent("claude-\(getuid())", isDirectory: true) }

        func claudeFolder(directory: String, conversation: String) -> URL {
            claudeRoot
                .appendingPathComponent(TaskTemporaryFiles.claudeProjectName(forDirectory: directory), isDirectory: true)
                .appendingPathComponent(conversation, isDirectory: true)
        }

        /// A folder with one file in it; returns the file.
        @discardableResult
        func makeFolder(_ folder: URL, file: String = "out.txt") throws -> URL {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(file)
            try Data("x".utf8).write(to: url)
            return url
        }

        nonisolated static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

        /// JSON as Toastty's stores write it, with each `/` escaped.
        func savedJSON<Value: Encodable>(_ value: Value) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(value)
            #expect(String(decoding: data, as: UTF8.self).contains("\\/"))
            return data
        }

        /// The pass that runs when `task` ends.
        func pass(_ task: TaskRecord) async {
            fixture.coordinator.removeTemporaryFiles(ofTasks: [task.id])
            await fixture.waitUntil("the temporary files pass ends") { fixture.coordinator.temporaryFilesPass == nil }
        }

        func taskFolder(_ task: TaskRecord) -> URL {
            temporary.appendingPathComponent("toastty-task-\(task.id.uuidString)", isDirectory: true)
        }

        func startedTask() async throws -> TaskRecord {
            let created = try await fixture.coordinator.create(TaskCreateRequest(text: "x", workspaceID: fixture.workspaceID, agent: "claude"))
            await fixture.waitForSetup(created.id)
            return try #require(fixture.record(created.id))
        }
    }

    @Test func aFinishedTaskLosesOnlyItsOwnFoldersOnceItsTaskSpaceClosesAndNothingUsesThem() async throws {
        let folders = try Folders()
        let fixture = folders.fixture
        let task = try await folders.startedTask()
        let projectRoot = try #require(task.projectRoot)
        fixture.coordinator.records.update(id: task.id) { $0.operation.agentLaunch?.forkConversationID = "own-conversation" }
        #expect(fixture.coordinator.temporaryDirectoryPath(taskID: task.id)
            == folders.temporary.appendingPathComponent("toastty-task-\(task.id.uuidString)").path)

        let taskFolder = folders.temporary.appendingPathComponent("toastty-task-\(task.id.uuidString)", isDirectory: true)
        let script = try folders.makeFolder(taskFolder, file: "script.sh")
        let conversationFolder = folders.claudeFolder(directory: projectRoot, conversation: "own-conversation")
        try folders.makeFolder(conversationFolder.appendingPathComponent("scratchpad", isDirectory: true))
        // Another task's folders, another conversation in the same project,
        // and a file at a fixed path all stay.
        let otherTaskFolder = folders.temporary.appendingPathComponent("toastty-task-\(UUID().uuidString)", isDirectory: true)
        try folders.makeFolder(otherTaskFolder)
        let otherConversation = folders.claudeFolder(directory: projectRoot, conversation: "other-conversation")
        try folders.makeFolder(otherConversation)
        let fixedPath = folders.temporary.appendingPathComponent("report.png")
        try Data("png".utf8).write(to: fixedPath)

        // An open task space keeps everything, also once the task is done.
        try fixture.coordinator.markDone(taskID: task.id)
        await folders.pass(task)
        #expect(Folders.exists(script))
        #expect(Folders.exists(conversationFolder))
        #expect(fixture.record(task.id)?.temporaryFiles == nil)

        // Closed, but a process has the script open: that folder waits.
        _ = fixture.store.send(.closeWorkspace(workspaceID: try #require(task.taskSpaceWorkspaceID)))
        folders.open.set([script.path])
        await folders.pass(task)
        #expect(Folders.exists(script))
        #expect(Folders.exists(conversationFolder) == false)
        var cleanup = try #require(fixture.record(task.id)?.temporaryFiles)
        #expect(cleanup.removed == [conversationFolder.path])
        #expect(cleanup.kept == [.init(path: taskFolder.path, reason: .inUse, detail: script.path)])

        // When the task ends again, such as at Archive, a folder kept then
        // is checked again. Without a list of open files, nothing goes.
        folders.open.set(nil)
        await folders.pass(task)
        #expect(Folders.exists(script))
        #expect(fixture.record(task.id)?.temporaryFiles?.kept.first?.reason == .inUse)

        folders.open.set([])
        await folders.pass(task)
        #expect(Folders.exists(taskFolder) == false)
        cleanup = try #require(fixture.record(task.id)?.temporaryFiles)
        #expect(cleanup.removed == [conversationFolder.path, taskFolder.path])
        #expect(cleanup.kept.isEmpty)

        #expect(Folders.exists(otherTaskFolder))
        #expect(Folders.exists(otherConversation))
        #expect(Folders.exists(fixedPath))
        fixture.coordinator.records.flushForTesting()
        #expect(fixture.savedRecord(task.id)?.temporaryFiles?.removed.count == 2)
    }

    @Test func worktreeConversationsCountByTheirTranscriptAndLinksAndScratchpadEvidenceStay() async throws {
        let folders = try Folders()
        let fixture = folders.fixture
        let task = try await folders.startedTask()
        let projectRoot = try #require(task.projectRoot)
        let worktree = fixture.root.appendingPathComponent("project-fix", isDirectory: true).path
        fixture.coordinator.records.update(id: task.id) {
            $0.operation.worktree = .init(path: worktree, branch: "fix/x", checkoutRoot: projectRoot, added: true)
        }
        let transcripts = folders.claudeProjects
            .appendingPathComponent(TaskTemporaryFiles.claudeProjectName(forDirectory: worktree), isDirectory: true)
        try FileManager.default.createDirectory(at: transcripts, withIntermediateDirectories: true)
        func conversation(_ name: String, ranIn directory: String?) throws -> URL {
            let folder = folders.claudeFolder(directory: worktree, conversation: name)
            try folders.makeFolder(folder)
            if let directory {
                let line = #"{"type":"user","cwd":"\#(directory)","sessionId":"\#(name)"}"# + "\n"
                try Data(line.utf8).write(to: transcripts.appendingPathComponent("\(name).jsonl"))
            }
            return folder
        }
        let ranHere = try conversation("ran-here", ranIn: worktree + "/Sources")
        let ranElsewhere = try conversation("ran-elsewhere", ranIn: worktree + "-2")
        let noTranscript = try conversation("no-transcript", ranIn: nil)
        // From an earlier worktree at the same path: older than the task.
        let older = try conversation("older", ranIn: worktree)
        try FileManager.default.setAttributes(
            [.modificationDate: task.createdAt.addingTimeInterval(-3600)], ofItemAtPath: older.path
        )
        // A report links to a file in this one.
        let linked = try conversation("linked", ranIn: worktree)
        let evidence = linked.appendingPathComponent("out.txt").path
        // Written as the Scratchpad store writes it: JSON escapes each `/`.
        try folders.savedJSON(["html": "<a href=\"file://\(evidence)\">proof</a>"])
            .write(to: folders.scratchpads.appendingPathComponent("report.json"))
        // A link in the task folder's place leads elsewhere: it stays, and
        // so does what it points to.
        let outside = fixture.root.appendingPathComponent("outside", isDirectory: true)
        let outsideFile = try folders.makeFolder(outside)
        try FileManager.default.createSymbolicLink(
            atPath: folders.temporary.appendingPathComponent("toastty-task-\(task.id.uuidString)").path,
            withDestinationPath: outside.path
        )

        try fixture.coordinator.markDone(taskID: task.id)
        _ = fixture.store.send(.closeWorkspace(workspaceID: try #require(task.taskSpaceWorkspaceID)))
        let later = try conversation("later-task", ranIn: worktree)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: later.path)
        await folders.pass(task)

        #expect(Folders.exists(ranHere) == false)
        #expect(Folders.exists(later))
        #expect(Folders.exists(ranElsewhere))
        #expect(Folders.exists(noTranscript))
        #expect(Folders.exists(older))
        #expect(Folders.exists(linked))
        #expect(Folders.exists(outsideFile))
        let cleanup = try #require(fixture.record(task.id)?.temporaryFiles)
        #expect(cleanup.removed == [ranHere.path])
        #expect(cleanup.kept == [.init(path: linked.path, reason: .linkedFromScratchpad, detail: linked.path)])
    }

    /// Continue as New Task hands the saved context or last reply to the
    /// next task: a folder it names stays, as one a Scratchpad links to.
    @Test func aFolderTheSavedContextNamesStaysForContinueAsNew() async throws {
        let folders = try Folders()
        let fixture = folders.fixture
        let named = try await folders.startedTask()
        let plain = try await folders.startedTask()
        let log = try folders.makeFolder(folders.taskFolder(named), file: "build.log")
        try folders.makeFolder(folders.taskFolder(plain))
        let saved = fixture.root.appendingPathComponent("workspace-overview.json")
        try folders.savedJSON(["contexts": ["x": ["text": "The failing build log is at \(log.path)."]]]).write(to: saved)
        fixture.coordinator.temporaryFileLocations?.savedContextFiles = [saved.path]

        for task in [named, plain] {
            try fixture.coordinator.markDone(taskID: task.id)
            _ = fixture.store.send(.closeWorkspace(workspaceID: try #require(task.taskSpaceWorkspaceID)))
            await folders.pass(task)
        }
        let namedFolderStays = Folders.exists(log)
        let plainFolderStays = Folders.exists(folders.taskFolder(plain))
        let kept = fixture.record(named.id)?.temporaryFiles?.kept
        #expect(namedFolderStays)
        #expect(plainFolderStays == false)
        #expect(kept == [.init(path: folders.taskFolder(named).path, reason: .namedInSavedContext, detail: folders.taskFolder(named).path)])
    }

    /// Cleanup runs when a task ends, for that task only: never at launch
    /// or on a schedule, and never for another finished task.
    @Test func onlyTheTaskThatEndsLosesItsFoldersAndOnlyWhenItEnds() async throws {
        let folders = try Folders()
        let fixture = folders.fixture
        fixture.coordinator.temporaryFilesCloseDelay = .milliseconds(10)
        let earlier = try await folders.startedTask()
        let ending = try await folders.startedTask()
        let notDone = try await folders.startedTask()
        for task in [earlier, ending, notDone] {
            try folders.makeFolder(folders.taskFolder(task))
        }
        // A task that finished before this launch, with its task space
        // closed: its end came and went.
        fixture.coordinator.records.update(id: earlier.id) { $0.doneAt = Date() }
        _ = fixture.store.send(.closeWorkspace(workspaceID: try #require(earlier.taskSpaceWorkspaceID)))

        // Launch, with the release monitor's loop running often.
        let board = TaskBoardStore(
            coordinator: fixture.coordinator,
            store: fixture.store,
            sessionRuntimeStore: fixture.sessionRuntimeStore,
            pullRequests: PullRequestStateCache(runner: TaskAppControlTests.OfflineGitHub()),
            refreshInterval: nil,
            releaseCheckInterval: .milliseconds(10)
        )
        fixture.coordinator.board = board
        try await Task.sleep(for: .milliseconds(200))
        // Plain values: a failure then reports them, not the fixture.
        let passedAtLaunch = fixture.coordinator.temporaryFilesPass != nil
            || fixture.record(earlier.id)?.temporaryFiles != nil
        let earlierFolderAfterLaunch = Folders.exists(folders.taskFolder(earlier))
        #expect(passedAtLaunch == false)
        #expect(earlierFolderAfterLaunch)

        // Closing a task space that is not finished does not end its task.
        _ = fixture.store.send(.closeWorkspace(workspaceID: try #require(notDone.taskSpaceWorkspaceID)))
        // The ending task: Done, then its task space closes.
        try fixture.coordinator.markDone(taskID: ending.id)
        _ = fixture.store.send(.closeWorkspace(workspaceID: try #require(ending.taskSpaceWorkspaceID)))
        await fixture.waitUntil("the ending task's folders are checked") {
            fixture.record(ending.id)?.temporaryFiles != nil && fixture.coordinator.temporaryFilesPass == nil
        }
        let endingFolder = Folders.exists(folders.taskFolder(ending))
        let earlierFolder = Folders.exists(folders.taskFolder(earlier))
        let notDoneFolder = Folders.exists(folders.taskFolder(notDone))
        let othersChecked = fixture.record(earlier.id)?.temporaryFiles != nil
            || fixture.record(notDone.id)?.temporaryFiles != nil
        #expect(endingFolder == false)
        #expect(earlierFolder)
        #expect(notDoneFolder)
        #expect(othersChecked == false)
        withExtendedLifetime(board) {}
    }

    @Test func temporaryRootsAreNamedAsOpenFilesAreReportedWithEveryLinkResolved() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("toastty-real-path-\(UUID().uuidString)", isDirectory: true)
        let target = folder.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let link = folder.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let resolvedTarget = TaskOpenPaths.realPath(target.path)
        #expect(TaskOpenPaths.realPath(link.path) == resolvedTarget)
        #expect(TaskOpenPaths.realPath(folder.appendingPathComponent("missing").path)
            == folder.appendingPathComponent("missing").path)
        #if os(macOS)
        // lsof reports files in /tmp under /private/tmp.
        #expect(TaskOpenPaths.realPath("/tmp") == "/private/tmp")
        #expect(resolvedTarget.hasPrefix("/private/"))
        #endif

        let locations = TaskTemporaryFileLocations.live(
            runtimePaths: ToasttyRuntimePaths.resolve(homeDirectoryPath: folder.path, environment: [:]),
            environment: [:]
        )
        for root in locations.roots {
            #expect(root.resolvedPath == TaskOpenPaths.realPath(root.path))
        }
    }

    // A reader that stops returning fails here instead of holding up the
    // whole test run.
    @Test(.timeLimit(.minutes(1)))
    func theOpenPathsListHasAFileThisProcessHoldsOpenAndItsWorkingDirectory() async throws {
        // The system temporary directory, as the cleanup names it: on macOS
        // under /private/var, where lsof reports its files.
        let root = TaskOpenPaths.realPath(FileManager.default.temporaryDirectory.path)
        let folder = URL(filePath: root).appendingPathComponent("toastty-open-paths-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("held.log")
        try Data("x".utf8).write(to: file)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }

        // Off the main thread, as the cleanup pass reads them.
        let paths = try #require(await Task.detached { TaskOpenPaths.read() }.value)
        #expect(paths.contains(file.path))
        #expect(paths.contains(FileManager.default.currentDirectoryPath))

        // The lsof reader, as on macOS, where lsof is installed. It returns
        // within its timeout either way.
        if ["/usr/sbin/lsof", "/usr/bin/lsof"].contains(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            let started = Date()
            let listed = await Task.detached { TaskOpenPaths.fromLsof(timeout: 20) }.value
            #expect(Date().timeIntervalSince(started) < 25)
            let lsofPaths = try #require(listed)
            #expect(lsofPaths.contains(file.path))
        }
    }

    @Test func withoutLocationsNothingIsRemovedAndTaskGetNamesNoFolder() async throws {
        let fixture = try TaskCoordinatorTests.Fixture()
        let created = try await fixture.coordinator.create(TaskCreateRequest(text: "x", workspaceID: fixture.workspaceID, agent: "claude"))
        await fixture.waitForSetup(created.id)
        try fixture.coordinator.markDone(taskID: created.id)
        _ = fixture.store.send(.closeWorkspace(workspaceID: try #require(fixture.record(created.id)?.taskSpaceWorkspaceID)))
        fixture.coordinator.removeTemporaryFiles(ofTasks: [created.id])
        #expect(fixture.coordinator.temporaryFilesPass == nil)
        #expect(fixture.record(created.id)?.temporaryFiles == nil)
        #expect(fixture.coordinator.temporaryDirectoryPath(taskID: created.id) == nil)
    }
}
