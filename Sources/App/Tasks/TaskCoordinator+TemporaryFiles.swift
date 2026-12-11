import CoreState
import Foundation

/// Where finished tasks' temporary folders are, and what keeps one.
struct TaskTemporaryFileLocations: Sendable {
    /// A temporary directory as configured, and its real path. Candidates
    /// are built from the real path; a Scratchpad can name either.
    struct Root: Equatable, Sendable {
        var path: String
        var resolvedPath: String
    }

    var roots: [Root]
    var userID: UInt32
    /// Claude Code's `projects` folder, which holds its transcripts.
    var claudeProjectsDirectory: String?
    /// Folders of kept documents, such as Scratchpads, whose text can link
    /// to a file in a temporary folder.
    var evidenceDirectories: [String]
    /// Files of saved task context, such as the Linux workspace page's,
    /// which Continue as New Task hands to the next task. A folder they
    /// name stays too.
    var savedContextFiles: [String] = []
    /// The paths running processes have open, including their working
    /// directories, or `nil` when they cannot be read. Without them every
    /// folder counts as in use.
    var openPaths: @Sendable () -> [String]?

    /// The app's: the system temporary directory and `/tmp`, Claude Code's
    /// folder in the user's home or `CLAUDE_CONFIG_DIR`, and the Scratchpad
    /// documents.
    static func live(runtimePaths: ToasttyRuntimePaths, environment: [String: String] = ProcessInfo.processInfo.environment) -> Self {
        var roots: [Root] = []
        for path in [FileManager.default.temporaryDirectory.path, "/tmp"] {
            let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
            let resolved = TaskOpenPaths.realPath(trimmed)
            guard roots.contains(where: { $0.resolvedPath == resolved }) == false else { continue }
            roots.append(Root(path: trimmed, resolvedPath: resolved))
        }
        let claudeConfig = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".claude")
        return Self(
            roots: roots,
            userID: getuid(),
            claudeProjectsDirectory: (claudeConfig as NSString).appendingPathComponent("projects"),
            evidenceDirectories: [runtimePaths.scratchpadDocumentsDirectoryURL.path],
            openPaths: { TaskOpenPaths.read() }
        )
    }
}

/// One finished task's part of a pass.
struct TaskTemporaryFilesJob: Sendable {
    var taskID: UUID
    var createdAt: Date
    var inferenceEnd: Date?
    var worktreePath: String?
    var projectDirectories: [String]
    var conversationIDs: Set<String>
    var conversationIDsClaimedByOtherTasks: Set<String>
}

extension TaskCoordinator {
    /// Removes the temporary folders of tasks that just ended, as
    /// `TaskTemporaryFiles` describes: each must be Done or Archived with
    /// its task space closed. Runs only when a task ends, never on a
    /// schedule: a folder in use or one that could not be removed stays,
    /// and is checked again when the same task ends again, such as at
    /// Archive. One a Scratchpad links to stays.
    func removeTemporaryFiles(ofTasks taskIDs: Set<UUID>) {
        guard let locations = temporaryFileLocations, taskIDs.isEmpty == false else { return }
        guard temporaryFilesPass == nil else {
            temporaryFilesPassRequested.formUnion(taskIDs)
            return
        }
        guard let config = try? configLoader() else { return }
        var doneThroughChildren: Set<UUID>?
        func isDoneThroughChildren(_ record: TaskRecord) -> Bool {
            guard records.records.contains(where: { $0.parentTaskID == record.id }) else { return false }
            if doneThroughChildren == nil {
                doneThroughChildren = Set((board?.items() ?? []).filter { $0.finishedThroughChildren && $0.stage == .done }.compactMap(\.taskID))
            }
            return doneThroughChildren?.contains(record.id) == true
        }
        func isFinishedAndClosed(_ record: TaskRecord) -> Bool {
            let taskSpaceOpen = record.taskSpaceWorkspaceID.map { store.state.workspacesByID[$0] != nil } ?? false
            guard taskSpaceOpen == false else { return false }
            // As the attachments sweep: a merge whose repository is not
            // identified yet does not count as finished.
            if record.mergedAt != nil && record.doneAt == nil && record.shippedAt == nil && record.archivedAt == nil {
                if let root = record.projectRoot, board != nil,
                   record.operation.worktree == nil, board?.repositoryRoots[root] == nil { return false }
            }
            let releaseTagsConfigured = record.projectRoot.map {
                config.releaseWorkspace(forProjectRoot: $0, repositoryRoot: releaseRepositoryRoot(projectRoot: $0, record: record), homeDirectoryPath: homeDirectoryPath)?.tracksShipping == true
            } ?? false
            return TaskAttachmentRetention.isFinished(record, releaseTagsConfigured: releaseTagsConfigured)
                || isDoneThroughChildren(record)
        }
        let allRecords = records.records
        let conversationOwners = allRecords.reduce(into: [String: Set<UUID>]()) { owners, record in
            for conversationID in TaskTemporaryFiles.ownConversationIDs(record) {
                owners[conversationID, default: []].insert(record.id)
            }
        }
        var jobs: [TaskTemporaryFilesJob] = []
        for taskID in taskIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let record = records.record(id: taskID), isFinishedAndClosed(record) else { continue }
            let worktreePath = record.operation.worktree?.path
            let reusedAt = worktreePath.flatMap { path in
                allRecords.lazy.filter { other in
                    other.id != taskID && other.createdAt >= record.createdAt
                        && other.operation.worktree?.path == path
                }.map(\.createdAt).min()
            }
            let finishedAt = [record.doneAt, record.mergedAt, record.shippedAt, record.archivedAt]
                .compactMap { $0 }.filter { $0 >= record.createdAt }.min()
            let inferenceEnd = finishedAt.map { min($0, reusedAt ?? $0) }
            var projectDirectories: [String] = []
            for directory in [worktreePath, record.projectRoot, record.operation.worktree?.checkoutRoot].compactMap({ $0 })
            where projectDirectories.contains(directory) == false {
                projectDirectories.append(directory)
            }
            jobs.append(TaskTemporaryFilesJob(
                taskID: record.id,
                createdAt: record.createdAt,
                inferenceEnd: inferenceEnd,
                worktreePath: worktreePath,
                projectDirectories: projectDirectories,
                conversationIDs: TaskTemporaryFiles.ownConversationIDs(record),
                conversationIDsClaimedByOtherTasks: Set(conversationOwners.compactMap { id, owners in
                    owners.contains(where: { $0 != record.id }) ? id : nil
                })
            ))
        }
        guard jobs.isEmpty == false else { return }
        let passJobs = jobs
        temporaryFilesPass = Task { [weak self] in
            let results = await Task.detached(priority: .utility) { [passJobs] in
                TaskTemporaryFilesRemover(locations: locations).run(passJobs)
            }.value
            guard let self else { return }
            let date = self.now()
            for (taskID, outcome) in results {
                self.records.update(id: taskID) { record in
                    var cleanup = record.temporaryFiles ?? TaskTemporaryFilesCleanup(lastPassAt: date)
                    cleanup.removed.append(contentsOf: outcome.removed)
                    cleanup.kept = outcome.kept
                    cleanup.lastPassAt = date
                    record.temporaryFiles = cleanup
                }
                if outcome.removed.isEmpty == false || outcome.kept.isEmpty == false {
                    ToasttyLog.info("Checked an ended task's temporary folders", category: .tasks, metadata: [
                        "task_id": taskID.uuidString,
                        "removed": String(outcome.removed.count),
                        "kept": String(outcome.kept.count),
                    ])
                }
            }
            self.temporaryFilesPass = nil
            let requested = self.temporaryFilesPassRequested
            self.temporaryFilesPassRequested = []
            self.removeTemporaryFiles(ofTasks: requested)
        }
    }

    /// A pass for tasks that just ended, after the sessions of their closed
    /// task space had time to exit. Tasks that end meanwhile join it.
    func scheduleTemporaryFilesPass(for taskIDs: Set<UUID>) {
        guard temporaryFileLocations != nil, taskIDs.isEmpty == false else { return }
        let delay = temporaryFilesCloseDelay
        temporaryFilesEndedTasks.formUnion(taskIDs)
        delayedTemporaryFilesPass?.cancel()
        delayedTemporaryFilesPass = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self else { return }
            self.delayedTemporaryFilesPass = nil
            let ended = self.temporaryFilesEndedTasks
            self.temporaryFilesEndedTasks = []
            self.removeTemporaryFiles(ofTasks: ended)
        }
    }

    /// The folder `task.get` names for the task's temporary files.
    func temporaryDirectoryPath(taskID: UUID) -> String? {
        guard let locations = temporaryFileLocations else { return nil }
        return TaskTemporaryFiles.taskDirectoryPath(taskID: taskID, temporaryRoots: locations.roots.map(\.path))
    }
}

/// Finds and removes the temporary folders of finished tasks. It runs off
/// the main actor and touches only the folders `TaskTemporaryFiles`
/// attributes to a task: real folders, not links, owned by this user.
struct TaskTemporaryFilesRemover {
    struct Outcome: Equatable {
        var removed: [String] = []
        var kept: [TaskTemporaryFilesCleanup.Kept] = []
    }

    var locations: TaskTemporaryFileLocations
    /// How much of a transcript is read to find where it ran.
    static let transcriptPrefixBytes = 256 * 1024

    func run(_ jobs: [TaskTemporaryFilesJob]) -> [(UUID, Outcome)] {
        let fileManager = FileManager()
        let candidatesByTask = jobs.map { ($0.taskID, candidates(for: $0, fileManager: fileManager)) }
        guard candidatesByTask.contains(where: { $0.1.isEmpty == false }) else {
            return candidatesByTask.map { ($0.0, Outcome()) }
        }
        let openPaths = locations.openPaths()
        let evidence = evidenceTexts(fileManager: fileManager)
        let savedContext = locations.savedContextFiles.compactMap { path -> String? in
            guard isRegularFile(path), let data = fileManager.contents(atPath: path) else { return nil }
            return Self.unescapedSlashes(data)
        }
        return candidatesByTask.map { taskID, candidates in
            var outcome = Outcome()
            for candidate in candidates {
                if let linked = aliases(of: candidate).first(where: { alias in evidence.contains { $0.contains(alias) } }) {
                    outcome.kept.append(.init(path: candidate, reason: .linkedFromScratchpad, detail: linked))
                    continue
                }
                if let named = aliases(of: candidate).first(where: { alias in savedContext.contains { $0.contains(alias) } }) {
                    outcome.kept.append(.init(path: candidate, reason: .namedInSavedContext, detail: named))
                    continue
                }
                guard let openPaths else {
                    outcome.kept.append(.init(path: candidate, reason: .inUse, detail: "Toastty could not read which files are open"))
                    continue
                }
                if let open = openPaths.first(where: { TaskTemporaryFiles.path($0, isWithin: candidate) }) {
                    outcome.kept.append(.init(path: candidate, reason: .inUse, detail: open))
                    continue
                }
                // Checked again just before the removal: the folder must
                // still be this user's own, not a link put in its place.
                guard isOwnedDirectory(candidate) else { continue }
                do {
                    try fileManager.removeItem(atPath: candidate)
                    outcome.removed.append(candidate)
                } catch {
                    outcome.kept.append(.init(path: candidate, reason: .removeFailed, detail: error.localizedDescription))
                }
            }
            return (taskID, outcome)
        }
    }

    /// The task's folders that exist now.
    func candidates(for job: TaskTemporaryFilesJob, fileManager: FileManager) -> [String] {
        var result: [String] = []
        func add(_ path: String) {
            if result.contains(path) == false, isOwnedDirectory(path) { result.append(path) }
        }
        for root in locations.roots {
            add(TaskTemporaryFiles.join(root.resolvedPath, TaskTemporaryFiles.taskDirectoryName(taskID: job.taskID)))

            let claudeRoot = TaskTemporaryFiles.join(root.resolvedPath, TaskTemporaryFiles.claudeDirectoryName(userID: locations.userID))
            guard isOwnedDirectory(claudeRoot) else { continue }
            for directory in job.projectDirectories {
                let project = TaskTemporaryFiles.join(claudeRoot, TaskTemporaryFiles.claudeProjectName(forDirectory: directory))
                guard isOwnedDirectory(project) else { continue }
                for conversationID in job.conversationIDs.subtracting(job.conversationIDsClaimedByOtherTasks).sorted() {
                    add(TaskTemporaryFiles.join(project, conversationID))
                }
            }
            // Conversations the record does not name, such as a restarted
            // agent's, count when their transcript ran in the worktree and
            // the folder last changed during this task's lifetime, before a
            // later task could have reused the same worktree path.
            guard let worktreePath = job.worktreePath, let end = job.inferenceEnd,
                  let transcripts = locations.claudeProjectsDirectory else { continue }
            let projectName = TaskTemporaryFiles.claudeProjectName(forDirectory: worktreePath)
            let project = TaskTemporaryFiles.join(claudeRoot, projectName)
            guard isOwnedDirectory(project),
                  let names = try? fileManager.contentsOfDirectory(atPath: project) else { continue }
            for name in names.sorted() where TaskTemporaryFiles.isSafeName(name)
                && !job.conversationIDsClaimedByOtherTasks.contains(name) {
                let path = TaskTemporaryFiles.join(project, name)
                guard let modified = (try? fileManager.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                      modified >= job.createdAt, modified < end else { continue }
                let transcript = TaskTemporaryFiles.join(TaskTemporaryFiles.join(transcripts, projectName), name + ".jsonl")
                guard let prefix = Self.readPrefix(transcript),
                      TaskTemporaryFiles.transcriptRan(in: worktreePath, transcriptPrefix: prefix) else { continue }
                add(path)
            }
        }
        return result
    }

    /// A folder, not a link, that this user owns.
    func isOwnedDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR && info.st_uid == locations.userID
    }

    /// The candidate as written with each temporary directory's own path,
    /// such as `/tmp` for `/private/tmp`.
    private func aliases(of candidate: String) -> [String] {
        var result = [candidate]
        for root in locations.roots where root.path != root.resolvedPath
            && TaskTemporaryFiles.path(candidate, isWithin: root.resolvedPath) {
            result.append(root.path + candidate.dropFirst(root.resolvedPath.count))
        }
        return result
    }

    private func evidenceTexts(fileManager: FileManager) -> [String] {
        var texts: [String] = []
        for directory in locations.evidenceDirectories {
            guard let enumerator = fileManager.enumerator(atPath: directory) else { continue }
            while let name = enumerator.nextObject() as? String {
                let path = TaskTemporaryFiles.join(directory, name)
                guard isRegularFile(path), let data = fileManager.contents(atPath: path) else { continue }
                texts.append(Self.unescapedSlashes(data))
            }
        }
        return texts
    }

    /// A saved file's text with JSON's `\/` read as `/`: the Scratchpad
    /// and workspace page stores write paths that way.
    static func unescapedSlashes(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
    }

    private func isRegularFile(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    static func readPrefix(_ path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: transcriptPrefixBytes) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

/// The files running processes have open, and their working directories.
enum TaskOpenPaths {
    /// `/proc` where it exists, as on Linux; `lsof` otherwise, as on macOS.
    /// `nil` when neither can be read.
    static func read() -> [String]? {
        if FileManager.default.fileExists(atPath: "/proc/self/fd") {
            return fromProc()
        }
        return fromLsof()
    }

    static func fromProc() -> [String]? {
        let fileManager = FileManager()
        guard let entries = try? fileManager.contentsOfDirectory(atPath: "/proc") else { return nil }
        var paths: [String] = []
        for pid in entries where pid.allSatisfy(\.isNumber) {
            if let cwd = try? fileManager.destinationOfSymbolicLink(atPath: "/proc/\(pid)/cwd") {
                paths.append(cwd)
            }
            guard let descriptors = try? fileManager.contentsOfDirectory(atPath: "/proc/\(pid)/fd") else { continue }
            for descriptor in descriptors {
                if let target = try? fileManager.destinationOfSymbolicLink(atPath: "/proc/\(pid)/fd/\(descriptor)"),
                   target.hasPrefix("/") {
                    paths.append(target.hasSuffix(" (deleted)") ? String(target.dropLast(10)) : target)
                }
            }
        }
        return paths
    }

    /// `path` with every link resolved, as `lsof` and `/proc` report open
    /// files; `path` itself when it does not exist. On macOS
    /// `URL.resolvingSymlinksInPath()` drops the `/private` that both
    /// `/tmp` and the per-user temporary directory resolve to, so no open
    /// path would fall inside a folder named that way.
    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// How long `lsof` may take. It can stop on an unresponsive process
    /// or mount; a pass that waited for it would hold up every later pass.
    static let lsofTimeout: TimeInterval = 30

    static func fromLsof(timeout: TimeInterval = lsofTimeout) -> [String]? {
        let executable = ["/usr/sbin/lsof", "/usr/bin/lsof"].first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let executable else { return nil }
        let process = Process()
        process.executableURL = URL(filePath: executable)
        // This user's processes only, the ones that can hold the user's
        // private temporary folders. No name or port lookups and no
        // warnings; `n` lines carry the paths, working directories too.
        process.arguments = ["-n", "-P", "-w", "-F", "n", "-u", String(getuid())]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        // Learn of the exit from the termination handler, not from
        // `waitUntilExit()`, which spins the calling thread's run loop with
        // no time limit: the whole read stays within `timeout`.
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            output.closeSubprocessHandles()
            return nil
        }
        let reader = OutputReader()
        let finished = DispatchSemaphore(value: 0)
        let handle = output.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            reader.set(handle.readDataToEndOfFile())
            output.closeSubprocessHandles()
            finished.signal()
        }
        let deadline = DispatchTime.now() + timeout
        guard finished.wait(timeout: deadline) == .success,
              exited.wait(timeout: deadline) == .success else {
            // Without a full list, every folder counts as in use.
            process.terminate()
            return nil
        }
        // A nonzero status can mean part of the list was unreadable.
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { return nil }
        return String(decoding: reader.get(), as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .compactMap { $0.first == "n" && $0.dropFirst().first == "/" ? String($0.dropFirst()) : nil }
    }

    /// `lsof`'s output, handed from the reading thread.
    private final class OutputReader: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func set(_ value: Data) {
            lock.lock()
            defer { lock.unlock() }
            data = value
        }

        func get() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return data
        }
    }
}
